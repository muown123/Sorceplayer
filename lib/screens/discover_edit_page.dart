import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/discover_layout.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import '../widgets/confirm_delete.dart';

/// 添加分区弹层的选择：本地数据源，或站点/Emby 栏目入口。
enum _AddKind { local, siteCategory, rexModule, plugin, embyLibrary }

class _AddChoice {
  final _AddKind kind;

  /// kind == local 时的本地数据源，其余为 null。
  final DiscoverSource? localSource;

  const _AddChoice.local(DiscoverSource source)
      : kind = _AddKind.local,
        localSource = source;
  const _AddChoice.siteCategory()
      : kind = _AddKind.siteCategory,
        localSource = null;
  const _AddChoice.rexModule()
      : kind = _AddKind.rexModule,
        localSource = null;
  const _AddChoice.plugin()
      : kind = _AddKind.plugin,
        localSource = null;
  const _AddChoice.embyLibrary()
      : kind = _AddKind.embyLibrary,
        localSource = null;
}

/// 自定义首页分区编辑（仿 Rex 首页编排编辑模式）：
/// 拖动排序 / 显隐 / 改标题 / 换样式 / 增删分区 / 恢复默认，
/// 每步改动即存，返回首页后按新编排渲染。
/// 添加分区可加本地区块（继续观看/收藏/待看/最近历史/媒体入口）、
/// 源分类/首页栏目、Rex 模块栏目、插件栏目与 Emby 库：
/// 前三类站点栏目从已有订阅展开站点再选分类（可选首页），
/// Emby 库先选服务器再选媒体库（可选最新）。
class DiscoverEditPage extends StatefulWidget {
  const DiscoverEditPage({super.key});

  @override
  State<DiscoverEditPage> createState() => _DiscoverEditPageState();
}

