import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// 高清原图下载：单张保存/章节下载/存相册都下原图，不压缩不降分辨率。
///
/// 源给的常是带尺寸/质量参数的缩略图 URL（如 ?w=800&q=80、
/// _thumb.jpg、@672w_378h、imageView2/2/w/800）。这里推导原图
/// 候选 URL 逐个试，下载后校验图片头并解析真实尺寸，
/// 与原 URL 的图比像素面积，取大的那张；推导失败回退原 URL。
/// 带签名参数的 URL 不推导（改了必 403），本地代理（解密图）同理。
class HdImage {
  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  static final _client = http.Client();

  /// 推导原图候选（不含原 URL 本身），按可信度排序，最多 6 个。
  static List<String> originalCandidates(String url) =>
      _candidates(url, 0);

  static List<String> _candidates(String url, int depth) {
    if (!url.startsWith('http') ||
        url.contains('127.0.0.1') ||
        url.contains('localhost')) {
      return const [];
    }
    final uri = Uri.tryParse(url);
    if (uri == null) return const [];
    // 签名 URL：任何改动都会让签名失效，只下原图。
    final q = uri.queryParameters;
    const signKeys = [
      'sign', 'signature', 'token', 'expires', 'expire', 'auth', 'auth_key',
      'key-pair-id', 'policy', 'x-amz-signature', 'x-oss-signature', 'sig',
      'hmac', 'se', 'st', 'sp', 'sv', 'sr',
    ];
    if (q.keys.any((k) => signKeys.contains(k.toLowerCase()))) return const [];

    final out = <String>[];
    void add(String? u) {
      if (u == null || u.isEmpty || u == url || out.contains(u)) return;
      out.add(u);
    }

    // wsrv.nl / images.weserv.nl 图片代理：?url= 里就是原图。
    if (uri.host.contains('weserv.nl') || uri.host.contains('wsrv.nl')) {
      final inner = q['url'];
      if (inner != null && inner.isNotEmpty) {
        add(inner.startsWith('http') ? inner : 'https://$inner');
      }
    }
    // 通用图片代理 ?url=<内层图>（如 FoamGirl 自有 Worker
    // /proxy?url=...webp!320x440）：外层路径看不到内层缩略标记，
    // 必须解包内层推导原图，再包回同一代理（绕 WAF）+ 内层直连兜底。
    // 内层本身已是原图时不加候选，避免与原 URL 重复下载同一张。
    if (depth < 2 &&
        (uri.path.contains('proxy') || uri.host.endsWith('workers.dev'))) {
      final inner = q['url'];
      if (inner != null && inner.startsWith('http')) {
        for (final c in _candidates(inner, depth + 1)) {
          add(uri
              .replace(queryParameters: {...q, 'url': c})
              .toString());
          add(c);
        }
      }
    }
    // Twitter/X：?name=small/medium/large -> name=orig
    if (uri.host.contains('twimg.com') && q.containsKey('name')) {
      add(uri.replace(queryParameters: {...q, 'name': 'orig'}).toString());
    }
    // Googleusercontent：=w800-h600 / =s400 -> =s0（原图）
    if (RegExp(r'=[swh]\d+').hasMatch(uri.path)) {
      add(uri
          .replace(path: uri.path.replaceAll(RegExp(r'=[swh][^/]*$'), '=s0'))
          .toString());
    }
    // 新浪图床：/thumb180/ /mw690/ /orj360/ -> /large/
    if (RegExp(r'/(thumb\d+|mw\d+|orj\d+|bmiddle|small|square)/')
        .hasMatch(uri.path)) {
      add(uri
          .replace(
              path: uri.path.replaceAll(
                  RegExp(r'/(thumb\d+|mw\d+|orj\d+|bmiddle|small|square)/'),
                  '/large/'))
          .toString());
    }

    // 去掉尺寸/质量类查询参数（w/h/width/height/q/quality/resize/...）。
    const dropKeys = {
      'w', 'h', 'width', 'height', 'q', 'quality', 'resize', 'fit', 'crop',
      'thumb', 'thumbnail', 'size', 'scale', 'dpr', 'format', 'fm', 'auto',
      'imageview2', 'imagemogr2', 'x-oss-process', 'image_process',
      'ci-process', 'maxwidth', 'maxheight', 'minwidth', 'minheight',
    };
    if (q.keys.any((k) => dropKeys.contains(k.toLowerCase()))) {
      final kept = <String, String>{
        for (final e in q.entries)
          if (!dropKeys.contains(e.key.toLowerCase())) e.key: e.value,
      };
      add(uri
          .replace(queryParameters: kept.isEmpty ? null : kept)
          .toString());
    }
    // 查询串里嵌的 CDN 处理指令：?imageView2/2/w/800、?x-oss-process=...
    if (RegExp(r'(imageView2|imageMogr2|x-oss-process|image_process)')
        .hasMatch(uri.query)) {
      add(uri.replace(query: '').toString());
    }

    // 路径里的缩略图标记还原：
    // _thumb/-thumb/.thumb、/thumb/ /thumbnail/、WordPress -300x200、
    // B站 @672w_378h_1c、!800x600 / _800x600 尺寸后缀、/w800/ 尺寸段。
    var path = uri.path;
    final origPath = path;
    // 扩展名后的尺寸变体：.webp!320x440（FoamGirl）、.jpg!800x600、
    // .jpg@672w_378h、.jpg_800x600 —— 去掉后缀才是原图。
    // 旧正则只认扩展名前的 !800x600.jpg，FoamGirl 这种漏掉，
    // 下载下来就是 320x440 小图。
    // B站形态 .jpg@1280w_720h_1c.webp：尺寸段后还带转码
    // 扩展名，去掉整段才是原图 .jpg（旧正则漏掉这一形态，
    // 另一条规则只去 @尺寸 会留下 .jpg.webp 双扩展名 404，
    // 高清升级一直失败、封面停在缩略档）。
    path = path.replaceAllMapped(
        RegExp(
            r'(\.[A-Za-z0-9]{2,5})@\d+w(?:_\d+h)?(?:_\d+[a-z])?\.[A-Za-z0-9]{2,5}$'),
        (m) => m.group(1)!);
    path = path.replaceAllMapped(
        RegExp(r'(\.[A-Za-z0-9]{2,5})(?:![^/]*|@\d+w(?:_\d+h)?(?:_\d+[a-z])?|_\d{2,4}x\d{2,4})$'),
        (m) => m.group(1)!);
    path = path.replaceAll(
        RegExp(r'([._-])(thumb|thumbnail|small|mini|preview)(?=\.[A-Za-z0-9]+$)'),
        '');
    path = path.replaceAll(RegExp(r'/(thumbs?|thumbnails?|small)/'), '/');
    path = path.replaceAll(RegExp(r'-\d{2,4}x\d{2,4}(?=\.[A-Za-z0-9]+$)'), '');
    path = path.replaceAll(RegExp(r'@\d+w(_\d+h)?(_\d+[a-z])?(?=\.[A-Za-z0-9]+$)'), '');
    path = path.replaceAll(RegExp(r'[!_]\d{2,4}x\d{2,4}(?=\.[A-Za-z0-9]+$)'), '');
    path = path.replaceAll(RegExp(r'/[wh]\d{2,4}(?=/)'), '');
    path = path.replaceAll(RegExp(r'/\d{2,4}x\d{2,4}(?=/)'), '');
    if (path != origPath) {
      add(uri.replace(path: path).toString());
      // 路径还原 + 去尺寸参数的组合版。
      if (q.isNotEmpty) {
        add(uri.replace(path: path, query: '').toString());
      }
    }
    return out.take(6).toList();
  }

