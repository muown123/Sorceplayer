import 'dart:async';
import 'dart:convert';
import 'dart:ui' show ImageFilter;

import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/emby_spider.dart';
import '../services/cloud_drives.dart';
import '../services/icon_library.dart';
import '../services/library_instances.dart';
import '../services/source_config.dart';
import '../services/store.dart';
import '../services/tmdb.dart';
import '../services/tvbox.dart';
import '../widgets/breathing_dot.dart';
import '../widgets/clearable_search_field.dart';
import '../widgets/cloud_icons.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/expandable_title.dart';
import '../widgets/glass.dart';
import '../widgets/library_entries.dart';
import '../widgets/responsive.dart';
import 'cloud_drive_page.dart';
import 'extra_drive_page.dart';
import 'emby_add_page.dart';
import 'guangya_page.dart';
import 'icon_library_page.dart';
import 'local_media_page.dart';
import 'player_page.dart';
import 'site_page.dart';
import 'source_config_page.dart';

/// 千分位：7561 -> 7,561（分类数量/底部统计共用）。
String _fmtCount(int n) {
  final str = '$n';
  final buf = StringBuffer();
  for (var i = 0; i < str.length; i++) {
    if (i > 0 && (str.length - i) % 3 == 0) buf.write(',');
    buf.write(str[i]);
  }
  return buf.toString();
}

/// 海报角标（参考图样式）：右上集数蓝色圆徽标、右下评分深色小签。
class _PosterBadges extends StatelessWidget {
  final EmbyItem item;
  const _PosterBadges(this.item);

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      if (item.childCount > 0 && item.isSeries)
        Positioned(
          top: 5,
          right: 5,
          child: Container(
            constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
            padding: const EdgeInsets.symmetric(horizontal: 5),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: const Color(0xFF1E88E5),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Text('${item.childCount}',
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    height: 1)),
          ),
        ),
      if (item.rating > 0)
        Positioned(
          bottom: 6,
          right: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(item.rating.toStringAsFixed(1),
                style: const TextStyle(color: Colors.white, fontSize: 12)),
          ),
        ),
    ]);
  }
}

/// 资源库：Emby/Jellyfin 独立分类页（不进点播源）。
/// 先列已创建的服务器，点某个服务器直接进入其首页（不用再点一次）；
/// 首页左上角可切换服务器，大图轮播 + 我的媒体库卡片 + 分区横滑，
/// 详情页背景大图/播放/选集横滑/演职/类似/链接/媒体信息。
class EmbyPage extends StatefulWidget {
  /// 是否当前 tab：IndexedStack 预建，首次可见才拉数据，
  /// 不在 App 启动时就连服务器。
  final bool active;

  /// 指定服务器地址时直接进入该服务器首页（首页左上选源
  /// 选中 Emby 后直达，不停在服务器列表二次进入）。
  final String initialServer;

  /// 是否嵌在底栏 tab 里：外壳 Column 顶部已用 SafeArea
  /// 占掉状态栏高度，顶栏只需再留 4dp；独立路由打开时
  /// 页面从屏幕顶起，顶栏要自己避开状态栏。之前两种情形
  /// 都加 padding.top，tab 里双重计算，顶栏被压得太低。
  final bool embedded;
  const EmbyPage(
      {super.key,
      this.active = true,
      this.initialServer = '',
      this.embedded = false});

  @override
  State<EmbyPage> createState() => _EmbyPageState();
}

class _EmbyPageState extends State<EmbyPage> with WidgetsBindingObserver {
  List<EmbyServer> _servers = [];
  EmbyServer? _current;
  // 资源库根页先列服务器；点服务器才进入其首页。
  bool _entered = false;
  bool _loading = true;
  bool _started = false;
  String? _error;
  List<EmbyLibrary> _libraries = [];
  List<EmbyItem> _resume = [];
  List<EmbyItem> _latest = [];
  Map<String, List<EmbyItem>> _sections = {};
  Map<String, int> _totals = {};
  EmbyCounts? _counts;
  // 资源库卡片：在线状态（null=探测中）、备用线路数、上次播放兜底
  final Map<String, bool?> _online = {};
  final Map<String, int> _backupCounts = {};
  final Map<String, int> _historyPlayedAt = {};
  bool _metaRefreshing = false;
  int _lastProbeAtMs = 0;
  // 首页纵向滚动 + 轮播：按服务器保存/恢复离开位置
  // （2026-12-22 反馈：返回后再进入不要到顶部）。
  // 进入前以保存的偏移新建控制器，首帧就在原位，不闪跳。
  ScrollController _homeScroll = ScrollController();
  PageController _carousel = PageController();
  Timer? _savePosTimer;
  // 数据渐进填充时内容高度还没长够，目标偏移先挂着，
  // 每批数据上屏后往目标靠，够高了再清；用户手动拖动即取消。
  double? _pendingOffset;
  String _posServer = '';
  // 已添加的 AList 等服务器类站点（订阅缓存里 type 10），
  // 与网盘/Emby 卡片同网格按添加顺序排列。
  List<Site> _alistSites = [];
  // 同网盘多账号的额外实例（library_instances.dart）
  List<LibraryInstance> _instances = [];
  // 资源库默认只展示已登录网盘（失效保留红呼吸灯）：
  // 未登录内置网盘不展示，右上角添加登录后才出现。
  // 初始为空集，登录态读完前不闪现未登录卡。
  Set<String> _shownCloudKeys = {};
  int _carouselPage = 0;
  Timer? _carouselTimer;

  EmbySpider? _spiderCache;
  String _spiderCacheKey = '';
  EmbySpider? get _spider {
    final cur = _current;
    if (cur == null) return null;
    if (_spiderCache == null || _spiderCacheKey != cur.server) {
      _spiderCache = EmbySpider(name: cur.name, server: cur.server);
      _spiderCacheKey = cur.server;
    }
    return _spiderCache;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _homeScroll.addListener(_onHomeScroll);
    if (widget.active) _start();
  }

  @override
  void didUpdateWidget(EmbyPage old) {
    super.didUpdateWidget(old);
    if (widget.active && !_started) {
      _start();
    } else if (widget.active && !old.active && !_entered) {
      // 每次切回资源库界面自动检测服务器连接，不用点进服内
      _autoProbe();
      _refreshShownClouds();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回到前台且正停在资源库列表：连接状态可能已变，自动重测
    if (state == AppLifecycleState.resumed &&
        widget.active &&
        _started &&
        !_entered) {
      _autoProbe();
      _refreshShownClouds();
    }
  }

  /// 自动检测连接：先把呼吸灯置灰（探测中），逐个探完
  /// 变绿/红。15 秒内刚测过不重复测，免得切 tab 来回
  /// 狂打服务器；force 用于手动刷新/从服内返回列表。
  void _autoProbe({bool force = false}) {
    if (_servers.isEmpty || _metaRefreshing) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && now - _lastProbeAtMs < 15 * 1000) return;
    setState(() => _online.clear());
    _refreshServerMeta();
  }

  @override
  void dispose() {
    _savePosition(immediate: true);
    WidgetsBinding.instance.removeObserver(this);
    _carouselTimer?.cancel();
    _savePosTimer?.cancel();
    _homeScroll.dispose();
    _carousel.dispose();
    super.dispose();
  }

  void _onHomeScroll() {
    // 恢复中途的钳制位置不能覆盖保存的目标位置
    if (!_entered || _pendingOffset != null) return;
    _savePosition();
  }

  /// 保存当前服首页位置（滚动偏移 + 轮播张号）落盘，
  /// 滚动中节流 500ms，离开/切服/销毁时立即写。
  void _savePosition({bool immediate = false}) {
    final server = _posServer.isNotEmpty ? _posServer : (_current?.server ?? '');
    if (server.isEmpty || !_entered) return;
    final offset = _pendingOffset ??
        (_homeScroll.hasClients ? _homeScroll.offset : 0.0);
    final carousel = _carouselPage;
    _savePosTimer?.cancel();
    if (immediate) {
      Store.saveEmbyHomePosition(server, offset, carousel);
    } else {
      _savePosTimer = Timer(const Duration(milliseconds: 500),
          () => Store.saveEmbyHomePosition(server, offset, carousel));
    }
  }

