import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'local_files.dart';
import 'ad_block.dart';
import 'cloud_drives.dart';
import 'source_config.dart';

/// 本地存储：订阅列表、直播源列表。
class Store {
  static const _subsKey = 'subscriptions';
  static const _embyServersKey = 'emby_servers';
  static const _embyCurrentKey = 'emby_current_server';
  static const _embyHomePosKey = 'emby_home_positions';
  static const _livesKey = 'live_sources';
  static const _historyKey = 'watch_history';
  static const _historyCap = 100;

  static Future<List<Subscription>> loadSubscriptions() =>
      _loadSubs(_subsKey);

  static Future<List<Subscription>> _loadSubs(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(key) ?? [];
    // 旧绝对容器路径迁移为相对路径（imported_files/文件名）
    var list = raw
        .map((s) => Subscription.fromJson(jsonDecode(s) as Map<String, dynamic>))
        .map((s) => s.copyWith(url: LocalFiles.storedRef(s.url)))
        .toList();
    // 存量无添加时间：按首次见到（现在）补记并落盘，
    // 不编造历史添加时间（2026-12-22 源列表显示时间）。
    if (list.any((s) => s.addedAtMs <= 0)) {
      final now = DateTime.now().millisecondsSinceEpoch;
      list = [
        for (final s in list)
          s.addedAtMs > 0 ? s : s.copyWith(addedAtMs: now)
      ];
      await prefs.setStringList(
          key, list.map((s) => jsonEncode(s.toJson())).toList());
    }
    return list;
  }

  static Future<void> saveSubscriptions(List<Subscription> subs) =>
      _saveSubs(_subsKey, subs);

