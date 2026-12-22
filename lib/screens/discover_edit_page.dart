import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/discover_layout.dart';
import '../services/icon_library.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/clearable_search_field.dart';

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
                  title: const Text('订阅源栏目'),
                  subtitle: const Text('只列普通订阅源站点，选分类或站点首页最新'),
                  onTap: () =>
                      Navigator.pop(ctx, const _AddChoice.siteCategory()),
                ),
                ListTile(
                  leading: const Icon(Icons.extension_outlined),
                  title: const Text('Rex 模块栏目'),
                  subtitle: const Text('只列 Rex 模块，选分类或首页最新'),
                  onTap: () =>
                      Navigator.pop(ctx, const _AddChoice.rexModule()),
                ),
                ListTile(
                  leading: const Icon(Icons.widgets_outlined),
                  title: const Text('插件栏目'),
                  subtitle:
                      const Text('只列 HG / WeBox / iDuanju 插件，选分类或首页最新'),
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

  /// 按分区直接平铺该类站点（跨全部订阅展开后过滤），
  /// 不再先列订阅：订阅源=普通站点，Rex=type8，插件=type5/6/7。
  Future<void> _addSiteSection({Set<int>? filterTypes}) async {
    final picked = await Navigator.push<(Subscription, Site)>(
      context,
      MaterialPageRoute(
          builder: (_) => _PickTypedSitePage(filterTypes: filterTypes)),
    );
    if (picked == null || !mounted) return;
    final (sub, site) = picked;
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

/// 按分区选站点：跨全部订阅展开，只显示该类站点。
/// filterTypes=null 为订阅源分区（普通站点，排除 Rex/插件/Emby）。
class _PickTypedSitePage extends StatefulWidget {
  final Set<int>? filterTypes;
  const _PickTypedSitePage({this.filterTypes});
  @override
  State<_PickTypedSitePage> createState() => _PickTypedSitePageState();
}

class _PickTypedSitePageState extends State<_PickTypedSitePage> {
  final List<(Subscription, Site)> _items = [];
  bool _loading = true;
  int _done = 0, _total = 0;
  String _query = '';

  bool get _isRex => widget.filterTypes?.contains(8) ?? false;
  bool get _isPlugin => widget.filterTypes?.contains(5) ?? false;
  String get _title => _isRex ? '选 Rex 模块' : _isPlugin ? '选插件' : '选订阅源';
  String get _emptyHint => _isRex
      ? '还没有 Rex 模块\n去点播源添加 Rex 明文模块链接，或含 Rex 模块的订阅'
      : _isPlugin
          ? '还没有插件\n去点播源添加 HG / WeBox / iDuanju 插件订阅或单插件链接'
          : '还没有订阅源站点\n先去点播源页添加订阅，再回来加首页分区';

  bool _match(Site s) {
    final t = widget.filterTypes;
    if (t != null) return t.contains(s.type);
    return !const [5, 6, 7, 8, 9].contains(s.type);
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final subs = (await Store.loadSubscriptions())
        .where((e) => e.enabled)
        .toList();
    if (!mounted) return;
    setState(() => _total = subs.length);
    // 缓存先上屏，再并发拉缺失的订阅（只拉站点列表，不执行插件）
    final missing = <Subscription>[];
    for (final sub in subs) {
      final cached = await TvBox.cachedSites(sub.url);
      if (cached != null && cached.isNotEmpty) {
        _items.addAll(
            cached.where(_match).map((site) => (sub, site)));
        _done++;
      } else {
        missing.add(sub);
      }
    }
    if (mounted) setState(() {});
    var i = 0;
    Future<void> worker() async {
      while (i < missing.length) {
        final sub = missing[i++];
        try {
          final sites = await TvBox.fetchSites(sub.url)
              .timeout(const Duration(seconds: 15));
          _items.addAll(sites.where(_match).map((site) => (sub, site)));
        } catch (_) {}
        _done++;
        if (mounted) setState(() {});
      }
    }

    await Future.wait([for (var k = 0; k < 4; k++) worker()]);
    if (mounted) setState(() => _loading = false);
  }

  static String _typeLabel(Site s) => switch (s.type) {
        0 || 1 || 4 => 'CMS 站点',
        3 => '爬虫站',
        5 => 'HG 插件',
        6 => 'WeBox 源',
        7 => 'iDuanju 插件',
        8 => 'Rex 模块',
        10 => 'AList',
        11 => 'RSS',
        12 => '本地源库',
        13 => 'HTML 源',
        _ => '类型 ${s.type}',
      };

  @override
  Widget build(BuildContext context) {
    final list = _items
        .where((e) =>
            e.$2.name.toLowerCase().contains(_query.toLowerCase()) ||
            e.$1.name.toLowerCase().contains(_query.toLowerCase()))
        .toList();
    return Scaffold(
      appBar: AppBar(title: Text(_title)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: ClearableSearchField(
              decoration: InputDecoration(
                hintText: '搜索${_title.substring(1)}（共 ${_items.length} 个）',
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
          if (_loading)
            LinearProgressIndicator(
                value: _total == 0 ? null : _done / _total),
          Expanded(
            child: list.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                          _loading ? '正在展开订阅…' : _emptyHint,
                          textAlign: TextAlign.center),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.only(bottom: 32),
                    itemCount: list.length,
                    itemBuilder: (ctx, i) {
                      final (sub, site) = list[i];
                      return ListTile(
                        leading: Icon(_isRex
                            ? Icons.extension_outlined
                            : _isPlugin
                                ? Icons.widgets_outlined
                                : Icons.dns_outlined),
                        title: Text(site.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text('${_typeLabel(site)} · ${sub.name}',
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => Navigator.pop(context, (sub, site)),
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
          ? await spider.home().timeout(const Duration(seconds: 15))
          : await TvBox.home(widget.site)
              .timeout(const Duration(seconds: 15));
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
            leading: EmbyServerIcon(server: server),
            title: Text(server.name,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: server.remark.isEmpty
                ? null
                : Text(server.remark,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () => Navigator.pop(context, server),
          );
        },
      ),
    );
  }
}
