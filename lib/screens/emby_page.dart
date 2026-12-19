import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/emby_spider.dart';
import '../services/store.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/glass.dart';
import '../widgets/responsive.dart';
import 'emby_add_page.dart';
import 'player_page.dart';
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
          top: 6,
          right: 6,
          child: Container(
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            padding: const EdgeInsets.symmetric(horizontal: 6),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: const Color(0xFF1E88E5),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text('${item.childCount}',
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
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
  const EmbyPage({super.key, this.active = true});

  @override
  State<EmbyPage> createState() => _EmbyPageState();
}

class _EmbyPageState extends State<EmbyPage> {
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
  final _carousel = PageController();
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
    if (widget.active) _start();
  }

  @override
  void didUpdateWidget(EmbyPage old) {
    super.didUpdateWidget(old);
    if (widget.active && !_started) _start();
  }

  @override
  void dispose() {
    _carouselTimer?.cancel();
    _carousel.dispose();
    super.dispose();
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
        if (core.counts != null) _counts = core.counts;
        _loading = false;
        _error = null;
        _carouselPage = 0;
      });
      _armCarousel();
      final sec = await spider.homeSections(core.libraries,
          onSection: (libId, items, total) {
        if (!mounted || seq != _loadSeq) return;
        setState(() {
          _sections = {..._sections, libId: items};
          if (total > 0) _totals = {..._totals, libId: total};
        });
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
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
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

  void _armCarousel() {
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
      final entry =
          EmbyServer(name: name, server: r.server, remark: r.remark);
      final servers = [
        for (final e in _servers)
          if (e.server != r.server) e,
        entry,
      ];
      await Store.saveEmbyServers(servers);
      await Store.saveEmbyCurrent(r.server);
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

  Future<void> _switchServer() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('切换服务器',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.arrow_back),
            title: const Text('返回资源库列表'),
            onTap: () => Navigator.pop(ctx, '__back__'),
          ),
          for (final s in _servers)
            ListTile(
              leading: Icon(Icons.dns_outlined,
                  color: s.server == _current?.server
                      ? Theme.of(ctx).colorScheme.primary
                      : null),
              title: Text(s.name),
              subtitle: Text(
                  [s.server, if (s.remark.isNotEmpty) s.remark].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                if (s.server == _current?.server)
                  Icon(Icons.check,
                      color: Theme.of(ctx).colorScheme.primary),
                IconButton(
                  icon: const Icon(Icons.tune),
                  tooltip: '源配置',
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => SourceConfigPage(
                            title: s.name,
                            configKey: s.server,
                            isServer: true),
                      ),
                    );
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: '删除服务器',
                  onPressed: () => Navigator.pop(ctx, 'delete:${s.server}'),
                ),
              ]),
              onTap: () => Navigator.pop(ctx, s.server),
            ),
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('添加服务器'),
            subtitle: const Text('Emby / Jellyfin，地址 + 账号密码'),
            onTap: () => Navigator.pop(ctx, '__add__'),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == '__back__') {
      setState(() => _entered = false);
      return;
    }
    if (picked == '__add__') {
      await _addServer();
      return;
    }
    if (picked.startsWith('delete:')) {
      final server = picked.substring(7);
      final target = _servers.where((e) => e.server == server).firstOrNull;
      if (target == null) return;
      final ok = await confirmDelete(context,
          title: '删除服务器',
          content: '删除「${target.name}」？只删本机记录，服务器上的媒体不受影响。');
      if (!ok || !mounted) return;
      final servers = _servers.where((e) => e.server != server).toList();
      await Store.saveEmbyServers(servers);
      setState(() {
        _servers = servers;
        if (_current?.server == server) {
          _current = servers.firstOrNull;
          _libraries = [];
          _resume = [];
          _latest = [];
          _sections = {};
          _totals = {};
          _counts = null;
        }
      });
      if (_current != null && _entered) {
        await Store.saveEmbyCurrent(_current!.server);
        await _loadHome();
      } else {
        setState(() {
          _loading = false;
          if (_current == null) _entered = false;
        });
      }
      return;
    }
    // 点某个服务器直接进入其首页，不再多点一次。
    setState(() {
      _current = _servers.where((e) => e.server == picked).firstOrNull;
      _entered = true;
    });
    await Store.saveEmbyCurrent(picked);
    await _loadHome();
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
          content: TextField(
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

  Widget _img(String url, {BoxFit fit = BoxFit.cover, int cacheWidth = 600}) {
    return CoverImage(
      url: url,
      fit: fit,
      cacheWidth: cacheWidth,
      placeholder: Container(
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
            aspectRatio: 2 / 3,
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
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 10),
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

  Widget _rail(List<EmbyItem> items) {
    return SizedBox(
      height: 228,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 12),
        itemBuilder: (_, i) => _posterCard(items[i]),
      ),
    );
  }

  Widget _carouselView() {
    final items = _carouselItems;
    if (items.isEmpty) return const SizedBox(height: 90);
    return Column(children: [
      SizedBox(
        height: 430,
        child: PageView.builder(
          controller: _carousel,
          itemCount: items.length,
          onPageChanged: (i) => setState(() => _carouselPage = i),
          itemBuilder: (_, i) {
            final item = items[i];
            return GestureDetector(
              onTap: () => _openItem(item),
              child: Stack(fit: StackFit.expand, children: [
                _img(item.backdrop.isNotEmpty ? item.backdrop : item.poster,
                    cacheWidth: 1280),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: 0.18),
                        Colors.transparent,
                        Theme.of(context)
                            .scaffoldBackgroundColor
                            .withValues(alpha: 0.72),
                        Theme.of(context).scaffoldBackgroundColor,
                      ],
                      stops: const [0, 0.35, 0.78, 1],
                    ),
                  ),
                ),
                Positioned(
                  left: 24,
                  right: 24,
                  bottom: 34,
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
                            style: const TextStyle(fontSize: 15)),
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
      Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < items.length; i++)
            Container(
              width: i == _carouselPage ? 18 : 7,
              height: 7,
              margin: const EdgeInsets.symmetric(horizontal: 3),
              decoration: BoxDecoration(
                color: i == _carouselPage
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context)
                        .colorScheme
                        .onSurfaceVariant
                        .withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
        ],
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
            height: 92,
            decoration: BoxDecoration(
              color: const Color(0xFF1D1D24),
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ShaderMask(
                    shaderCallback: (rect) => const LinearGradient(
                      colors: [
                        Color(0xFFFF5A76),
                        Color(0xFFB388FF),
                        Color(0xFF4FC3F7),
                      ],
                    ).createShader(rect),
                    child: Text(_fmtCount(value),
                        maxLines: 1,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 26,
                            fontWeight: FontWeight.w800)),
                  ),
                  const SizedBox(height: 4),
                  Text(label,
                      style: const TextStyle(
                          color: Color(0xFFB9B9C4), fontSize: 13)),
                ]),
          ),
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 28, 20, 8),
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
                color: cs.surface.withValues(alpha: 0.55),
                border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.45)),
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
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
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
    setState(() {
      _current = s;
      _entered = true;
    });
    Store.saveEmbyCurrent(s.server);
    await _loadHome();
  }

  /// 资源库根页：已创建的服务器列表，点某个直接进其首页。
  Widget _serverList() {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 120),
        children: [
          Row(children: [
            const Expanded(
              child: Text('资源库',
                  style:
                      TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
            ),
            IconButton.filledTonal(
              onPressed: _addServer,
              icon: const Icon(Icons.add),
              tooltip: '添加服务器',
            ),
          ]),
          const SizedBox(height: 4),
          Text('点服务器直接进入',
              style: TextStyle(color: cs.onSurfaceVariant)),
          const SizedBox(height: 16),
          if (_servers.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 64),
              child: Column(children: [
                Icon(Icons.dns_outlined,
                    size: 56, color: cs.onSurfaceVariant),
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
            )
          else
            for (final s in _servers)
              Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: ListTile(
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  leading: Icon(Icons.dns_rounded,
                      size: 30,
                      color: s.server == _current?.server
                          ? cs.primary
                          : cs.onSurfaceVariant),
                  title: Text(s.name,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w700)),
                  subtitle: Text(
                      [s.server, if (s.remark.isNotEmpty) s.remark]
                          .join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _enterServer(s),
                ),
              ),
        ],
      ),
    );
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
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _entered = false);
      },
      child: Scaffold(
      body: Stack(children: [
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
            child: ListView(
              padding: const EdgeInsets.only(bottom: 120),
              children: [
                _carouselView(),
                if (_resume.isNotEmpty) ...[
                  _sectionHead('继续观看'),
                  _rail(_resume),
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
                    _rail(_sections[lib.id]!),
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
        // 顶栏参考图：服名胶囊左上（左距 16、高 44，紧贴状态栏
        // 下方与时间行同高，不再下移），右侧搜索+收藏心圆形按钮
        // 同高对齐。无整条底栏，海报从其下透出；返回走左滑或
        // 服名菜单里的「返回资源库列表」。
        Positioned(
          top: 4,
          left: 16,
          right: 16,
          child: Row(children: [
            GestureDetector(
              onTap: _switchServer,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(22),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(
                    height: 44,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: cs.surface.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(22),
                      border: Border.all(
                          color: cs.outlineVariant.withValues(alpha: 0.45)),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: cs.primary,
                        ),
                        child: const Icon(Icons.play_arrow,
                            color: Colors.white, size: 18),
                      ),
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 150),
                        child: Text(_current?.name ?? '资源库',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 16, fontWeight: FontWeight.w700)),
                      ),
                      const Icon(Icons.keyboard_arrow_down, size: 19),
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
              padding: centeredPadding(context, maxWidth: 1100)
                  .add(const EdgeInsets.only(bottom: 110)),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: posterColumns(context),
                mainAxisSpacing: 14,
                crossAxisSpacing: 12,
                childAspectRatio: 0.52,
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
                      padding: centeredPadding(context, maxWidth: 1100)
                          .add(const EdgeInsets.only(bottom: 110)),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: posterColumns(context),
                        mainAxisSpacing: 14,
                        crossAxisSpacing: 12,
                        childAspectRatio: 0.52,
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
                                placeholder:
                                    Container(color: const Color(0xFF2A2A2E)),
                              ),
                            ),
                          ),
                          title: Text(item.name),
                          subtitle: Text(item.metaLine),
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
  void initState() {
    super.initState();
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
    _toast('正在准备播放…');
    try {
      // 候选链：主地址+备用（直放↔转码），播放页失败自动切
      final cands = await widget.spider.playCandidates(ep.id);
      final r = cands.first;
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PlayerPage(
            title: _item.name,
            episode: ep.id == _item.id ? '' : ep.name,
            url: r.url,
            pic: _item.poster,
            headers: r.headers,
            sourceName: widget.server.name,
            lines: lines,
            lineIndex: seasonIdx,
            episodeIndex: epIdx,
            fallbacks: cands.skip(1).toList(),
            resolver: (line, epName, rawId) async {
              final rr = await widget.spider.play(line, rawId);
              return (url: rr.url, headers: rr.headers);
            },
            fallbackResolver: (line, epName, rawId) =>
                widget.spider.playCandidates(rawId),
          ),
        ),
      );
    } catch (e) {
      _toast('播放失败：${EmbySpider.friendlyError(e, widget.server.server)}');
    }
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
    if (_item.runtimeMin > 0) parts.add('${_item.runtimeMin} 分钟');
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
      if (v.videoRange.isNotEmpty) parts.add(v.videoRange);
      if (v.frameRate > 0) parts.add('${v.frameRate.round()}FPS');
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
    );
  }

  Widget _episodeCard(EmbyItem ep, int seasonIdx, int epIdx) {
    return GestureDetector(
      onTap: () => _playEpisode(ep, seasonIdx, epIdx),
      child: SizedBox(
        width: 220,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(children: [
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: CoverImage(
                    url: ep.backdrop.isNotEmpty ? ep.backdrop : ep.poster,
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
    void add(String label, List<String> keys, String Function(String) url) {
      for (final k in keys) {
        final v = ids[k] ?? ids[k.toLowerCase()] ?? '';
        if (v.isNotEmpty) {
          links.add((label, url(v)));
          return;
        }
      }
    }

    add('豆瓣', ['Douban', 'douban'],
        (v) => 'https://movie.douban.com/subject/$v/');
    add('IMDb', ['Imdb', 'imdb'],
        (v) => 'https://www.imdb.com/title/$v/');
    add('TheMovieDB', ['Tmdb', 'tmdb'],
        (v) => 'https://www.themoviedb.org/${_item.isSeries ? 'tv' : 'movie'}/$v');
    add('TVDB', ['Tvdb', 'tvdb'],
        (v) => 'https://thetvdb.com/dereferrer/series/$v');
    if (links.isEmpty) return const [];
    return [
      const Padding(
        padding: EdgeInsets.fromLTRB(20, 24, 20, 10),
        child: Text('链接',
            style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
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

  List<Widget> _mediaCards() {
    if (_media.isEmpty) return const [];
    final cards = <Widget>[];
    for (final m in _media) {
      for (final st in m.streams) {
        final rows = <(String, String)>[
          if (st.displayTitle.isNotEmpty) ('标题', st.displayTitle),
          if (st.codec.isNotEmpty) ('编码', st.codec),
          if (st.width > 0 && st.height > 0)
            ('分辨率', '${st.width}x${st.height}'),
          if (st.frameRate > 0)
            ('帧率', st.frameRate.toStringAsFixed(1)),
          if (st.bitrate > 0) ('比特率', '${(st.bitrate / 1000).round()}kbps'),
          if (st.videoRange.isNotEmpty) ('动态范围', st.videoRange),
          if (st.profile.isNotEmpty) ('配置', st.profile),
          if (st.language.isNotEmpty) ('语言', st.language),
          if (st.channelLayout.isNotEmpty) ('布局', st.channelLayout),
          if (st.channels > 0) ('声道', '${st.channels}'),
          if (st.sampleRate > 0) ('采样率', '${st.sampleRate}Hz'),
          if (st.bitDepth > 0) ('位深', '${st.bitDepth}'),
        ];
        if (rows.isEmpty) continue;
        final (icon, label) = switch (st.type) {
          'Video' => (Icons.videocam_outlined, '视频'),
          'Audio' => (Icons.volume_up_outlined, '音频'),
          'Subtitle' => (Icons.subtitles_outlined, '字幕'),
          _ => (Icons.info_outline, st.type),
        };
        cards.add(Container(
          width: 300,
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(icon),
              const SizedBox(width: 10),
              Text(label,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w700)),
              if (st.isDefault) ...[
                const SizedBox(width: 10),
                const Icon(Icons.check, size: 19),
              ],
            ]),
            const SizedBox(height: 12),
            for (final r in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                          width: 64,
                          child: Text(r.$1,
                              style: const TextStyle(
                                  fontWeight: FontWeight.w600))),
                      Expanded(
                        child: Text(r.$2,
                            style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ),
                    ]),
              ),
          ]),
        ));
      }
    }
    if (cards.isEmpty) return const [];
    final first = _media.first;
    return [
      const Padding(
        padding: EdgeInsets.fromLTRB(20, 24, 20, 10),
        child: Text('媒体信息',
            style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
      ),
      SizedBox(
        height: 330,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          itemCount: cards.length,
          separatorBuilder: (_, __) => const SizedBox(width: 14),
          itemBuilder: (_, i) => cards[i],
        ),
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
                if (first.path.isNotEmpty) first.path.split('/').last,
                [
                  widget.server.name,
                  if (first.container.isNotEmpty)
                    first.container.toUpperCase(),
                  if (first.sizeBytes > 0)
                    '${(first.sizeBytes / 1024 / 1024).toStringAsFixed(1)} MB',
                  if (first.bitrate > 0)
                    '${(first.bitrate / 1000000).toStringAsFixed(3)} Mbps',
                ].join(' · '),
              ].join('\n'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
        ),
    ];
  }


  Future<void> _searchDetail() async {
    final ctl = TextEditingController();
    final kw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('搜索 Emby'),
        content: TextField(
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
    final seasons = _detail?.seasons ?? const [];
    final seasonIdx =
        seasons.isEmpty ? 0 : _seasonIndex.clamp(0, seasons.length - 1);
    final hasResume = _item.positionSec > 0 ||
        seasons.any((s) => s.episodes.any((e) => e.positionSec > 0));
    return Scaffold(
      body: Stack(children: [
        ListView(
        padding: const EdgeInsets.only(bottom: 120),
        children: [
          // 背景大图（返回/搜索在固定毛玻璃顶栏，见下）
          Stack(children: [
            AspectRatio(
              aspectRatio: 4 / 5,
              child: Stack(fit: StackFit.expand, children: [
                CoverImage(
                  url: _item.backdrop.isNotEmpty
                      ? _item.backdrop
                      : _item.poster,
                  cacheWidth: 1280,
                  placeholder: Container(color: const Color(0xFF2A2A2E)),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withValues(alpha: 0.22),
                        Colors.transparent,
                        Theme.of(context)
                            .scaffoldBackgroundColor
                            .withValues(alpha: 0.55),
                        Theme.of(context).scaffoldBackgroundColor,
                      ],
                      stops: const [0, 0.4, 0.8, 1],
                    ),
                  ),
                ),
              ]),
            ),
            Positioned(
              left: 24,
              right: 24,
              bottom: 8,
              child: Text(_item.name,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 34, fontWeight: FontWeight.w800)),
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
                  style: const TextStyle(fontSize: 15)),
            ),
          if (_item.genres.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(_item.genres.join(' · '),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant)),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 18, 28, 0),
            child: FilledButton.icon(
              onPressed: _detail == null ? null : _playMain,
              icon: const Icon(Icons.play_arrow, size: 27),
              label: Text(hasResume ? '继续播放' : '播放',
                  style: const TextStyle(fontSize: 17)),
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(54),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(28)),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(36, 18, 36, 0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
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
                _iconAction(Icons.movie_outlined, widget.server.name, false,
                    () => _toast('${widget.server.name} · ${widget.server.server}')),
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
                    style: TextStyle(
                        height: 1.45, color: cs.onSurfaceVariant)),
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
                        style: const TextStyle(
                            fontSize: 19, fontWeight: FontWeight.w700)),
                    const Icon(Icons.keyboard_arrow_down),
                  ]),
                ),
                const Spacer(),
                Text('${seasons[seasonIdx].episodes.length} 集',
                    style: TextStyle(color: cs.onSurfaceVariant)),
              ]),
            ),
            SizedBox(
              height: 172,
              child: ListView.separated(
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
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
            ),
            SizedBox(
              height: 158,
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
                              style:
                                  const TextStyle(fontWeight: FontWeight.w600)),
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
              padding: EdgeInsets.fromLTRB(20, 24, 20, 10),
              child: Text('类似作品',
                  style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700)),
            ),
            SizedBox(
              height: 228,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 20),
                itemCount: _detail!.similar.length,
                separatorBuilder: (_, __) => const SizedBox(width: 12),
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
                      width: 118,
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            AspectRatio(
                              aspectRatio: 2 / 3,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: CoverImage(
                                  url: item.poster,
                                  cacheWidth: 360,
                                  placeholder:
                                      Container(color: const Color(0xFF2A2A2E)),
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600)),
                            Text(item.year?.toString() ?? '',
                                style: TextStyle(
                                    fontSize: 12, color: cs.onSurfaceVariant)),
                          ]),
                    ),
                  );
                },
              ),
            ),
          ],
          ..._linkChips(),
          ..._mediaCards(),
        ],
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: StickyGlassTopBar(
            child: Row(children: [
              IconButton.filledTonal(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.arrow_back_ios_new),
                tooltip: '返回',
              ),
              const Spacer(),
              IconButton.filledTonal(
                onPressed: _searchDetail,
                icon: const Icon(Icons.search),
                tooltip: '搜索',
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}
