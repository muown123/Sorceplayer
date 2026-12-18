import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/media_sources.dart';
import '../services/store.dart';
import 'audiobook_page.dart';
import 'detail_page.dart';
import 'home_page.dart';
import 'live_page.dart';
import 'media_pages.dart';
import 'offline_page.dart';
import 'player_page.dart';
import 'search_page.dart';
import 'settings_page.dart';

/// 主框架（仿映匣）：底部悬浮胶囊五栏
/// 现在观看 / 发现 / 点播源 / 全局搜索 / 更多。
class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _index = 2; // 默认点播源，保持老习惯
  int _moreTick = 0;
  bool _barCollapsed = false; // 滑动时收起底栏（仿映匣）

  static const _tabs = [
    (Icons.play_circle_fill, '现在观看'),
    (Icons.explore, '发现'),
    (Icons.grid_view_rounded, '点播源'),
    (Icons.search, '全局搜索'),
    (Icons.more_horiz, '更多'),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.axis == Axis.vertical &&
              n is ScrollUpdateNotification) {
            final d = n.scrollDelta ?? 0;
            if (d > 6 && n.metrics.pixels > 80 && !_barCollapsed) {
              setState(() => _barCollapsed = true);
            } else if ((d < -6 || n.metrics.pixels <= 0) && _barCollapsed) {
              setState(() => _barCollapsed = false);
            }
          }
          return false;
        },
        child: IndexedStack(
        index: _index,
        children: [
          const _NowWatchingPage(),
          const _DiscoverPage(),
          const HomePage(),
          const SearchPage(),
          _MorePage(
            key: ValueKey(_moreTick),
            onGoTab: (i) => setState(() {
              _barCollapsed = false;
              _index = i;
            }),
          ),
        ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: _barCollapsed
            ? Align(
                alignment: Alignment.centerLeft,
                heightFactor: 1,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 0, 10),
                  child: GestureDetector(
                    onTap: () => setState(() => _barCollapsed = false),
                    child: Container(
                      width: 56,
                      height: 56,
                      decoration: const BoxDecoration(
                        color: Color(0xFF2A2A2E),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.grid_view_rounded,
                          color: Colors.white),
                    ),
                  ),
                ),
              )
            : Container(
          margin: const EdgeInsets.fromLTRB(14, 6, 14, 10),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFF1C1C1F),
            borderRadius: BorderRadius.circular(36),
            border: Border.all(color: Colors.white10),
          ),
          child: Row(
            children: [
              for (var i = 0; i < _tabs.length; i++)
                Expanded(
                  child: GestureDetector(
                    onTap: () => setState(() {
                      _barCollapsed = false;
                      _index = i;
                      if (i == 4) _moreTick++; // 更多页计数刷新
                    }),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 7),
                      decoration: BoxDecoration(
                        color: _index == i
                            ? const Color(0xFF3A3A3E)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(28),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(_tabs[i].$1,
                              size: 24,
                              color: _index == i
                                  ? Colors.white
                                  : Colors.white54),
                          const SizedBox(height: 2),
                          Text(_tabs[i].$2,
                              style: TextStyle(
                                  fontSize: 11,
                                  color: _index == i
                                      ? Colors.white
                                      : Colors.white54)),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _poster(BuildContext context, String pic,
    {double progress = -1, bool fav = false}) {
  return Stack(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: pic.isEmpty
            ? Container(
                color: const Color(0xFF2A2A2E),
                child: const Center(
                    child: Icon(Icons.movie_outlined,
                        color: Colors.white38, size: 36)),
              )
            : Image.network(pic,
                width: double.infinity,
                height: double.infinity,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Container(
                      color: const Color(0xFF2A2A2E),
                      child: const Center(
                          child: Icon(Icons.broken_image_outlined,
                              color: Colors.white38)),
                    )),
      ),
      Positioned(
        left: 8,
        top: 8,
        child: CircleAvatar(
          radius: 15,
          backgroundColor: Colors.black45,
          child: Icon(fav ? Icons.favorite : Icons.favorite_border,
              size: 16, color: fav ? Colors.pinkAccent : Colors.white),
        ),
      ),
      if (progress >= 0)
        Positioned(
          right: 8,
          bottom: 8,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.black54,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.circle_outlined,
                    size: 12, color: Colors.white70),
                const SizedBox(width: 4),
                Text('${(progress * 100).round()}%',
                    style:
                        const TextStyle(fontSize: 12, color: Colors.white)),
              ],
            ),
          ),
        ),
    ],
  );
}