  /// 进入某服前准备恢复：读保存位置，以初始偏移/初始页
  /// 新建控制器（旧控制器帧后释放），首帧即原位。
  Future<void> _prepareEnter(String server) async {
    if (_entered && _posServer.isNotEmpty && _posServer != server) {
      _savePosition(immediate: true);
    }
    final saved = await Store.loadEmbyHomePosition(server);
    if (!mounted) return;
    final oldScroll = _homeScroll;
    final oldCarousel = _carousel;
    _posServer = server;
    _carouselPage = saved?.carousel ?? 0;
    _pendingOffset =
        (saved != null && saved.offset > 0) ? saved.offset : null;
    _homeScroll =
        ScrollController(initialScrollOffset: saved?.offset ?? 0)
          ..addListener(_onHomeScroll);
    _carousel = PageController(initialPage: _carouselPage);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      oldScroll.dispose();
      oldCarousel.dispose();
    });
  }

  /// 数据上屏后把滚动靠向恢复目标：内容还不够高时先钳到
  /// 底部，分区渐进填充后再继续靠；全量加载完仍不够高
  /// 就钳在底部收尾。轮播张号超界钳到最后一张。
  void _applyPendingRestore({bool finish = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final items = _carouselItems;
      if (items.isNotEmpty && _carouselPage >= items.length) {
        _carouselPage = items.length - 1;
        if (_carousel.hasClients) _carousel.jumpToPage(_carouselPage);
      }
      final target = _pendingOffset;
      if (target == null) return;
      if (!_homeScroll.hasClients) {
        if (finish) _pendingOffset = null;
        return;
      }
      final pos = _homeScroll.position;
      final dest = target.clamp(0.0, pos.maxScrollExtent);
      if ((pos.pixels - dest).abs() > 0.5) _homeScroll.jumpTo(dest);
      if (pos.maxScrollExtent >= target || finish) _pendingOffset = null;
    });
  }

  void _start() {
    _started = true;
    _loadServers();
  }

  Future<void> _loadServers() async {
    // loadEmbyServers 内含旧点播源订阅迁移（已有服务器不丢）
    final both = await Future.wait<dynamic>(
        [Store.loadEmbyServers(), Store.loadEmbyCurrent()]);
    final servers = both[0] as List<EmbyServer>;
    final currentKey = both[1] as String;
    // 预连接所有已创建服务器，点进去省握手
    for (final s in servers) {
      EmbySpider.warm(s.server);
    }
    if (!mounted) return;
    setState(() {
      _servers = servers;
      _current = servers.where((e) => e.server == currentKey).firstOrNull ??
          servers.firstOrNull;
      _loading = false;
    });
    // 不自动进某个服：停在资源库服务器列表，点服直达其首页。
    _refreshServerMeta();
    _loadAlistSites();
    _loadInstances();
    _refreshShownClouds();
    // 首页选源指定了服务器：直接进入其首页（加密服仍先验 PIN，
    // 取消则停在服务器列表）。
    if (widget.initialServer.isNotEmpty && !_entered) {
      final target =
          servers.where((e) => e.server == widget.initialServer).firstOrNull;
      if (target != null) _enterServer(target);
    }
  }

  /// 资源库卡片数据：在线探测 + 备用线路数 + 统计缓存刷新 +
  /// 上次播放（历史兜底）。并发上限 3，不拖慢列表显示；
  /// 统计只在没拉到或超过 12 小时时重拉，拉到落盘缓存。
  Future<void> _refreshServerMeta() async {
    if (_metaRefreshing || _servers.isEmpty) return;
    _metaRefreshing = true;
    _lastProbeAtMs = DateTime.now().millisecondsSinceEpoch;
    try {
      // 上次播放兜底：旧版没记录时用观看历史同源名最新一条
      try {
        final history = await Store.loadHistory();
        for (final h in history) {
          if (h.sourceName.isEmpty) continue;
          final prev = _historyPlayedAt[h.sourceName] ?? 0;
          if (h.updatedAtMs > prev) {
            _historyPlayedAt[h.sourceName] = h.updatedAtMs;
          }
        }
      } catch (_) {}
      final queue = [..._servers];
      Future<void> worker() async {
        while (queue.isNotEmpty) {
          final srv = queue.removeAt(0);
          try {
            final cfg = await SourceConfigs.load(srv.server);
            if (mounted) {
              setState(() => _backupCounts[srv.server] =
                  cfg.backupServers.where((e) => e.isNotEmpty).length);
            }
          } catch (_) {}
          final online = await EmbySpider.probeOnline(srv.server);
          if (!mounted) return;
          setState(() => _online[srv.server] = online);
          final stale = srv.movieCount < 0 ||
              DateTime.now().millisecondsSinceEpoch - srv.countsAtMs >
                  12 * 3600 * 1000;
          if (online && stale) {
            try {
              final counts =
                  await EmbySpider(name: srv.name, server: srv.server)
                      .itemCounts();
              if (counts != null && !counts.isEmpty) {
                await Store.saveEmbyCounts(
                    srv.server, counts.movies, counts.series);
                if (!mounted) return;
                setState(() {
                  _servers = [
                    for (final e in _servers)
                      if (e.server == srv.server)
                        e.copyWith(
                            movieCount: counts.movies,
                            seriesCount: counts.series,
                            countsAtMs:
                                DateTime.now().millisecondsSinceEpoch)
                      else
                        e,
                  ];
                });
              }
            } catch (_) {}
          }
        }
      }

      await Future.wait([for (var i = 0; i < 3; i++) worker()]);
    } finally {
      _metaRefreshing = false;
    }
  }

  /// AList 站点只读订阅缓存（不发网络请求），按订阅添加
  /// 顺序、订阅内顺序排列；没缓存的订阅等点播源打开过再出现。
  Future<void> _loadAlistSites() async {
    try {
      final subs = await Store.loadSubscriptions();
      final out = <Site>[];
      final seen = <String>{};
      // 各订阅缓存并行读，保持原顺序合并
      final enabled = subs.where((e) => e.enabled).toList();
      final allSites = await Future.wait(
          [for (final sub in enabled) TvBox.cachedSites(sub.url)]);
      for (final sites in allSites) {
        if (sites == null) continue;
        for (final site in sites) {
          if (site.type == 10 && seen.add(site.key)) out.add(site);
        }
      }
      if (!mounted) return;
      setState(() => _alistSites = out);
    } catch (_) {}
  }

  /// 「媒体库」卡：弹已添加服务器列表直达，或添加新服务器。
  void _mediaLibrarySheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          for (final s in _servers)
            ListTile(
              leading: const Icon(Icons.dns_outlined),
              title: Text(s.name),
              subtitle: Text(s.remark.isEmpty ? 'Emby / Jellyfin' : s.remark),
              onTap: () {
                Navigator.pop(ctx);
                _enterServer(s);
              },
            ),
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('添加 Emby / Jellyfin 服务器'),
            onTap: () {
              Navigator.pop(ctx);
              _addServer();
            },
          ),
        ]),
      ),
    );
  }

  /// 从服务器首页返回列表时刷新卡片（上次播放/统计可能已更新）。
  Future<void> _backToList() async {
    _savePosition(immediate: true);
    final servers = await Store.loadEmbyServers();
    if (!mounted) return;
    setState(() {
      _servers = servers;
      _entered = false;
    });
    _loadAlistSites();
    _refreshShownClouds();
    // 回到资源库列表即自动重测连接（呼吸灯先灰后绿/红）
    _autoProbe(force: true);
  }

  // 服务器首页是同一页内的状态切换（_entered），不是新路由：
  // 资源库 tab 内没有可 pop 的路由，Cupertino 边缘左滑
  // 无处可退。返回必须走这里：首页选源直达（initialServer）
  // 退出整页，其余先回服务器列表。防边缘手势与按钮重复触发。
  bool _backing = false;
  double _edgeDragDx = 0;

  Future<void> _handleBack() async {
    if (_backing || !_entered) return;
    _backing = true;
    try {
      if (widget.initialServer.isNotEmpty && Navigator.canPop(context)) {
        _savePosition(immediate: true);
        Navigator.pop(context);
      } else {
        await _backToList();
      }
    } finally {
      _backing = false;
    }
  }

  int _loadSeq = 0;

  Future<void> _loadHome() async {
    final spider = _spider;
    if (spider == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final seq = ++_loadSeq;
    // 有缓存先秒开显示，后台静默刷新，不转圈
    final cached = spider.cachedHome;
    if (cached != null) {
      setState(() {
        _libraries = cached.libraries;
        _resume = cached.resume;
        _latest = cached.latest;
        _sections = Map.of(cached.sections);
        _totals = Map.of(cached.totals);
        _counts = cached.counts;
        _loading = false;
        _error = null;
      });
      _applyPendingRestore();
      _armCarousel();
    } else {
      setState(() {
        _loading = true;
        _error = null;
        // 无缓存多半是刚切服：清掉上个服的数量/统计，别串服显示
        _totals = {};
        _counts = null;
      });
    }
    try {
      // 核心三路并行先上屏，分区逐个渐进填充
      final core = await spider.homeCore();
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _libraries = core.libraries;
        _resume = core.resume;
        _latest = core.latest;
        if (core.counts != null) {
          _counts = core.counts;
          // 顺手更新资源库卡片的电影/节目数缓存
          final cur = _current;
          if (cur != null && !core.counts!.isEmpty) {
            Store.saveEmbyCounts(
                cur.server, core.counts!.movies, core.counts!.series);
            _servers = [
              for (final e in _servers)
                if (e.server == cur.server)
                  e.copyWith(
                      movieCount: core.counts!.movies,
                      seriesCount: core.counts!.series,
                      countsAtMs: DateTime.now().millisecondsSinceEpoch)
                else
                  e,
            ];
          }
        }
        _loading = false;
        _error = null;
        // 轮播不重置回第一张：恢复离开时那张，超界在
        // _applyPendingRestore 里钳制。
      });
      _applyPendingRestore();
      _armCarousel();
      final sec = await spider.homeSections(core.libraries,
          onSection: (libId, items, total) {
        if (!mounted || seq != _loadSeq) return;
        setState(() {
          _sections = {..._sections, libId: items};
          if (total > 0) _totals = {..._totals, libId: total};
        });
        _applyPendingRestore();
      });
      if (!mounted || seq != _loadSeq) return;
      EmbySpider.cacheHome(spider.server, (
        libraries: core.libraries,
        resume: core.resume,
        latest: core.latest,
        sections: sec.sections,
        totals: sec.totals,
        counts: core.counts ?? _counts,
      ));
      _applyPendingRestore(finish: true);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      _applyPendingRestore(finish: true);
      // 已有缓存内容时刷新失败不挡页面
      if (cached != null) return;
      setState(() {
        _loading = false;
        _error = EmbySpider.friendlyError(e, _current!.server);
      });
    }
  }

  List<EmbyItem> get _carouselItems {
    final seen = <String>{};
    return [
      for (final e in [..._latest, ..._resume])
        if (seen.add(e.id)) e,
    ].take(10).toList();
  }

  final _carouselPrefetched = <String>{};

  /// 预加载当前页之后 3 张 + 前 1 张轮播图到磁盘缓存（低优先
  /// 不抢可见封面并发）：自动轮播 5 秒一翻，旧实现翻到才开始
  /// 下大图，每张都慢。已排过的 URL 不重复排。
  void _prefetchCarousel() {
    final items = _carouselItems;
    if (items.length < 2) return;
    final urls = <({String url, Map<String, String> headers})>[];
    for (final off in [1, 2, 3, -1]) {
      final it = items[(_carouselPage + off) % items.length];
      final u = _carouselHdUrl(
          it.backdrop.isNotEmpty ? it.backdrop : it.poster);
      if (u.isNotEmpty && _carouselPrefetched.add(u)) {
        urls.add((url: u, headers: const <String, String>{}));
      }
    }
    if (urls.isNotEmpty) {
      CoverImage.prefetchAll(urls, concurrency: 2);
    }
  }

  void _armCarousel() {
    _prefetchCarousel();
    _carouselTimer?.cancel();
    if (_carouselItems.length < 2) return;
    _carouselTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || !widget.active || !_carousel.hasClients) return;
      final next = (_carouselPage + 1) % _carouselItems.length;
      _carousel.animateToPage(next,
          duration: const Duration(milliseconds: 450), curve: Curves.easeOut);
    });
  }

  void _toast(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  // ---------- 资源库右上角添加（照参考图） ----------
  // WebDAV/SMB/FTP | Emby/Jellyfin/Plex/绿联/飞牛 | 各网盘。
  // 全部真添加：Emby/Jellyfin 多服务器、网盘多账号实例、
  // WebDAV/SMB/FTP/Plex/绿联/飞牛/OneDrive/Dropbox/GDrive
  // 通用实例（extra_drive_page.dart，绿联/飞牛走 WebDAV 文件层）。

  Future<void> _loadInstances() async {
    final list = await LibraryInstances.load();
    if (!mounted) return;
    setState(() => _instances = list);
  }

  /// 刷新已展示网盘集合（已登录含失效）：登录/退出登录/
  /// 切回资源库/从网盘页返回后调用，卡片随即出现/消失。
  Future<void> _refreshShownClouds() async {
    try {
      final keys = await loadShownLibraryCloudKeys();
      if (!mounted) return;
      setState(() => _shownCloudKeys = keys);
    } catch (_) {}
  }

  Future<void> _addMenu() async {
    final action = await showDialog<String>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.35),
      builder: (ctx) {
        Widget row(String value, Widget icon, String label,
            {bool ready = true}) {
          return InkWell(
            onTap: () => Navigator.pop(ctx, value),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
              child: Row(children: [
                SizedBox(width: 42, height: 42, child: Center(child: icon)),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(label,
                      style: TextStyle(
                          fontSize: 17,
                          color: ready ? Colors.white : Colors.white60)),
                ),
                if (!ready)
                  const Text('未接入',
                      style: TextStyle(fontSize: 12, color: Colors.white38)),
              ]),
            ),
          );
        }

        Widget brand(String key, IconData fb, Color c) => BrandIcon(key,
            size: 40, fallback: Icon(fb, color: c, size: 34));
        Widget glyph(IconData i, Color c) => Icon(i, color: c, size: 36);
        const divider = Padding(
          padding: EdgeInsets.symmetric(horizontal: 20, vertical: 6),
          child: Divider(height: 1, color: Colors.white24),
        );
        return Align(
          alignment: Alignment.topRight,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 64, 12, 24),
            child: Material(
              color: Colors.transparent,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(28),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                  child: Container(
                    width: 308,
                    constraints: BoxConstraints(
                        maxHeight: MediaQuery.sizeOf(ctx).height * 0.78),
                    decoration: BoxDecoration(
                      color: const Color(0xFF2A2A2E).withValues(alpha: 0.82),
                      borderRadius: BorderRadius.circular(28),
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.14)),
                    ),
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      children: [
                        row('webdav', glyph(Icons.folder, Colors.green),
                            'WebDAV' ),
                        row('smb', glyph(Icons.folder, Colors.redAccent),
                            'SMB' ),
                        row('ftp', glyph(Icons.folder, Colors.orange), 'FTP' ),
                        divider,
                        row(
                            'emby',
                            glyph(Icons.play_circle_fill,
                                const Color(0xFF52B54B)),
                            'Emby'),
                        row('jellyfin',
                            glyph(Icons.play_circle, const Color(0xFFAA5CC3)),
                            'Jellyfin'),
                        row('plex',
                            glyph(Icons.play_arrow, const Color(0xFFE5A00D)),
                            'Plex' ),
                        row('ugreen', glyph(Icons.dns, Colors.white70), '绿联云' ),
                        row('fnos', glyph(Icons.movie, Colors.blueAccent),
                            '飞牛影视' ),
                        divider,
                        row('cloud:115',
                            brand('pan115', Icons.storage, Colors.teal),
                            '115 网盘'),
                        row('cloud:123',
                            brand('pan123', Icons.storage, Colors.blue),
                            '123 云盘'),
                        row('cloud:guangya',
                            brand('guangya', Icons.wb_sunny, Colors.amber),
                            '光鸭云盘'),
                        row('cloud:baidu',
                            brand('baidu', Icons.cloud, Colors.indigoAccent),
                            '百度网盘'),
                        row('cloud:ali',
                            brand('ali', Icons.cloud, Colors.deepPurpleAccent),
                            '阿里网盘'),
                        row('cloud:quark',
                            brand('quark', Icons.cloud, Colors.lightBlue),
                            '夸克网盘'),
                        row('cloud:uc',
                            brand('uc', Icons.cloud, Colors.orange), 'UC 网盘'),
                        row('cloud:tianyi',
                            brand('tianyi', Icons.cloud, Colors.redAccent),
                            '天翼云盘'),
                        row('cloud:pikpak',
                            brand('pikpak', Icons.cloud, Colors.blueAccent),
                            'PikPak 网盘'),
                        row('cloud:xunlei',
                            brand('xunlei', Icons.bolt, Colors.blueAccent),
                            '迅雷云盘'),
                        row('cloud:yidong',
                            brand('yidong', Icons.cloud, Colors.blue),
                            '移动云盘'),
                        row('onedrive',
                            glyph(Icons.cloud, const Color(0xFF28A8EA)),
                            'OneDrive' ),
                        row('dropbox',
                            glyph(Icons.cloud, const Color(0xFF0061FF)),
                            'Dropbox' ),
                        row('gdrive',
                            glyph(Icons.cloud, const Color(0xFF34A853)),
                            'Google Drive' ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (action == null || !mounted) return;
    if (action == 'emby' || action == 'jellyfin') {
      await _addServer();
      return;
    }
    if (action.startsWith('cloud:')) {
      final id = action.substring(6);
      // 默认不展示未登录网盘：未登录时从这里登录内置账号，
      // 登录成功卡片出现在列表；已登录再点是添加多账号实例。
      await _refreshShownClouds();
      if (!mounted) return;
      if (id == 'guangya') {
        if (!_shownCloudKeys.contains('guangya')) {
          await Navigator.push(context,
              MaterialPageRoute(builder: (_) => const GuangyaPage()));
          await _refreshShownClouds();
          if (mounted && _shownCloudKeys.contains('guangya')) {
            _toast('已添加「光鸭云盘」');
          }
        } else {
          final inst = await LibraryInstances.createGuangya();
          await _openInstance(inst, isNew: true);
        }
      } else {
        final kind = cloudKindFromId(id);
        if (kind == null) return;
        if (!_shownCloudKeys.contains(libraryCloudKey(kind))) {
          CloudDrives.markOpened(kind);
          await Navigator.push(context,
              MaterialPageRoute(builder: (_) => CloudDrivePage(kind: kind)));
          await _refreshShownClouds();
          if (mounted &&
              _shownCloudKeys.contains(libraryCloudKey(kind))) {
            _toast('已添加「${kind.label}」');
          }
        } else {
          final inst = await LibraryInstances.create(kind);
          await _openInstance(inst, isNew: true);
        }
      }
      return;
    }
    if (LibraryInstance.extraKindLabels.containsKey(action)) {
      final inst = await LibraryInstances.createExtra(action);
      await _openInstance(inst, isNew: true);
      return;
    }
    _toast('暂不能添加');
  }

  /// 打开多账号实例：凭据换入引擎 → 进网盘页 →
  /// 返回时写回槽位并恢复内置卡账号。
  /// 新添加未登录就返回：删掉空实例，不留假卡。
  Future<void> _openInstance(LibraryInstance inst,
      {bool isNew = false}) async {
    await LibraryInstances.activate(inst);
    if (!mounted) return;
    final kind = inst.kind;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => inst.isExtra
            ? ExtraDrivePage(inst: inst)
            : inst.isGuangya
                ? const GuangyaPage()
                : CloudDrivePage(kind: kind!),
      ),
    );
    final loggedIn = await LibraryInstances.deactivate(inst);
    if (isNew && !loggedIn) {
      await LibraryInstances.remove(inst);
      _toast('未登录，已取消添加「${inst.name}」');
    } else if (isNew) {
      _toast('已添加「${inst.name}」');
    }
    await _loadInstances();
    await _refreshShownClouds();
  }

  Widget _instanceCard(LibraryInstance inst) {
    final cs = Theme.of(context).colorScheme;
    final iconKey = switch (inst.kindId) {
      '115' => 'pan115',
      '123' => 'pan123',
      _ => inst.kindId,
    };
    final quota = inst.quotaTotal > 0
        ? LibraryInstances.formatQuota(inst.quotaUsed, inst.quotaTotal)
        : '已登录';
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tint = brandIconColors[iconKey] ?? cs.primary;
    final timeText = _relativeTime(
        inst.lastOpenedMs > 0 ? inst.lastOpenedMs : inst.lastLoginMs);
    return GestureDetector(
      onTap: () => _openInstance(inst),
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 14, 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(26),
          gradient: RadialGradient(
            center: const Alignment(0.85, -0.75),
            radius: 1.5,
            colors: dark
                ? [
                    Color.alphaBlend(
                        tint.withValues(alpha: 0.48),
                        const Color(0xFF141516)),
                    Color.alphaBlend(
                        tint.withValues(alpha: 0.14),
                        const Color(0xFF1B1C1E)),
                  ]
                : [
                    Color.alphaBlend(tint.withValues(alpha: 0.30), Colors.white),
                    Color.alphaBlend(tint.withValues(alpha: 0.05), Colors.white),
                  ],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Row(children: [
                  Flexible(
                    child: Text(inst.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 14,
                            height: 1.15,
                            fontWeight: FontWeight.w700)),
                  ),
                  const SizedBox(width: 5),
                  // 实例卡呼吸灯：实例只在登录成功后存在，
                  // 绿呼吸与内置网盘/服务器卡同一组件。
                  // 单实例是否失效暂无记录（过期标记只认当前
                  // 凭据槽），不冒充红灯。
                  const Padding(
                    padding: EdgeInsets.only(bottom: 10),
                    child: BreathingDot(
                        color: BreathingDot.okColor, semanticsLabel: '已登录'),
                  ),
                ]),
              ),
              const SizedBox(width: 8),
              BrandIcon(iconKey,
                  size: 36,
                  fallback: Icon(Icons.cloud,
                      size: 32, color: cs.onSurfaceVariant)),
            ]),
            const Spacer(),
            // 多账号实例卡同内置已登录网盘：小字显示容量 +
            // 最近登录时间（无容量快照/无登录记录不编造），
            // 11.5 号贴卡底，不显示类型/最近打开/未打开。
            if (quota != '已登录') ...[
              Text(quota,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant)),
              const SizedBox(height: 2),
            ],
            Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Expanded(
                child: Text(quota == '已登录' ? quota : inst.typeLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
              ),
              // ⋯ 取消：原位置放上次打开/登录时间，菜单靠长按。
              if (timeText.isNotEmpty)
                Text(timeText,
                    style:
                        TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
            ]),
          ],
        ),
      ),
    );
  }

  Future<void> _instanceMenu(LibraryInstance inst) async {
    final action = await showModalBottomSheet<String>(
      context: Navigator.of(context, rootNavigator: true).context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(inst.name,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w700)),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.drive_file_rename_outline),
            title: const Text('编辑名称'),
            onTap: () => Navigator.pop(ctx, 'rename'),
          ),
          ListTile(
            leading: Icon(Icons.delete_outline,
                color: Theme.of(ctx).colorScheme.error),
            title: Text('删除此账号',
                style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
            onTap: () => Navigator.pop(ctx, 'delete'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (action == null || !mounted) return;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    if (!mounted) return;
    if (action == 'rename') {
      final ctl = TextEditingController(text: inst.name);
      final ok = await showDialog<bool>(
        context: Navigator.of(context, rootNavigator: true).context,
        builder: (ctx) => AlertDialog(
          title: const Text('编辑名称'),
          content: TextField(
              controller: ctl,
              autofocus: true,
              decoration: const InputDecoration(labelText: '账号名称')),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('保存')),
          ],
        ),
      );
      if (ok == true && ctl.text.trim().isNotEmpty) {
        await LibraryInstances.update(inst.copyWith(name: ctl.text.trim()));
        await _loadInstances();
      }
    } else if (action == 'delete') {
      final ok = await confirmDelete(context,
          title: '删除「${inst.name}」？',
          content: '只删除本机保存的这个账号登录状态，网盘里的文件不受影响。');
      if (!ok) return;
      await LibraryInstances.remove(inst);
      await _loadInstances();
      _toast('已删除「${inst.name}」');
    }
  }

  Future<void> _addServer() async {
    final r = await Navigator.push<EmbyAddResult>(
      context,
      MaterialPageRoute(builder: (_) => const EmbyAddPage()),
    );
    if (r == null || !mounted) return;
    _toast('正在登录服务器…');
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
      // 重新添加同一服务器：保留图标/锁/统计/上次播放
      final oldEntry =
          _servers.where((e) => e.server == r.server).firstOrNull;
      final entry = (oldEntry ??
              EmbyServer(
                  name: name,
                  server: r.server,
                  remark: r.remark,
                  addedAtMs: DateTime.now().millisecondsSinceEpoch))
          .copyWith(name: name, remark: r.remark);
      final servers = [
        for (final e in _servers)
          if (e.server != r.server) e,
        entry,
      ];
      await Store.saveEmbyServers(servers);
      await Store.saveEmbyCurrent(r.server);
      if (!mounted) return;
      await _prepareEnter(entry.server);
      if (!mounted) return;
      setState(() {
        _servers = servers;
        _current = entry;
        _entered = true; // 创建好直接进入该服务器首页
      });
      _toast('已添加服务器「$name」');
      await _loadHome();
    } catch (e) {
      _toast('添加失败：${EmbySpider.friendlyError(e, r.server)}');
    }
  }

  /// 左上角胶囊菜单（参考 Okemby）：毛玻璃大圆角面板从
  /// 左上展开——刷新首页 / 媒体管理 / 切换线路 / 分隔线 /
  /// 媒体库（全部服务器，当前打勾）/ 资源库全部条目。
  /// 点任意一项直达对应页面。返回键已取消，靠左边缘右滑
  /// 返回（见 build 里边缘条 + PopScope）。
  Future<void> _capsuleMenu() async {
    final cur = _current;
    // 菜单要罗列资源库全部：实例/AList 可能还没加载
    // （首页选源直达时），打开前补齐；备用线路读当前服配置。
    await Future.wait(
        [_loadInstances(), _loadAlistSites(), _refreshShownClouds()]);
    final cfg =
        cur == null ? null : await SourceConfigs.load(cur.server);
    if (!mounted) return;
    final backups = [
      for (final b in cfg?.backupServers ?? const <String>[])
        if (b.trim().isNotEmpty) b.trim(),
    ];
    final lines = [if (cur != null) cur.server, ...backups];
    final currentBase = _spider?.currentBase ?? cur?.server ?? '';
    var linesOpen = false;
    final action = await showDialog<String>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.18),
      builder: (ctx) {
        final dark = Theme.of(ctx).brightness == Brightness.dark;
        final fg = dark ? Colors.white : const Color(0xFF1A1C1E);
        final sub = fg.withValues(alpha: 0.55);
        Widget row(String? value, String label,
            {bool check = false,
            bool chevron = false,
            bool enabled = true,
            String? trailing}) {
          return InkWell(
            onTap: enabled && value != null
                ? () => Navigator.pop(ctx, value)
                : null,
            child: Padding(
              padding:
                  const EdgeInsets.symmetric(horizontal: 22, vertical: 13),
              child: Row(children: [
                SizedBox(
                  width: 28,
                  child: check
                      ? Icon(Icons.check, size: 20, color: fg)
                      : null,
                ),
                Expanded(
                  child: Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 17,
                          color: enabled ? fg : sub)),
                ),
                if (trailing != null)
                  Text(trailing,
                      style: TextStyle(fontSize: 13, color: sub)),
                if (chevron)
                  Icon(Icons.chevron_right, size: 20, color: sub),
              ]),
            ),
          );
        }

        Widget section(String label) => Padding(
              padding: const EdgeInsets.fromLTRB(50, 14, 22, 4),
              child: Text(label,
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: sub)),
            );
        const divider = Padding(
          padding: EdgeInsets.symmetric(horizontal: 22, vertical: 6),
          child: Divider(height: 1),
        );
        String hostOf(String url) =>
            Uri.tryParse(url)?.host ?? url;
        return StatefulBuilder(
          builder: (ctx, setLocal) => Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                  12,
                  MediaQuery.paddingOf(ctx).top + 6,
                  24,
                  24),
              child: Material(
                color: Colors.transparent,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(28),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                    child: Container(
                      width: 330,
                      constraints: BoxConstraints(
                          maxWidth: MediaQuery.sizeOf(ctx).width * 0.86,
                          maxHeight:
                              MediaQuery.sizeOf(ctx).height * 0.84),
                      decoration: BoxDecoration(
                        color: (dark
                                ? const Color(0xFF242428)
                                : Colors.white)
                            .withValues(alpha: dark ? 0.72 : 0.66),
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(
                            color: dark
                                ? Colors.white.withValues(alpha: 0.22)
                                : Colors.white.withValues(alpha: 0.9),
                            width: 0.8),
                      ),
                      child: ListView(
                        shrinkWrap: true,
                        padding:
                            const EdgeInsets.symmetric(vertical: 12),
                        children: [
                          row('refresh', '刷新首页'),
                          row('manage', '媒体管理'),
                          InkWell(
                            onTap: backups.isEmpty
                                ? null
                                : () => setLocal(
                                    () => linesOpen = !linesOpen),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 22, vertical: 13),
                              child: Row(children: [
                                const SizedBox(width: 28),
                                Expanded(
                                  child: Text('切换线路',
                                      style: TextStyle(
                                          fontSize: 17,
                                          color: backups.isEmpty
                                              ? sub
                                              : fg)),
                                ),
                                if (backups.isEmpty)
                                  Text('无备用线路',
                                      style: TextStyle(
                                          fontSize: 13, color: sub))
                                else
                                  Icon(
                                      linesOpen
                                          ? Icons.expand_more
                                          : Icons.chevron_right,
                                      size: 20,
                                      color: sub),
                              ]),
                            ),
                          ),
                          if (linesOpen)
                            for (var i = 0; i < lines.length; i++)
                              row('line:${lines[i]}',
                                  i == 0
                                      ? '主线路 · ${hostOf(lines[i])}'
                                      : '备用线路$i · ${hostOf(lines[i])}',
                                  check: lines[i] == currentBase),
                          divider,
                          section('媒体库'),
                          for (final s in _servers)
                            row('server:${s.server}', s.name,
                                check: s.server == cur?.server),
                          row('add', '添加服务器'),
                          divider,
                          section('资源库'),
                          row('local', '本地文件'),
                          row('photos', '相册视频'),
                          row('link', '网络链接'),
                          // 与资源库列表一致：未登录网盘不罗列，
                          // 想展示去资源库右上角添加登录。
                          for (final kind in CloudKind.values)
                            if (_shownCloudKeys
                                .contains(libraryCloudKey(kind)))
                              row('cloud:${kind.id}', kind.label),
                          if (_shownCloudKeys.contains('guangya'))
                            row('guangya', '光鸭云盘'),
                          for (final inst in _instances)
                            row('inst:${inst.id}', inst.name,
                                trailing: inst.typeLabel),
                          for (final site in _alistSites)
                            row('alist:${site.key}', site.name,
                                trailing: 'AList'),
                          row('private', '本地私密'),
                          row('iptv', 'IPTV'),
                          row('bilibili', '哔哩哔哩'),
                          row('douyin', '抖音'),
                          row('hongguo', '红果短剧'),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (action == null || !mounted) return;
    // 等菜单关闭动画走完再跳转，避免点了像没反应。
    await Future<void>.delayed(const Duration(milliseconds: 60));
    if (!mounted) return;
    if (action == 'refresh') {
      await _loadHome();
      return;
    }
    if (action == 'manage') {
      // 媒体管理 = 回资源库列表（卡片 ⋯ 管理、右上添加）
      await _backToList();
      return;
    }
    if (action == 'add') {
      await _addServer();
      return;
    }
    if (action.startsWith('line:')) {
      final line = action.substring(5);
      _spider?.useBase(line);
      _toast('已切换线路');
      await _loadHome();
      return;
    }
    if (action.startsWith('server:')) {
      final target =
          _servers.where((e) => e.server == action.substring(7)).firstOrNull;
      if (target == null || target.server == _current?.server) return;
      // 点服务器直接进入其首页并恢复其位置（加密服先验 PIN）
      if (!await _ensureUnlocked(target)) return;
      if (mounted) await _prepareEnter(target.server);
      if (!mounted) return;
      setState(() {
        _current = target;
        _entered = true;
      });
      await Store.saveEmbyCurrent(target.server);
      await _loadHome();
      return;
    }
    if (action.startsWith('cloud:')) {
      final kind = cloudKindFromId(action.substring(6));
      if (kind == null) return;
      CloudDrives.markOpened(kind);
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => CloudDrivePage(kind: kind)));
      await _refreshShownClouds();
      return;
    }
    if (action == 'guangya') {
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => const GuangyaPage()));
      await _refreshShownClouds();
      return;
    }
    if (action.startsWith('inst:')) {
      final inst =
          _instances.where((e) => e.id == action.substring(5)).firstOrNull;
      if (inst != null) await _openInstance(inst);
      return;
    }
    if (action.startsWith('alist:')) {
      final site =
          _alistSites.where((e) => e.key == action.substring(6)).firstOrNull;
      if (site != null) {
        await Navigator.push(
            context, MaterialPageRoute(builder: (_) => SitePage(site: site)));
      }
      return;
    }
    switch (action) {
      case 'local':
        openLibraryLocalSheet(context);
      case 'photos':
        playFromPhotos(context);
      case 'link':
        playFromLink(context);
      case 'private':
        openLocalPrivate(context);
      case 'iptv':
        openLibraryIptv(context);
      case 'bilibili':
        await Navigator.push(
            context,
            MaterialPageRoute(
                builder: (_) => const SitePage(
                    site: Site(
                        key: 'bilibili',
                        name: '哔哩哔哩',
                        type: 14,
                        api: 'bilibili://'))));
      case 'douyin':
        await Navigator.push(
            context,
            MaterialPageRoute(
                builder: (_) => const SitePage(
                    site: Site(
                        key: 'douyin',
                        name: '抖音',
                        type: 15,
                        api: 'douyin://'))));
      case 'hongguo':
        await Navigator.push(
            context,
            MaterialPageRoute(
                builder: (_) => const SitePage(
                    site: Site(
                        key: 'hongguo',
                        name: '红果短剧',
                        type: 16,
                        api: 'hongguo://'))));
    }
  }

  Future<void> _search() async {
    final spider = _spider;
    if (spider == null) return;
    final keyword = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final ctl = TextEditingController();
        return AlertDialog(
          title: const Text('搜索 Emby'),
          content: ClearableSearchField(
            controller: ctl,
            autofocus: true,
            decoration: const InputDecoration(hintText: '片名'),
            onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
                child: const Text('搜索')),
          ],
        );
      },
    );
    if (keyword == null || keyword.isEmpty || !mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _EmbySearchPage(
            spider: spider, server: _current!, keyword: keyword),
      ),
    );
  }

  void _openItem(EmbyItem item) {
    final spider = _spider;
    if (spider == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            EmbyDetailPage(spider: spider, server: _current!, item: item),
      ),
    );
  }

  Widget _img(String url,
      {BoxFit fit = BoxFit.cover,
      int cacheWidth = 600,
      Widget? placeholder}) {
    return CoverImage(
      url: url,
      fit: fit,
      cacheWidth: cacheWidth,
      // Emby 封面已按尺寸下发，再后台升一档是双份下载
      // 抢并发，网格封面慢的主因之一。
      hdUpgrade: false,
      placeholder: placeholder ??
          Container(
        color: const Color(0xFF2A2A2E),
        child: const Center(
            child: Icon(Icons.movie_outlined, color: Colors.white38, size: 36)),
      ),
    );
  }

  Widget _posterCard(EmbyItem item, {double width = 118}) {
    return GestureDetector(
      onTap: () => _openItem(item),
      child: SizedBox(
        width: width,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          AspectRatio(
            aspectRatio: 0.70,
            child: Stack(children: [
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: _img(item.poster, cacheWidth: 360),
                ),
              ),
              Positioned.fill(child: _PosterBadges(item)),
            ]),
          ),
          const SizedBox(height: 6),
          Text(item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600)),
          Text(
            [
              if (item.year != null) '${item.year}',
              if (item.positionSec > 0)
                '看到 ${(item.positionSec / 60).floor()} 分钟',
            ].join(' · '),
            maxLines: 1,
            style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ]),
      ),
    );
  }

  Widget _sectionHead(String title, {String? trailing, VoidCallback? onTap}) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 22, 12, 10),
      child: Row(children: [
        Expanded(
          child: Text(title,
              style:
                  const TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
        ),
        if (trailing != null)
          GestureDetector(
            onTap: onTap,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(trailing,
                    style: TextStyle(
                        fontSize: 15,
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant)),
                Icon(Icons.chevron_right,
                    size: 18,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ]),
            ),
          ),
      ]),
    );
  }

  Widget _rail(List<EmbyItem> items, String storageId) {
    // 左右留白收窄到 12，按屏宽反算卡宽：手机正好完整露出三列，
    // 左右对称，第三张右边不被裁切；宽屏露出更多列，同样整列对齐。
    return LayoutBuilder(builder: (context, constraints) {
      const side = 12.0;
      const gap = 12.0;
      final w = constraints.maxWidth;
      final cols = w >= 900 ? 6 : (w >= 600 ? 4 : 3);
      final cardW = (w - side * 2 - gap * (cols - 1)) / cols;
      return SizedBox(
        height: cardW * 1.5 + 46,
        child: ListView.separated(
          // 横滑位置按服+分区记，返回/重进不回最左
          key: PageStorageKey(
              'emby-rail-${_current?.server ?? ''}-$storageId'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: side),
          itemCount: items.length,
          separatorBuilder: (_, __) => const SizedBox(width: gap),
          itemBuilder: (_, i) => _posterCard(items[i], width: cardW),
        ),
      );
    });
  }

  /// 轮播图 URL 抬档：只改 maxWidth/quality 数值，
  /// 同服务器同图；无尺寸参数原样返回。
  String _carouselHdUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.queryParameters.containsKey('maxWidth')) {
      return url;
    }
    final q = Map<String, String>.from(uri.queryParameters);
    final cur = int.tryParse(q['maxWidth'] ?? '') ?? 0;
    // 2026-12-22 加载慢：1920/q90 单张常 400-800KB 且服务器
    // 要现缩放，轮播显示宽约 390pt，1440/q85 像素少 44%、
    // 体积约减半，叠标题/渐变后清晰度差别看不出。
    final target = cur >= 1000 ? 1440 : 720;
    if (cur > 0 && cur != target) q['maxWidth'] = '$target';
    if (q.containsKey('quality')) q['quality'] = '85';
    return uri.replace(queryParameters: q).toString();
  }

  Widget _carouselView() {
    final items = _carouselItems;
    if (items.isEmpty) return const SizedBox(height: 90);
    // 指示点收进轮播图内底部叠加（2026-12-22），下方不再占一行。
    return Stack(children: [
      SizedBox(
        height: 430,
        child: PageView.builder(
          controller: _carousel,
          itemCount: items.length,
          onPageChanged: (page) {
            setState(() => _carouselPage = page);
            _savePosition();
            _prefetchCarousel();
          },
          itemBuilder: (_, idx) {
            final item = items[idx];
            return GestureDetector(
              onTap: () => _openItem(item),
              child: Stack(fit: StackFit.expand, children: [
                // 大图下缘渐隐溶入下方模糊色彩层，无硬轮廓：
                // 上 55% 清晰，往下 alpha 渐到 0（参考图）。
                ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) => const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.white, Colors.white, Colors.transparent],
                    stops: [0, 0.55, 1],
                  ).createShader(rect),
                  // 渐进显示：poster 已被下方横排卡下过（同 URL
                  // 磁盘缓存命中），先模糊铺底即时上屏，backdrop
                  // 1440/q85 到达后盖上，不再整块黑等大图。
                  child: Stack(fit: StackFit.expand, children: [
                    if (item.backdrop.isNotEmpty && item.poster.isNotEmpty)
                      RepaintBoundary(
                        child: Transform.scale(
                        scale: 1.08,
                        child: ImageFiltered(
                          imageFilter:
                              ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                          child: _img(item.poster,
                              cacheWidth: 480,
                              placeholder:
                                  const ColoredBox(color: Color(0xFF2A2A2E))),
                        ),
                        ),
                      ),
                    _img(
                        _carouselHdUrl(item.backdrop.isNotEmpty
                            ? item.backdrop
                            : item.poster),
                        cacheWidth: 1440,
                        placeholder: const SizedBox.expand()),
                  ]),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: 0.18),
                        Colors.transparent,
                      ],
                      stops: const [0, 0.35],
                    ),
                  ),
                ),
                Positioned(
                  left: 24,
                  right: 24,
                  bottom: 46,
                  child: Column(children: [
                    Text(item.name,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 30, fontWeight: FontWeight.w800)),
                    if (item.year != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text('${item.year}',
                            style: TextStyle(
                                fontSize: 15,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ),
                    if (item.overview.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(item.overview,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ),
                  ]),
                ),
              ]),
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
              for (var i = 0; i < items.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 250),
                  width: i == _carouselPage ? 18 : 7,
                  height: 7,
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  decoration: BoxDecoration(
                    color: i == _carouselPage
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(context)
                            .colorScheme
                            .onSurfaceVariant
                            .withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
            ],
          ),
        ),
      ),
    ]);
  }

  /// 底部统计三卡：电影/节目/集数，渐变数字深色圆角卡（参考图）。
  /// 数据拉不到（_counts 为 null）或全零时整排不显示，不显示假数。
  Widget _statsCards() {
    final c = _counts;
    if (c == null || c.isEmpty) return const SizedBox.shrink();
    Widget card(int value, String label) => Expanded(
          child: Container(
            height: 64,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF1D1D24),
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: ShaderMask(
                      shaderCallback: (rect) => const LinearGradient(
                        colors: [
                          Color(0xFFFF5A76),
                          Color(0xFFB388FF),
                          Color(0xFF4FC3F7),
                        ],
                      ).createShader(rect),
                      child: Text(_fmtCount(value),
                          maxLines: 1,
                          softWrap: false,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w400)),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(label,
                      style: const TextStyle(
                          color: Color(0xFFB9B9C4), fontSize: 12)),
                ]),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 28, 12, 8),
      child: Row(children: [
        card(c.movies, '电影'),
        const SizedBox(width: 12),
        card(c.series, '节目'),
        const SizedBox(width: 12),
        card(c.episodes, '集数'),
      ]),
    );
  }

  void _openFavorites() {
    final spider = _spider;
    if (spider == null || _current == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            _EmbyFavoritesPage(spider: spider, server: _current!),
      ),
    );
  }

  /// 顶栏右侧圆形毛玻璃按钮：与服名胶囊同高 44、同行对齐。
  Widget _topCircle(IconData icon, String tooltip, VoidCallback? onTap,
      {Color? iconColor}) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        onTap: onTap,
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: cs.brightness == Brightness.dark
                      ? [
                          Colors.white.withValues(alpha: 0.20),
                          Colors.white.withValues(alpha: 0.10),
                        ]
                      : [
                          Colors.white.withValues(alpha: 0.78),
                          Colors.white.withValues(alpha: 0.52),
                        ],
                ),
                border: Border.all(
                    color: cs.brightness == Brightness.dark
                        ? Colors.white.withValues(alpha: 0.34)
                        : Colors.white.withValues(alpha: 0.95),
                    width: 0.8),
              ),
              child: Icon(icon, size: 22, color: iconColor),
            ),
          ),
        ),
      ),
    );
  }

  Widget _libraryCards() {
    return SizedBox(
      height: 168,
      child: ListView.separated(
        key: PageStorageKey('emby-libs-${_current?.server ?? ''}'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: _libraries.length,
        separatorBuilder: (_, __) => const SizedBox(width: 14),
        itemBuilder: (_, i) {
          final lib = _libraries[i];
          final cover = (_sections[lib.id] ?? const []).firstOrNull;
          return GestureDetector(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => _EmbyLibraryPage(
                    spider: _spider!, server: _current!, library: lib),
              ),
            ),
            child: SizedBox(
              width: 250,
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(20),
                        child: Stack(fit: StackFit.expand, children: [
                          _img(cover?.backdrop.isNotEmpty == true
                              ? cover!.backdrop
                              : (cover?.poster ?? '')),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [
                                  Colors.black.withValues(alpha: 0.62),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                          Positioned(
                            left: 16,
                            bottom: 14,
                            child: Text(lib.name,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 21,
                                    fontWeight: FontWeight.w800)),
                          ),
                        ]),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(lib.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                  ]),
            ),
          );
        },
      ),
    );
  }

  Future<void> _enterServer(EmbyServer s) async {
    if (!await _ensureUnlocked(s)) return;
    if (!mounted) return;
    await _prepareEnter(s.server);
    if (!mounted) return;
    setState(() {
      _current = s;
      _entered = true;
    });
    Store.saveEmbyCurrent(s.server);
    // 记上次打开时间（卡片右下显示；没打开过显示添加/登录时间）。
    final opened = s.copyWith(
        lastOpenedAtMs: DateTime.now().millisecondsSinceEpoch);
    _servers = [
      for (final e in _servers) e.server == s.server ? opened : e
    ];
    _current = opened;
    await Store.saveEmbyServers(_servers);
    await _loadHome();
  }

  // ---------- 资源库卡片（参考图：两列网格） ----------

  static const _cardPalette = [
    Color(0xFF1E7A46), // 绿
    Color(0xFF8E2F3C), // 红
    Color(0xFF3D5A80), // 蓝灰
    Color(0xFF6D4C9F), // 紫
    Color(0xFF9A6A1F), // 琥珀
    Color(0xFF1F7A72), // 青
    Color(0xFF7A3B2E), // 棕红
    Color(0xFF44546A), // 灰蓝
  ];

  Color _serverColor(EmbyServer s) {
    if (s.color != 0) return Color(s.color);
    var h = 0;
    for (final c in s.server.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return _cardPalette[h % _cardPalette.length];
  }

  String _relativeTime(int ms) {
    if (ms <= 0) return '';
    final diff = DateTime.now().millisecondsSinceEpoch - ms;
    if (diff < 60 * 1000) return '刚刚';
    if (diff < 3600 * 1000) return '${diff ~/ (60 * 1000)}分钟前';
    if (diff < 24 * 3600 * 1000) return '${diff ~/ (3600 * 1000)}小时前';
    if (diff < 30 * 24 * 3600 * 1000) {
      return '${diff ~/ (24 * 3600 * 1000)}天前';
    }
    if (diff < 365 * 24 * 3600 * 1000) {
      return '${diff ~/ (30 * 24 * 3600 * 1000)}月前';
    }
    return '${diff ~/ (365 * 24 * 3600 * 1000)}年前';
  }

  int _lastPlayedMs(EmbyServer s) {
    final fromHistory = _historyPlayedAt[s.name] ?? 0;
    return s.lastPlayedAtMs > fromHistory ? s.lastPlayedAtMs : fromHistory;
  }

  Widget _serverCard(EmbyServer s) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 图标周边按图标颜色渐变：默认 Emby 绿标用绿色，
    // 自定义图标/颜色用服务器色调。
    final tint = (s.icon.isEmpty && s.color == 0)
        ? const Color(0xFF1FA855)
        : _serverColor(s);
    final online = _online[s.server];
    final backups = _backupCounts[s.server] ?? 0;
    final fg = dark ? Colors.white : const Color(0xFF1A1C1E);
    final sub = fg.withValues(alpha: 0.62);
    String countText(int n) => n < 0 ? '--' : '$n';
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(26),
        onTap: () => _enterServer(s),
        // 长按留给拖动排序，服务器菜单改卡右下「⋯」。
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 14, 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            gradient: RadialGradient(
              center: const Alignment(0.85, -0.75),
              radius: 1.5,
              colors: dark
                  ? [
                      Color.alphaBlend(
                          tint.withValues(alpha: 0.48),
                          const Color(0xFF141516)),
                      Color.alphaBlend(
                          tint.withValues(alpha: 0.14),
                          const Color(0xFF1B1C1E)),
                    ]
                  : [
                      Color.alphaBlend(
                          tint.withValues(alpha: 0.30), Colors.white),
                      Color.alphaBlend(
                          tint.withValues(alpha: 0.05), Colors.white),
                    ],
            ),
            border: s.server == _current?.server
                ? Border.all(
                    color: Theme.of(context).colorScheme.primary, width: 1.6)
                : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Row(children: [
                      Flexible(
                        child: Text(s.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: fg,
                                fontSize: 15,
                                height: 1.15,
                                fontWeight: FontWeight.w600)),
                      ),
                      const SizedBox(width: 6),
                      // 连接呼吸灯（贴服名右上）：成功绿/失败红/
                      // 探测中灰；不在资源库页时停动画
                      Padding(
                        padding: const EdgeInsets.only(bottom: 9),
                        child: BreathingDot(
                            color: online == null
                                ? Colors.grey
                                : online!
                                    ? BreathingDot.okColor
                                    : BreathingDot.badColor,
                            animate: widget.active && !_entered,
                            semanticsLabel: online == null
                                ? '正在检测连接'
                                : online!
                                    ? '连接成功'
                                    : '连接失败'),
                      ),
                      if (s.locked) ...[
                        const SizedBox(width: 4),
                        Icon(Icons.lock, size: 14, color: sub),
                      ],
                    ]),
                  ),
                  const SizedBox(width: 8),
                  // 右上图标：自定义图片/emoji，未自定义默认
                  // Emby 绿色播放标（与首页选源列表同步）。
                  EmbyServerIcon(server: s, tint: tint, fg: fg, dark: dark, size: 44),
                ],
              ),
              SizedBox(
                height: 15,
                child: s.remark.isEmpty
                    ? null
                    : Align(
                        alignment: Alignment.centerLeft,
                        child: Text(s.remark,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: sub, fontSize: 12)),
                      ),
              ),
              const Spacer(),
              Row(children: [
                Icon(Icons.movie_outlined, size: 14, color: sub),
                const SizedBox(width: 4),
                Text(countText(s.movieCount),
                    style: TextStyle(color: sub, fontSize: 12)),
                const SizedBox(width: 14),
                Icon(Icons.live_tv_outlined, size: 14, color: sub),
                const SizedBox(width: 4),
                Text(countText(s.seriesCount),
                    style: TextStyle(color: sub, fontSize: 12)),
              ]),
              const SizedBox(height: 2),
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Expanded(
                  child: Text(backups > 0 ? '主线路 · 备用$backups' : '主线路',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: sub, fontSize: 11)),
                ),
                // ⋯ 取消（2026-12-22）：原位置放时间——上次
                // 打开优先，没打开过显示添加/登录时间，存量
                // 无记录退到上次播放，都没有不显示。菜单靠长按。
                Text(
                    _relativeTime(s.lastOpenedAtMs > 0
                        ? s.lastOpenedAtMs
                        : (s.addedAtMs > 0
                            ? s.addedAtMs
                            : _lastPlayedMs(s))),
                    style: TextStyle(color: sub, fontSize: 11)),
              ]),
            ],
          ),
        ),
      ),
    );
  }

  /// 资源库根页：统一两列卡片网格。默认上方 4 卡（本地文件/
  /// 相册视频/网络链接/媒体库），其下网盘、Emby/Jellyfin 服务器
  /// （添加顺序）、AList（订阅顺序）、本地私密/IPTV/账户；
  /// 全部长按拖动自定义排序并落盘。点服务器卡直接进服，
  /// 服务器菜单在卡右下「⋯」。
  Widget _serverList() {
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        CompactRootHeader(title: '资源库', actions: [
          // 被 push 进来时（非资源库 tab）给明确返回按钮，
          // 不只靠边缘左滑；tab 内是根页不显示。
          if (Navigator.canPop(context)) ...[
            IconButton.filledTonal(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.arrow_back),
              tooltip: '返回',
            ),
            const SizedBox(width: 8),
          ],
          IconButton.filledTonal(
            onPressed: () => _autoProbe(force: true),
            icon: const Icon(Icons.refresh),
            tooltip: '刷新在线状态与统计',
          ),
          const SizedBox(width: 8),
          IconButton.filledTonal(
            onPressed: _addMenu,
            icon: const Icon(Icons.add),
            tooltip: '添加',
          ),
        ]),
        Expanded(
          child: LayoutBuilder(builder: (context, box) {
        final cols = box.maxWidth >= 900
            ? 4
            : box.maxWidth >= 620
                ? 3
                : 2;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 120),
          children: [
            // 不在资源库列表时停全部卡片呼吸灯动画省电。
            TickerMode(
              enabled: widget.active && !_entered,
              child: LibraryReorderGrid(columns: cols, items: [
              ...libraryTopItems(context,
                  onMediaLibrary: _mediaLibrarySheet),
              ...libraryCloudItems(context,
                  onlyKeys: _shownCloudKeys,
                  onReturned: _refreshShownClouds),
              for (final inst in _instances)
                LibraryGridItem('inst:${inst.id}', _instanceCard(inst),
                    onMenu: () => _instanceMenu(inst)),
              for (final s in _servers)
                LibraryGridItem('server:${s.server}', _serverCard(s),
                    onMenu: () => _serverMenu(s)),
              if (_servers.isEmpty)
                LibraryGridItem(
                    'server:add',
                    GestureDetector(
                      onTap: _addServer,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(16, 14, 14, 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(26),
                          gradient: LinearGradient(
                            begin: Alignment.centerLeft,
                            end: Alignment.centerRight,
                            colors: Theme.of(context).brightness ==
                                    Brightness.dark
                                ? [
                                    Color.alphaBlend(
                                        cs.primary.withValues(alpha: 0.16),
                                        const Color(0xFF1B1C1E)),
                                    Color.alphaBlend(
                                        cs.primary.withValues(alpha: 0.42),
                                        const Color(0xFF141516)),
                                  ]
                                : [
                                    Color.alphaBlend(
                                        cs.primary.withValues(alpha: 0.10),
                                        Colors.white),
                                    Color.alphaBlend(
                                        cs.primary.withValues(alpha: 0.22),
                                        Colors.white),
                                  ],
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Expanded(
                                    child: Text('添加服务器',
                                        style: TextStyle(
                                            fontSize: 17,
                                            height: 1.15,
                                            fontWeight: FontWeight.w600)),
                                  ),
                                  const SizedBox(width: 8),
                                  SizedBox(
                                      width: 44,
                                      height: 44,
                                      child: Icon(Icons.add_circle_outline,
                                          size: 36, color: cs.primary)),
                                ]),
                            const Spacer(),
                            Text('Emby / Jellyfin',
                                style: TextStyle(
                                    fontSize: 13.5,
                                    color: cs.onSurfaceVariant)),
                            const SizedBox(height: 2),
                            Text('媒体库',
                                style: TextStyle(
                                    fontSize: 12.5,
                                    color: cs.onSurfaceVariant)),
                          ],
                        ),
                      ),
                    )),
              ...librarySiteItems(context, _alistSites),
              ...libraryExtraItems(context),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Text('长按任意卡片拖动到目标位置排序；网盘凭据只存本机，密码不保存。',
                  style: TextStyle(color: cs.onSurfaceVariant)),
            ),
          ],
        );
          }),
        ),
      ],
    );
  }

  // ---------- 长按菜单与各动作 ----------

  Future<void> _serverMenu(EmbyServer s) async {
    final action = await showModalBottomSheet<String>(
      context: Navigator.of(context, rootNavigator: true).context,
      showDragHandle: true,
      builder: (ctx) {
        Widget item(String value, IconData icon, String label,
                {bool danger = false}) =>
            ListTile(
              leading: Icon(icon,
                  color: danger ? Theme.of(ctx).colorScheme.error : null),
              title: Text(label,
                  style: danger
                      ? TextStyle(color: Theme.of(ctx).colorScheme.error)
                      : null),
              onTap: () => Navigator.pop(ctx, value),
            );
        return SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(s.name,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700)),
              ),
            ),
            item('rename', Icons.drive_file_rename_outline, '编辑名称'),
            item('config', Icons.edit_outlined, '服务配置'),
            item('home', Icons.home_outlined, '设为默认首页'),
            const Divider(height: 1, indent: 20, endIndent: 20),
            item('password', Icons.password_outlined, '修改密码'),
            item('icon', Icons.account_circle_outlined, '修改图标'),
            const Divider(height: 1, indent: 20, endIndent: 20),
            item('lock', Icons.lock_outline, s.locked ? '取消加密' : '加密'),
            const Divider(height: 1, indent: 20, endIndent: 20),
            item('delete', Icons.delete_outline, '删除', danger: true),
            const SizedBox(height: 8),
          ]),
        );
      },
    );
    if (action == null || !mounted) return;
    // 等菜单关闭动画走完再开下一层弹窗，避免点了像没反应。
    await Future<void>.delayed(const Duration(milliseconds: 60));
    if (!mounted) return;
    switch (action) {
      case 'rename':
        await _renameServer(s);
      case 'config':
        await _editServer(s);
      case 'home':
        await _setDefaultHome(s);
      case 'password':
        await _changePassword(s);
      case 'icon':
        await _editIcon(s);
      case 'lock':
        await _toggleLock(s);
      case 'delete':
        await _deleteServer(s);
    }
  }

  Future<void> _applyServerUpdate(
      String server, EmbyServer Function(EmbyServer) update) async {
    final servers = await Store.updateEmbyServer(server, update);
    if (servers == null || !mounted) return;
    setState(() {
      _servers = servers;
      if (_current?.server == server) {
        _current = servers.where((e) => e.server == server).firstOrNull;
      }
    });
  }


  Future<void> _renameServer(EmbyServer s) async {
    final ctl = TextEditingController(text: s.name);
    final ok = await showDialog<bool>(
      context: Navigator.of(context, rootNavigator: true).context,
      builder: (ctx) => AlertDialog(
        title: const Text('编辑名称'),
        content: TextField(
            controller: ctl,
            autofocus: true,
            decoration: const InputDecoration(labelText: '服务器名称')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存')),
        ],
      ),
    );
    if (ok != true || !mounted || ctl.text.trim().isEmpty) return;
    await _applyServerUpdate(
        s.server, (e) => e.copyWith(name: ctl.text.trim()));
    _toast('名称已更新');
  }

  /// 服务配置：名称/备注/地址/账号/备用线路预填编辑。
  /// 只改名称备注直接保存；地址或账号变了先登录验证，
  /// 验证不过不保存（避免把好配置改坏）。
  Future<void> _editServer(EmbyServer s) async {
    final cfg = await SourceConfigs.load(s.server);
    if (!mounted) return;
    final r = await Navigator.push<EmbyAddResult>(
      context,
      MaterialPageRoute(
        builder: (_) => EmbyAddPage(
          initial: (
            name: s.name,
            remark: s.remark,
            server: s.server,
            backups: cfg.backupServers,
            username: cfg.username,
            password: cfg.password,
          ),
        ),
      ),
    );
    if (r == null || !mounted) return;
    final name = r.name.isEmpty ? s.name : r.name;
    final addressChanged = r.server != s.server;
    final accountChanged =
        r.username != cfg.username || r.password != cfg.password;
    final backupsChanged = r.backups.join('\n') != cfg.backupServers.join('\n');
    if (addressChanged || accountChanged || backupsChanged) {
      _toast('正在验证服务器…');
      try {
        await EmbySpider.login(
          server: r.server,
          username: r.username,
          password: r.password,
          backups: r.backups,
        );
      } catch (e) {
        _toast('保存失败：${EmbySpider.friendlyError(e, r.server)}');
        return;
      }
    }
    if (!mounted) return;
    final servers = [
      for (final e in _servers)
        if (e.server == s.server)
          e.copyWith(
            name: name,
            remark: r.remark,
            server: r.server,
            // 换了地址旧统计作废，等下轮刷新重拉
            movieCount: addressChanged ? -1 : e.movieCount,
            seriesCount: addressChanged ? -1 : e.seriesCount,
            countsAtMs: addressChanged ? 0 : e.countsAtMs,
          )
        else if (e.server != r.server)
          e,
    ];
    await Store.saveEmbyServers(servers);
    if (_current?.server == s.server) {
      await Store.saveEmbyCurrent(r.server);
    }
    if (!mounted) return;
    setState(() {
      _servers = servers;
      _current = servers.where((e) => e.server == r.server).firstOrNull ??
          _current;
      if (addressChanged) _online.remove(s.server);
    });
    _toast('已保存「$name」');
    _refreshServerMeta();
  }

  /// 设为默认首页：写首页源选择（与首页左上选 Emby 同一份存储），
  /// 下次打开 App 首页即该服内容。
  Future<void> _setDefaultHome(EmbyServer s) async {
    await Store.saveJsonList('home_source_v1', [
      {
        'subUrl': '',
        'subName': '',
        'site': Site(key: s.server, name: s.name, type: 9, api: s.server)
            .toJson(),
      }
    ]);
    _toast('已设为默认首页，下次打开首页显示「${s.name}」');
  }

  /// 修改密码：服务器账号密码，登录验证通过才保存新密码。
  Future<void> _changePassword(EmbyServer s) async {
    final cfg = await SourceConfigs.load(s.server);
    if (!mounted) return;
    if (cfg.username.isEmpty) {
      _toast('还没保存账号，先在「服务配置」里填账号');
      return;
    }
    final ctl = TextEditingController();
    var show = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('修改密码'),
          content: TextField(
            controller: ctl,
            autofocus: true,
            obscureText: !show,
            decoration: InputDecoration(
              labelText: '「${s.name}」账号 ${cfg.username} 的新密码',
              suffixIcon: IconButton(
                icon: Icon(show ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setLocal(() => show = !show),
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('验证并保存')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    _toast('正在验证新密码…');
    try {
      await EmbySpider.login(
        server: s.server,
        username: cfg.username,
        password: ctl.text,
        backups: cfg.backupServers,
      );
      _toast('密码已更新');
    } catch (e) {
      _toast('修改失败：${EmbySpider.friendlyError(e, s.server)}');
    }
  }

  /// 修改图标：图标库选图/图片链接/预设 emoji/自填字 + 卡片色调。
  /// 未自定义（空）显示默认 Emby 绿色播放标。
  Future<void> _editIcon(EmbyServer s) async {
    final picked = await Navigator.of(context, rootNavigator: true)
        .push<String>(
            MaterialPageRoute(builder: (_) => const IconLibraryPage()));
    if (picked == null || picked.isEmpty || !mounted) return;
    await _applyServerUpdate(s.server, (e) => e.copyWith(icon: picked));
    _toast('图标已更新');
  }
  /// PIN 哈希：盐含服务器地址，不同服同 PIN 哈希不同；只存哈希不存明文。
  String _pinHash(EmbyServer s, String pin) =>
      sha256.convert(utf8.encode('sorce-emby-lock|${s.server}|$pin')).toString();

  /// 弹 PIN 输入框（数字键盘、遮罩）；取消/关闭返回 null。
  Future<String?> _askPin(String title, {required String hint}) async {
    final ctl = TextEditingController();
    final pin = await showDialog<String>(
      context: Navigator.of(context, rootNavigator: true).context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctl,
          autofocus: true,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 6,
          decoration: InputDecoration(hintText: hint, counterText: ''),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('确定')),
        ],
      ),
    );
    ctl.dispose();
    if (pin == null || pin.isEmpty) return null;
    return pin;
  }

  Future<void> _toggleLock(EmbyServer s) async {
    if (s.locked) {
      final pin = await _askPin('取消加密', hint: '输入当前 PIN');
      if (pin == null || !mounted) return;
      if (_pinHash(s, pin) != s.lockHash) {
        _toast('PIN 不正确');
        return;
      }
      await _applyServerUpdate(s.server, (e) => e.copyWith(lockHash: ''));
      _toast('已取消加密');
      return;
    }
    final pin = await _askPin('加密「${s.name}」', hint: '设置 4-6 位 PIN');
    if (pin == null || !mounted) return;
    if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) {
      _toast('PIN 需为 4-6 位数字');
      return;
    }
    final again = await _askPin('再输一次确认', hint: '再次输入 PIN');
    if (again == null || !mounted) return;
    if (again != pin) {
      _toast('两次 PIN 不一致');
      return;
    }
    await _applyServerUpdate(
        s.server, (e) => e.copyWith(lockHash: _pinHash(s, pin)));
    _toast('已加密，进服时需输入 PIN');
  }

  /// 加密服进服验证 PIN；未加密直接通过。
  Future<bool> _ensureUnlocked(EmbyServer s) async {
    if (!s.locked) return true;
    final pin = await _askPin('「${s.name}」已加密', hint: '输入 PIN 进入');
    if (pin == null) return false;
    if (_pinHash(s, pin) != s.lockHash) {
      _toast('PIN 不正确');
      return false;
    }
    return true;
  }

  Future<void> _deleteServer(EmbyServer s) async {
    final ok = await confirmDelete(context,
        title: '删除服务器',
        content: '删除「${s.name}」？只删本机记录，服务器上的媒体不受影响。');
    if (!ok || !mounted) return;
    final servers = _servers.where((e) => e.server != s.server).toList();
    await Store.saveEmbyServers(servers);
    if (!mounted) return;
    setState(() {
      _servers = servers;
      _online.remove(s.server);
      if (_current?.server == s.server) {
        _current = servers.firstOrNull;
        if (_current != null) Store.saveEmbyCurrent(_current!.server);
      }
    });
    _toast('已删除「${s.name}」');
  }


  Widget _skeleton() {
    final cs = Theme.of(context).colorScheme;
    Widget box(double h, {double? w}) => Container(
          height: h,
          width: w,
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(14),
          ),
        );
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 64, 20, 120),
        children: [
          box(300),
          const SizedBox(height: 24),
          box(22, w: 120),
          const SizedBox(height: 14),
          Row(children: [
            for (var i = 0; i < 3; i++) ...[
              Expanded(child: box(170)),
              if (i < 2) const SizedBox(width: 12),
            ],
          ]),
          const SizedBox(height: 24),
          box(22, w: 120),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(child: box(110)),
            const SizedBox(width: 12),
            Expanded(child: box(110)),
          ]),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!_entered) {
      return Scaffold(body: _loading && _servers.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : _serverList());
    }
    return PopScope(
      // 从首页选源直达时返回即退出本页；资源库 tab 内
      // 返回先回服务器列表。
      canPop: widget.initialServer.isNotEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _savePosition(immediate: true);
        } else {
          _backToList();
        }
      },
      child: Scaffold(
      body: Stack(children: [
        // 封面虚化延伸整页：当前轮播封面模糊铺底+渐变到背景色
        if (_carouselItems.isNotEmpty)
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 600),
                child: Stack(
                  key: ValueKey(_carouselPage),
                  fit: StackFit.expand,
                  children: [
                    // 极模糊色彩层：小尺寸缓存图放大铺满再大 sigma
                    // 模糊，只剩色彩晕染、无轮廓；ImageFiltered
                    // 只算这一层（RepaintBoundary 隔离），滚动时
                    // 不随列表重算。罩色往下渐强到接近页面底色，
                    // 分区文字可读、色彩延伸到底无分界。
                    RepaintBoundary(
                      child: ImageFiltered(
                        imageFilter:
                            ImageFilter.blur(sigmaX: 60, sigmaY: 60),
                        child: CoverImage(
                          url: _carouselHdUrl(_carouselItems[_carouselPage
                                      .clamp(0, _carouselItems.length - 1)]
                                  .backdrop
                                  .isNotEmpty
                              ? _carouselItems[_carouselPage.clamp(
                                      0, _carouselItems.length - 1)]
                                  .backdrop
                              : _carouselItems[_carouselPage.clamp(
                                      0, _carouselItems.length - 1)]
                                  .poster),
                          cacheWidth: 160,
                          hdUpgrade: false,
                          placeholder: Container(
                              color: Theme.of(context)
                                  .scaffoldBackgroundColor),
                        ),
                      ),
                    ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Theme.of(context)
                                .scaffoldBackgroundColor
                                .withValues(alpha: 0.05),
                            Theme.of(context)
                                .scaffoldBackgroundColor
                                .withValues(alpha: 0.55),
                            Theme.of(context)
                                .scaffoldBackgroundColor
                                .withValues(alpha: 0.85),
                          ],
                          stops: const [0, 0.45, 1],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (_servers.isEmpty && !_loading)
          Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.dns_outlined, size: 56, color: cs.onSurfaceVariant),
                const SizedBox(height: 16),
                const Text('还没有 Emby / Jellyfin 服务器',
                    style:
                        TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                Text('添加后在这里独立浏览，不进点播源',
                    style: TextStyle(color: cs.onSurfaceVariant)),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _addServer,
                  icon: const Icon(Icons.add),
                  label: const Text('添加服务器'),
                ),
              ]),
            ),
          )
        else if (_loading)
          _skeleton()
        else if (_error != null)
          Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.cloud_off_outlined, size: 52),
                const SizedBox(height: 14),
                Text(_error!, textAlign: TextAlign.center),
                const SizedBox(height: 18),
                FilledButton(onPressed: _loadHome, child: const Text('重试')),
              ]),
            ),
          )
        else
          RefreshIndicator(
            onRefresh: _loadHome,
            child: NotificationListener<ScrollNotification>(
              onNotification: (n) {
                // 恢复途中用户手动拖动：以用户为准，取消待恢复
                if (n is ScrollStartNotification && n.dragDetails != null) {
                  _pendingOffset = null;
                }
                return false;
              },
              child: ListView(
              controller: _homeScroll,
              padding: const EdgeInsets.only(bottom: 120),
              children: [
                _carouselView(),
                if (_resume.isNotEmpty) ...[
                  _sectionHead('继续观看'),
                  _rail(_resume, 'resume'),
                ],
                if (_libraries.isNotEmpty) ...[
                  _sectionHead('我的媒体',
                      trailing: '${_libraries.length}'),
                  _libraryCards(),
                ],
                for (final lib in _libraries)
                  if ((_sections[lib.id] ?? const []).isNotEmpty) ...[
                    _sectionHead(lib.name,
                        trailing: (_totals[lib.id] ?? 0) > 0
                            ? _fmtCount(_totals[lib.id]!)
                            : (lib.childCount > 0
                                ? _fmtCount(lib.childCount)
                                : null),
                        onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => _EmbyLibraryPage(
                                    spider: _spider!,
                                    server: _current!,
                                    library: lib),
                              ),
                            )),
                    _rail(_sections[lib.id]!, lib.id),
                  ],
                _statsCards(),
                if (_libraries.isEmpty && _latest.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(32),
                    child: Text('服务器里没有可显示的影视库',
                        textAlign: TextAlign.center),
                  ),
              ],
              ),
            ),
          ),
        // 左边缘返回手势：服首页不是新路由，系统边缘左滑
        // 无路由可退（曾把人困在服里退不出来），这里自备
        // 24dp 边缘条：右拖过阈值/快速右甩即返回。只认
        // 横向拖动，点按与竖滑透传给下层列表/海报。
        // 首页选源直达时是真路由，系统手势可用，不叠加。
        if (widget.initialServer.isEmpty)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: 28,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onHorizontalDragStart: (_) => _edgeDragDx = 0,
              onHorizontalDragUpdate: (d) => _edgeDragDx += d.delta.dx,
              onHorizontalDragEnd: (d) {
                final v = d.primaryVelocity ?? 0;
                if (_edgeDragDx > 70 || (_edgeDragDx > 24 && v > 350)) {
                  _handleBack();
                }
                _edgeDragDx = 0;
              },
              onHorizontalDragCancel: () => _edgeDragDx = 0,
            ),
          ),
        // 顶栏：服名胶囊左上（左距 16、上下收窄高 36，
        // 点开参考式菜单罗列资源库全部），右侧搜索+收藏心
        // 圆形按钮。无返回键：左边缘右滑返回资源库（上方
        // 边缘条），直达路由靠系统边缘手势。紧贴状态栏
        // 下方 4dp，无整条底栏，海报从其下透出。
        Positioned(
          top: MediaQuery.paddingOf(context).top + 2,
          left: 16,
          right: 16,
          child: Row(children: [
            GestureDetector(
              onTap: _capsuleMenu,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: cs.brightness == Brightness.dark
                            ? [
                                Colors.white.withValues(alpha: 0.20),
                                Colors.white.withValues(alpha: 0.10),
                              ]
                            : [
                                Colors.white.withValues(alpha: 0.78),
                                Colors.white.withValues(alpha: 0.52),
                              ],
                      ),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                          color: cs.brightness == Brightness.dark
                              ? Colors.white.withValues(alpha: 0.34)
                              : Colors.white.withValues(alpha: 0.95),
                          width: 0.8),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (_current != null)
                        EmbyServerIcon(server: _current!, size: 26)
                      else
                        const Icon(Icons.play_circle_fill,
                            color: Color(0xFF1FA855), size: 26),
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 96),
                        child: Text(_current?.name ?? '资源库',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 14, fontWeight: FontWeight.w700)),
                      ),
                      const Icon(Icons.keyboard_arrow_down, size: 17),
                    ]),
                  ),
                ),
              ),
            ),
            const Spacer(),
            _topCircle(Icons.search, '搜索',
                _current == null ? null : _search),
            const SizedBox(width: 10),
            _topCircle(Icons.favorite, '收藏',
                _current == null ? null : _openFavorites,
                iconColor: const Color(0xFFFF3B5C)),
          ]),
        ),
      ]),
      ),
    );
  }
}

