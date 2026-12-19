import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// HLS 前置广告去除：本地代理 + playlist 改写。
///
/// 检测规则（保守，宁可不删不可误删正片）：
/// playlist 开头（累计 ≤90 秒）出现 #EXT-X-DISCONTINUITY 分隔的
/// 前置段，且该段 segment 的 host 与主体段 host 不同（或路径首段
/// 明显不同）时，删除该前置段；多个广告段连续出现时逐段判断。
/// 无 discontinuity 或同 host 同路径前缀一律原样透传。
/// mp4 等直链无法切段，不处理。
class HlsStripResult {
  final String text;
  final double strippedSeconds;
  final int removedSegments;
  const HlsStripResult(this.text, this.strippedSeconds, this.removedSegments);
  bool get stripped => removedSegments > 0;
}

class _Seg {
  final List<String> tags; // EXTINF/KEY/MAP/DISCONTINUITY 等前置标签
  final String uri;
  final double duration;
  final bool discontinuityBefore;
  _Seg(this.tags, this.uri, this.duration, this.discontinuityBefore);
}

String _abs(String base, String uri) {
  try {
    return Uri.parse(base).resolve(uri).toString();
  } catch (_) {
    return uri;
  }
}

String _hostOf(String url) => Uri.tryParse(url)?.host ?? '';

String _pathHead(String url) {
  final seg = Uri.tryParse(url)?.pathSegments ?? const <String>[];
  return seg.isEmpty ? '' : seg.first;
}

