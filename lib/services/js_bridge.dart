import 'dart:async';
import 'dart:convert';
import 'dart:io' show GZipCodec, ZLibCodec, SocketException, HttpClient;
import 'dart:math' show Random;
import 'dart:typed_data' show Uint8List;

import 'package:crypto/crypto.dart' as cr;
import 'package:flutter_js/flutter_js.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:charset/charset.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

import 'crypto_host.dart';
import 'plugin_guard.dart';
import 'source_config.dart';

/// JS 插件重放桥（replay bridge）v2 —— 修 Build #11 真机闪退。
///
/// 旧版闪退主因（推断，待真机验证）：
/// 1. 缓存键 = kind + JSON.stringify(args)。HG 插件每次重放都会重新
///    ECDH 建钥、AES-GCM 随机 IV 加密、带 nonce/时间戳签名请求，
///    fetch 的 body/headers 每轮都不同 → 缓存永远不命中 → 每轮都抛
///    __need，直到 200 轮上限。每轮还把不断膨胀的 cache（内含多次
///    大响应体）jsonEncode 进脚本重新 evaluate 35KB 插件 + 新建/
///    销毁一个 JS runtime。主线程长时间满载 + 内存膨胀，被 iOS
///    watchdog / OOM 直接杀掉，表现为点开即闪退（无 Dart 异常）。
/// 2. 每轮 getJavascriptRuntime()/dispose() 反复创建销毁 JSCore
///    上下文，放大上述问题。
///
/// v2 改法：
/// - 缓存按「第 N 次宿主调用」序号索引，不看 args 内容。插件逻辑
///   确定性重放时调用顺序一致，nonce/IV 漂移不再影响命中。
/// - 一次 call() 只建一个 runtime，bootstrap+插件代码只 evaluate
///   一次；重放轮次只 evaluate 一小段调用脚本，cache 以 push 增量
///   注入，不再整包重嵌。
/// - 重放上限 80 轮、cache 总量上限、单轮微任务泵上限，超限抛
///   Dart 异常由界面提示，不再拖死进程。
/// - evaluate 全部查 isError 并转 Dart 异常；executePendingJob
///   包 try，JSCore 上不支持时不至于原生崩。
/// - storage 仍用快照事务：每轮从同一快照开始，成功才提交。
///
/// v3（drpy 增补）：
/// - __pendingNeed：drpy 引擎大量 try/catch 包住 request/pdf 调用，
///   __need 异常会被引擎吞掉并返回空结果。__hostCall 抛错前先把
///   第一个未兑现的 need 记到 __pendingNeed，桥每轮优先兑现它再
///   重放，吞异常不再导致空结果/序号错位。后续同轮宿主调用的
///   need 不覆盖（其 args 可能依赖缺失结果，本来就要丢弃重放）。
/// - 新增 kind：req（drpy 底层请求，{content,headers,code}）、
///   pdfh/pdfa/pd（Dart 选择器实现，JS 纯实现抛错时的回退）、
///   sha1/sha256（CryptoJS stub）。
class JsBridge {
  JsBridge({this.storageKey});

  /// 非空时插件 storage 落盘（按插件 id 分桶）：HG 握手 session、
  /// 图片 CDN 配置等跨 App 重启保留，进首页/详情免重复握手与
  /// 抓站首页，是插件进入慢的大头之一。
  final String? storageKey;
  bool _storageLoaded = false;

  final CryptoHost _crypto = CryptoHost();
  Map<String, dynamic> _storage = {};

  // 全桥共享 keep-alive 连接：旧实现每请求新建 http.Client，
  // 每次都重新 TCP+TLS 握手，插件一轮 home/detail 要串行发
  // 2-4 个请求，弱网下光握手就多等数秒。
  static final http.Client _sharedClient = http.Client();