  /// 解析图片真实尺寸（只读文件头，不解码整图）。解析不出返回 (0,0)。
  static ({int width, int height}) dimensions(Uint8List b) {
    try {
      if (b.length < 24) return (width: 0, height: 0);
      // PNG
      if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
        final d = ByteData.sublistView(b);
        return (width: d.getUint32(16), height: d.getUint32(20));
      }
      // GIF
      if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) {
        final d = ByteData.sublistView(b);
        return (width: d.getUint16(6, Endian.little),
            height: d.getUint16(8, Endian.little));
      }
      // BMP
      if (b[0] == 0x42 && b[1] == 0x4D) {
        final d = ByteData.sublistView(b);
        return (width: d.getInt32(18, Endian.little).abs(),
            height: d.getInt32(22, Endian.little).abs());
      }
      // WebP
      if (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
          b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
        final d = ByteData.sublistView(b);
        final fourcc = String.fromCharCodes(b.sublist(12, 16));
        if (fourcc == 'VP8X' && b.length >= 30) {
          int le24(int o) => b[o] | (b[o + 1] << 8) | (b[o + 2] << 16);
          return (width: le24(24) + 1, height: le24(27) + 1);
        }
        if (fourcc == 'VP8L' && b.length >= 25) {
          final v = d.getUint32(21, Endian.little);
          return (width: (v & 0x3FFF) + 1, height: ((v >> 14) & 0x3FFF) + 1);
        }
        if (fourcc == 'VP8 ' && b.length >= 30) {
          return (
            width: d.getUint16(26, Endian.little) & 0x3FFF,
            height: d.getUint16(28, Endian.little) & 0x3FFF
          );
        }
        return (width: 0, height: 0);
      }
      // JPEG：扫 SOF0/SOF2 段
      if (b[0] == 0xFF && b[1] == 0xD8) {
        var i = 2;
        while (i + 9 < b.length) {
          if (b[i] != 0xFF) {
            i++;
            continue;
          }
          final marker = b[i + 1];
          if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) {
            final d = ByteData.sublistView(b);
            return (width: d.getUint16(i + 7), height: d.getUint16(i + 5));
          }
          if (marker == 0xD8 || marker == 0x01 ||
              (marker >= 0xD0 && marker <= 0xD7)) {
            i += 2;
            continue;
          }
          final len = (b[i + 2] << 8) | b[i + 3];
          if (len < 2) break;
          i += 2 + len;
        }
      }
      // AVIF/HEIC：扫 ispe 盒
      for (var i = 0; i + 16 < b.length && i < 4096; i++) {
        if (b[i] == 0x69 && b[i + 1] == 0x73 && b[i + 2] == 0x70 &&
            b[i + 3] == 0x65) {
          final d = ByteData.sublistView(b);
          return (width: d.getUint32(i + 8), height: d.getUint32(i + 12));
        }
      }
    } catch (_) {}
    return (width: 0, height: 0);
  }

  /// 按文件头判断真实格式扩展名（下载落盘用，不信 URL 后缀）。
  static String extOfBytes(Uint8List b, String fallback) {
    if (b.length < 12) return fallback;
    if (b[0] == 0xFF && b[1] == 0xD8) return 'jpg';
    if (b[0] == 0x89 && b[1] == 0x50) return 'png';
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'gif';
    if (b[0] == 0x52 && b[8] == 0x57) return 'webp';
    if (b[0] == 0x42 && b[1] == 0x4D) return 'bmp';
    final brand = String.fromCharCodes(b.sublist(4, 12));
    if (brand.contains('avif')) return 'avif';
    if (brand.contains('heic') || brand.contains('heix')) return 'heic';
    return fallback;
  }

  static bool _isImage(Uint8List b) {
    if (b.length < 12) return false;
    if (b[0] == 0xFF && b[1] == 0xD8) return true;
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E) return true;
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return true;
    if (b[0] == 0x52 && b[1] == 0x49 && b[8] == 0x57) return true;
    if (b[0] == 0x42 && b[1] == 0x4D) return true;
    final brand = String.fromCharCodes(b.sublist(4, 12));
    return brand.contains('avif') ||
        brand.contains('heic') ||
        brand.contains('heix') ||
        brand.contains('mif1');
  }

  static Future<Uint8List?> _get(String url, Map<String, String> headers) async {
    final hdrs = <String, String>{
      'User-Agent': _ua,
      // 不声明 avif/webp 偏好，避免 CDN 转码压缩，要原始字节。
      'Accept': '*/*',
      ...headers,
    };
    if (!hdrs.keys.any((k) => k.toLowerCase() == 'referer')) {
      final u = Uri.tryParse(url);
      if (u != null && u.host.isNotEmpty) {
        hdrs['Referer'] = '${u.scheme}://${u.host}/';
      }
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final resp = await _client
            .get(Uri.parse(url), headers: hdrs)
            .timeout(const Duration(seconds: 30));
        if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) {
          if (resp.statusCode >= 500 || resp.statusCode == 429) continue;
          return null;
        }
        final type = resp.headers['content-type'] ?? '';
        if (type.isNotEmpty &&
            !type.startsWith('image/') &&
            !type.contains('octet-stream')) {
          return null;
        }
        // 防 WAF 的 HTML 拦截页冒充图片。
        if (!_isImage(resp.bodyBytes)) return null;
        return resp.bodyBytes;
      } catch (_) {
        if (attempt == 1) return null;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    return null;
  }

  /// 是否疑似小图（源只给缩略图且没推导出更大原图时提示用户）。
  static bool isSmall(int width, int height) =>
      width > 0 && height > 0 && width < 500 && height < 800;

  /// 下载高清原图：所有推导候选都试，比像素面积取最大，
  /// 不再第一个成功就用（第一个候选可能仍是小变体）。
  /// [compareOriginal] true（单张/存相册）：原 URL 也下并参与比大小；
  /// false（章节批量）：最佳推导图宽>=500 直接用省流量，
  /// 推导图太小或无候选时下原 URL 比大小。返回字节+真实尺寸。
  static Future<({Uint8List bytes, int width, int height, bool upgraded})>
      fetchOriginal(String url, Map<String, String> headers,
          {bool compareOriginal = true}) async {
    final candidates = originalCandidates(url);
    Uint8List? best;
    var bestW = 0;
    var bestH = 0;
    var bestFromCandidate = false;
    void consider(Uint8List b, {bool candidate = false}) {
      final d = dimensions(b);
      final area = d.width * d.height;
      final bestArea = bestW * bestH;
      final better = best == null ||
          (area > 0 || bestArea > 0
              ? area > bestArea
              : b.length > best!.length);
      if (better) {
        best = b;
        bestW = d.width;
        bestH = d.height;
        bestFromCandidate = candidate;
      }
    }

    for (final c in candidates) {
      final b = await _get(c, headers);
      if (b != null) consider(b, candidate: true);
      // 已拿到大图（宽>=1200）不必再试其余候选，省流量。
      if (bestW >= 1200) break;
    }
    final needOriginal = compareOriginal ||
        best == null ||
        (bestW < 500 && best!.length < 60 * 1024);
    if (needOriginal) {
      final original = await _get(url, headers);
      if (original != null) consider(original);
    }
    if (best == null) throw Exception('图片下载失败');
    return (bytes: best!, width: bestW, height: bestH,
        upgraded: bestFromCandidate);
  }
}
