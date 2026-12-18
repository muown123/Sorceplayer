import 'dart:ui';

import 'package:flutter/material.dart';
import '../widgets/responsive.dart';

import '../models/models.dart';
import '../services/favorites.dart';
import '../services/media_sources.dart';
import '../services/plugin_registry.dart';
import '../services/store.dart';
import 'audiobook_page.dart';
import 'detail_page.dart';
import 'home_page.dart';
import 'library_pages.dart';
import 'live_page.dart';
import 'media_pages.dart';
import 'offline_page.dart';
import 'plugin_page.dart';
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

class _ShellPageState extends State<ShellPage> with WidgetsBindingObserver {
  int _index = 2; // 默认点播源，保持老习惯

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 插件自动更新：启动静默检查（6 小时节流在注册表内）
    PluginRegistry.maybeAutoCheck();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PluginRegistry.maybeAutoCheck();
    }
  }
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
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 毛玻璃底栏配色：半透明底 + 细亮边，深浅色各一套。
    final glassColor =
        dark ? const Color(0x8C1C1C1F) : const Color(0x8CFFFFFF);
    final glassBorder =
        dark ? Colors.white.withValues(alpha: 0.14) : Colors.white.withValues(alpha: 0.65);
    final selectedPill =
        dark ? Colors.white.withValues(alpha: 0.14) : Colors.black.withValues(alpha: 0.07);
    final fg = dark ? Colors.white : const Color(0xFF1C1C1F);
    final fgDim = dark ? Colors.white60 : Colors.black45;
    return Scaffold(
      // 内容延伸到底栏下方，毛玻璃才有东西可透。
      extendBody: true,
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
        top: false,
        // 不吃底部安全区（约34），否则胶囊被顶得太高挡内容；
        // 靠 margin 离底约24悬浮，home 指示条在胶囊下方不冲突。
        bottom: false,
        child: _barCollapsed
            ? Align(
                alignment: Alignment.centerLeft,
                heightFactor: 1,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 0, 24),
                  child: GestureDetector(
                    onTap: () => setState(() => _barCollapsed = false),
                    child: ClipOval(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                        child: Container(
                          width: 50,
                          height: 50,
                          decoration: BoxDecoration(
                            color: glassColor,
                            shape: BoxShape.circle,
                            border: Border.all(color: glassBorder),
                          ),
                          child: Icon(Icons.grid_view_rounded,
                              size: 22, color: fg),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            : Container(
                // 收窄一丢丢：左右边距 14→20、上下 6/10→4/8。
                margin: EdgeInsets.fromLTRB(
                    isWide(context)
                        ? (MediaQuery.sizeOf(context).width - 640) / 2
                        : 20,
                    4,
                    isWide(context)
                        ? (MediaQuery.sizeOf(context).width - 640) / 2
                        : 20,
                    24),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(32),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 5),
                      decoration: BoxDecoration(
                        color: glassColor,
                        borderRadius: BorderRadius.circular(32),
                        border: Border.all(color: glassBorder),
                      ),
                      child: Row(
                        children: [
                          for (var i = 0; i < _tabs.length; i++)
                            Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => setState(() {
                                  _barCollapsed = false;
                                  _index = i;
                                  if (i == 4) _moreTick++; // 更多页计数刷新
                                }),
                                child: Container(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 6),
                                  decoration: BoxDecoration(
                                    color: _index == i
                                        ? selectedPill
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(26),
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(_tabs[i].$1,
                                          size: 23,
                                          color: _index == i ? fg : fgDim),
                                      const SizedBox(height: 1),
                                      Text(_tabs[i].$2,
                                          style: TextStyle(
                                              fontSize: 10.5,
                                              color:
                                                  _index == i ? fg : fgDim)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

Widget _poster(BuildContext context, String pic,
    {double progress = -1, bool fav = false, IconData icon = Icons.movie_outlined}) {
  return Stack(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: pic.isEmpty
            ? Container(
                color: const Color(0xFF2A2A2E),
                child: Center(
                    child: Icon(icon, color: Colors.white38, size: 36)),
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

IconData _favIcon(String kind) => switch (kind) {
      'music' => Icons.music_note,
      'comic' => Icons.menu_book,
      'novel' => Icons.book,
      'audiobook' => Icons.headphones,
      'live' => Icons.live_tv,
      _ => Icons.movie_outlined,
    };

/// 收藏点开按 kind 跳转：影片详情 / 歌曲播放 / 漫画小说听书详情 / 直播播放。
Future<void> _openFav(BuildContext context, FavEntry f) async {
  Widget? page;
  final e = f.media;
  switch (f.kind) {
    case 'video':
      if (f.video != null) {
        page = DetailPage(site: f.video!.site, vod: f.video!.toVod());
      }
    case 'live':
      final url = '${e?['url'] ?? e?['itemId'] ?? ''}';
      if (url.isNotEmpty) {
        page = PlayerPage(title: f.title, url: url, record: false);
      }
    case 'music':
      if (e != null && e['plugin'] is Map && e['track'] is Map) {
        page = MusicPlayerPage(
          plugin:
              MediaPlugin.fromJson((e['plugin'] as Map).cast<String, dynamic>()),
          tracks: [(e['track'] as Map).cast<String, dynamic>()],
          index: 0,
        );
      }
    default: // comic / novel / audiobook
      if (e != null && e['plugin'] is Map) {
        final plugin =
            MediaPlugin.fromJson((e['plugin'] as Map).cast<String, dynamic>());
        page = MediaDetailPage(
          kind: switch (f.kind) {
            'comic' => MediaKind.comic,
            'audiobook' when plugin.format == 'ctts' => MediaKind.audiobook,
            _ => MediaKind.novel,
          },
          plugin: plugin,
          item: MediaItem(
            id: '${e['itemId'] ?? ''}',
            title: f.title,
            cover: f.cover,
          ),
          audiobook: f.kind == 'audiobook',
        );
      }
  }
  if (page == null) {
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这条收藏信息不完整，无法打开')));
    return;
  }
  await Navigator.push(context, MaterialPageRoute(builder: (_) => page!));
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
                    // 底部留白：底栏高+边距，滑到底最后一行不被遮。
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 112),
                    gridDelegate:
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: posterColumns(context),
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
  List<FavEntry> _favs = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final h = await Store.loadHistory();
    final f = await Favorites.loadAll();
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
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: FilledButton.tonalIcon(
                        onPressed: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const AudiobookPage()),
                        ),
                        icon: const Icon(Icons.headphones),
                        label: const Text('听书'),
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
                      SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: posterColumns(context),
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 12,
                    childAspectRatio: 0.52,
                  ),
                  itemCount: _favs.length,
                  itemBuilder: (ctx, i) {
                    final f = _favs[i];
                    return GestureDetector(
                      onTap: () => _openFav(context, f).then((_) => _load()),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                              child: _poster(context, f.cover,
                                  fav: true, icon: _favIcon(f.kind))),
                          const SizedBox(height: 6),
                          Text(f.title,
                              maxLines: 2, overflow: TextOverflow.ellipsis),
                          Text(f.subtitle,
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
            const SizedBox(height: 100),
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
    final f = await Favorites.loadAll();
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
          // 玻璃感：细亮边 + 柔和投影，不上 blur 保性能。
          border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.18),
              blurRadius: 16,
              offset: const Offset(0, 6),
            ),
          ],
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
        crossAxisCount: cardColumns(context),
        padding: centeredPadding(context, maxWidth: 980),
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
            icon: Icons.bookmark_border,
            iconColor: Colors.tealAccent,
            label: '待看',
            gradient: const [Color(0xFF1E3E3A), Color(0xFF182624)],
            onTap: () => _push(const WatchlistPage()),
          ),
          _card(
            icon: Icons.calendar_month_outlined,
            iconColor: Colors.lightGreenAccent,
            label: '追剧',
            gradient: const [Color(0xFF2A4020), Color(0xFF1E2A18)],
            onTap: () => _push(const FollowPage()),
          ),
          _card(
            icon: Icons.bar_chart,
            iconColor: Colors.cyanAccent,
            label: '观影统计',
            gradient: const [Color(0xFF1E3440), Color(0xFF182228)],
            onTap: () => _push(const StatsPage()),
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
            icon: Icons.extension,
            iconColor: Colors.limeAccent,
            label: '插件',
            gradient: const [Color(0xFF33401E), Color(0xFF222A18)],
            onTap: () => _push(const PluginPage()),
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
    bool isSeries(WatchHistory h) =>
        h.episode.contains('集') || h.episode.contains('EP');
    final list = _all
        .where((h) => h.title.contains(_query))
        .where((h) => switch (_filter) {
              '剧集' => isSeries(h),
              '电影' => !isSeries(h),
              _ => true,
            })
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
                for (final f in ['全部', '剧集', '电影'])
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
                        SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: posterColumns(context),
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
                                '${_dateLabel(h.updatedAtMs)} · 从 ${_fmt(h.positionSec)} 继续',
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

  String _dateLabel(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '昨天';
    if (diff < 7) return '$diff 天前';
    return '${d.month}/${d.day}';
  }
}

/// 收藏（仿映匣：分类页签横向滚动 + 网格，长按取消收藏）。
class _FavoritesPage extends StatefulWidget {
  const _FavoritesPage();

  @override
  State<_FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<_FavoritesPage> {
  List<FavEntry> _favs = [];
  bool _loading = true;

  /// all / video / music / comic / novel / audiobook / live
  String _filter = 'all';

  static const _tabs = [
    ('all', '全部'),
    ('video', '影片'),
    ('music', '音乐'),
    ('comic', '漫画'),
    ('novel', '小说'),
    ('audiobook', '听书'),
    ('live', '直播'),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final f = await Favorites.loadAll();
    if (mounted) {
      setState(() {
        _favs = f;
        _loading = false;
      });
    }
  }

  Future<void> _remove(FavEntry f) async {
    await Favorites.remove(f);
    await _load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已取消收藏「${f.title}」')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final list =
        _filter == 'all' ? _favs : _favs.where((f) => f.kind == _filter).toList();
    final emptyLabel = _filter == 'all'
        ? '暂无收藏'
        : '暂无${FavEntry.labelOf(_filter)}收藏';
    return Scaffold(
      appBar: AppBar(title: const Text('收藏')),
      body: Column(
        children: [
          SizedBox(
            height: 52,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              children: [
                for (final (kind, label) in _tabs)
                  Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: ChoiceChip(
                      label: Text(label),
                      selected: _filter == kind,
                      onSelected: (_) => setState(() => _filter = kind),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : list.isEmpty
                    ? Center(
                        child: Text(emptyLabel,
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant)))
                    : GridView.builder(
                        padding: const EdgeInsets.all(16),
                        gridDelegate:
                            SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: posterColumns(context),
                          mainAxisSpacing: 16,
                          crossAxisSpacing: 12,
                          childAspectRatio: 0.52,
                        ),
                        itemCount: list.length,
                        itemBuilder: (ctx, i) {
                          final f = list[i];
                          return GestureDetector(
                            onTap: () =>
                                _openFav(context, f).then((_) => _load()),
                            onLongPress: () => _remove(f),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                    child: _poster(context, f.cover,
                                        fav: true, icon: _favIcon(f.kind))),
                                const SizedBox(height: 6),
                                Text(f.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600)),
                                Text(
                                    _filter == 'all'
                                        ? '${FavEntry.labelOf(f.kind)}${f.subtitle.isEmpty ? '' : ' · ${f.subtitle}'}'
                                        : f.subtitle,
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
