import 'dart:convert';
import 'dart:io' show GZipCodec;
import 'dart:math' show Random;
import 'dart:typed_data' show Uint8List;

import 'package:crypto/crypto.dart' as cr;
import 'package:flutter_js/flutter_js.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;

import 'crypto_host.dart';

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
  final CryptoHost _crypto = CryptoHost();
  Map<String, dynamic> _storage = {};

  static const _maxRounds = 160;
  static const _maxCacheBytes = 16 * 1024 * 1024;
  static const _maxPump = 100;

  // 同一 bridge 的 call 串行执行：detail 预取与用户点播并发跑同一
  // 插件会互相覆盖 storage 快照、重复握手，服务端还可能限流，
  // 表现为获取播放链接失败。排队后预取先完成，点播命中缓存。
  Future<void> _queue = Future.value();

  Future<dynamic> call({
    required String bootstrap,
    required String pluginCode,
    required String method,
    required Map<String, dynamic> args,
    bool freshRuntimePerRound = false,
  }) {
    final run = _queue.then((_) => _callInner(
        bootstrap: bootstrap,
        pluginCode: pluginCode,
        method: method,
        args: args,
        freshRuntimePerRound: freshRuntimePerRound));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<dynamic> _callInner({
    required String bootstrap,
    required String pluginCode,
    required String method,
    required Map<String, dynamic> args,
    // MusicFree 类源有模块级缓存变量（如 ticket），跨重放轮次保留
    // 会跳过宿主调用导致序号错位；每轮新建 runtime 重跑插件源码可避免。
    bool freshRuntimePerRound = false,
  }) async {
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
  if (i < __cacheList.length) return __cacheList[i];
  if (!__pendingNeed) __pendingNeed = {kind: kind, args: a, index: i};
  var e = new Error('__need');
  e.__need = __pendingNeed;
  throw e;
}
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
    s = String(s).replace(/[^A-Za-z0-9+/=]/g, '');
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
$bootstrap
$pluginCode
''';

    // 非 fresh 模式：只 evaluate 一次，cache 增量注入。
    final sharedRt = freshRuntimePerRound ? null : getJavascriptRuntime();
    try {
      if (sharedRt != null) {
        final initRes = sharedRt.evaluate(initCode(const []));
        if (initRes.isError) {
          throw Exception('JS 插件加载失败: ${initRes.stringResult}');
        }
      }

      for (var round = 0; round < _maxRounds; round++) {
        final rt = sharedRt ?? getJavascriptRuntime();
        try {
          if (sharedRt == null) {
            final initRes = rt.evaluate(initCode(cache));
            if (initRes.isError) {
              throw Exception('JS 插件加载失败: ${initRes.stringResult}');
            }
          }
          // 重放一轮：只重置序号/storage，cache 已在 runtime 里。
          final invoke = '''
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
            final doneRes = rt.evaluate('__done');
            if (doneRes.isError || doneRes.stringResult == 'true') break;
            try {
              rt.executePendingJob();
            } catch (_) {
              break;
            }
          }
          final payload = rt.evaluate(
              'JSON.stringify({done:__done, out:(__out===undefined?null:__out), '
              'storage:__storage, '
              'need:__pendingNeed||(__err&&__err.__need)||null, '
              'error:(__err&&!__err.__need&&!__pendingNeed)?String(__err.message||__err):null})');
          if (payload.isError) {
            throw Exception('JS 结果读取失败: ${payload.stringResult}');
          }
          final data =
              jsonDecode(payload.stringResult) as Map<String, dynamic>;

          if (data['need'] != null) {
            final need = data['need'] as Map<String, dynamic>;
            final value = await _fulfill(need['kind'] as String, need['args']);
            final encoded = jsonEncode(value);
            cacheBytes += encoded.length;
            if (cacheBytes > _maxCacheBytes) {
              throw Exception('插件宿主响应过大，已中止');
            }
            cache.add(value);
            if (sharedRt != null) {
              // 增量注入新结果，不整包重嵌 cache。
              final pushRes =
                  rt.evaluate('__cacheList.push($encoded); __cacheList.length');
              if (pushRes.isError) {
                throw Exception('JS 缓存注入失败: ${pushRes.stringResult}');
              }
            }
            continue;
          }
          if (data['error'] != null) throw Exception(data['error']);
          if (data['done'] != true) throw Exception('插件执行未完成');
          _storage = Map<String, dynamic>.from(data['storage'] ?? {});
          return data['out'];
        } finally {
          if (sharedRt == null) {
            try {
              rt.dispose();
            } catch (_) {}
          }
        }
      }
      throw Exception('插件宿主请求过多（>$_maxRounds）');
    } finally {
      try {
        sharedRt?.dispose();
      } catch (_) {}
    }
  }
  Future<dynamic> _fulfill(String kind, dynamic a) async {
    switch (kind) {
      case 'fetch':
        return _fetch(a as Map);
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
        return _req(a as Map);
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
        return _idjHttp(a as Map);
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
        final raw = base64.decode((a as Map)['data'] as String);
        return utf8.decode(GZipCodec().decode(raw), allowMalformed: true);
      case 'idjRsa':
        return _idjRsa(a as Map);
      default:
        throw Exception('未知宿主请求 $kind');
    }
  }

  Future<({int status, Map<String, String> headers, List<int> bytes})>
      _fetchBytes(Map a) async {
    final method = (a['method'] ?? 'GET') as String;
    final uri = Uri.parse(a['url'] as String);
    final headers = <String, String>{};
    (a['headers'] as Map?)?.forEach((k, v) => headers['$k'] = '$v');
    headers.putIfAbsent('User-Agent',
        () => 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36');
    // iDuanju: cookies 对象拼 Cookie 头
    final cookies = a['cookies'] as Map?;
    if (cookies != null && cookies.isNotEmpty) {
      headers['Cookie'] =
          cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
    }
    final req = http.Request(method, uri)..headers.addAll(headers);
    if (a['bodyType'] == 'base64' && a['body'] is String) {
      req.bodyBytes = base64.decode(a['body'] as String);
    } else {
      req.body = (a['body'] ?? '') as String;
    }
    // drpy req 的 redirect:0 / iDuanju redirect:'manual' 表示不跟随重定向
    if (a['redirect'] == 0 ||
        a['redirect'] == false ||
        a['redirect'] == 'manual') {
      req.followRedirects = false;
    }
    final client = http.Client();
    try {
      final resp = await client.send(req).timeout(
          Duration(milliseconds: ((a['timeoutMs'] ?? a['timeout']) as num?)?.toInt() ?? 15000));
      final bytes = await resp.stream.toBytes();
      final hdrs = <String, String>{};
      resp.headers.forEach((k, v) => hdrs[k.toLowerCase()] = v);
      return (status: resp.statusCode, headers: hdrs, bytes: bytes);
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> _fetch(Map a) async {
    final r = await _fetchBytes(a);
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
  Future<Map<String, dynamic>> _req(Map a) async {
    try {
      final r = await _fetchBytes(a);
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


  /// iDuanju host.http.request：{status, body, headers, url}，
  /// responseType=base64 时 body 为 base64，否则 UTF-8 容错文本。
  /// 最终 URL 拿不到重定向落点时回请求 URL（插件主要用 body/status）。
  Future<Map<String, dynamic>> _idjHttp(Map a) async {
    final r = await _fetchBytes(a);
    return {
      'status': r.status,
      'body': a['responseType'] == 'base64'
          ? base64.encode(r.bytes)
          : utf8.decode(r.bytes, allowMalformed: true),
      'headers': r.headers,
      'url': '${a['url'] ?? ''}',
    };
  }

  /// iDuanju crypto.md5/sha*：入参 base64，返回 base64 摘要。
  String _idjHash(Map a) {
    final bytes = base64.decode(a['data'] as String);
    final digest = switch (a['alg']) {
      'md5' => cr.md5.convert(bytes),
      'sha1' => cr.sha1.convert(bytes),
      'sha512' => cr.sha512.convert(bytes),
      _ => cr.sha256.convert(bytes),
    };
    return base64.encode(digest.bytes);
  }

  /// iDuanju crypto.aes：{op,mode:cbc|gcm,key/iv/aad/data 均 base64,
  /// padding:'none'} → base64。CBC 无填充逐块处理（数据须 16 对齐，
  /// 不齐时尾部零填充）；GCM 密文含末尾 16B tag。
  String _idjAes(Map a) {
    final encrypt = a['op'] == 'encrypt';
    final key = base64.decode(a['key'] as String);
    final data = base64.decode(a['data'] as String);
    final iv = a['iv'] != null ? base64.decode(a['iv'] as String) : null;
    if (a['mode'] == 'gcm') {
      final cipher = pc.GCMBlockCipher(pc.AESEngine())
        ..init(
            encrypt,
            pc.AEADParameters(pc.KeyParameter(key), 128,
                iv ?? Uint8List(12),
                a['aad'] != null
                    ? base64.decode(a['aad'] as String)
                    : Uint8List(0)));
      return base64.encode(cipher.process(data));
    }
    final cipher = pc.CBCBlockCipher(pc.AESEngine())
      ..init(
          encrypt,
          pc.ParametersWithIV(
              pc.KeyParameter(key), iv ?? Uint8List(16)));
    final padded = Uint8List(((data.length + 15) ~/ 16) * 16)
      ..setAll(0, data);
    final out = Uint8List(padded.length);
    for (var i = 0; i < padded.length; i += 16) {
      cipher.processBlock(padded, i, out, i);
    }
    return base64.encode(out);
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
    final data = base64.decode(a['data'] as String);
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

  List<Map<String, dynamic>> _htmlQuery(String html, String selector) {
    final doc = html_parser.parse(html);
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
