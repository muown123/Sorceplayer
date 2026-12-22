import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/poster_badge.dart';
import '../services/search_filter.dart';
import '../services/site_cache.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/clearable_search_field.dart';
import '../widgets/glass.dart';
import '../widgets/liquid_capsule.dart';
import '../widgets/option_sheet.dart';
import '../widgets/responsive.dart';
import 'detail_page.dart';

/// 聚合搜索：跨已启用订阅的站点 + 资源库（Emby/Jellyfin 服务器）
/// 搜片名，结果按站点分组陆续出；选择源时按自建分组分层。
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
  /// 外部带词进入（如 WebHome fm.search）：打开即搜该词。
  final String initialKeyword;
  const SearchPage({super.key, this.initialKeyword = ''});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

/// 一个可搜索站点（订阅名 + 站点 + 范围选择用的稳定键）。
class _Target {
  final String subName;
  final Site site;
  final String key; // Store.sitePrefKey(订阅链接, 站点)；资源库为 emby|服务器
  /// 所属自建分组（单源偏好分组优先，其次订阅分组；空=未分组）。
  final String group;
  /// 分组排序（资源库最前，其次按自建分组创建顺序，未分组最后）。
  final int groupOrder;
  final bool isLibrary; // 资源库 Emby/Jellyfin 服务器
  final bool locked; // 资源库加密服：只展示，验 PIN 前不搜（不绕本地锁）
  const _Target(this.subName, this.site, this.key,
      {this.group = '',
      this.groupOrder = 999,
      this.isLibrary = false,
      this.locked = false});
  String get section => isLibrary ? '资源库' : (group.isEmpty ? '未分组' : group);
}

class _SiteResult {
  final String subName;
  final Site site;
  final List<Vod> vods;
  final String group;
  const _SiteResult(this.subName, this.site, this.vods, [this.group = '']);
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

