import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// TMDB 刮削设置（设置页按此契约读写，勿改名）。
/// apiKey 绝不写死：默认空，由用户在设置里填自己的
/// v3 API Key 或 v4 Bearer Token（eyJ 开头自动识别）。
class TmdbSettings {
  bool enabled;
  String apiKey;
  String apiBase;
  String imageBase;
  bool imageFix;
  String imageFixBase;
  bool customApiEnabled; // 自定义 TMDB API（关=官方地址，Key 仍用填的）
  bool customImageEnabled; // 自定义图片服务器（优先于图片加载修复）
  String imageServerBase;
  String imageApiKey;

  TmdbSettings({
      this.enabled = true,
      this.apiKey = '',
      this.apiBase = 'https://api.themoviedb.org',
      this.imageBase = 'https://image.tmdb.org/t/p',
      this.imageFix = false,
      this.imageFixBase = 'https://www.themoviedb.org/t/p',
      this.customApiEnabled = false,
      this.customImageEnabled = false,
      this.imageServerBase = 'https://image.tmdb.org/t/p',
      this.imageApiKey = '',
  });

  static const _prefix = 'tmdb_';

  static Future<TmdbSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final d = TmdbSettings();
    return TmdbSettings(
      enabled: prefs.getBool('${_prefix}enabled')?? d.enabled,
      apiKey: prefs.getString('${_prefix}api_key')?? d.apiKey,
      apiBase: prefs.getString('${_prefix}api_base')?? d.apiBase,
      imageBase: prefs.getString('${_prefix}image_base')?? d.imageBase,
      imageFix: prefs.getBool('${_prefix}image_fix')?? d.imageFix,
      imageFixBase:
      prefs.getString('${_prefix}image_fix_base')?? d.imageFixBase,
      customApiEnabled:
      prefs.getBool('${_prefix}custom_api_enabled')?? d.customApiEnabled,
      customImageEnabled:
      prefs.getBool('${_prefix}custom_image_enabled')??
          d.customImageEnabled,
      imageServerBase:
      prefs.getString('${_prefix}image_server_base')??
          d.imageServerBase,
      imageApiKey:
      prefs.getString('${_prefix}image_api_key')?? d.imageApiKey,
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('${_prefix}enabled', enabled);
    await prefs.setString('${_prefix}api_key', apiKey.trim());
    await prefs.setString('${_prefix}api_base', apiBase.trim());
    await prefs.setString('${_prefix}image_base', imageBase.trim());
    await prefs.setBool('${_prefix}image_fix', imageFix);
    await prefs.setString('${_prefix}image_fix_base', imageFixBase.trim());
    await prefs.setBool('${_prefix}custom_api_enabled', customApiEnabled);
    await prefs.setBool(
        '${_prefix}custom_image_enabled', customImageEnabled);
    await prefs.setString(
        '${_prefix}image_server_base', imageServerBase.trim());
    await prefs.setString('${_prefix}image_api_key', imageApiKey.trim());
  }

  /// 实际生效的 API 地址：自定义关时走官方地址。
  String get effectiveApiBase =>
      customApiEnabled ? apiBase.trim() : 'https://api.themoviedb.org';

  /// 实际生效的图片域名：自定义图片服务器 > 图片加载修复 > 默认
  /// （image.tmdb.org 被墙时 www.themoviedb.org 常可达）。
  String get effectiveImageBase => (customImageEnabled &&
          imageServerBase.trim().isNotEmpty
      ? imageServerBase
      : imageFix
          ? imageFixBase
          : imageBase)
      .trim();
}

/// 一条 TMDB 匹配结果（搜索候选为简版，详情为全版：
/// 类型/演员/剧照只有详情接口才有）。
class TmdbInfo {
  final int id;
  final String mediaType; // movie / tv
  final String title;
  final String overview;
  final String posterUrl;
  final String backdropUrl;
  final double rating;
  final int voteCount;
  final String releaseDate; // yyyy-MM-dd，可能为空
  final List<String> genres;
  final List<({String name, String character, String avatarUrl})> cast;
  final List<String> backdrops;

