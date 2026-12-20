import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/poster_badge.dart';
import '../services/site_cache.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/responsive.dart';
import 'detail_page.dart';

/// 聚合搜索：跨已启用订阅的站点搜片名，结果按站点分组陆续出。
///
/// - 搜索框下常驻搜索记录（点记录直接搜，单条/清空都二次确认）。
/// - 点搜索框外任意处收起键盘，滑动结果列表也收。
/// - 搜索范围可自定义：默认全部源，也可只勾选某些源
///   （选择落盘保存，见 Store.loadSearchScope）。
/// - 未输入时搜索框随机占位一个热门词条，直接点搜索就搜它。
///
/// 并发策略：CMS 站点走 HTTP 可并发；爬虫源（drpy/py/HG/iDuanju/WeBox）
/// 共用 JS 重放桥 / py 单实例，串行跑，避免互相打架。
/// 每站 15 秒超时，失败/无结果不打扰，只在顶部计数里体现；可随时取消。
class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

/// 一个可搜索站点（订阅名 + 站点 + 范围选择用的稳定键）。
class _Target {
  final String subName;
  final Site site;
  final String key; // Store.sitePrefKey(订阅链接, 站点)
  const _Target(this.subName, this.site, this.key);
}

class _SiteResult {
  final String subName;
  final Site site;
  final List<Vod> vods;
  const _SiteResult(this.subName, this.site, this.vods);
}

class _SearchPageState extends State<SearchPage> {
  /// 热门词条占位池：未输入时随机挑一个放搜索框里，
  /// 直接点搜索（或键盘搜索键）就搜这个词。
  static const _hotWords = [
    '复仇者联盟5',
    '哪吒之魔童闹海',
    '流浪地球3',
    '唐探1900',
    '封神第二部',
    '射雕英雄传',
    '蛟龙行动',
    '熊出没',
    '误杀3',
    '小小的我',
    '好东西',
    '破地狱',
    '毒液3',
    '海洋奇缘2',
    '角斗士2',
    '死侍与金刚狼',
    '异形夺命舰',
    '抓娃娃',
    '默杀',
    '云边有个小卖部',
  ];
  final _ctl = TextEditingController();
  String _hotWord = _hotWords[Random().nextInt(_hotWords.length)];

  void _rollHotWord() {
    // 换一个不同的随机热门词（清空输入时刷新占位）。
    var next = _hotWord;
    while (next == _hotWord) {
      next = _hotWords[Random().nextInt(_hotWords.length)];
    }
    _hotWord = next;
  }
  List<String> _history = [];
  List<_SiteResult> _results = [];
  bool _searching = false;
  int _total = 0;
  int _done = 0;
  int _failed = 0;
  int _runId = 0; // 取消/新搜索时递增，旧任务结果直接丢弃
  String _keyword = '';

  // 搜索范围：_scopeCustom=false 全部源；true 只搜 _scopeSites 勾选的。
  bool _scopeCustom = false;
  Set<String> _scopeSites = {};
  List<_Target>? _targetsCache; // 全部可搜索站点（选择器/搜索共用）

  bool _clearingSearch = false;

  /// 一键删除词条：取消在途搜索，词条、进度和底下搜索内容一起清空，
  /// 回到搜索记录/热门占位。手动把框里文字删空也走这里，
  /// 不再出现框已空、底下还挂着上次结果的情况。
  void _clearSearch() {
    if (_clearingSearch) return;
    _clearingSearch = true;
    _runId++; // 在途搜索结果全部作废，迟到不回填
    if (_ctl.text.isNotEmpty) _ctl.clear();
    if (mounted) {
      setState(() {
        _keyword = '';
        _results = [];
        _searching = false;
        _total = 0;
        _done = 0;
        _failed = 0;
        _rollHotWord();
      });
    }
    _clearingSearch = false;
  }

  @override
  void initState() {
    super.initState();
    var wasEmpty = true;
    _ctl.addListener(() {
      // 只在空/非空翻转时重绘（清空按钮显隐），
      // 每敲一个字整页重绘结果网格又卡又费内存。
      final empty = _ctl.text.isEmpty;
      if (empty == wasEmpty) return;
      wasEmpty = empty;
      if (!mounted) return;
      if (empty &&
          (_keyword.isNotEmpty || _results.isNotEmpty || _searching)) {
        // 手动删空词条 = 一键删除：底下搜索内容同步清空。
        _clearSearch();
      } else {
        setState(() {});
      }
    });
    // 本地数据读失败不许拖崩搜索页：兜底空记录/全部源。
    Store.loadSearchHistory().then((h) {
      if (mounted) setState(() => _history = h);
    }).catchError((_) {});
    Store.loadSearchScope().then((s) {
      if (mounted) {
        setState(() {
          _scopeCustom = s.custom;
          _scopeSites = s.sites;
        });
      }
    }).catchError((_) {});
  }

