import 'dart:convert';

import 'package:flutter_js/flutter_js.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import 'crypto_host.dart';

/// JS 插件重放桥（replay bridge）。
///
/// HGhubX 插件的 host.fetch / host.crypto / host.htmlQuery 都是同步接口，
/// 而 flutter_js 的 JS→Dart 通道（sendMessage）是异步的、无法同步返回。
/// 方案：宿主函数在 JS 侧先查缓存，未命中就抛 {__need}；Dart 捕获后
/// 异步完成该请求（HTTP/crypto/htmlQuery）、写入缓存，然后从头重放
/// 整个插件调用。storage 用快照事务：每次重放从同一快照开始，
/// 成功后才提交，避免 seq 等状态在重放中漂移。
/// 代价：一次调用要重放 N+1 次（N=宿主请求数），34KB 插件单次 evaluate
/// 是毫秒级，列表/详情/播放的请求数个位数，可接受；popularAuthors
/// 这类几十个请求的接口会慢，界面层不主动调用它。
class JsBridge {
  final CryptoHost _crypto = CryptoHost();
  Map<String, dynamic> _storage = {};

  /// 执行一次插件调用。[bootstrap] 是注入 host/WeBox 并定义 __call 的 JS，
  /// [pluginCode] 是插件源码，[method]/[args] 是要调用的方法。
  /// 返回插件方法的 JSON 结果。
  Future<dynamic> call({
    required String bootstrap,
    required String pluginCode,
    required String method,
    required Map<String, dynamic> args,
  }) async {
    final cache = <String, dynamic>{};
    final snapshot = Map<String, dynamic>.from(_storage);
    for (var round = 0; round < 200; round++) {
      final rt = getJavascriptRuntime();
      try {
        final script = '''
var __cache = ${jsonEncode(cache)};
var __storage = ${jsonEncode(snapshot)};
var __need = null;
function __hostCall(kind, a) {
  var key = kind + ':' + JSON.stringify(a);
  if (Object.prototype.hasOwnProperty.call(__cache, key)) return __cache[key];
  var e = new Error('__need'); e.__need = {kind: kind, args: a, key: key}; throw e;
}
$bootstrap
$pluginCode
var __out = null, __err = null, __done = false;
try {
  var __r = __call(${jsonEncode(method)}, ${jsonEncode(args)});
  if (__r && typeof __r.then === 'function') {
    __r.then(function(v){ __out = v; __done = true; },
             function(e){ __err = e; __done = true; });
  } else { __out = __r; __done = true; }
} catch (e) { __err = e; __done = true; }
''';
        var res = rt.evaluate(script);
        if (res.isError) throw Exception('JS 执行失败: ${res.stringResult}');
        // 泵微任务队列，等 async 插件函数落定（WeBox 是 async 的）。
        for (var i = 0; i < 50; i++) {
          final done = rt.evaluate('__done').stringResult;
          if (done == 'true') break;
          rt.executePendingJob();
        }
        final payload = rt.evaluate(
            'JSON.stringify({done:__done, out:__out, storage:__storage, '
            'need:(__err&&__err.__need)||null, '
            'error:__err?String(__err.message||__err):null})');
        if (payload.isError) {
          throw Exception('JS 结果读取失败: ${payload.stringResult}');
        }
        final data = jsonDecode(payload.stringResult) as Map<String, dynamic>;
        if (data['need'] != null) {
          final need = data['need'] as Map<String, dynamic>;
          cache[need['key']] = await _fulfill(
              need['kind'] as String, need['args']);
          continue; // 重放
        }
        if (data['error'] != null) throw Exception(data['error']);
        if (data['done'] != true) throw Exception('插件执行未完成');
        _storage = Map<String, dynamic>.from(data['storage'] ?? {});
        return data['out'];
      } finally {
        rt.dispose();
      }
    }
    throw Exception('插件宿主请求过多（>200）');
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
      default:
        throw Exception('未知宿主请求 $kind');
    }
  }

  Future<Map<String, dynamic>> _fetch(Map a) async {
    final method = (a['method'] ?? 'GET') as String;
    final uri = Uri.parse(a['url'] as String);
    final headers = <String, String>{};
    (a['headers'] as Map?)?.forEach((k, v) => headers['$k'] = '$v');
    headers.putIfAbsent('User-Agent',
        () => 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36');
    final req = http.Request(method, uri)
      ..headers.addAll(headers)
      ..body = (a['body'] ?? '') as String;
    final resp = await http.Client()
        .send(req)
        .timeout(Duration(milliseconds: (a['timeoutMs'] as num?)?.toInt() ?? 15000));
    final text = await resp.stream.bytesToString();
    final hdrs = <String, String>{};
    resp.headers.forEach((k, v) => hdrs[k.toLowerCase()] = v);
    return {
      'ok': resp.statusCode >= 200 && resp.statusCode < 300,
      'status': resp.statusCode,
      'headers': hdrs,
      'text': text,
    };
  }

  List<Map<String, dynamic>> _htmlQuery(String html, String selector) {
    final doc = html_parser.parse(html);
    return doc.querySelectorAll(selector).map((el) => {
          'text': el.text,
          'html': el.innerHtml,
          'attrs': el.attributes.map((k, v) => MapEntry('$k', v)),
        }).toList();
  }
}
