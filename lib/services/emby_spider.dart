import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'source_config.dart';
import 'spider.dart';

/// Emby / Jellyfin 媒体服务器源（同一套 API，Jellyfin 是 Emby 分叉）。
///
/// Site.type=9，Site.api=服务器地址（如 http://192.168.1.10:8096，
/// Emby 可带 /emby 前缀），账号/token 存源配置（键=服务器地址，
/// 见 SourceConfigs），不在订阅链接里暴露。
///
/// 首页：媒体库（Views）作分类，最新入库作首页列表；
/// 分类：库内影视网格分页；详情：电影单集、剧集按季选集；
/// 播放：mp4/mov 等 iOS 可直放容器走 static 直链，
/// mkv 等走服务器 HLS 转码（master.m3u8，h264+aac）。
/// 未真机验证（无服务器样本），按 Emby/Jellyfin 官方 API 写。
/// Emby/Jellyfin 一条 MediaSource 的媒体信息（详情页「媒体信息」
/// 展开用）。字段拿不到就是空/0，界面显示「未知」，不编造。
class EmbyMediaInfo {
  final String name; // 版本名（多版本时区分）
  final String container;
  final String path;
  final int sizeBytes;
  final int bitrate; // bps
  final int runtimeSec;
  final List<EmbyStreamInfo> streams;

  const EmbyMediaInfo({
    this.name = '',
    this.container = '',
    this.path = '',
    this.sizeBytes = 0,
    this.bitrate = 0,
    this.runtimeSec = 0,
    this.streams = const [],
  });
}

/// 一条 MediaStream（视频/音频/字幕轨）。
class EmbyStreamInfo {
  final String type; // Video / Audio / Subtitle
  final String codec;
  final String profile;
  final String displayTitle;
  final String language;
  final int width;
  final int height;
  final int bitrate; // bps
  final double frameRate;
  final int bitDepth;
  final String colorSpace;
  final String colorTransfer;
  final String videoRange; // SDR / HDR10 / DOVI ...
  final int channels;
  final String channelLayout;
  final int sampleRate;
  final bool isDefault;

  const EmbyStreamInfo({
    this.type = '',
    this.codec = '',
    this.profile = '',
    this.displayTitle = '',
    this.language = '',
    this.width = 0,
    this.height = 0,
    this.bitrate = 0,
    this.frameRate = 0,
    this.bitDepth = 0,
    this.colorSpace = '',
    this.colorTransfer = '',
    this.videoRange = '',
    this.channels = 0,
    this.channelLayout = '',
    this.sampleRate = 0,
    this.isDefault = false,
  });
}

class EmbySpider implements Spider {
  @override
  final String name;

  /// 服务器根地址（无尾斜杠）。
  final String server;

  EmbySpider({required this.name, required String server})
      : server = server.trim().replaceAll(RegExp(r'/+$'), '');

  static const _authHeader =
      'MediaBrowser Client="Sorce", Device="iPhone", '
      'DeviceId="sorce-player", Version="1.0.0"';

  SourceConfig? _cfg;

  /// 当前实际连通的线路（主线路失败切备用后更新）。
  late String _base = server;

  Future<SourceConfig> _config() async =>
      _cfg ??= await SourceConfigs.load(server);

  void _log(SourceConfig cfg, String line) {
    if (cfg.debug) SourceDebugLog.add(server, line);
  }

