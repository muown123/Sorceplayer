import 'dart:convert';

import 'package:crypto/crypto.dart' as cr;
import 'package:flutter_js/flutter_js.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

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

  Future<dynamic> call({
    required String bootstrap,
    required String pluginCode,
    required String method,
    required Map<String, dynamic> args,
  }) async {
    final snapshot = Map<String, dynamic>.from(_storage);
    final cache = <dynamic>[];
    var cacheBytes = 0;

    final rt = getJavascriptRuntime();
    try {
      // 只 evaluate 一次：宿主桥 + bootstrap + 插件源码。
      final init = '''
var __cacheList = [];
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
$bootstrap
$pluginCode
''';
      final initRes = rt.evaluate(init);
      if (initRes.isError) {
        throw Exception('JS 插件加载失败: ${initRes.stringResult}');
      }

      for (var round = 0; round < _maxRounds; round++) {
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
          // 增量注入新结果，不整包重嵌 cache。
          final pushRes =
              rt.evaluate('__cacheList.push($encoded); __cacheList.length');
          if (pushRes.isError) {
            throw Exception('JS 缓存注入失败: ${pushRes.stringResult}');
          }
          continue;
        }
        if (data['error'] != null) throw Exception(data['error']);
        if (data['done'] != true) throw Exception('插件执行未完成');
        _storage = Map<String, dynamic>.from(data['storage'] ?? {});
        return data['out'];
      }
      throw Exception('插件宿主请求过多（>$_maxRounds）');
    } finally {
      try {
        rt.dispose();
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
    final req = http.Request(method, uri)
      ..headers.addAll(headers)
      ..body = (a['body'] ?? '') as String;
    // drpy req 的 redirect:0 表示不跟随重定向（个别规则要拿 302 头）
    if (a['redirect'] == 0 || a['redirect'] == false) {
      req.followRedirects = false;
    }
    final client = http.Client();
    try {
      final resp = await client.send(req).timeout(
          Duration(milliseconds: (a['timeoutMs'] as num?)?.toInt() ?? 15000));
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
