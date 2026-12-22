import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import '../widgets/responsive.dart';
import '../widgets/glass.dart';
import '../widgets/library_entries.dart';
import '../widgets/confirm_delete.dart';

import '../models/models.dart';
import '../services/bottom_bar.dart';
import '../services/cloud_drives.dart';
import '../services/emby_spider.dart';
import '../services/library_instances.dart';
import '../services/cover_image.dart';
import '../services/discover_layout.dart';
import '../services/favorites.dart';
import '../services/icon_library.dart';
import '../services/live.dart';
import '../services/media_sources.dart';
import '../services/offline.dart';
import '../services/plugin_registry.dart';
import '../services/site_cache.dart';
import '../services/source_check_schedule.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'audiobook_page.dart';
import 'deep_link_page.dart';
import 'cloud_drive_page.dart';
import 'detail_page.dart';
import 'emby_add_page.dart';
import 'extra_drive_page.dart';
import 'guangya_page.dart';
import 'local_media_page.dart';
import 'discover_edit_page.dart';
import 'emby_page.dart';
import 'group_picker.dart';
import 'home_page.dart';
import 'html_page.dart';
import 'library_pages.dart';
import 'live_page.dart';
import 'media_pages.dart';
import 'my_page.dart';
import 'offline_page.dart';
import 'plugin_page.dart';
import 'player_page.dart';
import 'search_page.dart';
import 'settings_page.dart';
import 'site_page.dart';

/// 主框架：底部悬浮毛玻璃胶囊五栏
/// 首页（左上选源+轮播+分类+分区编排，融合 Rex 首页）/ 点播源 /
/// 资源库（Emby/Jellyfin 独立分类，不进点播源）/ 搜索 / 更多。
/// 原「现在观看」「发现」已并入首页（继续观看是首页分区之一）。
/// 路由观察：从详情/播放等页面返回外壳时恢复底栏显示。
/// main.dart 把它挂到 MaterialApp.navigatorObservers。
final shellRouteObserver = RouteObserver<PageRoute<dynamic>>();

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage>
    with WidgetsBindingObserver, RouteAware {
  // 当前栏 id（自定义底栏可隐藏/排序，页面本体仍按固定顺序放 IndexedStack，
  // 保住各页状态不因改底栏重建）。
  // 初始先按已加载的配置（热重启/二次进入时 notifier 已有值），
  // 冷启动配置异步读回后在 initState 里再对齐到默认启动页。
  String _tabId = BottomBarSettings.notifier.value.defaultTab;
  // 用户手动切过栏后，迟到的配置读回不再把页面拽回默认页。
  bool _userSwitched = false;
  int get _index => BottomBarConfig.defaultOrder.indexOf(_tabId);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    BottomBarSettings.load().then((config) {
      if (mounted && !_userSwitched && _tabId != config.defaultTab) {
        setState(() => _tabId = config.defaultTab);
      }
    });
    BottomBarSettings.notifier.addListener(_onBarConfigChanged);
    // 插件自动更新：启动静默检查（6 小时节流在注册表内）
    PluginRegistry.maybeAutoCheck();
    // 源自动检测：设置里开了才跑，到期判断在调度内，默认关。
    SourceCheckSchedule.maybeRun(coldStart: true);
  }

  /// 底栏配置变了：当前栏被隐藏就切到第一个显示的栏，不停在无入口的页面。
  void _onBarConfigChanged() {
    final config = BottomBarSettings.notifier.value;
    if (mounted && config.hidden.contains(_tabId)) {
      setState(() => _tabId = config.visible.first);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute<dynamic>) {
      shellRouteObserver.subscribe(this, route);
    }
  }

  /// 底栏恢复显示并取消待收计时（返回页面/切栏/回前台共用）。
  void _showBar() {
    _collapseTimer?.cancel();
    _collapseTimer = null;
    if (mounted && _barCollapsed) {
      setState(() => _barCollapsed = false);
    }
  }

  @override
  void didPushNext() {
    // 进了别的页面：取消待收计时，别在详情页里把底栏收掉，
    // 否则返回时没上滑底栏却已收起。
    _collapseTimer?.cancel();
    _collapseTimer = null;
  }

  @override
  void didPopNext() {
    // 从别的页面返回：底栏默认不收起，保持显示。
    _showBar();
  }

  @override
  void dispose() {
    shellRouteObserver.unsubscribe(this);
    _collapseTimer?.cancel();
    BottomBarSettings.notifier.removeListener(_onBarConfigChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PluginRegistry.maybeAutoCheck();
      SourceCheckSchedule.maybeRun(coldStart: false);
      _showBar(); // 回前台底栏默认显示
    }
  }
  // 各栏重置计数：底栏点哪个就把哪栏的 key 换掉重建，
  // 回到该栏最开始页面（如资源库已进服内，点资源库回服务器列表；
  // 首页/点播源回顶部、搜索清词条结果、更多回根页）。
  // 只重置被点的那栏，其余栏状态保留到它被点时再重置。
  final Map<String, int> _tabTicks = {};
  bool _barCollapsed = false; // 滑动时收起底栏（仿映匣）

  /// 切到某栏并回到它的最开始页面（底栏点选、更多页快捷入口共用）。
  void _goTab(String id) {
    setState(() {
      _userSwitched = true;
      _collapseTimer?.cancel();
      _collapseTimer = null;
      _barCollapsed = false;
      _tabId = id;
      _tabTicks[id] = (_tabTicks[id] ?? 0) + 1;
    });
  }
  Timer? _collapseTimer; // 上滑收起延迟 0.3 秒，防误收

  static const _tabs = {
    'home': (Icons.home_rounded, '首页'),
    'sources': (Icons.grid_view_rounded, '点播源'),
    'library': (Icons.dns_rounded, '资源库'),
    'search': (Icons.search, '搜索'),
    'mine': (Icons.account_circle, '我的'),
    'more': (Icons.more_horiz, '更多'),
  };

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 毛玻璃底栏（加强版）：blur 30 + 底色不透明度约七成 +
    // 更亮的描边 + 外阴影，透得出底下海报又不糊字。
    // 文字/图标加深：深色主题用近纯白（未选中也不发灰），
    // 浅色主题用近纯黑，未选中 alpha 0.72 而非原来的 0.45。
    final glassColor =
        dark ? const Color(0xB31C1C1F) : const Color(0xBFFFFFFF);
    final glassBorder = dark
        ? Colors.white.withValues(alpha: 0.28)
        : Colors.white.withValues(alpha: 0.9);
    // Rex 式底栏：选中用强调色 + 淡色胶囊，未选中中性灰白，
    // 不再整栏纯白靠字重区分。
    final accent = Theme.of(context).colorScheme.primary;
    final selectedPill = accent.withValues(alpha: dark ? 0.20 : 0.14);
    final fg = dark ? Colors.white : const Color(0xFF111114);
    final fgDim = dark
        ? Colors.white.withValues(alpha: 0.82)
        : Colors.black.withValues(alpha: 0.72);
    // 自定义底栏：设置里改显示/隐藏/排序后即时重绘。
    return ValueListenableBuilder<BottomBarConfig>(
      valueListenable: BottomBarSettings.notifier,
      builder: (context, barConfig, _) => Scaffold(
      // 内容延伸到底栏下方，毛玻璃才有东西可透。
      extendBody: true,
      body: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n.metrics.axis == Axis.vertical &&
              n is ScrollUpdateNotification) {
            final d = n.scrollDelta ?? 0;
            // 只有手指真上滑（dragDetails 非空）才收起；
            // 程序滚动/位置恢复/列表重建的位移不算上滑，不收。
            if (n.dragDetails != null &&
                d > 6 &&
                n.metrics.pixels > 80 &&
                !_barCollapsed) {
              // 上滑延迟 0.3 秒再收：短滑/误触后下滑可取消，
              // 持续上滑不重置计时，到点照常收起。
              _collapseTimer ??= Timer(
                  const Duration(milliseconds: 300), () {
                _collapseTimer = null;
                // 已进别的页面（路由非当前）就不收，返回时保持显示。
                if (mounted &&
                    !_barCollapsed &&
                    (ModalRoute.of(context)?.isCurrent ?? true)) {
                  setState(() => _barCollapsed = true);
                }
              });
            } else if (d < -6 || n.metrics.pixels <= 0) {
              // 下滑/回顶：取消待收并即时恢复
              _collapseTimer?.cancel();
              _collapseTimer = null;
              if (_barCollapsed) setState(() => _barCollapsed = false);
            }
          }
          return false;
        },
        // 追剧提醒浮在顶部，不占布局；否则外壳 SafeArea 与各页
        // AppBar/SafeArea 重复吃状态栏高度，标题上方多出一大截空白。
        child: Stack(
          children: [
            Positioned.fill(
              child: IndexedStack(
        index: _index,
        children: [
          _HomePage(
              key: ValueKey('home-${_tabTicks['home'] ?? 0}'),
              active: _index == 0),
          HomePage(key: ValueKey('sources-${_tabTicks['sources'] ?? 0}')),
          EmbyPage(
              key: ValueKey('library-${_tabTicks['library'] ?? 0}'),
              active: _index == 2,
              embedded: true),
          SearchPage(key: ValueKey('search-${_tabTicks['search'] ?? 0}')),
          MyPage(key: ValueKey('mine-${_tabTicks['mine'] ?? 0}')),
          _MorePage(
            key: ValueKey('more-${_tabTicks['more'] ?? 0}'),
            // i 是固定顺序下标（1 点播源 / 2 资源库）；该栏被用户隐藏时
            // 也照常跳过去（快捷入口是明确意图），底栏只是没有选中态。
            // 同样回到该栏最开始页面。
            onGoTab: (i) => _goTab(BottomBarConfig.defaultOrder[i]),
          ),
        ],
              ),
            ),
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: TrackReminderBanner(),
              ),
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
                        filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
                        child: Container(
                          width: 50,
                          height: 50,
                          decoration: BoxDecoration(
                            color: glassColor,
                            shape: BoxShape.circle,
                            border: Border.all(color: glassBorder, width: 1),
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
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(32),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black
                          .withValues(alpha: dark ? 0.45 : 0.18),
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(32),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 30, sigmaY: 30),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 5),
                      decoration: BoxDecoration(
                        color: glassColor,
                        borderRadius: BorderRadius.circular(32),
                        border: Border.all(color: glassBorder, width: 1),
                      ),
                      child: Row(
                        children: [
                          for (final id in barConfig.visible)
                            Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                // 点哪个回哪个自己的最开始页面
                                //（不是回 App 首页），已在该栏也重置。
                                onTap: () => _goTab(id),
                                child: Container(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 6),
                                  decoration: BoxDecoration(
                                    color: _tabId == id
                                        ? selectedPill
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(26),
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(_tabs[id]!.$1,
                                          size: 24,
                                          color: _tabId == id ? accent : fgDim),
                                      const SizedBox(height: 1),
                                      Text(_tabs[id]!.$2,
                                          style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: _tabId == id
                                                  ? FontWeight.w700
                                                  : FontWeight.w600,
                                              color: _tabId == id
                                                  ? accent
                                                  : fgDim)),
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
      ),
    );
  }
}