  const TmdbInfo({
      required this.id,
      required this.mediaType,
      required this.title,
      this.overview = '',
      this.posterUrl = '',
      this.backdropUrl = '',
      this.rating = 0,
      this.voteCount = 0,
      this.releaseDate = '',
      this.genres = const [],
      this.cast = const [],
      this.backdrops = const [],
  });

  String get year =>
  releaseDate.length >= 4? releaseDate.substring(0, 4): '';

  Map<String, dynamic> toJson() => {
    'id': id,
    'mediaType': mediaType,
    'title': title,
    'overview': overview,
    'posterUrl': posterUrl,
    'backdropUrl': backdropUrl,
    'rating': rating,
    'voteCount': voteCount,
    'releaseDate': releaseDate,
    'genres': genres,
    'cast': [
      for (final c in cast)
      {
        'name': c.name,
        'character': c.character,
        'avatarUrl': c.avatarUrl,
      }
    ],
    'backdrops': backdrops,
  };

  factory TmdbInfo.fromJson(Map<String, dynamic> j) => TmdbInfo(
    id: (j['id'] as num?)?.toInt()?? 0,
    mediaType: '${j['mediaType']?? 'movie'}',
    title: '${j['title']?? ''}',
    overview: '${j['overview']?? ''}',
    posterUrl: '${j['posterUrl']?? ''}',
    backdropUrl: '${j['backdropUrl']?? ''}',
    rating: (j['rating'] as num?)?.toDouble()?? 0,
    voteCount: (j['voteCount'] as num?)?.toInt()?? 0,
    releaseDate: '${j['releaseDate']?? ''}',
    genres: [
      for (final g in (j['genres'] as List? ?? const [])) '$g'
    ],
    cast: [
      for (final c in (j['cast'] as List? ?? const []))
      if (c is Map)
      (
        name: '${c['name']?? ''}',
        character: '${c['character']?? ''}',
        avatarUrl: '${c['avatarUrl']?? ''}',
      )
    ],
    backdrops: [
      for (final b in (j['backdrops'] as List? ?? const [])) '$b'
    ],
  );
}

/// 一条 TMDB 视频（预告片/花絮，基本都是 YouTube 外链）。
class TmdbVideo {
  final String key; // YouTube video id
  final String name;
  final String type; // Trailer / Teaser / Clip ...
  final bool official;

  const TmdbVideo({
    required this.key,
    this.name = '',
    this.type = '',
    this.official = false,
  });

  String get watchUrl => 'https://www.youtube.com/watch?v=$key';
  String get thumbUrl => 'https://i.ytimg.com/vi/$key/hqdefault.jpg';
}

/// TMDB 刮削：search/multi 中文搜索 + 详情补全。
/// 所有方法失败静默（返回 null/空），绝不抛错挡页面；
/// 只有 testConnection 把原因说成人话给设置页展示。
class Tmdb {
  static const _cachePrefix = 'tmdb_cache_';
  static const _cacheTtl = Duration(days: 7);
  static const _timeout = Duration(seconds: 12);

  // ---------- 对外接口 ----------

  /// 搜索候选（已按标题吻合度+年份加权排序），手动匹配列表用。
  /// 未启用/无 key/无结果/网络失败都返回空列表。
  static Future<List<TmdbInfo>> searchCandidates(String title,
    {String? year}) async {
    try {
      final s = await TmdbSettings.load();
      if (!s.enabled || s.apiKey.trim().isEmpty) return const [];
      final query = cleanTitle(title);
      if (query.isEmpty) return const [];
      final wantYear = _parseYear(year)?? _yearInTitle(title);
      final data = await _get(s, '/search/multi', {
          'query': query,
          'include_adult': 'false',
          'page': '1',
      });
      final results = (data?['results'] as List?)?? const [];
      final scored = <(double, TmdbInfo)>[];
      for (final r in results) {
        if (r is! Map) continue;
        final j = r.cast<String, dynamic>();
        final type = '${j['media_type']?? ''}';
        if (type!= 'movie' && type!= 'tv') continue;
        final info = _fromSearchJson(s, j, type);
        if (info.title.isEmpty) continue;
        scored.add((_score(query, wantYear, j, info), info));
      }
      scored.sort((a, b) => b.$1.compareTo(a.$1));
      return [for (final e in scored.take(20)) e.$2];
    } catch (_) {
      return const [];
    }
  }

