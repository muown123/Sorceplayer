import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/clearable_search_field.dart';
import '../widgets/glass.dart';
import '../widgets/liquid_capsule.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/file_pick.dart';
import '../services/local_files.dart';
import 'package:file_picker/file_picker.dart' show FileType;
import 'package:path_provider/path_provider.dart';
import '../services/poster_badge.dart';
import '../services/site_cache.dart';
import '../services/store.dart';
import 'detail_page.dart';
import 'html_page.dart';
import 'media_pages.dart';
import '../services/media_sources.dart';
import 'platform_login_page.dart';
import 'source_config_page.dart';
import '../services/source_config.dart';
import '../widgets/responsive.dart';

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
  bool _loadingMore = false;
  String? _error;

  /// 加载满 5 秒还没出来：骨架上方提示继续等待（总上限
  /// 15 秒，超时出重试），不让用户干瞪骨架猜死没死。
  bool _slowHint = false;

  void _onSlow() {
    if (mounted && _loading && !_slowHint) {
      setState(() => _slowHint = true);
    }
  }


  /// 预取站点首页（进入订阅时调用）：用户还在站点列表里选，
  /// 首页已在后台拉好进 SiteCache，点进去直接显示。
  static void prefetchHome(Site site) {
    // JS/py 插件站（type 3/5/6/7/8）不预取：进订阅只是看
    // 站点列表，后台执行插件会建 JSCore runtime 跑插件代码，
    // 原生层崩溃/看门狗杀进程表现为「点订阅闪退」，且用户
    // 还没点那个站。CMS 与便宜的直连类（AList/RSS/SQLite/
    // 平台直连）预取，点进去直接显示；Emby 要登录不预取。
    if (!const [0, 1, 4, 10, 11, 12, 14, 15, 16].contains(site.type)) {
      return;
    }
    unawaited(() async {
      final hit = await SiteCache.peekHome(site);
      if (hit != null && SiteCache.isFresh(hit.at, SiteCache.homeFresh)) {
        return;
      }
      await SiteCache.fetchHome(site);
    }().catchError((_) {}));
  }

  @override
  void initState() {
    super.initState();
    // type=13 HTML 网页站不是爬虫源：不走 CMS/spider 加载，
    // build 直接转 HtmlPage（首页选源/深链等入口统一兜底，
    // 以前这类入口把 HTML 当 CMS 拉，点开报错/没反应）。
    if (widget.site.type != 13) _loadHome();
    _loadLoginState();
  }

  /// 平台直连源（哔哩 14 / 抖音 15 / 红果 16）登录态：
  /// 是否已填 Cookie。入口必须明显——顶栏带字「登录」按钮
  /// + 页顶横幅，旧版只有一个调音台图标，用户找不到。
  bool _hasCookie = false;
  bool get _isPlatform => const [14, 15, 16].contains(widget.site.type);

  Future<void> _loadLoginState() async {
    if (!_isPlatform) return;
    final cfg = await SourceConfigs.load(widget.site.api);
    if (mounted) {
      setState(() => _hasCookie = cfg.cookie.trim().isNotEmpty);
    }
  }

  Future<void> _openConfig() async {
    if (_isPlatform) {
      // 平台直连源先进登录页（扫码/验证码/密码/网页登录，
      // 仿截图几种方式），手动粘贴 Cookie 在登录页里。
      final ok = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => PlatformLoginPage(
            type: widget.site.type,
            name: widget.site.name,
            configKey: widget.site.api,
          ),
        ),
      );
      await _loadLoginState();
      if (ok == true && mounted) _loadHome(force: true);
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SourceConfigPage(
          title: widget.site.name,
          configKey: widget.site.api,
          isServer: widget.site.type == 9,
          needs: SourceConfigNeeds.forSite(widget.site.type,
              ext: widget.site.ext),
        ),
      ),
    );
    _loadLoginState();
  }

  /// 登录提示横幅：未登录才显示，登录后关闭（顶栏
  /// 「已登录」仍可点进去重新登录/退出/改 Cookie）。
  /// 红果扫码保存登录态，但播放仍卡 App 签名，横幅说明。
  Widget _platformBanner() {
    final (text, btn) = switch (widget.site.type) {
      14 => ('免登录可看（最高 720P），登录后可请求 1080P', '登录'),
      15 => ('热搜免登录；搜索/播放需登录', '登录'),
      _ => ('红果常常不为未登录的设备播放，扫码登录后保存登录态'
            '（播放仍需 App 签名）', '扫码登录'),
    };
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 2),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(
              Icons.login,
              size: 20,
              color: cs.primary),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: _openConfig,
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 16),
            ),
            child: Text(btn),
          ),
        ],
      ),
    );
  }

  void _prefetchCovers(List<Vod> vods) {
    // 只预载首屏量级，预载太多与可见图抢并发路反而卡滚动。
    CoverImage.prefetchAll([
      for (final v in vods.take(12))
        if (v.pic.isNotEmpty) (url: v.pic, headers: v.picHeaders),
    ]);
  }

  /// 全部源类型共用 SiteCache：内存/磁盘缓存先上屏秒开，
  /// 新鲜期内不发请求，过期后台刷新覆盖（失败保留旧内容），
  /// 无缓存才骨架等网络。force=手动刷新，绕过缓存直拉。
  Future<void> _loadHome({bool force = false}) async {
    if (!force) {
      final hit = await SiteCache.peekHome(widget.site);
      if (!mounted) return;
      if (hit != null) {
        setState(() {
          _cats = hit.cats;
          _vods = hit.vods;
          _currentCat = null;
          _page = 1;
          _loading = false;
          _error = null;
        });
        _prefetchCategories(hit.cats);
        _prefetchCovers(hit.vods);
        if (SiteCache.isFresh(hit.at, SiteCache.homeFresh)) return;
        unawaited(_refreshHome());
        return;
      }
    }
    setState(() {
      _loading = true;
      _error = null;
      _slowHint = false;
    });
    await _refreshHome();
  }

  Future<void> _refreshHome() async {
    try {
      final (cats, vods) = await SiteCache.fetchHome(widget.site,
          onSlow: _onSlow, onPartial: (c, v) {
        // CMS 分类/列表谁先到谁先上屏，不等两路都齐。
        if (!mounted || _vods.isNotEmpty) return;
        setState(() {
          if (c != null) _cats = c;
          if (v != null) _vods = v;
          _currentCat = null;
          _page = 1;
          _loading = false;
          _error = null;
        });
      });
      if (!mounted) return;
      // 后台刷新回来时用户已切到分类/搜索，不抢当前列表，
      // 只更新分类 chips；缓存已回写，切回「最新」即新版。
      setState(() {
        _cats = cats;
        if (_currentCat == null) {
          _vods = vods;
          _page = 1;
        }
        _loading = false;
        _slowHint = false;
        _error = null;
      });
      _prefetchCategories(cats);
      _prefetchCovers(vods);
    } catch (e) {
      if (!mounted) return;
      // 已有列表时刷新失败不整页报错，保留旧内容；只有
      // 分类 chips、列表为空也算失败，要给重试，不能只剩
      // 「暂无内容」让用户猜。
      setState(() {
        _loading = false;
        _slowHint = false;
        if (_vods.isEmpty) _error = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      });
    }
  }

  /// 首页出来后预取前 3 个分类第一页，点 chip 秒显；
  /// 插件类（3/5/6/7/8/17）不预取，避免后台执行插件代码，
  /// 点分类时再正常拉（其分类结果同样进 SiteCache）。
  void _prefetchCategories(List<Category> cats) {
    if (const [3, 5, 6, 7, 8, 17].contains(widget.site.type)) return;
    for (final cat in cats.take(3)) {
      unawaited(() async {
        final hit = await SiteCache.peekCategory(widget.site, cat.id);
        if (hit != null &&
            SiteCache.isFresh(hit.at, SiteCache.homeFresh)) {
          return;
        }
        await SiteCache.fetchCategory(widget.site, cat.id, 1);
      }().catchError((_) {}));
    }
  }

  Future<void> _loadCategory(Category cat) async {
    final hit = await SiteCache.peekCategory(widget.site, cat.id);
    if (!mounted) return;
    if (hit != null) {
      setState(() {
        _currentCat = cat.id;
        _page = 1;
        _vods = hit.vods;
        _loading = false;
        _error = null;
      });
      _prefetchCovers(hit.vods);
      if (SiteCache.isFresh(hit.at, SiteCache.homeFresh)) return;
      // 过期先显旧列表，下方后台拉新覆盖。
    } else {
      setState(() {
        _loading = true;
        _error = null;
        _slowHint = false;
        _currentCat = cat.id;
        _page = 1;
        // 无缓存切分类先清旧列表：失败时不能把上一分类的
        // 列表顶在新分类名下装成功。
        _vods = [];
      });
    }
    try {
      final vods = await SiteCache.fetchCategory(widget.site, cat.id, 1,
          onSlow: _onSlow);
      _prefetchCovers(vods);
      if (!mounted || _currentCat != cat.id) return;
      setState(() {
        _vods = vods;
        _loading = false;
        _slowHint = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || _currentCat != cat.id) return;
      setState(() {
        _loading = false;
        _slowHint = false;
        // 有过期缓存旧列表时不整页报错；无列表给错误+重试。
        if (_vods.isEmpty) _error = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      });
    }
  }

  /// 错误页重试：当前在某分类就重拉该分类，否则重拉首页。
  void _retry() {
    final catId = _currentCat;
    if (catId != null) {
      for (final c in _cats) {
        if (c.id == catId) {
          _loadCategory(c);
          return;
        }
      }
    }
    _loadHome(force: true);
  }

  Future<void> _loadMore() async {
    // 滚动通知会连发多次，无守卫会同页并发拉多次、重复追加。
    if (_currentCat == null || _loadingMore) return;
    _loadingMore = true;
    final next = _page + 1;
    try {
      // 翻页结果进内存缓存：退回上一页再滚回来不重拉。
      final hit =
          await SiteCache.peekCategory(widget.site, _currentCat!, page: next);
      final vods = (hit != null &&
              SiteCache.isFresh(hit.at, SiteCache.homeFresh))
          ? hit.vods
          : await SiteCache.fetchCategory(widget.site, _currentCat!, next);
      if (!mounted || vods.isEmpty) return;
      setState(() {
        _page = next;
        _vods = [..._vods, ...vods];
      });
    } catch (_) {
      // 加载更多失败静默
    } finally {
      _loadingMore = false;
    }
  }

  /// 本地源文件丢了（旧条目无内嵌副本）：一键重新导入，
  /// 选回原文件写到条目期望的 imported_files/<原文件名>，
  /// 存内嵌副本后直接重载，不用删条目重加。
  Future<void> _reimportLocal() async {
    try {
      final result = await FilePick.pick(
          type: FileType.custom, allowedExtensions: ['py', 'js', 'json', 'txt']);
      final f = result?.files.single;
      if (f == null) return;
      final bytes =
          f.bytes ?? (f.path != null ? await File(f.path!).readAsBytes() : null);
      if (bytes == null) throw Exception('无法读取所选文件');
      final rel = LocalFiles.relativeOf(widget.site.api) ??
          'imported_files/${LocalFiles.fileNameOf(widget.site.api)}';
      final docs = await getApplicationDocumentsDirectory();
      final dest = File('${docs.path}/$rel');
      await dest.parent.create(recursive: true);
      await dest.writeAsBytes(bytes, flush: true);
      await LocalFiles.saveEmbedded(
          rel, utf8.decode(bytes, allowMalformed: true));
      if (!mounted) return;
      await SiteCache.invalidateSite(widget.site);
      await _loadHome(force: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('重新导入失败：$e')));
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
              ClearableSearchField(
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
      _slowHint = false;
      _currentCat = null;
    });
    try {
      final vods = await SiteCache.search(widget.site, keyword.trim());
      if (!mounted) return;
      setState(() {
        _vods = vods;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      });
    }
  }

  /// 影片网格：手机三列，宽屏保持多列。标题三行小字号
  /// 尽量展示剧名。骨架屏与真实网格共用同一 delegate 不跳版。
  /// 列数在 build 里算一次传入，itemBuilder 不重复算（任务8）。
  SliverGridDelegate _gridDelegate(int columns) =>
      SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        // 封面约 2:3 + 标题三行 + 备注一行预留，行高据此定。
        childAspectRatio: 0.50,
        crossAxisSpacing: 8,
        mainAxisSpacing: 12,
      );

  /// 加载骨架屏：与真实网格同布局占位，内容到达不跳版，
  /// 体感比转圈快（用户能预判版式、封面逐个填充）。
  Widget _skeletonGrid(SliverGridDelegate delegate) {
    final base = Theme.of(context).colorScheme.surfaceContainerHighest;
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: delegate,
      itemCount: 9,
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
          Container(height: 11, width: 100, color: base),
          const SizedBox(height: 5),
          Container(height: 11, width: 88, color: base),
          const SizedBox(height: 5),
          Container(height: 11, width: 64, color: base),
          const SizedBox(height: 5),
          Container(height: 10, width: 48, color: base),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.site.type == 13) {
      return HtmlPage(title: widget.site.name, url: widget.site.api);
    }
    // iDuanju 媒体插件（音乐/漫画/小说/听书）混在点播订阅里
    // 点开：转对应媒体页用同一插件，不按视频 home 误报失败。
    if (widget.site.type == 7) {
      final kind = switch ((widget.site.ext ?? '').trim().toLowerCase()) {
        'music' => MediaKind.music,
        'comic' => MediaKind.comic,
        'novel' => MediaKind.novel,
        'audiobook' => MediaKind.audiobook,
        _ => null,
      };
      if (kind != null) {
        return MediaHomePage(
          kind: kind,
          audiobook: kind == MediaKind.audiobook,
          initialPlugin: MediaPlugin(
            name: widget.site.name,
            manifestUrl: widget.site.api,
            type: kind.typeName,
            version: widget.site.version,
          ),
        );
      }
    }
    // 网格参数 build 里算一次：列数、delegate、封面解码宽度
    // （按格子显示宽 × 像素比，封面不整张原图进内存）。
    final columns = isWide(context) ? posterColumns(context) : 3;
    final gridDelegate = _gridDelegate(columns);
    final media = MediaQuery.of(context);
    final tileWidth =
        (media.size.width - 20 - 8 * (columns - 1)) / columns;
    final coverCacheWidth =
        (tileWidth * media.devicePixelRatio * 1.25).ceil().clamp(360, 720);
    final remarkColor = Theme.of(context).colorScheme.onSurfaceVariant;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.site.name),
        actions: [
          if (_isPlatform)
            TextButton.icon(
              onPressed: _openConfig,
              icon: Icon(
                  _hasCookie ? Icons.check_circle : Icons.login,
                  size: 20),
              label: Text(_hasCookie ? '已登录' : '登录'),
            )
          else
            IconButton(
              tooltip: '源配置',
              onPressed: _openConfig,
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
          if (_isPlatform && !_hasCookie)
            _platformBanner(),
          if (_cats.isNotEmpty)
            SizedBox(
              height: 48,
              // 液态胶囊分类：选中底滑动拉伸到目标分类。
              child: LiquidCapsuleGroup(
                itemCount: _cats.length + 1,
                selectedIndex: _currentCat == null
                    ? 0
                    : _cats.indexWhere((c) => c.id == _currentCat) + 1,
                scrollable: true,
                spacing: 8,
                padding: const EdgeInsets.symmetric(
                    horizontal: 12, vertical: 6),
                onTap: (i) =>
                    i == 0 ? _loadHome() : _loadCategory(_cats[i - 1]),
                itemBackgroundBuilder: (ctx, i) => DecoratedBox(
                    decoration:
                        glassChipDecoration(ctx, selected: false)),
                itemBuilder: (ctx, i, highlight) {
                  final cs = Theme.of(ctx).colorScheme;
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 8),
                    child: Text(i == 0 ? '最新' : _cats[i - 1].name,
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: highlight > 0.5
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: Color.lerp(cs.onSurface,
                                cs.onPrimaryContainer, highlight))),
                  );
                },
              ),
            ),
          Expanded(
            child: _loading
                ? Column(
                    children: [
                      if (_slowHint)
                        const Padding(
                          padding: EdgeInsets.fromLTRB(16, 10, 16, 0),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2),
                              ),
                              SizedBox(width: 8),
                              Text('源站响应较慢，继续等待加载…（最多 15 秒）'),
                            ],
                          ),
                        ),
                      Expanded(child: _skeletonGrid(gridDelegate)),
                    ],
                  )
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(_error!, textAlign: TextAlign.center),
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                onPressed: _retry,
                                icon: const Icon(Icons.refresh),
                                label: const Text('重试'),
                              ),
                              if (_error!.contains('已不存在') ||
                                  _error!.contains('重新导入')) ...[
                                const SizedBox(height: 16),
                                FilledButton.icon(
                                  onPressed: _reimportLocal,
                                  icon: const Icon(Icons.file_upload_outlined),
                                  label: const Text('重新导入文件'),
                                ),
                              ],
                            ],
                          ),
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
                              padding: const EdgeInsets.all(10),
                              gridDelegate: gridDelegate,
                              // 预建一屏左右，滚动回收不重建整格；
                              // 卡片自带 RepaintBoundary（任务8）。
                              cacheExtent: 600,
                              itemCount: _vods.length,
                              itemBuilder: (ctx, i) {
                                final vod = _vods[i];
                                return _VodCard(
                                  key: ValueKey('${vod.id}|${vod.name}'),
                                  vod: vod,
                                  coverCacheWidth: coverCacheWidth,
                                  remarkColor: remarkColor,
                                  onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => DetailPage(
                                          site: widget.site, vod: vod),
                                    ),
                                  ),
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