/// 媒体库全部条目网格（分页加载）。
class _EmbyLibraryPage extends StatefulWidget {
  final EmbySpider spider;
  final EmbyServer server;
  final EmbyLibrary library;
  const _EmbyLibraryPage(
      {required this.spider, required this.server, required this.library});

  @override
  State<_EmbyLibraryPage> createState() => _EmbyLibraryPageState();
}

class _EmbyLibraryPageState extends State<_EmbyLibraryPage> {
  final List<EmbyItem> _items = [];
  int _page = 0;
  int _total = 0;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _more();
  }

  Future<void> _more() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final r =
          await widget.spider.libraryItems(widget.library.id, _page + 1);
      if (!mounted) return;
      setState(() {
        _page++;
        _total = r.total;
        _items.addAll(r.items);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = EmbySpider.friendlyError(e, widget.server.server);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(_total > 0
              ? '${widget.library.name} · $_total'
              : widget.library.name)),
      body: _error != null && _items.isEmpty
          ? Center(child: Text(_error!))
          : GridView.builder(
              // 详情返回/重进同一媒体库恢复滚动位置
              key: PageStorageKey(
                  'emby-lib-${widget.server.server}-${widget.library.id}'),
              padding: centeredPadding(context, maxWidth: 1100)
                  .add(const EdgeInsets.only(bottom: 110)),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: posterColumns(context),
                mainAxisSpacing: 10,
                crossAxisSpacing: 12,
                childAspectRatio: 0.57,
              ),
              itemCount: _items.length + 1,
              itemBuilder: (_, i) {
                if (i == _items.length) {
                  if (_total > 0 && _items.length >= _total) {
                    return const SizedBox.shrink();
                  }
                  return Center(
                    child: _loading
                        ? const CircularProgressIndicator()
                        : OutlinedButton(
                            onPressed: _more, child: const Text('加载更多')),
                  );
                }
                final item = _items[i];
                return GestureDetector(
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => EmbyDetailPage(
                          spider: widget.spider,
                          server: widget.server,
                          item: item),
                    ),
                  ),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Stack(children: [
                            Positioned.fill(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: CoverImage(
                                  url: item.poster,
                                  cacheWidth: 360,
                                  hdUpgrade: false,
                                  placeholder: Container(
                                    color: const Color(0xFF2A2A2E),
                                    child: const Center(
                                        child: Icon(Icons.movie_outlined,
                                            color: Colors.white38)),
                                  ),
                                ),
                              ),
                            ),
                            Positioned.fill(child: _PosterBadges(item)),
                          ]),
                        ),
                        const SizedBox(height: 6),
                        Text(item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                        Text(item.year?.toString() ?? '',
                            style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ]),
                );
              },
            ),
    );
  }
}

