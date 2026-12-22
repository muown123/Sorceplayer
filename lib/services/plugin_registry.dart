import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'media_sources.dart';
import 'plugin_guard.dart';
import 'store.dart';
import 'tvbox.dart';

/// i短剧式插件注册表：订阅展开的每个插件记录版本/来源/启用状态，
/// 检查更新时重新拉订阅比对版本，单插件/全部更新后清代码缓存，
/// 下次打开即拉新版代码。覆盖 iDuanju/HGhubX/Venera/MusicFree/
/// Legado/Rex 等带版本插件（无版本号的以代码哈希变化判更新）。
class PluginRecord {
  final String id; // 来源订阅|插件标识
  final String name;
  final String group; // 长视频/短剧/音乐/漫画/小说/听书/直播
  final String format;
  final String version; // 已装版本
  final String latestVersion;
  final String sourceName;
  final String sourceOrigin;
  final String manifestUrl;
  final bool enabled;
  final bool adult;
  final String description;
  final List<String> domains;
  final List<String> latestDomains;

  const PluginRecord({
    required this.id,
    required this.name,
    required this.group,
    required this.format,
    this.version = '',
    this.latestVersion = '',
    this.sourceName = '',
    this.sourceOrigin = '',
    this.manifestUrl = '',
    this.enabled = true,
    this.adult = false,
    this.description = '',
    this.domains = const [],
    this.latestDomains = const [],
  });

  bool get hasUpdate =>
      latestVersion.isNotEmpty &&
      version.isNotEmpty &&
      compareVersion(latestVersion, version) > 0;

  PluginRecord copyWith(
          {String? name,
          String? version,
          String? latestVersion,
          bool? enabled,
          String? description,
          List<String>? domains,
          List<String>? latestDomains}) =>
      PluginRecord(
        id: id,
        name: name ?? this.name,
        group: group,
        format: format,
        version: version ?? this.version,
        latestVersion: latestVersion ?? this.latestVersion,
        sourceName: sourceName,
        sourceOrigin: sourceOrigin,
        manifestUrl: manifestUrl,
        enabled: enabled ?? this.enabled,
        adult: adult,
        description: description ?? this.description,
        domains: domains ?? this.domains,
        latestDomains: latestDomains ?? this.latestDomains,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'group': group,
        'format': format,
        'version': version,
        'latestVersion': latestVersion,
        'sourceName': sourceName,
        'sourceOrigin': sourceOrigin,
        'manifestUrl': manifestUrl,
        'enabled': enabled,
        'adult': adult,
        'description': description,
        'domains': domains,
        'latestDomains': latestDomains,
      };

  factory PluginRecord.fromJson(Map<String, dynamic> j) => PluginRecord(
        id: '${j['id'] ?? ''}',
        name: '${j['name'] ?? ''}',
        group: '${j['group'] ?? ''}',
        format: '${j['format'] ?? ''}',
        version: '${j['version'] ?? ''}',
        latestVersion: '${j['latestVersion'] ?? ''}',
        sourceName: '${j['sourceName'] ?? ''}',
        sourceOrigin: '${j['sourceOrigin'] ?? ''}',
        manifestUrl: '${j['manifestUrl'] ?? ''}',
        enabled: j['enabled'] != false,
        adult: j['adult'] == true,
        description: '${j['description'] ?? ''}',
        domains: ((j['domains'] as List?) ?? []).map((e) => '$e').toList(),
        latestDomains:
            ((j['latestDomains'] as List?) ?? []).map((e) => '$e').toList(),
      );
}

class PluginSubRecord {
  final String origin;
  final String name;
  final String kindLabel;
  final int total;
  final int installed;
  final String error;
  final int lastCheckMs;
  const PluginSubRecord({
    required this.origin,
    required this.name,
    this.kindLabel = '',
    this.total = 0,
    this.installed = 0,
    this.error = '',
    this.lastCheckMs = 0,
  });
  Map<String, dynamic> toJson() => {
        'origin': origin,
        'name': name,
        'kindLabel': kindLabel,
        'total': total,
        'installed': installed,
        'error': error,
        'lastCheckMs': lastCheckMs,
      };
  factory PluginSubRecord.fromJson(Map<String, dynamic> j) =>
      PluginSubRecord(
        origin: '${j['origin'] ?? ''}',
        name: '${j['name'] ?? ''}',
        kindLabel: '${j['kindLabel'] ?? ''}',
        total: (j['total'] as num?)?.toInt() ?? 0,
        installed: (j['installed'] as num?)?.toInt() ?? 0,
        error: '${j['error'] ?? ''}',
        lastCheckMs: (j['lastCheckMs'] as num?)?.toInt() ?? 0,
      );
}

