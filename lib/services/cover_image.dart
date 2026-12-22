import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:path_provider/path_provider.dart';

import 'hd_image.dart';
import 'video_cover.dart';

/// 封面图磁盘缓存：Image.network 只有内存缓存，重启/翻页回来
/// 全部重下。落盘到文档目录 cover_cache/，30 天有效。
/// 本地代理地址（127.0.0.1 加密封面解密）不落盘，走原路径。
///
/// 2026-12-19 二轮（封面慢/不出来）：
/// - 连接复用：专用 HttpClient，长 idle + 每主机 8 连接，网格
///   几十张同 CDN 封面不再每张新建 TLS。
/// - Accept 不再宣告 AVIF：Flutter 解不了 AVIF/HEIC，CDN 按
///   Accept 回 AVIF 会下载成功却解码失败、还毒缓存 30 天。
/// - 缓存键只认 URL（剥 api_key 等易变参数），不含请求头：
///   插件 Cookie/Referer 每次不同曾让缓存永不命中。
/// - 可见图优先于预载占并发路；流式下载超限/HTML 早停；
///   网络超时不再换 Referer 空转（403/429 才换策略）。
/// - 证书过期/自签的源站 CDN：证书错误时用放行客户端重试
///   一次（仅图片，不涉及账号数据）。
class CoverImage extends StatefulWidget {
  final String url;

  /// 主图加载失败时再试的备用图（如集 still 404 退剧集背景图）。
  final String fallbackUrl;

  /// 播放直链（单条 m3u8/mp4）：封面图本身是假地址/404 时
  /// （瑟瑟.db 约 95% vod_pic 实测 404）从视频截一帧当封面。
  final String videoUrl;
  final Map<String, String> headers;
  final double? width;
  final double? height;
  final BoxFit fit;

  /// 解码宽度上限（物理像素）：网格封面按显示尺寸解码，
  /// 不把原图整张解进内存，滚动明显更顺。
  final int cacheWidth;
  final Widget placeholder;
  final String cacheDirName;
  final int maxBytes;
  final int maxFiles;
  final bool showProgress;

  /// 高清升级：原图先上屏保速度，URL 带缩略图标记时后台拉
  /// 更大图校验像素后无感替换（见 _upgradeUrls）。阅读器大图
  /// （cacheWidth>900）不升级，避免整章双份下载。
  final bool hdUpgrade;

  const CoverImage({
    super.key,
    required this.url,
    this.fallbackUrl = '',
    this.videoUrl = '',
    this.headers = const {},
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.cacheWidth = 540,
    required this.placeholder,
    this.cacheDirName = 'cover_cache',
    this.maxBytes = 12 * 1024 * 1024,
    this.maxFiles = 1500,
    this.showProgress = false,
    this.hdUpgrade = true,
  });

  /// 并发预载一批图片到磁盘缓存（低优先级，不抢可见图并发路）。
  static void prefetchAll(
          List<({String url, Map<String, String> headers})> imgs,
          {int concurrency = 4, String cacheDirName = 'cover_cache'}) =>
      _CoverImageState.prefetchAll(imgs,
          concurrency: concurrency, cacheDirName: cacheDirName);

  /// 封面地址规范化：协议相对 //cdn、&amp; 实体、空格/中文
  /// 未编码、单斜杠 http:/、引号包裹都是封面不显示的常见形态。
  /// 相对路径若带 Referer 头，按 Referer 解析（插件封面常见）。
  static String normalizeUrl(String raw, {String referer = ''}) {
    var u = raw.replaceAll('&amp;', '&').trim();
    if (u.length > 1 &&
        ((u.startsWith('"') && u.endsWith('"')) ||
            (u.startsWith("'") && u.endsWith("'")))) {
      u = u.substring(1, u.length - 1).trim();
    }
    if (u.startsWith('//')) u = 'https:$u';
    u = u.replaceFirstMapped(
        RegExp(r'^(https?):/([^/])', caseSensitive: false),
        (m) => '${m[1]!.toLowerCase()}://${m[2]}');
    if (u.isNotEmpty &&
        !u.startsWith('http://') &&
        !u.startsWith('https://') &&
        !u.startsWith('data:') &&
        referer.startsWith('http')) {
      try {
        u = Uri.parse(referer).resolve(u).toString();
      } catch (_) {}
    }
    if ((u.contains(' ') || u.runes.any((r) => r > 127)) &&
        u.startsWith('http')) {
      u = Uri.encodeFull(u);
    }
    return u;
  }

