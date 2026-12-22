import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'ad_block.dart';

/// HLS 广告去除（前贴/中插/后贴）：本地代理 + playlist 改写。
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

  /// 处于 #EXT-X-CUE-OUT / SCTE35 广告区间内。
  final bool cueAd;
  _Seg(this.tags, this.uri, this.duration, this.discontinuityBefore,
      [this.cueAd = false]);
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

/// 分片所在目录（host + 去掉文件名的路径）。CMS 资源站把
/// 广告拼进正片清单时，广告分片通常来自另一个视频目录
/// （同 host、路径首段甚至相同，如 /a2/<广告id>/... 对
/// /a2/<正片id>/...），只比 host/首段会漏判，目录是
/// 这类拼接最稳的信号。
String _dirKey(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  final seg = uri.pathSegments;
  final dir = seg.length <= 1 ? '' : seg.sublist(0, seg.length - 1).join('/');
  return '${uri.host}/$dir';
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
  var inCueAd = false;
  var seenSeg = false;
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (!line.startsWith('#')) {
      segs.add(_Seg(pendingTags, _abs(baseUrl, line), pendingDur, pendingDisc, inCueAd));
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
    // SCTE35 / CUE 广告区间标记（直播/插件源常见）
    if (line.startsWith('#EXT-X-CUE-OUT') ||
        line.startsWith('#EXT-X-SCTE35-OUT') ||
        (line.startsWith('#EXT-X-DATERANGE') &&
            (line.contains('CLASS="com.apple.hls.interstitial"') ||
                line.toLowerCase().contains('scte35') ||
                line.toLowerCase().contains('"ad')))) {
      inCueAd = true;
    }
    if (line.startsWith('#EXT-X-CUE-IN') ||
        line.startsWith('#EXT-X-SCTE35-IN')) {
      inCueAd = false;
    }
    pendingTags.add(line);
  }
  if (segs.isEmpty) return HlsStripResult(playlist, 0, 0);

  // 按 discontinuity 分组，逐组判断广告段（前贴/中插/后贴）。
  // 主体组 = 时长最长的一组，永不删；其余组满足时长上限 +
  // 广告信号（广告域名/广告路径/CUE 标记，或与主体 host/路径不同）
  // 才删。中插要求更严（强信号或 ≤60 秒），防 CDN 切换误杀正片。
  final groups = <(int, int)>[]; // [start, end)
  var gStart = 0;
  for (var i = 1; i <= segs.length; i++) {
    if (i == segs.length || segs[i].discontinuityBefore) {
      groups.add((gStart, i));
      gStart = i;
    }
  }
  double groupDur((int, int) g) =>
      segs.sublist(g.$1, g.$2).fold(0.0, (a, x) => a + x.duration);
  final totalDur = segs.fold(0.0, (a, x) => a + x.duration);
  var mainGroup = groups.first;
  for (final g in groups) {
    if (groupDur(g) > groupDur(mainGroup)) mainGroup = g;
  }
  final mainSegs = segs.sublist(mainGroup.$1, mainGroup.$2);
  final mainHosts = mainSegs.map((x) => _hostOf(x.uri)).toSet();
  final mainHeads = mainSegs.map((x) => _pathHead(x.uri)).toSet();
  // 主目录 = 按时长占比最大的分片目录。discontinuity 把正片
  // 切成许多小碎组时（实测有清单 230 个组），「最长组」只是
  // 正片一小段，拿它当主体会把前后正片误判位置；主目录
  // 占比才是正片的真实范围，前/中/后都以它为准。
  final dirDur = <String, double>{};
  for (final s in segs) {
    dirDur.update(_dirKey(s.uri), (v) => v + s.duration,
        ifAbsent: () => s.duration);
  }
  var dominantDir = '';
  var dominantDur = 0.0;
  dirDur.forEach((k, v) {
    if (v > dominantDur) {
      dominantDir = k;
      dominantDur = v;
    }
  });
  final dominantShare = totalDur > 0 ? dominantDur / totalDur : 0.0;
  var firstMainIdx = segs.length;
  var lastMainIdx = -1;
  for (var i = 0; i < segs.length; i++) {
    if (_dirKey(segs[i].uri) == dominantDir) {
      if (i < firstMainIdx) firstMainIdx = i;
      lastMainIdx = i;
    }
  }
  // 直播滑动窗口（无 ENDLIST 且窗口不长）：窗口开头的异目录
  // 分片可能只是较早的正片，目录信号单独不够，只认强信号。
  final isLiveLike =
      !footer.any((l) => l.startsWith('#EXT-X-ENDLIST')) && totalDur < 600;

  final removedIdx = <int>{};
  var strippedSec = 0.0;
  if (AdBlock.enabled && totalDur > 0) {
    for (final g in groups) {
      if (g == mainGroup) continue;
      final dur = groupDur(g);
      if (dur <= 0 || dur > 120) continue;
      final gSegs = segs.sublist(g.$1, g.$2);
      final adUrlCount = gSegs.where((x) => AdBlock.isAdUrl(x.uri)).length;
      final adPathCount =
          gSegs.where((x) => AdBlock.urlPathLooksAd(x.uri)).length;
      final cueCount = gSegs.where((x) => x.cueAd).length;
      // 重复组信号：同一广告组在前贴+中插原样再出现一次
      // （分片文件名序列与另一非主体组完全相同，lsp_videos
      // 实测前贴/中插同为 9 片 25.76 秒同名分片）。正片组
      // 不会与另一组逐片同名，这是强广告信号。
      String segName(String u) =>
          Uri.tryParse(u)?.pathSegments.lastOrNull ?? u;
      final gNames = gSegs.map((x) => segName(x.uri)).join('|');
      final repeated = groups.any((o) =>
          o != g &&
          o != mainGroup &&
          segs
                  .sublist(o.$1, o.$2)
                  .map((x) => segName(x.uri))
                  .join('|') ==
              gNames);
      final strong = adUrlCount * 2 >= gSegs.length ||
          cueCount * 2 >= gSegs.length ||
          adPathCount * 2 >= gSegs.length ||
          repeated;
      final gHosts = gSegs.map((x) => _hostOf(x.uri)).toSet();
      final gHeads = gSegs.map((x) => _pathHead(x.uri)).toSet();
      final hostDiff = gHosts.intersection(mainHosts).isEmpty;
      final pathDiff = gHeads.intersection(mainHeads).isEmpty &&
          gHeads.every((h) => h.isNotEmpty) &&
          mainHeads.every((h) => h.isNotEmpty);
      // 目录信号：整组不在主目录、且主目录占全片过半。
      // CMS 广告与正片同 host 同首段、仅视频目录不同时，
      // hostDiff/pathDiff 都漏，目录不同是唯一信号。
      final dirDiff = dominantShare >= 0.5 &&
          !isLiveLike &&
          gSegs.every((x) => _dirKey(x.uri) != dominantDir);
      final isPre = g.$2 <= firstMainIdx;
      final isPost = g.$1 > lastMainIdx;
      final bool isAd;
      if (strong) {
        isAd = true;
      } else if (isPre) {
        // 前贴：累计 ≤120 秒 + host/路径/目录不同
        isAd = (hostDiff || pathDiff || dirDiff) &&
            strippedSec + dur <= 120;
      } else if (isPost) {
        isAd = hostDiff || pathDiff || dirDiff;
      } else {
        // 中插：host/路径首段/目录不同且 ≤90 秒才删。lsp
        // 实测广告与正片同 host、仅日期目录不同，只认
        // hostDiff 时中插漏删；正片被中插切开的两半目录
        // 相同，不会误杀。
        isAd = (hostDiff || pathDiff || dirDiff) && dur <= 90;
      }
      if (!isAd) continue;
      // 总量护栏：删掉的不超过全片 35%，保留主体完整
      if (strippedSec + dur > totalDur * 0.35) continue;
      strippedSec += dur;
      for (var i = g.$1; i < g.$2; i++) {
        removedIdx.add(i);
      }
    }
    // 无 discontinuity 拼接（CMS 常见：广告分片直接排在正片
    // 前/中/后，整表一个组，上面按组判定整组跳过）：按目录
    // 连段再判一遍。主目录占全片 ≥55% 时，不在主目录的短
    // 连段（≤120 秒）位于正片前/后、或被主目录段夹住，
    // 即拼接广告；分片目录轮换的清单主目录占比低，不触发。
    if (dominantShare >= 0.55 && totalDur >= 45) {
      var runStart = 0;
      for (var i = 1; i <= segs.length; i++) {
        final boundary = i == segs.length ||
            _dirKey(segs[i].uri) != _dirKey(segs[runStart].uri) ||
            segs[i].cueAd != segs[runStart].cueAd;
        if (!boundary) continue;
        final a = runStart;
        final b = i;
        runStart = i;
        if (_dirKey(segs[a].uri) == dominantDir) continue;
        if (List.generate(b - a, (j) => a + j)
            .any(removedIdx.contains)) {
          continue;
        }
        final runSegs = segs.sublist(a, b);
        final dur = runSegs.fold(0.0, (x, s) => x + s.duration);
        if (dur <= 0 || dur > 120) continue;
        final strongRun =
            runSegs.where((x) => AdBlock.isAdUrl(x.uri) || x.cueAd).length *
                    2 >=
                runSegs.length;
        if (isLiveLike && !strongRun) continue;
        final isPre = b <= firstMainIdx;
        final isPost = a > lastMainIdx;
        final sandwiched = a > firstMainIdx && b <= lastMainIdx;
        if (!isPre && !isPost && !sandwiched) continue;
        if (isPost && dur > 90 && !strongRun) continue;
        if (sandwiched && dur > 90 && !strongRun) continue;
        if (strippedSec + dur > totalDur * 0.35) continue;
        strippedSec += dur;
        for (var j = a; j < b; j++) {
          removedIdx.add(j);
        }
      }
    }
    // 无 discontinuity 分组时，单独命中广告域名的分片（占比小才删）
    if (groups.length == 1 && removedIdx.isEmpty) {
      final adSegs = [
        for (var i = 0; i < segs.length; i++)
          if (AdBlock.isAdUrl(segs[i].uri) || segs[i].cueAd) i
      ];
      final adDur =
          adSegs.fold(0.0, (a, i) => a + segs[i].duration);
      if (adSegs.isNotEmpty &&
          adDur > 0 &&
          adDur <= totalDur * 0.2 &&
          adSegs.length < segs.length) {
        strippedSec += adDur;
        removedIdx.addAll(adSegs);
      }
    }
  }
  // 护栏：删完至少保留主体组；异常时全保留（直连兜底）
  if (removedIdx.length >= segs.length) {
    removedIdx.clear();
    strippedSec = 0;
  }
  final keptIdx = [
    for (var i = 0; i < segs.length; i++)
      if (!removedIdx.contains(i)) i
  ];
  final removedBeforeFirst =
      keptIdx.isEmpty ? 0 : keptIdx.first; // 首保留段前的删除数

  String rewriteTagUri(String tag) => tag.replaceAllMapped(
        RegExp(r'URI="([^"]+)"'),
        (m) => 'URI="${_abs(baseUrl, m.group(1)!)}"',
      );

  final out = <String>[];
  for (final h in header) {
    if (h.startsWith('#EXT-X-DISCONTINUITY-SEQUENCE')) {
      if (removedBeforeFirst == 0) out.add(h);
      continue; // 删了段就去掉，避免序号错位
    }
    if (h.startsWith('#EXT-X-MEDIA-SEQUENCE') && removedBeforeFirst > 0) {
      final n = int.tryParse(h.split(':').last.trim()) ?? 0;
      out.add('#EXT-X-MEDIA-SEQUENCE:${n + removedBeforeFirst}');
      continue;
    }
    out.add(h);
  }
  String? emittedKey, emittedMap;
  for (var k = 0; k < keptIdx.length; k++) {
    final idx = keptIdx[k];
    final seg = segs[idx];
    var tags = seg.tags;
    // 本段前被删区间里最后生效的 KEY/MAP，保留段没自带时补回
    String? gapKey, gapMap;
    final prevKept = k == 0 ? -1 : keptIdx[k - 1];
    for (var i = prevKept + 1; i < idx; i++) {
      for (final t in segs[i].tags) {
        if (t.startsWith('#EXT-X-KEY')) gapKey = t;
        if (t.startsWith('#EXT-X-MAP')) gapMap = t;
      }
    }
    final hasGap = idx > prevKept + 1;
    if (k == 0 && removedBeforeFirst > 0) {
      tags = tags.where((t) => t != '#EXT-X-DISCONTINUITY').toList();
    } else if (hasGap &&
        !tags.any((t) => t == '#EXT-X-DISCONTINUITY')) {
      // 中插删段后补 discontinuity，告知播放器时间戳跳变
      tags = ['#EXT-X-DISCONTINUITY', ...tags];
    }
    final hasKey = tags.any((t) => t.startsWith('#EXT-X-KEY'));
    final hasMap = tags.any((t) => t.startsWith('#EXT-X-MAP'));
    tags = [
      if (!hasKey && gapKey != null && gapKey != emittedKey) gapKey,
      if (!hasMap && gapMap != null && gapMap != emittedMap) gapMap,
      ...tags,
    ];
    for (final t in tags) {
      if (t.startsWith('#EXT-X-KEY')) emittedKey = t;
      if (t.startsWith('#EXT-X-MAP')) emittedMap = t;
      // CUE/SCTE 标记随广告段一并去掉，保留段上的也不留
      if (t.startsWith('#EXT-X-CUE') || t.startsWith('#EXT-X-SCTE35')) {
        continue;
      }
      out.add(
          (t.startsWith('#EXT-X-KEY') || t.startsWith('#EXT-X-MAP'))
              ? rewriteTagUri(t)
              : t);
    }
    out.add(seg.uri);
  }
  out.addAll(footer);
  return HlsStripResult(out.join('\n'), strippedSec, removedIdx.length);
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

  /// prepare 在途去重：详情预热与点播同时 prepare 同一清单
  /// 时共用一份拉取，不重复拉 master+variant 两遍。
  static final _prepareInFlight = <String,
      Future<({String url, double strippedSeconds, List<(String, String)> qualities})>>{};

  /// 分片缓存（仅去广告代理模式）：seek 回看命中缓存不重下。
  static final _segCache = <String, Uint8List>{};
  static int _segCacheBytes = 0;
  static const _segCacheCap = 96 * 1024 * 1024;

  /// 每份清单的分片顺序，用于预取下一分片。
  static final _playlistSegs = <String, List<String>>{};

  /// 每份清单各分片时长（秒）+ 拉取 headers + 最近活跃清单：
  /// 拖进度预览时按目标时间预取目标分片，松手 seek 不干等下载。
  static final _playlistSegDurs = <String, List<double>>{};
  static final _playlistHeaders = <String, Map<String, String>>{};
  static String? _lastPlaylistKey;

  /// 分片下载在途去重：预取与播放器正式请求同一分片时共用
  /// 一份下载，不重复拉（旧实现 seek 时同分片下两遍抢带宽）。
  static final _segFutures = <String, Future<Uint8List>>{};

  static void _registerPlaylist(String key, List<String> segs,
      List<double> durs, Map<String, String> headers) {
    if (segs.isEmpty) return;
    _playlistSegs[key] = segs;
    _playlistSegDurs[key] = durs;
    _playlistHeaders[key] = headers;
    _lastPlaylistKey = key;
    while (_playlistSegs.length > 8) {
      final k = _playlistSegs.keys.first;
      if (k == key) break;
      _playlistSegs.remove(k);
      _playlistSegDurs.remove(k);
      _playlistHeaders.remove(k);
    }
  }

  /// 按目标播放时间（秒）预取所在分片 + 下一片。播放页拖动
  /// 预览时节流调用；清单未知/分片已缓存时无动作。HLS 分片
  /// 本身关键帧对齐，预取命中后 seek 落点即有数据可解码。
  static void prefetchAtTime(double seconds) {
    final key = _lastPlaylistKey;
    if (key == null || seconds < 0) return;
    final segs = _playlistSegs[key];
    final durs = _playlistSegDurs[key];
    final headers = _playlistHeaders[key];
    if (segs == null || durs == null || headers == null) return;
    var acc = 0.0;
    var idx = segs.length - 1;
    for (var i = 0; i < segs.length; i++) {
      final d = i < durs.length ? durs[i] : 0.0;
      if (seconds < acc + d || i == segs.length - 1) {
        idx = i;
        break;
      }
      acc += d;
    }
    for (var j = idx; j <= idx + 1 && j < segs.length; j++) {
      final u = segs[j];
      if (_segCache.containsKey(u) || _segFutures.containsKey(u)) continue;
      unawaited(_fetchSeg(u, headers).catchError((_) => Uint8List(0)));
    }
  }

  // 网速实测：经本地代理下载的真实字节（清单/分片/直链转发），
  // 播放页左上角显示。直连源站时代理无字节，播放页改用缓冲估算。
  static int _netBytesTotal = 0;
  static final _netSamples = <(int, int)>[]; // (毫秒, 累计字节)

  /// 代理累计下载字节：播放页每 500ms 取增量算持续网速
  /// （分片突发下载之间靠平滑衰减常驻显示，不归零消失）。
  static int get netBytesTotal => _netBytesTotal;

  /// 外部下载（如 RemuxProxy 重封装拉源文件）计入主网速实测。
  /// PiP/投屏等第二路转发不要调用，避免双倍计数。
  static void recordExternalBytes(int n) => _recordBytes(n);

  static void _recordBytes(int n) {
    if (n <= 0) return;
    _netBytesTotal += n;
    final now = DateTime.now().millisecondsSinceEpoch;
    // 采样节流：100ms 内合并更新末点，防分片 chunk 把样本表撑爆、
    // 窗口速率被密集末端样本带偏
    if (_netSamples.isNotEmpty && now - _netSamples.last.$1 < 100) {
      _netSamples[_netSamples.length - 1] = (now, _netBytesTotal);
    } else {
      _netSamples.add((now, _netBytesTotal));
    }
    while (_netSamples.length > 2 && now - _netSamples.first.$1 > 3000) {
      _netSamples.removeAt(0);
    }
  }

  /// 近 3 秒代理下载速率（字节/秒），无数据返回 0。
  static double bytesPerSecond() {
    if (_netSamples.length < 2) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    while (_netSamples.length > 2 && now - _netSamples.first.$1 > 3000) {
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
      final codec = codecs.contains('dvh1') || codecs.contains('dvhe')
          ? '杜比视界'
          : codecs.contains('hvc1') || codecs.contains('hev1')
          ? 'HEVC'
          : codecs.contains('av01')
              ? 'AV1'
              : codecs.contains('avc1')
                  ? 'H264'
                  : '';
      final res = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
      final fps =
          RegExp(r'FRAME-RATE=([\d.]+)').firstMatch(line)?.group(1);
      // 音频编码（CODECS 里的 mp4a/ac-3/ec-3…）与声道
      // （EXT-X-MEDIA 的 CHANNELS），供播放页媒体徽标用；
      // 清单没声明就不写，不编造。
      final audioCodec = codecs.contains('mp4a')
          ? 'AAC'
          : codecs.contains('ec-3')
              ? 'EAC3'
              : codecs.contains('ac-3')
                  ? 'AC3'
                  : codecs.contains('opus')
                      ? 'OPUS'
                      : codecs.contains('mp3') || codecs.contains('.mp3')
                          ? 'MP3'
                          : '';
      var channels = '';
      for (final raw2 in masterText.split('\n')) {
        final l2 = raw2.trim();
        if (!l2.startsWith('#EXT-X-MEDIA') ||
            !l2.contains('TYPE=AUDIO')) {
          continue;
        }
        final ch =
            RegExp(r'CHANNELS="([\d.]+)').firstMatch(l2)?.group(1);
        if (ch != null) {
          channels = '${ch}CH';
          break;
        }
      }
      final parts = <String>[
        'HW',
        if (codec.isNotEmpty) codec,
        if (res != null) '${res.group(2)}P',
        if (fps != null) '${double.tryParse(fps)?.round() ?? fps}FPS',
        if (bw > 0) '${(bw / 1000).round()}kbps',
        if (audioCodec.isNotEmpty) audioCodec,
        if (channels.isNotEmpty) channels,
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

  /// 无扩展名/未知扩展名的 http 地址也可能是 HLS（插件/py/
  /// drpy/Rex/CatVod 等解析出的直链常不带 .m3u8），此前
  /// 只认 .m3u8 时这类源整条绕过去广告。已知媒体扩展名
  /// 明确不是 HLS，其余交给 probeIsHls 探内容。
  static bool mightBeHls(String url) {
    if (isHls(url)) return true;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    final last = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
    final dot = last.lastIndexOf('.');
    if (dot < 0) return true;
    final ext = last.substring(dot + 1).toLowerCase();
    return !const {
      'mp4', 'mov', 'm4v', 'mkv', 'avi', 'flv', 'wmv', 'rmvb',
      'webm', 'ts', 'm2ts', 'mpd', 'mp3', 'm4a', 'aac', 'flac',
      'wav', 'ogg', 'opus', 'jpg', 'jpeg', 'png', 'gif', 'webp',
      'pdf', 'zip', 'rar', '7z',
    }.contains(ext);
  }

  /// 源站没给 UA 时补浏览器 UA：CMS/CDN 常按 Dart 默认 UA
  /// 回 403，prepare 拉不到清单就回退直连、广告原样播出，
  /// 而播放器直连（系统 UA）却能播——表面就是去广告失效。
  static Map<String, String> withBrowserUa(Map<String, String> headers) {
    if (headers.keys.any((k) => k.toLowerCase() == 'user-agent')) {
      return headers;
    }
    return {
      ...headers,
      'User-Agent':
          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
              'AppleWebKit/605.1.15 (KHTML, like Gecko) '
              'Version/17.0 Mobile/15E148 Safari/604.1',
    };
  }

  /// 探无后缀地址是不是 HLS：Range 只取头部、流式读到
  /// #EXTM3U 即断，不整文件下载。探不到按非 HLS 处理。
  static Future<bool> probeIsHls(
      String url, Map<String, String> headers) async {
    if (isHls(url)) return true;
    if (!mightBeHls(url)) return false;
    try {
      final request = http.Request('GET', Uri.parse(url))
        ..headers.addAll(withBrowserUa(headers))
        ..headers['Range'] = 'bytes=0-8191';
      final resp =
          await _client.send(request).timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        await resp.stream.drain<void>().catchError((_) {});
        return false;
      }
      final buf = StringBuffer();
      await for (final chunk in resp.stream
          .timeout(const Duration(seconds: 4))) {
        buf.write(utf8.decode(chunk, allowMalformed: true));
        // 一看到清单头就断，不等 Range 被忽略时整文件下完。
        if (buf.toString().contains('#EXTM3U') || buf.length > 8192) break;
      }
      return buf.toString().contains('#EXTM3U');
    } catch (_) {
      return false;
    }
  }

  static Future<void> _ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = _server!.port;
    _server!.listen(_handle);
  }

  static String _wrap(String url, Map<String, String> headers,
      {bool meter = true, bool passthrough = false}) {
    final q = Uri(queryParameters: {
      'u': url,
      if (headers.isNotEmpty) 'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
      'meter': meter ? '1' : '0',
      if (passthrough) 'mode': 'pass',
    }).query;
    // 路径带 .m3u8/.ts 后缀：ffmpeg HLS demuxer 对无扩展名
    // 分片 URL 报 Refusing to load potentially unsafe URL
    // from a playlist（虎牙放映厅 MPV 内核实证），AVPlayer 不挑。
    return 'http://127.0.0.1:$_port/hls.m3u8?$q';
  }

  /// Emby/Jellyfin 转码 HLS 计量透传：清单/分片全经本地代理
  /// （分片字节计入网速实测），不做去广告、不缓存清单
  /// （转码清单会增长，每次现拉）。分片由代理普通 GET 拉取，
  /// 不带 Range——Emby 分片端点对 Range 回 400。
  static Future<String> wrapMeteredHls(
      String url, Map<String, String> headers) async {
    await _ensureStarted();
    return _wrap(url, headers, meter: true, passthrough: true);
  }

  static Future<String> _fetchPassthrough(
      String url, Map<String, String> headers,
      {bool meter = true}) async {
    final resp = await _client
        .get(Uri.parse(url), headers: headers)
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('playlist ${resp.statusCode}');
    }
    if (meter) _recordBytes(resp.bodyBytes.length);
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    if (!body.contains('#EXTM3U')) throw Exception('不是 m3u8');
    if (body.contains('#EXT-X-STREAM-INF')) _parseStreamInfo(body, url);
    String rewrite(String uri) {
      final abs = _abs(url, uri.trim());
      final path = Uri.tryParse(abs)?.path.toLowerCase() ?? '';
      return path.endsWith('.m3u8')
          ? _wrap(abs, headers, meter: meter, passthrough: true)
          : _wrapSeg(abs, headers, meter: meter);
    }

    // 登记分片顺序+时长（Emby 转码清单此前不登记：无预取、
    // seek 目标分片只能现下）。master 清单无分片行不登记。
    final segUrls = <String>[];
    final segDurs = <double>[];
    var pendingDur = 0.0;
    for (final raw in body.split('\n')) {
      final t = raw.trim();
      if (t.startsWith('#EXTINF')) {
        pendingDur = double.tryParse(t.substring(8).split(',').first) ?? 0;
      } else if (t.isNotEmpty && !t.startsWith('#')) {
        final abs = _abs(url, t);
        if (!(Uri.tryParse(abs)?.path.toLowerCase().endsWith('.m3u8') ??
            false)) {
          segUrls.add(abs);
          segDurs.add(pendingDur);
        }
        pendingDur = 0;
      }
    }
    _registerPlaylist(_cacheKey(url, meter), segUrls, segDurs, headers);

    return body.split('\n').map((line) {
      final t = line.trim();
      if (t.isEmpty) return line;
      if (t.startsWith('#')) {
        // #EXT-X-MAP / #EXT-X-KEY 的 URI="..." 同样改写，
        // 否则 init 段/密钥直连源站且不计量、可能缺鉴权头。
        return line.replaceAllMapped(
            RegExp(r'URI="([^"]+)"'), (m) => 'URI="${rewrite(m.group(1)!)}"');
      }
      return rewrite(t);
    }).join('\n');
  }

  static String _wrapMedia(String url, Map<String, String> headers,
      {bool meter = true}) {
    final q = Uri(queryParameters: {
      'u': url,
      if (headers.isNotEmpty) 'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
      'meter': meter ? '1' : '0',
    }).query;
    return 'http://127.0.0.1:$_port/media?$q';
  }

  /// 是否本代理生成的地址（RemuxProxy 等其他本地服务不算，
  /// 其地址原样透传，不追加 meter 参数以免干扰对方路由）。
  static bool _isOwnProxyUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.host == '127.0.0.1' &&
        _port != 0 &&
        uri.port == _port &&
        (uri.path == '/hls' || uri.path == '/hls.m3u8' ||
            uri.path == '/media' || uri.path == '/seg' || uri.path == '/seg.ts');
  }

  /// 已是本代理地址时改写 meter 标记（主播放器计量 / PiP 不计量）。
  static String _withMeter(String url, bool meter) {
    final uri = Uri.parse(url);
    final params = Map<String, String>.of(uri.queryParameters);
    params['meter'] = meter ? '1' : '0';
    return uri.replace(queryParameters: params).toString();
  }

  /// 非 HLS 直链（mp4/mov/mkv/flv 等）计量代理：主播放器经本地
  /// /media 转发（Range 透传、边下边发），下载字节实测网速。
  /// 光鸭等无 headers 直链此前 AVPlayer 直连源站，代理无字节、
  /// 左上角网速恒为 -- KB/s，走这里后有实测。
  static Future<String> wrapMetered(
      String url, Map<String, String> headers) async {
    await _ensureStarted();
    if (_isOwnProxyUrl(url)) return _withMeter(url, true);
    return _wrapMedia(url, headers, meter: true);
  }

  /// 给外部原生播放器（PiP 第二播放器）用的地址：它带不了自定义
  /// headers，HLS 一律经本地代理（代理带 headers 拉清单/分片），
  /// 非 HLS 直链有 headers 时经 /media 流式代理转发（带 Range），
  /// 无 headers 直连原地址。一律不计量（meter=0）：PiP 是第二路
  /// 下载，计入会让主网速双倍。已是本代理地址时改写 meter=0，
  /// 其他本地地址（如重封装 playlist）原样返回。
  static Future<String> wrapForExternalPlayer(
      String url, Map<String, String> headers) async {
    if (_isOwnProxyUrl(url)) return _withMeter(url, false);
    if (url.startsWith('http://127.0.0.1:') ||
        url.startsWith('http://localhost:')) {
      return url;
    }
    if (!isHls(url) && headers.isEmpty) return url;
    await _ensureStarted();
    if (isHls(url)) return _wrap(url, headers, meter: false);
    return _wrapMedia(url, headers, meter: false);
  }

  static String _wrapSeg(String url, Map<String, String> headers,
      {bool meter = true}) {
    final q = Uri(queryParameters: {
      'u': url,
      if (headers.isNotEmpty) 'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
      'meter': meter ? '1' : '0',
    }).query;
    return 'http://127.0.0.1:$_port/seg.ts?$q';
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
      })> prepare(String url, Map<String, String> headers) {
    final flying = _prepareInFlight[url];
    if (flying != null) return flying;
    final future = _prepareInner(url, headers);
    _prepareInFlight[url] = future;
    return future.whenComplete(() {
      if (identical(_prepareInFlight[url], future)) {
        _prepareInFlight.remove(url);
      }
    });
  }

  static Future<
      ({
        String url,
        double strippedSeconds,
        List<(String, String)> qualities
      })> _prepareInner(String url, Map<String, String> headers) async {
    const empty = <(String, String)>[];
    // 缓存先查：旧版先探 HLS+读广告开关才查缓存，命中也要
    // 白等一轮网络探测，切集/重进同集不该再等。
    final now = DateTime.now().millisecondsSinceEpoch;
    final hit = _prepareCache[url];
    if (hit != null && hit.expiryMs > now) return hit.result;
    if (!isHls(url) && !await probeIsHls(url, headers)) {
      return (url: url, strippedSeconds: 0.0, qualities: empty);
    }
    // 广告屏蔽关也不删段（strip 内按开关判断），但仍要拉
    // master 选最高画质 variant，不能把 master 交给播放器
    // ABR 从低档起播。拉取失败下方 catch 回退原地址。
    try {
      await Future.wait([AdBlock.load(), _ensureStarted()]);
      final result = await _fetchAndStrip(url, headers);
      var stripped = result.strippedSeconds;
      var probeFailed = false;
      var dvWrapMaster = false;
      var qualities = empty;
      String? topVariant;
      if (result.text.contains('#EXT-X-STREAM-INF')) {
        qualities = _parseQualities(result.text);
        // 杜比视界 master（CODECS=dvh1/dvhe）：不剥成单 variant，
        // master 的 DV 信令（CODECS/VIDEO-RANGE）丢了 AVPlayer
        // 可能按 SDR 播甚至绿屏；整 master 交播放器选档。
        final isDolbyVision = RegExp(r'dv[he]1\.').hasMatch(result.text);
        // 优先最高画质：直接播最高档 variant，不把 master 交给
        // AVPlayer/ExoPlayer ABR（常从低档起播、慢网长期低清）；
        // 用户可在播放页画质菜单自行切低档保进度。
        topVariant = isDolbyVision
            ? null
            : qualities.isNotEmpty
                ? qualities.first.$2
                : _topVariant(result.text);
        if (isDolbyVision) {
          // DV 不剥 variant，但 variant 里的广告段仍要去：
          // 探最高档，有广告就整 master 走代理（variant 已
          // 被改写经代理递归去广告，DV 信令保留在 master）。
          final candidate = qualities.isNotEmpty
              ? qualities.first.$2
              : _topVariant(result.text);
          if (candidate != null) {
            try {
              final sub = await _fetchAndStrip(candidate, headers);
              if (sub.strippedSeconds > 0) {
                stripped = sub.strippedSeconds;
                dvWrapMaster = true;
              }
            } catch (_) {
              probeFailed = true;
            }
          }
        }
        if (topVariant != null) {
          try {
            final sub = await _fetchAndStrip(topVariant, headers);
            stripped = sub.strippedSeconds;
          } catch (_) {
            // 最高档清单预拉不到（超时等）：不要直连 master，
            // 那样 variant 不经代理、广告段原样播出（lsp 前置
            // 广告没过滤的一种成因）。改走代理 master，播放器
            // 请求 variant 时由 _handle 现拉现去广告；结果不进
            // 缓存，下次重试选最高档。
            probeFailed = true;
            topVariant = null;
            stripped = 0;
          }
        }
      }
      // 没去掉广告就不走代理：直连（最高档 variant 或原地址）
      // （Build #22 回归修复，AVPlayer 连 127.0.0.1 本地代理
      // 会被 ATS 拦，没必要冒这个险）；去掉广告才经代理播
      // 改写后的最高档 variant 清单。
      final playTarget = topVariant ?? url;
      final out = stripped > 0
          ? (url: _wrap(dvWrapMaster ? url : playTarget, headers), strippedSeconds: stripped, qualities: qualities)
          : probeFailed
              // 预拉 variant 失败：代理 master 兜底去广告，
              // strippedSeconds 未知记 0（不冒充已删秒数）
              ? (url: _wrap(url, headers), strippedSeconds: 0.0, qualities: qualities)
              : (url: playTarget, strippedSeconds: 0.0, qualities: qualities);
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
  /// 按兼容性+码率+分辨率降序（最高画质在首位）：AV1/VP9 在
  /// 多数 iOS 设备解不了，排到 H264/HEVC 之后，免得选了最高
  /// 码率却黑屏。同名档位（两个 1080p）带码率区分。
  static List<(String, String)> _parseQualities(String masterText) {
    final lines = masterText.split('\n');
    final rows = <({String label, String url, int bw, int height, int penalty})>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
      final res = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
      final bw = int.tryParse(
              RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1) ?? '') ??
          0;
      final height = int.tryParse(res?.group(2) ?? '') ?? 0;
      final codecs =
          (RegExp(r'CODECS="([^"]+)"').firstMatch(line)?.group(1) ?? '')
              .toLowerCase();
      final penalty =
          (codecs.contains('av01') || codecs.contains('vp09') || codecs.contains('vp9'))
              ? 1
              : 0;
      final isDv = codecs.contains('dvh1') || codecs.contains('dvhe');
      final label = height > 0
          ? '${height}p${isDv ? ' 杜比视界' : ''}'
          : bw > 0
              ? '${(bw / 1000000).toStringAsFixed(1)}Mbps'
              : '档位${rows.length + 1}';
      for (var j = i + 1; j < lines.length; j++) {
        final sub = lines[j].trim();
        if (sub.isEmpty || sub.startsWith('#')) continue;
        final u = Uri.tryParse(sub)?.queryParameters['u'];
        rows.add((label: label, url: u ?? sub, bw: bw, height: height, penalty: penalty));
        break;
      }
    }
    if (rows.length <= 1) return const [];
    rows.sort((a, b) {
      if (a.penalty != b.penalty) return a.penalty.compareTo(b.penalty);
      if (a.bw != b.bw) return b.bw.compareTo(a.bw);
      return b.height.compareTo(a.height);
    });
    final seen = <String>{};
    return [
      for (final r in rows)
        (
          seen.add(r.label) || r.bw <= 0
              ? r.label
              : '${r.label} ${(r.bw / 1000000).toStringAsFixed(1)}Mbps',
          r.url
        )
    ];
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

  /// 清单缓存按计量与否分开：缓存文本里的 variant/分片地址带
  /// meter 标记，PiP（meter=0）不能命中主播放器的计量版文本，
  /// 否则第二路分片字节仍会计入主网速。
  static String _cacheKey(String url, bool meter) =>
      meter ? url : '$url#meter0';

  static Future<HlsStripResult> _fetchAndStrip(
      String url, Map<String, String> headers,
      {bool meter = true}) async {
    // 12 秒：lsp 类 variant 清单 400KB+（2500 分片逐片 KEY），
    // 慢网 7 秒拉不完会误判探测失败、广告漏删。
    // 无 UA 时补浏览器 UA（CMS/CDN 按 Dart UA 回 403 是
    // 去广告整条失效的常见成因）；仍失败再带同源 Referer
    // 重试一次，防盗链清单只认 Referer 时也能拉到。
    Future<http.Response> fetch(Map<String, String> h) => _client
        .get(Uri.parse(url), headers: h)
        .timeout(const Duration(seconds: 12));
    var resp = await fetch(withBrowserUa(headers));
    if (resp.statusCode != 200 &&
        !headers.keys.any((k) => k.toLowerCase() == 'referer')) {
      final uri = Uri.tryParse(url);
      if (uri != null && uri.host.isNotEmpty) {
        resp = await fetch({
          ...withBrowserUa(headers),
          'Referer': '${uri.scheme}://${uri.host}/',
        });
      }
    }
    if (resp.statusCode != 200) throw Exception('playlist ${resp.statusCode}');
    if (meter) _recordBytes(resp.bodyBytes.length);
    if (resp.body.contains('#EXT-X-STREAM-INF')) {
      _parseStreamInfo(resp.body, url);
    }
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    if (!body.contains('#EXTM3U')) throw Exception('不是 m3u8');
    var result = stripPreRollAds(body, url,
        variantWrapper: (u) => _wrap(u, headers, meter: meter));
    if (result.stripped && !result.text.contains('#EXT-X-BYTERANGE')) {
      // 去广告模式下分片也经代理：缓存 + 预取，seek 回看不重下。
      // BYTERANGE 分片同 URI 不同区间，包装会丢区间信息，保持直连。
      final segs = <String>[];
      final segDurs = <double>[];
      var pendingDur = 0.0;
      final rewritten = result.text.split('\n').map((line) {
        final t = line.trim();
        if (t.startsWith('#EXTINF')) {
          pendingDur =
              double.tryParse(t.substring(8).split(',').first) ?? 0;
          return line;
        }
        if (t.isEmpty || t.startsWith('#')) return line;
        segs.add(t);
        segDurs.add(pendingDur);
        pendingDur = 0;
        return _wrapSeg(t, headers, meter: meter);
      }).join('\n');
      _registerPlaylist(_cacheKey(url, meter), segs, segDurs, headers);
      result = HlsStripResult(rewritten, result.strippedSeconds, result.removedSegments);
    }
    if (_cache.length >= 50) _cache.remove(_cache.keys.first);
    _cache[_cacheKey(url, meter)] = (text: result.text, headers: headers);
    return result;
  }

  static Future<void> _handle(HttpRequest req) async {
    try {
      final u = req.uri.queryParameters['u'] ?? '';
      if (req.uri.path == '/seg' || req.uri.path == '/seg.ts') {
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
      final meter = req.uri.queryParameters['meter'] != '0';
      if (req.uri.queryParameters['mode'] == 'pass') {
        final text = await _fetchPassthrough(u, headers, meter: meter);
        req.response.headers.contentType =
            ContentType('application', 'vnd.apple.mpegurl');
        req.response.write(text);
        await req.response.close();
        return;
      }
      var cached = _cache[_cacheKey(u, meter)];
      if (cached == null) {
        await _fetchAndStrip(u, headers, meter: meter);
        cached = _cache[_cacheKey(u, meter)];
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

  static void _storeSegCache(String url, Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > _segCacheCap) return;
    final old = _segCache.remove(url);
    if (old != null) _segCacheBytes -= old.length;
    while (_segCacheBytes + bytes.length > _segCacheCap &&
        _segCache.isNotEmpty) {
      final k = _segCache.keys.first;
      _segCacheBytes -= _segCache.remove(k)!.length;
    }
    _segCache[url] = bytes;
    _segCacheBytes += bytes.length;
  }

  static Future<Uint8List> _fetchSeg(String url, Map<String, String> headers,
      {bool meter = true}) {
    final hit = _segCache.remove(url);
    if (hit != null) {
      _segCache[url] = hit; // LRU 触摸
      return Future.value(hit);
    }
    // 在途去重：预取/流式转发正在下同一分片时共用，不重复拉
    final inflight = _segFutures[url];
    if (inflight != null) return inflight;
    final future = () async {
      // 转码分片现生成可能等数十秒（云盘拉取+ffmpeg），
      // 20 秒超时会把慢但能播的分片判死，给 45 秒。
      final resp = await _client
          .get(Uri.parse(url), headers: withBrowserUa(headers))
          .timeout(const Duration(seconds: 45));
      if (resp.statusCode != 200) throw Exception('seg ${resp.statusCode}');
      final bytes = resp.bodyBytes;
      // 预取也是真实下载，计入网速；PiP 的 meter=0 分片不计，
      // 避免第二路下载污染主网速（缓存命中本就不重复下载）。
      if (meter) _recordBytes(bytes.length);
      _storeSegCache(url, bytes);
      return bytes;
    }();
    _segFutures[url] = future;
    unawaited(future.then((_) {
      if (identical(_segFutures[url], future)) _segFutures.remove(url);
    }, onError: (_) {
      if (identical(_segFutures[url], future)) _segFutures.remove(url);
    }));
    return future;
  }

  static void _prefetchSegs(String fromUrl, Map<String, String> headers,
      {bool meter = true}) {
    for (final segs in _playlistSegs.values) {
      final i = segs.indexOf(fromUrl);
      if (i < 0) continue;
      for (var j = i + 1; j <= i + 2 && j < segs.length; j++) {
        final next = segs[j];
        if (_segCache.containsKey(next) || _segFutures.containsKey(next)) {
          continue;
        }
        unawaited(
            _fetchSeg(next, headers, meter: meter).catchError((_) => Uint8List(0)));
      }
      return;
    }
  }

  /// 非 HLS 直链流式代理：带 headers 转发，Range 原样透传，
  /// 响应边下边发不整段缓存。主播放器计量版（meter!=0）下载
  /// 字节计入网速实测；PiP 不计量版（meter=0）不计，避免双倍。
  /// 客户端断开（seek/切集/退出）立即取消上游下载，旧连接不
  /// 继续下满文件浪费流量、也不虚增网速。
  static Future<void> _handleMedia(HttpRequest req, String u) async {
    final meter = req.uri.queryParameters['meter'] != '0';
    var headers = <String, String>{};
    final h = req.uri.queryParameters['h'];
    if (h != null && h.isNotEmpty) {
      try {
        headers = (jsonDecode(utf8.decode(base64Url.decode(h))) as Map)
            .map((k, v) => MapEntry('$k', '$v'));
      } catch (_) {
        headers = <String, String>{};
      }
    }
    // 播放器发来的 Range/校验头原样透传（seek 靠 Range 206）
    for (final name in ['range', 'if-range', 'if-modified-since', 'if-none-match']) {
      final value = req.headers.value(name);
      if (value != null) {
        headers.removeWhere((k, _) => k.toLowerCase() == name);
        headers[name] = value;
      }
    }
    // 源站没给 UA 时透传播放器 UA：直连时源站看到的也是它，
    // 换成 Dart 默认 UA 可能被 CDN 拦（ikun 类直链回归风险）
    final hasUa =
        headers.keys.any((k) => k.toLowerCase() == 'user-agent');
    final clientUa = req.headers.value('user-agent');
    if (!hasUa && clientUa != null && clientUa.isNotEmpty) {
      headers['User-Agent'] = clientUa;
    }
    // 媒体直链不要 gzip：dart:io 自动解压后 content-length/Range
    // 与实际字节对不上，播放器会截断。源站自带该头时尊重原值。
    if (!headers.keys.any((k) => k.toLowerCase() == 'accept-encoding')) {
      headers['Accept-Encoding'] = 'identity';
    }
    final isHead = req.method.toUpperCase() == 'HEAD';
    http.StreamedResponse resp;
    try {
      // http 包 Request 默认 followRedirects=true（最多 5 跳），
      // 云盘直链常 302 到 CDN，send 会跟随且保留 Range/headers；
      // 显式写明防默认值变化。状态码以最终响应为准透传。
      final request = http.Request(isHead ? 'HEAD' : 'GET', Uri.parse(u))
        ..followRedirects = true
        ..maxRedirects = 5
        ..headers.addAll(headers);
      resp = await _client.send(request);
      if (isHead && (resp.statusCode == 405 || resp.statusCode == 501)) {
        // 个别源站不支持 HEAD：改 GET 首字节探头，只回响应头
        await resp.stream.drain<void>().catchError((_) {});
        final probeHeaders = Map<String, String>.of(headers)
          ..['range'] = 'bytes=0-0';
        final probe = http.Request('GET', Uri.parse(u))
          ..followRedirects = true
          ..maxRedirects = 5
          ..headers.addAll(probeHeaders);
        resp = await _client.send(probe);
        req.response.statusCode =
            resp.statusCode == 206 ? 200 : resp.statusCode;
        _copyMediaHeaders(req, resp, headProbe: true);
        await resp.stream.drain<void>().catchError((_) {});
        await req.response.close();
        return;
      }
    } catch (_) {
      try {
        req.response.statusCode = 502;
        await req.response.close();
      } catch (_) {}
      return;
    }
    req.response.statusCode = resp.statusCode;
    _copyMediaHeaders(req, resp);
    if (isHead) {
      await resp.stream.drain<void>().catchError((_) {});
      try {
        await req.response.close();
      } catch (_) {}
      return;
    }
    // 手动订阅 + flush 背压：播放器读多快代理下多快，不把整文件
    // 堆进内存；response.done（客户端断开）时 cancel 上游。
    final finished = Completer<void>();
    var clientGone = false;
    var streamDone = false;
    void finish() {
      if (!finished.isCompleted) finished.complete();
    }

    late StreamSubscription<List<int>> sub;
    sub = resp.stream.listen(
      (chunk) async {
        sub.pause();
        if (meter) _recordBytes(chunk.length);
        try {
          req.response.add(chunk);
          await req.response.flush();
        } catch (_) {
          clientGone = true;
          await sub.cancel();
          finish();
          return;
        }
        if (!clientGone && !streamDone) sub.resume();
      },
      onError: (_) async {
        // 上游中途断：关响应让播放器感知截断并自行重试/报错
        streamDone = true;
        try {
          await req.response.close();
        } catch (_) {}
        finish();
      },
      onDone: () async {
        streamDone = true;
        try {
          await req.response.close();
        } catch (_) {}
        finish();
      },
      cancelOnError: true,
    );
    unawaited(req.response.done.then((_) {
      if (!streamDone) {
        clientGone = true;
        unawaited(sub.cancel());
        finish();
      }
    }, onError: (_) {
      if (!streamDone) {
        clientGone = true;
        unawaited(sub.cancel());
        finish();
      }
    }));
    await finished.future;
  }

  /// 透传媒体响应头。[headProbe] 是 HEAD 降级 GET 探头：
  /// content-length 取 content-range 的总长，不透传区间头。
  static void _copyMediaHeaders(HttpRequest req, http.StreamedResponse resp,
      {bool headProbe = false}) {
    for (final name in [
      'content-type',
      'accept-ranges',
      'content-disposition',
      'etag',
      'last-modified',
      'cache-control',
      if (!headProbe) 'content-range',
    ]) {
      final value = resp.headers[name];
      if (value != null) req.response.headers.set(name, value);
    }
    if (headProbe) {
      final range = resp.headers['content-range'];
      final total = range?.split('/').last.trim();
      if (total != null && int.tryParse(total) != null) {
        req.response.headers.set('content-length', total);
      }
    } else if (resp.headers['content-encoding'] == null) {
      // 有 content-encoding 时 body 可能已被 dart:io 解压，
      // 原 content-length 不可信，宁可 chunked 也不截断
      final length = resp.headers['content-length'];
      if (length != null) {
        req.response.headers.set('content-length', length);
      }
    }
  }

  static Future<void> _handleSeg(HttpRequest req, String u) async {
    var headers = <String, String>{};
    final h = req.uri.queryParameters['h'];
    if (h != null && h.isNotEmpty) {
      headers = (jsonDecode(utf8.decode(base64Url.decode(h))) as Map)
          .map((k, v) => MapEntry('$k', '$v'));
    }
    final meter = req.uri.queryParameters['meter'] != '0';
    try {
      // 缓存命中 / 已有在途下载（预取）：直接给整段
      final cached = _segCache[u];
      if (cached != null || _segFutures.containsKey(u)) {
        final bytes = await _fetchSeg(u, headers, meter: meter);
        req.response.headers.contentType = ContentType('video', 'mp2t');
        req.response.headers.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
        _prefetchSegs(u, headers, meter: meter);
        return;
      }
      // 流式转发：边下边发，播放器拿到首字节即可解码。
      // 旧实现整段分片下完才回响应，seek 后要等满一片
      // （转码/慢源一片数 MB）才出画面，是拖动卡顿主因。
      // 同时 tee 一份进缓存，seek 回看命中；登记在途 future
      // 让并发的预取/重复请求共用这一份下载。
      final completer = Completer<Uint8List>();
      _segFutures[u] = completer.future;
      unawaited(completer.future.then((_) {
        if (identical(_segFutures[u], completer.future)) {
          _segFutures.remove(u);
        }
      }, onError: (_) {
        if (identical(_segFutures[u], completer.future)) {
          _segFutures.remove(u);
        }
      }));
      try {
        final request = http.Request('GET', Uri.parse(u))
          ..headers.addAll(withBrowserUa(headers));
        final resp = await _client.send(request)
            .timeout(const Duration(seconds: 45));
        if (resp.statusCode != 200) {
          await resp.stream.drain<void>().catchError((_) {});
          throw Exception('seg ${resp.statusCode}');
        }
        req.response.headers.contentType = ContentType('video', 'mp2t');
        final len = resp.contentLength;
        if (len != null && len > 0) {
          req.response.headers.contentLength = len;
        }
        final buf = BytesBuilder(copy: false);
        var clientGone = false;
        await for (final chunk in resp.stream) {
          buf.add(chunk);
          if (meter) _recordBytes(chunk.length);
          if (!clientGone) {
            try {
              req.response.add(chunk);
              await req.response.flush();
            } catch (_) {
              // 播放器已放弃（又 seek/切集）：继续下完进缓存
              // 不划算，直接停，上游随订阅取消
              clientGone = true;
              break;
            }
          }
        }
        if (clientGone) {
          if (!completer.isCompleted) {
            completer.completeError(Exception('seg aborted'));
          }
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        final bytes = buf.takeBytes();
        _storeSegCache(u, bytes);
        if (!completer.isCompleted) completer.complete(bytes);
        await req.response.close();
        _prefetchSegs(u, headers, meter: meter);
      } catch (e) {
        if (!completer.isCompleted) completer.completeError(e);
        rethrow;
      }
    } catch (_) {
      try {
        req.response.statusCode = 502;
        await req.response.close();
      } catch (_) {}
    }
  }
}