  Future<void> _ensureStorageLoaded() async {
    if (_storageLoaded || storageKey == null) return;
    _storageLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('js_bridge_storage:$storageKey');
      if (raw != null && raw.isNotEmpty) {
        _storage = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      }
    } catch (_) {}
  }

  String? _lastPersisted;
  void _persistStorage() {
    final key = storageKey;
    if (key == null) return;
    final encoded = jsonEncode(_storage);
    if (encoded == _lastPersisted) return;
    _lastPersisted = encoded;
    // storage 膨胀（章节缓存等）时不落盘，避免 prefs 塞爆。
    if (encoded.length > 512 * 1024) return;
    SharedPreferences.getInstance()
        .then((p) => p.setString('js_bridge_storage:$key', encoded))
        .catchError((_) => false);
  }

  static const _maxRounds = 160;
  // 本地廉价宿主请求（htmlQuery/pdf/哈希/AES 小数据）单独计数并
  // 放宽：DramasQ 类插件 parseCardList 每张卡调 6 次 htmlQuery，
  // 分类页 30 张卡就是 180+ 次，与网络请求共用 160 上限必爆
  // 「宿主请求过多」。这类请求不发网络、重放命中缓存只是 JS
  // 循环，成本低；真正要防失控的是 fetch 类网络请求，仍 160。
  static const _maxCheapRounds = 1500;
  static const _cheapKinds = {
    'htmlQuery', 'pdfh', 'pdfa', 'pd', 'md5', 'sha1', 'sha256',
    'idjHash', 'idjRandomHex', 'rexLog', 'aesGcmEncrypt',
    'aesGcmDecrypt', 'aesCbcEncrypt', 'aesCbcDecrypt', 'idjAes',
  };
  static const _maxCacheBytes = 16 * 1024 * 1024;
  static const _maxPump = 100;

  // 同一 bridge 的 call 串行执行：detail 预取与用户点播并发跑同一
  // 插件会互相覆盖 storage 快照、重复握手，服务端还可能限流，
  // 表现为获取播放链接失败。排队后预取先完成，点播命中缓存。
  Future<void> _queue = Future.value();

  // 全桥 JS 执行闸：evaluate 是主线程同步执行，并发多开只会
  // 轮流冻 UI。更危险的是超时放弃：检测单站 15 秒超时后 worker
  // 立刻派下一个，内层 JS/抓站还在跑（fetch 上限 60 秒、桥
  // 超时 90 秒），yw.json 这类 35 个 drpy 订阅检测时并发无界
  // 堆积，内存/CPU 爆掉被 iOS 杀进程（检测闪退）。闸限 2 个
  // 内层同时跑，被放弃的也占闸，后来者排队等真结束。
  static const _maxConcurrent = 2;
  static int _gateActive = 0;
  static final List<Completer<void>> _gateWaiters = [];

  static Future<void> _acquireGate() async {
    if (_gateActive < _maxConcurrent) {
      _gateActive++;
      return;
    }
    final c = Completer<void>();
    _gateWaiters.add(c);
    await c.future;
  }

  static void _releaseGate() {
    if (_gateWaiters.isNotEmpty) {
      // 名额直接转交队首，_gateActive 不变。
      _gateWaiters.removeAt(0).complete();
    } else if (_gateActive > 0) {
      _gateActive--;
    }
  }

  // fresh 模式（MusicFree）专用 runtime：建一次后常驻复用、永不
  // dispose。旧实现每轮 getJavascriptRuntime()+dispose()，插件里
  // setTimeout 的回调（如酷我榜单翻页 sleep）可能在 runtime 销毁后
  // 打进已释放的 JSCore 上下文，native 闪退（Build #24 点音乐源
  // 闪退的头号嫌疑）；反复建/销上下文本身也放大风险。每轮状态
  // 隔离改靠 IIFE 作用域重跑源码实现，不再靠销毁 runtime。
  JavascriptRuntime? _keptRuntime;

  // reuseRuntime 模式（HG/iDuanju/Rex）：runtime 跨 call 常驻，
  // bootstrap+插件代码只 evaluate 一次。旧实现每次 call 都新建
  // JSCore 上下文并重跑几十~几百 KB 插件源码，home→category→
  // detail→play 每步都付一遍，是插件响应慢的固定开销。
  // 模块级状态跨 call 保留（与单 call 内重放轮次间保留一致），
  // __cacheList/__seq 每 call 前重置；出错即销毁，下次重建。
  JavascriptRuntime? _reusedRuntime;
  String? _reusedKey;

  Future<dynamic> call({
    required String bootstrap,
    required String pluginCode,
    required String method,
    required Map<String, dynamic> args,
    bool freshRuntimePerRound = false,
    bool reuseRuntime = false,
    int maxRounds = _maxRounds,
    Duration timeout = const Duration(seconds: 90),
    PluginGuardContext? guard,
  }) {
    // 队列等的是内层真实执行而非超时包装：超时只让调用方先
    // 拿到错误，内层未结束前下一 call 不得并发进同一 runtime
    // （复用 runtime 时并发 evaluate 会互相踩状态）。
    // 超时从真正拿到执行闸开始计，不含同桥排队/全桥闸等待：
    // CMS 订阅里 JS 站多、预取并发时，排队就把 15 秒耗光，
    // 还没开始执行就报超时/加载失败（2026-12-22 真机反馈）。
    final started = Completer<void>();
    final inner = _queue.then((_) async {
      await _acquireGate();
      if (!started.isCompleted) started.complete();
      try {
      await _ensureStorageLoaded();
      try {
        return await _callInner(
          bootstrap: bootstrap,
          pluginCode: pluginCode,
          method: method,
          args: args,
          freshRuntimePerRound: freshRuntimePerRound,
          reuseRuntime: reuseRuntime,
          maxRounds: maxRounds,
          guard: guard);
      } catch (e) {
        // 解密/会话失效（SWAG 播放 InvalidCipherTextException）：
        // 多为持久化 storage 里的旧握手 session 被源站轮换，
        // 或复用 runtime 里模块级旧会话。清 storage 重试一次，
        // 插件重新握手；失败的 runtime 已在 _callInner 内销毁。
        final msg = '$e';
        final decryptFail = msg.contains('InvalidCipherText') ||
            msg.contains('解密失败') ||
            msg.contains('加密会话已失效');
        if (!decryptFail || (!reuseRuntime && _storage.isEmpty)) rethrow;
        _storage = {};
        _persistStorage();
        return _callInner(
          bootstrap: bootstrap,
          pluginCode: pluginCode,
          method: method,
          args: args,
          freshRuntimePerRound: freshRuntimePerRound,
          reuseRuntime: reuseRuntime,
          maxRounds: maxRounds,
          guard: guard);
      }
      } finally {
        _releaseGate();
      }
    });
    _queue = inner.then((_) {}, onError: (_) {});
    return _withGuardTimeout(inner, timeout, started.future);
  }

  /// 超时计时在等用户操作（新域名弹窗/真人验证页）时暂停：
  /// 否则用户验证到一半插件先报执行超时。started 未完成
  /// （还在排队等执行闸）时同样不计时。
  Future<dynamic> _withGuardTimeout(
      Future<dynamic> future, Duration timeout, Future<void> started) {
    final completer = Completer<dynamic>();
    var deadline = DateTime.now().add(timeout);
    var running = false;
    started.then((_) {
      running = true;
      deadline = DateTime.now().add(timeout);
    });
    final timer = Timer.periodic(const Duration(milliseconds: 500), (t) {
      if (completer.isCompleted) {
        t.cancel();
        return;
      }
      if (!running || PluginGuard.isInteracting) {
        deadline = DateTime.now().add(timeout);
      } else if (DateTime.now().isAfter(deadline)) {
        t.cancel();
        completer.completeError(
            Exception('插件执行超时（${timeout.inSeconds} 秒）'));
      }
    });
    future.then((v) {
      timer.cancel();
      if (!completer.isCompleted) completer.complete(v);
    }, onError: (Object e, StackTrace st) {
      timer.cancel();
      if (!completer.isCompleted) completer.completeError(e, st);
    });
    return completer.future;
  }

  Future<dynamic> _callInner({
    required String bootstrap,
    required String pluginCode,
    required String method,
    required Map<String, dynamic> args,
    // MusicFree 类源有模块级缓存变量（如 ticket），跨重放轮次保留
    // 会跳过宿主调用导致序号错位；每轮在 IIFE 作用域里重跑插件
    // 源码可避免（runtime 本身复用，见 _keptRuntime）。
    bool freshRuntimePerRound = false,
    bool reuseRuntime = false,
    int maxRounds = _maxRounds,
    PluginGuardContext? guard,
  }) async {
    // 插件代码体积上限：超大脚本 evaluate 会长时间占主线程，
    // 直接报错提示而不是拖死进程（音乐源已有同类上限）。
    // UTF-8 BOM 开头 JSCore 直接 SyntaxError，整源加载失败。
    if (pluginCode.startsWith('\uFEFF')) {
      pluginCode = pluginCode.substring(1);
    }
    if (pluginCode.length > 2 * 1024 * 1024) {
      throw Exception('插件代码过大（${pluginCode.length ~/ 1024}KB），已中止执行');
    }
    final snapshot = Map<String, dynamic>.from(_storage);
    final cache = <dynamic>[];
    var cacheBytes = 0;

    String initCode(List<dynamic> cacheList) => '''
var __cacheList = ${jsonEncode(cacheList)};
var __seq = 0;
var __pendingNeed = null;
var __storage = ${jsonEncode(snapshot)};
var __out = null, __err = null, __done = false;
function __hostCall(kind, a) {
  var i = __seq++;
  if (i < __cacheList.length) {
    var __v = __cacheList[i];
    // 宿主请求失败以哨兵回传：抛进插件让它自己的 catch/回调
    // 处理（LX request 的 err、iDuanju 换镜像），而不是整轮中止。
    if (__v && typeof __v === 'object' && __v.__hostError) {
      throw new Error(String(__v.__hostError));
    }
    return __v;
  }
  if (!__pendingNeed) __pendingNeed = {kind: kind, args: a, index: i};
  var e = new Error('__need');
  e.__need = __pendingNeed;
  throw e;
}
// 定时器一律换成微任务实现：重放模型里真实延时没有意义（sleep
// 立即 resolve），且 native 定时器回调可能在 runtime 销毁后触发，
// 是 JSCore 闪退源。setInterval 直接 no-op 防死循环。
globalThis.setTimeout = function (cb) {
  if (typeof cb === 'function') Promise.resolve().then(function () { try { cb(); } catch (e) {} });
  return 0;
};
globalThis.clearTimeout = function () {};
globalThis.setInterval = function () { return 0; };
globalThis.clearInterval = function () {};
// iOS JavaScriptCore 无 atob/btoa，桥层统一注入（所有引擎共用）。
// btoa：二进制字符串（全 <=255）按标准语义；含中文等 >255 时先 UTF-8 编码。
// atob：标准二进制解码；结果是合法 UTF-8 且含多字节时还原为文本。
if (typeof globalThis.atob === 'undefined' || typeof globalThis.btoa === 'undefined') {
  var __b64c = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  globalThis.btoa = function (s) {
    s = String(s);
    var bin = s;
    for (var i = 0; i < s.length; i++) {
      if (s.charCodeAt(i) > 255) {
        bin = unescape(encodeURIComponent(s));
        break;
      }
    }
    var out = '';
    for (var j = 0; j < bin.length; j += 3) {
      var a = bin.charCodeAt(j),
          b = j + 1 < bin.length ? bin.charCodeAt(j + 1) : 0,
          c = j + 2 < bin.length ? bin.charCodeAt(j + 2) : 0;
      out += __b64c.charAt(a >> 2) + __b64c.charAt(((a & 3) << 4) | (b >> 4)) +
        (j + 1 < bin.length ? __b64c.charAt(((b & 15) << 2) | (c >> 6)) : '=') +
        (j + 2 < bin.length ? __b64c.charAt(c & 63) : '=');
    }
    return out;
  };
  globalThis.atob = function (s) {
    // 容错 base64url（-/_）与缺 padding：旧实现直接剔除 -_，
    // 插件拿 atob 解密文/密钥时会静默损坏字节，GCM 校验必败。
    s = String(s).replace(/-/g, '+').replace(/_/g, '/')
      .replace(/[^A-Za-z0-9+/=]/g, '');
    while (s.length % 4 !== 0) s += '=';
    var out = '';
    for (var i = 0; i < s.length; i += 4) {
      var a = __b64c.indexOf(s.charAt(i)), b = __b64c.indexOf(s.charAt(i + 1));
      var c = s.charAt(i + 2) === '=' ? -1 : __b64c.indexOf(s.charAt(i + 2));
      var d = s.charAt(i + 3) === '=' ? -1 : __b64c.indexOf(s.charAt(i + 3));
      if (a < 0 || b < 0) break;
      out += String.fromCharCode((a << 2) | (b >> 4));
      if (c >= 0) out += String.fromCharCode(((b & 15) << 4) | (c >> 2));
      if (d >= 0) out += String.fromCharCode(((c & 3) << 6) | d);
    }
    var hasHigh = false;
    for (var k = 0; k < out.length; k++) {
      if (out.charCodeAt(k) >= 128) { hasHigh = true; break; }
    }
    if (hasHigh) {
      try { return decodeURIComponent(escape(out)); } catch (e) {}
    }
    return out;
  };
}
// iOS JavaScriptCore 无 TextDecoder/TextEncoder，桥层统一注入。
if (typeof globalThis.TextDecoder === 'undefined') {
  globalThis.TextDecoder = function (label, options) {
    this.encoding = 'utf-8';
    this.fatal = !!(options && options.fatal);
    this.ignoreBOM = !!(options && options.ignoreBOM);
  };
  globalThis.TextDecoder.prototype.decode = function (input) {
    var bytes;
    if (input == null) bytes = new Uint8Array(0);
    else if (input instanceof ArrayBuffer) bytes = new Uint8Array(input);
    else if (ArrayBuffer.isView(input)) {
      bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    } else if (typeof input.length === 'number') bytes = Uint8Array.from(input);
    else throw new TypeError('TextDecoder.decode: unsupported input');
    var out = '', i = 0;
    if (!this.ignoreBOM && bytes.length >= 3 &&
        bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) i = 3;
    while (i < bytes.length) {
      var b = bytes[i], cp, need;
      if (b < 0x80) { cp = b; need = 0; }
      else if ((b & 0xE0) === 0xC0) { cp = b & 0x1F; need = 1; }
      else if ((b & 0xF0) === 0xE0) { cp = b & 0x0F; need = 2; }
      else if ((b & 0xF8) === 0xF0) { cp = b & 0x07; need = 3; }
      else { cp = -1; need = 0; }
      if (cp >= 0 && need > 0) {
        if (i + need >= bytes.length) cp = -1;
        else {
          for (var j = 1; j <= need; j++) {
            var c = bytes[i + j];
            if ((c & 0xC0) !== 0x80) { cp = -1; break; }
            cp = (cp << 6) | (c & 0x3F);
          }
          var min = need === 1 ? 0x80 : need === 2 ? 0x800 : 0x10000;
          if (cp >= 0 && (cp < min || cp > 0x10FFFF ||
              (cp >= 0xD800 && cp <= 0xDFFF))) cp = -1;
        }
      }
      if (cp < 0) {
        if (this.fatal) throw new TypeError('TextDecoder: invalid UTF-8');
        out += '\uFFFD';
        i += 1;
      } else {
        i += need + 1;
        if (cp > 0xFFFF) {
          cp -= 0x10000;
          out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF));
        } else out += String.fromCharCode(cp);
      }
    }
    return out;
  };
}
if (typeof globalThis.TextEncoder === 'undefined') {
  globalThis.TextEncoder = function () { this.encoding = 'utf-8'; };
  globalThis.TextEncoder.prototype.encode = function (str) {
    str = String(str == null ? '' : str);
    var bytes = [];
    for (var i = 0; i < str.length; i++) {
      var cp = str.charCodeAt(i);
      if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < str.length) {
        var lo = str.charCodeAt(i + 1);
        if (lo >= 0xDC00 && lo <= 0xDFFF) {
          cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
          i++;
        }
      }
      if (cp < 0x80) bytes.push(cp);
      else if (cp < 0x800) bytes.push(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F));
      else if (cp < 0x10000) {
        bytes.push(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F));
      } else {
        bytes.push(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F),
            0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F));
      }
    }
    return Uint8Array.from(bytes);
  };
  globalThis.TextEncoder.prototype.encodeInto = function (str, dest) {
    var encoded = this.encode(str);
    var n = Math.min(encoded.length, dest.length);
    dest.set(encoded.subarray(0, n));
    return { read: String(str).length, written: n };
  };
}
$bootstrap
$pluginCode
''';

    // 非 fresh 模式：只 evaluate 一次，cache 增量注入。
    // fresh 模式：常驻 runtime，每轮 IIFE 重跑（见 _keptRuntime）。
    final reuseKey =
        '${bootstrap.length}:${pluginCode.length}:${bootstrap.hashCode}:${pluginCode.hashCode}';
    final canReuse = reuseRuntime && !freshRuntimePerRound;
    final alreadyLoaded = canReuse &&
        _reusedRuntime != null &&
        _reusedKey == reuseKey;
    // reuse runtime 永不 dispose：插件 async 回调（Promise/
    // setTimeout 微任务）可能在 dispose 后打进已释放的 JSCore
    // 上下文原生闪退（点 JS 插件源闪退嫌疑，fresh 模式早已
    // 因此常驻）。代码变更/失败后靠 IIFE 作用域重跑源码隔离，
    // 不靠销毁 runtime（全局 evaluate 重跑会撞 const/let 重声明）。
    if (canReuse && !alreadyLoaded) _reusedKey = null;
    final sharedRt = freshRuntimePerRound
        ? (_keptRuntime ??= getJavascriptRuntime())
        : canReuse
            ? (_reusedRuntime ??= getJavascriptRuntime())
            : getJavascriptRuntime();
    var succeeded = false;
    try {
      if (!freshRuntimePerRound && !alreadyLoaded) {
        final initRes = sharedRt.evaluate(canReuse
            ? '(function () {\n${initCode(const [])}\n'
                'globalThis.__bridgeInvoke = function (method, args, snap) {'
                ' __seq = 0; __pendingNeed = null; __storage = snap;'
                ' __out = null; __err = null; __done = false;'
                ' try { var __r = __call(method, args);'
                ' if (__r && typeof __r.then === \'function\') {'
                ' __r.then(function (v) { __out = v; __done = true; },'
                ' function (e) { __err = e; __done = true; });'
                ' } else { __out = __r; __done = true; }'
                ' } catch (e) { __err = e; __done = true; } };\n'
                'globalThis.__bridgeState = function () {'
                ' return JSON.stringify({done: __done,'
                ' out: (__out === undefined ? null : __out),'
                ' storage: (__done && !__pendingNeed && !(__err && __err.__need)) ? __storage : null,'
                ' need: __pendingNeed || (__err && __err.__need) || null,'
                ' error: (__err && !__err.__need && !__pendingNeed)'
                ' ? String(__err.message || __err) : null}); };\n'
                'globalThis.__bridgePush = function (v) {'
                ' __cacheList.push(v); return __cacheList.length; };\n'
                'globalThis.__bridgeReset = function () {'
                ' __cacheList = []; __seq = 0; __pendingNeed = null; };\n'
                'globalThis.__bridgeDone = function () { return __done; };\n'
                '})();'
            : initCode(const []));
        if (initRes.isError) {
          throw Exception('JS 插件加载失败（执行插件代码阶段，'
              '方法 $method，代码 ${pluginCode.length ~/ 1024}KB）：'
              '${_sanitizeError(initRes.stringResult)}');
        }
        if (canReuse) _reusedKey = reuseKey;
      }
      if (alreadyLoaded) {
        // 复用 runtime：清上一 call 的重放缓存/序号，storage 由
        // invoke 脚本按本轮快照重置。
        sharedRt.evaluate('__bridgeReset();');
      }

      var expensiveRounds = 0;
      for (var round = 0; round < maxRounds + _maxCheapRounds; round++) {
        // 轮间让一帧：evaluate 是主线程同步执行，连续重放不让帧
        // 会冻住 UI 甚至被 iOS watchdog 杀掉。
        if (round > 0) await Future<void>.delayed(Duration.zero);
        final rt = sharedRt;
        {
          if (freshRuntimePerRound) {
            // IIFE 隔离：bootstrap+插件的 var/let/const/function 全部
            // 落在新作用域，模块级缓存变量每轮重置；状态经
            // __resetRound/__readState 与桥通信，__call 挂到 global。
            final wrapped = 'globalThis.__call = (function () {\n'
                '${initCode(cache)}\n'
                'globalThis.__resetRound = function (snap) {'
                ' __seq = 0; __pendingNeed = null; __storage = snap; };\n'
                'globalThis.__readState = function () {'
                ' return JSON.stringify({done: globalThis.__done,'
                ' out: (globalThis.__out === undefined ? null : globalThis.__out),'
                ' storage: (globalThis.__done && !__pendingNeed && !(globalThis.__err && globalThis.__err.__need)) ? __storage : null,'
                ' need: __pendingNeed || (globalThis.__err && globalThis.__err.__need) || null,'
                ' error: (globalThis.__err && !globalThis.__err.__need && !__pendingNeed)'
                ' ? String(globalThis.__err.message || globalThis.__err) : null}); };\n'
                'return __call;\n})();';
            final initRes = rt.evaluate(wrapped);
            if (initRes.isError) {
              throw Exception('JS 插件加载失败（执行插件代码阶段，'
                  '方法 $method，代码 ${pluginCode.length ~/ 1024}KB）：'
                  '${_sanitizeError(initRes.stringResult)}');
            }
          }
          // 重放一轮：只重置序号/storage，cache 已在 runtime 里。
          final invoke = canReuse
              ? '__bridgeInvoke(${jsonEncode(method)}, '
                  '${jsonEncode(args)}, ${jsonEncode(snapshot)});'
              : freshRuntimePerRound
                  ? '''
__resetRound(${jsonEncode(snapshot)});
globalThis.__out = null; globalThis.__err = null; globalThis.__done = false;
try {
  var __r = __call(${jsonEncode(method)}, ${jsonEncode(args)});
  if (__r && typeof __r.then === 'function') {
    __r.then(function(v){ globalThis.__out = v; globalThis.__done = true; },
             function(e){ globalThis.__err = e; globalThis.__done = true; });
  } else { globalThis.__out = __r; globalThis.__done = true; }
} catch (e) { globalThis.__err = e; globalThis.__done = true; }
'''
              : '''
__seq = 0;
__pendingNeed = null;
__storage = ${jsonEncode(snapshot)};
__out = null; __err = null; __done = false;
try {
  var __r = __call(${jsonEncode(method)}, ${jsonEncode(args)});
  if (__r && typeof __r.then === 'function') {
    __r.then(function(v){ __out = v; __done = true; },
             function(e){ __err = e; __done = true; });
  } else { __out = __r; __done = true; }
} catch (e) { __err = e; __done = true; }
''';
          final res = rt.evaluate(invoke);
          if (res.isError) {
            throw Exception('JS 执行失败: ${res.stringResult}');
          }
          // 泵微任务（WeBox async 函数）。JSCore 上 executePendingJob
          // 可能无事可做或抛错，包 try 且限次，绝不无限泵。
          for (var i = 0; i < _maxPump; i++) {
            final doneRes = rt.evaluate(canReuse ? '__bridgeDone()' : freshRuntimePerRound ? 'globalThis.__done' : '__done');
            if (doneRes.isError || doneRes.stringResult == 'true') break;
            try {
              rt.executePendingJob();
            } catch (_) {
              break;
            }
          }
          final payload = rt.evaluate(canReuse
              ? '__bridgeState()'
              : freshRuntimePerRound
                  ? '__readState()'
              : 'JSON.stringify({done:__done, out:(__out===undefined?null:__out), '
                  'storage:(__done&&!__pendingNeed&&!(__err&&__err.__need))?__storage:null, '
                  'need:__pendingNeed||(__err&&__err.__need)||null, '
                  'error:(__err&&!__err.__need&&!__pendingNeed)?String(__err.message||__err):null})');
          if (payload.isError) {
            throw Exception('JS 结果读取失败: ${payload.stringResult}');
          }
          // 结果体积上限：异常插件返回巨型对象时 jsonDecode 会
          // 撑爆内存，截断为明确报错。
          if (payload.stringResult.length > 8 * 1024 * 1024) {
            throw Exception('插件返回数据过大，已中止');
          }
          final data =
              jsonDecode(payload.stringResult) as Map<String, dynamic>;

          if (data['need'] != null) {
            final need = data['need'] as Map<String, dynamic>;
            if (!_cheapKinds.contains(need['kind'])) {
              expensiveRounds++;
              if (expensiveRounds > maxRounds) {
                throw Exception(
                    '插件网络/加密宿主请求过多（>$maxRounds 次），已中止');
              }
            }
            dynamic value;
            try {
              value =
                  await _fulfill(need['kind'] as String, need['args'], guard);
            } on Exception catch (e) {
              // idjHttp（LX lx.request / iDuanju host.http）：网络失败
              // 不整轮中止，把错误回传插件回调/ catch，让源自己
              // 降级或换镜像；旧实现直接抛到界面，源的容错全失效，
              // 且裸 ClientException 带完整 URL（含 key）显示出来。
              if (need['kind'] == 'idjHttp') {
                value = {'__hostError': _sanitizeError(e)};
              } else if ('$e'.contains('InvalidCipherText')) {
              // pointycastle 裸英文异常中文化（界面不再出现
              // Instance of 'InvalidCipherTextException'）。
                throw Exception(
                    '插件数据解密失败（密钥或校验不匹配，源站会话可能已过期）');
              } else {
                rethrow;
              }
            } catch (e) {
              if (need['kind'] == 'idjHttp') {
                value = {'__hostError': _sanitizeError(e)};
              } else {
              // FormatException/TypeError 等裸异常统一转可读报错，
              // 界面提示而不是无声失败。
                throw Exception(
                    '插件宿主请求失败（${need['kind']}）：${_sanitizeError(e)}');
              }
            }
            final encoded = jsonEncode(value);
            cacheBytes += encoded.length;
            if (cacheBytes > _maxCacheBytes) {
              throw Exception('插件宿主响应过大，已中止');
            }
            cache.add(value);
            if (!freshRuntimePerRound) {
              // 增量注入新结果，不整包重嵌 cache。
              final pushRes =
                  rt.evaluate(canReuse ? '__bridgePush($encoded)' : '__cacheList.push($encoded); __cacheList.length');
              if (pushRes.isError) {
                throw Exception('JS 缓存注入失败: ${pushRes.stringResult}');
              }
            }
            continue;
          }
          if (data['error'] != null) throw Exception(data['error']);
          if (data['done'] != true) throw Exception('插件执行未完成');
          _storage = data['storage'] is Map
              ? Map<String, dynamic>.from(data['storage'] as Map)
              : snapshot;
          // storage 膨胀修剪：插件把整页 HTML 缓存进 storage 后，
          // 每轮快照 jsonEncode + payload 回传都跟着膨胀。单值
          // >64KB 的缓存项直接丢弃（下次重新抓），保进程。
          _storage.removeWhere(
              (_, v) => v is String && v.length > 64 * 1024);
          _persistStorage();
          succeeded = true;
          return data['out'];
        }
      }
      throw Exception('插件宿主请求过多（>${maxRounds + _maxCheapRounds} 次），已中止');
    } finally {
      // fresh/reuse 模式 runtime 常驻复用，永不 dispose
      // （见 _keptRuntime 与上方 IIFE 说明）。reuse 失败只清
      // key，下次 call 在同一 runtime 里 IIFE 重跑源码，
      // 状态污染不带过去，也不冒 dispose 后回调闪退的风险。
      if (canReuse) {
        if (!succeeded) _reusedKey = null;
      } else if (!freshRuntimePerRound) {
        try {
          sharedRt.dispose();
        } catch (_) {}
      }
    }
  }
  Future<dynamic> _fulfill(String kind, dynamic a, PluginGuardContext? guard) async {
    switch (kind) {
      case 'fetch':
        return _fetch(a as Map, guard);
      case 'htmlQuery':
        return _htmlQuery(a['html'] as String, a['selector'] as String);
      case 'ecdhCreate':
        return _crypto.ecdhCreate();
      case 'ecdhDerive':
        return _crypto.ecdhDerive(a['handle'], a['serverPub'], a['salt'],
            a['infos'] as List);
      case 'aesGcmEncrypt':
        return _crypto.aesGcmEncrypt(a as Map);
      case 'aesGcmDecrypt':
        return _crypto.aesGcmDecrypt(a as Map);
      case 'md5':
        return _crypto.md5Hex(a as String);
      case 'aesCbcEncrypt':
        return _crypto.aesCbc(a['data'], a['key'], a['iv'], true);
      case 'aesCbcDecrypt':
        return _crypto.aesCbc(a['data'], a['key'], a['iv'], false);
      case 'req':
        return _req(a as Map, guard);
      case 'pdfh':
        return _pdfh(a['html'] as String, a['parse'] as String);
      case 'pdfa':
        return _pdfa(a['html'] as String, a['parse'] as String);
      case 'pd':
        return _pd(a['html'] as String, a['parse'] as String,
            (a['base'] ?? '') as String);
      case 'sha1':
        return cr.sha1.convert(utf8.encode(a as String)).toString();
      case 'sha256':
        return cr.sha256.convert(utf8.encode(a as String)).toString();
      case 'idjHttp':
        return _idjHttp(a as Map, guard);
      case 'idjHash':
        return _idjHash(a as Map);
      case 'idjAes':
        return _idjAes(a as Map);
      case 'idjRandomHex':
        final n = ((a as Map)['n'] as num?)?.toInt() ?? 16;
        final rnd = Random.secure();
        return List.generate(
                n, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0'))
            .join();
      case 'idjGunzip':
        final raw = _b64Tolerant((a as Map)['data']);
        return utf8.decode(GZipCodec().decode(raw), allowMalformed: true);
      case 'lxZlib':
        // LX utils.zlib.inflate/deflate：{op,data:base64} → base64
        // （zlib 格式，非 gzip/raw deflate）。
        final raw = _b64Tolerant((a as Map)['data']);
        final out = a['op'] == 'deflate'
            ? ZLibCodec().encode(raw)
            : ZLibCodec().decode(raw);
        return base64.encode(out);
      case 'idjRsa':
        return _idjRsa(a as Map);
      case 'cttsHttp':
        return _cttsHttp(a as Map, guard);
      case 'rexLog':
        // Rex 模块调试日志（源配置 debug 开时 bootstrap 才发）
        SourceDebugLog.add('${(a as Map)['key'] ?? ''}',
            '${a['line'] ?? ''}');
        return null;
      default:
        throw Exception('未知宿主请求 $kind');
    }
  }

  http.Request _cloneRequest(http.Request orig, Map a) {
    final r = http.Request(orig.method, orig.url)
      ..headers.addAll(orig.headers)
      ..followRedirects = orig.followRedirects
      ..maxRedirects = orig.maxRedirects;
    if (orig.bodyBytes.isNotEmpty) r.bodyBytes = orig.bodyBytes;
    return r;
  }

  /// 错误文案脱敏：去掉 URL 查询串（key/token 等）与裸异常包装，
  /// 界面/日志不再明文显示源的密钥。
  static String _sanitizeError(Object e) {
    var s = '$e';
    s = s.replaceAll(RegExp(r'(https?://[^\s?]+)\?[^\s]*'), r'$1');
    s = s.replaceAll(
        RegExp(r'\b(key|token|api_key|apikey|sign|signature)=[^&\s]*',
            caseSensitive: false),
        r'$1=***');
    s = s.replaceFirst(RegExp(r'^Exception:\s*'), '');
    if (s.length > 300) s = '${s.substring(0, 300)}…';
    return s;
  }

  static bool _isConnectionClosed(Object e) {
    final s = '$e';
    return s.contains('Connection closed') ||
        s.contains('connection closed') ||
        s.contains('Connection reset') ||
        s.contains('connection reset') ||
        s.contains('Broken pipe') ||
        e is SocketException;
  }

  Future<({int status, Map<String, String> headers, List<int> bytes})>
      _fetchBytes(Map a, PluginGuardContext? guard,
          {bool isVerifyRetry = false}) async {
    final method = (a['method'] ?? 'GET') as String;
    final uri = Uri.parse(a['url'] as String);
    // 新域名允许提示：插件请求未声明域名先问用户（对齐 i短剧），
    // 拒绝时抛错由界面提示，不静默空白。
    if (!await PluginGuard.ensureDomain(guard, uri)) {
      throw Exception('已拒绝插件「${guard?.name ?? ''}」访问域名 ${uri.host}');
    }
    // headers 原样透传（保留源给的大小写与值）；同名不同大小写只留
    // 第一个，避免 Dart http 拼出两个 User-Agent 被 WAF 判机器人
    // （FoamGirl 真机 403 的嫌疑之一）。
    final headers = <String, String>{};
    final seen = <String>{};
    (a['headers'] as Map?)?.forEach((k, v) {
      final key = '$k'.trim();
      if (key.isEmpty || !seen.add(key.toLowerCase())) return;
      headers[key] = '$v';
    });
    bool has(String name) => seen.contains(name.toLowerCase());
    final pluginGaveUa = has('User-Agent');
    final pluginGaveAccept = has('Accept');
    // 源没给时补浏览器形态的默认头：Dart HttpClient 默认不发
    // Accept/Accept-Language，只带 UA 的裸请求容易被站点 WAF 403。
    if (!has('User-Agent')) {
      headers['User-Agent'] =
          'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';
    }
    if (!has('Accept')) {
      headers['Accept'] =
          'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8';
    }
    if (!has('Accept-Language')) {
      headers['Accept-Language'] = 'zh-CN,zh;q=0.9,en;q=0.8';
    }
    // iDuanju: cookies 对象拼 Cookie 头（源已给 Cookie 时不覆盖）
    final cookies = a['cookies'] as Map?;
    if (cookies != null && cookies.isNotEmpty && !has('Cookie')) {
      headers['Cookie'] =
          cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
    }
    final req = http.Request(method, uri)..headers.addAll(headers);
    if (a['bodyType'] == 'base64' && a['body'] is String) {
      req.bodyBytes = base64.decode(a['body'] as String);
    } else {
      final body = (a['body'] ?? '') as String;
      // GET/HEAD 空 body 不要写：req.body='' 会让 Dart 带上
      // Content-Type: text/plain 与 Content-Length: 0，形态不像
      // 浏览器，部分站点直接 403。
      final upper = method.toUpperCase();
      if (body.isNotEmpty || (upper != 'GET' && upper != 'HEAD')) {
        req.body = body;
      }
    }
    // drpy req 的 redirect:0 / iDuanju redirect:'manual' 表示不跟随重定向
    if (a['redirect'] == 0 ||
        a['redirect'] == false ||
        a['redirect'] == 'manual') {
      req.followRedirects = false;
    }
    // 注入此前真人验证拿到的 cookie（同根域名），验证过一次后
    // 后续请求直接带上。cf_clearance 与 UA 绑定：同时把 UA
    // 换成验证时的 UA，否则带了 cookie 照样被拦、反复弹窗。
    final saved = await PluginGuard.cookieInfoFor(uri.host);
    if (saved != null) {
      final existing = headers.entries
          .where((e) => e.key.toLowerCase() == 'cookie')
          .map((e) => e.value)
          .firstOrNull;
      headers.removeWhere((k, _) => k.toLowerCase() == 'cookie');
      headers['Cookie'] =
          PluginGuard.mergeCookie(existing ?? '', saved.cookie);
      req.headers
        ..removeWhere((k, _) => k.toLowerCase() == 'cookie')
        ..['Cookie'] = headers['Cookie']!;
      if (saved.ua.isNotEmpty) {
        headers.removeWhere((k, _) => k.toLowerCase() == 'user-agent');
        headers['User-Agent'] = saved.ua;
        req.headers
          ..removeWhere((k, _) => k.toLowerCase() == 'user-agent')
          ..['User-Agent'] = saved.ua;
      }
    }
    // 插件自带超时常写 15000（如短剧剧 timeout:15000），慢站/
    // 验证墙下必超时且报错是裸 TimeoutException。宿主给下限
    // 30 秒、上限 60 秒；超时覆盖响应头+正文全程（旧实现只
    // 管 send，正文流可无限挂）；GET/HEAD 超时自动重试一次。
    // 例外：插件给 <10 秒的是「多镜像逐个试」的单次预算
    // （如 17RIP 每镜像 1.5-6 秒、总 deadline 30 秒），抬到
    // 30 秒会让 10 个尝试叠到 300 秒、逐个弹验证，重放轮次
    // 叠加把进程拖死（点开闪退）。这类短预算原样尊重且不重试。
    final pluginMs =
        ((a['timeoutMs'] ?? a['timeout']) as num?)?.toInt() ?? 30000;
    final shortBudget = pluginMs < 10000;
    final effMs = shortBudget
        ? (pluginMs < 1000 ? 1000 : pluginMs)
        : (pluginMs < 30000 ? 30000 : (pluginMs > 60000 ? 60000 : pluginMs));
    final idempotent = !shortBudget &&
        (method.toUpperCase() == 'GET' || method.toUpperCase() == 'HEAD');
    http.StreamedResponse resp;
    List<int> bytes;
    var attempt = 0;
    final upperMethod = method.toUpperCase();
    while (true) {
      attempt++;
      final attemptStart = DateTime.now();
      http.Client? freshClient;
      try {
        final r = attempt == 1 ? req : _cloneRequest(req, a);
        var client = _sharedClient;
        if (attempt > 1) {
          // 连接被关重试：不用共享 keep-alive 池（服务端已关的
          // 旧连接复用正是 'Connection closed before full header'
          // 的常见成因），换全新连接 + 简单请求头（部分小后端
          // 对浏览器形态 Accept/压缩头直接断连；源自己给的头不动）。
          freshClient = IOClient(HttpClient()
            ..connectionTimeout = const Duration(seconds: 15));
          client = freshClient;
          r.headers['Connection'] = 'close';
          r.headers['Accept-Encoding'] = 'identity';
          if (!pluginGaveAccept) r.headers['Accept'] = '*/*';
          if (attempt > 2 && !pluginGaveUa) {
            r.headers['User-Agent'] =
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
                'AppleWebKit/537.36 (KHTML, like Gecko) '
                'lx-music-desktop/2.6.0 Chrome/120.0.6099.56 '
                'Electron/28.1.0 Safari/537.36';
          }
        }
        resp = await client
            .send(r)
            .timeout(Duration(milliseconds: effMs));
        // 响应体上限 8MB 流式截断：旧实现 toBytes 无界读，
        // 源站回巨型页面/误回视频流时整包进内存，批量检测
        // 多路并发叠加直接 OOM 闪退。插件页面/JSON 远小于此。
        final buf = <int>[];
        final deadline =
            DateTime.now().add(Duration(milliseconds: effMs));
        await for (final chunk in resp.stream
            .timeout(Duration(milliseconds: effMs))) {
          buf.addAll(chunk);
          if (buf.length > 8 * 1024 * 1024) {
            throw Exception('源站响应过大（>8MB），已中止：${uri.host}');
          }
          if (DateTime.now().isAfter(deadline)) {
            throw TimeoutException('read timeout');
          }
        }
        bytes = buf;
        freshClient?.close();
        break;
      } on TimeoutException {
        freshClient?.close();
        if (idempotent && attempt == 1) continue;
        throw Exception(
            '请求超时（${effMs ~/ 1000} 秒，站点响应慢或被验证墙拦）：${uri.host}');
      } catch (e) {
        freshClient?.close();
        // 连接被关/重置：GET/HEAD 换新连接重试（快失败最多 3 次，
        // 慢断连最多 2 次，避免后端已挂时叠加等待）。旧实现只
        // 重试超时，这类错误直接判死，手动重试才偶尔能播。
        final elapsedMs =
            DateTime.now().difference(attemptStart).inMilliseconds;
        final canRetry = (upperMethod == 'GET' || upperMethod == 'HEAD') &&
            _isConnectionClosed(e) &&
            attempt < 3 &&
            !(attempt == 2 && elapsedMs > 8000) &&
            !(shortBudget && attempt >= 2);
        if (canRetry) continue;
        if (_isConnectionClosed(e)) {
          throw Exception(
              '源站连接被关闭（${uri.host}，后端可能已失效，'
              '或拒绝当前网络/代理节点）');
        }
        throw Exception('请求失败（${uri.host}）：${_sanitizeError(e)}');
      }
    }
    final hdrs = <String, String>{};
    resp.headers.forEach((k, v) => hdrs[k.toLowerCase()] = v);
    final result = (status: resp.statusCode, headers: hdrs, bytes: bytes);
    // 真人验证：403/验证码/Cloudflare 特征时先试静默 WebView
    // 通道（此前验证过的同根域名，浏览器自带 HttpOnly 的
    // cf_clearance），不行再弹 WebView 让用户完成验证；
    // 验证后 cookie 重试 + 静默通道兜底，仍被拦则冷却
    // 10 分钟不再弹窗，防无限循环。
    bool challenged(({int status, Map<String, String> headers, List<int> bytes}) r) =>
        PluginGuard.isChallenge(
          status: r.status,
          headers: r.headers,
          bodyText: utf8.decode(r.bytes, allowMalformed: true),
          cloudflareDeclared: guard?.cloudflare ?? false,
        );
    if (!isVerifyRetry && challenged(result)) {
      final silent = await PluginGuard.silentFetch(
          url: uri.toString(),
          method: method,
          headers: headers,
          body: a['body'] is String ? a['body'] as String : '');
      if (silent != null && !challenged(silent)) return silent;
      // 批量检测探针：不弹验证窗，抛明确原因由检测标黄。
      if (PluginGuard.probing) {
        throw Exception('需真人验证：${uri.host}');
      }
      final solved = await PluginGuard.solveChallenge(
        ctx: guard,
        url: uri.toString(),
        method: method,
        headers: headers,
        body: a['body'] is String ? a['body'] as String : '',
      );
      if (solved != null) {
        final fetched = solved.fetched;
        if (fetched != null && !challenged(fetched)) return fetched;
        // 排队期间已验证 / 刚拿到 cookie：Dart 重试一次。
        final retry = await _fetchBytes(a, guard, isVerifyRetry: true);
        if (!challenged(retry)) return retry;
        // Dart 侧仍被拦（TLS 指纹/cf_clearance 读不到）：
        // 走刚保活的静默 WebView 通道。
        final silent2 = await PluginGuard.silentFetch(
            url: uri.toString(),
            method: method,
            headers: headers,
            body: a['body'] is String ? a['body'] as String : '');
        if (silent2 != null && !challenged(silent2)) return silent2;
        PluginGuard.markVerifyFailed(uri.host);
        return retry;
      }
    }
    return result;
  }

  Future<Map<String, dynamic>> _fetch(Map a, PluginGuardContext? guard) async {
    final r = await _fetchBytes(a, guard);
    return {
      'ok': r.status >= 200 && r.status < 300,
      'status': r.status,
      'headers': r.headers,
      // allowMalformed：GBK 等非 UTF-8 页面不至于整请求抛错（内容会乱码，
      // 见 drpy 说明的已知不兼容；buffer=2 时走 _req 的 base64 路径）
      'text': utf8.decode(r.bytes, allowMalformed: true),
    };
  }

  /// drpy req(url,obj) 底层：返回 {content, headers, code}。
  /// 引擎只用 res.content / res.headers（已核查，无 res.url），
  /// withHeaders 由引擎自己拼；buffer=2（toBase64，验证码图）时
  /// content 为 base64。encoding 非 utf-8 暂按 utf8 容错解码。
  Future<Map<String, dynamic>> _req(Map a, PluginGuardContext? guard) async {
    try {
      final r = await _fetchBytes(a, guard);
      final content = (a['buffer'] == 2)
          ? base64.encode(r.bytes)
          : utf8.decode(r.bytes, allowMalformed: true);
      return {'content': content, 'headers': r.headers, 'code': r.status};
    } catch (_) {
      // CatVod req 失败返回空 content，引擎有自己的容错/重试；
      // 抛错会中断整条链且被引擎 catch 吞掉后更难定位
      return {'content': '', 'headers': <String, String>{}, 'code': 0};
    }
  }


  /// 听书插件 host.* HTTP：{status,text,headers,url,setCookie}。
  /// encoding=gb2312/gbk 时按 GBK 解码（charset 包）。
  Future<Map<String, dynamic>> _cttsHttp(Map a, PluginGuardContext? guard) async {
    final r = await _fetchBytes(a, guard);
    final enc = '${a['encoding'] ?? ''}'.toLowerCase();
    String text;
    if (enc.contains('gb')) {
      try {
        text = gbk.decode(r.bytes);
      } catch (_) {
        text = utf8.decode(r.bytes, allowMalformed: true);
      }
    } else {
      text = utf8.decode(r.bytes, allowMalformed: true);
    }
    var setCookie = '';
    final sc = r.headers['set-cookie'];
    if (sc != null && sc.isNotEmpty) {
      setCookie = sc.split(',').map((e) => e.split(';').first.trim()).join('; ');
    }
    return {
      'status': r.status,
      'text': text,
      'headers': r.headers,
      'url': '${a['url'] ?? ''}',
      'setCookie': setCookie,
    };
  }

  /// iDuanju host.http.request：{status, body, headers, url}，
  /// responseType=base64 时 body 为 base64，否则 UTF-8 容错文本。
  /// 最终 URL 拿不到重定向落点时回请求 URL（插件主要用 body/status）。
  Future<Map<String, dynamic>> _idjHttp(Map a, PluginGuardContext? guard) async {
    final r = await _fetchBytes(a, guard);
    return {
      'status': r.status,
      'body': a['responseType'] == 'base64'
          ? base64.encode(r.bytes)
          : utf8.decode(r.bytes, allowMalformed: true),
      'headers': r.headers,
      'url': '${a['url'] ?? ''}',
    };
  }

  /// 容错 base64：标准/url 字母表混用、缺 padding、含空白都认；
  /// key/iv 这类定长字段解码长度不合规时再试 hex。
  Uint8List _b64Tolerant(Object? v, {List<int>? expectLen}) {
    var t = '${v ?? ''}'.trim().replaceAll(RegExp(r'\s'), '');
    if (t.isEmpty) return Uint8List(0);
    var s = t.replaceAll('-', '+').replaceAll('_', '/');
    final rem = s.length % 4;
    if (rem != 0 && rem != 1) s = s.padRight(s.length + (4 - rem), '=');
    Uint8List? dec;
    try {
      dec = base64.decode(s);
    } catch (_) {}
    if (dec != null &&
        (expectLen == null || expectLen.contains(dec.length))) {
      return dec;
    }
    if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(t) && t.length.isEven) {
      final hex = Uint8List.fromList(List.generate(t.length ~/ 2,
          (i) => int.parse(t.substring(i * 2, i * 2 + 2), radix: 16)));
      if (expectLen == null || expectLen.contains(hex.length)) return hex;
    }
    if (dec != null) return dec;
    throw Exception('插件数据编码不正确（不是有效的 base64）');
  }

  /// iDuanju crypto.md5/sha*：入参 base64，返回 base64 摘要。
  String _idjHash(Map a) {
    final bytes = _b64Tolerant(a['data']);
    final digest = switch (a['alg']) {
      'md5' => cr.md5.convert(bytes),
      'sha1' => cr.sha1.convert(bytes),
      'sha512' => cr.sha512.convert(bytes),
      _ => cr.sha256.convert(bytes),
    };
    return base64.encode(digest.bytes);
  }

  /// iDuanju crypto.aes：{op,mode:cbc|ecb|gcm|ctr|cfb|ofb,
  /// key/iv/aad/data 均 base64, padding:'none'|'pkcs7'} → base64。
  /// 兼容修复（SWAG 播放 InvalidCipherTextException）：key/iv/data
  /// 容错 base64url/缺 padding/hex；mode 认 aes-256-gcm 类别名与
  /// 大小写；padding:'pkcs7' 真正补/剥（旧实现忽略，插件若指望
  /// 宿主剥填充会拿到带填充的明文）；GCM 解密试 aad 空/tag 前置
  /// 变体，tagSize 字段认字节/比特。无 padding 约定不变：
  /// CBC/ECB 逐块（LX/Venera 在 JS 侧补/剥 PKCS7）。
  String _idjAes(Map a) {
    final encrypt = '${a['op']}'.toLowerCase() == 'encrypt';
    final key = _b64Tolerant(a['key'], expectLen: [16, 24, 32]);
    final data = _b64Tolerant(a['data']);
    final iv = a['iv'] != null ? _b64Tolerant(a['iv']) : null;
    var mode = '${a['mode'] ?? 'cbc'}'.toLowerCase();
    for (final m in ['gcm', 'cbc', 'ecb', 'ctr', 'cfb', 'ofb']) {
      if (mode.contains(m)) {
        mode = m;
        break;
      }
    }
    final padding = '${a['padding'] ?? 'none'}'.toLowerCase();
    try {
      if (mode == 'gcm') {
        var tagBits = 128;
        final ts = (a['tagSize'] as num?)?.toInt();
        if (ts != null && ts > 0) tagBits = ts <= 16 ? ts * 8 : ts;
        final aad =
            a['aad'] != null ? _b64Tolerant(a['aad']) : Uint8List(0);
        Uint8List run(Uint8List d, Uint8List ad) {
          final cipher = pc.GCMBlockCipher(pc.AESEngine())
            ..init(
                encrypt,
                pc.AEADParameters(pc.KeyParameter(key), tagBits,
                    iv ?? Uint8List(12), ad));
          return cipher.process(d);
        }

        if (encrypt) return base64.encode(run(data, aad));
        final tagBytes = tagBits ~/ 8;
        final variants = <(Uint8List, Uint8List)>[
          (data, aad),
          if (aad.isNotEmpty) (data, Uint8List(0)),
          if (data.length > tagBytes)
            (
              Uint8List.fromList(
                  [...data.sublist(tagBytes), ...data.sublist(0, tagBytes)]),
              aad
            ),
        ];
        Object? lastErr;
        for (final (d, ad) in variants) {
          try {
            return base64.encode(run(d, ad));
          } catch (e) {
            lastErr = e;
          }
        }
        throw Exception(
            '插件数据解密失败（密钥或校验不匹配，源站会话可能已过期）：$lastErr');
      }
      if (mode == 'ctr' || mode == 'cfb' || mode == 'ofb') {
        return base64.encode(
            _aesStream(mode, encrypt, key, iv ?? Uint8List(16), data));
      }
      final usePkcs7 = padding.contains('pkcs');
      if (usePkcs7) {
        final pc.BlockCipher base = mode == 'ecb'
            ? pc.ECBBlockCipher(pc.AESEngine())
            : pc.CBCBlockCipher(pc.AESEngine());
        final cipher =
            pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), base)
              ..init(
                  encrypt,
                  pc.PaddedBlockCipherParameters(
                      mode == 'ecb'
                          ? pc.KeyParameter(key)
                          : pc.ParametersWithIV(
                              pc.KeyParameter(key), iv ?? Uint8List(16)),
                      null));
        return base64.encode(cipher.process(data));
      }
      final pc.BlockCipher cipher;
      if (mode == 'ecb') {
        cipher = pc.ECBBlockCipher(pc.AESEngine())
          ..init(encrypt, pc.KeyParameter(key));
      } else {
        cipher = pc.CBCBlockCipher(pc.AESEngine())
          ..init(
              encrypt,
              pc.ParametersWithIV(
                  pc.KeyParameter(key), iv ?? Uint8List(16)));
      }
      final padded = Uint8List(((data.length + 15) ~/ 16) * 16)
        ..setAll(0, data);
      final out = Uint8List(padded.length);
      for (var i = 0; i < padded.length; i += 16) {
        cipher.processBlock(padded, i, out, i);
      }
      return base64.encode(out);
    } on Exception {
      rethrow;
    } catch (e) {
      throw Exception('插件数据${encrypt ? '加密' : '解密'}失败：$e');
    }
  }

  /// CTR/CFB128/OFB 手工实现（只用 AESEngine 单块加密，
  /// 不依赖 pointycastle 流模式类名，防编译差异）。
  Uint8List _aesStream(
      String mode, bool encrypt, Uint8List key, Uint8List iv, Uint8List data) {
    final engine = pc.AESEngine()..init(true, pc.KeyParameter(key));
    final out = Uint8List(data.length);
    var state = Uint8List(16)
      ..setRange(0, iv.length.clamp(0, 16), iv);
    final ks = Uint8List(16);
    for (var off = 0; off < data.length; off += 16) {
      engine.processBlock(state, 0, ks, 0);
      final n = (data.length - off).clamp(0, 16);
      for (var i = 0; i < n; i++) {
        out[off + i] = data[off + i] ^ ks[i];
      }
      if (mode == 'ctr') {
        for (var i = 15; i >= 0; i--) {
          state[i] = (state[i] + 1) & 0xff;
          if (state[i] != 0) break;
        }
      } else if (mode == 'ofb') {
        state = Uint8List.fromList(ks);
      } else {
        // CFB128：下一块状态 = 本块密文（加密取输出，解密取输入）
        final src = encrypt ? out : data;
        if (n == 16) {
          state = Uint8List.fromList(src.sublist(off, off + 16));
        }
      }
    }
    return out;
  }

  /// iDuanju crypto.rsa：{op:'encrypt',publicKeyPem,data:base64} →
  /// base64。音乐插件（LX 封装）取链时用 RSA PKCS1 v1.5 公钥加密。
  /// PEM 可能是 SubjectPublicKeyInfo 或 PKCS1 两种封装，都解析。
  String _idjRsa(Map a) {
    if (a['op'] != 'encrypt') throw Exception('rsa 只支持 encrypt');
    final pem = '${a['publicKeyPem'] ?? ''}';
    final b64 = pem
        .replaceAll(RegExp(r'-----[^-]+-----'), '')
        .replaceAll(RegExp(r'\s'), '');
    final der = base64.decode(b64);
    final key = _parseRsaPublicKey(der);
    final data = _b64Tolerant(a['data']);
    final cipher = pc.PKCS1Encoding(pc.RSAEngine())
      ..init(true, pc.PublicKeyParameter<pc.RSAPublicKey>(key));
    return base64.encode(cipher.process(data));
  }

  pc.RSAPublicKey _parseRsaPublicKey(Uint8List der) {
    // 极简 DER 解析：只认 SEQUENCE / INTEGER / BIT STRING。
    var pos = 0;
    (int, Uint8List) readTlv() {
      final tag = der[pos++];
      var len = der[pos++];
      if (len & 0x80 != 0) {
        final n = len & 0x7f;
        len = 0;
        for (var i = 0; i < n; i++) {
          len = (len << 8) | der[pos++];
        }
      }
      final value = Uint8List.sublistView(der, pos, pos + len);
      pos += len;
      return (tag, value);
    }

    BigInt toBig(Uint8List b) {
      var v = BigInt.zero;
      for (final x in b) {
        v = (v << 8) | BigInt.from(x);
      }
      return v;
    }

    pc.RSAPublicKey fromPkcs1(Uint8List seq) {
      // seq = SEQUENCE { modulus INTEGER, exponent INTEGER } 的内容区
      var p = 0;
      BigInt readInt() {
        p++; // tag
        var len = seq[p++];
        if (len & 0x80 != 0) {
          final n = len & 0x7f;
          len = 0;
          for (var i = 0; i < n; i++) {
            len = (len << 8) | seq[p++];
          }
        }
        final v = toBig(Uint8List.sublistView(seq, p, p + len));
        p += len;
        return v;
      }

      final modulus = readInt();
      final exponent = readInt();
      return pc.RSAPublicKey(modulus, exponent);
    }

    final (tag, outer) = readTlv();
    if (tag != 0x30) throw Exception('RSA 公钥格式不正确');
    // outer 内第一个元素：SPKI 是 SEQUENCE(算法)，PKCS1 是 INTEGER(模数)
    if (outer.isNotEmpty && outer[0] == 0x02) {
      return fromPkcs1(outer);
    }
    // SPKI：跳过算法 SEQUENCE，取 BIT STRING（首字节为未用位数）
    pos = der.length - outer.length;
    readTlv(); // 算法
    final (bitTag, bitString) = readTlv();
    if (bitTag != 0x03 || bitString.isEmpty) {
      throw Exception('RSA 公钥格式不正确');
    }
    final inner = Uint8List.sublistView(bitString, 1);
    // inner 是完整 PKCS1 SEQUENCE，去掉外层 tag/len 后解析
    var p = 1;
    var len = inner[p++];
    if (len & 0x80 != 0) p += len & 0x7f;
    return fromPkcs1(Uint8List.sublistView(inner, p));
  }

  // 同一 html 片段连续多次查询（每张卡 6 个选择器）复用解析结果，
  // 免得每查一次重解析一遍片段。
  String? _lastQueryHtml;
  dom.Document? _lastQueryDoc;

  List<Map<String, dynamic>> _htmlQuery(String html, String selector) {
    if (_lastQueryHtml != html || _lastQueryDoc == null) {
      _lastQueryHtml = html;
      _lastQueryDoc = html_parser.parse(html);
    }
    final doc = _lastQueryDoc!;
    return doc.querySelectorAll(selector).map((el) => {
          'text': el.text,
          'html': el.innerHtml,
          'attrs': el.attributes.map((k, v) => MapEntry('$k', v)),
        }).toList();
  }

  // ---- drpy pdfh/pdfa/pd 的 Dart 实现（bootstrap 纯 JS 版的回退）----
  // 语法：&& 链式后代选择，末段为 Text/Html/属性名；支持
  // tag/.class/#id/tag.class/[attr=v]、后代空格、> 子代、
  // :eq(n)（含负数）/:first/:last/:lt/:gt。与 JS 版语义保持一致：
  // 中间段取首个命中，pdfa 末段取全部，pdfa 返回 outerHTML 列表。

  dom.Element _pdfRoot(String html) {
    final isDoc = RegExp(r'<(html|body)[\s>]', caseSensitive: false)
        .hasMatch(html);
    if (isDoc) return html_parser.parse(html).documentElement!;
    final frag = html_parser.parseFragment(html);
    final wrap = dom.Element.tag('div');
    wrap.nodes.addAll(frag.nodes.toList());
    return wrap;
  }

  /// package:html 0.15.x 的 Element 没有 matches()，等价实现：
  /// 在父节点范围内 querySelectorAll 后看是否包含自身；
  /// 无父节点（合成 wrap / documentElement）时临时挂到 wrap 下查再摘下。
  bool _elementMatches(dom.Element el, String sel) {
    final parent = el.parent;
    if (parent != null) return parent.querySelectorAll(sel).contains(el);
    final wrap = dom.Element.tag('div');
    wrap.append(el);
    try {
      return wrap.querySelectorAll(sel).contains(el);
    } finally {
      el.remove();
    }
  }

  /// 单段选择器在 roots 范围内查找（位置伪类手动过滤，
  /// package:html 的 querySelectorAll 不支持 :eq 等）。
  List<dom.Element> _pdfQuery(List<dom.Element> roots, String selector,
      {bool includeSelf = false}) {
    var sel = selector.trim();
    final pos = <(String, int)>[];
    sel = sel.replaceAllMapped(
        RegExp(r':(eq|lt|gt)\(\s*(-?\d+)\s*\)'), (m) {
      pos.add((m[1]!, int.parse(m[2]!)));
      return '';
    });
    sel = sel.replaceAllMapped(RegExp(r':(first|last)\b'), (m) {
      pos.add((m[1]!, 0));
      return '';
    });
    sel = sel.trim();
    if (sel.isEmpty) sel = '*';
    final found = <dom.Element>[];
    for (final root in roots) {
      try {
        found.addAll(root.querySelectorAll(sel));
      } catch (_) {
        // 选择器不被 package:html 支持时返回空，不中断整条链
        return [];
      }
      if (includeSelf) {
        try {
          if (_elementMatches(root, sel) && !found.contains(root)) {
            found.insert(0, root);
          }
        } catch (_) {}
      }
    }
    var out = found;
    for (final (type, n) in pos) {
      switch (type) {
        case 'eq':
          final i = n < 0 ? out.length + n : n;
          out = (i >= 0 && i < out.length) ? [out[i]] : [];
        case 'first':
          out = out.take(1).toList();
        case 'last':
          out = out.isEmpty ? [] : [out.last];
        case 'lt':
          out = out.take(n < 0 ? out.length + n : n).toList();
        case 'gt':
          out = out.skip(n < 0 ? out.length + n + 1 : n + 1).toList();
      }
    }
    return out;
  }

  ({List<dom.Element> nodes, String? option}) _pdfFind(
      String html, String parse, bool all) {
    final parts = parse.split('&&').map((s) => s.trim()).toList();
    String? option;
    if (parts.length > 1) option = parts.removeLast();
    var current = [_pdfRoot(html)];
    for (var i = 0; i < parts.length; i++) {
      final step = parts[i].split('--').first.trim();
      if (step.isEmpty) continue;
      if (step == 'body' && current.length == 1) {
        final bodies = _pdfQuery(current, 'body');
        if (bodies.isNotEmpty) current = bodies;
        continue;
      }
      final found = _pdfQuery(current, step, includeSelf: i == 0);
      if (found.isEmpty) return (nodes: [], option: option);
      current = (all && i == parts.length - 1) ? found : [found.first];
    }
    return (nodes: current, option: option);
  }

  String _pdfh(String html, String parse) {
    if (parse.trim().isEmpty) return '';
    final r = _pdfFind(html, parse, false);
    if (r.nodes.isEmpty) return '';
    final el = r.nodes.first;
    final option = r.option;
    if (option == null) return el.outerHtml;
    if (option == 'Text') return el.text;
    if (option == 'Html') return el.innerHtml;
    var v = el.attributes[option.toLowerCase()] ?? '';
    if (option.toLowerCase().contains('style') && v.contains('url(')) {
      final m = RegExp(r'url\((.*?)\)').firstMatch(v);
      if (m != null) v = m[1]!.replaceAll(RegExp(r'''^['"]|['"]$'''), '');
    }
    return v;
  }

  List<String> _pdfa(String html, String parse) {
    if (parse.trim().isEmpty) return [];
    return _pdfFind(html, parse, true)
        .nodes
        .map((e) => e.outerHtml)
        .toList();
  }

  String _pd(String html, String parse, String base) {
    final v = _pdfh(html, parse);
    if (v.isEmpty) return '';
    final httpAt = v.indexOf(RegExp(r'https?://'));
    if (httpAt >= 0) return v.substring(httpAt);
    if (base.isEmpty) return v;
    try {
      return Uri.parse(base).resolve(v).toString();
    } catch (_) {
      return v;
    }
  }
}
