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
  final String videoRangeType; // DOVIWithHDR10 / DOVIWithHLG / HDR10 ...

  bool get isDolbyVision =>
      videoRange.toUpperCase().contains('DOVI') ||
      videoRangeType.toUpperCase().contains('DOVI');

  /// 动态范围显示名：杜比视界带兼容层说明，其余原样。
  String get rangeLabel {
    if (!isDolbyVision) return videoRange;
    final t = videoRangeType.toUpperCase();
    if (t.contains('WITHHDR10')) return '杜比视界 · HDR10 兼容';
    if (t.contains('WITHHLG')) return '杜比视界 · HLG 兼容';
    if (t.contains('WITHSDR')) return '杜比视界 · SDR 兼容';
    return '杜比视界';
  }
  final int channels;
  final String channelLayout;
  final int sampleRate;
  final bool isDefault;
  final String aspectRatio; // 长宽比，如 119:90 / 4:3
  final double level; // 编码等级，如 31.0
  final bool? isInterlaced; // 交错，服务器没给为 null 不显示
  final String colorPrimaries; // 基色
  final String pixelFormat; // 像素格式，如 yuv420p
  final bool? isExternal; // 外部轨
  final bool? isForced;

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
    this.videoRangeType = '',
    this.channels = 0,
    this.channelLayout = '',
    this.sampleRate = 0,
    this.isDefault = false,
    this.aspectRatio = '',
    this.level = 0,
    this.isInterlaced,
    this.colorPrimaries = '',
    this.pixelFormat = '',
    this.isExternal,
    this.isForced,
  });
}


/// Emby/Jellyfin 条目（独立 Emby 页用，字段比 Vod 全）。
class EmbyItem {
  final String id;
  final String name;
  final String type; // Movie / Series / Episode / Video
  final String poster;
  final String backdrop;
  final String overview;
  final int? year;
  final double rating;
  final String officialRating;
  final int runtimeMin;
  final int runtimeSec; // 精确总时长（秒），续播按钮显示「共 xx:xx」用
  final int childCount; // 剧集总集数 / 库条目数
  final List<String> genres;
  final List<({String name, String role, String image})> people;
  final Map<String, String> providerIds;
  final bool isFavorite;
  final bool played;
  final int positionSec; // UserData 续播位置
  final int indexNumber; // 集号
  final int parentIndexNumber; // 季号
  final String seriesName;
  final String premiereDate;
  final List<String> studios; // 制作方（详情底部文件卡首行，如 TBS · JNN）
  final String dateCreated; // 入库时间（底部文件卡）
  final String logo; // Logo 图标题（详情页大标题图）
  final double criticRating; // 烂番茄等影评人评分（0=无）
  final List<String> backdrops; // 全部背景图（艺术图横滑）
  final String still; // 集剧照（Primary 有 tag 才有，无 tag 空，不拼 404）
  final int videoWidth; // MediaSources 视频轨宽（0=服务器没给）
  final int videoHeight;
  final double frameRate; // 帧率（0=没给/异常值）
  final int fileSizeBytes; // 文件大小（0=没给）
  const EmbyItem({
    required this.id,
    required this.name,
    this.type = '',
    this.poster = '',
    this.backdrop = '',
    this.overview = '',
    this.year,
    this.rating = 0,
    this.officialRating = '',
    this.runtimeMin = 0,
    this.runtimeSec = 0,
    this.childCount = 0,
    this.genres = const [],
    this.people = const [],
    this.providerIds = const {},
    this.isFavorite = false,
    this.played = false,
    this.positionSec = 0,
    this.indexNumber = 0,
    this.parentIndexNumber = 0,
    this.seriesName = '',
    this.premiereDate = '',
    this.studios = const [],
    this.dateCreated = '',
    this.logo = '',
    this.criticRating = 0,
    this.backdrops = const [],
    this.still = '',
    this.videoWidth = 0,
    this.videoHeight = 0,
    this.frameRate = 0,
    this.fileSizeBytes = 0,
  });
  bool get isSeries => type == 'Series';
  String get metaLine => [
        if (runtimeMin > 0) '$runtimeMin 分钟',
        if (year != null) '$year',
        if (rating > 0) '★${rating.toStringAsFixed(1)}',
        if (childCount > 0 && isSeries) '共 $childCount 集',
        if (officialRating.isNotEmpty) officialRating,
      ].join(' · ');
}

/// 媒体库（Views 一条）。
class EmbyLibrary {
  final String id;
  final String name;
  final String collectionType;
  final int childCount;
  const EmbyLibrary(
      {required this.id,
      required this.name,
      this.collectionType = '',
      this.childCount = 0});
}

/// 服务器总量统计（底部 电影/节目/集数 三卡）。
class EmbyCounts {
  final int movies;
  final int series;
  final int episodes;
  const EmbyCounts(
      {required this.movies, required this.series, required this.episodes});
  bool get isEmpty => movies == 0 && series == 0 && episodes == 0;
}

/// Emby 详情聚合：条目 + 季/选集 + 类似作品。
class EmbyDetail {
  final EmbyItem item;
  final List<({String name, List<EmbyItem> episodes})> seasons;
  final List<EmbyItem> similar;
  const EmbyDetail(
      {required this.item, this.seasons = const [], this.similar = const []});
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

  /// 配置静态缓存：Emby 页每次访问都新建 spider 实例，
  /// 不缓存就每请求重读本地配置。登录后失效重读。
  static final Map<String, SourceConfig> _cfgCache = {};

  /// 登录单飞：首页三路并行请求 token 为空时只登一次，
  /// 旧版三路各登一遍、互相覆盖 token。
  static final Map<String, Future<void>> _loginFlight = {};

  /// 全局 keep-alive 客户端：复用 TCP/TLS 连接，进服不再每请求握手。
  static final http.Client _client = http.Client();

  /// 手动选定的线路（胶囊菜单「切换线路」），按服务器记，
  /// 新建 spider 实例时沿用；没选过用主线路。
  static final Map<String, String> _preferredBase = {};

  /// 当前实际连通的线路（主线路失败切备用后更新）。
  late String _base = _preferredBase[server] ?? server;

  /// 当前线路地址（菜单打勾用）。
  String get currentBase => _base;

  /// 手动切换线路：之后 API/图片/播放都走这条，
  /// 连不上仍按原策略自动试其他备用线路。
  void useBase(String line) {
    _base = line;
    _preferredBase[server] = line;
  }

  Future<SourceConfig> _config() async {
    if (_cfg != null) return _cfg!;
    final hit = _cfgCache[server];
    if (hit != null) return _cfg = hit;
    final cfg = await SourceConfigs.load(server);
    _cfgCache[server] = cfg;
    return _cfg = cfg;
  }