  /// 保存时与存量按链接合并添加/更新时间：覆盖导入的
  /// 新对象、界面旧快照都不会把已记的时间冲掉；新条目
  /// 无添加时间的记现在。覆盖更新本身由调用方在合并
  /// 对象上写 updatedAtMs=now。
  static Future<void> _saveSubs(String key, List<Subscription> subs) async {
    final prefs = await SharedPreferences.getInstance();
    final stored = <String, Subscription>{};
    for (final s in prefs.getStringList(key) ?? []) {
      try {
        final sub =
            Subscription.fromJson(jsonDecode(s) as Map<String, dynamic>);
        stored[LocalFiles.storedRef(sub.url)] = sub;
      } catch (_) {}
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final merged = [
      for (final s in subs)
        () {
          final url = LocalFiles.storedRef(s.url);
          final old = stored[url];
          return s.copyWith(
            url: url,
            addedAtMs: s.addedAtMs > 0
                ? s.addedAtMs
                : (old != null && old.addedAtMs > 0 ? old.addedAtMs : now),
            updatedAtMs: s.updatedAtMs > (old?.updatedAtMs ?? 0)
                ? s.updatedAtMs
                : (old?.updatedAtMs ?? 0),
          );
        }()
    ];
    await prefs.setStringList(
        key, merged.map((s) => jsonEncode(s.toJson())).toList());
  }

  /// Emby/Jellyfin 服务器列表（独立分类）。
  /// 迁移：旧版服务器存在点播源订阅里（url=emby://https://host），
  /// 首次读取时搬到独立列表并从订阅移除，名称/备注保留，
  /// 账号/token 在 SourceConfigs 里以 server 为键，不受影响。
  static Future<List<EmbyServer>> loadEmbyServers() async {
    final prefs = await SharedPreferences.getInstance();
    final servers = <EmbyServer>[];
    for (final raw in prefs.getStringList(_embyServersKey) ?? []) {
      try {
        final sv = EmbyServer.fromJson(
            jsonDecode(raw) as Map<String, dynamic>);
        if (sv.server.isNotEmpty &&
            !servers.any((e) => e.server == sv.server)) {
          servers.add(sv);
        }
      } catch (_) {}
    }
    final subs = await loadSubscriptions();
    final legacy = subs
        .where((e) =>
            e.url.startsWith('emby://') || e.url.startsWith('jellyfin://'))
        .toList();
    if (legacy.isNotEmpty) {
      for (final e in legacy) {
        final server = e.url
            .replaceFirst(RegExp(r'^(emby|jellyfin)://'), '')
            .replaceAll(RegExp(r'/+$'), '');
        if (server.isEmpty || servers.any((x) => x.server == server)) {
          continue;
        }
        servers.add(EmbyServer(
            name: e.name.isEmpty
                ? (Uri.tryParse(server)?.host ?? server)
                : e.name,
            server: server,
            remark: e.remark));
      }
      await saveEmbyServers(servers);
      await saveSubscriptions(subs
          .where((e) =>
              !e.url.startsWith('emby://') &&
              !e.url.startsWith('jellyfin://'))
          .toList());
    }
    return servers;
  }

  static Future<void> saveEmbyServers(List<EmbyServer> servers) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _embyServersKey, servers.map((e) => jsonEncode(e.toJson())).toList());
  }

  static Future<String> loadEmbyCurrent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_embyCurrentKey) ?? '';
  }

  static Future<void> saveEmbyCurrent(String server) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_embyCurrentKey, server);
  }

  /// 某服首页离开时的位置（纵向滚动偏移 + 轮播张号），
  /// 按服务器分开存，杀进程后也恢复；没存过返回 null。
  static Future<({double offset, int carousel})?> loadEmbyHomePosition(
      String server) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_embyHomePosKey);
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final e = map[server];
      if (e is! Map) return null;
      final offset = (e['offset'] as num?)?.toDouble() ?? 0;
      final carousel = (e['carousel'] as num?)?.toInt() ?? 0;
      if (offset <= 0 && carousel <= 0) return null;
      return (offset: offset < 0 ? 0.0 : offset, carousel: carousel < 0 ? 0 : carousel);
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveEmbyHomePosition(
      String server, double offset, int carousel) async {
    if (server.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      Map<String, dynamic> map = {};
      final raw = prefs.getString(_embyHomePosKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) map = decoded;
      }
      map[server] = {
        'offset': offset < 0 ? 0 : offset,
        'carousel': carousel < 0 ? 0 : carousel,
      };
      await prefs.setString(_embyHomePosKey, jsonEncode(map));
    } catch (_) {}
  }

  /// 删服务器时连带清掉它的首页位置记录。
  static Future<void> removeEmbyHomePosition(String server) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_embyHomePosKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      if (decoded.remove(server) != null) {
        await prefs.setString(_embyHomePosKey, jsonEncode(decoded));
      }
    } catch (_) {}
  }

  /// 更新某个服务器的展示信息（图标/锁/统计/上次播放等），
  /// 返回更新后的完整列表；服务器不存在返回 null。
  static Future<List<EmbyServer>?> updateEmbyServer(
      String server, EmbyServer Function(EmbyServer) update) async {
    final servers = await loadEmbyServers();
    final i = servers.indexWhere((e) => e.server == server);
    if (i < 0) return null;
    servers[i] = update(servers[i]);
    await saveEmbyServers(servers);
    return servers;
  }

  /// 记录某服上次播放时间（资源库卡片右下相对时间）。
  static Future<void> touchEmbyPlayed(String server) async {
    await updateEmbyServer(server,
        (e) => e.copyWith(
            lastPlayedAtMs: DateTime.now().millisecondsSinceEpoch));
  }

  /// 缓存某服电影/节目总数（资源库卡片统计）。
  static Future<void> saveEmbyCounts(
      String server, int movies, int series) async {
    await updateEmbyServer(
        server,
        (e) => e.copyWith(
              movieCount: movies,
              seriesCount: series,
              countsAtMs: DateTime.now().millisecondsSinceEpoch,
            ));
  }

  /// 直播源：[(名称, 链接)]，链接可为 M3U 或 TXT。
  static Future<List<Subscription>> loadLiveSources() => _loadSubs(_livesKey);

  static Future<void> saveLiveSources(List<Subscription> lives) =>
      _saveSubs(_livesKey, lives);

  /// 观看历史：最新在前，最多保留 100 条。
  static Future<List<WatchHistory>> loadHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_historyKey) ?? [];
    final list = <WatchHistory>[];
    for (final item in raw) {
      try {
        list.add(WatchHistory.fromJson(
            jsonDecode(item) as Map<String, dynamic>));
      } catch (_) {
        // 坏数据直接跳过，不让一条坏记录拖垮整个历史。
      }
    }
    list.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return list;
  }

  static Future<void> _saveHistory(List<WatchHistory> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _historyKey, list.map((h) => jsonEncode(h.toJson())).toList());
  }

  /// 写入/更新一条历史（同 url 覆盖旧的），并置顶。
  static Future<void> upsertHistory(WatchHistory entry) async {
    if (await loadIncognito()) return;
    final list = await loadHistory();
    list.removeWhere((h) => h.url == entry.url);
    list.insert(0, entry);
    await _saveHistory(list.take(_historyCap).toList());
  }

  static Future<WatchHistory?> historyFor(String url) async {
    for (final h in await loadHistory()) {
      if (h.url == url) return h;
    }
    return null;
  }

  static Future<void> removeHistory(String url) async {
    final list = await loadHistory();
    list.removeWhere((h) => h.url == url);
    await _saveHistory(list);
  }

  static Future<void> clearHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_historyKey);
  }

  // ---- P0：收藏/搜索历史/设置/站点偏好 ----
  static const _favKey = 'favorites';
  static const _searchKey = 'search_history';
  static const _searchCap = 30;
  static const _themeKey = 'setting_theme_mode';
  static const _speedKey = 'setting_default_speed';
  static const _skipIntroKey = 'setting_skip_intro_sec';
  static const _skipOutroKey = 'setting_skip_outro_sec';
  static const _pipKey = 'setting_pip_enabled';
  static const _sitePrefsKey = 'site_prefs';
  static const _watchlistKey = 'watchlist';
  static const _followCountsKey = 'follow_episode_counts';

  // ---- 收藏/追剧（最新在前）----
  static Future<List<Favorite>> loadFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    final list = <Favorite>[];
    for (final item in prefs.getStringList(_favKey) ?? []) {
      try {
        list.add(Favorite.fromJson(jsonDecode(item) as Map<String, dynamic>));
      } catch (_) {}
    }
    list.sort((a, b) => b.addedAtMs.compareTo(a.addedAtMs));
    return list;
  }

  static Future<void> _saveFavorites(List<Favorite> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _favKey, list.map((f) => jsonEncode(f.toJson())).toList());
  }

  static Future<bool> isFavorite(String key) async =>
      (await loadFavorites()).any((f) => f.key == key);

  /// 切换收藏，返回切换后是否已收藏。
  static Future<bool> toggleFavorite(Favorite fav) async {
    final list = await loadFavorites();
    final i = list.indexWhere((f) => f.key == fav.key);
    if (i >= 0) {
      list.removeAt(i);
      await _saveFavorites(list);
      return false;
    }
    list.insert(0, fav);
    await _saveFavorites(list);
    return true;
  }

  static Future<void> removeFavorite(String key) async {
    final list = await loadFavorites()
      ..removeWhere((f) => f.key == key);
    await _saveFavorites(list);
  }

  static Future<void> clearFavorites() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_favKey);
  }

  // ---- 待看清单（与收藏同形状，独立一份）----
  static Future<List<Favorite>> loadWatchlist() async {
    final prefs = await SharedPreferences.getInstance();
    final list = <Favorite>[];
    for (final item in prefs.getStringList(_watchlistKey) ?? []) {
      try {
        list.add(Favorite.fromJson(jsonDecode(item) as Map<String, dynamic>));
      } catch (_) {}
    }
    list.sort((a, b) => b.addedAtMs.compareTo(a.addedAtMs));
    return list;
  }

  static Future<void> _saveWatchlist(List<Favorite> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _watchlistKey, list.map((f) => jsonEncode(f.toJson())).toList());
  }

  static Future<bool> isInWatchlist(String key) async =>
      (await loadWatchlist()).any((f) => f.key == key);

  /// 切换待看，返回切换后是否在待看清单。
  static Future<bool> toggleWatchlist(Favorite fav) async {
    final list = await loadWatchlist();
    final i = list.indexWhere((f) => f.key == fav.key);
    if (i >= 0) {
      list.removeAt(i);
      await _saveWatchlist(list);
      return false;
    }
    list.insert(0, fav);
    await _saveWatchlist(list);
    return true;
  }

  static Future<void> removeWatchlist(String key) async {
    final list = await loadWatchlist()
      ..removeWhere((f) => f.key == key);
    await _saveWatchlist(list);
  }

  // ---- 追剧新集基线：收藏 key -> 上次已知总集数 ----
  static Future<Map<String, int>> loadFollowCounts() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_followCountsKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return j.map((k, v) => MapEntry(k, (v as num?)?.toInt() ?? 0));
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveFollowCounts(Map<String, int> counts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_followCountsKey, jsonEncode(counts));
  }

  // ---- 搜索历史（最新在前，去重，最多 30 条）----
  static Future<List<String>> loadSearchHistory() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(_searchKey) ?? [];
  }

  static Future<void> addSearchHistory(String keyword) async {
    final k = keyword.trim();
    if (k.isEmpty || await loadIncognito()) return;
    final list = await loadSearchHistory()
      ..remove(k)
      ..insert(0, k);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_searchKey, list.take(_searchCap).toList());
  }

  static Future<void> removeSearchHistory(String keyword) async {
    final list = await loadSearchHistory()..remove(keyword);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_searchKey, list);
  }

  static Future<void> clearSearchHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_searchKey);
  }

  // ---- 聚合搜索范围：custom=false 搜全部已启用可搜索源；
  // custom=true 只搜 sites 里的站点（键 = sitePrefKey）。
  // 新加的源在自定义模式下默认不进搜索，勾上才搜。----
  static const _searchScopeCustomKey = 'search_scope_custom';
  static const _searchScopeSitesKey = 'search_scope_sites';

  static Future<({bool custom, Set<String> sites})> loadSearchScope() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      custom: prefs.getBool(_searchScopeCustomKey) ?? false,
      sites: (prefs.getStringList(_searchScopeSitesKey) ?? []).toSet(),
    );
  }

  static Future<void> saveSearchScope(bool custom, Set<String> sites) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_searchScopeCustomKey, custom);
    await prefs.setStringList(_searchScopeSitesKey, sites.toList());
  }

  // ---- 设置：主题（system/light/dark）、默认倍速 ----
  static Future<String> loadThemeMode() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_themeKey) ?? 'dark';
  }

  static Future<void> saveThemeMode(String mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_themeKey, mode);
  }

  static Future<double> loadDefaultSpeed() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getDouble(_speedKey) ?? 1.0;
  }

  static Future<void> saveDefaultSpeed(double speed) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_speedKey, speed);
  }

  // ---- 跳片头/片尾（秒，0=不跳；片尾到点自动下一集）----
  static Future<int> loadSkipIntro() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_skipIntroKey) ?? 0;
  }

  static Future<void> saveSkipIntro(int sec) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_skipIntroKey, sec);
  }

  static Future<int> loadSkipOutro() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_skipOutroKey) ?? 0;
  }

  static Future<void> saveSkipOutro(int sec) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_skipOutroKey, sec);
  }

  // ---- 画中画开关（默认开：退后台自动 PiP，播放页显示按钮；点关闭真退出不进 PiP）----
  static Future<bool> loadPipEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_pipKey) ?? true;
  }

  static Future<void> savePipEnabled(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_pipKey, v);
  }

  // ---- 广告屏蔽开关（默认开；实际读写走 AdBlock，这里转发）----
  static Future<bool> loadAdBlockEnabled() => AdBlock.load();
  static Future<void> saveAdBlockEnabled(bool v) => AdBlock.save(v);

  // ---- 站点置顶/禁用/改名/备注/分组：键 = 订阅链接|站点key|api，
  // 值 {pinned, enabled, name(显示名覆盖，空=原名), remark, group} ----
  static String sitePrefKey(String subUrl, Site site) =>
      '$subUrl|${site.key}|${site.api}';

  static Future<
      Map<
          String,
          ({
            bool pinned,
            bool enabled,
            String name,
            String remark,
            String group
          })>> loadSitePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_sitePrefsKey);
    if (raw == null) return {};
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map((k, v) {
        final m = (v as Map).cast<String, dynamic>();
        return MapEntry(k, (
          pinned: m['pinned'] == true,
          enabled: m['enabled'] != false,
          name: '${m['name'] ?? ''}',
          remark: '${m['remark'] ?? ''}',
          group: '${m['group'] ?? ''}'
        ));
      });
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveSitePref(
      String key,
      ({
        bool pinned,
        bool enabled,
        String name,
        String remark,
        String group
      }) pref) async {
    final all = await loadSitePrefs();
    if (!pref.pinned &&
        pref.enabled &&
        pref.name.isEmpty &&
        pref.remark.isEmpty &&
        pref.group.isEmpty) {
      all.remove(key);
    } else {
      all[key] = pref;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _sitePrefsKey,
        jsonEncode(all.map((k, v) => MapEntry(k, {
              'pinned': v.pinned,
              'enabled': v.enabled,
              'name': v.name,
              'remark': v.remark,
              'group': v.group
            }))));
  }

  // ---- 已删除的单个源（左滑删除，2026-12-21）----
  // 源来自订阅，刷新订阅会把源重新拉回来，所以删除不是
  // 删本地条目，而是记入已删名单（键 = sitePrefKey）：
  // TvBox 拉取/读缓存时统一过滤，刷新、重启、搜索、选源
  // 都不再出现。删订阅级联时该订阅的已删记录一并清掉
  // （重新添加同一订阅后源完整回来）。
  static const _deletedSitesKey = 'deleted_sites';

  static Future<Set<String>> loadDeletedSiteKeys() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_deletedSitesKey) ?? []).toSet();
  }

  /// 删除订阅内的单个源：记入已删名单（刷新不复活），并清掉
  /// 它的站点偏好、分组成员引用、搜索范围/固定分组勾选、
  /// 检测结果。返回清掉的分组成员数（给 UI 说清）。
  static Future<int> deleteSite(String subUrl, Site site) async {
    final key = sitePrefKey(subUrl, site);
    final prefs = await SharedPreferences.getInstance();
    final deleted = await loadDeletedSiteKeys()..add(key);
    await prefs.setStringList(_deletedSitesKey, deleted.toList());

    // 站点偏好（置顶/禁用/改名/备注/旧单字段分组）
    final sitePrefs = await loadSitePrefs();
    if (sitePrefs.remove(key) != null) {
      await prefs.setString(
          _sitePrefsKey,
          jsonEncode(sitePrefs.map((k, v) => MapEntry(k, {
                'pinned': v.pinned,
                'enabled': v.enabled,
                'name': v.name,
                'remark': v.remark,
                'group': v.group,
              }))));
    }

    // 分组成员引用
    final members = await loadGroupMembers();
    final removedMembers = members
        .where((m) =>
            m.subUrl == subUrl && m.siteKey == site.key && m.api == site.api)
        .length;
    if (removedMembers > 0) {
      await _saveGroupMembers(members
          .where((m) => !(m.subUrl == subUrl &&
              m.siteKey == site.key &&
              m.api == site.api))
          .toList());
    }

    // 搜索范围 + 固定分组勾选
    final scope = await loadSearchScope();
    if (scope.sites.contains(key)) {
      await saveSearchScope(
          scope.custom, scope.sites.where((k) => k != key).toSet());
    }
    final presets = await loadSearchPresets();
    var presetsChanged = false;
    for (var i = 0; i < presets.length; i++) {
      if (presets[i].sites.contains(key)) {
        presetsChanged = true;
        presets[i] = presets[i]
            .copyWith(sites: presets[i].sites.where((k) => k != key).toSet());
      }
    }
    if (presetsChanged) await _saveSearchPresets(presets);

    // 源检测结果（键与 sitePrefKey 同形）
    final rawChecks = prefs.getString('source_check_results');
    if (rawChecks != null && rawChecks.isNotEmpty) {
      try {
        final j = jsonDecode(rawChecks) as Map<String, dynamic>;
        if (j.remove(key) != null) {
          await prefs.setString('source_check_results', jsonEncode(j));
        }
      } catch (_) {}
    }
    return removedMembers;
  }

  // ---- 「隐藏失效」开关按订阅持久化：检测失效源被隐藏后，
  // 重进订阅仍隐藏；设置→源管理可恢复显示（清失效标记）。----
  static const _hideFailedKey = 'hide_failed_subs';

  static Future<Set<String>> loadHideFailedSubs() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_hideFailedKey) ?? []).toSet();
  }

  static Future<void> saveHideFailed(String subUrl, bool hide) async {
    final prefs = await SharedPreferences.getInstance();
    final all = (prefs.getStringList(_hideFailedKey) ?? []).toSet();
    if (hide) {
      all.add(subUrl);
    } else {
      all.remove(subUrl);
    }
    await prefs.setStringList(_hideFailedKey, all.toList());
  }

  // ---- 无痕模式（开启后不记观看/搜索历史）----
  static const _incognitoKey = 'setting_incognito';

  static Future<bool> loadIncognito() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_incognitoKey) ?? false;
  }

  static Future<void> saveIncognito(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_incognitoKey, v);
  }

  // ---- 听书语速（0.8/1.0/1.2/1.5，默认 1.0）----
  static const _ttsRateKey = 'setting_tts_rate';

  static Future<double> loadTtsRate() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getDouble(_ttsRateKey) ?? 1.0;
  }

  static Future<void> saveTtsRate(double v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_ttsRateKey, v);
  }

  // ---- 源分组（共用名单；条目 group 字段记分组名）----
  static const _groupsKey = 'source_groups';

  static Future<List<SourceGroup>> loadGroups() async {
    final list = (await loadJsonList(_groupsKey))
        .map(SourceGroup.fromJson)
        .where((g) => g.name.isNotEmpty)
        .toList();
    return list;
  }

  static Future<void> saveGroups(List<SourceGroup> groups) async {
    await saveJsonList(_groupsKey, groups.map((g) => g.toJson()).toList());
  }

  /// 新建分组（重名不重复建），返回是否新建。
  static Future<bool> addGroup(String name) async {
    final n = name.trim();
    if (n.isEmpty) return false;
    final groups = await loadGroups();
    if (groups.any((g) => g.name == n)) return false;
    groups.add(SourceGroup(name: n));
    await saveGroups(groups);
    return true;
  }

  /// 删除分组：组内条目回到未分组（订阅/直播/媒体源一并处理）。
  static Future<void> deleteGroup(String name) async {
    final groups = await loadGroups()..removeWhere((g) => g.name == name);
    await saveGroups(groups);
    await _regroup(name, '');
  }

  /// 重命名分组：条目 group 字段同步改名。
  static Future<void> renameGroup(String oldName, String newName) async {
    final n = newName.trim();
    if (n.isEmpty || n == oldName) return;
    final groups = await loadGroups();
    final i = groups.indexWhere((g) => g.name == oldName);
    if (i >= 0) {
      groups[i] = SourceGroup(name: n);
      await saveGroups(groups);
    } else {
      await addGroup(n);
    }
    await _regroup(oldName, n);
  }

  static Future<void> _regroup(String from, String to) async {
    final subs = await loadSubscriptions();
    if (subs.any((s) => s.group == from)) {
      await saveSubscriptions([
        for (final s in subs) s.group == from ? s.copyWith(group: to) : s
      ]);
    }
    final lives = await loadLiveSources();
    if (lives.any((s) => s.group == from)) {
      await saveLiveSources([
        for (final s in lives) s.group == from ? s.copyWith(group: to) : s
      ]);
    }
    // 订阅内单源的分组偏好一并同步改名/回未分组。
    final sitePrefs = await loadSitePrefs();
    if (sitePrefs.values.any((p) => p.group == from)) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _sitePrefsKey,
          jsonEncode(sitePrefs.map((k, v) => MapEntry(k, {
                'pinned': v.pinned,
                'enabled': v.enabled,
                'name': v.name,
                'remark': v.remark,
                'group': v.group == from ? to : v.group,
              }))));
    }
    // 歌单式分组成员（source_group_members）同步改名/移除：
    // 成员只是引用，源本体始终留在原订阅里。
    final members = await loadGroupMembers();
    if (members.any((m) => m.group == from)) {
      await _saveGroupMembers([
        for (final m in members)
          if (m.group != from)
            m
          else if (to.isNotEmpty)
            m.copyWith(group: to),
      ]);
    }
    // 媒体源条目是 JSON 列表，直接改 group 字段（避免与 media_sources 循环依赖）
    for (final kind in ['music', 'comic', 'novel', 'audiobook']) {
      final key = 'media_sources_$kind';
      final list = await loadJsonList(key);
      if (list.any((e) => '${e['group'] ?? ''}' == from)) {
        await saveJsonList(key, [
          for (final e in list)
            '${e['group'] ?? ''}' == from ? {...e, 'group': to} : e
        ]);
      }
    }
  }

  // ---- 文件选择器上次目录（导入文件默认从上次文件夹进入）----
  static const _lastPickDirKey = 'last_pick_dir';

  static Future<String?> loadLastPickDir() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_lastPickDirKey);
  }

  static Future<void> saveLastPickDir(String dir) async {
    if (dir.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lastPickDirKey, dir);
  }

  // ---- 通用 JSON 列表存储（音乐/漫画/小说源、阅读进度、媒体收藏）----
  static Future<List<Map<String, dynamic>>> loadJsonList(String key) async {
    final prefs = await SharedPreferences.getInstance();
    final out = <Map<String, dynamic>>[];
    for (final item in prefs.getStringList(key) ?? []) {
      try {
        out.add((jsonDecode(item) as Map).cast<String, dynamic>());
      } catch (_) {}
    }
    return out;
  }

  static Future<void> saveJsonList(
      String key, List<Map<String, dynamic>> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(key, list.map(jsonEncode).toList());
  }
  // ---- 每剧跳过记忆（键=剧名）：手动标记的片头结束/片尾开始位置、
  // 本剧片头/片尾秒数（覆盖全局设置）、本剧自动跳开关 ----
  static const _skipProfilesKey = 'skip_profiles_v1';
  static const _skipProfilesCap = 200;

  static Future<SkipProfile> loadSkipProfile(String title) async {
    final all = await _loadSkipProfiles();
    return all[title.trim()] ?? SkipProfile();
  }

  static Future<Map<String, SkipProfile>> _loadSkipProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_skipProfilesKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      return j.map((k, v) => MapEntry(
          k, SkipProfile.fromJson((v as Map).cast<String, dynamic>())));
    } catch (_) {
      return {};
    }
  }

  /// 保存某剧的跳过记忆；全空则删除该剧条目。超上限删最旧的。
  static Future<void> saveSkipProfile(String title, SkipProfile profile) async {
    final key = title.trim();
    if (key.isEmpty) return;
    final all = await _loadSkipProfiles();
    if (profile.isEmpty) {
      all.remove(key);
    } else {
      profile.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
      all[key] = profile;
      if (all.length > _skipProfilesCap) {
        final sorted = all.entries.toList()
          ..sort((a, b) => a.value.updatedAtMs.compareTo(b.value.updatedAtMs));
        for (final e in sorted.take(all.length - _skipProfilesCap)) {
          all.remove(e.key);
        }
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_skipProfilesKey,
        jsonEncode(all.map((k, v) => MapEntry(k, v.toJson()))));
  }
  // ---- 搜索范围固定分组（预设）：带名字保存一组勾选源，一键切换。
  // 与当前生效范围（loadSearchScope）分开存：切预设 = 把预设
  // 写进当前范围并记 active 名；手动改勾选后 active 清空
  // （见 saveSearchScope 的调用方 search_page）。----
  static const _searchPresetsKey = 'search_scope_presets';
  static const _searchActivePresetKey = 'search_scope_active_preset';

  static Future<List<SearchScopePreset>> loadSearchPresets() async {
    final list = <SearchScopePreset>[];
    for (final j in await loadJsonList(_searchPresetsKey)) {
      final p = SearchScopePreset.fromJson(j);
      if (p.name.isNotEmpty && !list.any((e) => e.name == p.name)) {
        list.add(p);
      }
    }
    return list;
  }

  static Future<void> _saveSearchPresets(
      List<SearchScopePreset> presets) async {
    await saveJsonList(
        _searchPresetsKey, presets.map((p) => p.toJson()).toList());
  }

  /// 保存/覆盖同名预设，并把它设为当前生效范围。
  static Future<List<SearchScopePreset>> saveSearchPreset(
      SearchScopePreset preset) async {
    final presets = await loadSearchPresets();
    final i = presets.indexWhere((p) => p.name == preset.name);
    if (i >= 0) {
      presets[i] = preset;
    } else {
      presets.add(preset);
    }
    await _saveSearchPresets(presets);
    await applySearchPreset(preset);
    return presets;
  }

  /// 一键切换到某个预设：写当前范围 + 记 active 名。
  static Future<void> applySearchPreset(SearchScopePreset preset) async {
    await saveSearchScope(preset.custom, preset.sites);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_searchActivePresetKey, preset.name);
  }

  static Future<String> loadActiveSearchPreset() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_searchActivePresetKey) ?? '';
  }

  /// 手动改勾选后调用：当前范围不再等于某个固定分组。
  static Future<void> clearActiveSearchPreset() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_searchActivePresetKey);
  }

  static Future<List<SearchScopePreset>> deleteSearchPreset(
      String name) async {
    final presets = await loadSearchPresets()
      ..removeWhere((p) => p.name == name);
    await _saveSearchPresets(presets);
    if (await loadActiveSearchPreset() == name) {
      await clearActiveSearchPreset();
    }
    return presets;
  }

  // ---- 订阅最近使用（点播源概览横滑栏排序：最近用过的在前）----
  static const _subRecentKey = 'sub_recent_used';

  static Future<Map<String, int>> loadSubRecentUsed() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_subRecentKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return j.map((k, v) => MapEntry(k, (v as num?)?.toInt() ?? 0));
    } catch (_) {
      return {};
    }
  }

  static Future<void> touchSubscription(String url) async {
    if (url.isEmpty) return;
    final all = await loadSubRecentUsed();
    all[url] = DateTime.now().millisecondsSinceEpoch;
    // 只留最近 64 条，防无限膨胀。
    if (all.length > 64) {
      final sorted = all.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      all
        ..clear()
        ..addEntries(sorted.take(64));
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_subRecentKey, jsonEncode(all));
  }

  // ---- 订阅更新状态（概览页说明「更新失败/无源」原因）----
  static const _subStatusKey = 'sub_update_status';

  static Future<Map<String, SubUpdateStatus>> loadSubStatuses() async {
    final out = <String, SubUpdateStatus>{};
    for (final j in await loadJsonList(_subStatusKey)) {
      final s = SubUpdateStatus.fromJson(j);
      if (s.url.isNotEmpty) out[s.url] = s;
    }
    return out;
  }

  static Future<void> saveSubStatus(SubUpdateStatus status) async {
    final all = await loadSubStatuses();
    all[status.url] = status;
    await saveJsonList(
        _subStatusKey, all.values.map((s) => s.toJson()).toList());
    if (status.siteCount >= 0) {
      await saveSubSiteCount(status.url, status.siteCount);
    }
  }

  // ---- 订阅站点数缓存（与 home_page 共用 sub_site_counts 键）----
  static Future<Map<String, int>> loadSubSiteCounts() async {
    final counts = await loadJsonList('sub_site_counts');
    return {
      for (final c in counts)
        '${c['url']}': (c['count'] as num?)?.toInt() ?? 0
    }..remove('');
  }

  static Future<void> saveSubSiteCount(String url, int count) async {
    final all = await loadSubSiteCounts();
    all[url] = count;
    await saveJsonList('sub_site_counts', [
      for (final e in all.entries) {'url': e.key, 'count': e.value}
    ]);
  }

  // ---- 歌单式分组成员：加入分组只是多一条引用，
  // 源仍留在原订阅的源列表里（不搬走、不从原处消失）。
  // 旧的单字段分组（订阅 group / 站点偏好 group）继续兼容，
  // 概览页把两者合并展示；新加入只写成员表，可多组共存。----
  static const _groupMembersKey = 'source_group_members';

  static Future<List<GroupMember>> loadGroupMembers() async {
    final list = <GroupMember>[];
    for (final j in await loadJsonList(_groupMembersKey)) {
      final m = GroupMember.fromJson(j);
      if (m.group.isNotEmpty && m.subUrl.isNotEmpty) list.add(m);
    }
    return list;
  }

  static Future<void> _saveGroupMembers(List<GroupMember> members) async {
    await saveJsonList(
        _groupMembersKey, members.map((m) => m.toJson()).toList());
  }

  /// 把某订阅内的一个源加入分组（歌单式引用）。已在组内返回 false。
  static Future<bool> addGroupMember(GroupMember member) async {
    await addGroup(member.group);
    final members = await loadGroupMembers();
    if (members.any((m) => m.sameAs(member))) return false;
    members.add(member);
    await _saveGroupMembers(members);
    return true;
  }

  /// 从分组移出（只删引用，原订阅里的源不受影响）。
  static Future<void> removeGroupMember(GroupMember member) async {
    final members = await loadGroupMembers()
      ..removeWhere((m) => m.sameAs(member));
    await _saveGroupMembers(members);
  }

  /// 全 app 统一的分组计数口径：同名分组是一个实体，成员来自
  /// 五处存储，全部计入——订阅 group、直播 group、媒体源
  /// （音乐/漫画/小说/听书）group、歌单式单源引用
  /// （source_group_members）、旧单字段站点偏好 group
  /// （与单源引用同一源同一组时去重，只算一次）。
  /// 概览 chips、分组页列表都以此为准，避免同名组两处数字
  /// 对不上（如订阅文件夹 py18 显示 3、概览 chip 显示 0）。
  static Future<Map<String, int>> loadGroupCounts() async {
    final counts = <String, int>{};
    void bump(String group) {
      if (group.isNotEmpty) counts[group] = (counts[group] ?? 0) + 1;
    }

    for (final s in await loadSubscriptions()) {
      bump(s.group);
    }
    for (final s in await loadLiveSources()) {
      bump(s.group);
    }
    for (final kind in ['music', 'comic', 'novel', 'audiobook']) {
      for (final e in await loadJsonList('media_sources_$kind')) {
        bump('${e['group'] ?? ''}');
      }
    }
    final members = await loadGroupMembers();
    final memberKeys = <String>{};
    for (final m in members) {
      bump(m.group);
      memberKeys.add('${m.group}|${m.subUrl}|${m.siteKey}|${m.api}');
    }
    // 旧单字段分组：键为 subUrl|siteKey|api（siteKey/api 取
    // 最后两段，subUrl 本身含 | 也不影响解析）。
    final prefs = await loadSitePrefs();
    for (final e in prefs.entries) {
      final group = e.value.group;
      if (group.isEmpty) continue;
      final parts = e.key.split('|');
      if (parts.length < 3) continue;
      final api = parts.last;
      final siteKey = parts[parts.length - 2];
      final subUrl = parts.sublist(0, parts.length - 2).join('|');
      if (memberKeys.contains('$group|$subUrl|$siteKey|$api')) continue;
      bump(group);
    }
    return counts;
  }

  // ---- 删除订阅级联清理（store/cloud 范围内能清的都清）----
  /// 删除一个订阅并清理它的附属数据：
  /// - 订阅本身、站点偏好（置顶/禁用/改名/分组）、隐藏失效标记
  /// - 搜索范围与固定分组里该订阅的勾选、最近使用、更新状态、站点数
  /// - 歌单分组成员引用、源检测结果
  /// - 插件源变量/Cookie/账号：source_configs 里以订阅链接或
  ///   其站点 api 为键的配置（sites 传缓存到的站点列表，
  ///   没缓存时只能清订阅链接本身那条）
  /// - 插件注册表里来源为该订阅的行
  /// - 网盘授权：cloudKinds 为调用方确认该订阅引用到的网盘，
  ///   逐个退出登录清凭据（网盘登录是全局一份，不引用就不动）
  /// 注意：SourceConfigs 有内存缓存（source_config.dart 不在本
  /// 组可改范围），若它已加载且之后又保存配置，磁盘上删掉的
  /// 条目可能被旧缓存写回——需在 source_config.dart 加删除
  /// API 后改走它，见报告。
  static Future<SubscriptionCleanupReport> deleteSubscriptionCascade(
    Subscription sub, {
    List<Site> sites = const [],
    List<CloudKind> cloudKinds = const [],
  }) async {
    final url = sub.url;
    final prefix = '$url|';
    final prefs = await SharedPreferences.getInstance();

    final subs = await loadSubscriptions()
      ..removeWhere((s) => s.url == url);
    await saveSubscriptions(subs);

    // 站点偏好
    final sitePrefs = await loadSitePrefs();
    final removedPrefs =
        sitePrefs.keys.where((k) => k.startsWith(prefix)).length;
    if (removedPrefs > 0) {
      sitePrefs.removeWhere((k, _) => k.startsWith(prefix));
      await prefs.setString(
          _sitePrefsKey,
          jsonEncode(sitePrefs.map((k, v) => MapEntry(k, {
                'pinned': v.pinned,
                'enabled': v.enabled,
                'name': v.name,
                'remark': v.remark,
                'group': v.group,
              }))));
    }

    await saveHideFailed(url, false);

    // 已删单个源记录：随订阅一起清，重新添加同一订阅后
    // 源完整回来，不被旧删除记录挡住。
    final deletedSites = await loadDeletedSiteKeys();
    if (deletedSites.any((k) => k.startsWith(prefix))) {
      await prefs.setStringList(_deletedSitesKey,
          deletedSites.where((k) => !k.startsWith(prefix)).toList());
    }

    // 搜索范围 + 固定分组勾选
    final scope = await loadSearchScope();
    final removedScope =
        scope.sites.where((k) => k.startsWith(prefix)).length;
    if (removedScope > 0) {
      await saveSearchScope(
          scope.custom,
          scope.sites.where((k) => !k.startsWith(prefix)).toSet());
    }
    final presets = await loadSearchPresets();
    var presetsChanged = false;
    for (var i = 0; i < presets.length; i++) {
      if (presets[i].sites.any((k) => k.startsWith(prefix))) {
        presetsChanged = true;
        presets[i] = presets[i].copyWith(
            sites:
                presets[i].sites.where((k) => !k.startsWith(prefix)).toSet());
      }
    }
    if (presetsChanged) await _saveSearchPresets(presets);

    // 最近使用 / 更新状态 / 站点数
    final recent = await loadSubRecentUsed()..remove(url);
    await prefs.setString(_subRecentKey, jsonEncode(recent));
    final statuses = await loadSubStatuses()..remove(url);
    await saveJsonList(
        _subStatusKey, statuses.values.map((s) => s.toJson()).toList());
    final counts = await loadSubSiteCounts()..remove(url);
    await saveJsonList('sub_site_counts', [
      for (final e in counts.entries) {'url': e.key, 'count': e.value}
    ]);

    // 歌单分组成员
    final members = await loadGroupMembers();
    final removedMembers = members.where((m) => m.subUrl == url).length;
    if (removedMembers > 0) {
      await _saveGroupMembers(
          members.where((m) => m.subUrl != url).toList());
    }

    // 源检测结果（键 = 订阅链接|站点key|api）
    var removedChecks = 0;
    final rawChecks = prefs.getString('source_check_results');
    if (rawChecks != null && rawChecks.isNotEmpty) {
      try {
        final j = jsonDecode(rawChecks) as Map<String, dynamic>;
        removedChecks = j.keys.where((k) => k.startsWith(prefix)).length;
        if (removedChecks > 0) {
          j.removeWhere((k, _) => k.startsWith(prefix));
          await prefs.setString('source_check_results', jsonEncode(j));
        }
      } catch (_) {}
    }

    // 插件源变量/Cookie/账号（source_configs，键 = 源 URL）
    final configKeys = <String>{
      url,
      for (final s in sites) s.api,
    }..remove('');
    final removedConfigs = await SourceConfigs.removeKeys(configKeys);

    // 插件注册表（来源为该订阅的行）+ 插件订阅记录
    final plugins = await loadJsonList('plugin_registry');
    final keptPlugins = plugins
        .where((p) =>
            '${p['sourceOrigin'] ?? ''}' != url &&
            !'${p['id'] ?? ''}'.startsWith(prefix))
        .toList();
    final removedPlugins = plugins.length - keptPlugins.length;
    if (removedPlugins > 0) {
      await saveJsonList('plugin_registry', keptPlugins);
    }
    final pluginSubs = await loadJsonList('plugin_subscriptions');
    final keptPluginSubs =
        pluginSubs.where((p) => '${p['origin'] ?? ''}' != url).toList();
    if (keptPluginSubs.length != pluginSubs.length) {
      await saveJsonList('plugin_subscriptions', keptPluginSubs);
    }

    // 网盘授权（只清调用方确认被该订阅引用到的）
    final clearedCloud = <String>[];
    for (final kind in cloudKinds) {
      await CloudDrives.logout(kind);
      clearedCloud.add(kind.label);
    }

    return SubscriptionCleanupReport(
      removedSitePrefs: removedPrefs,
      removedScopeSites: removedScope,
      removedGroupMembers: removedMembers,
      removedCheckResults: removedChecks,
      removedSourceConfigs: removedConfigs,
      removedPlugins: removedPlugins,
      clearedCloudKinds: clearedCloud,
    );
  }
}

