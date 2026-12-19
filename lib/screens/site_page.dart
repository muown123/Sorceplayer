import 'package:flutter/material.dart';
import '../widgets/confirm_delete.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/poster_badge.dart';
import '../services/source_router.dart';
import '../services/spider.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'detail_page.dart';
import 'source_config_page.dart';

/// 站点页：分类 chips + 影片网格 + 搜索（type=1 CMS）。
class SitePage extends StatefulWidget {
  final Site site;
  const SitePage({super.key, required this.site});

  /// 预取站点首页（进入订阅时调用，见 _SitePageState.prefetchHome）。
  static void prefetchHome(Site site) => _SitePageState.prefetchHome(site);

  @override
  State<SitePage> createState() => _SitePageState();
}

class _SitePageState extends State<SitePage> {
  List<Category> _cats = [];
  List<Vod> _vods = [];
  String? _currentCat;
  int _page = 1;
  bool _loading = true;
  String? _error;
  Spider? _spider;

  // 站点首页/分类第一页内存缓存（5 分钟）：返回站点页、切回
  // 「最新」、点已预取分类都秒显，不再每步等一轮网络。
  // 只缓存 CMS 直连结果；JS/py spider 有自己的引擎缓存与
  // 并发约束，不在这里叠加。
  static final _homeCache =
      <String, ({List<Category> cats, List<Vod> vods, DateTime at})>{};
  static final _catCache =
      <String, ({List<Vod> vods, DateTime at})>{};
  static const _cacheTtl = Duration(minutes: 5);

  static String _siteKey(Site s) => '${s.key}|${s.api}';

  /// 预取站点首页（进入订阅时调用）：用户还在站点列表里选，
  /// 第一个站首页已在后台拉好，点进去直接显示。CMS 与 HG/
  /// iDuanju 插件站（type 5/7，插件自带首页缓存+在途去重，
  /// 预取与点进共用同一请求）都预取；其余 spider 不预取。
  static void prefetchHome(Site site) {
    // JS 插件站（HG/iDuanju）不预取：进订阅只是看站点列表，
    // 后台执行第一个插件（如 hope160 的 17RIP）会建 JSCore
    // runtime 跑插件代码，原生层崩溃/看门狗杀进程表现为
    // 「点订阅闪退」，且用户还没点那个站。点站时再正常加载。
    if (site.type == 5 || site.type == 7) return;
    if (site.type != 0 && site.type != 1 && site.type != 4) return;
    final key = _siteKey(site);
    final hit = _homeCache[key];
    if (hit != null && DateTime.now().difference(hit.at) < _cacheTtl) {
      return;
    }
    TvBox.home(site).then((r) {
      _homeCache[key] = (cats: r.$1, vods: r.$2, at: DateTime.now());
    }).catchError((_) {});
  }

  @override
  void initState() {
    super.initState();
    _loadHome();
  }