class _DiscoverEditPageState extends State<DiscoverEditPage> {
  List<DiscoverSection> _sections = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    DiscoverLayout.load().then((list) {
      if (mounted) {
        setState(() {
          _sections = list;
          _loading = false;
        });
      }
    });
  }

  void _persist() => DiscoverLayout.save(_sections);

  IconData _sourceIcon(DiscoverSource s) => switch (s) {
        DiscoverSource.continueWatching => Icons.play_circle_outline,
        DiscoverSource.favorites => Icons.favorite_border,
        DiscoverSource.watchlist => Icons.bookmark_border,
        DiscoverSource.recentHistory => Icons.history,
        DiscoverSource.mediaEntries => Icons.apps,
        DiscoverSource.siteCategory => Icons.dns_outlined,
        DiscoverSource.embyLibrary => Icons.video_library_outlined,
      };

  Future<void> _rename(DiscoverSection sec) async {
    final controller = TextEditingController(text: sec.title);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('分区标题'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 20,
          decoration: InputDecoration(
            hintText: switch (sec.source) {
              DiscoverSource.siteCategory => '留空用站点名',
              DiscoverSource.embyLibrary => '留空用「服务器 · 库名/最新」',
              _ => '留空用「${sec.source.label}」',
            },
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: const Text('保存')),
        ],
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      _sections = [
        for (final s in _sections)
          if (s.id == sec.id) s.copyWith(title: result.trim()) else s,
      ];
    });
    _persist();
  }

  Future<void> _changeStyle(DiscoverSection sec) async {
    final picked = await showDialog<DiscoverStyle>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('「${sec.displayTitle}」样式'),
        contentPadding: const EdgeInsets.symmetric(vertical: 8),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final style in DiscoverStyle.values)
              ListTile(
                leading: Icon(
                  style == sec.style
                      ? Icons.check_circle
                      : Icons.circle_outlined,
                  color: style == sec.style
                      ? Theme.of(ctx).colorScheme.primary
                      : null,
                ),
                title: Text(style.label),
                subtitle: Text(style.hint),
                onTap: () => Navigator.pop(ctx, style),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _sections = [
        for (final s in _sections)
          if (s.id == sec.id) s.copyWith(style: picked) else s,
      ];
    });
    _persist();
  }

  Future<void> _delete(DiscoverSection sec) async {
    final ok = await confirmDelete(
      context,
      title: '删除分区',
      content: '删除首页分区「${sec.displayTitle}」？数据本身（收藏/历史等）不受影响，之后可重新添加。',
    );
    if (!ok || !mounted) return;
    setState(() => _sections.removeWhere((s) => s.id == sec.id));
    _persist();
  }

  Future<void> _reset() async {
    final ok = await confirmDelete(
      context,
      title: '恢复默认编排',
      content: '首页分区恢复为默认（媒体入口 / 继续观看 / 我的收藏 / 待看），当前编排和站点/Emby 分区会被清掉。',
      confirmLabel: '恢复默认',
    );
    if (!ok || !mounted) return;
    final list = await DiscoverLayout.reset();
    if (mounted) setState(() => _sections = list);
  }

  Future<void> _addSection() async {
    final picked = await showModalBottomSheet<_AddChoice>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        Widget groupHeader(String text) => Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  text,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            );
        Widget localTile(DiscoverSource source) {
          // 本地数据源只允许一份（重复没意义）；站点/Emby 分区可加多份。
          final exists = _sections.any((sec) => sec.source == source);
          return ListTile(
            leading: Icon(_sourceIcon(source)),
            title: Text(source.label),
            subtitle: Text(exists ? '已在首页' : source.hint),
            trailing: exists ? const Icon(Icons.check) : null,
            enabled: !exists,
            onTap: () => Navigator.pop(ctx, _AddChoice.local(source)),
          );
        }

        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text('添加分区',
                        style: TextStyle(
                            fontSize: 17, fontWeight: FontWeight.w600)),
                  ),
                ),
                groupHeader('本地'),
                localTile(DiscoverSource.continueWatching),
                localTile(DiscoverSource.favorites),
                localTile(DiscoverSource.watchlist),
                localTile(DiscoverSource.recentHistory),
                localTile(DiscoverSource.mediaEntries),
                groupHeader('源与插件'),
                ListTile(
                  leading: const Icon(Icons.dns_outlined),
                  title: const Text('源分类 / 首页栏目'),
                  subtitle: const Text('从已有订阅里选一个站点，再选分类或站点首页最新'),
                  onTap: () =>
                      Navigator.pop(ctx, const _AddChoice.siteCategory()),
                ),
                ListTile(
                  leading: const Icon(Icons.extension_outlined),
                  title: const Text('Rex 模块栏目'),
                  subtitle: const Text('从已有订阅里选一个 Rex 模块，再选分类或首页最新'),
                  onTap: () =>
                      Navigator.pop(ctx, const _AddChoice.rexModule()),
                ),
                ListTile(
                  leading: const Icon(Icons.widgets_outlined),
                  title: const Text('插件栏目'),
                  subtitle:
                      const Text('从已有订阅里选一个 HG / WeBox / iDuanju 插件，再选分类'),
                  onTap: () => Navigator.pop(ctx, const _AddChoice.plugin()),
                ),
                groupHeader('Emby'),
                ListTile(
                  leading: Icon(_sourceIcon(DiscoverSource.embyLibrary)),
                  title: Text(DiscoverSource.embyLibrary.label),
                  subtitle: Text(DiscoverSource.embyLibrary.hint),
                  onTap: () =>
                      Navigator.pop(ctx, const _AddChoice.embyLibrary()),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
    if (picked == null || !mounted) return;
    switch (picked.kind) {
      case _AddKind.local:
        setState(
            () => _sections.add(DiscoverSection.local(picked.localSource!)));
        _persist();
      case _AddKind.siteCategory:
        await _addSiteSection();
      case _AddKind.rexModule:
        await _addSiteSection(filterTypes: const {8});
      case _AddKind.plugin:
        await _addSiteSection(filterTypes: const {5, 6, 7});
      case _AddKind.embyLibrary:
        await _addEmbySection();
    }
  }

  /// 选订阅 -> 展开站点 -> 选分类（或站点首页）-> 落分区。
  /// [filterTypes] 非空时站点列表只显示这些 type（Rex=8，插件=5/6/7）。
  /// 任一步取消/失败都不加分区、不白屏，错误给明确提示。
  Future<void> _addSiteSection({Set<int>? filterTypes}) async {
    final sub = await Navigator.push<Subscription>(
      context,
      MaterialPageRoute(builder: (_) => const _PickSubscriptionPage()),
    );
    if (sub == null || !mounted) return;
    final site = await Navigator.push<Site>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            _PickSitePage(subscription: sub, filterTypes: filterTypes),
      ),
    );
    if (site == null || !mounted) return;
    final cat = await Navigator.push<(String, String)>(
      context,
      MaterialPageRoute(builder: (_) => _PickCategoryPage(site: site)),
    );
    if (cat == null || !mounted) return;
    final sec = DiscoverSection.siteCategory(
      site: site,
      subUrl: sub.url,
      subName: sub.name,
      categoryId: cat.$1,
      categoryName: cat.$2,
    );
    setState(() => _sections.add(sec));
    _persist();
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已添加分区「${sec.displayTitle}」，返回首页查看')));
  }

  /// 选 Emby/Jellyfin 服务器 -> 选媒体库（或最新）-> 落分区。
  /// 没有服务器时提示先去资源库添加，不加分区。
  Future<void> _addEmbySection() async {
    final servers = await Store.loadEmbyServers();
    if (!mounted) return;
    if (servers.isEmpty) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('还没有 Emby 服务器'),
          content: const Text(
              '先去「资源库」添加 Emby/Jellyfin 服务器，再回来把它的媒体库或最新加到首页。'),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('知道了'),
            ),
          ],
        ),
      );
      return;
    }
    final server = await Navigator.push<EmbyServer>(
      context,
      MaterialPageRoute(
          builder: (_) => _PickEmbyServerPage(servers: servers)),
    );
    if (server == null || !mounted) return;
    // 用 type 9 站点复用选分类页：分类即媒体库，空 id 即最新。
    final site = Site(
      key: server.server,
      name: server.name,
      type: 9,
      api: server.server,
    );
    final cat = await Navigator.push<(String, String)>(
      context,
      MaterialPageRoute(builder: (_) => _PickCategoryPage(site: site)),
    );
    if (cat == null || !mounted) return;
    final sec = DiscoverSection.embyLibrary(
      server: server,
      categoryId: cat.$1,
      categoryName: cat.$2,
    );
    setState(() => _sections.add(sec));
    _persist();
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已添加分区「${sec.displayTitle}」，返回首页查看')));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('自定义首页'),
        actions: [
          IconButton(
            tooltip: '恢复默认编排',
            icon: const Icon(Icons.restart_alt),
            onPressed: _loading ? null : _reset,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _loading ? null : _addSection,
        icon: const Icon(Icons.add),
        label: const Text('添加分区'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _sections.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text(
                      '首页现在是空的\n点右下角「添加分区」加回来，或右上角恢复默认',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant),
                    ),
                  ),
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '拖动左侧把手排序；眼睛控制显隐；菜单里改标题/换样式/删除。改动即时保存。',
                          style: TextStyle(
                              fontSize: 12.5,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant),
                        ),
                      ),
                    ),
                    Expanded(
                      child: ReorderableListView.builder(
                        buildDefaultDragHandles: false,
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                        itemCount: _sections.length,
                        onReorder: (oldIndex, newIndex) {
                          setState(() {
                            if (newIndex > oldIndex) newIndex--;
                            final item = _sections.removeAt(oldIndex);
                            _sections.insert(newIndex, item);
                          });
                          _persist();
                        },
                        itemBuilder: (ctx, i) {
                          final sec = _sections[i];
                          final dim = Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant;
                          return Card(
                            key: ValueKey(sec.id),
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            child: ListTile(
                              leading: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ReorderableDragStartListener(
                                    index: i,
                                    child: const Padding(
                                      padding:
                                          EdgeInsets.symmetric(horizontal: 2),
                                      child: Icon(Icons.drag_handle),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(_sourceIcon(sec.source),
                                      color: sec.visible ? null : dim),
                                ],
                              ),
                              title: Text(
                                sec.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  color: sec.visible ? null : dim,
                                ),
                              ),
                              subtitle: Text(
                                '${sec.sourceDetail} · ${sec.style.label}'
                                '${sec.visible ? '' : ' · 已隐藏'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: sec.visible ? '隐藏分区' : '显示分区',
                                    icon: Icon(sec.visible
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined),
                                    onPressed: () {
                                      setState(() {
                                        _sections[i] = sec.copyWith(
                                            visible: !sec.visible);
                                      });
                                      _persist();
                                    },
                                  ),
                                  PopupMenuButton<String>(
                                    tooltip: '分区操作',
                                    onSelected: (v) {
                                      switch (v) {
                                        case 'rename':
                                          _rename(sec);
                                        case 'style':
                                          _changeStyle(sec);
                                        case 'delete':
                                          _delete(sec);
                                      }
                                    },
                                    itemBuilder: (_) => const [
                                      PopupMenuItem(
                                          value: 'rename',
                                          child: Text('改标题')),
                                      PopupMenuItem(
                                          value: 'style',
                                          child: Text('换样式')),
                                      PopupMenuItem(
                                          value: 'delete',
                                          child: Text('删除分区')),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}

/// 选订阅（点播源订阅列表，禁用的灰显不可选）。
class _PickSubscriptionPage extends StatefulWidget {
  const _PickSubscriptionPage();

  @override
  State<_PickSubscriptionPage> createState() => _PickSubscriptionPageState();
}

class _PickSubscriptionPageState extends State<_PickSubscriptionPage> {
  List<Subscription> _subs = [];
  bool _loading = true;
  String _query = '';

  @override
  void initState() {
    super.initState();
    Store.loadSubscriptions().then((list) {
      if (mounted) {
        setState(() {
          _subs = list;
          _loading = false;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final list = _subs
        .where((s) => s.name.toLowerCase().contains(_query.toLowerCase()))
        .toList();
    return Scaffold(
      appBar: AppBar(title: const Text('选订阅')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _subs.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: Text('还没有点播订阅\n先去点播源页添加订阅，再回来加首页分区',
                        textAlign: TextAlign.center),
                  ),
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: TextField(
                        decoration: InputDecoration(
                          hintText: '搜索订阅',
                          prefixIcon: const Icon(Icons.search),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(28),
                            borderSide: BorderSide.none,
                          ),
                          filled: true,
                        ),
                        onChanged: (v) => setState(() => _query = v.trim()),
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.only(bottom: 32),
                        itemCount: list.length,
                        itemBuilder: (ctx, i) {
                          final sub = list[i];
                          return ListTile(
                            leading: const Icon(Icons.rss_feed),
                            title: Text(sub.name,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                              sub.enabled ? sub.url : '已禁用 · ${sub.url}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            enabled: sub.enabled,
                            onTap: () => Navigator.pop(context, sub),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}

/// 展开订阅选站点（站点可能很多，带搜索）。
/// [filterTypes] 非空时只显示这些 type 的站点
/// （Rex 模块栏目传 {8}，插件栏目传 {5, 6, 7}），无符合站点时给提示。
class _PickSitePage extends StatefulWidget {
  final Subscription subscription;
  final Set<int>? filterTypes;
  const _PickSitePage({required this.subscription, this.filterTypes});

  @override
  State<_PickSitePage> createState() => _PickSitePageState();
}

class _PickSitePageState extends State<_PickSitePage> {
  List<Site> _sites = [];
  bool _loading = true;
  String? _error;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 先用磁盘缓存秒显（有的话），再拉最新覆盖。
      final cached = await TvBox.cachedSites(widget.subscription.url);
      if (cached != null && cached.isNotEmpty && mounted) {
        setState(() {
          _sites = cached;
          _loading = false;
        });
      }
      final sites = await TvBox.fetchSites(widget.subscription.url)
          .timeout(const Duration(seconds: 30));
      if (mounted) {
        setState(() {
          _sites = sites;
          _loading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        // 已有缓存站点可继续选，拉新失败不挡路。
        if (_sites.isEmpty) _error = '$e';
      });
    }
  }

  static String _typeLabel(Site s) => switch (s.type) {
        0 || 1 || 4 => 'CMS 站点',
        3 => '爬虫站',
        5 => 'HG 插件',
        6 => 'WeBox 源',
        7 => 'iDuanju 插件',
        8 => 'Rex 模块',
        9 => 'Emby/Jellyfin',
        10 => 'AList',
        11 => 'RSS',
        12 => '本地源库',
        13 => 'HTML 源',
        _ => '类型 ${s.type}',
      };

  /// 按 filterTypes 过滤后的站点（未过滤时即全部）。
  List<Site> get _filteredSites {
    final types = widget.filterTypes;
    if (types == null) return _sites;
    return _sites.where((site) => types.contains(site.type)).toList();
  }

  /// 过滤后为空时的提示文案（按入口区分 Rex/插件/通用）。
  String get _emptyFilterHint {
    final types = widget.filterTypes;
    if (types != null && types.length == 1 && types.contains(8)) {
      return '这个订阅里没有 Rex 模块\n换一个含 Rex 模块的订阅再试';
    }
    if (types != null && types.contains(5)) {
      return '这个订阅里没有插件（HG / WeBox / iDuanju）\n换一个含插件的订阅再试';
    }
    return '这个订阅里没有符合类型的站点\n换一个订阅再试';
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredSites;
    final list = filtered
        .where((s) => s.name.toLowerCase().contains(_query.toLowerCase()))
        .toList();
    return Scaffold(
      appBar: AppBar(title: Text(widget.subscription.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('展开订阅失败\n$_error',
                            textAlign: TextAlign.center),
                        const SizedBox(height: 16),
                        FilledButton.tonal(
                            onPressed: _load, child: const Text('重试')),
                      ],
                    ),
                  ),
                )
              : _sites.isEmpty
                  ? const Center(child: Text('这个订阅里没有站点'))
                  : filtered.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(32),
                            child: Text(_emptyFilterHint,
                                textAlign: TextAlign.center),
                          ),
                        )
                      : Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                          child: TextField(
                            decoration: InputDecoration(
                              hintText: '搜索站点（共 ${filtered.length} 个）',
                              prefixIcon: const Icon(Icons.search),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(28),
                                borderSide: BorderSide.none,
                              ),
                              filled: true,
                            ),
                            onChanged: (v) =>
                                setState(() => _query = v.trim()),
                          ),
                        ),
                        Expanded(
                          child: list.isEmpty
                              ? const Center(child: Text('没有搜到站点'))
                              : ListView.builder(
                                  padding:
                                      const EdgeInsets.only(bottom: 32),
                                  itemCount: list.length,
                                  itemBuilder: (ctx, i) {
                                    final site = list[i];
                                    return ListTile(
                                      leading:
                                          const Icon(Icons.dns_outlined),
                                      title: Text(site.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis),
                                      subtitle: Text(_typeLabel(site)),
                                      onTap: () =>
                                          Navigator.pop(context, site),
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
    );
  }
}

/// 选分类：站点首页（最新）或某个分类。
/// Emby 服务器（type 9）复用本页：分类即媒体库，空 id 即最新。
/// 拉分类失败仍可添加「站点首页/最新」分区（首页拉不到会自动隐藏）。
class _PickCategoryPage extends StatefulWidget {
  final Site site;
  const _PickCategoryPage({required this.site});

  @override
  State<_PickCategoryPage> createState() => _PickCategoryPageState();
}

class _PickCategoryPageState extends State<_PickCategoryPage> {
  List<Category> _cats = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final spider = await spiderForAsync(widget.site);
      final (cats, _) = spider != null
          ? await spider.home().timeout(const Duration(seconds: 25))
          : await TvBox.home(widget.site)
              .timeout(const Duration(seconds: 25));
      if (mounted) {
        setState(() {
          _cats = cats;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isEmby = widget.site.type == 9;
    return Scaffold(
      appBar: AppBar(title: Text(widget.site.name)),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          ListTile(
            leading: Icon(
                isEmby ? Icons.new_releases_outlined : Icons.home_outlined),
            title: Text(isEmby ? '最新' : '站点首页（最新）'),
            subtitle: Text(
                isEmby ? '分区展示该服务器最新入库' : '分区展示该站首页最新列表'),
            onTap: () => Navigator.pop(context, ('', '')),
          ),
          const Divider(height: 1),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                isEmby
                    ? '媒体库拉取失败：$_error\n仍可添加上面的「最新」分区；'
                        '首页拉不到数据时该分区会自动隐藏，不会白屏。'
                    : '分类拉取失败：$_error\n仍可添加上面的「站点首页」分区；'
                        '首页拉不到数据时该分区会自动隐藏，不会白屏。',
                style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            )
          else if (_cats.isEmpty)
            Padding(
              padding: const EdgeInsets.all(20),
              child: Text(isEmby ? '该服务器没有媒体库，只能用最新' : '该站没有分类，只能用站点首页'),
            )
          else
            for (final cat in _cats)
              ListTile(
                leading: Icon(isEmby
                    ? Icons.video_library_outlined
                    : Icons.category_outlined),
                title: Text(cat.name),
                onTap: () => Navigator.pop(context, (cat.id, cat.name)),
              ),
        ],
      ),
    );
  }
}

/// 选 Emby/Jellyfin 服务器（资源库里已添加的）。
class _PickEmbyServerPage extends StatelessWidget {
  final List<EmbyServer> servers;
  const _PickEmbyServerPage({required this.servers});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('选 Emby 服务器')),
      body: ListView.builder(
        padding: const EdgeInsets.only(bottom: 32),
        itemCount: servers.length,
        itemBuilder: (ctx, i) {
          final server = servers[i];
          return ListTile(
            leading: const Icon(Icons.video_library_outlined),
            title: Text(server.name,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              server.remark.isEmpty
                  ? server.server
                  : '${server.remark} · ${server.server}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () => Navigator.pop(context, server),
          );
        },
      ),
    );
  }
}