  @override
  State<CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<CoverImage> {
  static HttpClient _makeHttp({bool insecure = false}) {
    final c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 45)
      ..maxConnectionsPerHost = 12
      ..autoUncompress = true;
    if (insecure) {
      c.badCertificateCallback = (_, __, ___) => true;
    }
    return c;
  }

  static final _client = IOClient(_makeHttp());
  static http.Client? _insecureClient;
  static http.Client get _insecure =>
      _insecureClient ??= IOClient(_makeHttp(insecure: true));

  static final _inflight = <String, Future<File?>>{};
  static final _prunedDirs = <String>{};

  /// 网络并发上限 12 路；可见图（高优先）插队到预载前面，
  /// 预载不再把首屏封面堵在队列后。
  static int _netActive = 0;
  static final _netWaiters = <(Completer<void>, bool)>[]; // (等待者, 高优先)
  static Future<void> _acquireNet({required bool high}) async {
    if (_netActive < 12) {
      _netActive++;
      return;
    }
    final c = Completer<void>();
    if (high) {
      final idx = _netWaiters.indexWhere((w) => !w.$2);
      if (idx < 0) {
        _netWaiters.add((c, high));
      } else {
        _netWaiters.insert(idx, (c, high));
      }
    } else {
      _netWaiters.add((c, high));
    }
    await c.future;
  }

  static void _releaseNet() {
    if (_netWaiters.isNotEmpty) {
      _netWaiters.removeAt(0).$1.complete();
    } else if (_netActive > 0) {
      _netActive--;
    }
  }

  /// 失败负缓存 2 分钟：滚动回收重建的格子不再对死图反复请求。
  /// 手动点按重试会清掉（旧实现重试被负缓存挡住、点了没反应）。
  static final _failedUntil = <String, DateTime>{};
  static Future<Directory>? _docsDir;

  /// 本次运行学到的假封面域名：同域名封面图 404 满 5 次后，
  /// 该域名条目（有播放直链时）直接截帧，不再每张先等一轮
  /// 图片 404。已知假图模式见 VideoCover.isKnownFakePic。
  static final _host404 = <String, int>{};
  static final _learnedFakeHosts = <String>{};

  static void _note404(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return;
    final n = (_host404[host] ?? 0) + 1;
    _host404[host] = n;
    if (n >= 5) _learnedFakeHosts.add(host);
  }

  bool get _isFakePic =>
      VideoCover.isKnownFakePic(_url) ||
      _learnedFakeHosts.contains(Uri.tryParse(_url)?.host ?? '');