/// 搜索范围固定分组：名字 + 是否自定义 + 勾选的源键集合。
class SearchScopePreset {
  final String name;
  final bool custom;
  final Set<String> sites;
  const SearchScopePreset(
      {required this.name, required this.custom, required this.sites});

  SearchScopePreset copyWith({bool? custom, Set<String>? sites}) =>
      SearchScopePreset(
          name: name,
          custom: custom ?? this.custom,
          sites: sites ?? this.sites);

  Map<String, dynamic> toJson() =>
      {'name': name, 'custom': custom, 'sites': sites.toList()};

  factory SearchScopePreset.fromJson(Map<String, dynamic> j) =>
      SearchScopePreset(
        name: '${j['name'] ?? ''}'.trim(),
        custom: j['custom'] == true,
        sites: {
          for (final e in (j['sites'] as List?) ?? []) '$e',
        }..remove(''),
      );
}

/// 订阅最近一次更新结果（概览页展示失败原因用）。
class SubUpdateStatus {
  final String url;
  final bool ok;
  final String error; // ok 时为空；无源时写明原因
  final int atMs;
  final int siteCount; // -1 = 未知（拉取失败）
  const SubUpdateStatus({
    required this.url,
    required this.ok,
    this.error = '',
    this.atMs = 0,
    this.siteCount = -1,
  });