  // 固定分组（预设）：带名字保存的搜索范围，一键切换。
  List<SearchScopePreset> _presets = [];
  String _activePreset = '';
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
    Store.loadSearchScope().then((s) async {
      final presets = await Store.loadSearchPresets();
      var active = await Store.loadActiveSearchPreset();
      // active 与当前范围对不上（手动改过勾选/预设被删）就清掉，
      // 不让标签冒充固定分组。
      final match = SearchScopeLogic.activePresetName(
        [
          for (final p in presets)
            (name: p.name, custom: p.custom, sites: p.sites)
        ],
        custom: s.custom,
        sites: s.sites,
      );
      if (active.isNotEmpty && match != active) {
        active = match ?? '';
        if (active.isEmpty) await Store.clearActiveSearchPreset();
      }
      if (mounted) {
        setState(() {
          _scopeCustom = s.custom;
          _scopeSites = s.sites;
          _presets = presets;
          _activePreset = active;
        });
      }
    }).catchError((_) {});
    final kw = widget.initialKeyword.trim();
    if (kw.isNotEmpty) {
      _ctl.text = kw;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _search(kw);
      });
    }
  }

  @override
  void dispose() {
    _runId++;
    _ctl.dispose();
    super.dispose();
  }

  void _dismissKeyboard() => FocusScope.of(context).unfocus();

  /// 全部可搜索目标：已启用订阅里可搜索、未禁用的站点，
  /// 加资源库全部 Emby/Jellyfin 服务器（加密服带 locked 标记，
  /// 只在选择器展示、不实际搜）。带上自建分组归属供选择器分层。
  Future<List<_Target>> _loadTargets({bool refresh = false}) async {
    if (!refresh && _targetsCache != null) return _targetsCache!;
    // 订阅/偏好本地数据损坏时 loadSubscriptions 会抛，
    // 不能让它冒泡成未捕获异步异常闪退，兜底空列表。
    List<Subscription> subs;
    Map<String, ({bool pinned, bool enabled, String name, String remark, String group})>
        prefs;
    List<EmbyServer> servers;
    List<SourceGroup> groups;
    try {
      subs =
          (await Store.loadSubscriptions()).where((s) => s.enabled).toList();
      prefs = await Store.loadSitePrefs();
      servers = await Store.loadEmbyServers();
      groups = await Store.loadGroups();
    } catch (_) {
      return _targetsCache ?? const [];
    }
    int orderOf(String g) {
      final i = groups.indexWhere((e) => e.name == g);
      return i < 0 ? 900 : i;
    }

    // 资源库在前：每台服一个 type=9 站（与订阅里 emby:// 同款，
    // 账号/token 走源配置键=服务器地址，搜索/详情/播放全复用）。
    final library = <_Target>[
      for (final sv in servers)
        if (sv.server.isNotEmpty)
          _Target(
            '资源库',
            Site(
                key: 'emby:${Uri.tryParse(sv.server)?.host ?? sv.server}',
                name: sv.name.isEmpty ? sv.server : sv.name,
                type: 9,
                api: sv.server),
            'emby|${sv.server}',
            group: '资源库',
            groupOrder: -1,
            isLibrary: true,
            locked: sv.locked,
          ),
    ];
    final libraryApis = {
      for (final t in library) t.site.api.replaceAll(RegExp(r'/+$'), '')
    };
    final perSub = await Future.wait(subs.map((sub) async {
      try {
        final sites = await TvBox.fetchSites(sub.url)
            .timeout(const Duration(seconds: 15));
        return [
          for (final site in sites)
            if (site.searchable &&
                (prefs[Store.sitePrefKey(sub.url, site)]?.enabled ?? true) &&
                // 同一台 Emby 服已在资源库里，不重复搜两遍。
                !(site.type == 9 &&
                    libraryApis
                        .contains(site.api.replaceAll(RegExp(r'/+$'), ''))))
              () {
                final prefGroup =
                    prefs[Store.sitePrefKey(sub.url, site)]?.group ?? '';
                final g = prefGroup.isNotEmpty ? prefGroup : sub.group;
                return _Target(sub.name, site, Store.sitePrefKey(sub.url, site),
                    group: g, groupOrder: g.isEmpty ? 999 : orderOf(g));
              }(),
        ];
      } catch (_) {
        return <_Target>[]; // 订阅拉取失败跳过，不阻断其他订阅
      }
    }));
    final targets = [...library, for (final list in perSub) ...list];
    _targetsCache = targets;
    return targets;
  }

  Future<void> _saveScope(bool custom, Set<String> sites) async {
    // 手动改勾选后，若正好等于某个固定分组就标为该分组，
    // 否则清掉 active（当前范围是临时自定义）。
    final match = SearchScopeLogic.activePresetName(
      [
        for (final p in _presets)
          (name: p.name, custom: p.custom, sites: p.sites)
      ],
      custom: custom,
      sites: sites,
    );
    if (mounted) {
      setState(() {
        _scopeCustom = custom;
        _scopeSites = sites;
        _activePreset = match ?? '';
      });
    }
    try {
      await Store.saveSearchScope(custom, sites);
      if (match != null) {
        final preset = _presets.firstWhere((p) => p.name == match);
        await Store.applySearchPreset(preset);
      } else {
        await Store.clearActiveSearchPreset();
      }
    } catch (_) {
      // 落盘失败只影响下次启动的范围记忆，不闪退。
    }
  }

  /// 一键切换到固定分组。
  Future<void> _applyPreset(SearchScopePreset preset) async {
    if (mounted) {
      setState(() {
        _scopeCustom = preset.custom;
        _scopeSites = {...preset.sites};
        _activePreset = preset.name;
      });
    }
    try {
      await Store.applySearchPreset(preset);
    } catch (_) {}
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(preset.custom
              ? '已切换到固定分组「${preset.name}」（${preset.sites.length} 个源）'
              : '已切换到固定分组「${preset.name}」（全部源）')));
    }
  }

  /// 把当前搜索范围存为带名字的固定分组（同名覆盖需确认）。
  Future<void> _saveAsPreset() async {
    if (_scopeCustom && _scopeSites.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('自定义范围还没勾选源，先点「选择源」勾几个再保存')));
      return;
    }
    final ctl = TextEditingController(
        text: _activePreset.isNotEmpty ? _activePreset : '');
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('保存为固定分组'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(
            _scopeCustom
                ? '把当前勾选的 ${_scopeSites.length} 个源存为固定分组，之后一键切换。'
                : '把「全部源」存为固定分组，之后一键切换回来。',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: ctl,
            autofocus: true,
            decoration: const InputDecoration(
                labelText: '分组名', hintText: '如：常用影视 / 只搜资源库'),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text),
              child: const Text('保存')),
        ],
      ),
    );
    final trimmed = name?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    if (_presets.any((p) => p.name == trimmed) &&
        trimmed != _activePreset) {
      final ok = await confirmDelete(context,
          title: '覆盖固定分组',
          content: '已有固定分组「$trimmed」，用当前范围覆盖它？',
          confirmLabel: '覆盖');
      if (!ok || !mounted) return;
    }
    final preset = SearchScopePreset(
        name: trimmed, custom: _scopeCustom, sites: {..._scopeSites});
    try {
      final presets = await Store.saveSearchPreset(preset);
      if (!mounted) return;
      setState(() {
        _presets = presets;
        _activePreset = trimmed;
      });
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已保存固定分组「$trimmed」')));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('保存固定分组失败，请重试')));
      }
    }
  }

  Future<void> _presetMenu(SearchScopePreset preset) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => OptionSheetBody(
          title: '固定分组「${preset.name}」',
          children: [
            OptionTile(
              icon: Icons.swap_horiz,
              title: '切换到这个分组',
              subtitle: preset.custom ? '${preset.sites.length} 个源' : '全部源',
              onTap: () => Navigator.pop(ctx, 'apply'),
            ),
            OptionTile(
              icon: Icons.delete_outline,
              title: '删除这个固定分组',
              subtitle: '只删分组，当前搜索范围不变',
              destructive: true,
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ]),
    );
    if (!mounted || action == null) return;
    if (action == 'apply') {
      await _applyPreset(preset);
    } else if (action == 'delete') {
      final ok = await confirmDelete(context,
          title: '删除固定分组',
          content: '删除固定分组「${preset.name}」？当前搜索范围不变。');
      if (!ok || !mounted) return;
      final presets = await Store.deleteSearchPreset(preset.name);
      if (!mounted) return;
      setState(() {
        _presets = presets;
        if (_activePreset == preset.name) _activePreset = '';
      });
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
    // 加密的资源库服不搜（本地锁不绕）；其余全部/勾选照常。
    final searchable = all.where((t) => !t.locked).toList();
    final targets = _scopeCustom
        ? searchable.where((t) => _scopeSites.contains(t.key)).toList()
        : searchable;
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
            _results = [..._results, _SiteResult(t.subName, t.site, vods, t.group)];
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
    bool isCms(_Target t) =>
        t.site.type == 1 || t.site.type == 0 || t.site.type == 9; // Emby 走 HTTP 并发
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

  String get _scopeLabel => SearchScopeLogic.label(
      custom: _scopeCustom, sites: _scopeSites, activePreset: _activePreset);

  @override
  Widget build(BuildContext context) {
    final hitCount =
        _results.fold<int>(0, (sum, r) => sum + r.vods.length);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      // 点搜索框外任意处收起键盘（子控件自己的点击不受影响）。
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: _dismissKeyboard,
        child: Column(
          children: [
            CompactRootHeader(title: '聚合搜索', actions: [
              if (_searching)
                TextButton(onPressed: _cancel, child: const Text('取消')),
            ]),
            // 参考图式搜索区：毛玻璃大胶囊搜索框 + 右侧独立
            // 玻璃圆 ×（全清）；框内 × 为实心小圆。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: GlassSurface(
                      child: TextField(
                        controller: _ctl,
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          // 未输入占位随机热门词条，直接点搜索就搜它。
                          hintText: '热门：$_hotWord',
                          prefixIcon: const Icon(Icons.search),
                          filled: false,
                          suffixIcon: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (_ctl.text.isNotEmpty ||
                                  _keyword.isNotEmpty ||
                                  _results.isNotEmpty ||
                                  _searching)
                                GlassClearButton(
                                    onPressed: _clearSearch),
                              IconButton(
                                icon: const Icon(Icons.arrow_forward),
                                tooltip: '搜索',
                                onPressed: () => _search(_ctl.text),
                              ),
                            ],
                          ),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 16),
                        ),
                        onSubmitted: _search,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  GlassCircleButton(
                    icon: Icons.close,
                    size: 52,
                    iconSize: 26,
                    tooltip: '清空搜索',
                    onPressed: _clearSearch,
                  ),
                ],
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
            // 固定分组：一键切换带名字的搜索范围，长按删除。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: SizedBox(
                height: 36,
                child: Row(
                  children: [
                    Flexible(
                      child: LiquidCapsuleGroup(
                        itemCount: _presets.length,
                        selectedIndex: _presets
                            .indexWhere((p) => p.name == _activePreset),
                        scrollable: true,
                        spacing: 8,
                        padding: const EdgeInsets.only(right: 8),
                        onTap: (i) => _applyPreset(_presets[i]),
                        onLongPress: (i) => _presetMenu(_presets[i]),
                        itemBackgroundBuilder: (ctx, i) => DecoratedBox(
                            decoration:
                                glassChipDecoration(ctx, selected: false)),
                        itemBuilder: (ctx, i, highlight) {
                          final preset = _presets[i];
                          final cs = Theme.of(ctx).colorScheme;
                          final color = Color.lerp(cs.onSurface,
                              cs.onPrimaryContainer, highlight);
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 7),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.bookmark_outline,
                                    size: 16, color: color),
                                const SizedBox(width: 6),
                                Text(
                                    preset.custom
                                        ? '${preset.name} · ${preset.sites.length}'
                                        : preset.name,
                                    style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: highlight > 0.5
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: color)),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.add, size: 16),
                      label: const Text('保存当前范围为固定分组'),
                      onPressed: _saveAsPreset,
                    ),
                  ],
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
                                      : '输入片名，跨全部源和资源库一起搜\n不输入直接点搜索，搜热门「$_hotWord」')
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
                                '${r.site.name} · ${r.subName}${r.group.isNotEmpty && r.group != r.subName ? ' · ${r.group}' : ''}（${r.vods.length}）',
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
                                childAspectRatio: 0.56,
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
                          // 封面假地址/404 时从首集直链截帧（瑟瑟.db）
                          videoUrl: vod.coverVideoUrl,
                          headers: vod.picHeaders,
                          width: double.infinity,
                          fit: BoxFit.cover,
                          // 两列网格小图按显示尺寸解码，不整张原图
                          // 进内存，滑动结果更顺（任务8 同款）。
                          cacheWidth: 540,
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
  // 分层折叠：资源库/自建分组/未分组 → 订阅 → 源，
  // 默认只显外层，点开才展开，不全部铺开。
  final Set<String> _expanded = {};
  bool _allExpanded = false;
  bool _isExpanded(String key) =>
      _allExpanded || _expanded.contains(key) || _filter.trim().isNotEmpty;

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
                t.subName.toLowerCase().contains(kw) ||
                t.section.toLowerCase().contains(kw))
            .toList();
    final searchableCount = targets.where((t) => !t.locked).length;
    // 有资源库或自建分组时按「资源库/分组/未分组」分层；
    // 都没有就保持原来的按订阅平铺，不多套一层。
    final sectioned =
        targets.any((t) => t.isLibrary || t.group.isNotEmpty);
    final sections = <String, List<_Target>>{};
    for (final t in visible) {
      sections.putIfAbsent(t.section, () => []).add(t);
    }
    final sectionNames = sections.keys.toList()
      ..sort((a, b) => sections[a]!.first.groupOrder
          .compareTo(sections[b]!.first.groupOrder));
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
                child: LiquidCapsuleGroup(
                  itemCount: 2,
                  selectedIndex: _custom ? 1 : 0,
                  equalWidth: true,
                  radius: 999,
                  padding: const EdgeInsets.all(4),
                  trackDecoration: glassChipDecoration(context),
                  onTap: (i) => _apply(i == 1, _selected),
                  itemBuilder: (ctx, i, highlight) {
                    final cs = Theme.of(ctx).colorScheme;
                    final color = Color.lerp(
                        cs.onSurface, cs.onPrimaryContainer, highlight);
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 9),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(i == 0 ? Icons.public : Icons.checklist,
                              size: 16, color: color),
                          const SizedBox(width: 6),
                          Text(i == 0 ? '全部源' : '自定义选择',
                              style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: highlight > 0.5
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: color)),
                        ],
                      ),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Text(
                  _custom
                      ? '只搜勾选的 ${_selected.length} 个源；点分组/订阅展开选源，新加的源默认不搜。'
                      : '搜全部源和资源库（共 $searchableCount 个，含自建分组里的源）。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
              if (_custom && !_loading) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                  child: ClearableSearchField(
                    decoration: const InputDecoration(
                      hintText: '筛源名 / 订阅名 / 分组名',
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
                            {..._selected, for (final t in visible) if (!t.locked) t.key}),
                        child: Text(kw.isEmpty ? '全选' : '全选筛出的'),
                      ),
                      TextButton(
                        onPressed: () => _apply(true, {
                          for (final k in _selected)
                            if (!visible.any((t) => t.key == k)) k,
                        }),
                        child: Text(kw.isEmpty ? '全不选' : '取消筛出的'),
                      ),
                      if (kw.isEmpty)
                        TextButton(
                          onPressed: () => setState(() {
                            _allExpanded = !_allExpanded;
                            if (!_allExpanded) _expanded.clear();
                          }),
                          child: Text(_allExpanded ? '全部收起' : '全部展开'),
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
                            child: Text('没有可搜索的源，先到点播源添加订阅，或到资源库添加服务器'))
                        : !_custom
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Text(
                                    '当前搜全部 $searchableCount 个源（资源库和自建分组都带上）。\n想只搜某些源/某个分组，切到「自定义选择」勾选。',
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
                                    children: sectioned
                                        ? [
                                            for (final name in sectionNames)
                                              ..._sectionTiles(
                                                  name, sections[name]!),
                                          ]
                                        : [
                                            for (final entry
                                                in _bySub(visible).entries)
                                              ..._groupTiles(
                                                  '', entry.key, entry.value),
                                          ],
                                  ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Map<String, List<_Target>> _bySub(List<_Target> sites) {
    final m = <String, List<_Target>>{};
    for (final t in sites) {
      m.putIfAbsent(t.subName, () => []).add(t);
    }
    return m;
  }

  Checkbox _tristateBox(List<_Target> sites) {
    final selectable = sites.where((t) => !t.locked).toList();
    final picked = selectable.where((t) => _selected.contains(t.key)).length;
    return Checkbox(
      tristate: true,
      value: selectable.isEmpty || picked == 0
          ? false
          : picked == selectable.length
              ? true
              : null,
      onChanged: selectable.isEmpty
          ? null
          : (v) {
              final next = {..._selected};
              if (v == true) {
                next.addAll(selectable.map((t) => t.key));
              } else {
                next.removeAll(selectable.map((t) => t.key));
              }
              _apply(true, next);
            },
    );
  }

  /// 外层：资源库 / 自建分组 / 未分组，勾选=整组全选/全不选，
  /// 点行展开组内订阅（资源库展开是各台服务器）。
  List<Widget> _sectionTiles(String section, List<_Target> sites) {
    final selectable = sites.where((t) => !t.locked).length;
    final picked = sites
        .where((t) => !t.locked && _selected.contains(t.key))
        .length;
    final lockedCount = sites.where((t) => t.locked).length;
    final key = 'sec:$section';
    final expanded = _isExpanded(key);
    final isLibrary = sites.first.isLibrary;
    return [
      ListTile(
        dense: true,
        leading: _tristateBox(sites),
        title: Row(children: [
          Icon(isLibrary ? Icons.dns_rounded : Icons.folder_outlined,
              size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(section,
                style: const TextStyle(
                    fontSize: 15, fontWeight: FontWeight.w800)),
          ),
        ]),
        subtitle: Text(
            '已选 $picked/$selectable 个源${lockedCount > 0 ? ' · $lockedCount 台已加密不搜' : ''}'),
        trailing: Icon(expanded ? Icons.expand_less : Icons.expand_more),
        onTap: () => setState(() {
          if (!_expanded.remove(key)) _expanded.add(key);
        }),
      ),
      if (expanded)
        for (final entry in _bySub(sites).entries)
          ..._groupTiles(section, entry.key, entry.value),
    ];
  }

  List<Widget> _groupTiles(
      String section, String subName, List<_Target> sites) {
    final picked = sites
        .where((t) => !t.locked && _selected.contains(t.key))
        .length;
    final selectable = sites.where((t) => !t.locked).length;
    Checkbox siteBox(_Target t) => Checkbox(
          value: _selected.contains(t.key),
          onChanged: t.locked
              ? null
              : (v) {
                  final next = {..._selected};
                  if (v == true) {
                    next.add(t.key);
                  } else {
                    next.remove(t.key);
                  }
                  _apply(true, next);
                },
        );
    Widget siteTile(_Target t, double left) => ListTile(
          dense: true,
          contentPadding: EdgeInsets.only(left: left, right: 16),
          leading: siteBox(t),
          title: Text(t.site.name, style: const TextStyle(fontSize: 14)),
          subtitle: t.locked
              ? const Text('已加密 · 到资源库验 PIN 后才能搜',
                  style: TextStyle(fontSize: 12))
              : t.isLibrary
                  ? const Text('资源库 · Emby/Jellyfin',
                      style: TextStyle(fontSize: 12))
                  : section.isEmpty
                      ? Text(subName, style: const TextStyle(fontSize: 12))
                      : null,
          trailing: t.locked ? const Icon(Icons.lock_outline, size: 18) : null,
          onTap: t.locked
              ? null
              : () => siteBox(t).onChanged?.call(!_selected.contains(t.key)),
        );
    // 单源订阅/单台服务器直接显源，不多套一层折叠。
    if (sites.length == 1) {
      return [siteTile(sites.first, section.isEmpty ? 16 : 36)];
    }
    // 多源订阅：外层只显订阅行，点开才展开其内所有源；
    // 筛选时自动展开命中的订阅，免得筛到了还看不见。
    final key = 'sub:$section|$subName';
    final expanded = _isExpanded(key);
    return [
      ListTile(
        dense: true,
        contentPadding:
            EdgeInsets.only(left: section.isEmpty ? 16 : 36, right: 16),
        leading: _tristateBox(sites),
        title: Text(subName,
            style:
                const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
        subtitle: Text('已选 $picked/$selectable 个源'),
        trailing: Icon(expanded ? Icons.expand_less : Icons.expand_more),
        onTap: () => setState(() {
          if (!_expanded.remove(key)) _expanded.add(key);
        }),
      ),
      if (expanded)
        for (final t in sites) siteTile(t, section.isEmpty ? 52 : 72),
    ];
  }
}