Widget _poster(BuildContext context, String pic,
    {double progress = -1,
    bool fav = false,
    bool badge = true,
    IconData icon = Icons.movie_outlined,
    String videoUrl = '',
    int cacheWidth = 540,
    Map<String, String> headers = const {}}) {
  final placeholder = Container(
    color: const Color(0xFF2A2A2E),
    child: Center(child: Icon(icon, color: Colors.white38, size: 36)),
  );
  return Stack(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: pic.isEmpty
            ? placeholder
            // 全部走 CoverImage：磁盘缓存/地址规范化/防盗链重试/
            // 限解码尺寸。旧实现无头封面走 Image.network 全尺寸
            // 解码且每次重下，是首页封面慢/不出的大头。
            : CoverImage(
                    url: pic,
                    // 封面假地址/404 时从首集直链截帧（瑟瑟.db）
                    videoUrl: videoUrl,
                    headers: headers,
                    cacheWidth: cacheWidth,
                    width: double.infinity,
                    height: double.infinity,
                    placeholder: placeholder,
                  ),
      ),
      // 小缩略图（宽幅/排行榜行）关掉爱心角标，免得占满封面。
      if (badge)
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
          title: h.title,
          episode: h.episode,
          url: h.url,
          pic: h.pic,
          sourceName: h.sourceName,
          historyKind: h.kind),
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
        page = PlayerPage(
            title: f.title,
            url: url,
            record: false,
            sourceName: f.sourceName,
            historyKind: 'live',
            lines: [
              ('线路1', [(f.title, url)])
            ],
            resolver: (line, ep, raw) => LiveParser.resolvePlay(raw));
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
  if (f.kind == 'live') {
    final url = '${e?['url'] ?? e?['itemId'] ?? ''}';
    if (url.isNotEmpty) {
      await Store.upsertHistory(WatchHistory(
        title: f.title,
        url: url,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        kind: 'live',
        sourceName: f.sourceName,
      ));
    }
  }
  if (!context.mounted) return;
  await Navigator.push(context, MaterialPageRoute(builder: (_) => page!));
}

/// 首页条目：各数据源统一成一种卡片数据，四种样式共用渲染。
class _DiscoverItem {
  final String title;
  final String subtitle;
  final String pic;
  final Map<String, String> picHeaders;

  /// 首集直链：封面假地址时截帧兜底（瑟瑟.db）。
  final String videoUrl;

  /// 观看进度 0~1，-1 不显示。
  final double progress;
  final bool fav;
  final IconData icon;
  final VoidCallback onTap;

  const _DiscoverItem({
    required this.title,
    this.subtitle = '',
    this.pic = '',
    this.picHeaders = const {},
    this.videoUrl = '',
    this.progress = -1,
    this.fav = false,
    this.icon = Icons.movie_outlined,
    required this.onTap,
  });
}

/// 首页（融合 Rex 首页 + 截图式首页）：左上角选源胶囊、
/// 3D 轮播、分类胶囊，其下按分区编排渲染
/// （services/discover_layout.dart，含继续观看/收藏/待看），
/// 右上角进编辑页拖动排序/增删/改标题/换样式/显隐。
/// 空分区、隐藏分区、站点分区拉取失败都不占位、不白屏。
class _HomePage extends StatefulWidget {
  /// 是否当前 tab：IndexedStack 会预建所有页，首页源（可能是
  /// JS 插件站）只在首页可见时才拉，避免启动即执行插件。
  final bool active;
  const _HomePage({super.key, this.active = false});