/// 改写 playlist：去前置广告 + segment/密钥/子清单 URL 绝对化。
/// [variantWrapper] 非空时 master 的 variant URL 经它包装（走代理递归）。
HlsStripResult stripPreRollAds(String playlist, String baseUrl,
    {String Function(String url)? variantWrapper}) {
  final lines = playlist.split('\n').map((l) => l.trimRight()).toList();
  final isMaster = lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'));

  if (isMaster) {
    // master：只改写 variant / EXT-X-MEDIA 的 URI，不删段。
    final out = <String>[];
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (line.startsWith('#EXT-X-MEDIA') && line.contains('URI="')) {
        line = line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
          final abs = _abs(baseUrl, m.group(1)!);
          return 'URI="${variantWrapper?.call(abs) ?? abs}"';
        });
        out.add(line);
        continue;
      }
      out.add(line);
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        // 下一行非注释是 variant 地址
        for (var j = i + 1; j < lines.length; j++) {
          final sub = lines[j].trim();
          if (sub.isEmpty || sub.startsWith('#')) continue;
          final abs = _abs(baseUrl, sub);
          lines[j] = variantWrapper?.call(abs) ?? abs;
          break;
        }
      }
    }
    return HlsStripResult(out.join('\n'), 0, 0);
  }

  // media playlist：拆 header / segments / footer
  final header = <String>[];
  final segs = <_Seg>[];
  final footer = <String>[];
  var pendingTags = <String>[];
  var pendingDur = 0.0;
  var pendingDisc = false;
  var seenSeg = false;
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (!line.startsWith('#')) {
      segs.add(_Seg(pendingTags, _abs(baseUrl, line), pendingDur, pendingDisc));
      pendingTags = [];
      pendingDur = 0;
      pendingDisc = false;
      seenSeg = true;
      continue;
    }
    if (line.startsWith('#EXT-X-ENDLIST')) {
      footer.add(line);
      continue;
    }
    if (!seenSeg &&
        !line.startsWith('#EXTINF') &&
        !line.startsWith('#EXT-X-DISCONTINUITY') &&
        !line.startsWith('#EXT-X-KEY') &&
        !line.startsWith('#EXT-X-MAP') &&
        !line.startsWith('#EXT-X-BYTERANGE') &&
        !line.startsWith('#EXT-X-PROGRAM-DATE-TIME')) {
      header.add(line);
      continue;
    }
    if (line.startsWith('#EXTINF')) {
      pendingDur =
          double.tryParse(line.substring(8).split(',').first) ?? 0;
    }
    if (line == '#EXT-X-DISCONTINUITY') pendingDisc = true;
    pendingTags.add(line);
  }
  if (segs.isEmpty) return HlsStripResult(playlist, 0, 0);

  // 按 discontinuity 分组，逐组判断开头广告段
  var start = 0;
  var strippedSec = 0.0;
  while (true) {
    // 找下一组起点（第一个 discontinuityBefore 的段，跳过 start 本身）
    var next = -1;
    for (var i = start + 1; i < segs.length; i++) {
      if (segs[i].discontinuityBefore) {
        next = i;
        break;
      }
    }
    if (next < 0) break;
    final group = segs.sublist(start, next);
    final rest = segs.sublist(next);
    final groupDur = group.fold(0.0, (a, s) => a + s.duration);
    if (strippedSec + groupDur > 90 || groupDur <= 0) break;
    final groupHosts = group.map((s) => _hostOf(s.uri)).toSet();
    final restHosts = rest.map((s) => _hostOf(s.uri)).toSet();
    final hostDiff = groupHosts.intersection(restHosts).isEmpty;
    final groupHeads = group.map((s) => _pathHead(s.uri)).toSet();
    final restHeads = rest.map((s) => _pathHead(s.uri)).toSet();
    final pathDiff = groupHeads.intersection(restHeads).isEmpty &&
        groupHeads.every((h) => h.isNotEmpty) &&
        restHeads.every((h) => h.isNotEmpty);
    if (!hostDiff && !pathDiff) break;
    // 广告段确认，删除整组，继续看下一组
    strippedSec += groupDur;
    start = next;
  }

  final kept = segs.sublist(start);
  final removed = start;

  // 生效中的 KEY/MAP：被删段里最后出现的，若保留段首段没自带要补回
  String? lastKey, lastMap;
  for (var i = 0; i < start; i++) {
    for (final t in segs[i].tags) {
      if (t.startsWith('#EXT-X-KEY')) lastKey = t;
      if (t.startsWith('#EXT-X-MAP')) lastMap = t;
    }
  }

  String rewriteTagUri(String tag) => tag.replaceAllMapped(
        RegExp(r'URI="([^"]+)"'),
        (m) => 'URI="${_abs(baseUrl, m.group(1)!)}"',
      );

  final out = <String>[];
  for (final h in header) {
    if (h.startsWith('#EXT-X-DISCONTINUITY-SEQUENCE')) {
      if (removed == 0) out.add(h);
      continue; // 删了段就去掉，避免序号错位
    }
    if (h.startsWith('#EXT-X-MEDIA-SEQUENCE') && removed > 0) {
      final n = int.tryParse(h.split(':').last.trim()) ?? 0;
      out.add('#EXT-X-MEDIA-SEQUENCE:${n + removed}');
      continue;
    }
    out.add(h);
  }
  for (var i = 0; i < kept.length; i++) {
    final seg = kept[i];
    var tags = seg.tags;
    if (i == 0 && removed > 0) {
      // 首段的 discontinuity 标签去掉，补生效 KEY/MAP
      tags = tags.where((t) => t != '#EXT-X-DISCONTINUITY').toList();
      final hasKey = tags.any((t) => t.startsWith('#EXT-X-KEY'));
      final hasMap = tags.any((t) => t.startsWith('#EXT-X-MAP'));
      tags = [
        if (!hasKey && lastKey != null) lastKey,
        if (!hasMap && lastMap != null) lastMap,
        ...tags,
      ];
    }
    for (final t in tags) {
      out.add(
          (t.startsWith('#EXT-X-KEY') || t.startsWith('#EXT-X-MAP'))
              ? rewriteTagUri(t)
              : t);
    }
    out.add(seg.uri);
  }
  out.addAll(footer);
  return HlsStripResult(out.join('\n'), strippedSec, removed);
}

