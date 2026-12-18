import 'package:flutter/material.dart';
import '../widgets/responsive.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'detail_page.dart';

/// 参考 Rex App 的片库功能：待看 / 追剧（新集检查）/ 观影统计。
/// 数据全在本机（收藏/待看/历史），不依赖 TMDB/Trakt 账号。

Widget _poster(BuildContext context, String pic, {String badge = ''}) {
  return Stack(
    fit: StackFit.expand,
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: pic.isEmpty
            ? Container(
                color: Colors.white10, child: const Icon(Icons.movie))
            : CoverImage(
                url: pic,
                width: double.infinity,
                fit: BoxFit.cover,
                placeholder: Container(
                    color: Colors.white10,
                    width: double.infinity,
                    child: const Icon(Icons.movie)),
              ),
      ),
      if (badge.isNotEmpty)
        Positioned(
          top: 6,
          right: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.redAccent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(badge,
                style: const TextStyle(color: Colors.white, fontSize: 11)),
          ),
        ),
    ],
  );
}

void _openFav(BuildContext context, Favorite f) {
  Navigator.push(
    context,
    MaterialPageRoute(
        builder: (_) => DetailPage(site: f.site, vod: f.toVod())),
  );
}

/// 待看清单：详情页「待看」按钮加入，点开进详情，长按移除。
class WatchlistPage extends StatefulWidget {
  const WatchlistPage({super.key});
  @override
  State<WatchlistPage> createState() => _WatchlistPageState();
}

class _WatchlistPageState extends State<WatchlistPage> {
  List<Favorite> _list = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await Store.loadWatchlist();
    if (mounted) {
      setState(() {
        _list = list;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('待看（${_list.length}）')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _list.isEmpty
              ? const Center(child: Text('待看清单是空的\n在影片详情页点「待看」加入'))
              : GridView.builder(
                  padding: const EdgeInsets.all(16),
                  gridDelegate:
                      SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: posterColumns(context),
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 12,
                    childAspectRatio: 0.50,
                  ),
                  itemCount: _list.length,
                  itemBuilder: (ctx, i) {
                    final f = _list[i];
                    return GestureDetector(
                      onTap: () => _openFav(context, f),
                      onLongPress: () async {
                        await Store.removeWatchlist(f.key);
                        await _load();
                      },
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: _poster(context, f.pic)),
                          const SizedBox(height: 6),
                          Text(f.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w600)),
                          Text(f.remarks,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant)),
                        ],
                      ),
                    );
                  },
                ),
    );
  }
}

/// 追剧：收藏的影视逐个检查总集数变化，有新集打徽标。
/// 基线存本机（follow_episode_counts），首次检查只建基线；
/// 真·播出日历需要 TMDB 播出日期，本版用「检查更新」代替。
class FollowPage extends StatefulWidget {
  const FollowPage({super.key});
  @override
  State<FollowPage> createState() => _FollowPageState();
}

class _FollowPageState extends State<FollowPage> {
  List<Favorite> _list = [];
  Map<String, int> _counts = {};
  final _newEps = <String, int>{};
  bool _loading = true;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final favs = await Store.loadFavorites();
    final counts = await Store.loadFollowCounts();
    if (mounted) {
      setState(() {
        _list = favs;
        _counts = counts;
        _loading = false;
      });
    }
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    var found = 0;
    for (final f in _list) {
      try {
        final spider = spiderFor(f.site);
        final d = spider != null
            ? await spider.detail(f.vodId)
            : await TvBox.detail(f.site, f.vodId);
        final total = d?.episodes.fold<int>(
                0, (sum, line) => sum + line.$2.length) ??
            0;
        if (total <= 0) continue;
        final known = _counts[f.key] ?? 0;
        if (known > 0 && total > known) {
          _newEps[f.key] = total - known;
          found++;
        }
        _counts[f.key] = total;
      } catch (_) {
        // 单个源失效不阻断其余检查
      }
      if (mounted) setState(() {});
    }
    await Store.saveFollowCounts(_counts);
    if (!mounted) return;
    setState(() => _checking = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(found > 0 ? '$found 部有新集' : '检查完成，暂无新集')));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('追剧'),
        actions: [
          TextButton.icon(
            onPressed: _checking || _list.isEmpty ? null : _check,
            icon: _checking
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.update),
            label: const Text('检查更新'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _list.isEmpty
              ? const Center(child: Text('还没有收藏的剧\n收藏后这里检查新集'))
              : ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: _list.length,
                  itemBuilder: (ctx, i) {
                    final f = _list[i];
                    final total = _counts[f.key] ?? 0;
                    final fresh = _newEps[f.key] ?? 0;
                    return Card(
                      child: ListTile(
                        leading: SizedBox(
                            width: 44,
                            height: 60,
                            child: _poster(context, f.pic)),
                        title: Text(f.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(total > 0
                            ? '共 $total 集${fresh > 0 ? ' · 新增 $fresh 集' : ''}'
                            : '未检查（点右上角检查更新）'),
                        trailing: fresh > 0
                            ? const Chip(
                                label: Text('新集'),
                                backgroundColor: Colors.redAccent,
                                labelStyle: TextStyle(color: Colors.white),
                              )
                            : null,
                        onTap: () => _openFav(context, f),
                      ),
                    );
                  },
                ),
    );
  }
}