/// 海报卡片（抽离成独立 StatelessWidget + RepaintBoundary）：
/// 网格滚动时只重建进入视口的格子，封面按格子尺寸解码
/// （cacheWidth），不整张原图进内存（任务8 滑动不卡）。
class _VodCard extends StatelessWidget {
  final Vod vod;
  final int coverCacheWidth;
  final Color remarkColor;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  const _VodCard({
    super.key,
    required this.vod,
    required this.coverCacheWidth,
    required this.remarkColor,
    required this.onTap,
    required this.onLongPress,
  });

  static const _placeholder = ColoredBox(
    color: Colors.white10,
    child: SizedBox.expand(child: Icon(Icons.movie)),
  );

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: CoverImage(
                      url: vod.pic,
                      // 封面假地址/404 时从首集直链截帧
                      videoUrl: vod.coverVideoUrl,
                      headers: vod.picHeaders,
                      width: double.infinity,
                      fit: BoxFit.cover,
                      cacheWidth: coverCacheWidth,
                      // 高清升级：缩略图标记源后台换大图（720 下限），
                      // 原图先上屏不堵滚动，HD 落盘后直接命中。
                      placeholder: _placeholder,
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
            // 标题三行小字号：三列宽约 118dp，一行约 9 字、
            // 三行约 27 字，尽量展示完整剧名；预留三行高，
            // 同行封面等高不歪。
            SizedBox(
              height: 45,
              child: Text(vod.name,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 12,
                      height: 1.25,
                      fontWeight: FontWeight.w500)),
            ),
            const SizedBox(height: 2),
            SizedBox(
              height: 15,
              child: Text(vod.remarks,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 11, height: 1.3, color: remarkColor)),
            ),
          ],
        ),
      ),
    );
  }
}
