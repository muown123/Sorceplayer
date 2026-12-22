import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart';

import 'venera_spider.dart';

/// 加密封面本地解密代理（HGhubX manifest.media.imageDecrypt）。
/// 封面 URL 本身是普通 jpg 地址，但字节是 AES-128-CBC/PKCS7 密文，
/// Image.network 直接加载必然失败。本地起 127.0.0.1 随机端口服务：
/// 拉取密文 -> 解密 -> 返回 JPEG，内存缓存解密结果（上限 200 张）。
class CoverProxy {
  static HttpServer? _server;
  static int _port = 0;
  static final _cache = <String, Uint8List>{};

  static Future<void> ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = _server!.port;
    _server!.listen(_handle);
  }

  /// 本地代理根地址（未启动为空串），供 WebHome fm.res 拼图。
  static String get baseUrl => _port == 0 ? '' : 'http://127.0.0.1:$_port';

  /// 把加密封面改写成本地代理地址；未启动时返回原地址。
  static String wrap(String url, String key, String iv) {
    if (url.isEmpty || _port == 0) return url;
    final q = Uri(queryParameters: {'u': url, 'k': key, 'iv': iv}).query;
    return 'http://127.0.0.1:$_port/cover?$q';
  }

  /// Venera 加密图片代理：拉字节 -> 源 onResponse 解密 -> 返回图片。
  static String wrapVeneraImage(
      String url, String sourceId, String comicId, String chapterId,
      Map<String, String> headers) {
    if (url.isEmpty || _port == 0) return url;
    final q = Uri(queryParameters: {
      'u': url,
      'src': sourceId,
      'cid': comicId,
      'ep': chapterId,
      'h': jsonEncode(headers),
    }).query;
    return 'http://127.0.0.1:$_port/vimg?$q';
  }

  static Future<void> _handle(HttpRequest req) async {
    if (req.uri.path == '/vimg') return _handleVenera(req);
    if (req.uri.path == '/img') return _handleImg(req);
    if (req.uri.path == '/pyfetch') return _handlePyFetch(req);
    try {
      final u = req.uri.queryParameters['u'] ?? '';
      final key = req.uri.queryParameters['k'] ?? '';
      final iv = req.uri.queryParameters['iv'] ?? '';
      var bytes = _cache[u];
      if (bytes == null) {
        final resp = await http
            .get(Uri.parse(u))
            .timeout(const Duration(seconds: 15));
        if (resp.statusCode != 200) throw Exception('cover ${resp.statusCode}');
        bytes = _decrypt(resp.bodyBytes, key, iv);
        if (_cache.length >= 200) _cache.remove(_cache.keys.first);
        _cache[u] = bytes;
      }
      req.response.headers.contentType = ContentType('image', 'jpeg');
      req.response.add(bytes);
    } catch (_) {
      req.response.statusCode = 502;
    }
    await req.response.close();
  }

  static Future<void> _handleVenera(HttpRequest req) async {
    try {
      final q = req.uri.queryParameters;
      final u = q['u'] ?? '';
      var bytes = _cache['v:$u'];
      if (bytes == null) {
        final headers = <String, String>{};
        try {
          (jsonDecode(q['h'] ?? '{}') as Map)
              .forEach((k, v) => headers['$k'] = '$v');
        } catch (_) {}
        final resp = await http
            .get(Uri.parse(u), headers: headers)
            .timeout(const Duration(seconds: 20));
        if (resp.statusCode != 200) {
          throw Exception('vimg ${resp.statusCode}');
        }
        final spider = VeneraSpider(id: q['src'] ?? '', name: '');
        final r = await spider.invokeRaw('transformImage', {
          'url': u,
          'id': q['cid'] ?? '',
          'chapterId': q['ep'] ?? '',
          'data': base64Encode(resp.bodyBytes),
        });
        bytes = base64Decode('${(r as Map)['data']}');
        if (_cache.length >= 200) _cache.remove(_cache.keys.first);
        _cache['v:$u'] = bytes;
      }
      req.response.headers.contentType = ContentType('image', 'jpeg');
      req.response.add(bytes);
    } catch (_) {
      req.response.statusCode = 502;
    }
    await req.response.close();
  }

  static Uint8List _decrypt(Uint8List data, String key, String iv) {
    // 已是明文图片（JPEG/PNG 头）则原样返回，兼容未加密封面。
    if (data.length > 3 && data[0] == 0xFF && data[1] == 0xD8) return data;
    if (data.length > 4 && data[0] == 0x89 && data[1] == 0x50) return data;
    final cipher = PaddedBlockCipherImpl(
        PKCS7Padding(), CBCBlockCipher(AESEngine()))
      ..init(
          false,
          PaddedBlockCipherParameters(
              ParametersWithIV(KeyParameter(utf8.encode(key)),
                  utf8.encode(iv)),
              null));
    return cipher.process(data);
  }
}