  @override
  void dispose() {
    _runId++;
    _ctl.dispose();
    super.dispose();
  }

  void _dismissKeyboard() => FocusScope.of(context).unfocus();

  /// 全部已启用订阅里可搜索、未禁用的站点（并发拉订阅，失败跳过）。
  Future<List<_Target>> _loadTargets({bool refresh = false}) async {
    if (!refresh && _targetsCache != null) return _targetsCache!;
    // 订阅/偏好本地数据损坏时 loadSubscriptions 会抛，
    // 不能让它冒泡成未捕获异步异常闪退，兜底空列表。
    List<Subscription> subs;
    Map<String, ({bool pinned, bool enabled, String name, String remark, String group})>
        prefs;
    try {
      subs =
          (await Store.loadSubscriptions()).where((s) => s.enabled).toList();
      prefs = await Store.loadSitePrefs();
    } catch (_) {
      return _targetsCache ?? const [];
    }
    final perSub = await Future.wait(subs.map((sub) async {
      try {
        final sites = await TvBox.fetchSites(sub.url)
            .timeout(const Duration(seconds: 20));
        return [
          for (final site in sites)
            if (site.searchable &&
                (prefs[Store.sitePrefKey(sub.url, site)]?.enabled ?? true))
              _Target(sub.name, site, Store.sitePrefKey(sub.url, site)),
        ];
      } catch (_) {
        return <_Target>[]; // 订阅拉取失败跳过，不阻断其他订阅
      }
    }));
    final targets = [for (final list in perSub) ...list];
    _targetsCache = targets;
    return targets;
  }

  Future<void> _saveScope(bool custom, Set<String> sites) async {
    if (mounted) {
      setState(() {
        _scopeCustom = custom;
        _scopeSites = sites;
      });
    }
    try {
      await Store.saveSearchScope(custom, sites);
    } catch (_) {
      // 落盘失败只影响下次启动的范围记忆，不闪退。
    }
  }

