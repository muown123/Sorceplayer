import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/source_router.dart';
import '../services/spider.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'detail_page.dart';

/// 站点页：分类 chips + 影片网格 + 搜索（type=1 CMS）。
class SitePage extends StatefulWidget {
  final Site site;
  const SitePage({super.key, required this.site});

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

  @override
  void initState() {
    super.initState();
    _loadHome();
  }

  Future<void> _loadHome() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      _spider ??= spiderFor(widget.site);
      final (cats, vods) = _spider != null
          ? await _spider!.home()
          : await TvBox.home(widget.site);
      if (!mounted) return;
      setState(() {
        _cats = cats;
        _vods = vods;
        _currentCat = null;
        _page = 1;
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

  Future<void> _loadCategory(Category cat) async {
    setState(() {
      _loading = true;
      _error = null;
      _currentCat = cat.id;
      _page = 1;
    });
    try {
      final vods = _spider != null ? await _spider!.category(cat.id, 1) : await TvBox.category(widget.site, cat.id, 1);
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.site.name),
        actions: [
          IconButton(onPressed: _search, icon: const Icon(Icons.search)),
          IconButton(onPressed: _loadHome, icon: const Icon(Icons.refresh)),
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
                ? const Center(child: CircularProgressIndicator())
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
                                        child: ClipRRect(
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          child: vod.pic.isEmpty
                                              ? Container(
                                                  color: Colors.white10,
                                                  width: double.infinity,
                                                  child: const Icon(
                                                      Icons.movie),
                                                )
                                              : Image.network(
                                                  vod.pic,
                                                  headers: vod.picHeaders.isEmpty
                                                      ? null
                                                      : vod.picHeaders,
                                                  width: double.infinity,
                                                  fit: BoxFit.cover,
                                                  errorBuilder:
                                                      (_, __, ___) =>
                                                          Container(
                                                    color: Colors.white10,
                                                    width: double.infinity,
                                                    child: const Icon(
                                                        Icons.movie),
                                                  ),
                                                ),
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
