import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// 首页分区编排（仿 Rex 首页分区）：每栏一个数据源 + 一种样式，
/// 顺序/显隐/标题/样式持久化在 SharedPreferences，
/// 编辑页（discover_edit_page.dart）改完即存，首页按编排渲染。
///
/// 数据源：
/// - continueWatching 继续观看（未看完的历史）
/// - favorites 我的收藏（全类型）
/// - watchlist 待看
/// - recentHistory 最近历史（全部历史，含看完的）
/// - mediaEntries 媒体入口（音乐/漫画/小说/听书快捷入口）
/// - siteCategory 订阅站点分类（存站点快照 + 分类 id，
///   分类 id 为空 = 站点首页最新；拉取失败该分区隐藏）
/// - embyLibrary Emby 库（复用 siteJson/subUrl/subName/categoryId/
///   categoryName 字段：站点快照为 type 9 的 Emby 服务器，
///   categoryId 为库 id，空 = 最新；拉取失败该分区隐藏）

enum DiscoverSource {
  continueWatching,
  favorites,
  watchlist,
  recentHistory,
  mediaEntries,
  siteCategory,
  embyLibrary,
}

enum DiscoverStyle {
  /// 横滑海报
  hScroll,

  /// 网格海报墙
  grid,

  /// 宽幅列表（大封面行）
  wideList,

  /// 排行榜紧凑（名次 + 小封面行）
  ranking,
}

extension DiscoverSourceLabel on DiscoverSource {
  String get label => switch (this) {
        DiscoverSource.continueWatching => '继续观看',
        DiscoverSource.favorites => '我的收藏',
        DiscoverSource.watchlist => '待看',
        DiscoverSource.recentHistory => '最近历史',
        DiscoverSource.mediaEntries => '媒体入口',
        DiscoverSource.siteCategory => '订阅站点分类',
        DiscoverSource.embyLibrary => 'Emby 库',
      };

  String get hint => switch (this) {
        DiscoverSource.continueWatching => '没看完的影片，点开接着看',
        DiscoverSource.favorites => '全部收藏（影片/音乐/漫画/小说/听书/直播）',
        DiscoverSource.watchlist => '待看清单里的影片',
        DiscoverSource.recentHistory => '全部播放历史，最新在前',
        DiscoverSource.mediaEntries => '音乐 / 漫画 / 小说 / 听书快捷入口',
        DiscoverSource.siteCategory => '从已有订阅里选一个站点（可带分类）',
        DiscoverSource.embyLibrary => '选一个 Emby/Jellyfin 服务器的某个媒体库，或该服务器的最新',
      };
}

extension DiscoverStyleLabel on DiscoverStyle {
  String get label => switch (this) {
        DiscoverStyle.hScroll => '横滑海报',
        DiscoverStyle.grid => '网格海报墙',
        DiscoverStyle.wideList => '宽幅列表',
        DiscoverStyle.ranking => '排行榜紧凑',
      };

  String get hint => switch (this) {
        DiscoverStyle.hScroll => '一排海报左右滑动',
        DiscoverStyle.grid => '多列海报墙平铺',
        DiscoverStyle.wideList => '大封面整行列表',
        DiscoverStyle.ranking => '带名次的紧凑列表',
      };
}

class DiscoverSection {
  /// 稳定 id：排序/缓存键都靠它，改标题样式不换 id。
  final String id;
  final DiscoverSource source;

  /// 分区标题（用户可改；空 = 用数据源默认名）。
  final String title;
  final DiscoverStyle style;
  final bool visible;

  /// siteCategory / embyLibrary 专用：站点快照（Site.toJson），
  /// 凭它直接拉首页/分类，不依赖订阅还在；
  /// subUrl/subName 只作来源标注与快照刷新。
  /// embyLibrary 时快照是 type 9 站点（key/api = 服务器地址，
  /// name = 服务器名），subUrl = 服务器地址，subName = 服务器名。
  final Map<String, dynamic>? siteJson;
  final String subUrl;
  final String subName;

  /// siteCategory 专用：分类 id，空 = 站点首页（最新）；
  /// embyLibrary 专用：媒体库 id，空 = 服务器最新。
  final String categoryId;
  final String categoryName;

  const DiscoverSection({
    required this.id,
    required this.source,
    this.title = '',
    this.style = DiscoverStyle.hScroll,
    this.visible = true,
    this.siteJson,
    this.subUrl = '',
    this.subName = '',
    this.categoryId = '',
    this.categoryName = '',
  });