  /// 自动刮削：缓存（标题|年份，7 天）→ 搜索 → 挑最佳 →
  /// 拉详情补全 → 写缓存。无 key/未启用/无可信匹配返回 null。
  static Future<TmdbInfo?> scrape(String title,
    {String? year, bool force = false}) async {
    try {
      final s = await TmdbSettings.load();
      if (!s.enabled || s.apiKey.trim().isEmpty) return null;
      final query = cleanTitle(title);
      if (query.isEmpty) return null;
      final wantYear = _parseYear(year)?? _yearInTitle(title);
      if (!force) {
        final cached = await _readCache(s, query, wantYear);
        if (cached!= null) return cached;
      }
      final candidates = await searchCandidates(title, year: year);
      if (candidates.isEmpty) return null;
      final best = candidates.first;
      if (!_acceptable(query, best)) return null;
      // 详情补全类型/演员/剧照；详情失败就用搜索简版，不白刮。
      final full = await detailById(best.id, best.mediaType)?? best;
      await _writeCache(s, query, wantYear, full);
      return full;
    } catch (_) {
      return null;
    }
  }

  /// 按 id 拉详情（append credits,images），手动选中候选后用。
  static Future<TmdbInfo?> detailById(int id, String mediaType) async {
    try {
      final s = await TmdbSettings.load();
      if (!s.enabled || s.apiKey.trim().isEmpty) return null;
      final type = mediaType == 'tv'? 'tv': 'movie';
      final data = await _get(s, '/$type/$id', {
          'append_to_response': 'credits,images',
          'include_image_language': 'zh,en,null',
      });
      if (data == null) return null;
      return _fromDetailJson(s, data, type);
    } catch (_) {
      return null;
    }
  }