  Future<void> _loadHome({bool force = false}) async {
    _spider ??= await spiderForAsync(widget.site);
    if (!force && _spider == null) {
      final hit = _homeCache[_siteKey(widget.site)];
      if (hit != null && DateTime.now().difference(hit.at) < _cacheTtl) {
        setState(() {
          _cats = hit.cats;
          _vods = hit.vods;
          _currentCat = null;
          _page = 1;
          _loading = false;
          _error = null;
        });
        _prefetchCategories(hit.cats);
        return;
      }
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final (cats, vods) = _spider != null
          ? await _spider!.home()
          : await TvBox.home(widget.site);
      if (_spider == null) {
        _homeCache[_siteKey(widget.site)] =
            (cats: cats, vods: vods, at: DateTime.now());
      }
      if (!mounted) return;
      setState(() {
        _cats = cats;
        _vods = vods;
        _currentCat = null;
        _page = 1;
        _loading = false;
      });
      _prefetchCategories(cats);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  /// 首页出来后并发预取前 3 个分类第一页（仅 CMS），
  /// 点分类 chip 秒显；失败静默，点时正常拉。
  void _prefetchCategories(List<Category> cats) {
    if (_spider != null) return;
    for (final cat in cats.take(3)) {
      final key = '${_siteKey(widget.site)}|${cat.id}';
      final hit = _catCache[key];
      if (hit != null && DateTime.now().difference(hit.at) < _cacheTtl) {
        continue;
      }
      TvBox.category(widget.site, cat.id, 1).then((vods) {
        _catCache[key] = (vods: vods, at: DateTime.now());
      }).catchError((_) {});
    }
  }

  Future<void> _loadCategory(Category cat) async {
    if (_spider == null) {
      final hit = _catCache['${_siteKey(widget.site)}|${cat.id}'];
      if (hit != null && DateTime.now().difference(hit.at) < _cacheTtl) {
        setState(() {
          _currentCat = cat.id;
          _page = 1;
          _vods = hit.vods;
          _loading = false;
          _error = null;
        });
        return;
      }
    }
    setState(() {
      _loading = true;
      _error = null;
      _currentCat = cat.id;
      _page = 1;
    });
    try {
      final vods = _spider != null ? await _spider!.category(cat.id, 1) : await TvBox.category(widget.site, cat.id, 1);
      if (_spider == null) {
        _catCache['${_siteKey(widget.site)}|${cat.id}'] =
            (vods: vods, at: DateTime.now());
      }
      if (!mounted) return;
      setState(() {
        _vods = vods;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _loadMore() async {
    if (_currentCat == null) return;
    final next = _page + 1;
    try {
      final vods = _spider != null ? await _spider!.category(_currentCat!, next) : await TvBox.category(widget.site, _currentCat!, next);
      if (!mounted || vods.isEmpty) return;
      setState(() {
        _page = next;
        _vods = [..._vods, ...vods];
      });
    } catch (_) {
      // 加载更多失败静默
    }
  }

  Future<void> _search() async {
    final history = await Store.loadSearchHistory();
    if (!mounted) return;
    final controller = TextEditingController();
    final keyword = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('搜索'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                decoration: const InputDecoration(hintText: '输入片名'),
                onSubmitted: (v) => Navigator.pop(ctx, v),
              ),
              if (history.isNotEmpty) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Text('搜索历史'),
                    const Spacer(),
                    TextButton(
                      onPressed: () async {
                        final ok = await confirmDelete(ctx,
                            title: '清空搜索历史',
                            content: '清空全部 ${history.length} 条搜索历史？',
                            confirmLabel: '清空');
                        if (!ok) return;
                        await Store.clearSearchHistory();
                        setDlg(() => history.clear());
                      },
                      child: const Text('清空'),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final k in history)
                      InputChip(
                        label: Text(k),
                        onPressed: () => Navigator.pop(ctx, k),
                        onDeleted: () async {
                          final ok = await confirmDelete(ctx,
                              title: '删除搜索记录',
                              content: '删除搜索记录「$k」？');
                          if (!ok) return;
                          await Store.removeSearchHistory(k);
                          setDlg(() => history.remove(k));
                        },
                      ),
                  ],
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, controller.text),
                child: const Text('搜索')),
          ],
        ),
      ),
    );
    if (keyword == null || keyword.trim().isEmpty) return;
    await Store.addSearchHistory(keyword);
    setState(() {
      _loading = true;
      _error = null;
      _currentCat = null;
    });
    try {
      final vods = _spider != null ? await _spider!.search(keyword.trim()) : await TvBox.search(widget.site, keyword.trim());
      if (!mounted) return;
      setState(() {
        _vods = vods;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  /// 加载骨架屏：与真实网格同布局占位，内容到达不跳版，
  /// 体感比转圈快（用户能预判版式、封面逐个填充）。
  Widget _skeletonGrid() {
    final base = Theme.of(context).colorScheme.surfaceContainerHighest;
    return GridView.builder(
      padding: const EdgeInsets.all(12),
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 140,
        childAspectRatio: 0.58,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: 12,
      itemBuilder: (_, __) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: base,
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Container(height: 12, width: 72, color: base),
          const SizedBox(height: 4),
          Container(height: 10, width: 48, color: base),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.site.name),
        actions: [
          IconButton(
            tooltip: '源配置',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => SourceConfigPage(
                  title: widget.site.name,
                  configKey: widget.site.api,
                  isServer: widget.site.type == 9,
                ),
              ),
            ),
            icon: const Icon(Icons.tune),
          ),
          IconButton(onPressed: _search, icon: const Icon(Icons.search)),
          IconButton(
              onPressed: () => _loadHome(force: true),
              icon: const Icon(Icons.refresh)),
        ],
      ),
      body: Column(
        children: [
          if (_cats.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: const Text('最新'),
                      selected: _currentCat == null,
                      onSelected: (_) => _loadHome(),
                    ),
                  ),
                  for (final cat in _cats)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(cat.name),
                        selected: _currentCat == cat.id,
                        onSelected: (_) => _loadCategory(cat),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? _skeletonGrid()
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(_error!, textAlign: TextAlign.center),
                        ),
                      )
                    : _vods.isEmpty
                        ? const Center(child: Text('暂无内容'))
                        : NotificationListener<ScrollNotification>(
                            onNotification: (n) {
                              if (n.metrics.pixels >=
                                  n.metrics.maxScrollExtent - 400) {
                                _loadMore();
                              }
                              return false;
                            },
                            child: GridView.builder(
                              padding: const EdgeInsets.all(12),
                              gridDelegate:
                                  const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 140,
                                childAspectRatio: 0.58,
                                crossAxisSpacing: 10,
                                mainAxisSpacing: 10,
                              ),
                              itemCount: _vods.length,
                              itemBuilder: (ctx, i) {
                                final vod = _vods[i];
                                return InkWell(
                                  onLongPress: () async {
                                    final now = await Store.toggleFavorite(
                                        Favorite(
                                      site: widget.site,
                                      vodId: vod.id,
                                      name: vod.name,
                                      pic: vod.pic,
                                      remarks: vod.remarks,
                                      addedAtMs: DateTime.now()
                                          .millisecondsSinceEpoch,
                                    ));
                                    if (!context.mounted) return;
                                    ScaffoldMessenger.of(context)
                                        .showSnackBar(SnackBar(
                                            content: Text(now
                                                ? '已收藏「${vod.name}」'
                                                : '已取消收藏')));
                                  },
                                  onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => DetailPage(
                                          site: widget.site, vod: vod),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        child: Stack(
                                          fit: StackFit.expand,
                                          children: [
                                            ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                              child: vod.pic.isEmpty
                                              ? Container(
                                                  color: Colors.white10,
                                                  width: double.infinity,
                                                  child: const Icon(
                                                      Icons.movie),
                                                )
                                              : CoverImage(
                                                  url: vod.pic,
                                                  headers: vod.picHeaders,
                                                  width: double.infinity,
                                                  fit: BoxFit.cover,
                                                  placeholder: Container(
                                                    color: Colors.white10,
                                                    width: double.infinity,
                                                    child: const Icon(
                                                        Icons.movie),
                                                  ),
                                                ),
                                            ),
                                            Positioned(
                                              left: 4,
                                              top: 4,
                                              child: PosterBadges(
                                                  title: vod.name,
                                                  remarks: vod.remarks),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(vod.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis),
                                      Text(vod.remarks,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ),
          ),
        ],
      ),
    );
  }
}