  String get displayTitle {
    if (title.trim().isNotEmpty) return title.trim();
    if (source == DiscoverSource.embyLibrary) {
      final serverName = '${siteJson?['name'] ?? ''}'.isNotEmpty
          ? '${siteJson?['name']}'
          : subName;
      if (serverName.isNotEmpty) {
        return '$serverName · ${categoryName.isEmpty ? '最新' : categoryName}';
      }
    }
    if (source == DiscoverSource.siteCategory) {
      final siteName = '${siteJson?['name'] ?? ''}';
      if (siteName.isNotEmpty) {
        return categoryName.isEmpty ? siteName : '$siteName · $categoryName';
      }
    }
    return source.label;
  }

  /// 编辑页副标题：数据源 + 来源细节。
  String get sourceDetail {
    if (source == DiscoverSource.embyLibrary) {
      final serverName = '${siteJson?['name'] ?? ''}'.isNotEmpty
          ? '${siteJson?['name']}'
          : (subName.isEmpty ? '未知服务器' : subName);
      final cat = categoryName.isEmpty ? '最新' : categoryName;
      return '$serverName · $cat';
    }
    if (source != DiscoverSource.siteCategory) return source.label;
    final siteName = '${siteJson?['name'] ?? '未知站点'}';
    final cat = categoryName.isEmpty ? '首页最新' : categoryName;
    return subName.isEmpty ? '$siteName · $cat' : '$subName / $siteName · $cat';
  }

  Site? get site {
    final j = siteJson;
    if (j == null) return null;
    try {
      return Site.fromJson(j);
    } catch (_) {
      return null;
    }
  }

  DiscoverSection copyWith({
    String? title,
    DiscoverStyle? style,
    bool? visible,
  }) =>
      DiscoverSection(
        id: id,
        source: source,
        title: title ?? this.title,
        style: style ?? this.style,
        visible: visible ?? this.visible,
        siteJson: siteJson,
        subUrl: subUrl,
        subName: subName,
        categoryId: categoryId,
        categoryName: categoryName,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'source': source.name,
        'title': title,
        'style': style.name,
        'visible': visible,
        if (siteJson != null) 'site': siteJson,
        'subUrl': subUrl,
        'subName': subName,
        'categoryId': categoryId,
        'categoryName': categoryName,
      };

  /// 解析一条分区；字段坏/数据源不认识返回 null（整条丢弃，
  /// 不让一条坏数据拖垮整个首页）。
  static DiscoverSection? fromJson(Map<String, dynamic> j) {
    final source = DiscoverSource.values
        .where((s) => s.name == '${j['source'] ?? ''}')
        .firstOrNull;
    if (source == null) return null;
    final style = DiscoverStyle.values
            .where((s) => s.name == '${j['style'] ?? ''}')
            .firstOrNull ??
        DiscoverStyle.hScroll;
    final siteRaw = j['site'];
    if ((source == DiscoverSource.siteCategory ||
            source == DiscoverSource.embyLibrary) &&
        siteRaw is! Map) {
      return null; // 站点/Emby 分区没快照没法拉数据，丢弃
    }
    return DiscoverSection(
      id: '${j['id'] ?? ''}'.isEmpty ? newId() : '${j['id']}',
      source: source,
      title: '${j['title'] ?? ''}',
      style: style,
      visible: j['visible'] != false,
      siteJson: siteRaw is Map ? siteRaw.cast<String, dynamic>() : null,
      subUrl: '${j['subUrl'] ?? ''}',
      subName: '${j['subName'] ?? ''}',
      categoryId: '${j['categoryId'] ?? ''}',
      categoryName: '${j['categoryName'] ?? ''}',
    );
  }

  static int _counter = 0;
  static String newId() =>
      'sec${DateTime.now().millisecondsSinceEpoch}_${_counter++}';

  /// 新建一个本地数据源分区（默认标题/样式按数据源给）。
  factory DiscoverSection.local(DiscoverSource source) => DiscoverSection(
        id: newId(),
        source: source,
        style: switch (source) {
          // 收藏默认一行横滑（首页一行展示，不占整屏网格）。
          DiscoverSource.favorites => DiscoverStyle.hScroll,
          DiscoverSource.recentHistory => DiscoverStyle.wideList,
          _ => DiscoverStyle.hScroll,
        },
      );

  /// 新建一个订阅站点分类分区。
  /// HG/WeBox/Rex 等站的 ext 是整段插件代码（可达几百 KB），
  /// 不能塞进 SharedPreferences：大 ext 剥掉只存站点标识，
  /// 首页加载时凭 subUrl 回订阅缓存/拉取里按 key+api 找回完整站点，
  /// 找不回该分区自动隐藏。小 ext（如 iDuanju 类型标记）原样保留。
  factory DiscoverSection.siteCategory({
    required Site site,
    required String subUrl,
    required String subName,
    String categoryId = '',
    String categoryName = '',
  }) {
    final json = site.toJson();
    final ext = json['ext'];
    if (ext is String && ext.length > 2000) json['ext'] = null;
    return DiscoverSection(
      id: newId(),
      source: DiscoverSource.siteCategory,
      siteJson: json,
      subUrl: subUrl,
      subName: subName,
      categoryId: categoryId,
      categoryName: categoryName,
    );
  }