  @override
  State<_HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<_HomePage> {
  List<DiscoverSection> _sections = [];
  List<WatchHistory> _history = [];
  List<FavEntry> _favs = [];
  List<Favorite> _watchlist = [];

  /// 站点分区数据：sectionId -> (站点, 影片列表)。
  /// 拉取失败/为空的分区不入表，渲染时整栏隐藏。
  Map<String, (Site, List<Vod>)> _siteData = {};

  /// _siteData 每栏对应的分区签名（数据源|subUrl|categoryId）：
  /// 编辑页改了分类/服务器后旧数据立刻失效，不串栏显示。
  final Map<String, String> _siteDataSig = {};
  bool _loaded = false;
  bool _siteLoading = false;

  // 首页三栏开关（编辑页设置，默认全开；关了整栏不显示）。
  bool _showContinueWatching = true;
  bool _showFavorites = true;
  bool _showWatchlist = true;

  // 渐进加载代次：新一轮 _loadSiteSections / 首页源切换后，
  // 旧一轮迟到的结果直接丢弃，不覆盖新数据。
  int _siteLoadGen = 0;
  int _homeLoadGen = 0;

  // ---- 首页源（左上角胶囊切换订阅/站点，截图式首页）----
  List<Subscription> _subs = [];
  Subscription? _homeSub;
  Site? _homeSite;
  List<Category> _homeCats = [];
  List<Vod> _homeVods = [];
  final Map<String, List<Vod>> _catVods = {};
  String? _homeCatId; // null = 最新（站点首页）
  bool _homeLoading = false;
  String? _homeError;

  /// 首页/分类加载满 5 秒提示继续等待（总上限 15 秒）。
  bool _homeSlowHint = false;

  void _onHomeSlow() {
    if (mounted && _homeLoading && !_homeSlowHint) {
      setState(() => _homeSlowHint = true);
    }
  }
  bool _homeTried = false;
  final _carousel = PageController(viewportFraction: 0.58);
  double _carouselPage = 0;
  Timer? _carouselTimer;

  // 站点分区结果内存缓存 5 分钟：从详情/收藏返回、切 tab 回来
  // 不重复拉站；下拉刷新强制重拉。
  static final _siteCache =
      <String, ({Site site, List<Vod> vods, DateTime at})>{};
  static const _siteCacheTtl = Duration(minutes: 5);

  @override
  void initState() {
    super.initState();
    _carousel.addListener(() {
      if (_carousel.hasClients) {
        setState(() => _carouselPage = _carousel.page ?? 0);
      }
    });
    // 轮播自动翻页：只在首页可见时推进，手动滑动后从新页继续。
    _carouselTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!widget.active || !_carousel.hasClients) return;
      final n = _carouselItems.length;
      if (n < 2) return;
      final next = ((_carousel.page ?? 0).round() + 1) % n;
      _carousel.animateToPage(next,
          duration: const Duration(milliseconds: 700),
          curve: Curves.easeInOutCubic);
    });
    _load();
  }

  @override
  void didUpdateWidget(_HomePage old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) _ensureHomeLoaded();
  }

  @override
  void dispose() {
    _carouselTimer?.cancel();
    _carousel.dispose();
    super.dispose();
  }

  /// 首页可见才拉首页源；没选过源就不拉，轮播用本地数据兜底。
  void _ensureHomeLoaded() {
    if (_homeTried || _homeSite == null) return;
    _homeTried = true;
    _loadHomeSource();
  }

  Future<void> _load({bool forceSite = false}) async {
    final sections = await DiscoverLayout.load();
    final subs = await Store.loadSubscriptions();
    await _restoreHomeSource(subs);
    final h = await Store.loadHistory();
    final f = await Favorites.loadAll();
    final w = await Store.loadWatchlist();
    var showContinue = true;
    var showFavorites = true;
    var showWatchlist = true;
    try {
      final toggles = await DiscoverLayout.loadHomeToggles();
      showContinue = toggles.continueWatching;
      showFavorites = toggles.favorites;
      showWatchlist = toggles.watchlist;
    } catch (_) {
      // 开关读不到按默认全开，不拖垮首页。
    }
    if (!mounted) return;
    setState(() {
      _sections = sections;
      _subs = subs.where((e) => e.enabled).toList()
        ..sort((a, b) => (b.pinned ? 1 : 0).compareTo(a.pinned ? 1 : 0));
      _history = h;
      _favs = f;
      _watchlist = w;
      _showContinueWatching = showContinue;
      _showFavorites = showFavorites;
      _showWatchlist = showWatchlist;
      _loaded = true;
      _siteLoading = sections.any((s) =>
          s.visible &&
          (s.source == DiscoverSource.siteCategory ||
              s.source == DiscoverSource.embyLibrary));
    });
    if (widget.active) _ensureHomeLoaded();
    await _loadSiteSections(sections, force: forceSite);
  }

  static const _homeSourceKey = 'home_source_v1';

  /// 恢复上次选的首页源（只恢复选择，不拉数据；拉取等首页可见）。
  Future<void> _restoreHomeSource(List<Subscription> subs) async {
    if (_homeSite != null) return;
    try {
      final list = await Store.loadJsonList(_homeSourceKey);
      if (list.isEmpty) return;
      final m = list.first;
      final subUrl = '${m['subUrl'] ?? ''}';
      final siteJson = m['site'];
      if (siteJson is! Map) return;
      var site = Site.fromJson(siteJson.cast<String, dynamic>());
      // Emby 服务器（type9）没有订阅、subUrl 为空：快照本身
      // 就是完整站点（key/api 都是服务器地址），直接恢复，
      // 别拿空 subUrl 去查订阅缓存把 site 弄丢。
      if (subUrl.isNotEmpty && site.type != 9) {
        // 快照大 ext 被剥过：凭订阅缓存找回完整站点。
        final hit = _matchSite(await TvBox.cachedSites(subUrl), site);
        if (hit != null) site = hit;
      }
      _homeSite = site;
      _homeSub = subUrl.isEmpty
          ? null
          : subs.where((e) => e.url == subUrl).firstOrNull;
    } catch (_) {}
  }

  Future<void> _saveHomeSource() async {
    final site = _homeSite;
    if (site == null) return;
    final json = site.toJson();
    final ext = json['ext'];
    if (ext is String && ext.length > 2000) json['ext'] = null;
    try {
      await Store.saveJsonList(_homeSourceKey, [
        {
          'subUrl': _homeSub?.url ?? '',
          'subName': _homeSub?.name ?? '',
          'site': json,
        }
      ]);
    } catch (_) {}
  }

  /// 拉首页源首页：spiderForAsync 已分发 type5/6/7 插件、
  /// type8 Rex 模块、type9 Emby，其余走 TvBox CMS，
  /// 选哪类源首页（轮播/分类胶囊/最新分区）就切到哪类。
  /// force = 用户刚切换了源：旧源还在拉也立刻开拉新源，
  /// 旧结果凭代次丢弃，不覆盖新源内容。
  Future<void> _loadHomeSource({bool force = false}) async {
    final site = _homeSite;
    if (site == null || (_homeLoading && !force)) return;
    if (site.type == 13) {
      // 旧版可能把 HTML 存成了首页源：不拉 CMS，给明确提示。
      setState(() {
        _homeLoading = false;
        _homeError = 'HTML 网页源没有首页内容，点左上角换一个源，或到点播源里打开它';
      });
      return;
    }
    final gen = ++_homeLoadGen;
    // SiteCache 先上屏：切回上次的源/重启进首页直接出
    // 轮播与最新，不再整页等一轮网络；新鲜期内不请求，
    // 过期后台刷新（代次守卫，旧源结果不覆盖新源）。
    final hit = await SiteCache.peekHome(site);
    if (!mounted || gen != _homeLoadGen) return;
    if (hit != null) {
      setState(() {
        _homeCats = hit.cats;
        _homeVods = hit.vods;
        _catVods.clear();
        _homeCatId = null;
        _homeLoading = false;
        _homeError = null;
      });
      if (_carousel.hasClients) _carousel.jumpToPage(0);
      if (SiteCache.isFresh(hit.at, SiteCache.homeFresh)) return;
    } else {
      setState(() {
        _homeLoading = true;
        _homeError = null;
        _homeSlowHint = false;
      });
    }
    try {
      // 5 秒提示继续等待、15 秒封顶在 SiteCache 内统一。
      final (cats, vods) =
          await SiteCache.fetchHome(site, onSlow: _onHomeSlow);
      if (!mounted || gen != _homeLoadGen) return;
      setState(() {
        _homeCats = cats;
        _homeVods = vods;
        _catVods.clear();
        _homeCatId = null;
        _homeLoading = false;
        _homeSlowHint = false;
        _homeError = null;
      });
      if (_carousel.hasClients) _carousel.jumpToPage(0);
    } catch (e) {
      if (!mounted || gen != _homeLoadGen) return;
      setState(() {
        _homeLoading = false;
        _homeSlowHint = false;
        // 已有缓存内容时后台刷新失败不报错，保留旧内容。
        if (_homeVods.isEmpty) {
          _homeError = '首页源加载失败（$e），下拉刷新重试或点左上角换一个源';
        }
      });
    }
  }

  Future<void> _pickCategory(Category? cat) async {
    if (cat == null) {
      setState(() => _homeCatId = null);
      return;
    }
    setState(() => _homeCatId = cat.id);
    if (_catVods.containsKey(cat.id) || _homeSite == null) return;
    setState(() {
      _homeLoading = true;
      _homeSlowHint = false;
      _homeError = null;
    });
    try {
      final site = _homeSite!;
      final hit = await SiteCache.peekCategory(site, cat.id);
      final vods = (hit != null &&
              SiteCache.isFresh(hit.at, SiteCache.homeFresh))
          ? hit.vods
          : await SiteCache.fetchCategory(site, cat.id, 1,
              onSlow: _onHomeSlow);
      if (!mounted) return;
      setState(() {
        _catVods[cat.id] = vods;
        _homeLoading = false;
        _homeSlowHint = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        // 失败不占位：再点该分类胶囊即可重试（以前存空
        // 列表，containsKey 挡住重试，只能干等）。
        _catVods.remove(cat.id);
        _homeLoading = false;
        _homeSlowHint = false;
        _homeError = '分类「${cat.name}」加载失败（$e），再点该分类重试';
      });
    }
  }

  List<Vod> get _homeList =>
      _homeCatId == null ? _homeVods : (_catVods[_homeCatId] ?? const []);

  /// 左上角源选择（按点播源界面组织，不平铺所有源）：
  /// 顶部 chips 分「源 / 模块 / 插件 / 资源库」四组；
  /// 源/Rex/插件先展示订阅列表（按分组分段、置顶在前），
  /// 点订阅再展开该订阅内的源（按 type 过滤）；资源库展示资源库可添加的全部内容。选中源后直接进入该源页面（SitePage /
  /// Emby 服务器首页），同时设为首页源，不用二次进入。
  /// 展开订阅只 fetchSites 拉站点列表，不执行插件/Rex 首页。
  Future<void> _pickHomeSource() async {
    final subs = _subs.where((e) => e.enabled).toList();
    // Emby 服务器列表是本地存储，打开选择器时读一次即可，
    // 不联网、不执行任何插件。
    var embyServers = <EmbyServer>[];
    try {
      embyServers = await Store.loadEmbyServers();
    } catch (_) {}
    // 资源库页签：已添加实例、已登录网盘集合、AList 站点
    // （只读订阅缓存），与资源库页/Emby 胶囊菜单同一口径。
    var instances = <LibraryInstance>[];
    var shownCloudKeys = <String>{};
    var alistSites = <Site>[];
    try {
      instances = await LibraryInstances.load();
      shownCloudKeys = await loadShownLibraryCloudKeys();
      final seen = <String>{};
      final cached = await Future.wait(
          [for (final sub in subs) TvBox.cachedSites(sub.url)]);
      for (final sites in cached) {
        if (sites == null) continue;
        for (final site in sites) {
          if (site.type == 10 && seen.add(site.key)) alistSites.add(site);
        }
      }
    } catch (_) {}
    if (!mounted) return;

    const groups = ['源', '模块', '插件', '资源库'];
    bool inGroup(Site s, int g) => switch (g) {
          1 => s.type == 8,
          2 => const [5, 6, 7].contains(s.type),
          _ => !const [5, 6, 7, 8, 9].contains(s.type),
        };
    String groupEmptyHint(int g) => switch (g) {
          1 => '还没有带模块的订阅，先去点播源添加',
          2 => '还没有带插件的订阅，先去点播源添加',
          3 => '资源库还没有内容',
          _ => '还没有订阅，先去点播源添加订阅',
        };
    String typeLabel(Site s) => switch (s.type) {
          5 => 'HG 插件',
          6 => 'WeBox 插件',
          7 => 'iDuanju 插件',
          8 => '模块',
          _ => '',
        };

    // 选中即设为首页源并直接进入该源：清旧内容、存选择、
    // 后台拉新源首页（轮播/分类随之切换），同时 push 源页面，
    // 返回首页时内容已是该源，不用再点一次进入。
    void applyPick(Subscription? sub, Site site) {
      // HTML 网页站没有首页内容：选中直接打开网页，
      // 不设为首页源（设了首页只会加载失败）。
      if (site.type == 13) {
        Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => HtmlPage(title: site.name, url: site.api)),
        ).then((_) => _load());
        return;
      }
      setState(() {
        _homeSub = sub;
        _homeSite = site;
        _homeTried = true;
        _homeVods = [];
        _homeCats = [];
        _catVods.clear();
        _homeCatId = null;
        _homeError = null;
      });
      _saveHomeSource();
      _loadHomeSource(force: true);
      if (site.type == 9) {
        Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => EmbyPage(initialServer: site.api)),
        ).then((_) => _load());
      } else {
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => SitePage(site: site)),
        ).then((_) => _load());
      }
    }

    // 默认落在当前首页源所属分组，打开先看订阅列表，
    // 当前源所在订阅行带打勾。
    var group = switch (_homeSite?.type) {
      9 => 3,
      8 => 1,
      5 || 6 || 7 => 2,
      _ => 0,
    };

    final searchCtl = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        // 每订阅的站点（展开后缓存）：只用于订阅行计数/过滤
        // 与点开订阅后的源列表，界面上不跨订阅平铺。
        final sitesBySub = <String, List<Site>>{};
        final loadingSubs = <String>{};
        final failedSubs = <String>{};
        var sourceGroups = <SourceGroup>[];
        // 歌单式单源引用：与旧单字段 group 同一分组实体，
        // 分段/副标题/搜索都认（见 Store.loadGroupCounts 口径）。
        var groupMembers = <GroupMember>[];
        // 单源偏好：禁用源不进选择器，分组名进副标题/搜索/分段。
        var sitePrefs = <String,
            ({
              bool pinned,
              bool enabled,
              String name,
              String remark,
              String group
            })>{};
        var query = '';
        var loadStarted = false;
        Subscription? openedSub;

        return StatefulBuilder(
          builder: (ctx, setSheet) {
            bool siteEnabled(Subscription sub, Site site) =>
                sitePrefs[Store.sitePrefKey(sub.url, site)]?.enabled !=
                false;
            String siteGroupOf(Subscription sub, Site site) {
              final g =
                  sitePrefs[Store.sitePrefKey(sub.url, site)]?.group ?? '';
              if (g.isNotEmpty) return g;
              for (final m in groupMembers) {
                if (m.subUrl == sub.url &&
                    m.siteKey == site.key &&
                    m.api == site.api) {
                  return m.group;
                }
              }
              return '';
            }
            List<Site> matchingSites(Subscription sub, int g) =>
                (sitesBySub[sub.url] ?? const <Site>[])
                    .where((s) => inGroup(s, g) && siteEnabled(sub, s))
                    .toList();

            Future<void> loadSub(Subscription sub,
                {bool force = false}) async {
              if (loadingSubs.contains(sub.url)) return;
              if (!force && sitesBySub.containsKey(sub.url)) return;
              loadingSubs.add(sub.url);
              failedSubs.remove(sub.url);
              if (ctx.mounted) setSheet(() {});
              try {
                var list = force
                    ? null
                    : await TvBox.cachedSites(sub.url);
                list ??= await TvBox.fetchSites(sub.url)
                    .timeout(const Duration(seconds: 15));
                sitesBySub[sub.url] = list;
              } catch (_) {
                failedSubs.add(sub.url);
              } finally {
                loadingSubs.remove(sub.url);
                if (ctx.mounted) setSheet(() {});
              }
            }

            Future<void> loadAll() async {
              sitePrefs = await Store.loadSitePrefs();
              try {
                sourceGroups = await Store.loadGroups();
                groupMembers = await Store.loadGroupMembers();
              } catch (_) {}
              if (ctx.mounted) setSheet(() {});
              // 缓存先行：有缓存的订阅立刻出计数；没缓存的
              // 4 路并发拉站点列表（只拉列表不执行插件），
              // 订阅行逐个更新，界面始终是订阅列表。
              final missing = <Subscription>[];
              for (final sub in subs) {
                final cached = await TvBox.cachedSites(sub.url);
                if (cached != null && cached.isNotEmpty) {
                  sitesBySub[sub.url] = cached;
                } else {
                  missing.add(sub);
                }
              }
              if (ctx.mounted) setSheet(() {});
              var i = 0;
              Future<void> worker() async {
                while (i < missing.length) {
                  await loadSub(missing[i++]);
                }
              }

              await Future.wait([for (var k = 0; k < 4; k++) worker()]);
            }

            if (!loadStarted) {
              loadStarted = true;
              loadAll();
            }

            final checkIcon = Icon(Icons.check_circle,
                color: Theme.of(ctx).colorScheme.primary);
            Widget emptyHint(String text) => Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(text,
                      style: TextStyle(
                          color:
                              Theme.of(ctx).colorScheme.onSurfaceVariant)),
                );
            Widget sectionHead(String text) => Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
                  child: Row(children: [
                    const Icon(Icons.folder_outlined, size: 18),
                    const SizedBox(width: 6),
                    Text(text,
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600)),
                  ]),
                );

            // ---- 一级：订阅列表（当前分区）----
            // 已知该订阅没有本分区源的才隐藏；还没展开完/
            // 加载失败的先展示（点按可重试），不误藏。
            bool subVisible(Subscription sub) {
              final known = sitesBySub.containsKey(sub.url);
              if (known &&
                  !loadingSubs.contains(sub.url) &&
                  matchingSites(sub, group).isEmpty) {
                return false;
              }
              if (query.isEmpty) return true;
              if (sub.name.toLowerCase().contains(query) ||
                  sub.remark.toLowerCase().contains(query) ||
                  sub.group.toLowerCase().contains(query)) {
                return true;
              }
              // 搜源名也能找到所属订阅（仍只展示订阅行）。
              return matchingSites(sub, group)
                  .any((s) => s.name.toLowerCase().contains(query));
            }

            Widget subTile(Subscription sub) {
              final known = sitesBySub.containsKey(sub.url);
              final count = matchingSites(sub, group).length;
              final loading = loadingSubs.contains(sub.url);
              final failed = failedSubs.contains(sub.url) && !known;
              final isCurrent = _homeSub?.url == sub.url &&
                  _homeSite != null &&
                  inGroup(_homeSite!, group);
              return ListTile(
                leading: Icon(switch (group) {
                  1 => Icons.widgets_outlined,
                  2 => Icons.extension_outlined,
                  _ => Icons.movie_filter_outlined,
                }),
                title: Text(sub.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                    [
                      if (sub.remark.isNotEmpty) sub.remark,
                      if (failed)
                        '加载失败，点按重试'
                      else if (loading || !known)
                        '正在确认…'
                      else
                        '$count 个${groups[group]}',
                      if (sub.version.isNotEmpty)
                        'v${sub.version.replaceFirst(RegExp(r'^v', caseSensitive: false), '')}',
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (isCurrent) checkIcon,
                  const Icon(Icons.chevron_right),
                ]),
                onTap: () {
                  if (failed) {
                    loadSub(sub, force: true);
                    return;
                  }
                  setSheet(() {
                    openedSub = sub;
                    query = '';
                    searchCtl.clear();
                  });
                  loadSub(sub);
                },
              );
            }

            List<Widget> subList() {
              final visible = subs.where(subVisible).toList();
              if (subs.isEmpty) return [emptyHint(groupEmptyHint(group))];
              if (visible.isEmpty) {
                final anyLoading =
                    subs.any((s) => loadingSubs.contains(s.url));
                return [
                  emptyHint(anyLoading
                      ? '正在展开订阅…'
                      : query.isNotEmpty
                          ? '没有匹配的订阅'
                          : groupEmptyHint(group))
                ];
              }
              // 与点播源一致：有分组按分组分段（未分组最后），
              // 段内保持置顶在前的既有顺序。
              if (sourceGroups.isEmpty) {
                return [for (final sub in visible) subTile(sub)];
              }
              return [
                for (final (gname, gsubs) in groupSections(
                    visible, sourceGroups, (s) => s.group)) ...[
                  sectionHead(gname),
                  for (final sub in gsubs) subTile(sub),
                ],
              ];
            }

            // ---- 二级：某订阅内的源 ----
            Widget siteTile(Subscription sub, Site site) {
              final prefGroup = siteGroupOf(sub, site);
              return ListTile(
                leading: Icon(switch (group) {
                  1 => Icons.widgets_outlined,
                  2 => Icons.extension_outlined,
                  _ => Icons.play_circle_outline,
                }),
                title: Text(site.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: [
                  if (typeLabel(site).isNotEmpty) typeLabel(site),
                  if (prefGroup.isNotEmpty) prefGroup,
                ].isEmpty
                    ? null
                    : Text(
                        [
                          if (typeLabel(site).isNotEmpty)
                            typeLabel(site),
                          if (prefGroup.isNotEmpty) prefGroup,
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                trailing: _homeSite?.key == site.key &&
                        _homeSite?.api == site.api
                    ? checkIcon
                    : null,
                onTap: () {
                  Navigator.pop(sheetCtx);
                  applyPick(sub, site);
                },
              );
            }

            List<Widget> siteList(Subscription sub) {
              final known = sitesBySub.containsKey(sub.url);
              final loading = loadingSubs.contains(sub.url);
              final failed = failedSubs.contains(sub.url) && !known;
              if (failed) {
                return [
                  emptyHint('这个订阅加载失败'),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: FilledButton(
                      onPressed: () => loadSub(sub, force: true),
                      child: const Text('重试'),
                    ),
                  ),
                ];
              }
              if (!known || loading && matchingSites(sub, group).isEmpty) {
                return [
                  const Padding(
                    padding: EdgeInsets.all(28),
                    child: Center(child: CircularProgressIndicator()),
                  )
                ];
              }
              final sites = matchingSites(sub, group)
                  .where((s) =>
                      query.isEmpty ||
                      s.name.toLowerCase().contains(query) ||
                      siteGroupOf(sub, s)
                          .toLowerCase()
                          .contains(query))
                  .toList();
              if (sites.isEmpty) {
                return [
                  emptyHint(query.isNotEmpty
                      ? '这个订阅里没有匹配的${groups[group]}'
                      : '这个订阅里没有${groups[group]}')
                ];
              }
              // 单源分了组的按分组分段，与点播源站点列表一致。
              final anySiteGroup =
                  sites.any((s) => siteGroupOf(sub, s).isNotEmpty);
              if (!anySiteGroup || sourceGroups.isEmpty) {
                return [for (final site in sites) siteTile(sub, site)];
              }
              return [
                for (final (gname, gsites) in groupSections(
                    sites,
                    sourceGroups,
                    (s) => siteGroupOf(sub, s))) ...[
                  sectionHead(gname),
                  for (final site in gsites) siteTile(sub, site),
                ],
              ];
            }

            // ---- 资源库页签：资源库可添加的全部内容 ----
            // 与资源库页/Emby 胶囊菜单同一口径：服务器点选设为
            // 首页源并直达；已登录网盘直达文件页，未登录点按
            // 添加登录（登录后在资源库展示）；9 个新接入与本地/
            // 相册/链接/AList/私密/IPTV/B站/抖音/红果直达对应页。
            void goPage(Widget page) {
              Navigator.pop(sheetCtx);
              Navigator.push(
                      context, MaterialPageRoute(builder: (_) => page))
                  .then((_) => _load());
            }

            Future<void> openInst(LibraryInstance inst,
                {bool isNew = false}) async {
              await LibraryInstances.activate(inst);
              if (!mounted) return;
              await Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => inst.isExtra
                      ? ExtraDrivePage(inst: inst)
                      : inst.isGuangya
                          ? const GuangyaPage()
                          : CloudDrivePage(kind: inst.kind!),
                ),
              );
              final loggedIn = await LibraryInstances.deactivate(inst);
              if (isNew && !loggedIn) {
                await LibraryInstances.remove(inst);
              }
              if (mounted) _load();
            }

            Future<void> addExtra(String kindId) async {
              final inst = await LibraryInstances.createExtra(kindId);
              await openInst(inst, isNew: true);
            }

            Future<void> addServer() async {
              final r = await Navigator.push<EmbyAddResult>(
                context,
                MaterialPageRoute(builder: (_) => const EmbyAddPage()),
              );
              if (r == null || !mounted) return;
              try {
                final serverName = await EmbySpider.login(
                  server: r.server,
                  username: r.username,
                  password: r.password,
                  backups: r.backups,
                );
                final name = r.name.isNotEmpty
                    ? r.name
                    : (serverName.isNotEmpty
                        ? serverName
                        : (Uri.tryParse(r.server)?.host ?? r.server));
                final old = embyServers
                    .where((e) => e.server == r.server)
                    .firstOrNull;
                final entry = (old ??
                        EmbyServer(
                            name: name, server: r.server, remark: r.remark))
                    .copyWith(name: name, remark: r.remark);
                await Store.saveEmbyServers([
                  for (final e in embyServers)
                    if (e.server != r.server) e,
                  entry,
                ]);
                await Store.saveEmbyCurrent(r.server);
                if (!mounted) return;
                applyPick(
                    null,
                    Site(
                        key: entry.server,
                        name: entry.name,
                        type: 9,
                        api: entry.server));
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text(
                          '添加失败：${EmbySpider.friendlyError(e, r.server)}')));
                }
              }
            }

            List<Widget> resourceList() {
              // (分区, 图标, 标题, 副标题, 是否当前首页源, 点按)
              final entries =
                  <(String, Widget, String, String, bool, VoidCallback)>[
                for (final server in embyServers)
                  (
                    '媒体库',
                    EmbyServerIcon(server: server),
                    server.name,
                    server.remark.isEmpty
                        ? 'Emby / Jellyfin'
                        : server.remark,
                    _homeSite?.type == 9 && _homeSite?.api == server.server,
                    () {
                      Navigator.pop(sheetCtx);
                      applyPick(
                          null,
                          Site(
                              key: server.server,
                              name: server.name,
                              type: 9,
                              api: server.server));
                    },
                  ),
                (
                  '媒体库',
                  const Icon(Icons.add_circle_outline),
                  '添加 Emby / Jellyfin 服务器',
                  '',
                  false,
                  () {
                    Navigator.pop(sheetCtx);
                    addServer();
                  },
                ),
                (
                  '媒体库',
                  const Icon(Icons.video_library_outlined),
                  '媒体库',
                  'Emby / Jellyfin / AList',
                  false,
                  () => goPage(const EmbyPage()),
                ),
                for (final kind in CloudKind.values)
                  (
                    '网盘',
                    const Icon(Icons.cloud_outlined),
                    kind.label,
                    shownCloudKeys.contains(libraryCloudKey(kind))
                        ? '已登录'
                        : '未登录，点按添加登录',
                    false,
                    () {
                      CloudDrives.markOpened(kind);
                      goPage(CloudDrivePage(kind: kind));
                    },
                  ),
                (
                  '网盘',
                  const Icon(Icons.wb_sunny_outlined),
                  '光鸭云盘',
                  shownCloudKeys.contains('guangya')
                      ? '已登录'
                      : '未登录，点按添加登录',
                  false,
                  () => goPage(const GuangyaPage()),
                ),
                for (final inst in instances)
                  (
                    '网盘',
                    const Icon(Icons.cloud_done_outlined),
                    inst.name,
                    inst.typeLabel,
                    false,
                    () {
                      Navigator.pop(sheetCtx);
                      openInst(inst);
                    },
                  ),
                for (final e in LibraryInstance.extraKindLabels.entries)
                  (
                    '添加账号',
                    const Icon(Icons.add_circle_outline),
                    '添加 ${e.value}',
                    '',
                    false,
                    () {
                      Navigator.pop(sheetCtx);
                      addExtra(e.key);
                    },
                  ),
                (
                  '本地与应用',
                  const Icon(Icons.folder_outlined),
                  '本地文件',
                  '本机 / 文件夹 / 播放文件',
                  false,
                  () {
                    Navigator.pop(sheetCtx);
                    openLibraryLocalSheet(context);
                  },
                ),
                (
                  '本地与应用',
                  const Icon(Icons.photo_library_outlined),
                  '相册视频',
                  '从照片播放',
                  false,
                  () {
                    Navigator.pop(sheetCtx);
                    playFromPhotos(context);
                  },
                ),
                (
                  '本地与应用',
                  const Icon(Icons.link),
                  '网络链接',
                  'm3u8 / mp4 直链',
                  false,
                  () {
                    Navigator.pop(sheetCtx);
                    playFromLink(context);
                  },
                ),
                for (final site in alistSites)
                  (
                    '本地与应用',
                    const Icon(Icons.storage_outlined),
                    site.name,
                    'AList',
                    false,
                    () => goPage(SitePage(site: site)),
                  ),
                (
                  '本地与应用',
                  const Icon(Icons.lock_outline),
                  '本地私密',
                  'PIN 锁定空间',
                  false,
                  () {
                    Navigator.pop(sheetCtx);
                    openLocalPrivate(context);
                  },
                ),
                (
                  '本地与应用',
                  const Icon(Icons.live_tv_outlined),
                  'IPTV',
                  '直播列表',
                  false,
                  () {
                    Navigator.pop(sheetCtx);
                    openLibraryIptv(context);
                  },
                ),
                for (final (name, type, api) in [
                  ('哔哩哔哩', 14, 'bilibili://'),
                  ('抖音', 15, 'douyin://'),
                  ('红果短剧', 16, 'hongguo://'),
                ])
                  (
                    '本地与应用',
                    const Icon(Icons.play_circle_outline),
                    name,
                    '',
                    false,
                    () => goPage(SitePage(
                        site: Site(
                            key: api, name: name, type: type, api: api))),
                  ),
              ];
              final shown = entries
                  .where((e) =>
                      query.isEmpty ||
                      e.$3.toLowerCase().contains(query) ||
                      e.$4.toLowerCase().contains(query) ||
                      e.$1.contains(query))
                  .toList();
              if (shown.isEmpty) return [emptyHint('没有匹配的资源库内容')];
              final out = <Widget>[];
              String? lastSection;
              for (final e in shown) {
                if (e.$1 != lastSection) {
                  lastSection = e.$1;
                  out.add(sectionHead(e.$1));
                }
                out.add(ListTile(
                  leading: e.$2,
                  title: Text(e.$3,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: e.$4.isEmpty
                      ? null
                      : Text(e.$4,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing:
                      e.$5 ? checkIcon : const Icon(Icons.chevron_right),
                  onTap: e.$6,
                ));
              }
              return out;
            }

            return SafeArea(
              child: SizedBox(
                height: MediaQuery.sizeOf(ctx).height * 0.78,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 4, 20, 8),
                      child: Row(children: [
                        if (openedSub != null && group != 3)
                          IconButton(
                            icon: const Icon(Icons.arrow_back),
                            tooltip: '返回订阅列表',
                            onPressed: () => setSheet(() {
                              openedSub = null;
                              query = '';
                              searchCtl.clear();
                            }),
                          )
                        else
                          const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                              openedSub != null && group != 3
                                  ? openedSub!.name
                                  : '选择首页源',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w700)),
                        ),
                      ]),
                    ),
                    // 分组 chips：切组回一级订阅列表（Emby 为
                    // 服务器列表），不平铺各订阅里的源。
                    SizedBox(
                      height: 44,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding:
                            const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: groups.length,
                        separatorBuilder: (_, __) =>
                            const SizedBox(width: 8),
                        itemBuilder: (_, i) => ChoiceChip(
                          label: Text(groups[i]),
                          selected: group == i,
                          onSelected: (_) => setSheet(() {
                            group = i;
                            openedSub = null;
                            query = '';
                            searchCtl.clear();
                          }),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      child: TextField(
                        controller: searchCtl,
                        decoration: InputDecoration(
                          hintText: group == 3
                              ? '搜索资源库'
                              : openedSub != null
                                  ? '搜索这个订阅里的${groups[group]}'
                                  : '搜索订阅',
                          prefixIcon: const Icon(Icons.search),
                          filled: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                            borderSide: BorderSide.none,
                          ),
                        ),
                        onChanged: (v) => setSheet(
                            () => query = v.trim().toLowerCase()),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: ListView(
                        children: [
                          if (group == 3)
                            ...resourceList()
 else if (openedSub != null)
                            ...siteList(openedSub!)
                          else
                            ...subList(),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    searchCtl.dispose();
  }

  /// 轮播条目：优先首页源影片；没选源/没数据时用继续观看+收藏兜底。
  List<_DiscoverItem> get _carouselItems {
    final site = _homeSite;
    if (site != null && _homeList.isNotEmpty) {
      return _homeList
          .where((v) => v.pic.isNotEmpty)
          .take(8)
          .map((v) => _DiscoverItem(
                title: v.name,
                subtitle: [v.remarks, v.year ?? '']
                    .where((e) => e.isNotEmpty)
                    .join(' · '),
                pic: v.pic,
                picHeaders: v.picHeaders,
                videoUrl: v.coverVideoUrl,
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => DetailPage(site: site, vod: v)),
                  );
                  _load();
                },
              ))
          .toList();
    }
    final local = <_DiscoverItem>[
      ..._history.take(6).map((h) => _historyItem(h)),
      ..._favs.take(6).map((f) => _DiscoverItem(
            title: f.title,
            pic: f.cover,
            fav: true,
            icon: _favIcon(f.kind),
            onTap: () => _openFav(context, f).then((_) => _load()),
          )),
    ].where((e) => e.pic.isNotEmpty).take(8).toList();
    return local;
  }

  /// 站点类区块（siteCategory + embyLibrary）懒加载/渐进显示：
  /// 并发上限 2，逐个完成逐个 setState 上屏，不等全部拉完；
  /// 单区块失败/为空只隐藏自己那栏。结果内存缓存 5 分钟
  /// （force 下拉刷新绕过）。embyLibrary 与 siteCategory
  /// 同路径：site 快照是 type9 服务器，categoryId 空走
  /// home 最新、非空走 category 进对应媒体库。
  Future<void> _loadSiteSections(List<DiscoverSection> sections,
      {bool force = false}) async {
    final targets = sections
        .where((s) =>
            s.visible &&
            (s.source == DiscoverSource.siteCategory ||
                s.source == DiscoverSource.embyLibrary))
        .toList();
    final gen = ++_siteLoadGen;
    if (targets.isEmpty) {
      if (mounted) {
        setState(() {
          _siteData = {};
          _siteDataSig.clear();
          _siteLoading = false;
        });
      }
      return;
    }
    String sigOf(DiscoverSection sec) =>
        '${sec.source.name}|${sec.subUrl}|${sec.categoryId}';
    // 先清掉签名已变（编辑页改了分类/服务器）或已删分区的旧数据，
    // 其余旧数据保留到新结果回来，避免刷新时整页闪空。
    if (mounted) {
      setState(() {
        final keep = {for (final sec in targets) sec.id: sigOf(sec)};
        _siteData.removeWhere((id, _) => _siteDataSig[id] != keep[id]);
        _siteDataSig.removeWhere((id, _) => _siteDataSig[id] != keep[id]);
        _siteLoading = true;
      });
    }

    // 一栏完成就上屏一栏；失败/为空只摘掉自己那栏。
    void publish(DiscoverSection sec, (Site, List<Vod>)? data) {
      if (!mounted || gen != _siteLoadGen) return;
      setState(() {
        if (data == null || data.$2.isEmpty) {
          _siteData.remove(sec.id);
          _siteDataSig.remove(sec.id);
        } else {
          _siteData[sec.id] = data;
          _siteDataSig[sec.id] = sigOf(sec);
        }
      });
    }

    Future<void> loadOne(DiscoverSection sec) async {
      try {
        final cacheKey =
            '${sec.source.name}|${sec.id}|${sec.subUrl}|${sec.categoryId}';
        final hit = _siteCache[cacheKey];
        if (!force &&
            hit != null &&
            DateTime.now().difference(hit.at) < _siteCacheTtl) {
          publish(sec, (hit.site, hit.vods));
          return;
        }
        final site = await _resolveSectionSite(sec);
        if (site == null) {
          publish(sec, null);
          return;
        }
        final List<Vod> vods;
        if (sec.categoryId.isEmpty) {
          final hit = await SiteCache.peekHome(site);
          if (hit != null &&
              SiteCache.isFresh(hit.at, SiteCache.homeFresh)) {
            vods = hit.vods;
          } else {
            final (_, list) = await SiteCache.fetchHome(site);
            vods = list;
          }
        } else {
          final hit =
              await SiteCache.peekCategory(site, sec.categoryId);
          vods = (hit != null &&
                  SiteCache.isFresh(hit.at, SiteCache.homeFresh))
              ? hit.vods
              : await SiteCache.fetchCategory(site, sec.categoryId, 1);
        }
        _siteCache[cacheKey] = (site: site, vods: vods, at: DateTime.now());
        publish(sec, (site, vods));
      } catch (_) {
        // 站点挂了/超时/类型不支持：该分区隐藏，首页其余照常。
        publish(sec, null);
      }
    }

    // 并发上限 2 的 worker 池：慢站/插件不占满、互不拖累，
    // 快的先显示。
    var next = 0;
    Future<void> worker() async {
      while (next < targets.length) {
        if (gen != _siteLoadGen) return; // 新一轮已启动，旧池停工
        await loadOne(targets[next++]);
      }
    }

    await Future.wait([
      for (var i = 0; i < 2 && i < targets.length; i++) worker(),
    ]);
    if (!mounted || gen != _siteLoadGen) return;
    setState(() => _siteLoading = false);
  }

  /// 分区里存的是站点快照（大 ext 被剥掉，见 discover_layout）：
  /// 先凭订阅链接在缓存里找回完整站点（也顺带吃订阅更新），
  /// 找不回且快照缺 ext 的爬虫/插件站再拉一次订阅展开，
  /// 还找不回就用快照硬上，拉不到数据分区自动隐藏。
  /// embyLibrary 例外：subUrl 存的是服务器地址、快照 type9
  /// 本身完整，直接用快照，不拿服务器地址去查订阅缓存。
  Future<Site?> _resolveSectionSite(DiscoverSection sec) async {
    final snap = sec.site;
    if (snap == null) return null;
    if (sec.source == DiscoverSource.embyLibrary || snap.type == 9) {
      return snap;
    }
    if (sec.subUrl.isEmpty) return snap;
    try {
      final hit = _matchSite(await TvBox.cachedSites(sec.subUrl), snap);
      if (hit != null) return hit;
    } catch (_) {}
    final extMissing = (snap.ext == null || snap.ext!.isEmpty) &&
        const [3, 5, 6, 8, 10, 11].contains(snap.type);
    if (!extMissing) return snap;
    try {
      final sites = await TvBox.fetchSites(sec.subUrl)
          .timeout(const Duration(seconds: 15));
      return _matchSite(sites, snap) ?? snap;
    } catch (_) {
      return snap;
    }
  }

  Site? _matchSite(List<Site>? sites, Site snap) {
    if (sites == null) return null;
    for (final s in sites) {
      if (s.key == snap.key && s.api == snap.api) return s;
    }
    for (final s in sites) {
      if (s.key == snap.key) return s;
    }
    return null;
  }

  _DiscoverItem _historyItem(WatchHistory h, {bool recent = false}) =>
      _DiscoverItem(
        title: h.title,
        subtitle: h.episode.isEmpty
            ? (recent ? '播放历史' : '继续观看')
            : '${h.episode} · 继续观看',
        pic: h.pic,
        videoUrl: h.url,
        progress: h.progress,
        onTap: () => _resume(context, h),
      );

  List<_DiscoverItem> _itemsFor(DiscoverSection sec) {
    switch (sec.source) {
      case DiscoverSource.continueWatching:
        // 没看完的：有进度且未到结尾（时长未知按未看完算）。
        return _history
            .where((h) =>
                h.positionSec > 0 &&
                (h.durationSec <= 0 || h.progress < 0.98))
            .map((h) => _historyItem(h))
            .toList();
      case DiscoverSource.recentHistory:
        return _history.map((h) => _historyItem(h, recent: true)).toList();
      case DiscoverSource.favorites:
        return _favs
            .map((f) => _DiscoverItem(
                  title: f.title,
                  subtitle: f.subtitle.isEmpty
                      ? FavEntry.labelOf(f.kind)
                      : '${FavEntry.labelOf(f.kind)} · ${f.subtitle}',
                  pic: f.cover,
                  fav: true,
                  icon: _favIcon(f.kind),
                  onTap: () => _openFav(context, f).then((_) => _load()),
                ))
            .toList();
      case DiscoverSource.watchlist:
        return _watchlist
            .map((f) => _DiscoverItem(
                  title: f.name,
                  subtitle: f.remarks.isNotEmpty ? f.remarks : f.site.name,
                  pic: f.pic,
                  picHeaders: f.picHeaders,
                  videoUrl: f.toVod().coverVideoUrl,
                  icon: Icons.bookmark_border,
                  onTap: () async {
                    await Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) =>
                              DetailPage(site: f.site, vod: f.toVod())),
                    );
                    _load();
                  },
                ))
            .toList();
      case DiscoverSource.siteCategory:
      case DiscoverSource.embyLibrary:
        // 两者同路径：_loadSiteSections 拉好的 (站点, 影片) 直接渲染，
        // Emby 条目点开走 DetailPage（type9 站点快照）。
        final data = _siteData[sec.id];
        if (data == null) return const [];
        final (site, vods) = data;
        return vods
            .take(30)
            .map((v) => _DiscoverItem(
                  title: v.name,
                  subtitle: [v.remarks, v.year ?? '']
                      .where((e) => e.isNotEmpty)
                      .join(' · '),
                  pic: v.pic,
                  picHeaders: v.picHeaders,
                  videoUrl: v.coverVideoUrl,
                  onTap: () async {
                    await Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => DetailPage(site: site, vod: v)),
                    );
                    _load();
                  },
                ))
            .toList();
      case DiscoverSource.mediaEntries:
        return const []; // 媒体入口单独渲染，不走条目列表
    }
  }

  Widget _title(String t, {VoidCallback? onMore, VoidCallback? onLongPress}) =>
      GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPress: onLongPress,
        child: Padding(
        // 标题与下方网格紧贴（2026-12-21 截图红标大空）：
        // 上 20→12、下 8（10:35 截图：2 太贴，已加大；共享标题行，
        // 继续观看/收藏/最新视频等同类分区一起生效），「更多」按钮 32 高，
        // 否则按钮默认 48 高把标题行撑高、上下各多出一截空。
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Row(
          children: [
            Expanded(
              child: Text(t,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 20, height: 1.1, fontWeight: FontWeight.w700)),
            ),
            if (onMore != null)
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: onMore,
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Text('更多'),
                  Icon(Icons.chevron_right, size: 18),
                ]),
              ),
            // 长按关闭分区的功能保留，但不显示「长按关闭」提示文字
            // （2026-12-21 他截图指出不需要出现该提示）。
          ],
        ),
        ),
      );

  TextStyle get _subtitleStyle => TextStyle(
      fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant);

  Widget _itemPoster(_DiscoverItem item,
          {bool badge = true, int cacheWidth = 540}) =>
      _poster(
        context,
        item.pic,
        progress: item.progress,
        fav: item.fav,
        badge: badge,
        icon: item.icon,
        videoUrl: item.videoUrl,
        cacheWidth: cacheWidth,
        headers: item.picHeaders,
      );

  /// 四种分区样式渲染（条目已按数据源备好，空分区调用方已过滤）。
  Widget _sectionBody(DiscoverSection sec, List<_DiscoverItem> items) {
    switch (sec.style) {
      case DiscoverStyle.hScroll:
        final list = items.take(20).toList();
        return LayoutBuilder(builder: (context, constraints) {
          const side = 16.0, gap = 12.0;
          final w = constraints.maxWidth;
          final cols = w >= 900 ? 6 : (w >= 600 ? 4 : 3);
          final cardW = (w - side * 2 - gap * (cols - 1)) / cols;
          return SizedBox(
          height: 222,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: side),
            itemCount: list.length,
            separatorBuilder: (_, __) => const SizedBox(width: gap),
            itemBuilder: (ctx, i) {
              final item = list[i];
              return GestureDetector(
                onTap: item.onTap,
                child: SizedBox(
                  width: cardW,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(height: 150, child: _itemPoster(item)),
                      const SizedBox(height: 6),
                      Text(item.title,
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      if (item.subtitle.isNotEmpty)
                        Text(item.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _subtitleStyle),
                    ],
                  ),
                ),
              );
            },
          ),
          );
        });
      case DiscoverStyle.grid:
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: GridView.builder(
            // 嵌套网格必须显式零 padding：不写会默认吃 MediaQuery
            // 状态栏高度，标题与海报间多出一截大空（2026-12-21 截图）。
            padding: EdgeInsets.zero,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: posterColumns(context),
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.52,
            ),
            itemCount: items.length,
            itemBuilder: (ctx, i) {
              final item = items[i];
              return GestureDetector(
                onTap: item.onTap,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _itemPoster(item)),
                    const SizedBox(height: 6),
                    // 标题/副标题各一行截断，海报墙行高对齐不歪。
                    Text(item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600)),
                    Text(item.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _subtitleStyle),
                  ],
                ),
              );
            },
          ),
        );
      case DiscoverStyle.wideList:
        return Column(
          children: [
            for (final item in items.take(10))
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Card(
                  margin: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: item.onTap,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 64,
                          height: 92,
                          child: _itemPoster(item, badge: false),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(item.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600)),
                              if (item.subtitle.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(item.subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: _subtitleStyle),
                              ],
                            ],
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.only(right: 10),
                          child: Icon(Icons.chevron_right),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      case DiscoverStyle.ranking:
        final list = items.take(10).toList();
        final primary = Theme.of(context).colorScheme.primary;
        return Column(
          children: [
            for (var i = 0; i < list.length; i++) ...[
              InkWell(
                onTap: list[i].onTap,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 30,
                        child: Text('${i + 1}',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: i < 3
                                  ? primary
                                  : Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                            )),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 42,
                        height: 60,
                        child: _itemPoster(list[i], badge: false),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(list[i].title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600)),
                            if (list[i].subtitle.isNotEmpty)
                              Text(list[i].subtitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: _subtitleStyle),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (i < list.length - 1)
                const Divider(height: 1, indent: 96, endIndent: 16),
            ],
          ],
        );
    }
  }

  /// 媒体入口竖状卡：宽高比 0.85（高大于宽），图标在上、
  /// 名称在下单行居中。底色沿用原胶囊按钮的 primary 半透明，
  /// 圆角收为卡片式 18，深浅两模式都带细亮边。
  Widget _mediaEntryCard(IconData icon, String label, VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(18);
    return AspectRatio(
      aspectRatio: 0.85,
      child: Material(
        color: cs.primary.withValues(alpha: 0.82),
        borderRadius: radius,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: Colors.white.withValues(alpha: dark ? 0.38 : 0.85),
                width: 1.0,
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 27, color: cs.onPrimary),
                const SizedBox(height: 8),
                Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: cs.onPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 媒体入口分区：四个快捷入口，样式同样可换。
  Widget _mediaSection(DiscoverSection sec) {
    final entries = <(IconData, String, VoidCallback)>[
      (
        Icons.music_note,
        '音乐',
        () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => const MediaHomePage(kind: MediaKind.music)))
      ),
      (
        Icons.menu_book,
        '漫画',
        () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => const MediaHomePage(kind: MediaKind.comic)))
      ),
      (
        Icons.book,
        '小说',
        () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => const MediaHomePage(kind: MediaKind.novel)))
      ),
      (
        Icons.headphones,
        '听书',
        () => Navigator.push(context,
            MaterialPageRoute(builder: (_) => const AudiobookPage()))
      ),
    ];
    switch (sec.style) {
      case DiscoverStyle.hScroll:
        // 一排四个竖状卡（2026-12-21 截图要求）：图标在上、名称在下
        // 单行，不再用横向胶囊按钮把「音乐」挤成上下两字。
        // 与上方只留 12dp 间距（有间距、不留大空；上方网格已零
        // padding，不再叠加状态栏高度）。宽屏限宽，卡保持竖状。
        return Padding(
          padding: const EdgeInsets.fromLTRB(26, 12, 26, 0),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Row(
                children: [
                  for (var i = 0; i < entries.length; i++) ...[
                    if (i > 0) const SizedBox(width: 16),
                    Expanded(
                      child: _mediaEntryCard(
                          entries[i].$1, entries[i].$2, entries[i].$3),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      case DiscoverStyle.grid:
        // 网格样式同样四个竖状卡一排，与默认样式一致。
        return Padding(
          padding: const EdgeInsets.fromLTRB(26, 12, 26, 0),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: GridView.builder(
                // 嵌套网格必须显式零 padding：不写会默认吃 MediaQuery
                // 状态栏高度，标题与海报间多出一截大空（2026-12-21 截图）。
                padding: EdgeInsets.zero,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate:
                    const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 16,
                  childAspectRatio: 0.85,
                ),
                itemCount: entries.length,
                itemBuilder: (ctx, i) => _mediaEntryCard(
                    entries[i].$1, entries[i].$2, entries[i].$3),
              ),
            ),
          ),
        );
      case DiscoverStyle.wideList:
      case DiscoverStyle.ranking:
        final compact = sec.style == DiscoverStyle.ranking;
        return Column(
          children: [
            for (var i = 0; i < entries.length; i++)
              Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, compact ? 4 : 10),
                child: Card(
                  margin: EdgeInsets.zero,
                  child: ListTile(
                    dense: compact,
                    leading: compact
                        ? Row(mainAxisSize: MainAxisSize.min, children: [
                            SizedBox(
                              width: 24,
                              child: Text('${i + 1}',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700)),
                            ),
                            const SizedBox(width: 8),
                            Icon(entries[i].$1),
                          ])
                        : Icon(entries[i].$1),
                    title: Text(entries[i].$2),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: entries[i].$3,
                  ),
                ),
              ),
          ],
        );
    }
  }

  /// 继续观看/收藏/待看专用：一行横滑小图（宽 84、海报高 118、
  /// 标题 1-2 行小字），不管分区 style 如何都这样渲染，
  /// 不占大版面。副标题（集数/类型）一行小字跟在标题下。
  Widget _smallHScroll(List<_DiscoverItem> items) {
    final list = items.take(20).toList();
    return SizedBox(
      height: 170,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: list.length,
        separatorBuilder: (_, __) => const SizedBox(width: 10),
        itemBuilder: (ctx, i) {
          final item = list[i];
          return GestureDetector(
            onTap: item.onTap,
            child: SizedBox(
              width: 84,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                      height: 118, child: _itemPoster(item, badge: false)),
                  const SizedBox(height: 5),
                  Text(item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 12.5,
                          height: 1.15,
                          fontWeight: FontWeight.w600)),
                  if (item.subtitle.isNotEmpty)
                    Text(item.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant)),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 长按关闭继续观看/收藏/待看整栏：落盘开关（设置里可重开），
  /// SnackBar 可撤销，不删任何数据。
  Future<void> _closeSmallSection(DiscoverSection sec) async {
    final name = sec.displayTitle;
    void apply(bool v) {
      switch (sec.source) {
        case DiscoverSource.continueWatching:
          _showContinueWatching = v;
        case DiscoverSource.favorites:
          _showFavorites = v;
        case DiscoverSource.watchlist:
          _showWatchlist = v;
        default:
          break;
      }
    }

    Future<void> save(bool v) => switch (sec.source) {
          DiscoverSource.continueWatching =>
            DiscoverLayout.saveHomeToggle(continueWatching: v),
          DiscoverSource.favorites =>
            DiscoverLayout.saveHomeToggle(favorites: v),
          DiscoverSource.watchlist =>
            DiscoverLayout.saveHomeToggle(watchlist: v),
          _ => Future.value(),
        };
    if (!mounted) return;
    setState(() => apply(false));
    await save(false);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('已关闭首页「$name」，可在设置→首页设置重开'),
      // 带 action 的 SnackBar 默认 persist=true 会一直挂着不消失
      // （2026-12-21 真机截图），明确 4 秒自动收起。
      duration: const Duration(seconds: 4),
      persist: false,
      action: SnackBarAction(
        label: '撤销',
        onPressed: () async {
          if (mounted) setState(() => apply(true));
          await save(true);
        },
      ),
    ));
  }

  /// 一个分区；隐藏/空/站点拉取失败返回 null 不占位。
  /// 继续观看/收藏/待看还受首页开关控制，关了整栏不显示。
  Widget? _sectionWidget(DiscoverSection sec) {
    if (!sec.visible) return null;
    final smallRow = switch (sec.source) {
      DiscoverSource.continueWatching => _showContinueWatching,
      DiscoverSource.favorites => _showFavorites,
      DiscoverSource.watchlist => _showWatchlist,
      _ => null,
    };
    if (smallRow == false) return null;
    if (sec.source == DiscoverSource.mediaEntries) {
      // 媒体入口默认不带标题（旧观感），用户改过标题才显示。
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (sec.title.trim().isNotEmpty) _title(sec.displayTitle),
          _mediaSection(sec),
        ],
      );
    }
    final items = _itemsFor(sec);
    if (items.isEmpty) return null;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _title(sec.displayTitle,
            onMore: _edit,
            onLongPress:
                smallRow != null ? () => _closeSmallSection(sec) : null),
        if (smallRow != null)
          _smallHScroll(items)
        else
          _sectionBody(sec, items),
      ],
    );
    // 继续观看/收藏/待看：整栏（含条目）长按直接关闭。
    if (smallRow == null) return body;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onLongPress: () => _closeSmallSection(sec),
      child: body,
    );
  }


  /// 顶部栏：左上角源选择胶囊 + 右上搜索（截图式首页）。
  Widget _homeTopBar() {
    final cs = Theme.of(context).colorScheme;
    final name = _homeSite?.name ?? '选择源';
    return Padding(
      padding: EdgeInsets.zero,
      child: Row(
        children: [
          // 胶囊按源名自适应收窄（右侧往左收，不占满宽），
          // 上限为屏宽 58%；源名完整显示：禁止省略号截断，
          // 长名靠 FittedBox 自动缩字号（曾只显示「选…」）。
          ConstrainedBox(
            constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width * 0.58),
            child: Material(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.75),
              borderRadius: BorderRadius.circular(28),
              child: InkWell(
                borderRadius: BorderRadius.circular(28),
                onTap: _pickHomeSource,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.play_circle_fill, size: 20, color: cs.primary),
                    const SizedBox(width: 7),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(name,
                            softWrap: false,
                            maxLines: 1,
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: cs.primary)),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(Icons.keyboard_arrow_down, color: cs.primary),
                  ]),
                ),
              ),
            ),
          ),
          const Spacer(),
          const SizedBox(width: 4),
          SizedBox(
            width: 44,
            height: 44,
            child: IconButton(
              tooltip: '编辑分区',
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.tune),
              onPressed: _edit,
            ),
          ),
          SizedBox(
            width: 44,
            height: 44,
            child: Material(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.75),
              shape: const CircleBorder(),
              child: IconButton(
                tooltip: '搜索',
                padding: EdgeInsets.zero,
                icon: Icon(Icons.search, color: cs.primary),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const SearchPage()),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 3D 轮播：中间大图、两侧倾斜缩小，标题与指示点都在封面底部内。
  Widget _carouselWidget(List<_DiscoverItem> items) {
    if (items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Card(
          child: ListTile(
            leading: const Icon(Icons.play_circle_outline),
            title: Text(_homeSite == null ? '点左上角选择一个源' : '这个源暂时没有首页内容'),
            subtitle: Text(_homeError ?? '选好后首页会显示它的最新影片'),
            trailing: const Icon(Icons.keyboard_arrow_down),
            onTap: _pickHomeSource,
          ),
        ),
      );
    }
    final current = _carouselPage.round().clamp(0, items.length - 1);
    final wide = isWide(context);
    // 指示点收进轮播图内底部叠加（2026-12-22），下方不再占一行；
    // 标题上移 bottom 34 与点不重叠。
    return Stack(
      children: [
        // 上下加高：封面延伸到原标题底部（原标题行+间距约 36），
        // 指示点位置不变。
        SizedBox(
          height: wide ? 436 : 366,
          child: PageView.builder(
            controller: _carousel,
            itemCount: items.length,
            itemBuilder: (ctx, i) {
              final raw = (i - _carouselPage).clamp(-1.0, 1.0);
              // 缓动后的偏移：靠近中心变化慢、柔和，立体感更强
              final delta = raw.sign * Curves.easeOutCubic.transform(raw.abs());
              final ad = delta.abs();
              final scale = 1 - ad * 0.24;
              final item = items[i];
              return GestureDetector(
                onTap: item.onTap,
                child: Transform(
                  alignment: Alignment.center,
                  transform: Matrix4.identity()
                    ..setEntry(3, 2, 0.0019)
                    ..translateByDouble(0, ad * 14, -ad * 60, 1)
                    ..rotateY(-delta * 0.65)
                    ..scaleByDouble(scale, scale, 1, 1),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 6, vertical: 6),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(22),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black
                                .withValues(alpha: 0.32 - ad * 0.14),
                            blurRadius: 28 - ad * 10,
                            offset: Offset(-delta * 10, 14 - ad * 4),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(22),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            // 视差：海报随偏移反向微移，景深感
                            Transform.translate(
                              offset: Offset(delta * 18, 0),
                              child: Transform.scale(
                                scale: 1.08,
                                // 轮播大图 cacheWidth 900：高清升级目标随之抬到
                                // 900（默认 540 只升到 720 下限），解码按布局
                                // 尺寸×像素比，列表小图不再撑大图。
                                child: _itemPoster(item,
                                    badge: item.fav, cacheWidth: 900),
                              ),
                            ),
                            if (ad > 0.03)
                              ColoredBox(
                                color: Colors.black
                                    .withValues(alpha: ad * 0.42),
                              ),
                            // 底部渐变压暗，保证封面内白字标题可读
                            const Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              height: 96,
                              child: IgnorePointer(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [
                                        Colors.transparent,
                                        Color(0x8C000000),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            // 标题小一号（19→16）白字，显示在封面底部内，
                            // 随封面一起滑动；两侧卡标题随变暗淡出。
                            Positioned(
                              left: 16,
                              right: 16,
                              bottom: 34,
                              child: IgnorePointer(
                                child: Opacity(
                                  opacity: 1 - ad * 0.55,
                                  child: Text(
                                    item.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: Colors.white,
                                      shadows: [
                                        Shadow(
                                          color: Color(0x99000000),
                                          blurRadius: 6,
                                          offset: Offset(0, 1),
                                        ),
                                      ],
                                    ),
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
              );
            },
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 14,
          child: IgnorePointer(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var d = 0; d < items.length; d++)
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    width: d == current ? 22 : 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: d == current
                          ? Theme.of(context).colorScheme.primary
                          : Colors.white.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(4),
                      boxShadow: const [
                        BoxShadow(color: Color(0x66000000), blurRadius: 4),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 分类胶囊：最新 + 首页源分类，横滑。
  Widget _categoryCapsules() {
    if (_homeSite == null || _homeCats.isEmpty) {
      return const SizedBox.shrink();
    }
    Widget capsule(String label, bool selected, VoidCallback onTap) {
      final cs = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.only(right: 10),
        child: Material(
          color: selected
              ? cs.primaryContainer
              : cs.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(24),
          child: InkWell(
            borderRadius: BorderRadius.circular(24),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
              child: Text(label,
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight:
                          selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? cs.onPrimaryContainer : cs.onSurface)),
            ),
          ),
        ),
      );
    }

    return SizedBox(
      height: 56,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 10, 6, 2),
        children: [
          capsule('最新', _homeCatId == null, () => _pickCategory(null)),
          for (final cat in _homeCats)
            capsule(cat.name, _homeCatId == cat.id,
                () => _pickCategory(cat)),
        ],
      ),
    );
  }

  /// 首页源分区：当前分类全部资源三列网格尽量多展示 + 更多（进站点页）。
  /// 继续观看/收藏/待看等仍只一排横滑（见 _smallHScroll）。
  Widget? _homeSection() {
    final site = _homeSite;
    if (site == null) return null;
    final catName = _homeCatId == null
        ? '最新视频'
        : _homeCats
            .where((c) => c.id == _homeCatId)
            .map((c) => c.name)
            .firstOrNull;
    final items = _homeList
        .map((v) => _DiscoverItem(
              title: v.name,
              subtitle: [
                if ((v.year ?? '').isNotEmpty) v.year!,
                if (v.remarks.isNotEmpty) v.remarks,
              ].join(' · '),
              pic: v.pic,
              picHeaders: v.picHeaders,
              videoUrl: v.coverVideoUrl,
              onTap: () async {
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (_) => DetailPage(site: site, vod: v)),
                );
                _load();
              },
            ))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _title(catName ?? '最新视频',
            onMore: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => SitePage(site: site)),
                )),
        if (_homeLoading && items.isEmpty)
          Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              children: [
                const Center(child: CircularProgressIndicator()),
                if (_homeSlowHint) ...[
                  const SizedBox(height: 12),
                  const Text('源站响应较慢，继续等待加载…（最多 15 秒）',
                      textAlign: TextAlign.center),
                ],
              ],
            ),
          )
        else if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(_homeError ?? '这个分类暂时没有内容',
                style: _subtitleStyle),
          )
        else
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: GridView.builder(
              // 同上：源分区网格零 padding，标题紧贴海报。
              padding: EdgeInsets.zero,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: isWide(context) ? posterColumns(context) : 3,
                childAspectRatio: 0.50,
                crossAxisSpacing: 8,
                mainAxisSpacing: 10,
              ),
              itemCount: items.length,
              itemBuilder: (ctx, i) {
                final item = items[i];
                return GestureDetector(
                  onTap: item.onTap,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: _itemPoster(item)),
                      const SizedBox(height: 6),
                      Text(item.title,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 12,
                              height: 1.15,
                              fontWeight: FontWeight.w600)),
                      Text(item.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _subtitleStyle),
                    ],
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Future<void> _edit() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const DiscoverEditPage()),
    );
    if (mounted) _load();
  }

  @override
  Widget build(BuildContext context) {
    final rendered = <Widget>[];
    final smallRendered = <Widget>[];
    for (final sec in _sections) {
      final w = _sectionWidget(sec);
      if (w == null) continue;
      // 继续观看/收藏/待看只一排，排在源列表上方；
      // 源网格全量展示后它们不会被顶到很下面。
      if (sec.source == DiscoverSource.continueWatching ||
          sec.source == DiscoverSource.favorites ||
          sec.source == DiscoverSource.watchlist) {
        smallRendered.add(w);
      } else {
        rendered.add(w);
      }
    }
    final cs = Theme.of(context).colorScheme;
    final homeSection = _homeSection();
    return Scaffold(
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.center,
            colors: [
              cs.primary.withValues(alpha: 0.16),
              cs.surface,
            ],
          ),
        ),
        child: Stack(children: [
          RefreshIndicator(
            onRefresh: () async {
              _homeTried = true;
              await Future.wait([
                _load(forceSite: true),
                if (_homeSite != null) _loadHomeSource(force: true),
              ]);
            },
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              // 顶部留出固定顶栏高度，轮播在其下、滚动时透过毛玻璃。
              padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top + 56),
              children: [
                if (_homeLoading && _homeVods.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(36),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else
                  _carouselWidget(_carouselItems),
                _categoryCapsules(),
                ...smallRendered,
                // 我的收藏（及继续观看/待看）与下方源内容保留距离
                // （2026-12-21 截图：原间距偏窄，两版块贴太近）。
                if (smallRendered.isNotEmpty &&
                    (homeSection != null || rendered.isNotEmpty))
                  const SizedBox(height: 20),
                if (homeSection != null) homeSection,
                ...rendered,
                if (rendered.isEmpty && smallRendered.isEmpty && homeSection == null && _loaded)
                  Padding(
                    padding: const EdgeInsets.all(40),
                    child: Column(
                      children: [
                        if (_siteLoading) ...[
                          const CircularProgressIndicator(),
                          const SizedBox(height: 16),
                          Text('正在加载分区…',
                              style: TextStyle(color: cs.onSurfaceVariant)),
                        ] else ...[
                          Text(
                            '点左上角选择一个源，首页就会显示它的影片\n看过的和收藏的也会出现在这里',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                          const SizedBox(height: 16),
                          FilledButton.tonalIcon(
                            onPressed: _pickHomeSource,
                            icon: const Icon(Icons.play_circle_outline),
                            label: const Text('选择首页源'),
                          ),
                        ],
                      ],
                    ),
                  ),
                const SizedBox(height: 112),
              ],
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: StickyGlassTopBar(
                child: _homeTopBar()),
          ),
        ]),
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
  int _offlineCount = 0;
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
    // 一个列表条目算一个（同章合并后的漫画也只算一条）。
    final offline = await Offline.load();
    if (mounted) {
      setState(() {
        _historyCount = h.length;
        _favCount = f.length;
        _offlineCount = offline.length;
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
      body: Column(
        children: [
          const CompactRootHeader(title: '更多'),
          Expanded(
            child: GridView.count(
        crossAxisCount: cardColumns(context),
        padding: centeredPadding(context, maxWidth: 980, top: 4),
        mainAxisSpacing: 14,
        crossAxisSpacing: 14,
        childAspectRatio: 1.28,
        children: [
          _card(
            icon: Icons.movie,
            iconColor: Colors.indigoAccent,
            label: '影视',
            gradient: const [Color(0xFF262E4A), Color(0xFF1C202A)],
            onTap: () => widget.onGoTab?.call(1), // 点播源 tab
          ),
          _card(
            icon: Icons.dns_rounded,
            iconColor: Colors.greenAccent,
            label: '资源库',
            gradient: const [Color(0xFF1E4034), Color(0xFF182A24)],
            onTap: () => widget.onGoTab?.call(2), // 资源库独立分类 tab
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
            onTap: () => _push(const _FavoritesHistoryPage(initialTab: 1)),
          ),
          _card(
            icon: Icons.favorite,
            iconColor: Colors.pinkAccent,
            label: '收藏',
            count: '$_favCount',
            gradient: const [Color(0xFF45262E), Color(0xFF2A1C20)],
            onTap: () => _push(const _FavoritesHistoryPage()),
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
            count: '$_offlineCount',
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
            icon: Icons.link,
            iconColor: Colors.cyanAccent,
            label: '专用链接',
            gradient: const [Color(0xFF1E3440), Color(0xFF182228)],
            onTap: () => _push(const DeepLinkPage()),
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
                  title: Text(_lives[i].name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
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

/// 收藏 / 浏览记录（仿截图：搜索 + 双段切换 + 按日期分组的列表）。
/// 条目统一显示「类型 · 源名 · 时间」：收藏优先显示曾观看时间，
/// 没看过显示收藏时间；历史显示观看时间。右上角 × 删除均二次确认。
class _FavoritesHistoryPage extends StatefulWidget {
  /// 0=我的收藏，1=浏览记录（更多页两个入口各进一段）。
  final int initialTab;
  const _FavoritesHistoryPage({this.initialTab = 0});

  @override
  State<_FavoritesHistoryPage> createState() => _FavoritesHistoryPageState();
}

class _FavoritesHistoryPageState extends State<_FavoritesHistoryPage> {
  late int _tab = widget.initialTab;
  List<FavEntry> _favs = [];
  List<WatchHistory> _history = [];
  bool _loading = true;
  String _query = '';
  String _favFilter = 'all';
  String _historyFilter = 'all';

  static const _favTabs = [
    ('all', '全部'),
    ('video', '影视'),
    ('music', '音乐'),
    ('comic', '漫画'),
    ('novel', '小说'),
    ('audiobook', '听书'),
    ('live', '直播'),
  ];
  static const _historyTabs = [
    ('all', '全部'),
    ('video', '影视'),
    ('live', '直播'),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final favs = await Favorites.loadAll();
    final history = await Store.loadHistory();
    if (!mounted) return;
    setState(() {
      _favs = favs;
      _history = history;
      _loading = false;
    });
  }

  String _kindLabel(String kind) =>
      kind == 'video' ? '影视' : FavEntry.labelOf(kind);

  String _timeLabel(int ms) {
    if (ms <= 0) return '时间未知';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.hour.toString().padLeft(2, '0')}:'
        '${d.minute.toString().padLeft(2, '0')}';
  }

  /// 日期分组标题：今天不显示（同截图），其余显示月日。
  String? _groupLabel(int ms) {
    if (ms <= 0) return '时间未知';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    if (d.year == now.year && d.month == now.month && d.day == now.day) {
      return null;
    }
    return d.year == now.year
        ? '${d.month}月${d.day}日'
        : '${d.year}年${d.month}月${d.day}日';
  }

  String _groupKey(int ms) {
    if (ms <= 0) return 'unknown';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.year}-${d.month}-${d.day}';
  }

  bool _matches(String title, String source, String extra) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return true;
    return title.toLowerCase().contains(q) ||
        source.toLowerCase().contains(q) ||
        extra.toLowerCase().contains(q);
  }

  Future<void> _removeFav(FavEntry f) async {
    final ok = await confirmDelete(context,
        title: '取消收藏',
        content: '取消收藏「${f.title}」？',
        confirmLabel: '取消收藏');
    if (!ok || !mounted) return;
    await Favorites.remove(f);
    await _load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已取消收藏「${f.title}」')));
    }
  }

  Future<void> _removeHistory(WatchHistory h) async {
    final ok = await confirmDelete(context,
        title: '删除浏览记录',
        content:
            '删除「${h.title}${h.episode.isEmpty ? '' : ' ${h.episode}'}」的浏览记录和断点记录？');
    if (!ok || !mounted) return;
    await Store.removeHistory(h.url);
    await _load();
  }

  Future<void> _clearHistory() async {
    if (_history.isEmpty) return;
    final ok = await confirmDelete(context,
        title: '清空浏览记录',
        content: '清空全部 ${_history.length} 条浏览记录？断点续播记录将全部删除。',
        confirmLabel: '清空');
    if (!ok || !mounted) return;
    await Store.clearHistory();
    await _load();
  }

  Widget _cover(String pic, String kind,
      {Map<String, String> headers = const {}, String videoUrl = ''}) {
    final cs = Theme.of(context).colorScheme;
    final placeholder = Container(
      width: 72,
      height: 88,
      color: cs.surfaceContainerHighest,
      child: Icon(_favIcon(kind),
          color: cs.onSurfaceVariant, size: 30),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: pic.isEmpty
          ? placeholder
          : CoverImage(
              url: pic,
              videoUrl: videoUrl,
              headers: headers,
              width: 72,
              height: 88,
              fit: BoxFit.cover,
              cacheWidth: 216,
              placeholder: placeholder,
            ),
    );
  }

  Widget _row({
    required String title,
    required String cover,
    required String kind,
    required String meta,
    String extra = '',
    Map<String, String> coverHeaders = const {},
    String coverVideoUrl = '',
    required VoidCallback onTap,
    required VoidCallback onDelete,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          onLongPress: onDelete,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
            child: Row(
              children: [
                _cover(cover, kind, headers: coverHeaders, videoUrl: coverVideoUrl),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          if (kind == 'live') ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: cs.primaryContainer,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text('直播',
                                  style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: cs.onPrimaryContainer)),
                            ),
                            const SizedBox(width: 7),
                          ],
                          Expanded(
                            child: Text(title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 7),
                      Text(meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 13, color: cs.onSurfaceVariant)),
                      if (extra.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(extra,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant)),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '删除',
                  icon: const Icon(Icons.close, size: 21),
                  color: cs.onSurfaceVariant,
                  onPressed: onDelete,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 按日期分组渲染：items 已按时间倒序，(时间ms, 行) 列表。
  List<Widget> _grouped(List<(int, Widget)> items) {
    final out = <Widget>[];
    String? lastKey;
    for (final (ms, row) in items) {
      final key = _groupKey(ms);
      if (key != lastKey) {
        lastKey = key;
        final label = _groupLabel(ms);
        if (label != null) {
          out.add(Padding(
            padding: const EdgeInsets.fromLTRB(2, 10, 0, 12),
            child: Text(label,
                style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ));
        }
      }
      out.add(row);
    }
    return out;
  }

  List<Widget> _favRows() {
    final list = _favs.where((f) {
      if (_favFilter != 'all' && f.kind != _favFilter) return false;
      return _matches(f.title, f.sourceName, f.subtitle);
    }).toList()
      ..sort((a, b) {
        final at = a.watchedAtMs > 0 ? a.watchedAtMs : a.addedAtMs;
        final bt = b.watchedAtMs > 0 ? b.watchedAtMs : b.addedAtMs;
        return bt.compareTo(at);
      });
    return _grouped([
      for (final f in list)
        (
          f.watchedAtMs > 0 ? f.watchedAtMs : f.addedAtMs,
          _row(
            title: f.title,
            cover: f.cover,
            kind: f.kind,
            coverHeaders: f.video?.picHeaders ?? const {},
            meta: '${_kindLabel(f.kind)} · '
                '${f.sourceName.isEmpty ? '未知源' : f.sourceName} · '
                '${f.watchedAtMs > 0 ? _timeLabel(f.watchedAtMs) : '收藏 ${_timeLabel(f.addedAtMs)}'}',
            extra: f.subtitle == f.sourceName ? '' : f.subtitle,
            onTap: () => _openFav(context, f).then((_) => _load()),
            onDelete: () => _removeFav(f),
          ),
        ),
    ]);
  }

  List<Widget> _historyRows() {
    // 旧历史没存源名：用同名收藏的源补，补不到显示未知源。
    final sourceByTitle = <String, String>{
      for (final f in _favs)
        if (f.sourceName.isNotEmpty) f.title.trim(): f.sourceName,
    };
    final list = _history.where((h) {
      if (_historyFilter != 'all' && h.kind != _historyFilter) return false;
      final source =
          h.sourceName.isNotEmpty ? h.sourceName : (sourceByTitle[h.title.trim()] ?? '');
      return _matches(h.title, source, h.episode);
    }).toList()
      ..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return _grouped([
      for (final h in list)
        (
          h.updatedAtMs,
          _row(
            title: h.title,
            cover: h.pic,
            coverVideoUrl: h.url,
            kind: h.kind,
            meta: '${_kindLabel(h.kind)} · '
                '${h.sourceName.isNotEmpty ? h.sourceName : (sourceByTitle[h.title.trim()] ?? '未知源')} · '
                '${_timeLabel(h.updatedAtMs)}',
            extra: [
              if (h.episode.isNotEmpty) h.episode,
              if (h.kind != 'live' && h.positionSec > 0)
                '看到 ${_fmtSec(h.positionSec)}',
            ].join(' · '),
            onTap: () async {
              if (h.kind == 'live') {
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => PlayerPage(
                      title: h.title,
                      url: h.url,
                      record: false,
                      sourceName: h.sourceName,
                      historyKind: 'live',
                      lines: [
                        ('线路1', [(h.title, h.url)])
                      ],
                      resolver: (line, ep, raw) =>
                          LiveParser.resolvePlay(raw),
                    ),
                  ),
                );
                await _load();
              } else {
                _resume(context, h);
              }
            },
            onDelete: () => _removeHistory(h),
          ),
        ),
    ]);
  }

  String _fmtSec(int sec) =>
      '${(sec ~/ 60).toString().padLeft(2, '0')}:'
      '${(sec % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final rows = _tab == 0 ? _favRows() : _historyRows();
    final tabs = _tab == 0 ? _favTabs : _historyTabs;
    final filter = _tab == 0 ? _favFilter : _historyFilter;
    return Scaffold(
      appBar: AppBar(
        title: const Text('收藏'),
        actions: [
          if (_tab == 1)
            IconButton(
              tooltip: '清空浏览记录',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: _clearHistory,
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: centeredPadding(context, top: 8, bottom: 0),
            child: Column(
              children: [
                TextField(
                  decoration: InputDecoration(
                    hintText: _tab == 0 ? '搜索收藏' : '搜索浏览记录',
                    prefixIcon: const Icon(Icons.search),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(28),
                      borderSide: BorderSide.none,
                    ),
                    filled: true,
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainer,
                    borderRadius: BorderRadius.circular(28),
                  ),
                  child: Row(
                    children: [
                      for (final (i, label) in [(0, '我的收藏'), (1, '浏览记录')])
                        Expanded(
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() => _tab = i),
                            child: Container(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 11),
                              decoration: BoxDecoration(
                                color: _tab == i
                                    ? cs.primaryContainer
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(24),
                                border: _tab == i
                                    ? Border.all(color: cs.primary)
                                    : null,
                              ),
                              child: Text(label,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: _tab == i
                                          ? cs.onPrimaryContainer
                                          : cs.onSurfaceVariant)),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  height: 40,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      for (final (kind, label) in tabs)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(label),
                            selected: filter == kind,
                            onSelected: (_) => setState(() {
                              if (_tab == 0) {
                                _favFilter = kind;
                              } else {
                                _historyFilter = kind;
                              }
                            }),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : rows.isEmpty
                    ? Center(
                        child: Text(
                            _query.trim().isNotEmpty
                                ? '没有找到相关记录'
                                : (_tab == 0 ? '暂无收藏' : '暂无浏览记录'),
                            style:
                                TextStyle(color: cs.onSurfaceVariant)))
                    : ListView(
                        padding: centeredPadding(context, top: 6),
                        children: rows,
                      ),
          ),
        ],
      ),
    );
  }
}
