import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/plugin_registry.dart';
import '../services/source_check.dart';
import '../services/store.dart';
import '../services/tvbox.dart';

/// 设置 → 源管理：检测失效后被禁用/隐藏的源与停用插件的恢复入口。
/// - 已禁用源：site_prefs enabled=false（含一键禁用失效源），恢复=重新启用。
/// - 已隐藏源：检测结果失效（列表开「隐藏失效」时不显示），
///   恢复显示=清除该条失效检测结果，源重新出现在列表里（可再检测）。
/// - 已停用插件：插件注册表 enabled=false，恢复=重新启用。
/// 均支持单条恢复与批量恢复。站点名从订阅缓存解析，不发网络请求；
/// 缓存里找不到（订阅已删/改版）时用键里的站点标识兜底显示，
/// 恢复操作照样生效（清掉对应偏好/结果）。
class SourceManagePage extends StatefulWidget {
  const SourceManagePage({super.key});

  @override
  State<SourceManagePage> createState() => _SourceManagePageState();
}

typedef _SitePref = ({
  bool pinned,
  bool enabled,
  String name,
  String remark,
  String group
});

class _Entry {
  final String key; // site_prefs 键或检测结果键
  final String title;
  final String subtitle;
  const _Entry(this.key, this.title, this.subtitle);
}

class _SourceManagePageState extends State<SourceManagePage> {
  bool _loading = true;
  List<_Entry> _disabled = [];
  List<_Entry> _hidden = [];
  List<PluginRecord> _plugins = [];
  Map<String, _SitePref> _prefs = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 键 = 订阅链接|站点key|api。按已知订阅链接前缀拆，
  /// 订阅链接本身含 | 时也不误拆。
  (String subUrl, String siteKey, String api) _splitKey(
      String key, List<Subscription> subs) {
    for (final s in subs) {
      if (key.startsWith('${s.url}|')) {
        final rest = key.substring(s.url.length + 1);
        final i = rest.indexOf('|');
        if (i >= 0) return (s.url, rest.substring(0, i), rest.substring(i + 1));
        return (s.url, rest, '');
      }
    }
    final parts = key.split('|');
    if (parts.length >= 3) {
      return (parts.first, parts[1], parts.sublist(2).join('|'));
    }
    return (key, '', '');
  }