  /// 相似推荐：recommendations 为空时退回 similar。
  /// 返回简版 TmdbInfo（海报/评分/年份），详情页横滑展示，
  /// 点击后用标题去各源跨源搜索（TMDB 本身不能播）。
  /// 未启用/无 key/失败返回空列表，静默。
  static Future<List<TmdbInfo>> similar(int id, String mediaType) async {
    try {
      final s = await TmdbSettings.load();
      if (!s.enabled || s.apiKey.trim().isEmpty || id <= 0) return const [];
      final type = mediaType == 'tv' ? 'tv' : 'movie';
      for (final kind in ['recommendations', 'similar']) {
        final data = await _get(s, '/$type/$id/$kind', {'page': '1'});
        final results = (data?['results'] as List?) ?? const [];
        final list = <TmdbInfo>[];
        for (final r in results) {
          if (r is! Map) continue;
          final info =
              _fromSearchJson(s, r.cast<String, dynamic>(), type);
          if (info.id > 0 && info.title.isNotEmpty) list.add(info);
          if (list.length >= 20) break;
        }
        if (list.isNotEmpty) return list;
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// 预告片：/{type}/{id}/videos，只收 YouTube。
  /// zh-CN 经常一条没有，再补 en-US 合并去重；
  /// 排序：官方 Trailer > Trailer > Teaser > 其余。
  /// 未启用/无 key/失败返回空列表，静默。
  static Future<List<TmdbVideo>> videos(int id, String mediaType) async {
    try {
      final s = await TmdbSettings.load();
      if (!s.enabled || s.apiKey.trim().isEmpty || id <= 0) return const [];
      final type = mediaType == 'tv' ? 'tv' : 'movie';
      final byKey = <String, TmdbVideo>{};
      for (final lang in ['zh-CN', 'en-US']) {
        final data =
            await _get(s, '/$type/$id/videos', {'language': lang});
        for (final r in (data?['results'] as List?) ?? const []) {
          if (r is! Map) continue;
          final j = r.cast<String, dynamic>();
          if ('${j['site'] ?? ''}'.toLowerCase() != 'youtube') continue;
          final key = '${j['key'] ?? ''}'.trim();
          if (key.isEmpty) continue;
          byKey.putIfAbsent(
              key,
              () => TmdbVideo(
                    key: key,
                    name: '${j['name'] ?? ''}',
                    type: '${j['type'] ?? ''}',
                    official: j['official'] == true,
                  ));
        }
        // 中文已有预告就不必再拉英文版，省一次请求。
        if (byKey.values.any((v) => v.type == 'Trailer')) break;
      }
      int rank(TmdbVideo v) => switch (v.type) {
            'Trailer' => v.official ? 0 : 1,
            'Teaser' => v.official ? 2 : 3,
            _ => 4,
          };
      final list = byKey.values.toList()
        ..sort((a, b) => rank(a).compareTo(rank(b)));
      return list.take(8).toList();
    } catch (_) {
      return const [];
    }
  }

  /// 手动匹配选中后回写缓存，下次打开同一标题直接命中手动结果。
  static Future<void> cacheResult(String title,
    {String? year, required TmdbInfo info}) async {
    try {
      final s = await TmdbSettings.load();
      final query = cleanTitle(title);
      if (query.isEmpty) return;
      final wantYear = _parseYear(year)?? _yearInTitle(title);
      await _writeCache(s, query, wantYear, info);
    } catch (_) {}
  }

  /// 设置页「测试连接」：返回中文结果串，成功带延迟。
  static Future<String> testConnection() async {
    final s = await TmdbSettings.load();
    if (s.apiKey.trim().isEmpty) {
      return '未填写 API Key：请先填入 TMDB 的 v3 API Key 或 v4 Bearer Token';
    }
    final sw = Stopwatch()..start();
    try {
      final resp = await _rawGet(s, '/configuration', const {})
      .timeout(const Duration(seconds: 10));
      sw.stop();
      if (resp.statusCode == 200) {
        final note = s.enabled? '': '（注意：TMDB 刮削当前未启用）';
        return '连接成功，延迟 ${sw.elapsedMilliseconds}ms$note';
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        return '连接失败（HTTP ${resp.statusCode}）：API Key 无效或无权限，请检查填的是 v3 Key 或 v4 Token';
      }
      if (resp.statusCode == 404) {
        return '连接失败（HTTP 404）：接口地址不对，请检查 API 地址（反代域名需能转发 /3 路径）';
      }
      return '连接失败（HTTP ${resp.statusCode}）：${_statusHint(resp.statusCode)}';
    } on TimeoutException {
      return '连接超时（10 秒无响应）：接口地址可能被墙，可换反代域名再试';
    } catch (e) {
      final msg = '$e';
      if (msg.contains('SocketException') ||
        msg.contains('Failed host lookup') ||
        msg.contains('Connection refused') ||
        msg.contains('Network is unreachable')) {
        return '连接失败：网络不通或域名无法解析，请检查接口地址与网络/代理';
      }
      if (msg.contains('HandshakeException') ||
        msg.contains('CERTIFICATE')) {
        return '连接失败：TLS 证书校验不过，反代域名证书可能有问题';
      }
      return '连接失败：$msg';
    }
  }

  /// 图片服务器连通性：请求根地址，任何 HTTP 响应都算可达
  /// （图片服务器根路径多半 404，不代表不可用）。
  static Future<String> testImageConnection() async {
    final s = await TmdbSettings.load();
    var base = s.effectiveImageBase;
    if (base.isEmpty) return '未填写图片服务器地址';
    if (!base.contains('://')) base = 'https://$base';
    final sw = Stopwatch()..start();
    try {
      final resp = await http
          .get(Uri.parse(base), headers: {'Accept': 'image/*'})
          .timeout(const Duration(seconds: 10));
      sw.stop();
      return '图片服务器可达（HTTP ${resp.statusCode}，'
          '延迟 ${sw.elapsedMilliseconds}ms）';
    } on TimeoutException {
      return '连接超时（10 秒无响应）：图片服务器可能被墙，可换地址再试';
    } catch (e) {
      return '连接失败：网络不通或域名无法解析，请检查图片服务器地址';
    }
  }

  static String _statusHint(int code) {
    if (code == 429) return '请求太频繁被限流，稍后再试';
    if (code >= 500) return 'TMDB 服务端或反代异常，稍后再试';
    return '请检查接口地址与 API Key';
  }

  // ---------- 标题清洗 ----------

  /// 去掉源标题里的噪音：括号备注、第x季/部、清晰度/版本后缀、
  /// 更新状态、尾部年份等，剩下的才是 TMDB 能搜到的片名。
  static String cleanTitle(String raw) {
    var t = raw.trim();
    // 括号整段去掉：[HD]（2024）(完结) 等。
    t = t.replaceAll(RegExp(r']*】|\[[^\]]*\]|（[^）]*）|\([^)]*\)'), ' ');
    // 第x季/部/集/话、Season x、S01E02、EP12。
    t = t.replaceAll(
      RegExp(r'第\s*[0-9一二三四五六七八九十百]+\s*[季部集话期]'), ' ');
    t = t.replaceAll(
      RegExp(r'\bseason\s*\d+\b', caseSensitive: false), ' ');
    t = t.replaceAll(RegExp(r'\bS\d{1,2}(E\d{1,3})?\b', caseSensitive: false),
      ' ');
    t = t.replaceAll(RegExp(r'\bEP?\d+\b', caseSensitive: false), ' ');
    // 更新状态：更新至12集 / 全24集 / 完结 / 连载中。
    t = t.replaceAll(RegExp(r'更新至?\s*\d+\s*[集话期]?'), ' ');
    t = t.replaceAll(RegExp(r'全\s*\d+\s*[集话期]'), ' ');
    t = t.replaceAll(RegExp(r'(已)?完结|连载中|更新中|全集'), ' ');
    // 清晰度/版本/语言后缀。
    t = t.replaceAll(
      RegExp(
        r'\b(4K|8K|1080P|720P|480P|2160P|HD|SD|HDR|BluRay|WEB[-]?DL|REMUX)\b',
        caseSensitive: false),
      ' ');
    t = t.replaceAll(
      RegExp(r'蓝光|高清|超清|标清|抢先版|枪版|未删减(版)?|导演剪辑版|加长版|'
        r'国语(配音)?|粤语|中字|中英字幕|双字|字幕版|配音版|原版|修复版|'
        r'杜比视界|杜比全景声|真彩|帧彩'),
      ' ');
    // 尾部年份（单独成段时）：片名 2024 / 片名.2024。
    t = t.replaceAll(RegExp(r'[\s._\-·:：]*(19|20)\d{2}\s*$'), '');
    // 分隔符与多余空格。
    t = t.replaceAll(RegExp(r'[|｜/\\]+'), ' ');
    t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
    t = t.replaceAll(RegExp(r'^[\s._\-·:：，,]+|[\s._\-·:：，,]+$'), '');
    return t;
  }

  static int? _parseYear(String? year) {
    if (year == null) return null;
    final m = RegExp(r'(19|20)\d{2}').firstMatch(year);
    return m == null? null: int.tryParse(m.group(0)!);
  }

  static int? _yearInTitle(String title) {
    // 只认括号里或尾部的年份，避免把片名里的数字误当年份。
    final bracket =
    RegExp(r'[\]）)]').firstMatch(title);
    if (bracket!= null) return int.tryParse(bracket.group(1)!);
    final tail = RegExp(r'[\s._\-·]((?:19|20)\d{2})\s*$').firstMatch(title);
    return tail == null? null: int.tryParse(tail.group(1)!);
  }

  // ---------- 匹配打分 ----------

  static String _norm(String s) => s
  .toLowerCase()
  .replaceAll(RegExp(r'[\s:：·\-—_.,，。!！?？’“”《》<>\[\]()（）]+'), '');

  static double _score(
    String query, int? wantYear, Map<String, dynamic> raw, TmdbInfo info) {
    final q = _norm(query);
    final names = <String>{
      info.title,
      '${raw['original_title']?? raw['original_name']?? ''}',
      '${raw['title']?? raw['name']?? ''}',
    }.where((n) => n.isNotEmpty);
    var titleScore = 0.0;
    for (final n in names) {
      final c = _norm(n);
      if (c.isEmpty) continue;
      double s;
      if (c == q) {
        s = 100;
      } else if (c.startsWith(q) || q.startsWith(c)) {
        s = 70;
      } else if (c.contains(q) || q.contains(c)) {
        s = 55;
      } else {
        s = _dice(q, c) * 45;
      }
      titleScore = math.max(titleScore, s);
    }
    var score = titleScore;
    // 年份过滤加权：同年大加分，差 1 年小加（上映/首播口径差），
    // 差得越多扣越多，但不硬排除（手动列表还要能选）。
    final cy = _parseYear(info.releaseDate);
    if (wantYear!= null && cy!= null) {
      final diff = (cy - wantYear).abs();
      if (diff == 0) {
        score += 40;
      } else if (diff == 1) {
        score += 10;
      } else {
        score -= math.min(30, diff * 6).toDouble();
      }
    }
    // 热度/票数只做同名时的 tie-breaker，不压过标题与年份。
    final popularity = (raw['popularity'] as num?)?.toDouble()?? 0;
    score += math.min(5, popularity / 20);
    score += math.min(3, math.log(info.voteCount + 1));
    return score;
  }

  /// 自动刮削的可信门槛：标题基本对得上才自动采用，
  /// 对不上宁可不刮，也别把错片的评分/演员贴上去。
  static bool _acceptable(String query, TmdbInfo info) {
    final q = _norm(query);
    final c = _norm(info.title);
    if (q.isEmpty || c.isEmpty) return false;
    if (q == c) return true;
    if ((c.contains(q) || q.contains(c)) &&
      math.min(q.length, c.length) / math.max(q.length, c.length) >= 0.6) {
      return true;
    }
    return _dice(q, c) >= 0.75;
  }

  /// 字符二元组 Dice 相似度（中文标题无分词时的兜底）。
  static double _dice(String a, String b) {
    if (a.length < 2 || b.length < 2) return a == b? 1: 0;
    Set<String> grams(String s) =>
    {for (var i = 0; i + 1 < s.length; i++) s.substring(i, i + 2)};
    final ga = grams(a), gb = grams(b);
    final inter = ga.intersection(gb).length;
    return 2 * inter / (ga.length + gb.length);
  }

  // ---------- HTTP ----------

  /// apiBase 容错：尾斜杠去掉、没写协议补 https://，
  /// 这样反代域名填 example.com/tmdb 也能用。
  static String _base(String raw) {
    var b = raw.trim();
    if (b.isEmpty) b = 'https://api.themoviedb.org';
    if (!b.contains('://')) b = 'https://$b';
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    // 设置页填的是根地址（https://api.themoviedb.org），
    // 没带路径时补 /3；反代带路径（如 example.com/tmdb/3）原样用。
    final uri = Uri.tryParse(b);
    if (uri != null && (uri.path.isEmpty || uri.path == '/')) {
      b = '$b/3';
    }
    return b;
  }

  static bool _isBearer(String key) => key.trim().startsWith('eyJ');

  static Future<http.Response> _rawGet(
    TmdbSettings s, String path, Map<String, String> params) {
    final key = s.apiKey.trim();
    final query = <String, String>{
      'language': 'zh-CN',
      ...params,
      // v3 key 走 api_key 参数；v4 token 走 Authorization 头。
      if (!_isBearer(key)) 'api_key': key,
    };
    final uri = Uri.parse('${_base(s.effectiveApiBase)}$path')
    .replace(queryParameters: query);
    return http.get(uri, headers: {
        'Accept': 'application/json',
        if (_isBearer(key)) 'Authorization': 'Bearer $key',
    });
  }

  static Future<Map<String, dynamic>?> _get(
    TmdbSettings s, String path, Map<String, String> params) async {
    final resp = await _rawGet(s, path, params).timeout(_timeout);
    if (resp.statusCode!= 200) return null;
    final data = jsonDecode(utf8.decode(resp.bodyBytes));
    return data is Map? data.cast<String, dynamic>(): null;
  }

  /// 图片 URL：按 imageFix 选域名，海报 w780 / 剧照 w1280 / 头像 w342。
  static String _imageUrl(TmdbSettings s, Object? path, String size) {
    final p = '${path?? ''}'.trim();
    if (p.isEmpty) return '';
    if (p.startsWith('http')) return p;
    var base = s.effectiveImageBase;
    if (base.isEmpty) base = 'https://image.tmdb.org/t/p';
    if (!base.contains('://')) base = 'https://$base';
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    var url = '$base/$size${p.startsWith('/')? p: '/$p'}';
    final ik = s.imageApiKey.trim();
    if (s.customImageEnabled && ik.isNotEmpty && !_isBearer(ik)) {
      url = '$url?api_key=${Uri.encodeQueryComponent(ik)}';
    }
    return url;
  }

  // ---------- JSON 解析 ----------

  static TmdbInfo _fromSearchJson(
    TmdbSettings s, Map<String, dynamic> j, String type) =>
  TmdbInfo(
    id: (j['id'] as num?)?.toInt()?? 0,
    mediaType: type,
    title: '${j['title']?? j['name']?? ''}',
    overview: '${j['overview']?? ''}',
    posterUrl: _imageUrl(s, j['poster_path'], 'w780'),
    backdropUrl: _imageUrl(s, j['backdrop_path'], 'w1280'),
    rating: (j['vote_average'] as num?)?.toDouble()?? 0,
    voteCount: (j['vote_count'] as num?)?.toInt()?? 0,
    releaseDate: '${j['release_date']?? j['first_air_date']?? ''}',
  );

  static TmdbInfo _fromDetailJson(
    TmdbSettings s, Map<String, dynamic> j, String type) {
    final genres = <String>[
      for (final g in (j['genres'] as List? ?? const []))
      if (g is Map && '${g['name']?? ''}'.isNotEmpty) '${g['name']}',
    ];
    final castRaw =
    ((j['credits'] as Map?)?['cast'] as List?)?? const [];
    final cast = <({String name, String character, String avatarUrl})>[];
    for (final c in castRaw) {
      if (c is! Map) continue;
      final name = '${c['name']?? ''}';
      if (name.isEmpty) continue;
      cast.add((
          name: name,
          character: '${c['character']?? ''}',
          avatarUrl: _imageUrl(s, c['profile_path'], 'w342'),
      ));
      if (cast.length >= 20) break;
    }
    final backdropsRaw =
    ((j['images'] as Map?)?['backdrops'] as List?)?? const [];
    final backdropMaps = [
      for (final b in backdropsRaw)
      if (b is Map) b.cast<String, dynamic>(),
    ]..sort((a, b) => (((b['vote_count'] as num?)?? 0)
        .compareTo((a['vote_count'] as num?)?? 0)));
    final backdrops = <String>[
      for (final b in backdropMaps.take(24))
      if (_imageUrl(s, b['file_path'], 'w1280').isNotEmpty)
      _imageUrl(s, b['file_path'], 'w1280'),
    ];
    return TmdbInfo(
      id: (j['id'] as num?)?.toInt()?? 0,
      mediaType: type,
      title: '${j['title']?? j['name']?? ''}',
      overview: '${j['overview']?? ''}',
      posterUrl: _imageUrl(s, j['poster_path'], 'w780'),
      backdropUrl: _imageUrl(s, j['backdrop_path'], 'w1280'),
      rating: (j['vote_average'] as num?)?.toDouble()?? 0,
      voteCount: (j['vote_count'] as num?)?.toInt()?? 0,
      releaseDate: '${j['release_date']?? j['first_air_date']?? ''}',
      genres: genres,
      cast: cast,
      backdrops: backdrops,
    );
  }

  // ---------- 缓存（标题|年份，7 天） ----------

  static String _cacheKey(String query, int? year) =>
  '$_cachePrefix${Uri.encodeComponent(query)}|${year?? ''}';

  static Future<TmdbInfo?> _readCache(
    TmdbSettings s, String query, int? year) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey(query, year));
      if (raw == null) return null;
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      final at = (j['at'] as num?)?.toInt()?? 0;
      final age = DateTime.now().millisecondsSinceEpoch - at;
      if (age < 0 || age > _cacheTtl.inMilliseconds) return null;
      // 图片域名配置变了（开了/关了图片修复），缓存里的图片
      // URL 是旧域名的，作废重刮，免得一直显示裂图。
      if ('${j['imgBase']?? ''}'!= s.effectiveImageBase) return null;
      final info = (j['info'] as Map?)?.cast<String, dynamic>();
      if (info == null) return null;
      final parsed = TmdbInfo.fromJson(info);
      return parsed.id > 0? parsed: null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeCache(
    TmdbSettings s, String query, int? year, TmdbInfo info) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _cacheKey(query, year),
        jsonEncode({
            'at': DateTime.now().millisecondsSinceEpoch,
            'imgBase': s.effectiveImageBase,
            'info': info.toJson(),
        }),
      );
    } catch (_) {}
  }
}