Future<void> _handleImg(HttpRequest req) async {
    try {
      final u = req.uri.queryParameters['u'] ?? '';
      final headers = <String, String>{};
      try {
        (jsonDecode(req.uri.queryParameters['h'] ?? '{}') as Map)
            .forEach((k, v) => headers['$k'] = '$v');
      } catch (_) {}
      final resp = await http
          .get(Uri.parse(u), headers: headers)
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) throw Exception('img ${resp.statusCode}');
      final ct = resp.headers['content-type'];
      if (ct != null) {
        req.response.headers.contentType = ContentType.parse(ct);
      }
      req.response.add(resp.bodyBytes);
    } catch (_) {
      req.response.statusCode = 502;
    }
    await req.response.close();
  }

/// py 源请求经 Dart 转发：插件 urllib 的 TLS 指纹/DNS 在部分站点
/// （CF 前置）被无响应掐断，浏览器与 Dart http 却能通。宿主把
/// SORCE_PY_FETCH 指向这里，py 侧 POST {url,method,headers,
/// body_b64,timeout}，回 {status,headers,body_b64,url} 或 {error}。
Future<void> _handlePyFetch(HttpRequest req) async {
  Map<String, dynamic> out;
  try {
    final raw = await utf8.decoder.bind(req).join();
    final j = jsonDecode(raw) as Map;
    final url = '${j['url'] ?? ''}';
    final method = ('${j['method'] ?? 'GET'}').toUpperCase();
    final headers = <String, String>{};
    ((j['headers'] as Map?) ?? {}).forEach((k, v) {
      final key = '$k';
      // 转发层自己处理编码/连接，透传会让 http 包解压错乱
      if (!['accept-encoding', 'connection', 'host', 'content-length']
          .contains(key.toLowerCase())) {
        headers[key] = '$v';
      }
    });
    var secs = (j['timeout'] as num?)?.toDouble() ?? 10;
    if (secs < 1) secs = 1;
    if (secs > 20) secs = 20;
    final bodyB64 = '${j['body_b64'] ?? ''}';
    final request = http.Request(method, Uri.parse(url))
      ..headers.addAll(headers)
      ..followRedirects = true
      ..maxRedirects = 5;
    if (bodyB64.isNotEmpty) request.bodyBytes = base64Decode(bodyB64);
    final streamed =
        await request.send().timeout(Duration(milliseconds: (secs * 1000).round()));
    final resp = await http.Response.fromStream(streamed)
        .timeout(Duration(milliseconds: (secs * 1000).round()));
    final bytes = resp.bodyBytes.length > 8388608
        ? resp.bodyBytes.sublist(0, 8388608)
        : resp.bodyBytes;
    out = {
      'status': resp.statusCode,
      'headers': resp.headers,
      'body_b64': base64Encode(bytes),
      'url': '${resp.request?.url ?? url}',
    };
  } catch (e) {
    out = {'error': '$e'};
  }
  req.response.headers.contentType = ContentType('application', 'json');
  req.response.write(jsonEncode(out));
  await req.response.close();
}