/// 服务器收藏（首页右上心形进入）。
class _EmbyFavoritesPage extends StatefulWidget {
  final EmbySpider spider;
  final EmbyServer server;
  const _EmbyFavoritesPage({required this.spider, required this.server});

  @override
  State<_EmbyFavoritesPage> createState() => _EmbyFavoritesPageState();
}

class _EmbyFavoritesPageState extends State<_EmbyFavoritesPage> {
  List<EmbyItem>? _items;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.spider.favoriteItems().then((v) {
      if (mounted) setState(() => _items = v);
    }).catchError((Object e) {
      if (mounted) {
        setState(
            () => _error = EmbySpider.friendlyError(e, widget.server.server));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('收藏')),
      body: _error != null
          ? Center(child: Text(_error!))
          : _items == null
              ? const Center(child: CircularProgressIndicator())
              : _items!.isEmpty
                  ? const Center(child: Text('服务器上还没有收藏'))
                  : GridView.builder(
                      key: PageStorageKey(
                          'emby-fav-${widget.server.server}'),
                      padding: centeredPadding(context, maxWidth: 1100)
                          .add(const EdgeInsets.only(bottom: 110)),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: posterColumns(context),
                        mainAxisSpacing: 10,
                        crossAxisSpacing: 12,
                        childAspectRatio: 0.57,
                      ),
                      itemCount: _items!.length,
                      itemBuilder: (_, i) {
                        final item = _items![i];
                        return GestureDetector(
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => EmbyDetailPage(
                                  spider: widget.spider,
                                  server: widget.server,
                                  item: item),
                            ),
                          ),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Stack(children: [
                                    Positioned.fill(
                                      child: ClipRRect(
                                        borderRadius:
                                            BorderRadius.circular(14),
                                        child: CoverImage(
                                          url: item.poster,
                                          cacheWidth: 360,
                                          hdUpgrade: false,
                                          placeholder: Container(
                                            color: const Color(0xFF2A2A2E),
                                            child: const Center(
                                                child: Icon(
                                                    Icons.movie_outlined,
                                                    color: Colors.white38)),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Positioned.fill(
                                        child: _PosterBadges(item)),
                                  ]),
                                ),
                                const SizedBox(height: 6),
                                Text(item.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w600)),
                                Text(item.year?.toString() ?? '',
                                    style: TextStyle(
                                        fontSize: 12,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onSurfaceVariant)),
                              ]),
                        );
                      },
                    ),
    );
  }
}