  Future<void> _search(String raw) async {
    // 未输入直接点搜索：搜占位的热门词条，并把词填进框里。
    var keyword = raw.trim();
    if (keyword.isEmpty) {
      keyword = _hotWord;
      _ctl.text = keyword;
      _ctl.selection =
          TextSelection.collapsed(offset: keyword.length);
    }
    _dismissKeyboard();
    if (_scopeCustom && _scopeSites.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('自定义搜索范围还没勾选源，先点「选择源」勾几个')));
      _openScopePicker();
      return;
    }
    final run = ++_runId;
    var history = _history;
    try {
      await Store.addSearchHistory(keyword);
      history = await Store.loadSearchHistory();
    } catch (_) {
      // 记录写失败不挡搜索本身。
    }
    if (!mounted || run != _runId) return;
    setState(() {
      _keyword = keyword;
      _history = history;
      _results = [];
      _searching = true;
      _total = 0;
      _done = 0;
      _failed = 0;
    });

    final all = await _loadTargets();
    if (!mounted || run != _runId) return;
    final targets = _scopeCustom
        ? all.where((t) => _scopeSites.contains(t.key)).toList()
        : all;
    setState(() => _total = targets.length);
    if (targets.isEmpty) {
      setState(() => _searching = false);
      return;
    }

    Future<void> searchOne(_Target t) async {
      try {
        // SiteCache.search：同词 10 分钟内存缓存 + 在途去重，
        // 内部按类型分发爬虫/CMS（jar 等不支持的在此抛错，计失败）。
        final vods = await SiteCache.search(t.site, keyword)
            .timeout(const Duration(seconds: 15));
        if (!mounted || run != _runId) return;
        setState(() {
          _done++;
          if (vods.isNotEmpty) {
            _results = [..._results, _SiteResult(t.subName, t.site, vods)];
          }
        });
      } catch (_) {
        if (!mounted || run != _runId) return;
        setState(() {
          _done++;
          _failed++;
        });
      }
    }

    // CMS 并发池（4 路）+ 爬虫串行队列，两路同时推进。
    bool isCms(_Target t) => t.site.type == 1 || t.site.type == 0;
    final cms = targets.where(isCms).toList();
    final spiders = targets.where((t) => !isCms(t)).toList();
    var cmsIdx = 0;
    Future<void> cmsWorker() async {
      while (cmsIdx < cms.length && run == _runId) {
        await searchOne(cms[cmsIdx++]);
      }
    }

    Future<void> spiderWorker() async {
      for (final t in spiders) {
        if (run != _runId) return;
        await searchOne(t);
      }
    }

    await Future.wait([
      for (var i = 0; i < 4; i++) cmsWorker(),
      spiderWorker(),
    ]);
    if (!mounted || run != _runId) return;
    setState(() => _searching = false);
  }

  void _cancel() {
    _runId++;
    setState(() => _searching = false);
  }

  /// 搜索范围选择器：全部源 / 自定义勾选（按订阅分组，可筛名字）。
  Future<void> _openScopePicker() async {
    _dismissKeyboard();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _ScopePicker(
        loadTargets: () => _loadTargets(),
        refreshTargets: () => _loadTargets(refresh: true),
        custom: _scopeCustom,
        selected: _scopeSites,
        onChanged: _saveScope,
      ),
    );
  }

  String get _scopeLabel {
    if (!_scopeCustom) return '全部源';
    if (_scopeSites.isEmpty) return '自定义 · 还没勾选源';
    return '已选 ${_scopeSites.length} 个源';
  }

  @override
  Widget build(BuildContext context) {
    final hitCount =
        _results.fold<int>(0, (sum, r) => sum + r.vods.length);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('聚合搜索'),
        actions: [
          if (_searching)
            TextButton(onPressed: _cancel, child: const Text('取消')),
        ],
      ),
      // 点搜索框外任意处收起键盘（子控件自己的点击不受影响）。
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _dismissKeyboard,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: TextField(
                controller: _ctl,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  // 未输入占位随机热门词条，直接点搜索就搜它。
                  hintText: '热门：$_hotWord',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 一键删除词条：框里有字、或底下还挂着上次
                      // 搜索内容时都显示，点一下全清（见 _clearSearch）。
                      if (_ctl.text.isNotEmpty ||
                          _keyword.isNotEmpty ||
                          _results.isNotEmpty ||
                          _searching)
                        IconButton(
                          icon: const Icon(Icons.clear),
                          tooltip: '删除词条并清空结果',
                          onPressed: _clearSearch,
                        ),
                      IconButton(
                        icon: const Icon(Icons.arrow_forward),
                        tooltip: '搜索',
                        onPressed: () => _search(_ctl.text),
                      ),
                    ],
                  ),
                  border: const OutlineInputBorder(),
                ),
                onSubmitted: _search,
              ),
            ),
            // 搜索范围：全部源 / 自定义勾选某些源。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: _openScopePicker,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                  child: Row(
                    children: [
                      Icon(Icons.tune, size: 18, color: cs.primary),
                      const SizedBox(width: 8),
                      Text('搜索范围：$_scopeLabel',
                          style: TextStyle(
                              fontSize: 13,
                              color: _scopeCustom && _scopeSites.isEmpty
                                  ? cs.error
                                  : null)),
                      const Spacer(),
                      Text('选择源',
                          style: TextStyle(fontSize: 13, color: cs.primary)),
                      Icon(Icons.chevron_right,
                          size: 18, color: cs.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ),
            // 搜索记录：留在搜索框下边（还没搜时显示，点一条直接搜）。
            if (_keyword.isEmpty && _history.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text('搜索记录',
                            style: TextStyle(
                                fontSize: 13, fontWeight: FontWeight.w600)),
                        const Spacer(),
                        TextButton(
                          onPressed: () async {
                            final ok = await confirmDelete(context,
                                title: '清空搜索记录',
                                content:
                                    '清空全部 ${_history.length} 条搜索记录？',
                                confirmLabel: '清空');
                            if (!ok) return;
                            await Store.clearSearchHistory();
                            if (mounted) setState(() => _history = []);
                          },
                          child: const Text('清空'),
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (final k in _history)
                          InputChip(
                            label: Text(k),
                            onPressed: () {
                              _ctl.text = k;
                              _search(k);
                            },
                            onDeleted: () async {
                              final ok = await confirmDelete(context,
                                  title: '删除搜索记录',
                                  content: '删除搜索记录「$k」？');
                              if (!ok) return;
                              await Store.removeSearchHistory(k);
                              if (mounted) {
                                setState(() => _history.remove(k));
                              }
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            if (_searching || _total > 0)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_searching
                        ? '正在搜索「$_keyword」… $_done/$_total 站'
                        : '「$_keyword」共 $hitCount 条（${_results.length} 站有结果，$_failed 站失败/超时）'),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: _total == 0 ? null : _done / _total,
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _results.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          _searching
                              ? '搜索中…'
                              : _keyword.isEmpty
                                  ? (_scopeCustom
                                      ? '输入片名，只在已选的 ${_scopeSites.length} 个源里搜\n不输入直接点搜索，搜热门「$_hotWord」'
                                      : '输入片名，跨全部订阅一起搜\n不输入直接点搜索，搜热门「$_hotWord」')
                                  : '没有搜到，换个关键词，或到「选择源」里扩大搜索范围',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                  : ListView.builder(
                      // 滑动结果时收起键盘。
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 96),
                      itemCount: _results.length,
                      itemBuilder: (ctx, i) {
                        final r = _results[i];
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                '${r.site.name} · ${r.subName}（${r.vods.length}）',
                                style:
                                    Theme.of(context).textTheme.titleSmall,
                              ),
                            ),
                            GridView.builder(
                              shrinkWrap: true,
                              physics:
                                  const NeverScrollableScrollPhysics(),
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                // 与站点列表一致：手机两列、宽屏多列。
                                crossAxisCount: isWide(context)
                                    ? posterColumns(context)
                                    : 2,
                                childAspectRatio: 0.53,
                                crossAxisSpacing: 10,
                                mainAxisSpacing: 10,
                              ),
                              itemCount: r.vods.length,
                              itemBuilder: (ctx, j) =>
                                  _vodCard(r.site, r.vods[j]),
                            ),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _vodCard(Site site, Vod vod) {
    final placeholder = Container(
      color: Colors.white10,
      width: double.infinity,
      child: const Icon(Icons.movie),
    );
    return InkWell(
      onTap: () {
        _dismissKeyboard();
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => DetailPage(site: site, vod: vod),
          ),
        );
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: vod.pic.isEmpty
                      ? placeholder
                      : CoverImage(
                          url: vod.pic,
                          headers: vod.picHeaders,
                          width: double.infinity,
                          fit: BoxFit.cover,
                          placeholder: placeholder,
                        ),
                ),
                Positioned(
                  left: 4,
                  top: 4,
                  child:
                      PosterBadges(title: vod.name, remarks: vod.remarks),
                ),
              ],
            ),
          ),
          const SizedBox(height: 5),
          SizedBox(
            height: 34,
            child: Text(vod.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 13, height: 1.3, fontWeight: FontWeight.w500)),
          ),
          const SizedBox(height: 2),
          SizedBox(
            height: 15,
            child: Text(vod.remarks,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 11,
                    height: 1.3,
                    color:
                        Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }
}