  Map<String, dynamic> toJson() => {
        'url': url,
        'ok': ok,
        'error': error,
        'atMs': atMs,
        'siteCount': siteCount,
      };

  factory SubUpdateStatus.fromJson(Map<String, dynamic> j) =>
      SubUpdateStatus(
        url: '${j['url'] ?? ''}',
        ok: j['ok'] == true,
        error: '${j['error'] ?? ''}',
        atMs: (j['atMs'] as num?)?.toInt() ?? 0,
        siteCount: (j['siteCount'] as num?)?.toInt() ?? -1,
      );
}

/// 歌单式分组成员引用：指向某订阅内的一个源。
/// 源本体仍在原订阅里，成员只是分组里的一条引用。
class GroupMember {
  final String group;
  final String subUrl;
  final String siteKey;
  final String api;
  final String name; // 加入时的源名（展示兜底，源改名后以订阅内为准）
  const GroupMember({
    required this.group,
    required this.subUrl,
    required this.siteKey,
    required this.api,
    this.name = '',
  });

  bool sameAs(GroupMember other) =>
      group == other.group &&
      subUrl == other.subUrl &&
      siteKey == other.siteKey &&
      api == other.api;

  GroupMember copyWith({String? group}) => GroupMember(
        group: group ?? this.group,
        subUrl: subUrl,
        siteKey: siteKey,
        api: api,
        name: name,
      );