class _EmbySearchPage extends StatefulWidget {
  final EmbySpider spider;
  final EmbyServer server;
  final String keyword;
  const _EmbySearchPage(
      {required this.spider, required this.server, required this.keyword});

  @override
  State<_EmbySearchPage> createState() => _EmbySearchPageState();
}

class _EmbySearchPageState extends State<_EmbySearchPage> {
  List<EmbyItem>? _items;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.spider.searchItems(widget.keyword).then((v) {
      if (mounted) setState(() => _items = v);
    }).catchError((Object e) {
      if (mounted) {
        setState(
            () => _error = EmbySpider.friendlyError(e, widget.server.server));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('搜索「${widget.keyword}」')),
      body: _error != null
          ? Center(child: Text(_error!))
          : _items == null
              ? const Center(child: CircularProgressIndicator())
              : _items!.isEmpty
                  ? const Center(child: Text('没有找到'))
                  : ListView.builder(
                      key: PageStorageKey(
                          'emby-search-${widget.server.server}-${widget.keyword}'),
                      padding: const EdgeInsets.only(bottom: 110),
                      itemCount: _items!.length,
                      itemBuilder: (_, i) {
                        final item = _items![i];
                        return ListTile(
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: SizedBox(
                              width: 44,
                              height: 62,
                              child: CoverImage(
                                url: item.poster,
                                cacheWidth: 200,
                                hdUpgrade: false,
                                placeholder:
                                    Container(color: const Color(0xFF2A2A2E)),
                              ),
                            ),
                          ),
                          title: Text(item.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(item.metaLine,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => EmbyDetailPage(
                                  spider: widget.spider,
                                  server: widget.server,
                                  item: item),
                            ),
                          ),
                        );
                      },
                    ),
    );
  }
}