/// 搜索范围选择器（底部弹层）：全部源 / 自定义勾选。
/// 勾选即时落盘；勾任意源自动切到自定义，点「全部源」恢复全搜。
class _ScopePicker extends StatefulWidget {
  final Future<List<_Target>> Function() loadTargets;
  final Future<List<_Target>> Function() refreshTargets;
  final bool custom;
  final Set<String> selected;
  final Future<void> Function(bool custom, Set<String> sites) onChanged;
  const _ScopePicker({
    required this.loadTargets,
    required this.refreshTargets,
    required this.custom,
    required this.selected,
    required this.onChanged,
  });

  @override
  State<_ScopePicker> createState() => _ScopePickerState();
}

class _ScopePickerState extends State<_ScopePicker> {
  List<_Target>? _targets;
  bool _loading = true;
  late bool _custom = widget.custom;
  late final Set<String> _selected = {...widget.selected};
  String _filter = '';

  @override
  void initState() {
    super.initState();
    _load(widget.loadTargets);
  }

  Future<void> _load(Future<List<_Target>> Function() loader) async {
    if (mounted) setState(() => _loading = true);
    List<_Target> targets;
    try {
      targets = await loader();
    } catch (_) {
      targets = const []; // 拉源失败显示空态，不冒泡闪退
    }
    if (!mounted) return;
    setState(() {
      _targets = targets;
      _loading = false;
    });
  }