void _resume(BuildContext context, WatchHistory h) {
  Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => PlayerPage(
          title: h.title, episode: h.episode, url: h.url, pic: h.pic),
    ),
  );
}

/// 现在观看：继续观看网格。
class _NowWatchingPage extends StatefulWidget {
  const _NowWatchingPage();

  @override
  State<_NowWatchingPage> createState() => _NowWatchingPageState();
}

class _NowWatchingPageState extends State<_NowWatchingPage> {
  List<WatchHistory> _history = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final h = await Store.loadHistory();
    if (mounted) {
      setState(() {
        _history = h;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('现在观看')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _history.isEmpty
              ? Center(
                  child: Text('还没有观看记录\n去点播源找一部开始看吧',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)))
              : RefreshIndicator(
                  onRefresh: _load,
                  child: GridView.builder(
                    padding: const EdgeInsets.all(16),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      mainAxisSpacing: 16,
                      crossAxisSpacing: 12,
                      childAspectRatio: 0.5,
                    ),
                    itemCount: _history.length,
                    itemBuilder: (ctx, i) {
                      final h = _history[i];
                      return GestureDetector(
                        onTap: () => _resume(context, h),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                                child: _poster(context, h.pic,
                                    progress: h.progress)),
                            const SizedBox(height: 6),
                            Text(h.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 15, fontWeight: FontWeight.w600)),
                            Text(
                                h.episode.isEmpty
                                    ? '继续观看'
                                    : '${h.episode} · 继续观看',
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
                ),
    );
  }
}

/// 发现：继续观看横滑 + 收藏 + 媒体入口。
class _DiscoverPage extends StatefulWidget {
  const _DiscoverPage();

  @override
  State<_DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<_DiscoverPage> {
  List<WatchHistory> _history = [];
  List<Favorite> _favs = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final h = await Store.loadHistory();
    final f = await Store.loadFavorites();
    if (mounted) {
      setState(() {
        _history = h;
        _favs = f;
      });
    }
  }