  Map<String, dynamic> toJson() => {
        'group': group,
        'subUrl': subUrl,
        'siteKey': siteKey,
        'api': api,
        'name': name,
      };

  factory GroupMember.fromJson(Map<String, dynamic> j) => GroupMember(
        group: '${j['group'] ?? ''}',
        subUrl: '${j['subUrl'] ?? ''}',
        siteKey: '${j['siteKey'] ?? ''}',
        api: '${j['api'] ?? ''}',
        name: '${j['name'] ?? ''}',
      );
}

/// 删订阅级联清理的实际清理计数（给 UI/报告说清清了什么）。
class SubscriptionCleanupReport {
  final int removedSitePrefs;
  final int removedScopeSites;
  final int removedGroupMembers;
  final int removedCheckResults;
  final int removedSourceConfigs;
  final int removedPlugins;
  final List<String> clearedCloudKinds;
  const SubscriptionCleanupReport({
    this.removedSitePrefs = 0,
    this.removedScopeSites = 0,
    this.removedGroupMembers = 0,
    this.removedCheckResults = 0,
    this.removedSourceConfigs = 0,
    this.removedPlugins = 0,
    this.clearedCloudKinds = const [],
  });

  String get summary {
    final parts = <String>[
      if (removedSitePrefs > 0) '站点偏好 $removedSitePrefs 条',
      if (removedScopeSites > 0) '搜索勾选 $removedScopeSites 个',
      if (removedGroupMembers > 0) '分组成员 $removedGroupMembers 条',
      if (removedCheckResults > 0) '检测结果 $removedCheckResults 条',
      if (removedSourceConfigs > 0) '源变量/Cookie $removedSourceConfigs 份',
      if (removedPlugins > 0) '插件登记 $removedPlugins 条',
      if (clearedCloudKinds.isNotEmpty)
        '网盘授权 ${clearedCloudKinds.join('、')}',
    ];
    return parts.isEmpty ? '无附属数据' : parts.join(' · ');
  }
}


