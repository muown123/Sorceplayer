import 'dart:convert';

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

  Future<SourceConfig> _config() async =>
      _cfg ??= await SourceConfigs.load(server);

  void _log(SourceConfig cfg, String line) {
    if (cfg.debug) SourceDebugLog.add(server, line);
  }

  /// 登录并保存 token/userId 到源配置。返回服务器名（取不到为空）。
  /// 静态方法供添加服务器对话框调用。
  static Future<String> login({
    required String server,
    required String username,
    required String password,
  }) async {
    final base = server.trim().replaceAll(RegExp(r'/+$'), '');
    final resp = await http
        .post(
          Uri.parse('$base/Users/AuthenticateByName'),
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
    if (resp.statusCode != 200) {
      throw Exception('登录失败 HTTP ${resp.statusCode}，检查服务器地址');
    }
    final j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    final token = '${j['AccessToken'] ?? ''}';
    final user = (j['User'] as Map?)?.cast<String, dynamic>() ?? {};
    if (token.isEmpty) throw Exception('服务器没有返回 AccessToken');
    final old = await SourceConfigs.load(base);
    await SourceConfigs.save(
        base,
        old.copyWith(
          username: username,
          password: password,
          token: token,
          userId: '${user['Id'] ?? ''}',
        ));
    return '${j['ServerName'] ?? user['ServerName'] ?? ''}';
  }

  Future<dynamic> _get(String path,
      {Map<String, String> query = const {}, bool retryLogin = true}) async {
    final cfg = await _config();
    if (cfg.token.isEmpty || cfg.userId.isEmpty) {
      if (cfg.username.isNotEmpty) {
        await login(
            server: server, username: cfg.username, password: cfg.password);
        _cfg = null;
        return _get(path, query: query, retryLogin: false);
      }
      throw Exception('Emby/Jellyfin 未登录：长按该源进「源配置」填账号密码');
    }
    final uri = Uri.parse('$server$path').replace(queryParameters: {
      ...query,
      'api_key': cfg.token,
    });
    // Worker 中转只套 API 请求；图片/播放直链不套（流量大、要 Range）。
    final url = cfg.relay(uri.toString());
    final resp = await http.get(Uri.parse(url), headers: {
      'X-Emby-Token': cfg.token,
      'X-Emby-Authorization': _authHeader,
      if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
    }).timeout(const Duration(seconds: 25));
    _log(cfg, 'GET $path -> HTTP ${resp.statusCode}');
    if ((resp.statusCode == 401 || resp.statusCode == 403) &&
        retryLogin &&
        cfg.username.isNotEmpty) {
      // token 过期：用保存的账号密码重登一次
      await login(
          server: server, username: cfg.username, password: cfg.password);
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
    return '$server/Items/$itemId/Images/$type'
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
      url = '$server/Videos/$id/stream?static=true&api_key=${cfg.token}';
    } else {
      // mkv/avi 等 iOS 播不了：服务器转码 HLS（h264+aac）
      url = '$server/Videos/$id/master.m3u8?api_key=${cfg.token}'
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
}