/// Emby 详情页（参考截图后三张）。
class EmbyDetailPage extends StatefulWidget {
  final EmbySpider spider;
  final EmbyServer server;
  final EmbyItem item;
  const EmbyDetailPage(
      {super.key,
      required this.spider,
      required this.server,
      required this.item});

  @override
  State<EmbyDetailPage> createState() => _EmbyDetailPageState();
}

class _EmbyDetailPageState extends State<EmbyDetailPage> {
  EmbyDetail? _detail;
  List<EmbyMediaInfo> _media = const [];
  String? _error;
  int _seasonIndex = 0;
  bool _fav = false;
  bool _watch = false;
  bool _played = false;
  bool _overviewExpanded = false;
  double _tmdbRating = 0; // TMDB API 补的评分（0=无数据源）
  final _epScroll = ScrollController();
  final _pageScroll = ScrollController();
  bool _scrolledPastCover = false;
  int _epRange = 0; // 选集范围胶囊（1-5/6-10…）当前档

  EmbyItem get _item => _detail?.item ?? widget.item;

  Site get _site => Site(
        key: 'emby:${Uri.tryParse(widget.server.server)?.host ?? widget.server.server}',
        name: widget.server.name,
        type: 9,
        api: widget.server.server,
      );

  Favorite get _favorite => Favorite(
        site: _site,
        vodId: _item.id,
        name: _item.name,
        pic: _item.poster,
        remarks: _item.metaLine,
        addedAtMs: DateTime.now().millisecondsSinceEpoch,
      );

  @override
  void dispose() {
    _epScroll.dispose();
    _pageScroll.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _pageScroll.addListener(() {
      final v = _pageScroll.hasClients && _pageScroll.offset > 240;
      if (v != _scrolledPastCover && mounted) {
        setState(() => _scrolledPastCover = v);
      }
    });
    _fav = widget.item.isFavorite;
    _played = widget.item.played;
    _load();
    Store.isInWatchlist(_favorite.key).then((v) {
      if (mounted) setState(() => _watch = v);
    });
  }

  Future<void> _load() async {
    try {
      final d = await widget.spider.itemDetail(widget.item.id);
      if (!mounted) return;
      setState(() {
        _detail = d;
        _fav = d.item.isFavorite;
        _played = d.item.played;
      });
      // 媒体信息：电影查自身，剧集查第一集（截图式信息卡）
      final mediaId = d.seasons.isNotEmpty &&
              d.seasons.first.episodes.isNotEmpty
          ? d.seasons.first.episodes.first.id
          : d.item.id;
      final media = await widget.spider.mediaInfo(mediaId);
      if (mounted) setState(() => _media = media);
      // 多平台评分行：TMDB 分从 TMDB API 补（有 ProviderIds
      // 的 Tmdb id 直查，没有按标题刮）；无 key/无匹配保持 0，
      // 评分行只显示 Emby 社区分/烂番茄，不编造 IMDb/豆瓣分。
      final tmdbId = int.tryParse(
              d.item.providerIds['Tmdb'] ??
                  d.item.providerIds['tmdb'] ??
                  '') ??
          0;
      final info = tmdbId > 0
          ? await Tmdb.detailById(
              tmdbId, d.item.isSeries ? 'tv' : 'movie')
          : await Tmdb.scrape(d.item.name,
              year: d.item.year?.toString());
      if (mounted && info != null && info.rating > 0) {
        setState(() => _tmdbRating = info.rating);
      }
    } catch (e) {
      if (mounted) {
        setState(
            () => _error = EmbySpider.friendlyError(e, widget.server.server));
      }
    }
  }