  /// 当前格子是否在视口内（截帧队列可见优先用）。
  bool _onScreen() {
    if (!mounted) return false;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || !box.attached) return false;
    final offset = box.localToGlobal(Offset.zero);
    final screen = MediaQuery.sizeOf(context);
    return offset.dy + box.size.height > 0 &&
        offset.dy < screen.height &&
        offset.dx + box.size.width > 0 &&
        offset.dx < screen.width;
  }

  /// 缓存键：只认 URL 本身，剥掉易变鉴权参数（Emby api_key
  /// 每次登录都变、签名 URL 每会话变），请求头不进键。
  static String cacheKey(String url) {
    var u = url;
    final uri = Uri.tryParse(url);
    if (uri != null && uri.queryParameters.isNotEmpty) {
      const volatile = {
        'api_key', 'apikey', 'x-amz-signature', 'x-amz-date',
        'x-amz-expires', 'signature', 'expires',
      };
      final kept = Map<String, String>.from(uri.queryParameters)
        ..removeWhere((k, _) => volatile.contains(k.toLowerCase()));
      u = uri.replace(queryParameters: kept).toString();
    }
    return sha256.convert(utf8.encode(u)).toString();
  }

  static String _refererOf(Map<String, String> headers) => headers.entries
      .where((e) => e.key.toLowerCase() == 'referer')
      .map((e) => e.value)
      .firstOrNull ??
      '';

  /// 预下载到磁盘缓存，失败静默。低优先级。
  static Future<void> prefetch(String rawUrl, Map<String, String> headers,
      {String cacheDirName = 'cover_cache',
      int maxBytes = 12 * 1024 * 1024,
      int maxFiles = 1500}) async {
    final url = CoverImage.normalizeUrl(rawUrl, referer: _refererOf(headers));
    if (!url.startsWith('http') || url.contains('127.0.0.1')) return;
    await _fetch(cacheKey(url), url, headers, cacheDirName, maxBytes,
        maxFiles,
        high: false);
  }

  static void prefetchAll(List<({String url, Map<String, String> headers})> imgs,
      {int concurrency = 4, String cacheDirName = 'cover_cache'}) {
    var i = 0;
    Future<void> worker() async {
      while (i < imgs.length) {
        final img = imgs[i++];
        await prefetch(img.url, img.headers, cacheDirName: cacheDirName);
      }
    }

    for (var w = 0; w < concurrency && w < imgs.length; w++) {
      unawaited(worker());
    }
  }

  File? _file;
  bool _failed = false;
  bool _triedFallback = false;

  /// 已加载图片的宽高比（读文件头）：解码宽要按 cover 裁切
  /// 后的有效尺寸算，横图进竖卡时只按宽度解码高度不够、
  /// 放大发糊（B站封面糊的主因，见 build）。
  double _imgAspect = 0;

  Future<double> _aspectOf(File? f) async {
    if (f == null) return 0;
    try {
      final head = await f.openRead(0, 65536).fold<List<int>>(
          <int>[], (a, b) => a..addAll(b));
      final d = HdImage.dimensions(Uint8List.fromList(head));
      if (d.width > 0 && d.height > 0) return d.width / d.height;
    } catch (_) {}
    return 0;
  }

  String get _url => CoverImage.normalizeUrl(
      _triedFallback && widget.fallbackUrl.isNotEmpty
          ? widget.fallbackUrl
          : widget.url,
      referer: _refererOf(widget.headers));

  bool get _cacheable =>
      _url.startsWith('http') &&
      !_url.contains('127.0.0.1') &&
      !_url.contains('localhost');

  String get _key => cacheKey(_url);

  @override
  void initState() {
    super.initState();
    if (_cacheable || widget.videoUrl.isNotEmpty) _load();
  }

  @override
  void didUpdateWidget(CoverImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url ||
        old.fallbackUrl != widget.fallbackUrl ||
        old.videoUrl != widget.videoUrl) {
      _file = null;
      _failed = false;
      _triedFallback = false;
      _imgAspect = 0;
      if (_cacheable || widget.videoUrl.isNotEmpty) _load();
    }
  }

  /// 推导高清版 URL：Emby/TMDB/查询尺寸参数直接抬到目标宽
  /// （同服务器同图，只是要大一档，不猜路径）；其余缩略图
  /// 标记（_thumb/-300x200/!320x440 等）走 HdImage 原图推导。
  /// 签名 URL HdImage 已排除，抬尺寸类只改尺寸/质量参数。
  List<String> _upgradeUrls(String url) {
    if (!widget.hdUpgrade || widget.cacheWidth > 900) return const [];
    var target = widget.cacheWidth;
    final w = widget.width;
    if (w != null && w.isFinite && w * 3 > target) {
      target = (w * 3).round();
    }
    // 网格/详情封面（cacheWidth>=360）高清下限 720：旧下限
    // 360/540 时 Emby maxWidth=640、通用 w=500 等都不触发
    // 升级，竖卡裁切后有效像素不够。小图（头像/图标）不抬。
    final floor = widget.cacheWidth >= 360 ? 720 : 360;
    if (target < floor) target = floor;
    if (target > 1280) target = 1280;
    final uri = Uri.tryParse(url);
    if (uri == null) return const [];
    // B站 hdslb：直接要 1600x900 90q webp（实测同图
    // 1280 档默认质量仅 28KB 压缩过重、90q 为 55KB；
    // 1600/90q 约 70KB）。不走 HdImage 原图推导——原图
    // jpg 2560 宽 253KB，网格用纯浪费流量。
    if (uri.host.contains('hdslb.com') && widget.cacheWidth >= 360) {
      final m = RegExp(r'@(\d+)w').firstMatch(uri.path);
      final cur = m == null ? 0 : int.parse(m.group(1)!);
      if (cur >= 1600 && uri.path.contains('q.')) return const [];
      final base = uri.path.replaceAll(RegExp(r'@[^/]*$'), '');
      return [
        uri.replace(path: '$base@1600w_900h_1c_90q.webp').toString()
      ];
    }
    final q = Map<String, String>.from(uri.queryParameters);
    // Emby/Jellyfin 图片接口：maxWidth/quality 抬档。
    if (uri.path.contains('/Images/') && q.containsKey('maxWidth')) {
      final cur = int.tryParse(q['maxWidth'] ?? '') ?? 0;
      if (cur > 0 && cur < target) {
        q['maxWidth'] = '$target';
        final qual = int.tryParse(q['quality'] ?? '') ?? 0;
        if (qual > 0 && qual < 90) q['quality'] = '90';
        return [uri.replace(queryParameters: q).toString()];
      }
      return const [];
    }
    // TMDB：/t/p/w500/ -> 够用的下一档。
    final tmdb = RegExp(r'/t/p/w(\d+)/').firstMatch(uri.path);
    if (tmdb != null) {
      final cur = int.parse(tmdb.group(1)!);
      if (cur >= target) return const [];
      const sizes = [185, 342, 500, 780, 1280];
      final next = sizes.firstWhere((e) => e >= target, orElse: () => 0);
      final seg = next == 0 ? 'original' : 'w$next';
      return [
        uri
            .replace(
                path: uri.path.replaceFirst(RegExp(r'/t/p/w\d+/'), '/t/p/$seg/'))
            .toString()
      ];
    }
    // 通用查询尺寸：w/width/maxwidth 小于目标时等比抬高，
    // q/quality 太低顺带抬到 88。不删参数（删了可能回原图
    // 几 MB，也可能 403），只改数值更稳。
    const wKeys = ['w', 'width', 'maxwidth', 'maxWidth'];
    const hKeys = ['h', 'height', 'maxheight', 'maxHeight'];
    String? wk;
    for (final k in wKeys) {
      if (q.containsKey(k)) wk = k;
    }
    if (wk != null) {
      final cur = int.tryParse(q[wk] ?? '') ?? 0;
      if (cur > 0 && cur < target) {
        q[wk] = '$target';
        for (final hk in hKeys) {
          final hv = int.tryParse(q[hk] ?? '') ?? 0;
          if (hv > 0) q[hk] = '${(hv * target / cur).round()}';
        }
        for (final qk in ['q', 'quality']) {
          final qv = int.tryParse(q[qk] ?? '') ?? 0;
          if (qv > 0 && qv < 88) q[qk] = '88';
        }
        return [uri.replace(queryParameters: q).toString()];
      }
      return const [];
    }
    return HdImage.originalCandidates(url).take(2).toList();
  }

  static Future<File?> _cachedFile(String key, String cacheDirName) async {
    try {
      final dir = await (_docsDir ??= getApplicationDocumentsDirectory());
      final file = File('${dir.path}/$cacheDirName/$key.img');
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          DateTime.now().difference(stat.modified) <
              const Duration(days: 30)) {
        return file;
      }
    } catch (_) {}
    return null;
  }

  static Future<int> _pixelArea(File f) async {
    try {
      final head = await f.openRead(0, 65536).fold<List<int>>(
          <int>[], (a, b) => a..addAll(b));
      final d = HdImage.dimensions(Uint8List.fromList(head));
      return d.width * d.height;
    } catch (_) {
      return 0;
    }
  }

  /// 后台拉高清版：像素确实更大才替换当前图；失败记 24 小时
  /// 负缓存，滚动回收不再反复试同一个死候选。
  Future<void> _upgradeInBackground(
      File current, List<String> hdUrls, String forUrl) async {
    final curArea = await _pixelArea(current);
    for (final hd in hdUrls) {
      final key = cacheKey(hd);
      final f = await _fetch(key, hd, widget.headers, widget.cacheDirName,
          widget.maxBytes, widget.maxFiles,
          high: false);
      if (f == null) {
        _failedUntil[key] = DateTime.now().add(const Duration(hours: 24));
        continue;
      }
      final area = await _pixelArea(f);
      if (area > 0 && curArea > 0 && area <= curArea) continue;
      final aspect = await _aspectOf(f);
      if (!mounted || _url != forUrl) return;
      setState(() {
        _file = f;
        if (aspect > 0) _imgAspect = aspect;
      });
      return;
    }
  }

  Future<void> _load({bool force = false}) async {
    if (force) _failedUntil.remove(_key);
    // 无封面地址、或已知假封面图（瑟瑟.db vod_pic 95% 404）
    // 且有播放直链：直接截帧，不先白等一轮图片 404。
    if ((!_cacheable || _isFakePic) && widget.videoUrl.isNotEmpty) {
      final thumb = await VideoCover.thumb(widget.videoUrl,
          isCancelled: () => !mounted, isOnScreen: _onScreen);
      final aspect = await _aspectOf(thumb);
      if (!mounted) return;
      setState(() {
        _file = thumb;
        _failed = thumb == null;
        if (aspect > 0) _imgAspect = aspect;
      });
      return;
    }
    final url = _url;
    final hdUrls = _upgradeUrls(url);
    // 高清版已在磁盘缓存：直接用，不先闪一帧低清。
    for (final hd in hdUrls) {
      final cached = await _cachedFile(cacheKey(hd), widget.cacheDirName);
      if (cached != null) {
        final aspect = await _aspectOf(cached);
        if (!mounted) return;
        setState(() {
          _file = cached;
          _failed = false;
          if (aspect > 0) _imgAspect = aspect;
        });
        return;
      }
    }
    final f = await _fetch(_key, url, widget.headers, widget.cacheDirName,
        widget.maxBytes, widget.maxFiles,
        high: true);
    if (!mounted) return;
    if (f == null &&
        !_triedFallback &&
        widget.fallbackUrl.isNotEmpty &&
        widget.fallbackUrl != widget.url) {
      _triedFallback = true;
      if (_cacheable) {
        await _load();
        return;
      }
    }
    // 封面图下载失败（假地址 404 等）且有播放直链：截帧兜底。
    var result = f;
    if (result == null && widget.videoUrl.isNotEmpty) {
      result = await VideoCover.thumb(widget.videoUrl,
          isCancelled: () => !mounted, isOnScreen: _onScreen);
      if (!mounted) return;
    }
    final aspect = await _aspectOf(result);
    if (!mounted) return;
    setState(() {
      _file = result;
      _failed = result == null;
      if (aspect > 0) _imgAspect = aspect;
    });
    if (f != null && hdUrls.isNotEmpty) {
      unawaited(_upgradeInBackground(f, hdUrls, url));
    }
  }

  /// 可解码图片魔数：JPEG/PNG/GIF/WebP/BMP。AVIF/HEIC（ftyp）
  /// Flutter 解不了，判失败走备用图，不再缓存毒图。
  /// WAF 的 HTML 拦截页魔数对不上，照样挡住。
  static bool _isImageBytes(List<int> b) {
    if (b.length < 12) return false;
    if (b[0] == 0xFF && b[1] == 0xD8) return true; // JPEG
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return true; // PNG
    }
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return true; // GIF
    if (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
      return true; // WebP
    }
    if (b[0] == 0x42 && b[1] == 0x4D) return true; // BMP
    return false;
  }

  /// 流式拉一张图：超限或头 12 字节不是图片立刻断开，
  /// 不把几 MB 的 HTML/大图整份下完才判失败。
  static Future<Uint8List?> _download(
      http.Client client, String url, Map<String, String> hdrs,
      int maxBytes) async {
    final req = http.Request('GET', Uri.parse(url))..headers.addAll(hdrs);
    final resp = await client.send(req).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      unawaited(resp.stream.drain<void>().catchError((_) {}));
      throw _HttpStatus(resp.statusCode);
    }
    final buf = BytesBuilder(copy: false);
    final head = <int>[];
    await for (final chunk
        in resp.stream.timeout(const Duration(seconds: 10))) {
      if (head.length < 12) {
        head.addAll(chunk.take(12 - head.length));
        if (head.length >= 12 && !_isImageBytes(head)) return null;
      }
      buf.add(chunk);
      if (buf.length > maxBytes) return null;
    }
    final bytes = buf.toBytes();
    if (bytes.isEmpty || !_isImageBytes(bytes)) return null;
    return bytes;
  }

  static Future<File?> _fetch(String key, String url,
      Map<String, String> headers, String cacheDirName, int maxBytes,
      int maxFiles,
      {required bool high}) {
    final failUntil = _failedUntil[key];
    if (failUntil != null && DateTime.now().isBefore(failUntil)) {
      return Future<File?>.value(null);
    }
    final running = _inflight[key];
    if (running != null) return running;
    final fut = () async {
      var acquired = false;
      try {
        final dir = await (_docsDir ??= getApplicationDocumentsDirectory());
        final cacheDir = Directory('${dir.path}/$cacheDirName');
        final file = File('${cacheDir.path}/$key.img');
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file &&
            stat.size > 0 &&
            DateTime.now().difference(stat.modified) <
                const Duration(days: 30)) {
          return file;
        }
        await _acquireNet(high: high);
        acquired = true;
        // 防盗链策略：源给的/站点 Referer → 图片域名根 → 无。
        // 只有 403/429 才换策略；超时/断网换 Referer 没用，
        // 旧实现同图空转 3 轮×8 秒，表现为封面一直不出来。
        final givenReferer = _refererOf(headers);
        final imgUri = Uri.tryParse(url);
        final originReferer = (imgUri != null && imgUri.host.isNotEmpty)
            ? '${imgUri.scheme}://${imgUri.host}/'
            : '';
        final referers = <String>[
          givenReferer.isNotEmpty ? givenReferer : originReferer,
          if (givenReferer.isNotEmpty && givenReferer != originReferer)
            originReferer,
          '',
        ];
        // http 图失败再试 https 同址（不少站 http 已关、只剩 https）。
        final urls = <String>[
          url,
          if (url.startsWith('http://'))
            'https://${url.substring('http://'.length)}',
        ];
        Uint8List? bytes;
        outer:
        for (final u in urls) {
          for (final ref in referers) {
            final hdrs = <String, String>{
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36',
              // 不宣告 AVIF：解不了（见类注释）。
              'Accept': 'image/webp,image/jpeg,image/png,image/*;q=0.8',
              ...headers,
            };
            hdrs.removeWhere((k, _) => k.toLowerCase() == 'referer');
            if (ref.isNotEmpty) hdrs['Referer'] = ref;
            try {
              bytes = await _download(_client, u, hdrs, maxBytes);
              if (bytes != null) break outer;
              break; // 200 但不是图/超限：换 Referer 也没用
            } on _HttpStatus catch (e) {
              if (e.code == 404) _note404(u);
              if (e.code == 403 || e.code == 429) continue;
              if (e.code >= 500) {
                await Future<void>.delayed(
                    const Duration(milliseconds: 300));
                try {
                  bytes = await _download(_client, u, hdrs, maxBytes);
                  if (bytes != null) break outer;
                } catch (_) {}
              }
              break;
            } on HandshakeException {
              // 源站证书过期/自签：仅图片放行重试一次。
              try {
                bytes = await _download(_insecure, u, hdrs, maxBytes);
                if (bytes != null) break outer;
              } catch (_) {}
              break;
            } catch (_) {
              // 超时/断网重试一次（图标库 file 域名响应慢，
              // 92 张并发首轮常超时，全占位；重试多能成）。
              try {
                await Future<void>.delayed(
                    const Duration(milliseconds: 400));
                bytes = await _download(_client, u, hdrs, maxBytes);
                if (bytes != null) break outer;
              } catch (_) {}
              break;
            }
          }
        }
        if (bytes == null) {
          _failedUntil[key] =
              DateTime.now().add(const Duration(minutes: 2));
          return null;
        }
        _failedUntil.remove(key);
        await cacheDir.create(recursive: true);
        await file.writeAsBytes(bytes, flush: false);
        unawaited(_prune(cacheDir, maxFiles));
        return file;
      } catch (_) {
        _failedUntil[key] = DateTime.now().add(const Duration(minutes: 2));
        return null;
      } finally {
        if (acquired) _releaseNet();
        _inflight.remove(key);
      }
    }();
    _inflight[key] = fut;
    return fut;
  }

  static Future<void> _prune(Directory dir, int maxFiles) async {
    if (_prunedDirs.contains(dir.path)) return;
    _prunedDirs.add(dir.path);
    try {
      final files =
          await dir.list().where((e) => e is File).cast<File>().toList();
      if (files.length <= maxFiles) return;
      final stats = <(File, DateTime)>[];
      for (final f in files) {
        stats.add((f, (await f.stat()).modified));
      }
      stats.sort((a, b) => a.$2.compareTo(b.$2));
      for (final (f, _) in stats.take(stats.length - maxFiles + 200)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    // 解码宽按实际布局尺寸算（LayoutBuilder）：网格传的
    // width 多为 double.infinity，旧实现拿不到显示宽、解码
    // 停在 cacheWidth 默认 540（Emby 网格甚至 360），横图
    // 解成 540x304 再 cover 裁进竖卡（需约 354x501 物理
    // 像素）高度被放大 1.6 倍——B站/横版封面糊的主因，
    // 源图要多大都没用。cover 裁切下解码宽须同时满足
    // 显示宽与 显示高×图片宽高比，过采样 1.25。
    return LayoutBuilder(builder: (context, constraints) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      var decodeW = widget.cacheWidth;
      double? dispW = constraints.maxWidth.isFinite
          ? constraints.maxWidth
          : (widget.width != null && widget.width!.isFinite
              ? widget.width
              : null);
      double? dispH = constraints.maxHeight.isFinite
          ? constraints.maxHeight
          : (widget.height != null && widget.height!.isFinite
              ? widget.height
              : null);
      if (dispW != null) {
        final want = (dispW * dpr * 1.25).ceil();
        if (want > decodeW) decodeW = want;
      }
      if (dispH != null && widget.fit == BoxFit.cover) {
        // 宽高比未知（网络直连兜底）按 4:3 估，避免竖海报
        // 被按横图过度解码；落盘图上图前已读文件头拿到真值。
        final aspect = _imgAspect > 0 ? _imgAspect : 4 / 3;
        final want = (dispH * dpr * 1.25 * aspect).ceil();
        if (want > decodeW) decodeW = want;
      }
      final cap = widget.cacheWidth > 1920 ? widget.cacheWidth : 1920;
      if (decodeW > cap) decodeW = cap;
      return _buildImage(decodeW, dispW, dispH);
    });
  }

  void _showCoverDiag() {
    final picHost = Uri.tryParse(_url)?.host ?? _url;
    final vidHost = Uri.tryParse(widget.videoUrl)?.host ?? widget.videoUrl;
    final reason = VideoCover.lastErrorOf(widget.videoUrl);
    final status = VideoCover.statusOf(widget.videoUrl);
    final diag = '封面图：$picHost'
        '${_isFakePic ? '（已知假地址，直接截帧）' : ''}\n'
        '截帧直链：$vidHost\n'
        '状态：${status?.name ?? '无'}\n'
        '截帧结果：${reason.isEmpty ? '未记录（可能还在排队/负缓存中）' : reason}';
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('封面诊断'),
        content: SelectableText(diag),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: diag));
              ScaffoldMessenger.of(ctx).showSnackBar(
                  const SnackBar(content: Text('诊断已复制')));
            },
            child: const Text('复制诊断'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              VideoCover.clearFailure(widget.videoUrl);
              setState(() => _failed = false);
              _load(force: true);
            },
            child: const Text('重新截帧'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _buildImage(int decodeW, double? dispW, double? dispH) {
    // 截帧封面已落盘时优先显示（无封面地址/假地址走这条）。
    if (!_cacheable && _file == null && widget.videoUrl.isEmpty) {
      return Image.network(
        _url,
        headers: widget.headers.isEmpty ? null : widget.headers,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        cacheWidth: decodeW,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, __, ___) => widget.placeholder,
      );
    }
    final f = _file;
    if (f == null) {
      if (_failed && widget.showProgress) {
        return SizedBox(
          width: widget.width,
          height: 240,
          child: Center(
            child: TextButton.icon(
              onPressed: () {
                setState(() => _failed = false);
                _load(force: true);
              },
              icon: const Icon(Icons.refresh),
              label: const Text('图片加载失败，点按重试'),
            ),
          ),
        );
      }
      final body = SizedBox(
        width: widget.width,
        height: widget.height,
        child: widget.showProgress && !_failed
            ? const SizedBox(
                height: 240,
                child: Center(child: CircularProgressIndicator()))
            : widget.placeholder,
      );
      // 截帧封面（假地址源）：占位区分排队/截帧中/失败，
      // 不再和「没有封面」长一个样。失败给重试+ⓘ 诊断。
      if (widget.videoUrl.isNotEmpty) {
        return Stack(
          fit: StackFit.passthrough,
          children: [
            body,
            if (!_failed)
              Positioned(
                left: 4,
                bottom: 4,
                child: ValueListenableBuilder<int>(
                  valueListenable: VideoCover.revision,
                  builder: (_, __, ___) {
                    final s = VideoCover.statusOf(widget.videoUrl);
                    // 正常封面图下载中不加标签，只截帧路径显示。
                    if (s == null && !_isFakePic) {
                      return const SizedBox.shrink();
                    }
                    final label = switch (s) {
                      ThumbStatus.queued => '排队中',
                      ThumbStatus.grabbing => '截帧中',
                      _ => '加载中',
                    };
                    return Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.black45,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(
                            width: 9,
                            height: 9,
                            child: CircularProgressIndicator(
                                strokeWidth: 1.6, color: Colors.white70),
                          ),
                          const SizedBox(width: 4),
                          Text(label,
                              style: const TextStyle(
                                  fontSize: 10, color: Colors.white70)),
                        ],
                      ),
                    );
                  },
                ),
              ),
            if (_failed) ...[
              Positioned(
                right: 24,
                bottom: 2,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    VideoCover.clearFailure(widget.videoUrl);
                    setState(() => _failed = false);
                    _load(force: true);
                  },
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(
                        color: Colors.black54, shape: BoxShape.circle),
                    child: const Icon(Icons.refresh,
                        size: 16, color: Colors.white),
                  ),
                ),
              ),
              Positioned(
                right: 2,
                bottom: 2,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _showCoverDiag,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: const BoxDecoration(
                        color: Colors.black54, shape: BoxShape.circle),
                    child: const Icon(Icons.info_outline,
                        size: 16, color: Colors.white),
                  ),
                ),
              ),
            ],
          ],
        );
      }
      return body;
    }
    Widget img(BoxFit fit, int cw) => Image.file(
          f,
          width: widget.width,
          height: widget.height,
          fit: fit,
          cacheWidth: cw,
          filterQuality: FilterQuality.medium,
          frameBuilder: (ctx, child, frame, wasSync) {
            if (wasSync || frame != null) return child;
            return widget.placeholder;
          },
          errorBuilder: (_, __, ___) {
            // 缓存文件损坏/不可解码：删掉并负缓存，别每次进页都解毒图。
            unawaited(f.delete().catchError((_) => f));
            _failedUntil[_key] =
                DateTime.now().add(const Duration(minutes: 2));
            return widget.placeholder;
          },
        );
    // 显示不全修复（2026-12-22）：横图/方图进竖版海报框（或竖图
    // 进横框）cover 会裁掉三成以上内容，封面上的剧名常被切没。
    // 裁切损失 >25% 时改「模糊填充底 + 完整图 contain」：剧名
    // 完整可见，上下/左右是同图模糊色彩不是黑边。只管卡片级
    // 尺寸（宽<=240、高<=360、短边>64 排除头像图标），轮播/
    // 详情头图等大图 cacheWidth>=900 保持 cover 全幅不回退。
    final smart = widget.fit == BoxFit.cover &&
        widget.cacheWidth < 900 &&
        _imgAspect > 0 &&
        dispW != null &&
        dispH != null &&
        dispW <= 240 &&
        dispH <= 360 &&
        dispW > 64 &&
        dispH > 64;
    if (smart) {
      final boxAspect = dispW / dispH;
      final kept = boxAspect < _imgAspect
          ? boxAspect / _imgAspect
          : _imgAspect / boxAspect;
      if (kept < 0.75) {
        final scheme = Theme.of(context).colorScheme;
        return SizedBox(
          width: dispW,
          height: dispH,
          child: Stack(
          fit: StackFit.expand,
          children: [
            // 模糊底：同图 cover 放大 1.15 盖住模糊边缘，低清
            // 解码省内存；罩一层主题色，两主题占位底都自然。
            Transform.scale(
              scale: 1.15,
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: img(BoxFit.cover, 240),
              ),
            ),
            ColoredBox(color: scheme.surface.withValues(alpha: 0.18)),
            img(BoxFit.contain, decodeW),
          ],
          ),
        );
      }
    }
    return img(widget.fit, decodeW);
  }
}

class _HttpStatus implements Exception {
  final int code;
  const _HttpStatus(this.code);
}