  /// 新建一个 Emby 库分区：复用 siteCategory 的字段布局，
  /// 站点快照为 type 9（key/api = 服务器地址，name = 服务器名），
  /// subUrl/subName 同为服务器地址/名，categoryId 为库 id（空 = 最新）。
  factory DiscoverSection.embyLibrary({
    required EmbyServer server,
    String categoryId = '',
    String categoryName = '',
  }) =>
      DiscoverSection(
        id: newId(),
        source: DiscoverSource.embyLibrary,
        siteJson: Site(
          key: server.server,
          name: server.name,
          type: 9,
          api: server.server,
        ).toJson(),
        subUrl: server.server,
        subName: server.name,
        categoryId: categoryId,
        categoryName: categoryName,
      );
}

class DiscoverLayout {
  static const _key = 'discover_layout_v1';

  /// 默认编排：保持旧首页观感（媒体入口 + 继续观看横滑 +
  /// 收藏网格），多带一个待看横滑（空时不占位）。
  /// 最近历史/站点分类/Emby 库由用户在编辑页添加。
  static List<DiscoverSection> defaults() => [
        DiscoverSection(
          id: 'default_media',
          source: DiscoverSource.mediaEntries,
          style: DiscoverStyle.hScroll,
        ),
        DiscoverSection(
          id: 'default_continue',
          source: DiscoverSource.continueWatching,
          style: DiscoverStyle.hScroll,
        ),
        DiscoverSection(
          id: 'default_favorites',
          source: DiscoverSource.favorites,
          style: DiscoverStyle.grid,
        ),
        DiscoverSection(
          id: 'default_watchlist',
          source: DiscoverSource.watchlist,
          style: DiscoverStyle.hScroll,
        ),
      ];

  /// 读编排：从没存过（或存坏了）给默认；
  /// 存过空列表 = 用户删光了，尊重空列表（首页有编辑入口）。
  static Future<List<DiscoverSection>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return defaults();
    try {
      final list = jsonDecode(raw);
      if (list is! List) return defaults();
      return list
          .whereType<Map>()
          .map((e) => DiscoverSection.fromJson(e.cast<String, dynamic>()))
          .whereType<DiscoverSection>()
          .toList();
    } catch (_) {
      return defaults();
    }
  }

  static Future<void> save(List<DiscoverSection> sections) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode(sections.map((s) => s.toJson()).toList()));
  }

  static const _homeContinueKey = 'home_show_continue_watching';
  static const _homeFavoritesKey = 'home_show_favorites';
  static const _homeWatchlistKey = 'home_show_watchlist';

  /// 首页内置区块开关（继续观看 / 收藏 / 待看），默认都显示。
  /// 与分区编排独立：关掉只是首页不展示对应区块，不删分区/数据。
  static Future<({bool continueWatching, bool favorites, bool watchlist})>
      loadHomeToggles() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      continueWatching: prefs.getBool(_homeContinueKey) ?? true,
      favorites: prefs.getBool(_homeFavoritesKey) ?? true,
      watchlist: prefs.getBool(_homeWatchlistKey) ?? true,
    );
  }

  /// 保存首页开关；只写传了的字段，没传的保持原值。
  static Future<void> saveHomeToggle({
    bool? continueWatching,
    bool? favorites,
    bool? watchlist,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (continueWatching != null) {
      await prefs.setBool(_homeContinueKey, continueWatching);
    }
    if (favorites != null) {
      await prefs.setBool(_homeFavoritesKey, favorites);
    }
    if (watchlist != null) {
      await prefs.setBool(_homeWatchlistKey, watchlist);
    }
  }

  static const _mediaContinueKey = 'media_home_show_continue';
  static const _mediaFavoritesKey = 'media_home_show_favorites';

  /// 漫画/小说/音乐（及听书）源首页的继续阅读 / 收藏开关，默认都显示。
  /// 三类共用一对开关；关掉只是源首页不展示，不删进度/收藏数据。
  static Future<({bool continueReading, bool favorites})>
      loadMediaHomeToggles() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      continueReading: prefs.getBool(_mediaContinueKey) ?? true,
      favorites: prefs.getBool(_mediaFavoritesKey) ?? true,
    );
  }

  static Future<void> saveMediaHomeToggle({
    bool? continueReading,
    bool? favorites,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (continueReading != null) {
      await prefs.setBool(_mediaContinueKey, continueReading);
    }
    if (favorites != null) {
      await prefs.setBool(_mediaFavoritesKey, favorites);
    }
  }

  /// 恢复默认：清掉存档，下次 load 给 defaults。
  static Future<List<DiscoverSection>> reset() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
    return defaults();
  }
}