  /// 把底层异常翻成人话，添加失败时明确告诉用户卡在哪。
  static String friendlyError(Object e, String server) {
    final uri = Uri.tryParse(server);
    final host = uri?.host ?? server;
    final port = uri != null && uri.hasPort ? uri.port : null;
    if (e is TimeoutException) {
      return '连接超时：$host${port != null ? ':$port' : ''} 没响应，'
          '检查端口/HTTPS 开关，或服务器是否在线';
    }
    if (e is HandshakeException) {
      return 'HTTPS 证书校验失败：服务器证书可能自签/过期，'
          '或该端口不是 HTTPS（试试关掉 HTTPS 开关）';
    }
    if (e is SocketException) {
      final m = e.message;
      if (m.contains('Failed host lookup') || m.contains('No address')) {
        return '域名解析失败：$host 查不到，检查主机拼写或网络/DNS';
      }
      if (m.contains('Connection refused')) {
        return '连接被拒绝：$host${port != null ? ':$port' : ''} '
            '没开这个端口，检查端口和 HTTPS 开关';
      }
      return '连不上服务器 $host：$m';
    }
    if (e is FormatException) {
      return '服务器返回的不是 Emby/Jellyfin 数据，检查路径是否填对'
          '（反代子路径要填在「路径」里）';
    }
    return '$e'.replaceFirst('Exception: ', '');
  }

  /// 登录并保存 token/userId 到源配置。返回服务器名（取不到为空）。
  /// 主线路连不上自动试备用线路；全部失败抛明确原因。
  static Future<String> login({
    required String server,
    required String username,
    required String password,
    List<String> backups = const [],
  }) async {
    final base = server.trim().replaceAll(RegExp(r'/+$'), '');
    final lines = [base, ...backups.map((e) => e.trim().replaceAll(RegExp(r'/+$'), ''))];
    Object? lastError;
    for (final line in lines) {
      try {
        return await _loginOne(line, base, username, password, backups);
      } catch (e) {
        lastError = e;
        // 账号密码错不用再试备用线路（同一账号）
        if ('$e'.contains('账号或密码不正确')) rethrow;
      }
    }
    throw Exception(friendlyError(lastError ?? '未知错误', base));
  }