  void _toast(String s) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
    }
  }

  Future<void> _playEpisode(EmbyItem ep, int seasonIdx, int epIdx) async {
    final seasons = _detail?.seasons ?? const [];
    final lines = seasons.isEmpty
        ? [
            (
              '播放',
              [(_item.name, _item.id)]
            )
          ]
        : [
            for (final s in seasons)
              (
                s.name,
                [
                  for (final e in s.episodes)
                    (
                      e.indexNumber > 0
                          ? 'E${e.indexNumber.toString().padLeft(2, '0')} · ${e.name}'
                          : e.name,
                      e.id,
                    ),
                ],
              ),
          ];
    // 点播放立刻进播放页：候选链在页内解析（转圈+提示），
    // 不在详情页等 PlaybackInfo 返回才跳转。
    // 选集面板卡片：剧照 + S01E01 第x集 + 分辨率/帧率/时长/大小，
    // 有什么显示什么（服务器没给的字段不编造）。
    String epInfo(EmbyItem e) {
      String fmtDur(int sec) {
        final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, r = sec % 60;
        final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
        return '${h > 0 ? '$h:' : ''}$mm:${r.toString().padLeft(2, '0')}';
      }
      String fmtSize(int b) {
        if (b >= 1024 * 1024 * 1024) {
          return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)}G';
        }
        if (b >= 1024 * 1024) {
          return '${(b / (1024 * 1024)).round()}M';
        }
        return '';
      }
      final res = e.videoWidth > 0
          ? '${e.videoWidth > e.videoHeight ? e.videoWidth : e.videoHeight}P'
          : '';
      return [
        if (res.isNotEmpty) res,
        if (e.frameRate > 0) '${e.frameRate.round()}FPS',
        if (e.runtimeSec > 0) fmtDur(e.runtimeSec),
        if (fmtSize(e.fileSizeBytes).isNotEmpty) fmtSize(e.fileSizeBytes),
      ].join(' · ');
    }
    final episodeCards = seasons.isEmpty
        ? [
            [
              (
                image: _item.still.isNotEmpty ? _item.still : _item.backdrop,
                title: _item.name,
                info: epInfo(_item),
              )
            ]
          ]
        : [
            for (var si = 0; si < seasons.length; si++)
              [
                for (final e in seasons[si].episodes)
                  (
                    image: e.still,
                    title: () {
                      final seasonNo =
                          e.parentIndexNumber > 0 ? e.parentIndexNumber : si + 1;
                      final epNo = e.indexNumber;
                      if (epNo <= 0) return e.name;
                      final base =
                          'S${seasonNo.toString().padLeft(2, '0')}E${epNo.toString().padLeft(2, '0')} 第 $epNo 集';
                      // 集名是真标题（非「第x集/Episode x」套话）才附上
                      final generic = RegExp(
                              r'^(第\s*\d+\s*[集话]|episode\s*\d+|ep\.?\s*\d+)$',
                              caseSensitive: false)
                          .hasMatch(e.name.trim());
                      return generic || e.name.trim().isEmpty
                          ? base
                          : '$base · ${e.name.trim()}';
                    }(),
                    info: epInfo(e),
                  ),
              ],
          ];
    Store.touchEmbyPlayed(widget.server.server);
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          title: _item.name,
          episode: ep.id == _item.id ? '' : ep.name,
          url: '',
          pic: _item.poster,
          sourceName: widget.server.name,
          lines: lines,
          episodeCards: episodeCards,
          lineIndex: seasonIdx,
          episodeIndex: epIdx,
          resolver: (line, epName, rawId) async {
            final rr = await widget.spider.play(line, rawId);
            return (url: rr.url, headers: rr.headers);
          },
          fallbackResolver: (line, epName, rawId) =>
              widget.spider.playCandidates(rawId),
          resolveOnOpen: true,
        ),
      ),
    );
  }

  static String _fmtPos(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final r = sec % 60;
    final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    return '${h > 0 ? '$h:' : ''}$mm:${r.toString().padLeft(2, '0')}';
  }

  /// 继续播放目标条目（与 _playMain 同一判定）：剧集取首个有续播
  /// 位置且未看完的集，电影取自身；无续播返回 null。
  EmbyItem? get _resumeItem {
    final seasons = _detail?.seasons ?? const [];
    if (seasons.isEmpty) {
      return _item.positionSec > 0 ? _item : null;
    }
    for (final s in seasons) {
      for (final e in s.episodes) {
        if (e.positionSec > 0 && !e.played) return e;
      }
    }
    return null;
  }

  void _playMain() {
    final seasons = _detail?.seasons ?? const [];
    if (seasons.isEmpty) {
      _playEpisode(_item, 0, 0);
      return;
    }
    // 继续播放：优先有续播位置的集，其次当前季第一集
    for (var si = 0; si < seasons.length; si++) {
      final eps = seasons[si].episodes;
      final i = eps.indexWhere((e) => e.positionSec > 0 && !e.played);
      if (i >= 0) {
        _playEpisode(eps[i], si, i);
        return;
      }
    }
    final si = _seasonIndex.clamp(0, seasons.length - 1);
    if (seasons[si].episodes.isNotEmpty) {
      _playEpisode(seasons[si].episodes.first, si, 0);
    }
  }

  String get _qualityLine {
    final parts = <String>[];
    if (_item.runtimeMin > 0) parts.add(_item.runtimeMin >= 60 ? '${_item.runtimeMin ~/ 60}小时 ${_item.runtimeMin % 60}分钟' : '${_item.runtimeMin}分钟');
    final date = _item.premiereDate;
    if (date.length >= 10) {
      parts.add(
          '${date.substring(0, 4)}年${int.tryParse(date.substring(5, 7)) ?? ''}月${int.tryParse(date.substring(8, 10)) ?? ''}日');
    } else if (_item.year != null) {
      parts.add('${_item.year}');
    }
    final v = _media.firstOrNull?.streams
        .where((e) => e.type == 'Video')
        .firstOrNull;
    if (v != null) {
      if (v.height >= 2000) {
        parts.add('4K');
      } else if (v.height >= 1000) {
        parts.add('1080P');
      } else if (v.height >= 700) {
        parts.add('720P');
      } else if (v.height > 0) {
        parts.add('${v.height}P');
      }
      if (v.rangeLabel.isNotEmpty) parts.add(v.rangeLabel);
      if (v.frameRate >= 1 && v.frameRate <= 240)
        parts.add('${v.frameRate.round()}FPS');
    }
    final size = _media.firstOrNull?.sizeBytes ?? 0;
    if (size > 0) {
      parts.add(size >= 1024 * 1024 * 1024
          ? '${(size / 1024 / 1024 / 1024).toStringAsFixed(1)}G'
          : '${(size / 1024 / 1024).round()}M');
    }
    return parts.join('  ');
  }

  Widget _iconAction(IconData icon, String label, bool active,
      VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon,
            size: 27, color: active ? cs.primary : cs.onSurfaceVariant),
        const SizedBox(height: 3),
        // 来源按钮直接显示服务器名，长名限宽省略+缩小字号不撑破布局
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 84),
          child: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: label.length > 6 ? 10 : 11,
                  color: active ? cs.primary : cs.onSurfaceVariant)),
        ),
        ]),
      ),
    );
  }

  Widget _episodeCard(EmbyItem ep, int seasonIdx, int epIdx) {
    return GestureDetector(
      onTap: () => _playEpisode(ep, seasonIdx, epIdx),
      child: SizedBox(
        width: 248,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(children: [
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: CoverImage(
                    // 集预览图是 Primary(still)，Backdrop 多数集没有
                    url: ep.poster.isNotEmpty ? ep.poster : ep.backdrop,
                    fallbackUrl: _item.backdrop.isNotEmpty
                        ? _item.backdrop
                        : _item.poster,
                    cacheWidth: 640,
                    placeholder: Container(
                      color: const Color(0xFF2A2A2E),
                      child: const Center(
                          child: Icon(Icons.play_circle_outline,
                              color: Colors.white38, size: 34)),
                    ),
                  ),
                ),
              ),
              if (ep.played)
                const Positioned(
                  top: 8,
                  right: 8,
                  child: Icon(Icons.check_circle, color: Colors.white),
                ),
            ]),
          ),
          const SizedBox(height: 7),
          Text(
            ep.indexNumber > 0
                ? 'E${ep.indexNumber.toString().padLeft(2, '0')} · 第${ep.indexNumber}集'
                : ep.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                color: Theme.of(context).colorScheme.onSurface),
          ),
          if (ep.overview.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(ep.overview,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 12,
                      height: 1.35,
                      color:
                          Theme.of(context).colorScheme.onSurfaceVariant)),
            ),
          if (ep.positionSec > 0 && !ep.played)
            Text('看到 ${(ep.positionSec / 60).floor()} 分钟',
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ]),
      ),
    );
  }

  List<Widget> _linkChips() {
    final ids = _item.providerIds;
    final links = <(String, String)>[];
    bool add(String label, List<String> keys, String Function(String) url) {
      for (final k in keys) {
        final v = (ids[k] ?? ids[k.toLowerCase()] ?? '').trim();
        if (v.isNotEmpty) {
          links.add((label, url(v)));
          return true;
        }
      }
      return false;
    }

    // 豆瓣/Trakt 常不在 ProviderIds 里：有 ID 直达条目页，
    // 无 ID 用标题搜索链接兜底（集用剧名），不编造 ID。
    // 标题为空则不显示该胶囊。
    final title = (_item.type == 'Episode' && _item.seriesName.isNotEmpty
            ? _item.seriesName
            : _item.name)
        .trim();
    final q = Uri.encodeQueryComponent(title);
    if (!add('豆瓣', ['Douban', 'douban'],
            (v) => 'https://movie.douban.com/subject/$v/') &&
        title.isNotEmpty) {
      links.add((
        '豆瓣',
        'https://search.douban.com/movie/subject_search?search_text=$q'
      ));
    }
    add('IMDb', ['Imdb', 'imdb'],
        (v) => 'https://www.imdb.com/title/$v/');
    add('TheMovieDB', ['Tmdb', 'tmdb'],
        (v) => 'https://www.themoviedb.org/${_item.isSeries ? 'tv' : 'movie'}/$v');
    if (!add(
            'Trakt',
            ['Trakt', 'trakt'],
            (v) => v.startsWith('http')
                ? v
                : 'https://trakt.tv/${_item.isSeries || _item.type == 'Episode' ? 'shows' : 'movies'}/$v') &&
        title.isNotEmpty) {
      links.add(('Trakt', 'https://trakt.tv/search?query=$q'));
    }
    add('TVDB', ['Tvdb', 'tvdb'],
        (v) => 'https://thetvdb.com/dereferrer/series/$v');
    if (links.isEmpty) return const [];
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 10),
        child: Text('链接',
            style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurface)),
      ),
      SizedBox(
        height: 40,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          itemCount: links.length,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (_, i) => ActionChip(
            avatar: const Icon(Icons.link, size: 16),
            label: Text(links[i].$1),
            onPressed: () => launchUrl(Uri.parse(links[i].$2),
                mode: LaunchMode.externalApplication),
          ),
        ),
      ),
    ];
  }

  static String _langZh(String code) =>
      const {
        'chi': '中文', 'zho': '中文', 'zh': '中文', 'cmn': '中文',
        'eng': '英文', 'en': '英文', 'jpn': '日文', 'ja': '日文',
        'kor': '韩文', 'ko': '韩文', 'und': '未知', 'yue': '粤语',
        'fre': '法文', 'fra': '法文', 'ger': '德文', 'deu': '德文',
        'spa': '西班牙文', 'rus': '俄文', 'ita': '意大利文',
        'por': '葡萄牙文', 'ara': '阿拉伯文', 'hin': '印地文',
        'tha': '泰文', 'vie': '越南文',
      }[code.toLowerCase()] ??
      code;

  /// 文件名/标题 URL 解码：.cas/.strm 占位路径常是百分号编码
  /// （%E5%9B%9E…），直接显示就是底下那串乱码。解到不再含
  /// %XX 为止（最多两轮防双重编码），解不动原样返回。
  static String _decodeName(String raw) {
    var v = raw.trim();
    for (var i = 0; i < 2; i++) {
      if (!RegExp(r'%[0-9A-Fa-f]{2}').hasMatch(v)) break;
      try {
        final d = Uri.decodeComponent(v);
        if (d == v) break;
        v = d;
      } catch (_) {
        break;
      }
    }
    return v;
  }

  static String _fileNameOf(String path) =>
      _decodeName(path.split(RegExp(r'[/\\]')).last);

  List<Widget> _mediaCards() {
    if (_media.isEmpty) return const [];
    final cards = <Widget>[];
    for (final m in _media) {
      for (final st in m.streams) {
        // 行序按参考界面：视频 标题/编码/分辨率/帧率/比特率/
        // 动态范围/配置/等级/长宽比/交错/基色/色域/色偏/位深/
        // 像素格式；音频 标题/布局/声道/编码/比特率/采样率/配置/
        // 外部/默认；字幕 标题/语言/编码/外部/默认；图片同视频子集。
        // 服务器没给的字段不显示，不编造。
        String yn(bool? v) => v == null ? '' : (v ? '是' : '否');
        final rows = <(String, String)>[
          if (st.displayTitle.isNotEmpty &&
              !st.displayTitle.contains('EmbeddedImage'))
            ('标题', _decodeName(st.displayTitle)),
          if (st.type == 'Audio' && st.channelLayout.isNotEmpty)
            ('布局', st.channelLayout),
          if (st.type == 'Audio' && st.channels > 0)
            ('声道', '${st.channels}'),
          if (st.language.isNotEmpty)
            ('语言', _langZh(st.language)),
          if (st.codec.isNotEmpty) ('编码', st.codec),
          if (st.width > 0 && st.height > 0)
            ('分辨率', '${st.width}x${st.height}'),
          if (st.frameRate >= 1 && st.frameRate <= 240)
            ('帧率', '${st.frameRate}'),
          if (st.bitrate > 0) ('比特率', '${(st.bitrate / 1000).round()}kbps'),
          if (st.rangeLabel.isNotEmpty) ('动态范围', st.rangeLabel),
          if (st.sampleRate > 0) ('采样率', '${st.sampleRate}Hz'),
          if (st.profile.isNotEmpty) ('配置', st.profile),
          if (st.level > 0) ('等级', '${st.level}'),
          if (st.aspectRatio.isNotEmpty) ('长宽比', st.aspectRatio),
          if (st.isInterlaced != null) ('交错', yn(st.isInterlaced)),
          if (st.colorPrimaries.isNotEmpty) ('基色', st.colorPrimaries),
          if (st.colorSpace.isNotEmpty) ('色域', st.colorSpace),
          if (st.colorTransfer.isNotEmpty) ('色偏', st.colorTransfer),
          if (st.bitDepth > 0) ('位深', '${st.bitDepth}'),
          if (st.pixelFormat.isNotEmpty) ('像素格式', st.pixelFormat),
          if (st.type != 'Video' && yn(st.isExternal).isNotEmpty)
            ('外部', yn(st.isExternal)),
          if (st.type != 'Video') ('默认', st.isDefault ? '是' : '否'),
        ];
        if (rows.isEmpty) continue;
        final (icon, label) = switch (st.type) {
          'Video' => (Icons.videocam_outlined, '视频'),
          'Audio' => (Icons.volume_up_outlined, '音频'),
          'Subtitle' => (Icons.subtitles_outlined, '字幕'),
          'EmbeddedImage' => (Icons.description_outlined, '图片'),
          'Attachment' => (Icons.attach_file, '附件'),
          'Data' => (Icons.data_object, '数据'),
          _ => (Icons.info_outline, '其他'),
        };
        cards.add(Container(
          width: MediaQuery.sizeOf(context).width * 0.78,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: Theme.of(context).dividerColor.withValues(alpha: .35)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(icon, size: 20),
              const SizedBox(width: 8),
              Text(label, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.onSurface)),
              if (st.isDefault) ...[const SizedBox(width: 8), const Icon(Icons.check, size: 18)],
            ]),
            const SizedBox(height: 10),
            for (final r in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(width: 64, child: Text(r.$1, maxLines: 1, style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurface))),
                  const SizedBox(width: 8),
                  Expanded(child: Text(r.$2, style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant))),
                ]),
              ),
          ]),
        ));
      }
    }
    if (cards.isEmpty) return const [];
    final first = _media.first;
    // 单列纵向完整展示：旧横滑卡固定宽 300 + 按行数估的固定高，
    // 大字号/长值时标签换行、底部行被裁、音频卡被挤出屏外。
    // 改全宽纵排、高度随内容，标签定宽不换行。
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 10),
        child: Text('媒体信息',
            style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: Theme.of(context).colorScheme.onSurface)),
      ),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: IntrinsicHeight(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (var i = 0; i < cards.length; i++) ...[
            if (i > 0) const SizedBox(width: 14),
            cards[i],
          ],
        ])),
      ),
      if (first.path.isNotEmpty || first.container.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Text(
              [
                if (_item.studios.isNotEmpty) _item.studios.join(' · '),
                if (first.path.isNotEmpty) _fileNameOf(first.path),
                [
                  widget.server.name,
                  if (_item.dateCreated.length >= 19)
                    _item.dateCreated.substring(0, 19).replaceAll('T', ' '),
                  if (first.container.isNotEmpty)
                    first.container.toUpperCase(),
                  if (first.sizeBytes > 0)
                    first.sizeBytes >= 1073741824 ? '${(first.sizeBytes / 1073741824).toStringAsFixed(2)} GB' : '${(first.sizeBytes / 1048576).toStringAsFixed(1)} MB',
                  if (first.bitrate > 0)
                    '${(first.bitrate / 1000000).toStringAsFixed(3)} Mbps',
                ].join('  '),
              ].join('\n'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 12.5, height: 1.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
        ),
    ];
  }


  /// 「更多」：本季全部集纵向列表，点集直接播放。
  void _allEpisodesSheet(int seasonIdx) {
    final seasons = _detail?.seasons ?? const [];
    if (seasonIdx >= seasons.length) return;
    final eps = seasons[seasonIdx].episodes;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.7,
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Row(children: [
                Text('${seasons[seasonIdx].name} · ${eps.length} 集',
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700)),
                const Spacer(),
                IconButton(
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close)),
              ]),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: eps.length,
                itemBuilder: (_, i) {
                  final ep = eps[i];
                  return ListTile(
                    leading: ep.played
                        ? const Icon(Icons.check_circle, size: 20)
                        : const Icon(Icons.play_circle_outline, size: 20),
                    title: Text(ep.indexNumber > 0
                        ? 'E${ep.indexNumber.toString().padLeft(2, '0')} · 第${ep.indexNumber}集'
                        : ep.name),
                    subtitle: ep.overview.isEmpty
                        ? null
                        : Text(ep.overview,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () {
                      Navigator.pop(ctx);
                      _playEpisode(ep, seasonIdx, i);
                    },
                  );
                },
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Future<void> _searchDetail() async {
    final ctl = TextEditingController();
    final kw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('搜索 Emby'),
        content: ClearableSearchField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '片名'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('搜索')),
        ],
      ),
    );
    if (kw == null || kw.isEmpty || !mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _EmbySearchPage(
            spider: widget.spider, server: widget.server, keyword: kw),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 参考图深/浅两版：底色随主题，头图渐隐融入底色，
    // 文字色随主题（旧版强制深底，浅色模式黑字压深底）。
    final dark = Theme.of(context).brightness == Brightness.dark;
    final base = dark ? const Color(0xFF262A3D) : cs.surface;
    final fg = dark ? Colors.white : const Color(0xFF1A1C1E);
    final seasons = _detail?.seasons ?? const [];
    final seasonIdx =
        seasons.isEmpty ? 0 : _seasonIndex.clamp(0, seasons.length - 1);
    final resumeItem = _resumeItem;
    return Scaffold(
      backgroundColor: base,
      body: Stack(children: [
        // 全页背景：极模糊色彩（小图放大+大 sigma，只剩晕染
        // 无人物轮廓）+ 往下渐隐到页面深底色，简介/选集区
        // 干净、白色文字可读（参考图：上清下糊渐隐）。
        Positioned.fill(child: Stack(fit: StackFit.expand, children: [
          RepaintBoundary(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 60, sigmaY: 60),
              child: CoverImage(
                  url: _item.backdrop.isNotEmpty
                      ? _item.backdrop
                      : _item.poster,
                  cacheWidth: 160,
                  hdUpgrade: false,
                  placeholder: Container(color: base)),
            ),
          ),
          DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
            begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [base.withValues(alpha: dark ? .35 : .15), base.withValues(alpha: .88), base],
            stops: const [0, .5, .8]))),
        ])),
        ListView(
        controller: _pageScroll,
        // top 明确为 0：封面顶到屏幕最上（含状态栏后方）
        padding: const EdgeInsets.only(top: 0, bottom: 120),
        children: [
          // 背景大图接顶（返回/搜索浮在封面上，见下）
          Stack(children: [
            AspectRatio(
              aspectRatio: 0.82,
              child: Stack(fit: StackFit.expand, children: [
                // 头图上部清晰、下缘渐隐溶入模糊底，无横向
                // 硬分界（旧版渐到浅色 scaffold 与深底打架）。
                ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) => const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.white, Colors.white, Colors.transparent],
                    stops: [0, 0.6, 1],
                  ).createShader(rect),
                  child: CoverImage(
                    url: _item.backdrop.isNotEmpty
                        ? _item.backdrop
                        : _item.poster,
                    cacheWidth: 1280,
                    placeholder: Container(color: const Color(0xFF2A2A2E)),
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: 0.35),
                        Colors.transparent,
                      ],
                      stops: const [0, 0.4],
                    ),
                  ),
                ),
              ]),
            ),
            Positioned(
              left: 24, right: 24, bottom: 4,
              child: Column(children: [
                if (_item.logo.isNotEmpty)
                  ConstrainedBox(constraints: const BoxConstraints(maxHeight: 110, maxWidth: 300),
                    child: CoverImage(url: _item.logo, cacheWidth: 800, fit: BoxFit.contain,
                        placeholder: const SizedBox.shrink()))
                else
                  ExpandableTitle(_item.name, textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 34, fontWeight: FontWeight.w800, color: fg)),
                if (_item.officialRating.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                    decoration: BoxDecoration(border: Border.all(color: fg.withValues(alpha: .55)),
                        borderRadius: BorderRadius.circular(5)),
                    child: Text(_item.officialRating,
                        style: TextStyle(color: fg, fontSize: 12, fontWeight: FontWeight.w600))),
                ],
              ]),
            ),
          ]),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(20),
              child: Text(_error!, textAlign: TextAlign.center),
            ),
          if (_qualityLine.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
              child: Text(_qualityLine,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 15, color: fg)),
            ),
          if (_item.genres.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(_item.genres.join(' · '),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: fg, fontSize: 15)),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 18, 28, 0),
            child: FilledButton.icon(
              onPressed: _detail == null ? null : _playMain,
              icon: const Icon(Icons.play_arrow, size: 22),
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                    resumeItem == null
                        ? '播放'
                        : '播放  ${_fmtPos(resumeItem.positionSec)}',
                    style: const TextStyle(fontSize: 17)),
              ),
              style: FilledButton.styleFrom(
                // 参考界面：白底黑字大胶囊（浅色模式反过来）
                backgroundColor: Colors.white,
                foregroundColor: Colors.black87,
                elevation: dark ? 0 : 2,
                shadowColor: Colors.black26,
                minimumSize: const Size.fromHeight(56),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(28)),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(36, 16, 36, 0),
            child: Row(
              // 参考界面：已看/收藏居中成组，不再四散两边
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _iconAction(Icons.replay_circle_filled_outlined, '重播', false, _playMain),
                _iconAction(
                    _played ? Icons.check_circle : Icons.check_circle_outline,
                    '已看',
                    _played, () async {
                  final next = !_played;
                  setState(() => _played = next);
                  try {
                    await widget.spider.setPlayed(_item.id, next);
                  } catch (e) {
                    if (mounted) setState(() => _played = !next);
                    _toast('标记失败：$e');
                  }
                }),
                _iconAction(_fav ? Icons.favorite : Icons.favorite_border,
                    '收藏', _fav, () async {
                  final next = !_fav;
                  setState(() => _fav = next);
                  try {
                    await widget.spider.setFavorite(_item.id, next);
                    final isFav = await Store.isFavorite(_favorite.key);
                    if (isFav != next) await Store.toggleFavorite(_favorite);
                  } catch (e) {
                    if (mounted) setState(() => _fav = !next);
                    _toast('收藏失败：$e');
                  }
                }),
                _iconAction(_watch ? Icons.bookmark : Icons.bookmark_border,
                    '待看', _watch, () async {
                  final v = await Store.toggleWatchlist(_favorite);
                  if (mounted) setState(() => _watch = v);
                  _toast(v ? '已加入待看' : '已移出待看');
                }),
                _iconAction(Icons.headphones_outlined, '音频', false,
                    () => _toast('播放时在音轨菜单切换')),
                _iconAction(Icons.chat_bubble_outline, '评论', false,
                    () => _toast('暂无评论')),
              ],
            ),
          ),
          if (_item.overview.isNotEmpty)
            GestureDetector(
              onTap: () =>
                  setState(() => _overviewExpanded = !_overviewExpanded),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
                child: Text(_item.overview,
                    maxLines: _overviewExpanded ? null : 3,
                    overflow: _overviewExpanded
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 16, height: 1.45, color: fg)),
              ),
            ),
          // 参考界面：简介下居中显示观看进度百分比
          if (resumeItem != null && resumeItem.runtimeSec > 0)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(Icons.play_circle_fill,
                    size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                    '${(resumeItem.positionSec * 100 / resumeItem.runtimeSec).clamp(0, 100).round()}%'),
              ]),
            ),
          if (_tmdbRating > 0 ||
              _item.rating > 0 ||
              _item.criticRating > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
              child: Wrap(
                spacing: 18,
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (_tmdbRating > 0)
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                            color: const Color(0xFF01B4E4),
                            borderRadius: BorderRadius.circular(4)),
                        child: const Text('TMDB',
                            style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w800)),
                      ),
                      const SizedBox(width: 6),
                      Text(_tmdbRating.toStringAsFixed(1),
                          style: TextStyle(
                              color: fg,
                              fontSize: 15,
                              fontWeight: FontWeight.w600)),
                    ])
                  else if (_item.rating > 0)
                    Text('★ ${_item.rating.toStringAsFixed(1)}',
                        style: TextStyle(
                            color: fg,
                            fontSize: 15,
                            fontWeight: FontWeight.w600)),
                  if (_item.criticRating > 0)
                    Text('🍅 ${_item.criticRating.round()}%',
                        style: TextStyle(
                            color: fg,
                            fontSize: 15,
                            fontWeight: FontWeight.w600)),
                ],
              ),
            ),
          if (_detail == null && _error == null)
            const Padding(
              padding: EdgeInsets.all(36),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (seasons.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 10),
              child: Row(children: [
                PopupMenuButton<int>(
                  initialValue: seasonIdx,
                  onSelected: (v) => setState(() => _seasonIndex = v),
                  itemBuilder: (_) => [
                    for (var i = 0; i < seasons.length; i++)
                      PopupMenuItem(value: i, child: Text(seasons[i].name)),
                  ],
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(seasons[seasonIdx].name,
                        style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.w700,
                            color: fg)),
                    const Icon(Icons.keyboard_arrow_down),
                  ]),
                ),
                const Spacer(),
                // 参考界面：季切换箭头 + 更多（全部集列表）
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: seasonIdx > 0
                      ? () => setState(() {
                            _seasonIndex = seasonIdx - 1;
                            _epRange = 0;
                          })
                      : null,
                  icon: const Icon(Icons.arrow_back, size: 20),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: seasonIdx < seasons.length - 1
                      ? () => setState(() {
                            _seasonIndex = seasonIdx + 1;
                            _epRange = 0;
                          })
                      : null,
                  icon: const Icon(Icons.arrow_forward, size: 20),
                ),
                TextButton(
                  onPressed: () => _allEpisodesSheet(seasonIdx),
                  child: const Text('更多'),
                ),
              ]),
            ),
            // 集数范围胶囊 1-5 / 6-10…，点选横滑到该段
            if (seasons[seasonIdx].episodes.length > 5)
              SizedBox(
                height: 40,
                child: LiquidChipRow(
                  labels: [
                    for (var i = 0;
                        i < (seasons[seasonIdx].episodes.length + 4) ~/ 5;
                        i++)
                      '${i * 5 + 1}-${(i * 5 + 5).clamp(0, seasons[seasonIdx].episodes.length)}'
                  ],
                  selectedIndex: _epRange,
                  spacing: 10,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 20, vertical: 3),
                  onTap: (i) {
                    setState(() => _epRange = i);
                    if (_epScroll.hasClients) {
                      _epScroll.animateTo(i * 5 * 262.0,
                          duration: const Duration(milliseconds: 350),
                          curve: Curves.easeOut);
                    }
                  },
                ),
              ),
            const SizedBox(height: 12),
            SizedBox(
              height: 228,
              child: ListView.separated(
                controller: _epScroll,
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                itemCount: seasons[seasonIdx].episodes.length,
                separatorBuilder: (_, __) => const SizedBox(width: 14),
                itemBuilder: (_, i) => _episodeCard(
                    seasons[seasonIdx].episodes[i], seasonIdx, i),
              ),
            ),
          ],
          if (_item.people.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 24, 20, 10),
              child: Text('演职人员',
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: fg)),
            ),
            SizedBox(
              height: 170,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                itemCount: _item.people.length,
                separatorBuilder: (_, __) => const SizedBox(width: 14),
                itemBuilder: (_, i) {
                  final p = _item.people[i];
                  return SizedBox(
                    width: 96,
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          AspectRatio(
                            aspectRatio: 1,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(16),
                              child: CoverImage(
                                url: p.image,
                                cacheWidth: 240,
                                placeholder: Container(
                                  color: const Color(0xFF2A2A2E),
                                  child: const Center(
                                      child: Icon(Icons.person,
                                          color: Colors.white38)),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(p.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontWeight: FontWeight.w600, color: fg)),
                          Text(p.role,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: cs.onSurfaceVariant)),
                        ]),
                  );
                },
              ),
            ),
          ],
          if ((_detail?.similar ?? const []).isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(12, 24, 12, 10),
              child: Text('类似作品',
                  style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                      color: fg)),
            ),
            LayoutBuilder(builder: (context, constraints) {
              const side = 12.0, gap = 12.0;
              final w = constraints.maxWidth;
              final cols = w >= 900 ? 6 : (w >= 600 ? 4 : 3);
              final cardW = (w - side * 2 - gap * (cols - 1)) / cols;
              return SizedBox(
              height: cardW * 1.5 + 46,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: side),
                itemCount: _detail!.similar.length,
                separatorBuilder: (_, __) => const SizedBox(width: gap),
                itemBuilder: (_, i) {
                  final item = _detail!.similar[i];
                  return GestureDetector(
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => EmbyDetailPage(
                            spider: widget.spider,
                            server: widget.server,
                            item: item),
                      ),
                    ),
                    child: SizedBox(
                      width: cardW,
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            AspectRatio(
                              aspectRatio: 0.70,
                              child: Stack(children: [
                                Positioned.fill(
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(14),
                                    child: CoverImage(
                                      url: item.poster,
                                      cacheWidth: 360,
                                      placeholder: Container(
                                          color: const Color(0xFF2A2A2E)),
                                    ),
                                  ),
                                ),
                                // 参考界面：右上集数蓝标、右下评分
                                if (item.childCount > 0 && item.isSeries)
                                  Positioned(
                                    top: 6,
                                    right: 6,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 7, vertical: 2),
                                      decoration: const BoxDecoration(
                                        color: Color(0xFF0A84FF),
                                        shape: BoxShape.circle,
                                      ),
                                      child: Text('${item.childCount}',
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700)),
                                    ),
                                  ),
                                if (item.rating > 0)
                                  Positioned(
                                    bottom: 6,
                                    right: 6,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.black
                                            .withValues(alpha: 0.55),
                                        borderRadius:
                                            BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                          item.rating.toStringAsFixed(1),
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 12)),
                                    ),
                                  ),
                              ]),
                            ),
                            const SizedBox(height: 6),
                            Text(item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontWeight: FontWeight.w600, color: fg)),
                            Text(item.year?.toString() ?? '',
                                style: TextStyle(
                                    fontSize: 12, color: cs.onSurfaceVariant)),
                          ]),
                    ),
                  );
                },
              ),
              );
            }),
          ],
          if (_item.backdrops.length > 1) ...[
            const Padding(padding: EdgeInsets.fromLTRB(20, 24, 20, 10),
              child: Text('艺术图', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700, color: fg))),
            SizedBox(height: 150, child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              itemCount: _item.backdrops.length,
              separatorBuilder: (_, __) => const SizedBox(width: 12),
              itemBuilder: (_, i) => ClipRRect(borderRadius: BorderRadius.circular(14),
                child: SizedBox(width: 260, child: CoverImage(url: _item.backdrops[i], cacheWidth: 640,
                    placeholder: Container(color: const Color(0xFF2A2A2E))))),
            )),
          ],
          ..._linkChips(),
          ..._mediaCards(),
        ],
        ),
        // 顶部渐变遮罩：列表滚动时内容（链接/媒体信息标题）从
        // 状态栏与浮动按钮下穿过会重叠看不清，遮罩盖住穿过区。
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: MediaQuery.paddingOf(context).top + 64,
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: _scrolledPastCover ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Theme.of(context).scaffoldBackgroundColor,
                    Theme.of(context)
                        .scaffoldBackgroundColor
                        .withValues(alpha: 0),
                  ],
                  stops: const [0.72, 1],
                ),
              ),
              ),
            ),
          ),
        ),
        // 封面接顶：返回/搜索直接浮在封面上，不再单独一排灰底顶栏
        Positioned(
          top: MediaQuery.paddingOf(context).top + 4,
          left: 16,
          right: 16,
          child: Row(children: [
            IconButton.filledTonal(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.arrow_back_ios_new),
              tooltip: '返回',
            ),
            const Spacer(),
            // 参考界面：搜索+更多合成一个毛玻璃胶囊
            Container(
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  onPressed: _searchDetail,
                  icon: const Icon(Icons.search, color: Colors.white),
                  tooltip: '搜索',
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_horiz, color: Colors.white),
                  tooltip: '更多',
                  onSelected: (v) {
                    if (v == 'server') {
                      _toast(
                          '${widget.server.name} · ${widget.server.server}');
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                        value: 'server',
                        child: Text('来源：${widget.server.name}')),
                  ],
                ),
              ]),
            ),
          ]),
        ),
      ]),
    );
  }
}