/// 版本比较：数字段逐段比，非数字段字典序；1.0.23 > 1.0.21。
int compareVersion(String a, String b) {
  List<String> parts(String v) =>
      v.replaceFirst(RegExp(r'^[vV]'), '').split(RegExp(r'[.\-_]'));
  final pa = parts(a), pb = parts(b);
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final x = i < pa.length ? pa[i] : '0';
    final y = i < pb.length ? pb[i] : '0';
    final nx = int.tryParse(x), ny = int.tryParse(y);
    final c = (nx != null && ny != null) ? nx.compareTo(ny) : x.compareTo(y);
    if (c != 0) return c;
  }
  return 0;
}

class PluginRegistry {
  static const _pluginsKey = 'plugin_registry';
  static const _subsKey = 'plugin_subscriptions';
  static const _autoKey = 'plugin_auto_update';
  static const _lastCheckKey = 'plugin_last_check_ms';
  static bool _checking = false;

  static Future<List<PluginRecord>> load() async =>
      (await Store.loadJsonList(_pluginsKey))
          .map(PluginRecord.fromJson)
          .where((p) => p.id.isNotEmpty)
          .toList();

  static Future<void> _save(List<PluginRecord> list) =>
      Store.saveJsonList(_pluginsKey, list.map((p) => p.toJson()).toList());

  static Future<List<PluginSubRecord>> loadSubs() async =>
      (await Store.loadJsonList(_subsKey))
          .map(PluginSubRecord.fromJson)
          .toList();

  static Future<bool> autoUpdate() async =>
      (await SharedPreferences.getInstance()).getBool(_autoKey) ?? true;

  static Future<void> setAutoUpdate(bool v) async =>
      (await SharedPreferences.getInstance()).setBool(_autoKey, v);

  /// 禁用插件的 manifestUrl 集合（浏览页展开时过滤）。
  static Future<Set<String>> disabledManifests() async => (await load())
      .where((p) => !p.enabled)
      .map((p) => p.manifestUrl)
      .toSet();

  static String _groupOf(String type, MediaKind? kind) => switch (type) {
        'video' => '长视频',
        'shortdrama' => '短剧',
        'music' => '音乐',
        'comic' => '漫画',
        'novel' => '小说',
        'audiobook' => '听书',
        'live' => '直播',
        _ => kind?.label ?? '长视频',
      };