  Future<void> _load() async {
    final subs = await Store.loadSubscriptions();
    final subName = {for (final s in subs) s.url: s.name};
    // 站点名解析：只读各订阅缓存（内存/磁盘），不拉网络。
    final siteName = <String, String>{};
    for (final s in subs) {
      final sites = await TvBox.cachedSites(s.url) ?? const <Site>[];
      for (final site in sites) {
        siteName[Store.sitePrefKey(s.url, site)] = site.name;
        siteName[SourceChecker.keyOf(s.url, site)] = site.name;
      }
    }
    final prefs = await Store.loadSitePrefs();
    final results = await SourceChecker.loadAll();
    final plugins = await PluginRegistry.load();

    String titleOf(String key, String? prefName) {
      if (prefName != null && prefName.isNotEmpty) return prefName;
      final hit = siteName[key];
      if (hit != null && hit.isNotEmpty) return hit;
      final (_, siteKey, api) = _splitKey(key, subs);
      if (siteKey.isNotEmpty) return siteKey;
      return api.isNotEmpty ? api : key;
    }

    String subOf(String key) {
      final (url, _, _) = _splitKey(key, subs);
      return subName[url] ?? '未知订阅';
    }

    final disabled = <_Entry>[
      for (final e in prefs.entries)
        if (!e.value.enabled)
          _Entry(e.key, titleOf(e.key, e.value.name),
              '${subOf(e.key)} · 已禁用'),
    ]..sort((a, b) => a.title.compareTo(b.title));
    final hidden = <_Entry>[
      for (final e in results.entries)
        if (e.value.status == SourceCheckStatus.failed &&
            (prefs[e.key]?.enabled ?? true))
          _Entry(e.key, titleOf(e.key, prefs[e.key]?.name),
              '${subOf(e.key)} · ${e.value.msg}'),
    ]..sort((a, b) => a.title.compareTo(b.title));

    if (!mounted) return;
    setState(() {
      _prefs = prefs;
      _disabled = disabled;
      _hidden = hidden;
      _plugins = plugins.where((p) => !p.enabled).toList()
        ..sort((a, b) => a.name.compareTo(b.name));
      _loading = false;
    });
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _restoreDisabled(_Entry e) async {
    final cur = _prefs[e.key];
    if (cur != null) {
      await Store.saveSitePref(e.key, (
        pinned: cur.pinned,
        enabled: true,
        name: cur.name,
        remark: cur.remark,
        group: cur.group,
      ));
    }
    setState(() => _disabled = _disabled.where((x) => x.key != e.key).toList());
    _toast('已恢复启用「${e.title}」');
  }

  Future<void> _restoreHidden(_Entry e) async {
    final all = await SourceChecker.loadAll();
    all.remove(e.key);
    await SourceChecker.saveAll(all);
    setState(() => _hidden = _hidden.where((x) => x.key != e.key).toList());
    _toast('已恢复显示「${e.title}」，可重新检测');
  }

  Future<void> _restorePlugin(PluginRecord p) async {
    await PluginRegistry.setEnabled(p.id, true);
    setState(() => _plugins = _plugins.where((x) => x.id != p.id).toList());
    _toast('已恢复启用插件「${p.name}」');
  }

  Future<void> _restoreAll() async {
    final total = _disabled.length + _hidden.length + _plugins.length;
    if (total == 0) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('批量恢复'),
        content: Text('将恢复全部 $total 项：已禁用源重新启用、'
            '已隐藏（检测失效）源恢复显示并清除失效标记、停用插件重新启用。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('全部恢复')),
        ],
      ),
    );
    if (ok != true) return;
    for (final e in [..._disabled]) {
      final cur = _prefs[e.key];
      if (cur != null) {
        await Store.saveSitePref(e.key, (
          pinned: cur.pinned,
          enabled: true,
          name: cur.name,
          remark: cur.remark,
          group: cur.group,
        ));
      }
    }
    if (_hidden.isNotEmpty) {
      final all = await SourceChecker.loadAll();
      for (final e in _hidden) {
        all.remove(e.key);
      }
      await SourceChecker.saveAll(all);
    }
    for (final p in [..._plugins]) {
      await PluginRegistry.setEnabled(p.id, true);
    }
    if (!mounted) return;
    setState(() {
      _disabled = [];
      _hidden = [];
      _plugins = [];
    });
    _toast('已恢复全部 $total 项');
  }

  Widget _section(String title, String emptyHint, List<Widget> rows,
      {VoidCallback? onRestoreAll}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 8, 4),
          child: Row(children: [
            Expanded(
              child: Text(title,
                  style: Theme.of(context).textTheme.titleMedium),
            ),
            if (rows.isNotEmpty && onRestoreAll != null)
              TextButton(onPressed: onRestoreAll, child: const Text('批量恢复')),
          ]),
        ),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(emptyHint,
                style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          )
        else
          Card(
            margin: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(children: rows),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = _disabled.length + _hidden.length + _plugins.length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('源管理'),
        actions: [
          if (!_loading && total > 0)
            TextButton(onPressed: _restoreAll, child: const Text('全部恢复')),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.only(bottom: 32),
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: Text(
                      '检测失效后被禁用或隐藏的源在这里恢复。恢复显示会清除失效标记，源重新出现在订阅列表里，可重新检测。'),
                ),
                _section(
                  '已禁用源（${_disabled.length}）',
                  '没有被禁用的源。',
                  [
                    for (final e in _disabled)
                      ListTile(
                        leading: const Icon(Icons.block_outlined),
                        title: Text(e.title),
                        subtitle: Text(e.subtitle),
                        trailing: FilledButton.tonal(
                          onPressed: () => _restoreDisabled(e),
                          child: const Text('恢复启用'),
                        ),
                      ),
                  ],
                  onRestoreAll: () async {
                    for (final e in [..._disabled]) {
                      await _restoreDisabled(e);
                    }
                  },
                ),
                _section(
                  '已隐藏源 · 检测失效（${_hidden.length}）',
                  '没有检测失效被隐藏的源。',
                  [
                    for (final e in _hidden)
                      ListTile(
                        leading: const Icon(Icons.visibility_off_outlined),
                        title: Text(e.title),
                        subtitle: Text(e.subtitle),
                        trailing: FilledButton.tonal(
                          onPressed: () => _restoreHidden(e),
                          child: const Text('恢复显示'),
                        ),
                      ),
                  ],
                  onRestoreAll: () async {
                    for (final e in [..._hidden]) {
                      await _restoreHidden(e);
                    }
                  },
                ),
                _section(
                  '已停用插件（${_plugins.length}）',
                  '没有被停用的插件。',
                  [
                    for (final p in _plugins)
                      ListTile(
                        leading: const Icon(Icons.extension_outlined),
                        title: Text(p.name),
                        subtitle: Text(
                            '${p.group}${p.sourceName.isEmpty ? '' : ' · ${p.sourceName}'} · 已停用'),
                        trailing: FilledButton.tonal(
                          onPressed: () => _restorePlugin(p),
                          child: const Text('恢复启用'),
                        ),
                      ),
                  ],
                  onRestoreAll: () async {
                    for (final p in [..._plugins]) {
                      await _restorePlugin(p);
                    }
                  },
                ),
              ],
            ),
    );
  }
}