  Widget _title(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
        child: Text(t,
            style:
                const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('发现')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Row(
                children: [
                  for (final (icon, label, kind) in [
                    (Icons.music_note, '音乐', MediaKind.music),
                    (Icons.menu_book, '漫画', MediaKind.comic),
                    (Icons.book, '小说', MediaKind.novel),
                  ])
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: FilledButton.tonalIcon(
                          onPressed: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => MediaHomePage(kind: kind)),
                          ),
                          icon: Icon(icon),
                          label: Text(label),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (_history.isNotEmpty) ...[
              _title('继续观看'),
              SizedBox(
                height: 210,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  itemCount: _history.take(20).length,
                  separatorBuilder: (_, __) => const SizedBox(width: 12),
                  itemBuilder: (ctx, i) {
                    final h = _history[i];
                    return GestureDetector(
                      onTap: () => _resume(context, h),
                      child: SizedBox(
                        width: 112,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                                height: 150,
                                child: _poster(context, h.pic,
                                    progress: h.progress)),
                            const SizedBox(height: 6),
                            Text(h.title,
                                maxLines: 2, overflow: TextOverflow.ellipsis),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
            if (_favs.isNotEmpty) ...[
              _title('我的收藏'),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate:
                      const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 12,
                    childAspectRatio: 0.52,
                  ),
                  itemCount: _favs.length,
                  itemBuilder: (ctx, i) {
                    final f = _favs[i];
                    return GestureDetector(
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              DetailPage(site: f.site, vod: f.toVod()),
                        ),
                      ).then((_) => _load()),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                              child: _poster(context, f.pic, fav: true)),
                          const SizedBox(height: 6),
                          Text(f.name,
                              maxLines: 2, overflow: TextOverflow.ellipsis),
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
              ),
            ],
            if (_history.isEmpty && _favs.isEmpty)
              Padding(
                padding: const EdgeInsets.all(40),
                child: Text('看过的和收藏的会出现在这里',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)),
              ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// 更多：大色块卡片（仿映匣）。
class _MorePage extends StatefulWidget {
  final void Function(int index)? onGoTab;
  const _MorePage({super.key, this.onGoTab});

  @override
  State<_MorePage> createState() => _MorePageState();
}

class _MorePageState extends State<_MorePage> {
  int _historyCount = 0;
  int _favCount = 0;
  bool _incognito = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final h = await Store.loadHistory();
    final f = await Store.loadFavorites();
    final inc = await Store.loadIncognito();
    if (mounted) {
      setState(() {
        _historyCount = h.length;
        _favCount = f.length;
        _incognito = inc;
      });
    }
  }

  Widget _card({
    required IconData icon,
    required Color iconColor,
    required String label,
    required List<Color> gradient,
    String? count,
    Widget? trailing,
    VoidCallback? onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 132,
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: gradient,
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(24),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 34, color: iconColor),
                const Spacer(),
                if (count != null)
                  Text(count,
                      style: const TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w600,
                          color: Colors.white)),
                if (trailing != null) trailing,
              ],
            ),
            const Spacer(),
            Text(label, style: const TextStyle(fontSize: 19, color: Colors.white)),
          ],
        ),
      ),
    );
  }

  void _push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page))
          .then((_) => _load());

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('更多')),
      body: GridView.count(
        crossAxisCount: 2,
        padding: const EdgeInsets.all(16),
        mainAxisSpacing: 14,
        crossAxisSpacing: 14,
        childAspectRatio: 1.28,
        children: [
          _card(
            icon: Icons.movie,
            iconColor: Colors.indigoAccent,
            label: '影视',
            gradient: const [Color(0xFF262E4A), Color(0xFF1C202A)],
            onTap: () => widget.onGoTab?.call(2),
          ),
          _card(
            icon: Icons.music_note,
            iconColor: Colors.pinkAccent,
            label: '音乐',
            gradient: const [Color(0xFF4A2436), Color(0xFF2A1E24)],
            onTap: () => _push(const MediaHomePage(kind: MediaKind.music)),
          ),
          _card(
            icon: Icons.menu_book,
            iconColor: Colors.amber,
            label: '漫画',
            gradient: const [Color(0xFF4A3A1E), Color(0xFF2A2418)],
            onTap: () => _push(const MediaHomePage(kind: MediaKind.comic)),
          ),
          _card(
            icon: Icons.book,
            iconColor: Colors.greenAccent,
            label: '小说',
            gradient: const [Color(0xFF1E4034), Color(0xFF182A24)],
            onTap: () => _push(const MediaHomePage(kind: MediaKind.novel)),
          ),
          _card(
            icon: Icons.sensors,
            iconColor: Colors.deepOrangeAccent,
            label: '直播',
            gradient: const [Color(0xFF4A2E24), Color(0xFF2A201C)],
            onTap: () => _push(const _LiveListPage()),
          ),
          _card(
            icon: Icons.headphones,
            iconColor: Colors.tealAccent,
            label: '听书',
            gradient: const [Color(0xFF1E3E3A), Color(0xFF182624)],
            onTap: () => _push(const AudiobookPage()),
          ),
          _card(
            icon: Icons.history,
            iconColor: Colors.amber,
            label: '播放历史',
            count: '$_historyCount',
            gradient: const [Color(0xFF453A22), Color(0xFF2A2618)],
            onTap: () => _push(const _HistoryPage()),
          ),
          _card(
            icon: Icons.favorite,
            iconColor: Colors.pinkAccent,
            label: '收藏',
            count: '$_favCount',
            gradient: const [Color(0xFF45262E), Color(0xFF2A1C20)],
            onTap: () => _push(const _FavoritesPage()),
          ),
          _card(
            icon: Icons.download_for_offline,
            iconColor: Colors.lightBlueAccent,
            label: '离线缓存',
            gradient: const [Color(0xFF1E3A3E), Color(0xFF182628)],
            onTap: () => _push(const OfflinePage()),
          ),
          _card(
            icon: Icons.visibility_off,
            iconColor: Colors.deepPurpleAccent,
            label: '无痕模式',
            gradient: const [Color(0xFF2E2E3A), Color(0xFF202028)],
            trailing: Switch(
              value: _incognito,
              onChanged: (v) async {
                await Store.saveIncognito(v);
                if (mounted) setState(() => _incognito = v);
              },
            ),
          ),
          _card(
            icon: Icons.campaign,
            iconColor: Colors.orangeAccent,
            label: '消息',
            gradient: const [Color(0xFF45301E), Color(0xFF2A2018)],
            onTap: () => _push(const _PlaceholderPage(
                title: '消息', message: '暂无消息。')),
          ),
          _card(
            icon: Icons.settings,
            iconColor: Colors.white70,
            label: '设置',
            gradient: const [Color(0xFF333338), Color(0xFF222226)],
            onTap: () => _push(const SettingsPage()),
          ),
        ],
      ),
    );
  }
}

class _PlaceholderPage extends StatelessWidget {
  final String title;
  final String message;
  const _PlaceholderPage({required this.title, required this.message});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: Center(
          child: Text(message, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant))),
    );
  }
}