  /// 扫描全部订阅/源条目展开插件并与注册表合并：
  /// 新插件登记已装版本，老插件更新 latestVersion（不自动升级，
  /// 等用户点更新；i短剧同款）。返回 (插件, 订阅, 失败数)。
  static Future<(List<PluginRecord>, List<PluginSubRecord>, int)> check(
      {bool force = true}) async {
    if (_checking) return (await load(), await loadSubs(), 0);
    _checking = true;
    try {
      if (force) MediaSources.invalidateCaches();
      final old = {for (final p in await load()) p.id: p};
      final found = <String, PluginRecord>{};
      final subs = <PluginSubRecord>[];
      var failures = 0;
      final now = DateTime.now().millisecondsSinceEpoch;

      void add(PluginRecord p) {
        final prev = old[p.id];
        if (prev == null) {
          found[p.id] = p.copyWith(
              latestVersion: p.version, latestDomains: p.domains);
        } else {
          found[p.id] = prev.copyWith(
            name: p.name,
            latestVersion:
                p.version.isNotEmpty ? p.version : prev.latestVersion,
            description:
                p.description.isNotEmpty ? p.description : prev.description,
            latestDomains: p.domains.isNotEmpty ? p.domains : prev.domains,
          );
        }
      }

      // 媒体源条目（iDuanju/Venera/MusicFree/Legado/ctts 订阅与单源）
      for (final kind in MediaKind.values) {
        for (final entry in await MediaSources.load(kind)) {
          if (!MediaSources.engineReady(entry.format)) continue;
          try {
            final plugins = await MediaSources.expand(entry);
            for (final pl in plugins) {
              add(PluginRecord(
                id: '${entry.origin}|${pl.manifestUrl}',
                name: pl.name,
                group: _groupOf(pl.type, kind),
                format: pl.format,
                version: pl.version,
                sourceName: entry.name,
                sourceOrigin: entry.origin,
                manifestUrl: pl.manifestUrl,
                adult: pl.adult,
                description: pl.description,
              ));
            }
            subs.add(PluginSubRecord(
                origin: entry.origin,
                name: entry.name,
                kindLabel: kind.label,
                total: plugins.length,
                installed: plugins.length,
                lastCheckMs: now));
          } catch (e) {
            failures++;
            subs.add(PluginSubRecord(
                origin: entry.origin,
                name: entry.name,
                kindLabel: kind.label,
                error: '$e',
                lastCheckMs: now));
          }
        }
      }

      // 点播订阅里的插件站点（HG type5 / WeBox type6 / iDuanju type7 / Rex type8）
      for (final sub in await Store.loadSubscriptions()) {
        try {
          final sites =
              await TvBox.fetchSites(sub.url, forceRefresh: force);
          final pluginSites =
              sites.where((s) => const {5, 6, 7, 8}.contains(s.type)).toList();
          if (pluginSites.isEmpty) continue;
          for (final s in pluginSites) {
            var version = s.version;
            var domains = <String>[];
            final ext = s.ext ?? '';
            try {
              final data = jsonDecode(ext);
              if (data is Map && data['manifest'] is Map) {
                final m = data['manifest'] as Map;
                version = '${m['version'] ?? ''}';
                domains = _domainsOf(m);
              }
            } catch (_) {
              version = TvBox.parseVersion(ext) ?? '';
            }
            add(PluginRecord(
              id: '${sub.url}|${s.key}|${s.api}',
              name: s.name,
              group: s.type == 7 ? _groupOf(s.ext ?? '', null) : '长视频',
              format: switch (s.type) {
                5 => 'hg',
                6 => 'webox',
                7 => 'idj',
                _ => 'rex',
              },
              version: version,
              sourceName: sub.name,
              sourceOrigin: sub.url,
              manifestUrl: s.api,
              domains: domains,
            ));
          }
          subs.add(PluginSubRecord(
              origin: sub.url,
              name: sub.name,
              kindLabel: '影视',
              total: pluginSites.length,
              installed: pluginSites.length,
              lastCheckMs: now));
        } catch (e) {
          failures++;
          subs.add(PluginSubRecord(
              origin: sub.url,
              name: sub.name,
              kindLabel: '影视',
              error: '$e',
              lastCheckMs: now));
        }
      }

      // 来源已删除的插件从注册表移除；其余保留启用状态。
      final list = found.values.toList()
        ..sort((a, b) => a.group.compareTo(b.group) != 0
            ? a.group.compareTo(b.group)
            : a.name.compareTo(b.name));
      await _save(list);
      await Store.saveJsonList(
          _subsKey, subs.map((s) => s.toJson()).toList());
      await (await SharedPreferences.getInstance())
          .setInt(_lastCheckKey, now);
      return (list, subs, failures);
    } finally {
      _checking = false;
    }
  }

  static List<String> _domainsOf(Map manifest) =>
      PluginGuard.domainsFromManifest(manifest.cast<String, dynamic>());

  /// 更新单个插件：已装版本对齐最新并清代码缓存，下次打开拉新版。
  static Future<void> applyUpdate(String id) async {
    final list = await load();
    await _save([
      for (final p in list)
        p.id == id
            ? p.copyWith(
                version: p.latestVersion, domains: p.latestDomains)
            : p
    ]);
    MediaSources.invalidateCaches();
  }

  static Future<int> applyAllUpdates() async {
    final list = await load();
    var n = 0;
    await _save([
      for (final p in list)
        if (p.hasUpdate)
          () {
            n++;
            return p.copyWith(
                version: p.latestVersion, domains: p.latestDomains);
          }()
        else
          p
    ]);
    if (n > 0) MediaSources.invalidateCaches();
    return n;
  }

  static Future<void> setEnabled(String id, bool enabled) async {
    final list = await load();
    await _save([
      for (final p in list) p.id == id ? p.copyWith(enabled: enabled) : p
    ]);
  }

  /// 启动/回前台静默检查：自动更新开且距上次检查 ≥6 小时才跑。
  static Future<void> maybeAutoCheck() async {
    try {
      if (!await autoUpdate()) return;
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt(_lastCheckKey) ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - last <
          6 * 60 * 60 * 1000) {
        return;
      }
      await check();
    } catch (_) {}
  }
}