  /// 确保已登录（token/userId 齐全），并发调用只登一次。
  Future<SourceConfig> _ensureAuth() async {
    var cfg = await _config();
    if (cfg.token.isNotEmpty && cfg.userId.isNotEmpty) return cfg;
    if (cfg.username.isEmpty) {
      throw Exception('Emby/Jellyfin 未登录，请重新添加服务器登录');
    }
    final flight = _loginFlight.putIfAbsent(server, () async {
      try {
        await login(
            server: server,
            username: cfg.username,
            password: cfg.password,
            backups: cfg.backupServers);
      } finally {
        _loginFlight.remove(server);
      }
    });
    await flight;
    _cfg = null;
    _cfgCache.remove(server);
    cfg = await _config();
    return cfg;
  }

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
    final resp = await _client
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
    _cfgCache.remove(configKey);
    return '${j['ServerName'] ?? user['ServerName'] ?? ''}';
  }

  Future<dynamic> _get(String path,
      {Map<String, String> query = const {}, bool retryLogin = true}) async {
    final cfg = await _ensureAuth();
    final uri = Uri.parse('$_base$path').replace(queryParameters: {
      ...query,
      'api_key': cfg.token,
    });
    // Worker 中转只套 API 请求；图片/播放直链不套（流量大、要 Range）。
    final url = cfg.relay(uri.toString());
    http.Response resp;
    try {
      resp = await _client.get(Uri.parse(url), headers: {
        'X-Emby-Token': cfg.token,
        'X-Emby-Authorization': _authHeader,
        'Authorization': '$_authHeader, Token="${cfg.token}"',
        if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
      }).timeout(const Duration(seconds: 15));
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
      _cfg = null;
      _cfgCache.remove(server);
      await _forceRelogin(cfg);
      return _get(path, query: query, retryLogin: false);
    }
    if (resp.statusCode != 200) {
      throw Exception('服务器返回 HTTP ${resp.statusCode}（$path）');
    }
    return jsonDecode(utf8.decode(resp.bodyBytes));
  }


  /// POST/DELETE（PlaybackInfo、收藏、已看）。401 时重登重试一次，
  /// 主线路连不上切备用线路（与 _get 同策略）。
  Future<dynamic> _send(String method, String path,
      {Map<String, String> query = const {},
      Object? body,
      bool retryLogin = true}) async {
    final cfg = await _ensureAuth();
    final uri = Uri.parse('$_base$path')
        .replace(queryParameters: {...query, 'api_key': cfg.token});
    final headers = {
      'Content-Type': 'application/json',
      'X-Emby-Token': cfg.token,
      'X-Emby-Authorization': _authHeader,
      'Authorization': '$_authHeader, Token="${cfg.token}"',
      if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
    };
    http.Response resp;
    try {
      final req = http.Request(method, uri)..headers.addAll(headers);
      if (body != null) req.body = jsonEncode(body);
      resp = await http.Response.fromStream(
          await _client.send(req).timeout(const Duration(seconds: 15)));
    } catch (e) {
      String? next;
      for (final b in cfg.backupServers) {
        if (b.isNotEmpty && b != _base) {
          next = b;
          break;
        }
      }
      if (next == null) {
        throw Exception(EmbySpider.friendlyError(e, _base));
      }
      _base = next;
      return _send(method, path,
          query: query, body: body, retryLogin: retryLogin);
    }
    _log(cfg, '$method $path -> HTTP ${resp.statusCode}');
    if ((resp.statusCode == 401 || resp.statusCode == 403) &&
        retryLogin &&
        cfg.username.isNotEmpty) {
      _cfg = null;
      _cfgCache.remove(server);
      await _forceRelogin(cfg);
      return _send(method, path,
          query: query, body: body, retryLogin: false);
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('服务器返回 HTTP ${resp.statusCode}（$path）');
    }
    if (resp.bodyBytes.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {
      return null;
    }
  }

  String _image(String itemId, String type, SourceConfig cfg,
      {int maxWidth = 640, int quality = 90, String tag = ''}) {
    if (itemId.isEmpty) return '';
    return '$_base/Items/$itemId/Images/$type'
        '?maxWidth=$maxWidth&quality=$quality'
        '${tag.isEmpty ? '' : '&tag=$tag'}&api_key=${cfg.token}';
  }

  Vod _toVod(Map m, SourceConfig cfg) {
    final id = '${m['Id'] ?? ''}';
    final type = '${m['Type'] ?? ''}';
    final year = m['ProductionYear'];
    final rating = m['CommunityRating'];
    // 集数同 _toItem：RecursiveItemCount 才是全部集数，
    // ChildCount 是季数不能用；没给就只写「剧集」。
    final epCount = (m['RecursiveItemCount'] as num?)?.toInt() ?? 0;
    final remarks = [
      if (type == 'Series') epCount > 0 ? '共$epCount集' : '剧集',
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
          query: {
            'Limit': '30',
            'Fields': 'Overview,ProductionYear,RecursiveItemCount'
          });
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
      'Fields': 'Overview,ProductionYear,RecursiveItemCount',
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
      'Fields': 'Overview,ProductionYear,RecursiveItemCount',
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
      backdrops: [_image(id, 'Backdrop', cfg, maxWidth: 1280, quality: 80)]
          .where((s) => s.isNotEmpty)
          .toList(),
    );
  }

  /// token 失效强制重登（清缓存后走单飞登录）。
  Future<void> _forceRelogin(SourceConfig old) async {
    // 先把旧 token 清掉，_ensureAuth 才会真登
    final cleared = old.copyWith(token: '', userId: '');
    await SourceConfigs.save(server, cleared);
    _cfg = cleared;
    _cfgCache[server] = cleared;
    await _ensureAuth();
  }

  /// PlaybackInfo 缓存（按服务器+条目，2 分钟）：详情页媒体信息
  /// 先拉一次，点播放直接命中，不再等一轮 POST（点播卡住主因之一）。
  static final Map<String, ({DateTime at, Map<String, dynamic> info})>
      _pbCache = {};

  Future<Map<String, dynamic>> _playbackInfo(String id,
      {bool forceFresh = false}) async {
    final key = '$server|$id';
    final hit = _pbCache[key];
    // forceFresh（点播放）也复用 15 秒内的新缓存：详情页刚拉过
    // 就点播时省一轮 POST 起播；会话回收风险只在播过又停之后，
    // 15 秒窗口内未开播不存在。超过则照旧新拉。
    if (hit != null &&
        DateTime.now().difference(hit.at) <
            (forceFresh
                ? const Duration(seconds: 15)
                : const Duration(minutes: 2))) {
      return hit.info;
    }
    final cfg = await _ensureAuth();
    final info = await _send('POST', '/Items/$id/PlaybackInfo',
        query: {'userId': cfg.userId},
        body: {
          'UserId': cfg.userId,
          // 优先最高画质：120Mbps 上限不主动压画质（原画直放/
          // 高码率转码），卡顿时用户可在画质菜单切低档，
          // 候选链低码率档仍作起播失败兜底。
          'MaxStreamingBitrate': 120000000,
          'EnableDirectPlay': true,
          'EnableDirectStream': true,
          'EnableTranscoding': true,
          'AllowVideoStreamCopy': true,
          'AllowAudioStreamCopy': true,
          // .strm/.cas 占位源开直播流会挂住等流，关掉让服务器
          // 走普通转码决策（候选链也已把占位源排除直放）。
          'AutoOpenLiveStream': false,
          // 不选字幕：默认字幕走 Encode 烧录会把 stream-copy
          // 变成全量重编码，起播极慢甚至失败（所有服共性）。
          'SubtitleStreamIndex': -1,
          'DeviceProfile': {
            'Name': 'Sorce iOS',
            'MaxStreamingBitrate': 120000000,
            'DirectPlayProfiles': [
              {
                'Container': 'mp4,mov,m4v',
                'Type': 'Video',
                // 只声明 AVPlayer 真能播的：hevc 仅限 mp4/mov；
                // 音频 dts/truehd/flac/opus 不声明，服务器会转码
                'VideoCodec': 'h264,hevc',
                'AudioCodec': 'aac,mp3,ac3,eac3,alac',
              },
              {'Container': 'mp3,aac,m4a', 'Type': 'Audio'},
            ],
            // CodecProfiles 用 Emby/Jellyfin 长-standing 的
            // ProfileCondition 写法（Condition/Property/Value/
            // IsRequired，EqualsAny 值以 | 分隔）：hevc 只认
            // 8bit Main（Main10/HDR 交给服务器转码，不再误判直放），
            // h264 只认 8bit（Hi10P 直放必黑屏）。
            'CodecProfiles': [
              {
                'Type': 'Video',
                'Codec': 'hevc',
                'Conditions': [
                  {
                    'Condition': 'LessThanEqual',
                    'Property': 'VideoBitDepth',
                    'Value': '8',
                    'IsRequired': false,
                  },
                  {
                    'Condition': 'EqualsAny',
                    'Property': 'VideoProfile',
                    'Value': 'main',
                    'IsRequired': false,
                  },
                ],
              },
              {
                'Type': 'Video',
                'Codec': 'h264',
                'Conditions': [
                  {
                    'Condition': 'LessThanEqual',
                    'Property': 'VideoBitDepth',
                    'Value': '8',
                    'IsRequired': false,
                  },
                ],
              },
            ],
            'TranscodingProfiles': [
              {
                'Container': 'ts',
                'Type': 'Video',
                'Protocol': 'hls',
                'VideoCodec': 'h264',
                'AudioCodec': 'aac',
                'Context': 'Streaming',
                'MaxAudioChannels': '2',
                'MinSegments': 1,
                'BreakOnNonKeyFrames': true,
              },
            ],
            'SubtitleProfiles': [
              {'Format': 'vtt', 'Method': 'External'},
              {'Format': 'srt', 'Method': 'External'},
            ],
          },
        });
    final map = (info as Map).cast<String, dynamic>();
    if (_pbCache.length >= 30) _pbCache.remove(_pbCache.keys.first);
    _pbCache[key] = (at: DateTime.now(), info: map);
    return map;
  }

  /// 播放候选链：按兼容性排序的多个地址，播放页一个失败
  /// 自动切下一个，不再一条地址判死。
  /// - 干净 h264 / 8bit SDR hevc（mp4/mov/m4v）：[直放, 转码, 低码率转码]
  /// - 杜比视界 mp4/mov（Profile 5/8 单层）：直放优先。AVPlayer
  ///   原生支持 P5/P8.1/P8.4，转码必丢杜比视界（降 HDR/SDR），
  ///   旧版一律转码优先等于永远点不亮 DV。黑屏看门狗兜底切转码。
  /// - mkv/ts/m2ts 且编码兼容（h264/hevc + aac/ac3/eac3 等）：
  ///   本地重封装优先（免服务器转码冷启动，DV 保留 dvcC/RPU，
  ///   见 RemuxProxy），失败切服务器转码。安卓 ExoPlayer 原生
  ///   认这些容器，直接直放。
  /// - HEVC 10bit/HDR/Main10/4K（mp4/mov）：AVPlayer 原生解，
  ///   直放优先，黑屏看门狗兜底切转码；仅 RExt/4:2:2/8K 等
  ///   真播不了的规格转码优先。
  /// - .cas/.strm 占位（云盘 strm）：static 直链优先（播放页
  ///   MPV 内核解内层文件），[直链, 转码, 低码率转码]；
  ///   旧版排除直放只剩转码，冷启动超时全灭（2026-12-21）。
  /// - 不兼容编码：[转码, 低码率转码, 直链垫底]
  /// 全部 MediaSources 都评估，选最兼容的一条（多版本时
  /// 不再无条件挑第一个 Supports* 的）。
  Future<List<({String url, Map<String, String> headers})>>
      playCandidates(String id) async {
    var cfg = await _ensureAuth();

    Map<String, String> makeHeaders() => <String, String>{
          'X-Emby-Token': cfg.token,
          'X-MediaBrowser-Token': cfg.token,
          'Authorization': '$_authHeader, Token="${cfg.token}"',
          if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
        };

    /// 相对地址补全。_base 可能带反代前缀（如 https://host/emby）：
    /// TranscodingUrl 常已带该前缀（/emby/Videos/...），不能拼成
    /// /emby/emby；裸 /Videos/... 则要补上前缀；无斜杠相对路径
    /// 按前缀下相对处理。
    String abs(String u) {
      final s = u.trim();
      if (s.startsWith('http://') || s.startsWith('https://')) return s;
      final baseUri = Uri.tryParse(_base);
      if (baseUri == null || !baseUri.hasScheme || baseUri.host.isEmpty) {
        final b = _base.replaceAll(RegExp(r'/+$'), '');
        return '$b${s.startsWith('/') ? '' : '/'}$s';
      }
      if (s.startsWith('//')) return '${baseUri.scheme}:$s';
      final origin = '${baseUri.scheme}://${baseUri.authority}';
      var prefix = baseUri.path.replaceAll(RegExp(r'/+$'), '');
      if (prefix == '/') prefix = '';
      if (s.startsWith('/')) {
        if (prefix.isEmpty ||
            s == prefix ||
            s.startsWith('$prefix/') ||
            s.startsWith('$prefix?')) {
          return '$origin$s';
        }
        return '$origin$prefix$s';
      }
      return '$origin$prefix/$s';
    }

    /// 字符串级改写单个 query 参数：不走 Uri.queryParameters
    /// 解码/重编码整串（会改写转码参数的编码形态、参数顺序），
    /// 只替换同名参数的值（或缺失时末尾追加），其余字节原样保留。
    String setQueryParam(String url, String key, String value) {
      final hash = url.indexOf('#');
      final frag = hash >= 0 ? url.substring(hash) : '';
      final main = hash >= 0 ? url.substring(0, hash) : url;
      final q = main.indexOf('?');
      final enc = Uri.encodeQueryComponent(value);
      if (q < 0) return '$main?$key=$enc$frag';
      final path = main.substring(0, q);
      final query = main.substring(q + 1);
      if (query.isEmpty) return '$path?$key=$enc$frag';
      var replaced = false;
      final parts = query.split('&').map((p) {
        final eq = p.indexOf('=');
        final k = eq >= 0 ? p.substring(0, eq) : p;
        if (!replaced && k.toLowerCase() == key.toLowerCase()) {
          replaced = true;
          return '$k=$enc';
        }
        return p;
      }).toList();
      if (!replaced) parts.add('$key=$enc');
      return '$path?${parts.join('&')}$frag';
    }

    /// 补/刷新 api_key：缺失时追加；已有但与当前 token 不同
    /// （401 重登换了 token、或 PlaybackInfo 命中旧缓存）时
    /// 只替换该值，避免拿旧 token 播放必 401。
    // 双拼写都带：Emby 认 api_key，Jellyfin 12+ 在 /Videos/
    // 下只认 ApiKey（api_key 静默 401，清单拉不到就像播不了）；
    // 多带一个参数两边都忽略。AVPlayer 分片请求不带自定义
    // header，query 里的 token 是分片唯一的鉴权。
    String withKey(String u) =>
        setQueryParam(setQueryParam(abs(u), 'api_key', cfg.token),
            'ApiKey', cfg.token);

    String transcodeUrl(String msId, String playSessionId) {
      var u = abs('/Videos/$id/master.m3u8');
      if (msId.isNotEmpty) u = setQueryParam(u, 'MediaSourceId', msId);
      u = setQueryParam(u, 'DeviceId', 'sorce-player');
      if (playSessionId.isNotEmpty) {
        u = setQueryParam(u, 'PlaySessionId', playSessionId);
      }
      u = setQueryParam(u, 'VideoCodec', 'h264');
      u = setQueryParam(u, 'AudioCodec', 'aac');
      u = setQueryParam(u, 'TranscodingMaxAudioChannels', '2');
      u = setQueryParam(u, 'SegmentContainer', 'ts');
      u = setQueryParam(u, 'MinSegments', '1');
      u = setQueryParam(u, 'BreakOnNonKeyFrames', 'true');
      return withKey(u);
    }

    /// 低码率转码档：改写已有同名参数（TranscodingUrl 里可能
    /// 已带 VideoBitrate 等），没有则追加；其余参数原样保留。
    var sessionSeq = 0;
    String freshSession() =>
        'sorce-${DateTime.now().millisecondsSinceEpoch}-${sessionSeq++}';

    /// 低码率档必须换新 PlaySessionId：同会话改码率参数，
    /// 服务器按旧会话参数校验直接回 400（候选1/2 首分片
    /// 双双 HTTP 400 的根源之一）。
    String lowTranscode(String transcode) {
      var u = setQueryParam(transcode, 'PlaySessionId', freshSession());
      u = setQueryParam(u, 'VideoBitrate', '8000000');
      u = setQueryParam(u, 'AudioBitrate', '128000');
      u = setQueryParam(u, 'MaxWidth', '1920');
      return u;
    }

    /// _playbackInfo 里 401 重登会换 token，本方法开头捕获的
    /// cfg 是旧对象；强制重读（命中内存缓存，不多一次请求），
    /// headers/api_key 一律用重读后的 token。
    Future<void> reloadCfg() async {
      _cfg = null;
      try {
        cfg = await _config();
        if (cfg.token.isEmpty) cfg = await _ensureAuth();
      } catch (_) {
        // 重读失败保留旧 cfg，候选仍按旧 token 构造、由探测报错
      }
    }

    String sanitizeForLog(Object e) => '$e'.replaceAll(
        RegExp(r'(api_key|token)=[^&\s]+', caseSensitive: false),
        r'$1=***');

    try {
      // 播放必须新拉 PlaybackInfo：详情媒体信息缓存的
      // PlaySessionId/TranscodingUrl 可能已被上次播放的
      // Stopped+ActiveEncodings 清理回收，复用旧会话
      // 拉 master 只会一直等不到分片。媒体信息展示仍走缓存。
      final map = await _playbackInfo(id, forceFresh: true);
      await reloadCfg();
      final headers = makeHeaders();
      final playSessionId = '${map['PlaySessionId'] ?? ''}';
      final sources = (map['MediaSources'] as List?) ?? const [];

      // 评估全部 MediaSources：cls 0=干净直放 1=hevc 高规格
      // （转码优先）2=只能转码；同 cls 内优先有转码兜底、
      // 分辨率/码率最高的版本（优先最高画质）。
      ({
        Map<String, dynamic> src,
        int cls,
        int score,
        String container,
        String vCodec,
        String aCodec,
        bool placeholder,
        String innerExt,
        bool hevcRisk,
        bool dolbyVision,
        String remuxExt,
      })? best;
      for (final e in sources) {
        if (e is! Map) continue;
        final m = e.cast<String, dynamic>();
        final container = '${m['Container'] ?? ''}'.toLowerCase().trim();
        final containers =
            container.split(',').map((c) => c.trim()).toSet();
        final path = '${m['Path'] ?? ''}'.toLowerCase();
        final placeholder = path.endsWith('.cas') ||
            path.endsWith('.strm') ||
            containers.contains('cas') ||
            containers.contains('strm');
        // 占位源内层真实容器：xxx.mp4.cas / xxx.mkv.strm 的
        // 内层扩展名，或 Container 里 cas/strm 之外的那个。
        // static 直链要带 stream.<内层>，播放页据此选内核。
        var innerExt = '';
        if (placeholder) {
          var stem = path;
          for (final suf in const ['.cas', '.strm']) {
            if (stem.endsWith(suf)) stem = stem.substring(0, stem.length - suf.length);
          }
          final dot = stem.lastIndexOf('.');
          if (dot > 0 && dot < stem.length - 1) {
            final e = stem.substring(dot + 1);
            if (RegExp(r'^[a-z0-9]{2,5}$').hasMatch(e)) innerExt = e;
          }
          if (innerExt.isEmpty) {
            innerExt = containers.firstWhere(
                (c) => c != 'cas' && c != 'strm' && c.isNotEmpty,
                orElse: () => '');
          }
        }
        var vCodec = '', aCodec = '', vProfile = '';
        var videoRange = '', videoRangeType = '';
        var bitDepth = 0, width = 0, height = 0;
        var hasVideo = false, hasAudio = false;
        for (final st in (m['MediaStreams'] as List?) ?? const []) {
          if (st is! Map) continue;
          final type = '${st['Type'] ?? ''}';
          if (type == 'Video' && !hasVideo) {
            hasVideo = true;
            vCodec = '${st['Codec'] ?? ''}'.toLowerCase();
            vProfile = '${st['Profile'] ?? ''}'.toLowerCase();
            videoRange = '${st['VideoRange'] ?? ''}'.toLowerCase();
            videoRangeType = '${st['VideoRangeType'] ?? ''}'.toLowerCase();
            bitDepth = (st['BitDepth'] as num?)?.toInt() ?? 0;
            width = (st['Width'] as num?)?.toInt() ?? 0;
            height = (st['Height'] as num?)?.toInt() ?? 0;
          } else if (type == 'Audio' &&
              (!hasAudio || st['IsDefault'] == true)) {
            hasAudio = true;
            aCodec = '${st['Codec'] ?? ''}'.toLowerCase();
          }
        }
        const directContainers = {'mp4', 'mov', 'm4v', 'mp3', 'aac', 'm4a'};
        const okAudio = {'aac', 'mp3', 'ac3', 'eac3', 'alac'};
        final containerOk = containers.any(directContainers.contains);
        final directUrl0 = '${m['DirectStreamUrl'] ?? ''}';
        final supportsKnown = m.containsKey('SupportsDirectPlay') ||
            m.containsKey('SupportsDirectStream');
        final supportsDirect = m['SupportsDirectPlay'] == true ||
            m['SupportsDirectStream'] == true ||
            directUrl0.isNotEmpty;
        final supportsTranscoding = m['SupportsTranscoding'] == true ||
            '${m['TranscodingUrl'] ?? ''}'.isNotEmpty;
        // 无视频轨（纯音频）或编码未知时，信服务器按
        // DeviceProfile 给的 Supports* 判断；已知编码则自己判。
        final videoKnown = hasVideo && vCodec.isNotEmpty;
        final videoOk = !videoKnown
            ? (!hasVideo || !supportsKnown || supportsDirect)
            : (vCodec == 'h264' || vCodec == 'hevc' || vCodec == 'h265');
        final audioOk =
            !hasAudio || aCodec.isEmpty || okAudio.contains(aCodec);
        final h264TenBit = vCodec == 'h264' &&
            (bitDepth > 8 ||
                vProfile.contains('high 10') ||
                vProfile.contains('high10'));
        final isHevc = vCodec == 'hevc' || vCodec == 'h265';
        final dolbyVision = videoRange.contains('dovi') ||
            videoRangeType.contains('dovi') ||
            vCodec == 'dvhe' ||
            vCodec == 'dvh1';
        // DV mp4/mov 单层 AVPlayer 原生播，不按 hevcRisk 降级。
        final dvDirect = dolbyVision && containerOk && isHevc;
        // mkv/ts/m2ts 编码兼容就本地重封装（cls 3）：换容器
        // 不重编码，起播只等本地解析，不等服务器转码冷启动
        // （候选 2/2 转码干等的主因就是这类文件被判只能转码）。
        // 音轨不兼容（TrueHD/DTS）时重封装会无声，宁可转码保声音；
        // 视频编码不兼容（VP9/AV1 等）重封装也救不了，同样转码。
        final remuxExt = containers.contains('mkv')
            ? 'mkv'
            : containers.contains('m2ts')
                ? 'm2ts'
                : containers.contains('ts')
                    ? 'ts'
                    : '';
        final remuxable = remuxExt.isNotEmpty &&
            hasVideo &&
            videoOk &&
            !h264TenBit &&
            !placeholder &&
            audioOk;
        // HEVC 10bit/HDR/4K AVPlayer 都原生解，直放优先；
        // 只有 RExt/4:2:2/4:4:4/8K 这类真播不了的才转码优先，
        // 其余直放黑屏有看门狗切转码兜底，不先干等转码。
        final hevcRisk = isHevc &&
            !dvDirect &&
            (vProfile.contains('rext') ||
                vProfile.contains('4:2:2') ||
                vProfile.contains('4:4:4') ||
                width > 3840 ||
                height > 2160);
        // 安卓 ExoPlayer 原生认 mkv/ts/m2ts，不必重封装/转码
        final androidDirectContainer =
            Platform.isAndroid && remuxExt.isNotEmpty;
        // .cas/.strm 占位源（云盘 strm）不再排除直放：旧版
        // 硬排除后只剩转码两条，云盘转码冷启动 25 秒超时
        // 全灭。服务器 static 直链会 302/透传到云盘真实文件，
        // 播放页对 Emby 直链优先 MPV（libmpv 认内层容器/编码，
        // 含 DTS/AV1），转码只作兜底。占位源不看容器/音频
        // 兼容性（MPV 全解），只要求有视频轨信息或服务器支持。
        final placeholderDirect = placeholder &&
            (hasVideo || supportsDirect || innerExt.isNotEmpty);
        final directPossible = placeholderDirect ||
            (!placeholder &&
                (containerOk || androidDirectContainer) &&
                videoOk &&
                audioOk &&
                !h264TenBit &&
            // DV mp4 服务器按 DeviceProfile（hevc 只声明 8bit Main）
            // 会判 SupportsDirectPlay=false，但 static 直链 AVPlayer
            // 能原生播 DV，不因服务器判断放弃直放。
                (!supportsKnown || supportsDirect || dvDirect));
        final cls = (remuxable && !Platform.isAndroid)
            ? 3
            : (!directPossible ? 2 : (hevcRisk ? 1 : 0));
        final bitrate = (m['Bitrate'] as num?)?.toInt() ?? 0;
        final bitrateScore =
            bitrate <= 0 ? 0 : (bitrate ~/ 10000).clamp(0, 20000).toInt();
        // 多版本择优排名：直放 < 重封装 < 转码优先 < 只能转码
        final clsRank = switch (cls) { 0 => 0, 3 => 1, 1 => 2, _ => 3 };
        final score = clsRank * 1000000000000 +
            (supportsTranscoding ? 0 : 100000000000) -
            height.clamp(0, 4320) * 100000 -
            bitrateScore;
        final cand = (
          src: m,
          cls: cls,
          score: score,
          container: container,
          vCodec: vCodec,
          aCodec: aCodec,
          placeholder: placeholder,
          innerExt: innerExt,
          hevcRisk: hevcRisk,
          dolbyVision: dolbyVision,
          remuxExt: remuxExt,
        );
        if (best == null || cand.score < best.score) best = cand;
      }
      if (best == null) {
        throw Exception('服务器没有返回可播放的媒体源（PlaybackInfo 为空）');
      }
      final pickedBest = best;
      final picked = pickedBest.src;
      final msId = '${picked['Id'] ?? ''}';
      final transcodingUrl = '${picked['TranscodingUrl'] ?? ''}';
      final directUrl = '${picked['DirectStreamUrl'] ?? ''}';
      String staticDirect() {
        // 带容器扩展名：无扩展名的 /stream AVPlayer 靠
        // Content-Type 猜类型，部分反代回 octet-stream 时
        // 直接判无法打开；stream.mp4 形态与服务器
        // DirectStreamUrl 一致。
        final ext = pickedBest.innerExt.isNotEmpty
            ? pickedBest.innerExt
            : pickedBest.container
                .split(',')
                .map((c) => c.trim())
                .firstWhere(
                    (c) => const {'mp4', 'mov', 'm4v', 'mkv', 'ts', 'm2ts'}
                        .contains(c),
                    orElse: () => '');
        var u = setQueryParam(
            abs('/Videos/$id/stream${ext.isEmpty ? '' : '.$ext'}'),
            'static',
            'true');
        if (msId.isNotEmpty) u = setQueryParam(u, 'MediaSourceId', msId);
        return withKey(u);
      }

      final direct =
          directUrl.isNotEmpty ? withKey(directUrl) : staticDirect();
      // 候选2 用服务器 TranscodingUrl 原样（只补全域名、
      // 刷新已有 token 拼写的值）：旧版往里加 ApiKey 双拼写、
      // Tag=ETag、DeviceId 等改写，参数与服务器会话记录
      // 对不上时 master.m3u8 直接 HTTP 400，候选2/3 同源
      // 改写同死。原样地址是服务器自己生成的，校验必过。
      String pristineTranscode(String u) {
        var out = abs(u);
        final q = Uri.tryParse(out)?.queryParameters ?? const {};
        bool hasKey(String k) => q.keys
            .any((e) => e.toLowerCase() == k.toLowerCase());
        if (hasKey('api_key')) {
          out = setQueryParam(out, 'api_key', cfg.token);
        }
        if (hasKey('ApiKey')) {
          out = setQueryParam(out, 'ApiKey', cfg.token);
        }
        if (!hasKey('api_key') && !hasKey('ApiKey')) {
          out = withKey(out);
        }
        return out;
      }

      final transcode = transcodingUrl.isNotEmpty
          ? pristineTranscode(transcodingUrl)
          : transcodeUrl(msId, playSessionId);
      // 候选3 不再改写候选2（改码率/换会话仍可能与服务器
      // 记录冲突同回 400），改自拼标准 master.m3u8：新会话、
      // h264/aac/ts 低码率，与候选2 是两条独立链路。
      var low = transcodeUrl(msId, freshSession());
      low = setQueryParam(low, 'VideoBitrate', '8000000');
      low = setQueryParam(low, 'AudioBitrate', '128000');
      low = setQueryParam(low, 'MaxWidth', '1920');
      final List<({String url, String kind})> ordered;
      if (pickedBest.cls == 0) {
        ordered = [
          (url: direct, kind: 'direct'),
          (url: transcode, kind: 'transcode'),
          (url: low, kind: 'transcode-low'),
        ];
      } else if (pickedBest.cls == 1) {
        ordered = [
          (url: transcode, kind: 'transcode'),
          (url: low, kind: 'transcode-low'),
          (url: direct, kind: 'direct'),
        ];
      } else if (pickedBest.cls == 3) {
        // mkv/ts/m2ts：static 直链打 sorceRemux=<容器> 标记，
        // 播放页路由本地重封装（DV 保留 dvcC/RPU）；失败/黑屏
        // 自动切服务器转码。
        ordered = [
          (
            url: setQueryParam(
                direct, 'sorceRemux', pickedBest.remuxExt.isEmpty ? 'mkv' : pickedBest.remuxExt),
            kind: 'remux'
          ),
          (url: transcode, kind: 'transcode'),
          (url: low, kind: 'transcode-low'),
        ];
      } else {
        // 转码优先，但直链垫底：MPV 内核能解多数「不兼容」
        // 容器/编码，转码全超时时还有一条真链路，不再只有
        // 两条同源转码一起死。
        ordered = [
          (url: transcode, kind: 'transcode'),
          (url: low, kind: 'transcode-low'),
          (url: direct, kind: 'direct'),
        ];
      }
      final seen = <String>{};
      final result = <({String url, Map<String, String> headers})>[];
      final kinds = <String>[];
      for (final c in ordered) {
        if (seen.add(c.url)) {
          result.add((url: c.url, headers: Map.of(headers)));
          kinds.add(c.kind);
        }
      }
      _log(
          cfg,
          'play candidates=${result.length} kinds=${kinds.join(',')} '
          'sources=${sources.length} container=${pickedBest.container} '
          'v=${pickedBest.vCodec} a=${pickedBest.aCodec} cls=${pickedBest.cls} '
          'placeholder=${pickedBest.placeholder} hevcRisk=${pickedBest.hevcRisk} '
          'dv=${pickedBest.dolbyVision}');
      return result;
    } catch (e) {
      await reloadCfg();
      final transcode = transcodeUrl('', '');
      _log(
          cfg,
          'PlaybackInfo 失败，兜底 candidates=3 '
          'kinds=direct,transcode,transcode-low err=${sanitizeForLog(e)}');
      final headers = makeHeaders();
      // PlaybackInfo 挂了也先试 static 直链（MPV），转码兜底，
      // 不再只有两条转码干等冷启动。
      final direct = withKey(
          setQueryParam(abs('/Videos/$id/stream'), 'static', 'true'));
      return [
        (url: direct, headers: Map.of(headers)),
        (url: transcode, headers: Map.of(headers)),
        (url: lowTranscode(transcode), headers: Map.of(headers)),
      ];
    }
  }

  /// 播放前探测：null=可播，返回可读失败原因（不含完整 URL、
  /// api_key/token）。播放页逐个候选探测，失败立刻切下一个，
  /// 不再让播放器对着死地址转圈到超时。
  /// m3u8 总预算约 8 秒：校验 #EXTM3U，master 跟进 variant；
  /// variant 合法但暂无分片只短等约 3 秒就放行给播放器
  /// （AVPlayer 自己轮询清单，分片一出就起播），不再探测
  /// 阶段干等满转码冷启动。HTTP 错误/非清单仍立刻判失败
  /// 切下一候选。不探测首分片（Range 会招 400 且取消会
  /// 杀转码会话）。非 m3u8 流式 GET Range bytes=0-65535、
  /// 约 5 秒，读到响应头即取消 body，不下载整片。
  /// 向服务器报播放会话（Playing/Stopped），stopped 时顺带
  /// DELETE ActiveEncodings 释放转码名额。从播放 URL 解析
  /// 服务器根（含反代前缀）/条目/PlaySessionId，失败静默。
  static Future<void> reportPlayback(String playUrl,
      Map<String, String> headers,
      {int positionSec = 0, bool stopped = false}) async {
    try {
      final uri = Uri.tryParse(playUrl);
      if (uri == null || !uri.hasScheme) return;
      final m = RegExp(r'^(.*?)/[Vv]ideos/([^/]+)/').firstMatch(uri.path);
      if (m == null) return;
      final base = '${uri.scheme}://${uri.authority}${m.group(1) ?? ''}';
      final itemId = Uri.decodeComponent(m.group(2)!);
      final q = uri.queryParameters;
      final token = q['api_key'] ?? headers['X-Emby-Token'] ?? '';
      final sessionId = q['PlaySessionId'] ?? q['playSessionId'] ?? '';
      final reqHeaders = <String, String>{
        'Content-Type': 'application/json',
        if (token.isNotEmpty) 'X-Emby-Token': token,
        'X-Emby-Authorization': _authHeader,
        if (token.isNotEmpty)
          'Authorization': '$_authHeader, Token="$token"',
        if ((headers['Cookie'] ?? '').isNotEmpty)
          'Cookie': headers['Cookie']!,
      };
      final isTranscode = playUrl.toLowerCase().contains('master.m3u8');
      await _client
          .post(
            Uri.parse('$base/Sessions/Playing${stopped ? '/Stopped' : ''}'),
            headers: reqHeaders,
            body: jsonEncode({
              'ItemId': itemId,
              if ((q['MediaSourceId'] ?? '').isNotEmpty)
                'MediaSourceId': q['MediaSourceId'],
              if (sessionId.isNotEmpty) 'PlaySessionId': sessionId,
              'PositionTicks': positionSec * 10000000,
              'CanSeek': true,
              'IsPaused': false,
              'PlayMethod': isTranscode ? 'Transcode' : 'DirectPlay',
            }),
          )
          .timeout(const Duration(seconds: 5));
      if (stopped && isTranscode && sessionId.isNotEmpty) {
        final del = Uri.parse('$base/Videos/ActiveEncodings')
            .replace(queryParameters: {
          'deviceId': q['DeviceId'] ?? 'sorce-player',
          'playSessionId': sessionId,
          if (token.isNotEmpty) 'api_key': token,
        });
        await _client
            .delete(del, headers: reqHeaders)
            .timeout(const Duration(seconds: 5));
      }
    } catch (_) {
      // 会话上报失败不影响播放/退出
    }
  }

  static Future<String?> probePlayUrl(
      String url, Map<String, String> headers) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return '播放地址无效，无法探测';
    }
    final isM3u8 = uri.path.toLowerCase().endsWith('.m3u8');
    try {
      if (!isM3u8) {
        final r = await _probeHeaders(uri, headers,
            const Duration(seconds: 5),
            range: true);
        if (r.status != 200 && r.status != 206) {
          final auth = (r.status == 401 || r.status == 403)
              ? '，登录可能已失效'
              : '';
          return '直放地址返回 HTTP ${r.status}$auth，服务器拒绝或文件不存在';
        }
        final ct = r.contentType;
        if (ct.contains('text/html') ||
            ct.contains('application/json') ||
            ct.contains('text/json') ||
            ct.contains('application/xhtml')) {
          return '直放地址返回的是网页/接口数据而非视频'
              '（可能登录失效或被反代拦截）';
        }
        // 200 而非 206 = 服务器忽略 Range 整文件回流，
        // moov 在尾部的 mp4 播放器要下完整片才起播，
        // 这是 .cas 直放超时的关键证据，报出来别掩盖。
        if (r.status == 200) {
          return '直放可达但服务器忽略 Range（HTTP 200 无 '
              'Content-Range，accept-ranges=${r.acceptRanges.isEmpty ? '无' : r.acceptRanges}），'
              '云盘文件需整段拉取，起播会很慢';
        }
        return null;
      }
      final sw = Stopwatch()..start();
      const budget = Duration(seconds: 8);
      Duration remaining() => budget - sw.elapsed;
      var current = uri;
      var masterHops = 0;
      var emptyRetries = 0;
      while (true) {
        if (remaining() <= const Duration(seconds: 1)) {
          return '转码探测超时：8 秒内清单无响应'
              '（云盘拉取/转码冷启动太慢或服务器离线）';
        }
        final r = await _probeText(current, headers, remaining());
        if (r.status != 200) {
          final auth = (r.status == 401 || r.status == 403)
              ? '，登录可能已失效'
              : '';
          return '转码播放列表获取失败（HTTP ${r.status}$auth），'
              '服务器转码未启动或源文件拉取失败';
        }
        final body = r.body.trimLeft();
        if (!body.startsWith('#EXTM3U')) {
          return '转码地址返回的不是 HLS 播放列表'
              '（可能转码失败或被登录页拦截）';
        }
        final lines = body
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty)
            .toList();
        final isMaster =
            lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'));
        final mediaLines =
            lines.where((l) => !l.startsWith('#')).toList();
        if (isMaster) {
          if (mediaLines.isEmpty) {
            return '转码 master 播放列表里没有可用的码率档位';
          }
          if (++masterHops > 2) {
            return '转码播放列表跳转层级过多，未能确认可播';
          }
          current = current.resolve(mediaLines.first);
          continue;
        }
        if (mediaLines.isEmpty) {
          // 转码刚启动 variant 可能暂时无分片：短等约 3 秒
          // 还没有就放行——清单合法说明转码会话已起，交给
          // 播放器轮询等分片（起播超时/报错再切下一候选），
          // 不在探测阶段把冷启动时间整段干等完。
          if (emptyRetries < 3 &&
              remaining() > const Duration(seconds: 2)) {
            emptyRetries++;
            await Future<void>.delayed(const Duration(seconds: 1));
            continue;
          }
          return null;
        }
        // 不探测首分片：Emby/Jellyfin 分片端点对 Range 请求
        // 回 HTTP 400，且探测后取消 body 会让服务器杀掉转码
        // 会话（ffmpeg 被断开回收），播放器随后拉分片必失败。
        // 播放列表已有分片即视为可播，分片真拉不到由播放器
        // 报错后自动切下一候选。
        return null;
      }
    } on TimeoutException {
      return isM3u8
          ? '转码探测超时：服务器 8 秒内清单无响应'
              '（云盘拉取/转码冷启动太慢）'
          : '直放地址连接超时：服务器 5 秒内没响应';
    } catch (e) {
      return _probeErrorText(e, uri, isM3u8);
    }
  }

  /// 拉播放列表文本（上限 512KB，超时按总截止时间算，
  /// 涓流响应也不能拖过预算）。
  static Future<({int status, String contentType, String body})>
      _probeText(
          Uri uri, Map<String, String> headers, Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    final req = http.Request('GET', uri);
    req.headers.addAll(headers);
    req.headers['Accept'] =
        'application/vnd.apple.mpegurl, application/x-mpegURL, */*';
    final resp = await _client.send(req).timeout(timeout);
    final ct = (resp.headers['content-type'] ?? '').toLowerCase();
    if (resp.statusCode != 200) {
      await _cancelBody(resp);
      return (status: resp.statusCode, contentType: ct, body: '');
    }
    final left = deadline.difference(DateTime.now());
    if (left <= Duration.zero) {
      await _cancelBody(resp);
      throw TimeoutException('probe playlist body');
    }
    final bytes = <int>[];
    const cap = 512 * 1024;
    await for (final chunk in resp.stream.timeout(left)) {
      bytes.addAll(chunk);
      if (bytes.length >= cap) break;
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('probe playlist body');
      }
    }
    return (
      status: resp.statusCode,
      contentType: ct,
      body: utf8.decode(bytes, allowMalformed: true),
    );
  }

  /// 只读响应头：Range 流式 GET，拿到状态/content-type
  /// 立刻取消 body，不下载整片/整分片。
  static Future<({int status, String contentType, String range, String acceptRanges, String length})> _probeHeaders(
      Uri uri, Map<String, String> headers, Duration timeout,
      {bool range = false}) async {
    final req = http.Request('GET', uri);
    req.headers.addAll(headers);
    if (range) req.headers['Range'] = 'bytes=0-65535';
    final resp = await _client.send(req).timeout(timeout);
    final result = (
      status: resp.statusCode,
      contentType: (resp.headers['content-type'] ?? '').toLowerCase(),
      range: resp.headers['content-range'] ?? '',
      acceptRanges: resp.headers['accept-ranges'] ?? '',
      length: resp.headers['content-length'] ?? '',
    );
    await _cancelBody(resp);
    return result;
  }

  static Future<void> _cancelBody(http.StreamedResponse resp) async {
    try {
      await resp.stream
          .listen((_) {}, onError: (Object _) {})
          .cancel()
          .timeout(const Duration(milliseconds: 500), onTimeout: () {});
    } catch (_) {
      // 取消失败不影响探测结论，连接由 http 客户端回收
    }
  }

  /// 探测异常翻成人话。绝不拼接原始异常文本——
  /// http.ClientException 等可能带完整 URL（含 api_key）。
  static String _probeErrorText(Object e, Uri uri, bool isM3u8) {
    final prefix = isM3u8 ? '转码探测失败' : '直放探测失败';
    if (e is HandshakeException) {
      return '$prefix：HTTPS 证书校验失败（自签/过期，或该端口不是 HTTPS）';
    }
    if (e is SocketException) {
      final m = e.message;
      if (m.contains('Failed host lookup') || m.contains('No address')) {
        return '$prefix：域名解析失败（${uri.host}），检查网络/DNS';
      }
      if (m.contains('Connection refused')) {
        return '$prefix：连接被拒绝，服务器端口未开或服务未运行';
      }
      return '$prefix：连不上服务器（${uri.host}）';
    }
    if (e is http.ClientException) {
      return '$prefix：网络连接中断或被服务器拒绝';
    }
    return '$prefix：网络请求异常（${e.runtimeType}）';
  }

  /// 播放：POST PlaybackInfo 带 DeviceProfile，让服务器按
  /// iOS 可播能力决策——能直放给 DirectStreamUrl/static 直链，
  /// 不能（mkv/avi/不兼容编码/.strm 等）给 TranscodingUrl 转码 HLS。
  /// 旧版只 GET 查容器、mp4 一律 static、转码链接缺
  /// MediaSourceId/DeviceId/PlaySessionId，是播放失败主因
  /// （如 2160P HEVC mp4、云盘占位文件直链播不了）。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final cands = await playCandidates(id);
    final first = cands.first;
    return (url: first.url, parse: false, headers: first.headers);
  }

  // ---- 独立 Emby 页数据接口 ----

  EmbyItem _toItem(Map m, SourceConfig cfg) {
    final id = '${m['Id'] ?? ''}';
    final userData = (m['UserData'] as Map?)?.cast<String, dynamic>() ?? {};
    final people = <({String name, String role, String image})>[];
    for (final e in (m['People'] as List?) ?? const []) {
      if (e is! Map) continue;
      final pid = '${e['Id'] ?? ''}';
      people.add((
        name: '${e['Name'] ?? ''}',
        role: '${e['Role'] ?? e['Type'] ?? ''}',
        image: pid.isEmpty ? '' : _image(pid, 'Primary', cfg, maxWidth: 480),
      ));
    }
    final ticks = (m['RunTimeTicks'] as num?)?.toInt() ?? 0;
    // 集的 still 图在 Primary；Backdrop 多数集没有，无条件拼
    // Backdrop URL 会 404，集卡优先取它就全是占位图。
    // 只在服务器给了 tag 时才拼对应图，并带 tag 防缓存串图。
    final imageTags = (m['ImageTags'] as Map?) ?? const {};
    final primaryTag = '${imageTags['Primary'] ?? ''}';
    final backdropTags = (m['BackdropImageTags'] as List?) ?? const [];
    final type = '${m['Type'] ?? ''}';
    // 集数取 RecursiveItemCount（剧集全部集数，人家封面右上
    // 蓝色数字就是它）；ChildCount 对 Series 是季数（多为 1，
    // 偶尔 3），拿它当集数角标全显示 1。服务器没给
    // RecursiveItemCount 时给 0 隐藏角标，不拿季数冒充集数。
    // Season 的 ChildCount 本身就是该季集数，可作兜底。
    final recursive = (m['RecursiveItemCount'] as num?)?.toInt() ?? 0;
    final child = (m['ChildCount'] as num?)?.toInt() ?? 0;
    final episodeCount = (type == 'Series' || type == 'Season')
        ? (recursive > 0 ? recursive : (type == 'Season' ? child : 0))
        : (child > 0 ? child : recursive);
    // 每集基本信息（选集面板 1920P·60FPS·大小）：取第一条
    // MediaSource 的大小与视频轨宽高/帧率；字段没请求到就
    // 全 0，界面有什么显示什么，不编造。
    var vWidth = 0, vHeight = 0, fileSize = 0;
    var vFps = 0.0;
    final mediaSources = (m['MediaSources'] as List?) ?? const [];
    if (mediaSources.isNotEmpty && mediaSources.first is Map) {
      final ms = (mediaSources.first as Map).cast<String, dynamic>();
      fileSize = (ms['Size'] as num?)?.toInt() ?? 0;
      for (final st in (ms['MediaStreams'] as List?) ?? const []) {
        if (st is! Map || '${st['Type'] ?? ''}' != 'Video') continue;
        vWidth = (st['Width'] as num?)?.toInt() ?? 0;
        vHeight = (st['Height'] as num?)?.toInt() ?? 0;
        double saneFps(Object? v) {
          final d = (v as num?)?.toDouble() ?? 0;
          return (d >= 1 && d <= 240) ? d : 0;
        }
        vFps = saneFps(st['AverageFrameRate']);
        if (vFps == 0) vFps = saneFps(st['RealFrameRate']);
        break;
      }
    }
    return EmbyItem(
      id: id,
      name: '${m['Name'] ?? ''}',
      type: type,
      poster: _image(id, 'Primary', cfg, maxWidth: 800, quality: 90, tag: primaryTag),
      backdrop: backdropTags.isEmpty
          ? ''
          : _image(id, 'Backdrop', cfg,
              maxWidth: 1280, quality: 80, tag: '${backdropTags.first}'),
      overview: '${m['Overview'] ?? ''}',
      year: (m['ProductionYear'] as num?)?.toInt(),
      rating: (m['CommunityRating'] as num?)?.toDouble() ?? 0,
      officialRating: '${m['OfficialRating'] ?? ''}',
      runtimeMin: ticks > 0 ? (ticks / 600000000).round() : 0,
      runtimeSec: ticks > 0 ? (ticks / 10000000).round() : 0,
      childCount: episodeCount,
      genres: [for (final g in (m['Genres'] as List?) ?? const []) '$g'],
      people: people.where((e) => e.name.isNotEmpty).toList(),
      providerIds: ((m['ProviderIds'] as Map?) ?? const {})
          .map((k, v) => MapEntry('$k', '$v')),
      isFavorite: userData['IsFavorite'] == true,
      played: userData['Played'] == true,
      positionSec:
          (((userData['PlaybackPositionTicks'] as num?)?.toInt() ?? 0) /
                  10000000)
              .round(),
      indexNumber: (m['IndexNumber'] as num?)?.toInt() ?? 0,
      parentIndexNumber: (m['ParentIndexNumber'] as num?)?.toInt() ?? 0,
      seriesName: '${m['SeriesName'] ?? ''}',
      premiereDate: '${m['PremiereDate'] ?? ''}',
      studios: [
        for (final e in (m['Studios'] as List?) ?? const [])
          if (e is Map && '${e['Name'] ?? ''}'.isNotEmpty) '${e['Name']}',
      ],
      dateCreated: '${m['DateCreated'] ?? ''}',
      logo: '${imageTags['Logo'] ?? ''}'.isEmpty
          ? ''
          : _image(id, 'Logo', cfg, maxWidth: 800, tag: '${imageTags['Logo']}'),
      criticRating: (m['CriticRating'] as num?)?.toDouble() ?? 0,
      backdrops: [
        for (final t in backdropTags)
          _image(id, 'Backdrop', cfg, maxWidth: 1280, quality: 85, tag: '$t'),
      ],
      still: primaryTag.isEmpty
          ? ''
          : _image(id, 'Primary', cfg,
              maxWidth: 640, quality: 85, tag: primaryTag),
      videoWidth: vWidth,
      videoHeight: vHeight,
      frameRate: vFps,
      fileSizeBytes: fileSize,
    );
  }

  List<EmbyItem> _itemList(dynamic data, SourceConfig cfg) {
    final list = data is Map ? data['Items'] : data;
    if (list is! List) return [];
    return list
        .whereType<Map>()
        .map((e) => _toItem(e.cast<String, dynamic>(), cfg))
        .where((e) => e.id.isNotEmpty && e.name.isNotEmpty)
        .toList();
  }

  // RecursiveItemCount 必须显式要：不带它服务器不回集数，
  // 角标只能拿到 ChildCount（季数）显示成 1。
  static const _itemFields =
      'Overview,ProductionYear,Genres,People,ProviderIds,ChildCount,RecursiveItemCount,PremiereDate,Studios,DateCreated,MediaSources,Path,Container';

  /// 列表轻字段：不带 People/ProviderIds（每条几十个演员是进服慢的主因），
  /// 详情页再拉全量。
  static const _listFields =
      'Overview,ProductionYear,Genres,ChildCount,RecursiveItemCount';

  // 首页缓存（按服务器）：重进秒开，后台静默刷新。
  static final Map<String, ({DateTime at, dynamic data})> _homeCache = {};

  /// 预连接：资源库列表显示时先和服务器握手，进服省一轮 TLS。
  static void warm(String server) {
    final base = server.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return;
    _client
        .get(Uri.parse('$base/System/Info/Public'))
        .timeout(const Duration(seconds: 4))
        .then((_) {}, onError: (_) {});
  }

  /// 在线探测（资源库卡片绿/红点）：主线路不通再试备用线路，
  /// 任一线路 /System/Info/Public 回 200 即在线。
  static Future<bool> probeOnline(String server) async {
    final base = server.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return false;
    final cfg = await SourceConfigs.load(base);
    final lines = [
      base,
      ...cfg.backupServers
          .map((e) => e.trim().replaceAll(RegExp(r'/+$'), ''))
          .where((e) => e.isNotEmpty && e != base),
    ];
    // 多线路并行探测：主线路挂死不再串行等满 5 秒才试备用
    final results = await Future.wait([
      for (final line in lines)
        _client
            .get(Uri.parse('$line/System/Info/Public'))
            .timeout(const Duration(seconds: 5))
            .then((r) => r.statusCode == 200, onError: (_) => false),
    ]);
    return results.any((e) => e);
  }

  List<EmbyLibrary> _parseLibs(dynamic views) {
    final libs = <EmbyLibrary>[];
    for (final v in ((views as Map)['Items'] as List?) ?? const []) {
      if (v is! Map) continue;
      final ct = '${v['CollectionType'] ?? ''}';
      if (ct.isNotEmpty &&
          !['movies', 'tvshows', 'mixed', 'homevideos'].contains(ct)) {
        continue;
      }
      libs.add(EmbyLibrary(
        id: '${v['Id'] ?? ''}',
        name: '${v['Name'] ?? '媒体库'}',
        collectionType: ct,
        childCount: (v['ChildCount'] as num?)?.toInt() ?? 0,
      ));
    }
    return libs;
  }

  Future<List<EmbyItem>> _safeItems(
      Future<dynamic> f, SourceConfig cfg) async {
    try {
      return _itemList(await f, cfg);
    } catch (_) {
      return const [];
    }
  }

  /// 服务器总量：优先 /Items/Counts（Emby/Jellyfin 都有，
  /// MovieCount/SeriesCount/EpisodeCount）；拉不到用等价的
  /// Limit=1 + TotalRecordCount 三路查询兜底；都失败返回 null，
  /// 界面不显示统计卡，绝不显示假数。
  Future<EmbyCounts?> itemCounts() async {
    try {
      final data = await _get('/Items/Counts');
      if (data is Map) {
        int v(String k) => (data[k] as num?)?.toInt() ?? 0;
        if (data.containsKey('MovieCount') ||
            data.containsKey('SeriesCount') ||
            data.containsKey('EpisodeCount')) {
          return EmbyCounts(
            movies: v('MovieCount'),
            series: v('SeriesCount'),
            episodes: v('EpisodeCount'),
          );
        }
      }
    } catch (_) {
      // 落到等价查询兜底
    }
    try {
      final cfg = await _config();
      Future<int> totalOf(String type) async {
        final data = await _get('/Users/${cfg.userId}/Items', query: {
          'Recursive': 'true',
          'IncludeItemTypes': type,
          'Limit': '1',
        });
        return data is Map
            ? ((data['TotalRecordCount'] as num?)?.toInt() ?? 0)
            : 0;
      }

      final r = await Future.wait(
          [totalOf('Movie'), totalOf('Series'), totalOf('Episode')]);
      return EmbyCounts(movies: r[0], series: r[1], episodes: r[2]);
    } catch (_) {
      return null;
    }
  }

  /// 服务器收藏列表（首页右上心形入口）。
  Future<List<EmbyItem>> favoriteItems() async {
    final cfg = await _config();
    final data = await _get('/Users/${cfg.userId}/Items', query: {
      'Recursive': 'true',
      'Filters': 'IsFavorite',
      'IncludeItemTypes': 'Movie,Series,Video',
      'SortBy': 'DateCreated',
      'SortOrder': 'Descending',
      'Limit': '200',
      'Fields': _listFields,
    });
    return _itemList(data, cfg);
  }

  /// 首页核心：Views/继续观看/最新/总量统计 并行（互不等待），
  /// 先出轮播和媒体库，不等各库分区。统计失败为 null 不挡首页。
  Future<
      ({
        List<EmbyLibrary> libraries,
        List<EmbyItem> resume,
        List<EmbyItem> latest,
        EmbyCounts? counts,
      })> homeCore() async {
    final cfg = await _config();
    final viewsF = _get('/Users/${cfg.userId}/Views');
    final resumeF = _safeItems(
        _get('/Users/${cfg.userId}/Items/Resume',
            query: {'Limit': '20', 'Fields': _listFields}),
        cfg);
    final latestF = _safeItems(
        _get('/Users/${cfg.userId}/Items/Latest',
            query: {'Limit': '20', 'Fields': _listFields}),
        cfg);
    final countsF = itemCounts();
    final libs = _parseLibs(await viewsF);
    final resume = await resumeF;
    final latest = await latestF;
    // 统计不挡上屏：兜底三路查询慢时 3 秒放弃（下次进服再补）
    final counts = await countsF.timeout(const Duration(seconds: 3),
        onTimeout: () => null);
    return (libraries: libs, resume: resume, latest: latest, counts: counts);
  }

  /// 各库分区：限并发 6 路，完成一个回调一个渐进上屏，
  /// 不再等全部库（19 个库串行等齐是进服慢的主因）。
  /// 同时带回每库真实总数 TotalRecordCount（分类标题右侧数量，
  /// Views 的 ChildCount 经常没有，不能拿它当总数）。
  Future<
      ({
        Map<String, List<EmbyItem>> sections,
        Map<String, int> totals,
      })> homeSections(List<EmbyLibrary> libs,
      {void Function(String libId, List<EmbyItem> items, int total)?
          onSection}) async {
    final cfg = await _config();
    final out = <String, List<EmbyItem>>{};
    final totals = <String, int>{};
    var next = 0;
    Future<void> worker() async {
      while (next < libs.length) {
        final lib = libs[next++];
        var items = const <EmbyItem>[];
        var total = 0;
        try {
          final data = await _get('/Users/${cfg.userId}/Items', query: {
            'ParentId': lib.id,
            'Recursive': 'true',
            'IncludeItemTypes': 'Movie,Series,Video',
            'SortBy': 'DateCreated',
            'SortOrder': 'Descending',
            'Limit': '12',
            'Fields': _listFields,
          });
          items = _itemList(data, cfg);
          total = data is Map
              ? ((data['TotalRecordCount'] as num?)?.toInt() ?? 0)
              : 0;
        } catch (_) {
          // 单库失败只空这一区，不拖垮整页
        }
        out[lib.id] = items;
        if (total > 0) totals[lib.id] = total;
        onSection?.call(lib.id, items, total);
      }
    }

    await Future.wait([
      for (var i = 0; i < (libs.length < 6 ? libs.length : 6); i++) worker(),
    ]);
    return (sections: out, totals: totals);
  }

  /// Emby 首页全量（核心+分区），带 5 分钟内存缓存。
  Future<
      ({
        List<EmbyLibrary> libraries,
        List<EmbyItem> resume,
        List<EmbyItem> latest,
        Map<String, List<EmbyItem>> sections,
        Map<String, int> totals,
        EmbyCounts? counts,
      })> homeData({bool force = false}) async {
    final hit = _homeCache[server];
    if (!force &&
        hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return hit.data;
    }
    final core = await homeCore();
    final sec = await homeSections(core.libraries);
    final data = (
      libraries: core.libraries,
      resume: core.resume,
      latest: core.latest,
      sections: sec.sections,
      totals: sec.totals,
      counts: core.counts,
    );
    _homeCache[server] = (at: DateTime.now(), data: data);
    return data;
  }

  /// 同步取缓存首页（有就秒开显示，后台再刷新），无缓存返回 null。
  ({
    List<EmbyLibrary> libraries,
    List<EmbyItem> resume,
    List<EmbyItem> latest,
    Map<String, List<EmbyItem>> sections,
    Map<String, int> totals,
    EmbyCounts? counts,
  })? get cachedHome {
    final hit = _homeCache[server];
    if (hit == null) return null;
    if (DateTime.now().difference(hit.at) > const Duration(minutes: 30)) {
      return null;
    }
    return hit.data;
  }

  static void cacheHome(
      String server,
      ({
        List<EmbyLibrary> libraries,
        List<EmbyItem> resume,
        List<EmbyItem> latest,
        Map<String, List<EmbyItem>> sections,
        Map<String, int> totals,
        EmbyCounts? counts,
      }) data) {
    _homeCache[server] = (at: DateTime.now(), data: data);
  }

  /// 媒体库全部条目（分页，带总数）。
  Future<({List<EmbyItem> items, int total})> libraryItems(
      String libraryId, int page,
      {int limit = 60}) async {
    final cfg = await _config();
    final data = await _get('/Users/${cfg.userId}/Items', query: {
      'ParentId': libraryId,
      'Recursive': 'true',
      'IncludeItemTypes': 'Movie,Series,Video',
      'SortBy': 'DateCreated',
      'SortOrder': 'Descending',
      'StartIndex': '${(page - 1) * limit}',
      'Limit': '$limit',
      'Fields': _listFields,
    });
    final total =
        data is Map ? ((data['TotalRecordCount'] as num?)?.toInt() ?? 0) : 0;
    return (items: _itemList(data, cfg), total: total);
  }

  Future<List<EmbyItem>> searchItems(String keyword) async {
    final cfg = await _config();
    final data = await _get('/Users/${cfg.userId}/Items', query: {
      'SearchTerm': keyword,
      'Recursive': 'true',
      'IncludeItemTypes': 'Movie,Series,Video',
      'Limit': '60',
      'Fields': _listFields,
    });
    return _itemList(data, cfg);
  }

  /// 详情聚合：条目 + 季/选集（剧集）+ 类似作品（失败静默为空）。
  Future<EmbyDetail> itemDetail(String id) async {
    final cfg = await _config();
    final m = (await _get('/Users/${cfg.userId}/Items/$id',
            query: {'Fields': _itemFields}) as Map)
        .cast<String, dynamic>();
    final item = _toItem(m, cfg);
    // 详情已带 MediaSources：缓存给紧接着的 mediaInfo 复用，
    // 不再对同一条目重复请求 Items/$id。
    final ms = m['MediaSources'];
    if (ms is List && ms.isNotEmpty) {
      _msCache['$server|$id'] = (at: DateTime.now(), sources: ms);
    }
    // 季/集与类似作品并行拉；选集用轻字段（不带 People，
    // 多季剧旧版逐季串行+重字段是详情慢的主因）
    final similarF = _safeItems(
        _get('/Items/$id/Similar',
            query: {'userId': cfg.userId, 'Limit': '15', 'Fields': _listFields}),
        cfg);
    final seasons = <({String name, List<EmbyItem> episodes})>[];
    if (item.isSeries) {
      final seasonsData =
          await _get('/Shows/$id/Seasons', query: {'userId': cfg.userId});
      final seasonMaps = [
        for (final sn in ((seasonsData as Map)['Items'] as List?) ?? const [])
          if (sn is Map) sn.cast<String, dynamic>(),
      ];
      final epLists = await Future.wait([
        for (final sn in seasonMaps)
          _safeItems(
              _get('/Shows/$id/Episodes', query: {
                'userId': cfg.userId,
                'seasonId': '${sn['Id'] ?? ''}',
                // 选集面板要每集剧照+分辨率/帧率/大小，
                // 集列表额外带 MediaSources（仍不带 People）
                'Fields': '$_listFields,MediaSources',
              }),
              cfg),
      ]);
      for (var i = 0; i < seasonMaps.length; i++) {
        if (epLists[i].isNotEmpty) {
          seasons.add(
              (name: '${seasonMaps[i]['Name'] ?? '季'}', episodes: epLists[i]));
        }
      }
    }
    final similar = await similarF;
    return EmbyDetail(item: item, seasons: seasons, similar: similar);
  }

  Future<void> setFavorite(String id, bool fav) async {
    final cfg = await _config();
    await _send(fav ? 'POST' : 'DELETE',
        '/Users/${cfg.userId}/FavoriteItems/$id');
  }

  Future<void> setPlayed(String id, bool played) async {
    final cfg = await _config();
    await _send(
        played ? 'POST' : 'DELETE', '/Users/${cfg.userId}/PlayedItems/$id');
  }

  /// 媒体信息：PlaybackInfo 的 MediaSources 全量解析
  /// （多版本逐条返回）。id 为电影 Id 或单集 Episode Id。
  /// 失败返回空列表，界面显示未知，不抛错挡详情页。
  static final Map<String, ({DateTime at, List sources})> _msCache = {};

  Future<List<EmbyMediaInfo>> mediaInfo(String id) async {
    try {
      // 媒体信息走 Items 详情的 MediaSources，不再调
      // PlaybackInfo：详情页先开一个播放会话、点播再开一个，
      // 限 1 路并发的公益服第二个会话转码会被拒/排队，
      // 表面就是一直连接/播放失败。Items 没给 MediaSources
      // 才退回 PlaybackInfo。
      List? sources;
      final msHit = _msCache['$server|$id'];
      if (msHit != null &&
          DateTime.now().difference(msHit.at) <
              const Duration(minutes: 2)) {
        sources = msHit.sources;
      }
      try {
        if (sources != null && sources.isNotEmpty) {
          // 命中详情缓存，跳过重复请求
        } else {
        final cfg = await _config();
        final item = await _get('/Users/${cfg.userId}/Items/$id',
            query: {'Fields': 'MediaSources,Path,Container'});
        if (item is Map) sources = item['MediaSources'] as List?;
        }
      } catch (_) {}
      if (sources == null || sources.isEmpty) {
        final info = await _playbackInfo(id);
        sources = info['MediaSources'] as List?;
      }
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
          final type = '${j['Type'] ?? ''}';
          // 附件/数据轨不进媒体信息；内嵌封面（EmbeddedImage）
          // 参考界面有「图片」卡，保留展示（不可播，不影响播放）。
          if (type != 'Video' &&
              type != 'Audio' &&
              type != 'Subtitle' &&
              type != 'EmbeddedImage') {
            continue;
          }
          // 90000 这类是时基不是帧率：只认 1~240 的真实帧率，
          // Average 异常时退 Real，都异常给 0（界面不显示）。
          double saneFps(double v) => (v >= 1 && v <= 240) ? v : 0;
          final fps = saneFps(asDouble(j['AverageFrameRate'])) > 0
              ? saneFps(asDouble(j['AverageFrameRate']))
              : saneFps(asDouble(j['RealFrameRate']));
          streams.add(EmbyStreamInfo(
            type: '${j['Type'] ?? ''}',
            codec: '${j['Codec'] ?? ''}',
            profile: '${j['Profile'] ?? ''}',
            displayTitle: '${j['DisplayTitle'] ?? ''}',
            language: '${j['Language'] ?? ''}',
            width: asInt(j['Width']),
            height: asInt(j['Height']),
            bitrate: asInt(j['BitRate']),
            frameRate: fps,
            bitDepth: asInt(j['BitDepth']),
            colorSpace: '${j['ColorSpace'] ?? ''}',
            colorTransfer: '${j['ColorTransfer'] ?? ''}',
            videoRange: '${j['VideoRange'] ?? ''}',
            videoRangeType: '${j['VideoRangeType'] ?? ''}',
            channels: asInt(j['Channels']),
            channelLayout: '${j['ChannelLayout'] ?? ''}',
            sampleRate: asInt(j['SampleRate']),
            isDefault: j['IsDefault'] == true,
            aspectRatio: '${j['AspectRatio'] ?? ''}',
            level: asDouble(j['Level']),
            isInterlaced:
                j['IsInterlaced'] is bool ? j['IsInterlaced'] as bool : null,
            colorPrimaries: '${j['ColorPrimaries'] ?? ''}',
            pixelFormat: '${j['PixelFormat'] ?? ''}',
            isExternal:
                j['IsExternal'] is bool ? j['IsExternal'] as bool : null,
            isForced: j['IsForced'] is bool ? j['IsForced'] as bool : null,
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
    final m = RegExp(r'^(.*?)/[Vv]ideos/([^/]+)/').firstMatch(uri.path);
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
          // 响应超时 3 秒放宽到 5 秒（用户 2026-12-20）：
          // 慢服章节/跳过标记 3 秒常差一点，5 秒内回来都算。
          .timeout(const Duration(seconds: 5));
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