  static Future<String> _loginOne(String line, String configKey,
      String username, String password, List<String> backups) async {
    final resp = await http
        .post(
          Uri.parse('$line/Users/AuthenticateByName'),
          headers: {
            'Content-Type': 'application/json',
            'X-Emby-Authorization': _authHeader,
            'Authorization': _authHeader,
          },
          body: jsonEncode({'Username': username, 'Pw': password}),
        )
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw Exception('账号或密码不正确（HTTP ${resp.statusCode}）');
    }
    if (resp.statusCode == 404) {
      throw Exception('服务器上找不到登录接口（404），检查「路径」'
          '和端口是否对着 Emby/Jellyfin');
    }
    if (resp.statusCode != 200) {
      throw Exception('登录失败 HTTP ${resp.statusCode}，检查服务器地址');
    }
    final j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    final token = '${j['AccessToken'] ?? ''}';
    final user = (j['User'] as Map?)?.cast<String, dynamic>() ?? {};
    if (token.isEmpty) throw Exception('服务器没有返回 AccessToken');
    final old = await SourceConfigs.load(configKey);
    await SourceConfigs.save(
        configKey,
        old.copyWith(
          username: username,
          password: password,
          token: token,
          userId: '${user['Id'] ?? ''}',
          backupServers: backups,
        ));
    return '${j['ServerName'] ?? user['ServerName'] ?? ''}';
  }

  Future<dynamic> _get(String path,
      {Map<String, String> query = const {}, bool retryLogin = true}) async {
    final cfg = await _config();
    if (cfg.token.isEmpty || cfg.userId.isEmpty) {
      if (cfg.username.isNotEmpty) {
        await login(
            server: server,
            username: cfg.username,
            password: cfg.password,
            backups: cfg.backupServers);
        _cfg = null;
        return _get(path, query: query, retryLogin: false);
      }
      throw Exception('Emby/Jellyfin 未登录：长按该源进「源配置」填账号密码');
    }
    final uri = Uri.parse('$_base$path').replace(queryParameters: {
      ...query,
      'api_key': cfg.token,
    });
    // Worker 中转只套 API 请求；图片/播放直链不套（流量大、要 Range）。
    final url = cfg.relay(uri.toString());
    http.Response resp;
    try {
      resp = await http.get(Uri.parse(url), headers: {
        'X-Emby-Token': cfg.token,
        'X-Emby-Authorization': _authHeader,
        if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
      }).timeout(const Duration(seconds: 25));
    } catch (e) {
      // 主线路连不上：切备用线路重试一次
      String? next;
      for (final b in cfg.backupServers) {
        if (b.isNotEmpty && b != _base) { next = b; break; }
      }
      if (next == null) {
        throw Exception(EmbySpider.friendlyError(e, _base));
      }
      _base = next;
      return _get(path, query: query, retryLogin: retryLogin);
    }
    _log(cfg, 'GET $path -> HTTP ${resp.statusCode}');
    if ((resp.statusCode == 401 || resp.statusCode == 403) &&
        retryLogin &&
        cfg.username.isNotEmpty) {
      // token 过期：用保存的账号密码重登一次
      await login(
          server: server,
          username: cfg.username,
          password: cfg.password,
          backups: cfg.backupServers);
      _cfg = null;
      return _get(path, query: query, retryLogin: false);
    }
    if (resp.statusCode != 200) {
      throw Exception('服务器返回 HTTP ${resp.statusCode}（$path）');
    }
    return jsonDecode(utf8.decode(resp.bodyBytes));
  }

  String _image(String itemId, String type, SourceConfig cfg,
      {int maxWidth = 400}) {
    if (itemId.isEmpty) return '';
    return '$_base/Items/$itemId/Images/$type'
        '?maxWidth=$maxWidth&quality=90&api_key=${cfg.token}';
  }

  Vod _toVod(Map m, SourceConfig cfg) {
    final id = '${m['Id'] ?? ''}';
    final type = '${m['Type'] ?? ''}';
    final year = m['ProductionYear'];
    final rating = m['CommunityRating'];
    final remarks = [
      if (type == 'Series') '剧集',
      if (year != null) '$year',
      if (rating is num && rating > 0) '★${rating.toStringAsFixed(1)}',
      if ('${m['OfficialRating'] ?? ''}'.isNotEmpty)
        '${m['OfficialRating']}',
    ].join(' · ');
    return Vod(
      id: id,
      name: '${m['Name'] ?? ''}',
      pic: _image(id, 'Primary', cfg),
      remarks: remarks,
      year: year?.toString(),
      content: '${m['Overview'] ?? ''}',
    );
  }

  List<Vod> _items(dynamic data, SourceConfig cfg) {
    final list = data is Map ? data['Items'] : data;
    if (list is! List) return [];
    return list
        .whereType<Map>()
        .map((e) => _toVod(e.cast<String, dynamic>(), cfg))
        .where((v) => v.id.isNotEmpty && v.name.isNotEmpty)
        .toList();
  }

  @override
  Future<void> init(String? ext) async {}

  /// 首页：媒体库作分类 + 最新入库列表。
  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final cfg = await _config();
    final views = await _get('/Users/${cfg.userId}/Views');
    final cats = <Category>[];
    for (final v in ((views as Map)['Items'] as List?) ?? []) {
      if (v is! Map) continue;
      final ct = '${v['CollectionType'] ?? ''}';
      // 只收影视库；音乐/照片/书籍库跳过（本页是影视浏览）
      if (ct.isNotEmpty &&
          !['movies', 'tvshows', 'mixed', 'homevideos'].contains(ct)) {
        continue;
      }
      cats.add(Category(id: '${v['Id']}', name: '${v['Name'] ?? '媒体库'}'));
    }
    List<Vod> latest = [];
    try {
      final data = await _get('/Users/${cfg.userId}/Items/Latest',
          query: {'Limit': '30', 'Fields': 'Overview,ProductionYear'});
      latest = _items(data, cfg);
    } catch (_) {
      if (cats.isNotEmpty) latest = await category(cats.first.id, 1);
    }
    return (cats, latest);
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final cfg = await _config();
    const limit = 60;
    final data = await _get('/Users/${cfg.userId}/Items', query: {
      'ParentId': typeId,
      'Recursive': 'true',
      'IncludeItemTypes': 'Movie,Series,Video',
      'SortBy': 'DateCreated',
      'SortOrder': 'Descending',
      'StartIndex': '${(page - 1) * limit}',
      'Limit': '$limit',
      'Fields': 'Overview,ProductionYear',
    });
    return _items(data, cfg);
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final cfg = await _config();
    final data = await _get('/Users/${cfg.userId}/Items', query: {
      'SearchTerm': keyword,
      'Recursive': 'true',
      'IncludeItemTypes': 'Movie,Series,Video',
      'Limit': '60',
      'Fields': 'Overview,ProductionYear',
    });
    return _items(data, cfg);
  }

  /// 详情：电影单集；剧集按季分组选集（集 id=Episode Id）。
  @override
  Future<Vod?> detail(String id) async {
    final cfg = await _config();
    final m = (await _get('/Users/${cfg.userId}/Items/$id') as Map)
        .cast<String, dynamic>();
    final base = _toVod(m, cfg);
    final people = [
      for (final p in (m['People'] as List?) ?? [])
        if (p is Map && '${p['Type'] ?? ''}' == 'Actor') '${p['Name'] ?? ''}'
    ].where((s) => s.isNotEmpty).take(8).join(' ');
    final directors = [
      for (final p in (m['People'] as List?) ?? [])
        if (p is Map && '${p['Type'] ?? ''}' == 'Director')
          '${p['Name'] ?? ''}'
    ].where((s) => s.isNotEmpty).take(3).join(' ');
    final genres = [
      for (final g in (m['Genres'] as List?) ?? []) '$g'
    ].join(' / ');

    final froms = <String>[];
    final groups = <String>[];
    if ('${m['Type'] ?? ''}' == 'Series') {
      final seasons = await _get('/Shows/$id/Seasons',
          query: {'userId': cfg.userId});
      for (final s in ((seasons as Map)['Items'] as List?) ?? []) {
        if (s is! Map) continue;
        final seasonId = '${s['Id'] ?? ''}';
        final epsData = await _get('/Shows/$id/Episodes', query: {
          'userId': cfg.userId,
          'seasonId': seasonId,
          'Fields': 'Overview',
        });
        final eps = <String>[];
        for (final e in ((epsData as Map)['Items'] as List?) ?? []) {
          if (e is! Map) continue;
          final idx = e['IndexNumber'];
          final title = (idx != null ? '第$idx集 ' : '') +
              '${e['Name'] ?? ''}'.replaceAll(RegExp(r'[$#]'), ' ');
          eps.add('${title.trim()}\$${e['Id']}');
        }
        if (eps.isNotEmpty) {
          froms.add('${s['Name'] ?? '季'}');
          groups.add(eps.join('#'));
        }
      }
    } else {
      froms.add('播放');
      groups.add('播放\$$id');
    }
    return Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      remarks: base.remarks,
      year: base.year,
      area: genres.isEmpty ? null : genres,
      director: directors.isEmpty ? null : directors,
      actor: people.isEmpty ? null : people,
      content: base.content,
      playFrom: froms.isEmpty ? null : froms.join(r'$$$'),
      playUrl: groups.isEmpty ? null : groups.join(r'$$$'),
      backdrops: [_image(id, 'Backdrop', cfg, maxWidth: 1280)]
          .where((s) => s.isNotEmpty)
          .toList(),
    );
  }

  /// 播放：查 MediaSources 容器，iOS 可直放的走 static 直链，
  /// 其余走服务器 HLS 转码。查不到容器时默认直链。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final cfg = await _config();
    var container = '';
    try {
      final info = await _get('/Items/$id/PlaybackInfo',
          query: {'userId': cfg.userId});
      final sources = (info as Map)['MediaSources'] as List?;
      if (sources != null && sources.isNotEmpty && sources.first is Map) {
        container =
            '${(sources.first as Map)['Container'] ?? ''}'.toLowerCase();
      }
    } catch (_) {}
    _log(cfg, 'play $id container=$container');
    const direct = {'mp4', 'mov', 'm4v', 'mp3', 'aac'};
    final String url;
    if (container.isEmpty || direct.contains(container)) {
      url = '$_base/Videos/$id/stream?static=true&api_key=${cfg.token}';
    } else {
      // mkv/avi 等 iOS 播不了：服务器转码 HLS（h264+aac）
      url = '$_base/Videos/$id/master.m3u8?api_key=${cfg.token}'
          '&VideoCodec=h264&AudioCodec=aac'
          '&TranscodingMaxAudioChannels=2&SegmentContainer=ts'
          '&MinSegments=1&BreakOnNonKeyFrames=true';
    }
    return (
      url: url,
      parse: false,
      headers: {
        'X-Emby-Token': cfg.token,
        if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
      }
    );
  }

  /// 媒体信息：PlaybackInfo 的 MediaSources 全量解析
  /// （多版本逐条返回）。id 为电影 Id 或单集 Episode Id。
  /// 失败返回空列表，界面显示未知，不抛错挡详情页。
  Future<List<EmbyMediaInfo>> mediaInfo(String id) async {
    try {
      final cfg = await _config();
      final info = await _get('/Items/$id/PlaybackInfo',
          query: {'userId': cfg.userId});
      final sources = (info as Map)['MediaSources'] as List?;
      if (sources == null) return const [];
      int asInt(Object? v) => (v as num?)?.toInt() ?? 0;
      double asDouble(Object? v) => (v as num?)?.toDouble() ?? 0;
      final out = <EmbyMediaInfo>[];
      for (final s in sources) {
        if (s is! Map) continue;
        final m = s.cast<String, dynamic>();
        final streams = <EmbyStreamInfo>[];
        for (final st in (m['MediaStreams'] as List?) ?? const []) {
          if (st is! Map) continue;
          final j = st.cast<String, dynamic>();
          streams.add(EmbyStreamInfo(
            type: '${j['Type'] ?? ''}',
            codec: '${j['Codec'] ?? ''}',
            profile: '${j['Profile'] ?? ''}',
            displayTitle: '${j['DisplayTitle'] ?? ''}',
            language: '${j['Language'] ?? ''}',
            width: asInt(j['Width']),
            height: asInt(j['Height']),
            bitrate: asInt(j['BitRate']),
            // Emby 给 AverageFrameRate，Jellyfin 也有 RealFrameRate
            frameRate: asDouble(j['AverageFrameRate']) > 0
                ? asDouble(j['AverageFrameRate'])
                : asDouble(j['RealFrameRate']),
            bitDepth: asInt(j['BitDepth']),
            colorSpace: '${j['ColorSpace'] ?? ''}',
            colorTransfer: '${j['ColorTransfer'] ?? ''}',
            videoRange: '${j['VideoRange'] ?? ''}',
            channels: asInt(j['Channels']),
            channelLayout: '${j['ChannelLayout'] ?? ''}',
            sampleRate: asInt(j['SampleRate']),
            isDefault: j['IsDefault'] == true,
          ));
        }
        out.add(EmbyMediaInfo(
          name: '${m['Name'] ?? ''}',
          container: '${m['Container'] ?? ''}',
          path: '${m['Path'] ?? ''}',
          sizeBytes: asInt(m['Size']),
          bitrate: asInt(m['Bitrate']),
          // RunTimeTicks 是 100 纳秒单位
          runtimeSec: asInt(m['RunTimeTicks']) ~/ 10000000,
          streams: streams,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }
}

/// Emby/Jellyfin 章节（Items.Chapters）：[markerType] Emby 有
/// IntroStart/IntroEnd/CreditsStart 等标记，Jellyfin 一般只有 Chapter。
class EmbyChapter {
  final String name;
  final double startSec;
  final String markerType;
  const EmbyChapter(
      {required this.name, required this.startSec, this.markerType = ''});
}

/// 可跳片段：type=intro（片头）/ credits（片尾），[endSec] 为 null
/// 表示到片尾（credits）或未知。
class EmbySkipSegment {
  final String type;
  final double startSec;
  final double? endSec;
  final String source; // chapters / mediaSegments / introSkipper
  const EmbySkipSegment({
    required this.type,
    required this.startSec,
    this.endSec,
    required this.source,
  });
}

/// 章节/跳过片段拉取（静态工具，见 [fetchSkipInfo]）。
class EmbySkipInfo {
  /// 从播放直链（/Videos/{id}/stream|master.m3u8?api_key=…）反推
  /// 服务器与条目 id，拉章节 + 跳过片段。非 Emby/Jellyfin 链接、
  /// 拉取失败都返回空，不挡播放。播放页 resolver 只回 url/headers，
  /// 章节只能这样带外补拉（3 秒超时，与起播并行）。
  static Future<({List<EmbyChapter> chapters, List<EmbySkipSegment> segments})>
      fetchSkipInfo(String playUrl, Map<String, String> headers) async {
    const empty = (chapters: <EmbyChapter>[], segments: <EmbySkipSegment>[]);
    final uri = Uri.tryParse(playUrl);
    if (uri == null || !uri.hasScheme) return empty;
    final m = RegExp(r'^(.*?)/Videos/([^/]+)/').firstMatch(uri.path);
    if (m == null) return empty;
    final prefix = m.group(1) ?? '';
    final itemId = Uri.decodeComponent(m.group(2)!);
    final base = '${uri.scheme}://${uri.authority}$prefix';
    final token = uri.queryParameters['api_key'] ??
        headers['X-Emby-Token'] ??
        headers['x-emby-token'] ??
        '';
    final reqHeaders = <String, String>{
      if (token.isNotEmpty) 'X-Emby-Token': token,
      'X-Emby-Authorization': EmbySpider._authHeader,
      if ((headers['Cookie'] ?? '').isNotEmpty) 'Cookie': headers['Cookie']!,
    };
    Future<dynamic> getJson(String path) async {
      final u = Uri.parse('$base$path').replace(queryParameters: {
        if (token.isNotEmpty) 'api_key': token,
      });
      final resp = await http
          .get(u, headers: reqHeaders)
          .timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) return null;
      return jsonDecode(utf8.decode(resp.bodyBytes));
    }

    // 三路并行：条目章节、Jellyfin MediaSegments（10.10+，Intro/Outro）、
    // Intro Skipper 插件旧接口。任一失败不影响其余。
    final results = await Future.wait<dynamic>([
      getJson('/Items/$itemId').catchError((_) => null),
      getJson('/MediaSegments/$itemId').catchError((_) => null),
      getJson('/Episode/$itemId/IntroSkipperSegments')
          .catchError((_) => null),
    ]);
    final chapters = parseChapters(results[0]);
    var segments = <EmbySkipSegment>[
      ...parseMediaSegments(results[1]),
      ...parseIntroSkipper(results[2]),
    ];
    if (segments.isEmpty) segments = deriveSegments(chapters);
    return (chapters: chapters, segments: segments);
  }

  static double _ticksToSec(dynamic ticks) =>
      ticks is num ? ticks / 10000000.0 : 0;

  /// Items 详情 JSON -> 章节列表（按开始时间排序）。
  static List<EmbyChapter> parseChapters(dynamic data) {
    if (data is! Map) return const [];
    final list = data['Chapters'];
    if (list is! List) return const [];
    final out = <EmbyChapter>[];
    for (final e in list) {
      if (e is! Map) continue;
      out.add(EmbyChapter(
        name: '${e['Name'] ?? ''}',
        startSec: _ticksToSec(e['StartPositionTicks']),
        markerType: '${e['MarkerType'] ?? ''}',
      ));
    }
    out.sort((a, b) => a.startSec.compareTo(b.startSec));
    return out;
  }

  /// Jellyfin MediaSegments：Items[{Type: Intro/Outro/…, StartTicks, EndTicks}]。
  static List<EmbySkipSegment> parseMediaSegments(dynamic data) {
    if (data is! Map) return const [];
    final list = data['Items'];
    if (list is! List) return const [];
    final out = <EmbySkipSegment>[];
    for (final e in list) {
      if (e is! Map) continue;
      final type = '${e['Type'] ?? ''}'.toLowerCase();
      final mapped = type == 'intro'
          ? 'intro'
          : (type == 'outro' || type == 'credits')
              ? 'credits'
              : null;
      if (mapped == null) continue;
      final start = _ticksToSec(e['StartTicks']);
      final end = _ticksToSec(e['EndTicks']);
      if (end > start) {
        out.add(EmbySkipSegment(
            type: mapped,
            startSec: start,
            endSec: end,
            source: 'mediaSegments'));
      }
    }
    return out;
  }

  /// Intro Skipper 插件：{Introduction:{Start,End}, Credits:{Start,End}}（秒）。
  static List<EmbySkipSegment> parseIntroSkipper(dynamic data) {
    if (data is! Map) return const [];
    final out = <EmbySkipSegment>[];
    void add(String key, String type) {
      final seg = data[key];
      if (seg is! Map) return;
      final start = (seg['Start'] as num?)?.toDouble();
      final end = (seg['End'] as num?)?.toDouble();
      if (start != null && end != null && end > start) {
        out.add(EmbySkipSegment(
            type: type, startSec: start, endSec: end, source: 'introSkipper'));
      }
    }

    add('Introduction', 'intro');
    add('Credits', 'credits');
    return out;
  }

  /// 从章节推导片头/片尾片段：Emby MarkerType 标记优先，
  /// 其次章节名含片头/Intro/Opening/OP、片尾/Credits/Ending/ED。
  /// 片段终点取下一章节开始（credits 无下一章则到片尾）。
  static List<EmbySkipSegment> deriveSegments(List<EmbyChapter> chapters) {
    if (chapters.isEmpty) return const [];
    final out = <EmbySkipSegment>[];
    double? introStart;
    double? introEnd;
    double? creditsStart;
    for (var i = 0; i < chapters.length; i++) {
      final c = chapters[i];
      final next =
          i + 1 < chapters.length ? chapters[i + 1].startSec : null;
      final marker = c.markerType.toLowerCase();
      final name = c.name.toLowerCase();
      if (marker == 'introstart') introStart = c.startSec;
      if (marker == 'introend') introEnd = c.startSec;
      if (marker == 'creditsstart') creditsStart = c.startSec;
      final isIntroName = name.contains('片头') ||
          name.contains('intro') ||
          name.contains('opening') ||
          RegExp(r'\bop\b').hasMatch(name);
      final isCreditsName = name.contains('片尾') ||
          name.contains('credits') ||
          name.contains('ending') ||
          RegExp(r'\bed\b').hasMatch(name);
      if (isIntroName && introStart == null && next != null) {
        introStart = c.startSec;
        introEnd ??= next;
      }
      if (isCreditsName && creditsStart == null) {
        creditsStart = c.startSec;
      }
    }
    if (introStart != null && introEnd != null && introEnd > introStart) {
      out.add(EmbySkipSegment(
          type: 'intro',
          startSec: introStart,
          endSec: introEnd,
          source: 'chapters'));
    }
    if (creditsStart != null) {
      out.add(EmbySkipSegment(
          type: 'credits', startSec: creditsStart, source: 'chapters'));
    }
    return out;
  }
}