  void _apply(bool custom, Set<String> selected) {
    setState(() {
      _custom = custom;
      _selected
        ..clear()
        ..addAll(selected);
    });
    widget.onChanged(custom, {...selected});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final targets = _targets ?? const <_Target>[];
    final kw = _filter.trim().toLowerCase();
    final visible = kw.isEmpty
        ? targets
        : targets
            .where((t) =>
                t.site.name.toLowerCase().contains(kw) ||
                t.subName.toLowerCase().contains(kw))
            .toList();
    // 按订阅分组（保持订阅原序）。
    final groups = <String, List<_Target>>{};
    for (final t in visible) {
      groups.putIfAbsent(t.subName, () => []).add(t);
    }
    return Padding(
      // 键盘弹起时弹层跟着上移，不挡筛选框。
      padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.82,
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => FocusScope.of(context).unfocus(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 12, 4),
                child: Row(
                  children: [
                    const Text('选择搜索的源',
                        style: TextStyle(
                            fontSize: 17, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.refresh),
                      tooltip: '重新拉取源列表',
                      onPressed:
                          _loading ? null : () => _load(widget.refreshTargets),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(
                        value: false,
                        icon: Icon(Icons.public, size: 16),
                        label: Text('全部源')),
                    ButtonSegment(
                        value: true,
                        icon: Icon(Icons.checklist, size: 16),
                        label: Text('自定义选择')),
                  ],
                  selected: {_custom},
                  onSelectionChanged: (s) =>
                      _apply(s.first, _selected),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Text(
                  _custom
                      ? '只搜勾选的 ${_selected.length} 个源；新加的源默认不搜，勾上才搜。'
                      : '搜全部已启用订阅的可搜索源（共 ${targets.length} 个）。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
              if (_custom && !_loading) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                  child: TextField(
                    decoration: const InputDecoration(
                      hintText: '筛源名 / 订阅名',
                      prefixIcon: Icon(Icons.search, size: 20),
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (v) => setState(() => _filter = v),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                  child: Row(
                    children: [
                      TextButton(
                        onPressed: () => _apply(true,
                            {..._selected, for (final t in visible) t.key}),
                        child: Text(kw.isEmpty ? '全选' : '全选筛出的'),
                      ),
                      TextButton(
                        onPressed: () => _apply(true, {
                          for (final k in _selected)
                            if (!visible.any((t) => t.key == k)) k,
                        }),
                        child: Text(kw.isEmpty ? '全不选' : '取消筛出的'),
                      ),
                      const Spacer(),
                      Text('已选 ${_selected.length}',
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
              const Divider(height: 16),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : targets.isEmpty
                        ? const Center(
                            child: Text('没有可搜索的源，先到点播源添加并启用订阅'))
                        : !_custom
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Text(
                                    '当前搜全部 ${targets.length} 个源。\n想只搜某些源，切到「自定义选择」勾选。',
                                    textAlign: TextAlign.center,
                                    style:
                                        TextStyle(color: cs.onSurfaceVariant),
                                  ),
                                ),
                              )
                            : visible.isEmpty
                                ? const Center(child: Text('没有匹配的源'))
                                : ListView(
                                    keyboardDismissBehavior:
                                        ScrollViewKeyboardDismissBehavior
                                            .onDrag,
                                    padding:
                                        const EdgeInsets.only(bottom: 32),
                                    children: [
                                      for (final entry in groups.entries)
                                        ..._groupTiles(entry.key, entry.value),
                                    ],
                                  ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _groupTiles(String subName, List<_Target> sites) {
    final picked = sites.where((t) => _selected.contains(t.key)).length;
    return [
      CheckboxListTile(
        dense: true,
        tristate: true,
        value: picked == 0
            ? false
            : picked == sites.length
                ? true
                : null,
        title: Text(subName,
            style:
                const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
        subtitle: Text('已选 $picked/${sites.length}'),
        onChanged: (v) {
          final next = {..._selected};
          if (v == true) {
            next.addAll(sites.map((t) => t.key));
          } else {
            next.removeAll(sites.map((t) => t.key));
          }
          _apply(true, next);
        },
      ),
      for (final t in sites)
        CheckboxListTile(
          dense: true,
          contentPadding: const EdgeInsets.only(left: 36, right: 16),
          value: _selected.contains(t.key),
          title: Text(t.site.name, style: const TextStyle(fontSize: 14)),
          onChanged: (v) {
            final next = {..._selected};
            if (v == true) {
              next.add(t.key);
            } else {
              next.remove(t.key);
            }
            _apply(true, next);
          },
        ),
    ];
  }
}