/// 本地 HLS 代理：prepare() 预拉 playlist 去广告并缓存，
/// 返回代理地址；variant 子清单经代理递归处理。
class HlsProxy {
  static HttpServer? _server;
  static int _port = 0;
  static final _cache = <String, ({String text, Map<String, String> headers})>{};

  /// keep-alive 客户端：清单/分片复用连接，省 TLS 握手。
  static final _client = http.Client();

  /// prepare 结果短缓存：切清晰度/重进同一集不重复拉清单探测。
  static final _prepareCache =
      <String, ({({String url, double strippedSeconds, List<(String, String)> qualities}) result, int expiryMs})>{};

  /// 分片缓存（仅去广告代理模式）：seek 回看命中缓存不重下。
  static final _segCache = <String, Uint8List>{};
  static int _segCacheBytes = 0;
  static const _segCacheCap = 96 * 1024 * 1024;
  static final _segInflight = <String>{};

  /// 每份清单的分片顺序，用于预取下一分片。
  static final _playlistSegs = <String, List<String>>{};

  // 网速实测：经本地代理下载的真实字节（清单/分片/直链转发），
  // 播放页左上角显示。直连源站时代理无字节，播放页改用缓冲估算。
  static int _netBytesTotal = 0;
  static final _netSamples = <(int, int)>[]; // (毫秒, 累计字节)
  static void _recordBytes(int n) {
    if (n <= 0) return;
    _netBytesTotal += n;
    final now = DateTime.now().millisecondsSinceEpoch;
    _netSamples.add((now, _netBytesTotal));
    while (_netSamples.length > 2 && now - _netSamples.first.$1 > 4000) {
      _netSamples.removeAt(0);
    }
  }

  /// 近 3 秒代理下载速率（字节/秒），无数据返回 0。
  static double bytesPerSecond() {
    if (_netSamples.length < 2) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    while (_netSamples.length > 2 && now - _netSamples.first.$1 > 4000) {
      _netSamples.removeAt(0);
    }
    final first = _netSamples.first;
    final last = _netSamples.last;
    // 最后一笔已是 3 秒前：视为已停下，不拿旧速率冒充
    if (now - last.$1 > 3000) return 0;
    final dt = (last.$1 - first.$1) / 1000.0;
    if (dt < 0.3) return 0;
    return (last.$2 - first.$2) / dt;
  }

  /// master 清单解析出的流信息（编码/分辨率/帧率/码率），按原地址存。
  static final _streamInfo = <String, String>{};
  static String? streamInfoFor(String url) => _streamInfo[url];

