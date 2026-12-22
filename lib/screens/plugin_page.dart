import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import 'package:flutter/services.dart';
import '../widgets/responsive.dart';
import '../widgets/clearable_search_field.dart';

import '../models/models.dart';
import '../services/media_sources.dart';
import '../services/plugin_registry.dart';
import 'media_pages.dart';
import 'site_page.dart';
import '../services/source_config.dart';

/// i短剧式插件页：已启用/可更新/订阅源统计、频道工作台/订阅双页签、
/// 搜索、全部/已启用/已停用/可更新筛选、按类型分组、版本→新版本、
/// 更新按钮、启用开关；订阅页自动更新开关与刷新全部。
class PluginPage extends StatefulWidget {
  const PluginPage({super.key});
  @override
  State<PluginPage> createState() => _PluginPageState();
}

class _PluginPageState extends State<PluginPage> {
  List<PluginRecord> _plugins = [];
  List<PluginSubRecord> _subs = [];
  bool _loading = true;
  bool _checking = false;
  bool _auto = true;
  int _tab = 0; // 0 工作台 1 订阅
  String _filter = '全部';
  String _query = '';
  bool _batching = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final plugins = await PluginRegistry.load();
    final subs = await PluginRegistry.loadSubs();
    final auto = await PluginRegistry.autoUpdate();
    if (!mounted) return;
    setState(() {
      _plugins = plugins;
      _subs = subs;
      _auto = auto;
      _loading = false;
    });
    if (plugins.isEmpty) _check();
  }

  Future<void> _check() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final (plugins, subs, failures) = await PluginRegistry.check();
      if (!mounted) return;
      setState(() {
        _plugins = plugins;
        _subs = subs;
      });
      final updates = plugins.where((p) => p.hasUpdate).length;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(failures > 0
              ? '检查完成：$updates 个可更新，$failures 个订阅拉取失败'
              : '检查完成：$updates 个可更新')));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('检查失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  List<PluginRecord> get _filtered {
    var list = _plugins;
    list = switch (_filter) {
      '已启用' => list.where((p) => p.enabled).toList(),
      '已停用' => list.where((p) => !p.enabled).toList(),
      '可更新' => list.where((p) => p.hasUpdate).toList(),
      _ => list,
    };
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      list = list
          .where((p) =>
              p.name.toLowerCase().contains(q) ||
              p.sourceName.toLowerCase().contains(q) ||
              p.format.contains(q))
          .toList();
    }
    return list;
  }

  /// 重复插件分组：同名+同类型+同格式视为同一插件的多个来源副本。
  /// 每组按版本新到旧排（最新版优先，其次已装版本，再次已启用），
  /// 第一名是保留对象，其余是清理对象。
  Map<String, List<PluginRecord>> get _duplicateGroups {
    final groups = <String, List<PluginRecord>>{};
    for (final p in _plugins) {
      final key = '${p.name.trim().toLowerCase()}|${p.group}|${p.format}';
      groups.putIfAbsent(key, () => []).add(p);
    }
    groups.removeWhere((_, v) => v.length < 2);
    for (final v in groups.values) {
      v.sort((a, b) {
        var c = compareVersion(
            b.latestVersion.isNotEmpty ? b.latestVersion : b.version,
            a.latestVersion.isNotEmpty ? a.latestVersion : a.version);
        if (c != 0) return c;
        c = compareVersion(b.version, a.version);
        if (c != 0) return c;
        return (b.enabled ? 1 : 0).compareTo(a.enabled ? 1 : 0);
      });
    }
    return groups;
  }

  /// 清理重复：保留每组最新版并确保启用，旧副本停用。
  /// 不删注册表行——订阅里还在，下次检查会重新登记，
  /// 停用状态能跨检查保留，删行反而会复活成启用。
  Future<void> _cleanDuplicates() async {
    final groups = _duplicateGroups;
    if (groups.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('没有重复插件')));
      return;
    }
    final losers = [for (final v in groups.values) ...v.skip(1)];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清理重复插件'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('发现 ${groups.length} 组重复，共 ${losers.length} 个旧副本。'
                  '保留每组最新版并启用，其余停用（订阅里仍在，'
                  '想恢复随时手动打开开关）：'),
              const SizedBox(height: 8),
              for (final v in groups.values)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text('· ${v.first.name} ×${v.length}，'
                      '保留 v${v.first.latestVersion.isNotEmpty ? v.first.latestVersion : v.first.version}'
                      '（${v.first.sourceName}）'),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('清理')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _batching = true);
    var changed = 0;
    for (final v in groups.values) {
      if (!v.first.enabled) {
        await PluginRegistry.setEnabled(v.first.id, true);
        changed++;
      }
      for (final p in v.skip(1)) {
        if (p.enabled) {
          await PluginRegistry.setEnabled(p.id, false);
          changed++;
        }
      }
    }
    if (!mounted) return;
    final keepIds = {for (final v in groups.values) v.first.id};
    final loserIds = {for (final p in losers) p.id};
    setState(() {
      _batching = false;
      _plugins = [
        for (final p in _plugins)
          keepIds.contains(p.id)
              ? p.copyWith(enabled: true)
              : loserIds.contains(p.id)
                  ? p.copyWith(enabled: false)
                  : p
      ];
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(changed == 0
            ? '重复插件已是最新版启用、旧版停用状态'
            : '已清理 ${groups.length} 组重复，调整 $changed 个开关')));
  }

  /// 批量启停当前筛选/搜索结果（全部/已启用/已停用/可更新 + 搜索词）。
  Future<void> _batchSetEnabled(bool enabled) async {
    final targets =
        _filtered.where((p) => p.enabled != enabled).toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(enabled ? '当前列表已全部启用' : '当前列表已全部停用')));
      return;
    }
    setState(() => _batching = true);
    for (final p in targets) {
      await PluginRegistry.setEnabled(p.id, enabled);
    }
    if (!mounted) return;
    final ids = {for (final p in targets) p.id};
    setState(() {
      _batching = false;
      _plugins = [
        for (final p in _plugins)
          ids.contains(p.id) ? p.copyWith(enabled: enabled) : p
      ];
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:
            Text('已${enabled ? '启用' : '停用'} ${targets.length} 个插件')));
  }

  /// 点插件打开内容播放（2026-12-22）：以前点按只看日志，
  /// 用户找不到播放入口。iDuanju 影视插件按 type7 站打开，
  /// 媒体插件进对应媒体页；HG/WeBox/Rex 需要订阅里的站点
  /// 配置才能打开，引导到点播源「插件」区点开。
  void _openPlugin(PluginRecord p) {
    if (!p.enabled) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('该插件已停用，先打开右侧开关')));
      return;
    }
    if (p.format == 'idj' && (p.group == '长视频' || p.group == '短剧')) {
      Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => SitePage(
                site: Site(
                    key: p.id, name: p.name, type: 7, api: p.manifestUrl))),
      );
      return;
    }
    final kind = switch (p.group) {
      '音乐' => MediaKind.music,
      '漫画' => MediaKind.comic,
      '小说' => MediaKind.novel,
      '听书' => MediaKind.audiobook,
      _ => null,
    };
    if (kind != null &&
        const {'idj', 'venera', 'musicfree', 'legado', 'ctts', 'lx'}
            .contains(p.format)) {
      Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => MediaHomePage(
                  kind: kind,
                  audiobook: kind == MediaKind.audiobook,
                  initialPlugin: MediaPlugin(
                    name: p.name,
                    manifestUrl: p.manifestUrl,
                    type: kind.typeName,
                    format: p.format,
                    adult: p.adult,
                    version: p.version,
                    description: p.description,
                  ),
                )),
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('到点播源「插件」区按订阅展开，点这个插件即可打开播放')));
  }

  /// JS/调试日志：复用源配置的 SourceDebugLog（按源 URL 分桶），
  /// 插件的 manifest 地址与来源订阅两个桶合并展示。
  void _showLog(PluginRecord p) {
    final seen = <String>{};
    final logs = <String>[
      for (final key in [p.manifestUrl, p.sourceOrigin])
        for (final line in SourceDebugLog.of(key))
          if (seen.add(line)) line,
    ];
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(
                  child: Text('${p.name} · 日志',
                      style: const TextStyle(
                          fontSize: 18, fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis),
                ),
                if (logs.isNotEmpty) ...[
                  IconButton(
                    icon: const Icon(Icons.copy_outlined),
                    tooltip: '复制日志',
                    onPressed: () async {
                      await Clipboard.setData(
                          ClipboardData(text: logs.join('\n')));
                      if (ctx.mounted) {
                        ScaffoldMessenger.of(ctx).showSnackBar(
                            const SnackBar(content: Text('日志已复制')));
                      }
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: '清空日志',
                    onPressed: () {
                      SourceDebugLog.clear(p.manifestUrl);
                      SourceDebugLog.clear(p.sourceOrigin);
                      Navigator.pop(ctx);
                    },
                  ),
                ],
                IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx)),
              ]),
              const SizedBox(height: 8),
              if (logs.isEmpty)
                const Text('暂无日志。日志只在该源开启「调试」时记录：'
                    '到点播源/媒体源长按该源进「源配置」打开调试开关，'
                    '再打开插件触发请求后回来查看。')
              else
                Flexible(
                  child: SingleChildScrollView(
                    child: SelectableText(logs.join('\n'),
                        style: const TextStyle(
                            fontSize: 12, fontFamily: 'monospace')),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showUpdate(PluginRecord p) async {
    final added = p.latestDomains
        .where((d) => !p.domains.contains(d))
        .toList();
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                const Text('更新插件',
                    style:
                        TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                const Spacer(),
                IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx, false)),
              ]),
              Row(children: [
                Flexible(
                    child: Text(p.name,
                        style: const TextStyle(
                            fontSize: 22, fontWeight: FontWeight.bold))),
                if (p.adult) ...[
                  const SizedBox(width: 8),
                  const Chip(
                      label: Text('18+'),
                      visualDensity: VisualDensity.compact),
                ],
              ]),
              const SizedBox(height: 4),
              Text('${p.group} · v${p.latestVersion} · 来源 ${p.sourceName}',
                  style: TextStyle(
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
              if (p.description.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(p.description, maxLines: 6, overflow: TextOverflow.ellipsis),
              ],
              const SizedBox(height: 14),
              Text('更新：从 v${p.version} 到 v${p.latestVersion} 的权限变化',
                  style: TextStyle(
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
              const SizedBox(height: 8),
              if (added.isEmpty)
                const ListTile(
                    leading: Icon(Icons.check_circle_outline),
                    title: Text('无新增网络域名'))
              else
                for (final d in added)
                  ListTile(
                    leading: const Icon(Icons.add_circle_outline,
                        color: Colors.orange),
                    title: Text('新增网络域名 $d',
                        style: const TextStyle(color: Colors.orange)),
                  ),
              if (p.latestDomains.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text('允许访问的网站（只能访问这些域名）',
                    style: TextStyle(
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                for (final d in p.latestDomains.take(8))
                  ListTile(
                      leading: const Icon(Icons.language),
                      title: Text(d),
                      dense: true),
              ],
              const SizedBox(height: 16),
              Row(children: [
                Expanded(
                    child: OutlinedButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消'))),
                const SizedBox(width: 12),
                Expanded(
                    child: FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('更新'))),
              ]),
            ],
          ),
        ),
      ),
    );
    if (ok == true) {
      await PluginRegistry.applyUpdate(p.id);
      if (!mounted) return;
      setState(() {
        _plugins = [
          for (final x in _plugins)
            x.id == p.id
                ? x.copyWith(
                    version: x.latestVersion, domains: x.latestDomains)
                : x
        ];
      });
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${p.name} 已更新到 v${p.latestVersion}')));
    }
  }

  Widget _stat(String label, String value, {bool highlight = false}) {
    final scheme = Theme.of(context).colorScheme;
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: highlight
              ? scheme.primaryContainer.withValues(alpha: 0.55)
              : scheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(16),
          border: highlight
              ? Border.all(color: scheme.primary.withValues(alpha: 0.6))
              : null,
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label,
              style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13)),
          const SizedBox(height: 2),
          Text(value,
              style:
                  const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        ]),
      ),
    );
  }

  Widget _workbench() {
    final enabled = _plugins.where((p) => p.enabled).length;
    final updates = _plugins.where((p) => p.hasUpdate).length;
    final okSubs = _subs.where((s) => s.error.isEmpty).length;
    final groups = <String, List<PluginRecord>>{};
    for (final p in _filtered) {
      groups.putIfAbsent(p.group, () => []).add(p);
    }
    // 懒加载：160 插件订阅时 ListView(children:) 会一次建全部
    // ListTile+Switch，进页卡顿/内存峰值。拍平成行描述后
    // ListView.builder 只建可见行。null=分组头行（值在 headers）。
    final rows = <PluginRecord?>[];
    final headers = <int, MapEntry<String, List<PluginRecord>>>{};
    for (final entry in groups.entries) {
      headers[rows.length] = entry;
      rows.add(null);
      rows.addAll(entry.value);
    }
    Widget header() => Column(children: [
          Row(children: [
            _stat('已启用', '$enabled / ${_plugins.length}'),
            const SizedBox(width: 10),
            _stat('可更新', '$updates 个', highlight: updates > 0),
            const SizedBox(width: 10),
            _stat('订阅源', '$okSubs 正常'),
          ]),
          const SizedBox(height: 14),
          ClearableSearchField(
            decoration: const InputDecoration(
              hintText: '搜索插件名 / 来源订阅…',
              prefixIcon: Icon(Icons.search),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(999))),
            ),
            onChanged: (v) => setState(() => _query = v.trim()),
          ),
          const SizedBox(height: 12),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(children: [
              LiquidChipRow(
                labels: [
                  '全部 ${_plugins.length}',
                  '已启用 $enabled',
                  '已停用 ${_plugins.length - enabled}',
                  '可更新 $updates',
                ],
                selectedIndex:
                    const ['全部', '已启用', '已停用', '可更新'].indexOf(_filter),
                padding: const EdgeInsets.only(right: 8),
                scrollable: false,
                onTap: (i) => setState(() =>
                    _filter = const ['全部', '已启用', '已停用', '可更新'][i]),
              ),
              TextButton(
                onPressed: _batching ? null : () => _batchSetEnabled(true),
                child: const Text('筛选内启用'),
              ),
              TextButton(
                onPressed: _batching ? null : () => _batchSetEnabled(false),
                child: const Text('筛选内停用'),
              ),
              if (_duplicateGroups.isNotEmpty)
                TextButton(
                  onPressed: _batching ? null : _cleanDuplicates,
                  child: Text('清理重复 ${_duplicateGroups.length} 组'),
                ),
              if (updates > 0)
                TextButton(
                  onPressed: () async {
                    final n = await PluginRegistry.applyAllUpdates();
                    if (!mounted) return;
                    setState(() {
                      _plugins = [
                        for (final p in _plugins)
                          p.hasUpdate
                              ? p.copyWith(
                                  version: p.latestVersion,
                                  domains: p.latestDomains)
                              : p
                      ];
                    });
                    ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('已更新 $n 个插件')));
                  },
                  child: const Text('全部更新'),
                ),
            ]),
          ),
          const SizedBox(height: 8),
          if (_plugins.isEmpty && !_checking)
            const Padding(
              padding: EdgeInsets.only(top: 60),
              child: Center(child: Text('暂无插件，导入订阅后点右上刷新检查')),
            ),
        ]);
    return ListView.builder(
      padding: centeredPadding(context, top: 12),
      itemCount: rows.length + 2,
      itemBuilder: (ctx, i) {
        if (i == 0) return header();
        if (i == rows.length + 1) {
          return Padding(
            padding: const EdgeInsets.only(top: 20, bottom: 20),
            child: Text('插件在独立沙箱里运行；更新后清代码缓存，下次打开即用新版。',
                style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          );
        }
        final r = i - 1;
        final entry = headers[r];
        if (entry != null) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
            child: Row(children: [
              Text(entry.key,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.bold)),
              const SizedBox(width: 8),
              Text(
                  '${entry.value.where((p) => p.enabled).length} 启用 / ${entry.value.length}',
                  style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
              if (entry.value.any((p) => p.hasUpdate)) ...[
                const SizedBox(width: 8),
                Chip(
                    label: Text(
                        '${entry.value.where((p) => p.hasUpdate).length} 更新'),
                    visualDensity: VisualDensity.compact),
              ],
            ]),
          );
        }
        final p = rows[r]!;
        return ListTile(
          leading: Icon(Icons.circle,
              size: 10, color: p.enabled ? Colors.green : Colors.grey),
          title: Row(children: [
            Flexible(child: Text(p.name, overflow: TextOverflow.ellipsis)),
            if (p.version.isNotEmpty) ...[
              const SizedBox(width: 6),
              Text('v${p.version}',
                  style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
            if (p.hasUpdate) ...[
              const SizedBox(width: 6),
              Chip(
                  label: Text('→ ${p.latestVersion}'),
                  visualDensity: VisualDensity.compact),
            ],
            if (p.adult) ...[
              const SizedBox(width: 6),
              const Chip(
                  label: Text('18+'), visualDensity: VisualDensity.compact),
            ],
          ]),
          subtitle: Text(p.sourceName),
          onTap: () => _openPlugin(p),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            IconButton(
              icon: const Icon(Icons.article_outlined, size: 20),
              tooltip: 'JS 日志',
              visualDensity: VisualDensity.compact,
              onPressed: () => _showLog(p),
            ),
            if (p.hasUpdate)
              FilledButton.tonal(
                  onPressed: () => _showUpdate(p), child: const Text('更新')),
            Switch(
              value: p.enabled,
              onChanged: (v) async {
                await PluginRegistry.setEnabled(p.id, v);
                if (!mounted) return;
                setState(() {
                  _plugins = [
                    for (final x in _plugins)
                      x.id == p.id ? x.copyWith(enabled: v) : x
                  ];
                });
              },
            ),
          ]),
        );
      },
    );
  }

  Widget _subscriptions() {
    final withUpdate = _subs
        .where((s) => _plugins
            .any((p) => p.sourceOrigin == s.origin && p.hasUpdate))
        .length;
    final failed = _subs.where((s) => s.error.isNotEmpty).length;
    return ListView(
      padding: centeredPadding(context, top: 12),
      children: [
        ListTile(
          leading: const Icon(Icons.autorenew),
          title: const Text('自动更新订阅源'),
          subtitle: const Text('启动或回到前台时每 6 小时静默刷新一次'),
          trailing: Switch(
            value: _auto,
            onChanged: (v) async {
              await PluginRegistry.setAutoUpdate(v);
              if (mounted) setState(() => _auto = v);
            },
          ),
        ),
        const SizedBox(height: 8),
        Row(children: [
          Chip(label: Text('全部 ${_subs.length}')),
          const SizedBox(width: 8),
          Chip(label: Text('有更新 $withUpdate')),
          const SizedBox(width: 8),
          Chip(label: Text('失败 $failed')),
          const Spacer(),
          TextButton(onPressed: _checking ? null : _check, child: const Text('刷新全部')),
        ]),
        const SizedBox(height: 8),
        for (final s in _subs)
          ListTile(
            leading: Icon(Icons.circle,
                size: 10,
                color: s.error.isEmpty ? Colors.green : Colors.red),
            title: Text(s.name),
            subtitle: Text(s.error.isNotEmpty
                ? '拉取失败：${s.error}'
                : '共 ${s.total} 个插件 · 已装 ${s.installed} · 未装 ${s.total - s.installed}\n${s.origin}'),
            isThreeLine: s.error.isEmpty,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('插件'),
        actions: [
          IconButton(
            icon: _checking
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
            tooltip: '检查更新',
            onPressed: _checking ? null : _check,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: LiquidSegmented<int>(
                  values: const [0, 1],
                  labels: ['频道工作台', '订阅 (${_subs.length})'],
                  selected: _tab,
                  onChanged: (v) => setState(() => _tab = v),
                ),
              ),
              Expanded(child: _tab == 0 ? _workbench() : _subscriptions()),
            ]),
    );
  }
}