/// 直播源列表（更多 → 直播）。
class _LiveListPage extends StatefulWidget {
  const _LiveListPage();

  @override
  State<_LiveListPage> createState() => _LiveListPageState();
}

class _LiveListPageState extends State<_LiveListPage> {
  List<Subscription> _lives = [];

  @override
  void initState() {
    super.initState();
    Store.loadLiveSources().then((l) {
      if (mounted) setState(() => _lives = l);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('直播')),
      body: _lives.isEmpty
          ? Center(
              child: Text('还没有直播源\n在点播源页添加 M3U / TXT 直播源',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)))
          : ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: _lives.length,
              itemBuilder: (ctx, i) => Card(
                child: ListTile(
                  leading: const Icon(Icons.sensors),
                  title: Text(_lives[i].name),
                  subtitle: Text(_lives[i].url,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => LivePage(source: _lives[i])),
                  ),
                ),
              ),
            ),
    );
  }
}

/// 播放历史（仿映匣：搜索框 + 分类胶囊 + 网格）。
class _HistoryPage extends StatefulWidget {
  const _HistoryPage();

  @override
  State<_HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<_HistoryPage> {
  List<WatchHistory> _all = [];
  String _query = '';
  String _filter = '全部';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final h = await Store.loadHistory();
    if (mounted) setState(() => _all = h);
  }

  @override
  Widget build(BuildContext context) {
    final list = _filter == '音乐'
        ? <WatchHistory>[]
        : _all
            .where((h) => h.title.contains(_query))
            .toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('播放历史'),
        actions: [
          IconButton(
            tooltip: '清空',
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () async {
              await Store.clearHistory();
              await _load();
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: TextField(
              decoration: InputDecoration(
                hintText: '搜索播放历史',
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
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                for (final f in ['全部', '视频', '音乐'])
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: ChoiceChip(
                      label: Text(f),
                      selected: _filter == f,
                      onSelected: (_) => setState(() => _filter = f),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('${list.length} 部影片',
                  style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ),
          ),
          Expanded(
            child: list.isEmpty
                ? Center(
                    child: Text('暂无记录',
                        style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)))
                : GridView.builder(
                    padding: const EdgeInsets.all(16),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      mainAxisSpacing: 16,
                      crossAxisSpacing: 12,
                      childAspectRatio: 0.50,
                    ),
                    itemCount: list.length,
                    itemBuilder: (ctx, i) {
                      final h = list[i];
                      return GestureDetector(
                        onTap: () => _resume(context, h),
                        onLongPress: () async {
                          await Store.removeHistory(h.url);
                          await _load();
                        },
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                                child: _poster(context, h.pic,
                                    progress: h.progress)),
                            const SizedBox(height: 6),
                            Text(h.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 15, fontWeight: FontWeight.w600)),
                            Text(h.episode,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant)),
                            Text(
                                '从 ${_fmt(h.positionSec)} 继续',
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
          ),
        ],
      ),
    );
  }

  String _fmt(int sec) =>
      '${(sec ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';
}

/// 收藏（仿映匣：分类胶囊 + 网格）。
class _FavoritesPage extends StatefulWidget {
  const _FavoritesPage();

  @override
  State<_FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<_FavoritesPage> {
  List<Favorite> _favs = [];
  String _filter = '全部';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final f = await Store.loadFavorites();
    if (mounted) setState(() => _favs = f);
  }

  @override
  Widget build(BuildContext context) {
    final list = _filter == '我喜欢的歌曲' ? <Favorite>[] : _favs;
    return Scaffold(
      appBar: AppBar(title: const Text('收藏')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Row(
              children: [
                for (final f in ['全部', '影片', '我喜欢的歌曲'])
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: ChoiceChip(
                      label: Text(f),
                      selected: _filter == f,
                      onSelected: (_) => setState(() => _filter = f),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: list.isEmpty
                ? Center(
                    child: Text('暂无收藏',
                        style: TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)))
                : GridView.builder(
                    padding: const EdgeInsets.all(16),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      mainAxisSpacing: 16,
                      crossAxisSpacing: 12,
                      childAspectRatio: 0.52,
                    ),
                    itemCount: list.length,
                    itemBuilder: (ctx, i) {
                      final f = list[i];
                      return GestureDetector(
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                DetailPage(site: f.site, vod: f.toVod()),
                          ),
                        ).then((_) => _load()),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                                child: _poster(context, f.pic, fav: true)),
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
          ),
        ],
      ),
    );
  }
}