  static void _parseStreamInfo(String masterText, String url) {
    var bestBw = -1;
    String? best;
    for (final raw in masterText.split('\n')) {
      final line = raw.trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
      final bw = int.tryParse(
              RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1) ?? '') ??
          0;
      if (bw < bestBw) continue;
      final codecs =
          RegExp(r'CODECS="([^"]+)"').firstMatch(line)?.group(1) ?? '';
      final codec = codecs.contains('hvc1') || codecs.contains('hev1')
          ? 'HEVC'
          : codecs.contains('av01')
              ? 'AV1'
              : codecs.contains('avc1')
                  ? 'H264'
                  : '';
      final res = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
      final fps =
          RegExp(r'FRAME-RATE=([\d.]+)').firstMatch(line)?.group(1);
      final parts = <String>[
        'HW',
        if (codec.isNotEmpty) codec,
        if (res != null) '${res.group(2)}P',
        if (fps != null) '${double.tryParse(fps)?.round() ?? fps}FPS',
        if (bw > 0) '${(bw / 1000).round()}kbps',
      ];
      if (parts.length > 1) {
        bestBw = bw;
        best = parts.join('  ');
      }
    }
    if (best != null) {
      if (_streamInfo.length >= 20) _streamInfo.remove(_streamInfo.keys.first);
      _streamInfo[url] = best;
    }
  }

  static bool isHls(String url) =>
      url.toLowerCase().split('?').first.endsWith('.m3u8') ||
      url.toLowerCase().contains('.m3u8');

  static Future<void> _ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = _server!.port;
    _server!.listen(_handle);
  }

  static String _wrap(String url, Map<String, String> headers) {
    final q = Uri(queryParameters: {
      'u': url,
      if (headers.isNotEmpty) 'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
    }).query;
    return 'http://127.0.0.1:$_port/hls?$q';
  }

  /// 给外部原生播放器（PiP 第二播放器）用的地址：它带不了自定义
  /// headers，HLS 一律经本地代理（代理带 headers 拉清单/分片），
  /// 非 HLS 直链有 headers 时经 /media 流式代理转发（带 Range），
  /// 无 headers 直连原地址。已是代理地址时原样返回。
  static Future<String> wrapForExternalPlayer(
      String url, Map<String, String> headers) async {
    if (url.startsWith('http://127.0.0.1:')) return url;
    if (!isHls(url) && headers.isEmpty) return url;
    await _ensureStarted();
    if (isHls(url)) return _wrap(url, headers);
    final q = Uri(queryParameters: {
      'u': url,
      'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
    }).query;
    return 'http://127.0.0.1:$_port/media?$q';
  }

  static String _wrapSeg(String url, Map<String, String> headers) {
    final q = Uri(queryParameters: {
      'u': url,
      if (headers.isNotEmpty) 'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
    }).query;
    return 'http://127.0.0.1:$_port/seg?$q';
  }

  /// 预处理：拉 playlist、去广告、缓存。返回 (播放地址, 去掉的广告秒数,
  /// 清晰度档位)。档位顺带从已拉到的 master 解析，播放器不用再拉一遍。
  /// 只有真去掉广告段才返回本地代理地址；无广告/任何失败都回退
  /// 原地址直连、秒数 0。
  static Future<
      ({
        String url,
        double strippedSeconds,
        List<(String, String)> qualities
      })> prepare(String url, Map<String, String> headers) async {
    const empty = <(String, String)>[];
    if (!isHls(url)) return (url: url, strippedSeconds: 0.0, qualities: empty);
    final now = DateTime.now().millisecondsSinceEpoch;
    final hit = _prepareCache[url];
    if (hit != null && hit.expiryMs > now) return hit.result;
    try {
      await _ensureStarted();
      final result = await _fetchAndStrip(url, headers);
      var stripped = result.strippedSeconds;
      var probeFailed = false;
      var qualities = empty;
      if (result.text.contains('#EXT-X-STREAM-INF')) {
        qualities = _parseQualities(result.text);
        if (stripped == 0) {
          // master：探最高码率 variant 判断是否有广告段（只为提示文案）
          final variant = _topVariant(result.text);
          if (variant != null) {
            try {
              final sub = await _fetchAndStrip(variant, headers);
              stripped = sub.strippedSeconds;
            } catch (_) {
              // 探测失败不等于没广告：结果不进缓存，播放时重试探测，
              // 免得详情页预解析一次超时就 2 分钟内直连播广告
              probeFailed = true;
            }
          }
        }
      }
      // 没去掉广告就不走代理：直连原地址（Build #22 回归修复，
      // AVPlayer 连 127.0.0.1 本地代理会被 ATS 拦，绝大多数源
      // 本来就没有前置广告段，没必要冒这个险）。
      final out = stripped <= 0
          ? (url: url, strippedSeconds: 0.0, qualities: qualities)
          : (url: _wrap(url, headers), strippedSeconds: stripped, qualities: qualities);
      if (!probeFailed) {
        if (_prepareCache.length >= 20) {
          _prepareCache.remove(_prepareCache.keys.first);
        }
        _prepareCache[url] = (result: out, expiryMs: now + 120000);
      }
      return out;
    } catch (_) {
      return (url: url, strippedSeconds: 0.0, qualities: empty);
    }
  }

  /// 从已改写的 master 文本解析档位（variant 行是代理地址，解 u 参数）。
  static List<(String, String)> _parseQualities(String masterText) {
    final lines = masterText.split('\n');
    final result = <(String, String)>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
      final res = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(line);
      final bw = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
      final label = res != null
          ? '${res.group(1)}p'
          : bw != null
              ? '${(int.parse(bw.group(1)!) / 1000000).toStringAsFixed(1)}Mbps'
              : '档位${result.length + 1}';
      for (var j = i + 1; j < lines.length; j++) {
        final sub = lines[j].trim();
        if (sub.isEmpty || sub.startsWith('#')) continue;
        final u = Uri.tryParse(sub)?.queryParameters['u'];
        result.add((label, u ?? sub));
        break;
      }
    }
    if (result.length > 1) result.sort((a, b) => b.$1.compareTo(a.$1));
    return result.length > 1 ? result : const [];
  }

  static String? _topVariant(String masterText) {
    // 已改写：variant 行是代理地址，解出 u 参数
    final lines = masterText.split('\n');
    var bestBw = -1;
    String? best;
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
      final bw = int.tryParse(
              RegExp(r'BANDWIDTH=(\d+)').firstMatch(lines[i])?.group(1) ??
                  '') ??
          0;
      for (var j = i + 1; j < lines.length; j++) {
        final sub = lines[j].trim();
        if (sub.isEmpty || sub.startsWith('#')) continue;
        if (bw >= bestBw) {
          bestBw = bw;
          final u = Uri.tryParse(sub)?.queryParameters['u'];
          best = u ?? sub;
        }
        break;
      }
    }
    return best;
  }

  static Future<HlsStripResult> _fetchAndStrip(
      String url, Map<String, String> headers) async {
    final resp = await _client
        .get(Uri.parse(url), headers: headers)
        .timeout(const Duration(seconds: 7));
    if (resp.statusCode != 200) throw Exception('playlist ${resp.statusCode}');
    _recordBytes(resp.bodyBytes.length);
    if (resp.body.contains('#EXT-X-STREAM-INF')) {
      _parseStreamInfo(resp.body, url);
    }
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    if (!body.contains('#EXTM3U')) throw Exception('不是 m3u8');
    var result = stripPreRollAds(body, url,
        variantWrapper: (u) => _wrap(u, headers));
    if (result.stripped && !result.text.contains('#EXT-X-BYTERANGE')) {
      // 去广告模式下分片也经代理：缓存 + 预取，seek 回看不重下。
      // BYTERANGE 分片同 URI 不同区间，包装会丢区间信息，保持直连。
      final segs = <String>[];
      final rewritten = result.text.split('\n').map((line) {
        final t = line.trim();
        if (t.isEmpty || t.startsWith('#')) return line;
        segs.add(t);
        return _wrapSeg(t, headers);
      }).join('\n');
      _playlistSegs[url] = segs;
      result = HlsStripResult(rewritten, result.strippedSeconds, result.removedSegments);
    }
    if (_cache.length >= 50) _cache.remove(_cache.keys.first);
    _cache[url] = (text: result.text, headers: headers);
    return result;
  }

  static Future<void> _handle(HttpRequest req) async {
    try {
      final u = req.uri.queryParameters['u'] ?? '';
      if (req.uri.path == '/seg') {
        await _handleSeg(req, u);
        return;
      }
      if (req.uri.path == '/media') {
        await _handleMedia(req, u);
        return;
      }
      var headers = <String, String>{};
      final h = req.uri.queryParameters['h'];
      if (h != null && h.isNotEmpty) {
        headers = (jsonDecode(utf8.decode(base64Url.decode(h))) as Map)
            .map((k, v) => MapEntry('$k', '$v'));
      }
      var cached = _cache[u];
      if (cached == null) {
        await _fetchAndStrip(u, headers);
        cached = _cache[u];
      }
      req.response.headers.contentType =
          ContentType('application', 'vnd.apple.mpegurl');
      req.response.headers.set('x-sorce-ads-stripped', '1');
      req.response.write(cached!.text);
    } catch (_) {
      req.response.statusCode = 502;
    }
    await req.response.close();
  }

  static Future<Uint8List> _fetchSeg(String url, Map<String, String> headers) async {
    final hit = _segCache.remove(url);
    if (hit != null) {
      _segCache[url] = hit; // LRU 触摸
      return hit;
    }
    final resp = await _client
        .get(Uri.parse(url), headers: headers)
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) throw Exception('seg ${resp.statusCode}');
    final bytes = resp.bodyBytes;
    _recordBytes(bytes.length);
    if (bytes.length <= _segCacheCap) {
      while (_segCacheBytes + bytes.length > _segCacheCap &&
          _segCache.isNotEmpty) {
        final k = _segCache.keys.first;
        _segCacheBytes -= _segCache.remove(k)!.length;
      }
      _segCache[url] = bytes;
      _segCacheBytes += bytes.length;
    }
    return bytes;
  }

  static void _prefetchSegs(String fromUrl, Map<String, String> headers) {
    for (final segs in _playlistSegs.values) {
      final i = segs.indexOf(fromUrl);
      if (i < 0) continue;
      for (var j = i + 1; j <= i + 2 && j < segs.length; j++) {
        final next = segs[j];
        if (_segCache.containsKey(next) || !_segInflight.add(next)) continue;
        _fetchSeg(next, headers)
            .catchError((_) => Uint8List(0))
            .whenComplete(() => _segInflight.remove(next));
      }
      return;
    }
  }

  /// 非 HLS 直链流式代理：带 headers 转发，Range 原样透传，
  /// 响应边下边发不整段缓存（PiP 原生播放器用）。
  static Future<void> _handleMedia(HttpRequest req, String u) async {
    var headers = <String, String>{};
    final h = req.uri.queryParameters['h'];
    if (h != null && h.isNotEmpty) {
      headers = (jsonDecode(utf8.decode(base64Url.decode(h))) as Map)
          .map((k, v) => MapEntry('$k', '$v'));
    }
    try {
      final range = req.headers.value('range');
      if (range != null) headers['Range'] = range;
      final request = http.Request('GET', Uri.parse(u))
        ..headers.addAll(headers);
      final resp = await _client.send(request);
      req.response.statusCode = resp.statusCode;
      for (final name in [
        'content-type',
        'content-length',
        'content-range',
        'accept-ranges',
      ]) {
        final value = resp.headers[name];
        if (value != null) req.response.headers.set(name, value);
      }
      await req.response.addStream(resp.stream.map((chunk) {
        _recordBytes(chunk.length);
        return chunk;
      }));
    } catch (_) {
      try {
        req.response.statusCode = 502;
      } catch (_) {}
    }
    try {
      await req.response.close();
    } catch (_) {}
  }

  static Future<void> _handleSeg(HttpRequest req, String u) async {
    var headers = <String, String>{};
    final h = req.uri.queryParameters['h'];
    if (h != null && h.isNotEmpty) {
      headers = (jsonDecode(utf8.decode(base64Url.decode(h))) as Map)
          .map((k, v) => MapEntry('$k', '$v'));
    }
    try {
      final bytes = await _fetchSeg(u, headers);
      req.response.headers.contentType = ContentType('video', 'mp2t');
      req.response.headers.contentLength = bytes.length;
      req.response.add(bytes);
      _prefetchSegs(u, headers);
    } catch (_) {
      req.response.statusCode = 502;
    }
    await req.response.close();
  }
}