/// 观影统计：总时长/部数/本月月历热力/类型分布/海报墙。
/// 时长按历史 positionSec 累计（同一集多次看取最大值近似）。
class StatsPage extends StatefulWidget {
  const StatsPage({super.key});
  @override
  State<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends State<StatsPage> {
  List<WatchHistory> _history = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    Store.loadHistory().then((h) {
      if (mounted) {
        setState(() {
          _history = h;
          _loading = false;
        });
      }
    });
  }

  bool _isSeries(WatchHistory h) =>
      h.episode.contains('集') || h.episode.contains('EP');

  @override
  Widget build(BuildContext context) {
    final titles = _history.map((h) => h.title).toSet();
    final totalSec =
        _history.fold<int>(0, (sum, h) => sum + h.positionSec);
    final series = _history.where(_isSeries).length;
    final single = _history.length - series;
    final now = DateTime.now();
    final daysInMonth = DateTime(now.year, now.month + 1, 0).day;
    final perDay = <int, int>{};
    for (final h in _history) {
      final d = DateTime.fromMillisecondsSinceEpoch(h.updatedAtMs);
      if (d.year == now.year && d.month == now.month) {
        perDay[d.day] = (perDay[d.day] ?? 0) + 1;
      }
    }
    final maxPerDay =
        perDay.values.isEmpty ? 1 : perDay.values.reduce((a, b) => a > b ? a : b);
    final posters = <String, String>{};
    for (final h in _history) {
      if (h.pic.isNotEmpty) posters[h.title] = h.pic;
    }

    Widget statCard(String label, String value) => Expanded(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Text(value,
                      style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 4),
                  Text(label,
                      style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                ],
              ),
            ),
          ),
        );

    return Scaffold(
      appBar: AppBar(title: const Text('观影统计')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _history.isEmpty
              ? const Center(child: Text('还没有观看记录'))
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Row(children: [
                      statCard('观看时长', '${(totalSec / 3600).toStringAsFixed(1)} 小时'),
                      statCard('看过部数', '${titles.length} 部'),
                      statCard('本月观看', '${perDay.length} 天'),
                    ]),
                    const SizedBox(height: 20),
                    Text('${now.year} 年 ${now.month} 月',
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 7,
                        mainAxisSpacing: 6,
                        crossAxisSpacing: 6,
                      ),
                      itemCount: daysInMonth,
                      itemBuilder: (ctx, i) {
                        final day = i + 1;
                        final n = perDay[day] ?? 0;
                        final alpha = n == 0 ? 0.06 : 0.25 + 0.75 * n / maxPerDay;
                        return Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primary
                                .withValues(alpha: alpha),
                            borderRadius: BorderRadius.circular(6),
                            border: day == now.day
                                ? Border.all(
                                    color:
                                        Theme.of(context).colorScheme.primary)
                                : null,
                          ),
                          alignment: Alignment.center,
                          child: Text('$day',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: n == 0
                                      ? Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant
                                      : Colors.white)),
                        );
                      },
                    ),
                    const SizedBox(height: 20),
                    Text('类型分布',
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    _distRow(context, '剧集', series, _history.length),
                    _distRow(context, '电影/单集', single, _history.length),
                    const SizedBox(height: 20),
                    Text('海报墙',
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: posterColumns(context),
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 0.7,
                      ),
                      itemCount: posters.length,
                      itemBuilder: (ctx, i) =>
                          _poster(context, posters.values.elementAt(i)),
                    ),
                  ],
                ),
    );
  }

  Widget _distRow(BuildContext context, String label, int n, int total) {
    final ratio = total == 0 ? 0.0 : n / total;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(width: 72, child: Text(label)),
          Expanded(
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 10,
              borderRadius: BorderRadius.circular(5),
            ),
          ),
          const SizedBox(width: 8),
          Text('$n 次'),
        ],
      ),
    );
  }
}