/// 一部剧的跳过记忆（同剧各集共用；位置为秒）。
class SkipProfile {
  int? introEndSec; // 手动标记：片头到此结束
  int? outroStartSec; // 手动标记：片尾从此开始
  int? introSec; // 本剧片头秒数（null=跟随全局设置）
  int? outroSec; // 本剧片尾秒数（null=跟随全局设置）
  bool? autoSkip; // 本剧自动跳（null=跟随全局模式，false=只出胶囊）
  int? learnedIntroEndSec; // 同剧学到：标记集的片头终点（秒）
  int? learnedOutroLenSec; // 同剧学到：标记集的片尾长度（秒）
  int updatedAtMs;

  SkipProfile({
    this.introEndSec,
    this.outroStartSec,
    this.introSec,
    this.outroSec,
    this.autoSkip,
    this.learnedIntroEndSec,
    this.learnedOutroLenSec,
    this.updatedAtMs = 0,
  });

  bool get isEmpty =>
      introEndSec == null &&
      outroStartSec == null &&
      introSec == null &&
      outroSec == null &&
      autoSkip == null &&
      learnedIntroEndSec == null &&
      learnedOutroLenSec == null;

  Map<String, dynamic> toJson() => {
        if (introEndSec != null) 'introEndSec': introEndSec,
        if (outroStartSec != null) 'outroStartSec': outroStartSec,
        if (introSec != null) 'introSec': introSec,
        if (outroSec != null) 'outroSec': outroSec,
        if (autoSkip != null) 'autoSkip': autoSkip,
        if (learnedIntroEndSec != null)
          'learnedIntroEndSec': learnedIntroEndSec,
        if (learnedOutroLenSec != null)
          'learnedOutroLenSec': learnedOutroLenSec,
        'updatedAtMs': updatedAtMs,
      };

  factory SkipProfile.fromJson(Map<String, dynamic> j) => SkipProfile(
        introEndSec: (j['introEndSec'] as num?)?.toInt(),
        outroStartSec: (j['outroStartSec'] as num?)?.toInt(),
        introSec: (j['introSec'] as num?)?.toInt(),
        outroSec: (j['outroSec'] as num?)?.toInt(),
        autoSkip: j['autoSkip'] is bool ? j['autoSkip'] as bool : null,
        learnedIntroEndSec: (j['learnedIntroEndSec'] as num?)?.toInt(),
        learnedOutroLenSec: (j['learnedOutroLenSec'] as num?)?.toInt(),
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );

}
