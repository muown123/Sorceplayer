import 'dart:async';
import 'dart:ui';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/emby_spider.dart';
import '../services/hls_proxy.dart';
import '../services/media_probe.dart';
import '../services/site_cache.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tmdb.dart';
import '../services/tvbox.dart';
import '../widgets/expandable_title.dart';
import '../widgets/responsive.dart';
import 'player_page.dart';

/// 详情页：简介 + 线路/选集，点击播放。
class DetailPage extends StatefulWidget {
  final Site site;
  final Vod vod;

  /// 已聚合好的各季（源把每季列单独作品时，选季切换带过来，
  /// 不再重复同站搜索）。空 = 本页自己后台聚合。
  final List<({int season, Vod vod})> seasonGroups;
  const DetailPage(
      {super.key,
      required this.site,
      required this.vod,
      this.seasonGroups = const []});

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  Vod? _detail;
  bool _loading = true;
  String? _error;
  bool _fav = false;
  bool _watch = false;

  /// TMDB 刮削结果（后台补全，不挡选集；失败保持 null 静默）。
  TmdbInfo? _tmdb;
  bool _tmdbStarted = false;
  bool _tmdbBusy = false;

  /// TMDB 相似推荐 / 预告片（匹配成功后后台拉，失败静默为空）。
  List<TmdbInfo> _similar = const [];
  List<TmdbVideo> _videos = const [];
  int _tmdbExtrasFor = 0;

  /// 观看状态：整部已看 / 看到第几集（本机 detail_watch_state，
  /// 键=收藏 key）；_historyHit 为播放器写的续播历史（按片名匹配）。
  int _watchedEp = 0;
  bool _watchedAll = false;
  WatchHistory? _historyHit;

  /// 媒体信息展开后才探测（Emby 查 MediaSources，普通源解析
  /// 第一集看 HLS variant/链接），不打开不花流量。
  // 截图式详情：当前线路 / 选集顺序 / 查找 / 简介展开 / 智能推荐排序
  int _lineIndex = 0;
  bool _epAscending = true;
  bool _smartLines = true;
  bool _overviewExpanded = false;
  String _epQuery = '';
  final _epSearch = TextEditingController();

  /// 多季聚合：源把每季列单独作品（标题带第X季）时，
  /// 同站搜同名各季聚到一起，选集上方出选季（含全部季）。
  List<({int season, Vod vod})> _seasonGroups = const [];
  bool _seasonLoadStarted = false;
  bool _allSeasonsView = false;

  bool _mediaLoading = false;
  List<({String title, List<(String, String)> rows})>? _mediaSections;
  String? _mediaNote;

  Favorite get _favorite => Favorite(
        site: widget.site,
        vodId: widget.vod.id,
        name: (_detail ?? widget.vod).name,
        pic: (_detail ?? widget.vod).pic,
        remarks: (_detail ?? widget.vod).remarks,
        addedAtMs: DateTime.now().millisecondsSinceEpoch,
      );

  @override
  void dispose() {
    _epSearch.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _seasonGroups = widget.seasonGroups;
    _load();
    Store.isFavorite(_favorite.key).then((v) {
      if (mounted) setState(() => _fav = v);
    });
    Store.isInWatchlist(_favorite.key).then((v) {
      if (mounted) setState(() => _watch = v);
    });
    _loadWatchState();
  }

  Future<void> _load() async {
    // 详情缓存先上屏：二次点开同一部直接出选集，
    // 新鲜期（30 分钟）内不发请求，过期后台刷新覆盖
    // （集数更新/线路变化自动跟上），失败保留旧详情。
    final hit = await SiteCache.peekDetail(widget.site, widget.vod.id);
    if (!mounted) return;
    if (hit != null) {
      setState(() {
        _detail = hit.vod;
        _loading = false;
      });
      _prefetchFirstEpisode();
      _loadSeasonGroups();
      _scrapeTmdb();
      if (SiteCache.isFresh(hit.at, SiteCache.detailFresh)) return;
    }
    try {
      final d = await SiteCache.fetchDetail(widget.site, widget.vod.id);
      if (!mounted) return;
      setState(() {
        _detail = d ?? _detail ?? widget.vod;
        _loading = false;
        if (d == null && _detail == null) _error = '详情加载失败';
      });
      _prefetchFirstEpisode();
      _loadSeasonGroups();
      _scrapeTmdb();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (_detail == null) _error = '详情加载失败：$e';
      });
      _scrapeTmdb();
    }
  }

  // ---------- 多季聚合（每季单独作品 -> 选季/全部季） ----------

  static int? _seasonOfName(String name) {
    var m = RegExp(r'第\s*([0-9]+|[一二三四五六七八九十]+)\s*季')
        .firstMatch(name);
    if (m != null) return _parseSeasonNum(m.group(1)!);
    m = RegExp(r'\bSeason\s*([0-9]{1,2})\b', caseSensitive: false)
        .firstMatch(name);
    if (m != null) return int.tryParse(m.group(1)!);
    // 标题尾部 S02（不带 E 集号才算季标记）
    m = RegExp(r'(?:^|[^A-Za-z0-9])S([0-9]{1,2})(?![0-9Ee])',
            caseSensitive: false)
        .firstMatch(name);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  static int? _parseSeasonNum(String s) {
    final n = int.tryParse(s);
    if (n != null) return n;
    const digits = {
      '零': 0, '一': 1, '二': 2, '三': 3, '四': 4,
      '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
    };
    var total = 0;
    var section = 0;
    for (final ch in s.split('')) {
      if (digits.containsKey(ch)) {
        section = digits[ch]!;
      } else if (ch == '十') {
        total += (section == 0 ? 1 : section) * 10;
        section = 0;
      } else {
        return null;
      }
    }
    final v = total + section;
    return v > 0 ? v : null;
  }

  /// 去季号后的剧名归一（同剧各季比对用）。
  static String _normBaseTitle(String name) => Tmdb.cleanTitle(name)
      .toLowerCase()
      .replaceAll(RegExp(r'[\s:：·\-—_.,，。!！?？《》<>\[\]()（）]+'), '');

  int? get _currentSeason =>
      _seasonOfName((_detail ?? widget.vod).name) ??
      _seasonOfName(widget.vod.name);

  /// 后台聚合各季：当前标题带季号才跑，同站搜去季号剧名，
  /// 只收同名（归一相等）且带季号的作品，逐季拉详情拿选集。
  /// 失败/只有一季就保持原样，不打扰当前选集。
  Future<void> _loadSeasonGroups() async {
    if (_seasonLoadStarted || _seasonGroups.length >= 2) return;
    final vod = _detail ?? widget.vod;
    final currentSeason = _seasonOfName(vod.name) ??
        _seasonOfName(widget.vod.name);
    if (currentSeason == null) return;
    _seasonLoadStarted = true;
    final base = Tmdb.cleanTitle(vod.name);
    if (base.isEmpty) return;
    final baseNorm = _normBaseTitle(vod.name);
    // 延迟聚合：py/js 源是串行队列，进详情立刻搜会占队列
    // 挡用户点播解析；等几秒，用户先点播则解析先入队。
    await Future<void>.delayed(const Duration(seconds: 4));
    if (!mounted) return;
    try {
      final spider = await spiderForAsync(widget.site);
      final results = spider != null
          ? await spider.search(base).timeout(const Duration(seconds: 12))
          : await TvBox.search(widget.site, base)
              .timeout(const Duration(seconds: 12));
      final bySeason = <int, Vod>{currentSeason: vod};
      for (final v in results) {
        if (v.id.isEmpty || v.name.isEmpty) continue;
        final season = _seasonOfName(v.name);
        if (season == null || bySeason.containsKey(season)) continue;
        if (_normBaseTitle(v.name) != baseNorm) continue;
        bySeason[season] = v;
      }
      if (bySeason.length < 2 || !mounted) {
        _seasonLoadStarted = false; // 新鲜详情到后可再试一次
        return;
      }
      // 逐季拉详情补选集（搜索结果通常没选集）；拉不到的季
      // 若搜索结果本身带选集就用它，否则该季不展示。
      final entries = bySeason.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final groups = await Future.wait([
        for (final e in entries.take(12))
          () async {
            if (e.key == currentSeason) {
              return (season: e.key, vod: e.value);
            }
            try {
              final d = await SiteCache.fetchDetail(widget.site, e.value.id);
              return (season: e.key, vod: d ?? e.value);
            } catch (_) {
              return (season: e.key, vod: e.value);
            }
          }(),
      ]);
      final usable = [
        for (final g in groups)
          if (g.vod.episodes.isNotEmpty) g
      ]..sort((a, b) => a.season.compareTo(b.season));
      if (!mounted || usable.length < 2) return;
      setState(() => _seasonGroups = usable);
    } catch (_) {
      // 聚合失败保持单季原样，不报错；新鲜详情到后可再试。
      _seasonLoadStarted = false;
    }
  }

  /// 某季展示/播放用的线路下标：优先与当前选的线路同名，
  /// 否则集数最多的线路（各季线路名通常一致）。
  int _seasonLineIndex(Vod seasonVod) {
    final lines = seasonVod.episodes;
    if (lines.isEmpty) return 0;
    final cur = (_detail ?? widget.vod).episodes;
    if (cur.isNotEmpty) {
      final curName =
          cur[_lineIndex.clamp(0, cur.length - 1)].$1;
      final same = lines.indexWhere((l) => l.$1 == curName);
      if (same >= 0) return same;
    }
    var best = 0;
    for (var i = 1; i < lines.length; i++) {
      if (lines[i].$2.length > lines[best].$2.length) best = i;
    }
    return best;
  }

  int _seasonEpCount(Vod seasonVod) {
    final lines = seasonVod.episodes;
    if (lines.isEmpty) return 0;
    return lines[_seasonLineIndex(seasonVod)].$2.length;
  }

  int get _allSeasonsEpCount => _seasonGroups.fold(
      0, (sum, g) => sum + _seasonEpCount(g.vod));

  /// 详情出来后后台刮 TMDB 补评分/演员/剧照，不挡选集；
  /// 无 key/未启用/无匹配/失败一律静默，页面照常。
  void _scrapeTmdb() {
    if (_tmdbStarted) return;
    _tmdbStarted = true;
    final vod = _detail ?? widget.vod;
    Tmdb.scrape(vod.name, year: vod.year).then((info) {
      if (!mounted || info == null) return;
      setState(() => _tmdb = info);
      _loadTmdbExtras(info);
    }).catchError((_) {});
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  /// AppBar TMDB 按钮：无 key 提示去设置填；有 key 弹候选
  /// 列表手动选（已匹配时即重新匹配），选中刷新并更新缓存。
  Future<void> _openTmdbMatch() async {
    if (_tmdbBusy) return;
    final settings = await TmdbSettings.load();
    if (!mounted) return;
    if (!settings.enabled) {
      _toast('TMDB 刮削未启用，请在设置中开启');
      return;
    }
    if (settings.apiKey.trim().isEmpty) {
      _toast('请先在设置中填写 TMDB API Key');
      return;
    }
    final vod = _detail ?? widget.vod;
    final picked = await showModalBottomSheet<TmdbInfo>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(sheetCtx).size.height * 0.75,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Text(
                  _tmdb == null
                      ? 'TMDB 匹配：${vod.name}'
                      : 'TMDB 重新匹配（当前：${_tmdb!.title}）',
                  style: Theme.of(sheetCtx).textTheme.titleMedium,
                ),
              ),
              Expanded(
                child: FutureBuilder<List<TmdbInfo>>(
                  future: Tmdb.searchCandidates(vod.name, year: vod.year),
                  builder: (ctx, snap) {
                    if (snap.connectionState != ConnectionState.done) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    final list = snap.data ?? const <TmdbInfo>[];
                    if (list.isEmpty) {
                      return const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text('未找到候选：可能标题对不上或网络不通，'
                              '可检查设置里的接口地址后重试'),
                        ),
                      );
                    }
                    return ListView.builder(
                      itemCount: list.length,
                      itemBuilder: (ctx, i) {
                        final c = list[i];
                        final meta = [
                          if (c.year.isNotEmpty) c.year,
                          c.mediaType == 'tv' ? '剧集' : '电影',
                          if (c.rating > 0)
                            '★ ${c.rating.toStringAsFixed(1)}',
                        ].join(' · ');
                        return ListTile(
                          leading: c.posterUrl.isEmpty
                              ? const SizedBox(
                                  width: 40,
                                  height: 56,
                                  child: Icon(Icons.movie_outlined))
                              : ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: CoverImage(
                                    url: c.posterUrl,
                                    width: 40,
                                    height: 56,
                                    fit: BoxFit.cover,
                                    cacheWidth: 120,
                                    placeholder: const SizedBox(
                                        width: 40,
                                        height: 56,
                                        child: Icon(Icons.movie_outlined)),
                                  ),
                                ),
                          title: Text(c.title,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            [
                              meta,
                              if (c.overview.isNotEmpty) c.overview,
                            ].join('\n'),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          isThreeLine: c.overview.isNotEmpty,
                          onTap: () => Navigator.pop(sheetCtx, c),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _tmdbBusy = true);
    // 拉详情补全演员/剧照；详情失败就用候选简版，不白选。
    final full = await Tmdb.detailById(picked.id, picked.mediaType);
    final info = full ?? picked;
    await Tmdb.cacheResult(vod.name, year: vod.year, info: info);
    if (!mounted) return;
    setState(() {
      _tmdb = info;
      _tmdbBusy = false;
    });
    _loadTmdbExtras(info);
    _toast('已匹配 TMDB：${info.title}');
  }

  bool _isDirect(String url) =>
      url.contains('.m3u8') || url.contains('.mp4') || url.contains('.flv');

  // 预解析缓存：详情页打开即后台解析第一集并预热 HLS 清单
  // （HlsProxy.prepare 结果有 2 分钟缓存），用户点播放时
  // 解析+清单探测已完成，起播只剩播放器初始化。
  // 签名播放链接一般小时级有效，缓存 10 分钟内复用安全；
  // 解析失败不缓存，点播时走原路径重试并提示。
  final _resolveCache =
      <String, ({String url, Map<String, String> headers, DateTime at})>{};

  /// 解析在途去重：预解析还没回来用户就点播放时共用同一
  /// Future，不再排队重跑一遍插件/py 解析（JS 串行队列里
  /// 第二遍要等第一遍跑完，等于解析时间翻倍）。
  final _resolveInFlight =
      <String, Future<({String url, Map<String, String> headers})?>>{};

  void _prefetchFirstEpisode() {
    final vod = _detail ?? widget.vod;
    final lines = vod.episodes;
    if (lines.isEmpty) return;
    // 预解析「继续播放」将点的那一集（历史/追剧进度），
    // 不是永远第一集：续播用户点播放不用再等一轮解析。
    final (li, ei) = _continueTarget(vod);
    if (li >= lines.length || lines[li].$2.isEmpty) return;
    final (line, eps) = lines[li];
    final (epName, rawUrl) = eps[ei.clamp(0, eps.length - 1)];
    _resolve(line, epName, rawUrl, quiet: true).then((r) {
      if (r != null) {
        // 预热清单去广告探测；无广告仍直连，不改变播放路径。
        HlsProxy.prepare(r.url, r.headers);
      }
    }).catchError((_) {});
  }

  /// 解析一集的播放地址（爬虫源先经 spider.play，直链直接用）。
  /// 失败返回 null 并 toast 原因（quiet 预取时静默）；
  /// throwError 时抛异常给播放页（页内提示+自动换线）。
  Future<({String url, Map<String, String> headers})?> _resolve(
      String line, String epName, String url,
      {bool quiet = false, bool throwError = false}) async {
    final cacheKey = '$line|$epName|$url';
    final hit = _resolveCache[cacheKey];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 10)) {
      return (url: hit.url, headers: hit.headers);
    }
    final flying = _resolveInFlight[cacheKey];
    if (flying != null) {
      // 共用在途解析；预取是 quiet 不抛，点播 throwError 时
      // 结果为空要抛给播放页换线，不能静默返回 null 干等。
      final r = await flying;
      if (r == null && throwError) {
        throw Exception('播放页无直链（源可能失效）');
      }
      return r;
    }
    final future = _resolveInner(line, epName, url,
        quiet: quiet, throwError: throwError, cacheKey: cacheKey);
    _resolveInFlight[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_resolveInFlight[cacheKey], future)) {
        _resolveInFlight.remove(cacheKey);
      }
    }
  }

  Future<({String url, Map<String, String> headers})?> _resolveInner(
      String line, String epName, String url,
      {bool quiet = false,
      bool throwError = false,
      required String cacheKey}) async {
    var headers = <String, String>{};
    final spider = await spiderForAsync(widget.site);
    // 本地 .db 源（type=12）直链也要经 spider.play：库里静态
    // 地址需规范化/http↔https 探测/带 UA 头，绕过会播出
    // Could not connect（瑟瑟.db 加载出列表但播不了即此）
    if (spider != null && (!_isDirect(url) || widget.site.type == 12)) {
      try {
        final r = await spider.play(line, url);
        url = r.url;
        headers = r.headers;
        if (r.parse && !_isDirect(url)) {
          if (throwError) throw Exception('该地址需要网页嗅探，嗅探功能尚未支持');
          if (!quiet && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('该地址需要网页嗅探，嗅探功能尚未支持')),
            );
          }
          return null;
        }
      } catch (e) {
        if (throwError) rethrow;
        if (!quiet && mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('获取播放地址失败：$e')));
        }
        return null;
      }
    }
    if (spider == null && !_isDirect(url)) {
      if (throwError) throw Exception('该地址需要网页嗅探，嗅探功能尚未支持');
      if (!quiet && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('该地址需要网页嗅探，嗅探功能尚未支持')),
        );
      }
      return null;
    }
    if (!url.startsWith('http')) {
      if (throwError) throw Exception('播放页无直链（源可能失效）');
      return null;
    }
    _resolveCache[cacheKey] =
        (url: url, headers: headers, at: DateTime.now());
    return (url: url, headers: headers);
  }

  /// TMDB 匹配成功后拉相似推荐+预告片；换了匹配对象时
  /// 旧结果作废（按 id 校验），失败保持空、区块不显示。
  void _loadTmdbExtras(TmdbInfo info) {
    if (_tmdbExtrasFor == info.id) return;
    _tmdbExtrasFor = info.id;
    setState(() {
      _similar = const [];
      _videos = const [];
    });
    Tmdb.similar(info.id, info.mediaType).then((list) {
      if (mounted && _tmdbExtrasFor == info.id) {
        setState(() => _similar = list);
      }
    }).catchError((_) {});
    Tmdb.videos(info.id, info.mediaType).then((list) {
      if (mounted && _tmdbExtrasFor == info.id) {
        setState(() => _videos = list);
      }
    }).catchError((_) {});
  }

  // ---------- 观看状态：已观看 / 追剧进度 / 清除进度 ----------

  static const _watchStateKey = 'detail_watch_state';

  Future<void> _loadWatchState() async {
    try {
      final list = await Store.loadJsonList(_watchStateKey);
      for (final e in list) {
        if ('${e['key'] ?? ''}' == _favorite.key) {
          if (!mounted) return;
          setState(() {
            _watchedEp = (e['ep'] as num?)?.toInt() ?? 0;
            _watchedAll = e['all'] == true;
          });
          break;
        }
      }
      // 播放器历史按片名匹配（历史里没有站点快照，只有标题+集名+url）
      final hist = await Store.loadHistory();
      for (final h in hist) {
        if (h.title == widget.vod.name) {
          if (mounted) setState(() => _historyHit = h);
          break;
        }
      }
      // 历史/进度到位后预解析续播集（详情先到时预的是第一集）
      if (mounted && _detail != null) _prefetchFirstEpisode();
    } catch (_) {}
  }

  Future<void> _saveWatchState(int ep, bool all) async {
    setState(() {
      _watchedEp = ep;
      _watchedAll = all;
    });
    try {
      final list = await Store.loadJsonList(_watchStateKey)
        ..removeWhere((e) => '${e['key'] ?? ''}' == _favorite.key);
      if (ep > 0 || all) {
        list.insert(0, {
          'key': _favorite.key,
          'name': widget.vod.name,
          'ep': ep,
          'all': all,
          'at': DateTime.now().millisecondsSinceEpoch,
        });
      }
      await Store.saveJsonList(_watchStateKey, list.take(500).toList());
    } catch (_) {}
  }

  int get _maxEpisodes => (_detail ?? widget.vod)
      .episodes
      .fold(0, (m, line) => math.max(m, line.$2.length));

  Future<void> _markWatchedAll() async {
    await _saveWatchState(_maxEpisodes, true);
    _toast('已标记整部已观看');
  }

  /// 追剧进度编辑：拖到看到第几集（0=没看，拉满=整部看完）。
  Future<void> _editWatchedEp() async {
    final maxEp = _maxEpisodes;
    if (maxEp <= 0) {
      _toast('暂无选集，无法设置看到第几集');
      return;
    }
    var value = (_watchedAll ? maxEp : _watchedEp).clamp(0, maxEp).toDouble();
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('追剧进度'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(value <= 0
                  ? '还没开始看'
                  : value >= maxEp
                      ? '已看完全部 $maxEp 集'
                      : '看到第 ${value.round()} 集 / 共 $maxEp 集'),
              Slider(
                value: value,
                min: 0,
                max: maxEp.toDouble(),
                divisions: maxEp <= 200 ? maxEp : null,
                onChanged: (v) => setLocal(() => value = v),
              ),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, value.round()),
                child: const Text('保存')),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _saveWatchState(picked, picked >= maxEp);
    _toast(picked <= 0
        ? '已清除追剧进度'
        : picked >= maxEp
            ? '已标记整部已观看'
            : '已设为看到第 $picked 集');
  }

  /// 清除进度：本页观看状态 + 同名播放历史（续播位置）一并清。
  /// 追剧新集基线（follow counts）不动，免得误报新集。
  Future<void> _clearProgress() async {
    await _saveWatchState(0, false);
    try {
      final hist = await Store.loadHistory();
      for (final h in hist) {
        if (h.title == widget.vod.name) await Store.removeHistory(h.url);
      }
    } catch (_) {}
    if (mounted) setState(() => _historyHit = null);
    _toast('已清除观看进度');
  }

  String get _watchStateLabel {
    if (_watchedAll) return '已看完';
    if (_watchedEp > 0) {
      return _maxEpisodes > 0
          ? '看到第 $_watchedEp 集 / 共 $_maxEpisodes 集'
          : '看到第 $_watchedEp 集';
    }
    final h = _historyHit;
    if (h != null && h.positionSec > 0) {
      final pct = h.durationSec > 0
          ? ' ${(h.progress * 100).round()}%'
          : '';
      return '上次看到 ${h.episode.isEmpty ? '' : '${h.episode} '}$pct'.trim();
    }
    return '未观看';
  }

  // ---------- 其他来源：跨源同名搜索 ----------

  /// 打开跨源搜索面板。excludeCurrent=true 找同片其他来源
  /// （排除当前站）；相似推荐点击时传 false、keyword=推荐片名。
  void _openCrossSearch(String keyword, {required bool excludeCurrent}) {
    final pageContext = context;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => _CrossSourceSheet(
        keyword: keyword,
        year: excludeCurrent ? (_detail ?? widget.vod).year : null,
        excludeSiteId:
            excludeCurrent ? '${widget.site.key}|${widget.site.api}' : null,
        excludeVodKey: excludeCurrent ? _favorite.key : null,
        onPick: (site, vod) {
          Navigator.pop(sheetCtx);
          Navigator.push(
            pageContext,
            MaterialPageRoute(
                builder: (_) => DetailPage(site: site, vod: vod)),
          );
        },
      ),
    );
  }

  // ---------- 媒体信息 ----------

  static String _fmtBytes(int bytes) {
    if (bytes <= 0) return '';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = bytes.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[i]}';
  }

  static String _fmtBitrate(int bps) {
    if (bps <= 0) return '';
    if (bps >= 1000000) return '${(bps / 1000000).toStringAsFixed(1)} Mbps';
    return '${(bps / 1000).round()} kbps';
  }

  static String _fmtRuntime(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final s = sec % 60;
    return h > 0 ? '$h 小时 $m 分' : (m > 0 ? '$m 分 $s 秒' : '$s 秒');
  }

  /// 展开「媒体信息」时才探测：Emby 查 MediaSources 全量；
  /// 普通源解析第一集，HLS 看 master variant，文件直链看
  /// 响应头大小/类型，链接里的 1080p/H265 等标注作推断显示。
  /// 拿不到的字段直接不显示，不编造。
  Future<void> _loadMediaInfo() async {
    if (_mediaLoading || _mediaSections != null) return;
    setState(() => _mediaLoading = true);
    final vod = _detail ?? widget.vod;
    try {
      if (widget.site.type == 9) {
        final spider = await spiderForAsync(widget.site);
        final epId = vod.episodes.isNotEmpty &&
                vod.episodes.first.$2.isNotEmpty
            ? vod.episodes.first.$2.first.$2
            : vod.id;
        final infos = spider is EmbySpider
            ? await spider.mediaInfo(epId)
            : const <EmbyMediaInfo>[];
        if (!mounted) return;
        setState(() {
          _mediaLoading = false;
          _mediaSections = [
            for (var i = 0; i < infos.length; i++)
              _embySection(infos[i], i, infos.length),
          ];
          _mediaNote = null;
        });
        return;
      }
      final section = await _probeGenericMedia(vod);
      if (!mounted) return;
      setState(() {
        _mediaLoading = false;
        _mediaSections = [section.$1];
        _mediaNote = section.$2;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _mediaLoading = false;
        _mediaSections = const [];
        _mediaNote = null;
      });
    }
  }

  ({String title, List<(String, String)> rows}) _embySection(
      EmbyMediaInfo info, int index, int total) {
    final rows = <(String, String)>[];
    void add(String k, String v) {
      if (v.trim().isNotEmpty) rows.add((k, v.trim()));
    }

    final videos = info.streams.where((s) => s.type == 'Video').toList();
    final audios = info.streams.where((s) => s.type == 'Audio').toList();
    final subs = info.streams.where((s) => s.type == 'Subtitle').toList();
    final v = videos.isEmpty ? null : videos.first;
    if (v != null && v.width > 0 && v.height > 0) {
      add('分辨率', '${v.width} × ${v.height}');
    }
    if (v != null) {
      add(
          '视频编码',
          [
            v.codec.toUpperCase(),
            if (v.profile.isNotEmpty) v.profile,
          ].join(' '));
    }
    add('总码率', _fmtBitrate(info.bitrate));
    if (v != null && v.bitrate > 0) {
      add('视频码率', _fmtBitrate(v.bitrate));
    }
    if (v != null && v.frameRate >= 1 && v.frameRate <= 240) {
      add('帧率',
          '${v.frameRate.toStringAsFixed(v.frameRate % 1 == 0 ? 0 : 3)} fps');
    }
    if (v != null && v.bitDepth > 0) add('位深', '${v.bitDepth} bit');
    if (v != null) {
      add(
          '色彩',
          [
            if (v.rangeLabel.isNotEmpty) v.rangeLabel,
            if (v.colorSpace.isNotEmpty) v.colorSpace,
            if (v.colorTransfer.isNotEmpty) v.colorTransfer,
          ].join(' / '));
    }
    for (final a in audios) {
      add(
          '音频${a.isDefault ? '（默认）' : ''}',
          [
            if (a.codec.isNotEmpty) a.codec.toUpperCase(),
            if (a.channelLayout.isNotEmpty)
              a.channelLayout
            else if (a.channels > 0)
              '${a.channels} 声道',
            if (a.bitrate > 0) _fmtBitrate(a.bitrate),
            if (a.sampleRate > 0) '${a.sampleRate} Hz',
            if (a.language.isNotEmpty) a.language,
          ].join(' · '));
    }
    for (final sub in subs) {
      add(
          '字幕${sub.isDefault ? '（默认）' : ''}',
          [
            if (sub.codec.isNotEmpty) sub.codec,
            if (sub.language.isNotEmpty) sub.language,
            if (sub.displayTitle.isNotEmpty) sub.displayTitle,
          ].join(' · '));
    }
    add('时长', _fmtRuntime(info.runtimeSec));
    add('文件大小', _fmtBytes(info.sizeBytes));
    add('容器', info.container.toUpperCase());
    add('路径', info.path);
    return (
      title: total > 1
          ? '版本 ${index + 1}${info.name.isNotEmpty ? '：${info.name}' : ''}'
          : (info.name.isNotEmpty ? info.name : '媒体文件'),
      rows: rows,
    );
  }

  /// 普通源探测：解析第一集地址，HLS 看 variant 并深探首分片
  /// （TS/fMP4），mp4/mov 解析 moov box，其余直链看响应头。
  /// 拿不到的字段不显示。
  Future<(({String title, List<(String, String)> rows}), String?)>
      _probeGenericMedia(Vod vod) async {
    final rows = <(String, String)>[];
    void add(String k, String v) {
      if (v.trim().isNotEmpty) rows.add((k, v.trim()));
    }

    if (vod.episodes.isEmpty || vod.episodes.first.$2.isEmpty) {
      return ((title: '媒体信息', rows: rows), null);
    }
    final (line, eps) = vod.episodes.first;
    final (epName, rawUrl) = eps.first;
    final r = await _resolve(line, epName, rawUrl, quiet: true);
    if (r == null) {
      return ((title: '第一集 · $line', rows: rows), null);
    }
    final url = r.url;
    final uri = Uri.tryParse(url);
    final displayPath =
        uri == null ? '' : '${uri.scheme}://${uri.host}${uri.path}';
    final lower = url.toLowerCase();
    final inferred = <String>[];
    final resToken =
        RegExp(r'(2160|1440|1080|720|480|360)p').firstMatch(lower);
    if (resToken != null) inferred.add('${resToken.group(1)}p');
    if (lower.contains('4k') || lower.contains('uhd')) inferred.add('4K');
    if (RegExp(r'hevc|h\.?265|x265').hasMatch(lower)) inferred.add('HEVC');
    if (RegExp(r'avc|h\.?264|x264').hasMatch(lower)) inferred.add('H.264');
    if (lower.contains('hdr')) inferred.add('HDR');
    if (lower.contains('dolby') || lower.contains('dovi')) {
      inferred.add('杜比视界');
    }

    void addProbe(MediaProbe probe, {bool skipResolution = false}) {
      if (!skipResolution && probe.width > 0 && probe.height > 0) {
        add('分辨率', '${probe.width} × ${probe.height}');
      }
      add(
          '编码',
          [
            if (probe.videoCodec.isNotEmpty) probe.videoCodec,
            if (probe.profile.isNotEmpty) probe.profile,
          ].join(' '));
      add('码率', _fmtBitrate(probe.bitrateBps));
      if (probe.frameRate >= 1 && probe.frameRate <= 240) {
        add('帧率',
            '${probe.frameRate.toStringAsFixed(probe.frameRate % 1 == 0 ? 0 : 3)} fps');
      }
      if (probe.bitDepth > 0) add('位深', '${probe.bitDepth} bit');
      if (probe.isDolbyVision) add('动态范围', probe.dvLabel);
      add('色彩', probe.range);
      add(
          '音频',
          [
            if (probe.audioCodec.isNotEmpty) probe.audioCodec,
            if (probe.channels > 0) '${probe.channels} 声道',
            if (probe.sampleRate > 0) '${probe.sampleRate} Hz',
          ].join(' · '));
      add('时长', _fmtRuntime(probe.durationSec));
      add('文件大小', _fmtBytes(probe.sizeBytes));
    }

    if (lower.contains('.m3u8')) {
      add('容器', 'HLS（m3u8）');
      try {
        final text = await _fetchTextCapped(url, r.headers);
        final variants = _parseHlsVariants(text);
        MediaProbe? probe;
        try {
          probe = await MediaProbeService.probeHls(url, text, r.headers);
        } catch (_) {}
        if (variants.isNotEmpty) {
          variants.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
          for (var i = 0; i < variants.length; i++) {
            final v = variants[i];
            add(
                variants.length > 1 ? '档位 ${i + 1}' : '分辨率',
                [
                  if (v.resolution.isNotEmpty)
                    v.resolution
                  else if (i == 0 &&
                      probe != null &&
                      probe.width > 0 &&
                      probe.height > 0)
                    '${probe.width} × ${probe.height}',
                  if (v.bandwidth > 0)
                    _fmtBitrate(v.bandwidth)
                  else if (i == 0 && probe != null)
                    _fmtBitrate(probe.bitrateBps),
                  if (v.codecs.isNotEmpty)
                    v.codecs
                  else if (i == 0 && probe != null)
                    [
                      if (probe.videoCodec.isNotEmpty) probe.videoCodec,
                      if (probe.audioCodec.isNotEmpty) probe.audioCodec,
                    ].join(' + '),
                  if (v.frameRate >= 1 && v.frameRate <= 240)
                    '${v.frameRate.toStringAsFixed(v.frameRate % 1 == 0 ? 0 : 3)} fps'
                  else if (i == 0 &&
                      probe != null &&
                      probe.frameRate >= 1 &&
                      probe.frameRate <= 240)
                    '${probe.frameRate.toStringAsFixed(probe.frameRate % 1 == 0 ? 0 : 3)} fps',
                  if (v.videoRange.isNotEmpty) v.videoRange,
                ].where((e) => e.isNotEmpty).join(' · '));
          }
          final audio = _parseHlsAudio(text);
          if (audio.isNotEmpty) {
            add('声道', audio);
          } else if (probe != null) {
            add(
                '音频',
                [
                  if (probe.audioCodec.isNotEmpty) probe.audioCodec,
                  if (probe.channels > 0) '${probe.channels} 声道',
                  if (probe.sampleRate > 0) '${probe.sampleRate} Hz',
                ].join(' · '));
          }
          if (probe != null) {
            if (probe.bitDepth > 0) add('位深', '${probe.bitDepth} bit');
            if (probe.isDolbyVision) add('动态范围', probe.dvLabel);
            add('色彩', probe.range);
            add('时长', _fmtRuntime(probe.durationSec));
          }
        } else if (probe != null) {
          addProbe(probe);
        }
      } catch (_) {}
    } else {
      final ext = uri != null && uri.path.contains('.')
          ? uri.path.split('.').last.toUpperCase()
          : '';
      add('容器', ext);
      if (ext == 'MP4' || ext == 'MOV' || ext == 'M4V') {
        try {
          addProbe(await MediaProbeService.probeMp4(url, r.headers));
        } catch (_) {}
      }
      if (!rows.any((e) => e.$1 == '文件大小')) {
        final client = http.Client();
        try {
          final req = http.Request('GET', Uri.parse(url))
            ..headers.addAll({...r.headers, 'Range': 'bytes=0-0'});
          final resp =
              await client.send(req).timeout(const Duration(seconds: 10));
          final range = resp.headers['content-range'] ?? '';
          final total = RegExp(r'/(\d+)\s*$').firstMatch(range);
          final len = total != null
              ? int.tryParse(total.group(1)!) ?? 0
              : (resp.statusCode == 200
                  ? int.tryParse(resp.headers['content-length'] ?? '') ?? 0
                  : 0);
          add('文件大小', _fmtBytes(len));
          final ctype = resp.headers['content-type'] ?? '';
          if (ctype.isNotEmpty) add('类型', ctype.split(';').first);
          await resp.stream.listen((_) {}).cancel();
        } catch (_) {
        } finally {
          client.close();
        }
      }
    }
    if (inferred.isNotEmpty &&
        !rows.any((e) => e.$1.contains('分辨率') || e.$1 == '编码')) {
      add('链接标注', inferred.join(' · '));
    }
    add('路径', displayPath);
    return ((title: '第一集 · $line', rows: rows), null);
  }

  /// 读文本并截断（HLS 清单一般几 KB，上限 512KB 防异常大响应）。
  Future<String> _fetchTextCapped(
      String url, Map<String, String> headers) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(headers);
      final resp =
          await client.send(req).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      final bytes = <int>[];
      await for (final chunk in resp.stream.timeout(
          const Duration(seconds: 10))) {
        bytes.addAll(chunk);
        if (bytes.length > 512 * 1024) break;
      }
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  List<
      ({
        int bandwidth,
        String resolution,
        String codecs,
        double frameRate,
        String videoRange
      })> _parseHlsVariants(String text) {
    String attr(String line, String name) {
      // 前缀 (^|,) 防 AVERAGE-BANDWIDTH 被 BANDWIDTH 误匹配
      final m =
          RegExp('(?:^|,)$name=("[^"]*"|[^,]*)').firstMatch(line);
      return (m?.group(1) ?? '').replaceAll('"', '').trim();
    }

    String codecName(String codecs) {
      final names = <String>[];
      for (final c in codecs.split(',')) {
        final t = c.trim().toLowerCase();
        if (t.startsWith('avc1') || t.startsWith('avc3')) {
          names.add('H.264');
        } else if (t.startsWith('dvh1') || t.startsWith('dvhe')) {
          names.add('杜比视界');
        } else if (t.startsWith('hvc1') || t.startsWith('hev1')) {
          names.add('HEVC');
        } else if (t.startsWith('av01')) {
          names.add('AV1');
        } else if (t.startsWith('vp09')) {
          names.add('VP9');
        } else if (t.startsWith('mp4a')) {
          names.add('AAC');
        } else if (t.startsWith('ac-3')) {
          names.add('AC-3');
        } else if (t.startsWith('ec-3')) {
          names.add('E-AC-3');
        } else if (t.isNotEmpty) {
          names.add(c.trim());
        }
      }
      return names.toSet().join(' + ');
    }

    final out = <({
      int bandwidth,
      String resolution,
      String codecs,
      double frameRate,
      String videoRange
    })>[];
    for (final line in text.split('\n')) {
      final l = line.trim();
      if (!l.startsWith('#EXT-X-STREAM-INF:')) continue;
      final res = attr(l, 'RESOLUTION');
      out.add((
        bandwidth: int.tryParse(attr(l, 'BANDWIDTH')) ?? 0,
        resolution: res.replaceAll('x', ' × '),
        codecs: codecName(attr(l, 'CODECS')),
        frameRate: double.tryParse(attr(l, 'FRAME-RATE')) ?? 0,
        videoRange: attr(l, 'VIDEO-RANGE'),
      ));
    }
    return out;
  }

  String _parseHlsAudio(String text) {
    final parts = <String>[];
    for (final line in text.split('\n')) {
      final l = line.trim();
      if (!l.startsWith('#EXT-X-MEDIA:') || !l.contains('TYPE=AUDIO')) {
        continue;
      }
      final ch = RegExp(r'CHANNELS="([^"]*)"').firstMatch(l)?.group(1);
      final lang = RegExp(r'LANGUAGE="([^"]*)"').firstMatch(l)?.group(1);
      final name = RegExp(r'NAME="([^"]*)"').firstMatch(l)?.group(1);
      parts.add([
        if (name != null && name.isNotEmpty) name,
        if (ch != null && ch.isNotEmpty) '$ch 声道',
        if (lang != null && lang.isNotEmpty) lang,
      ].join(' '));
    }
    return parts.where((s) => s.isNotEmpty).toSet().join('；');
  }

  /// 预告片外跳 YouTube（低成本方案；打不开给链接复制兜底）。
  Future<void> _openTrailer(TmdbVideo video) async {
    var ok = false;
    try {
      ok = await launchUrl(Uri.parse(video.watchUrl),
          mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('打开预告片失败'),
          content: SelectableText(
              '请复制链接到浏览器打开（YouTube 可能需要代理）：\n${video.watchUrl}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('知道了')),
          ],
        ),
      );
    }
  }

  /// 点播放/选集立刻进播放页：解析在播放页内进行（转圈+
  /// 「正在解析」提示，12 秒超时自动试下一线路），不在
  /// 详情页等解析完才跳转/提示失败。
  void _play(int lineIdx, int epIdx, {Vod? seasonVod}) {
    final lines = (seasonVod ?? _detail ?? widget.vod).episodes;
    if (lineIdx < 0 || lineIdx >= lines.length) return;
    final eps = lines[lineIdx].$2;
    if (epIdx < 0 || epIdx >= eps.length) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          // 跨季播放标题带该季季号，弹幕/历史按季走不串季
          title: seasonVod?.name ?? widget.vod.name,
          episode: eps[epIdx].$1,
          url: '',
          pic: seasonVod?.pic.isNotEmpty == true
              ? seasonVod!.pic
              : widget.vod.pic,
          sourceName: widget.site.name,
          // 播放上下文：选集抽屉/下一集/切线路靠它
          lines: lines,
          lineIndex: lineIdx,
          episodeIndex: epIdx,
          resolver: (line, epName, rawUrl) =>
              _resolve(line, epName, rawUrl, quiet: true, throwError: true),
          resolveOnOpen: true,
        ),
      ),
    );
  }

  /// 线路智能推荐评分：4K/蓝光/原画/推荐靠前，备用/低清靠后，
  /// 集数多的略加分（更新全）。只排序展示，不改原始线路下标。
  int _lineScore(String name, int epCount) {
    var score = epCount;
    final n = name.toLowerCase();
    if (n.contains('4k')) score += 400;
    if (n.contains('蓝光') || n.contains('bluray')) score += 300;
    if (n.contains('原画') || n.contains('uhd')) score += 250;
    if (n.contains('推荐')) score += 200;
    if (n.contains('高清') || n.contains('hd')) score += 100;
    if (n.contains('备用') || n.contains('低清') || n.contains('标清')) {
      score -= 300;
    }
    return score;
  }

  List<int> _orderedLineIndexes(Vod vod) {
    final idx = [for (var i = 0; i < vod.episodes.length; i++) i];
    if (_smartLines) {
      idx.sort((a, b) => _lineScore(
              vod.episodes[b].$1, vod.episodes[b].$2.length)
          .compareTo(
              _lineScore(vod.episodes[a].$1, vod.episodes[a].$2.length)));
    }
    return idx;
  }

  static String _fmtPos(int sec) {
    if (sec <= 0) return '';
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final r = sec % 60;
    final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
    return '${h > 0 ? '$h:' : ''}$mm:${r.toString().padLeft(2, '0')}';
  }

  /// 继续播放按钮文案：带上次进度，总时长已知时一并显示，
  /// 如「继续播放 12:34 / 共 45:00」；时长未知只显示进度。
  static String _continueLabel(int posSec, int durationSec) {
    if (posSec <= 0) return '播放';
    final pos = _fmtPos(posSec);
    return durationSec > posSec
        ? '继续播放 $pos / 共 ${_fmtPos(durationSec)}'
        : '继续播放 $pos';
  }

  /// 继续播放目标：历史集名匹配优先，其次追剧进度，其次第一集。
  (int, int) _continueTarget(Vod vod) {
    if (vod.episodes.isEmpty) return (0, 0);
    final line = _lineIndex.clamp(0, vod.episodes.length - 1);
    final eps = vod.episodes[line].$2;
    final h = _historyHit;
    if (h != null && h.episode.isNotEmpty) {
      final i = eps.indexWhere((e) => e.$1 == h.episode);
      if (i >= 0) return (line, i);
    }
    if (_watchedEp > 0 && _watchedEp <= eps.length) {
      return (line, _watchedEp - 1);
    }
    return (line, 0);
  }

  /// 选集网格（单季/全部季分组共用）：正倒序与查找过滤
  /// 在此统一处理；[markWatched] 只对当前季标已看，
  /// [currentEp]/[currentPos] 只对当前季标续播位置。
  Widget _episodeGrid({
    required List<(String, String)> eps,
    required bool wide,
    required void Function(int epIdx) onTap,
    bool markWatched = false,
    int? currentEp,
    int currentPos = 0,
  }) {
    final cs = Theme.of(context).colorScheme;
    var indexes = [for (var i = 0; i < eps.length; i++) i];
    if (!_epAscending) indexes = indexes.reversed.toList();
    if (_epQuery.isNotEmpty) {
      indexes = indexes
          .where((i) =>
              eps[i].$1.contains(_epQuery) || '${i + 1}' == _epQuery)
          .toList();
    }
    if (indexes.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Text('没有找到这一集'),
      );
    }
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: wide ? 6 : 4,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: 1.55,
      ),
      itemCount: indexes.length,
      itemBuilder: (ctx, k) {
        final ei = indexes[k];
        final watched = markWatched && (_watchedAll || ei < _watchedEp);
        final isCurrent = ei == currentEp && currentPos > 0;
        return Material(
          color: isCurrent
              ? cs.primaryContainer
              : cs.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => onTap(ei),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (watched && !isCurrent) ...[
                      const Icon(Icons.check,
                          size: 14, color: Colors.tealAccent),
                      const SizedBox(width: 2),
                    ],
                    Flexible(
                      child: Text(eps[ei].$1,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 15,
                              fontWeight: isCurrent
                                  ? FontWeight.w700
                                  : FontWeight.w500)),
                    ),
                  ],
                ),
                if (isCurrent)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.play_arrow, size: 14),
                      Text(_fmtPos(currentPos),
                          style: const TextStyle(fontSize: 12)),
                    ],
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final vod = _detail ?? widget.vod;
    return Scaffold(
      appBar: AppBar(
        // 固定顶栏毛玻璃：滚动时内容在其下透出，不随内容滚走。
        backgroundColor: Theme.of(context)
            .colorScheme
            .surface
            .withValues(alpha: 0.55),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        flexibleSpace: ClipRect(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
            child: const SizedBox.expand(),
          ),
        ),
        title: const SizedBox.shrink(),
        actions: [
          IconButton(
            tooltip: _tmdb == null ? 'TMDB 匹配' : 'TMDB 重新匹配',
            icon: _tmdbBusy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(Icons.movie_filter_outlined,
                    color: _tmdb != null ? Colors.tealAccent : null),
            onPressed: _openTmdbMatch,
          ),
          IconButton(
            tooltip: _watch ? '移出待看' : '加入待看',
            icon: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(_watch ? Icons.bookmark : Icons.bookmark_border,
                  size: 20, color: _watch ? Colors.tealAccent : null),
              const Text('待看', style: TextStyle(fontSize: 9, height: 1.1)),
            ]),
            onPressed: () async {
              final now = await Store.toggleWatchlist(_favorite);
              if (!mounted) return;
              setState(() => _watch = now);
              ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(now ? '已加入待看' : '已移出待看')));
            },
          ),
          IconButton(
            tooltip: _fav ? '取消收藏' : '收藏/追剧',
            icon: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(_fav ? Icons.star : Icons.star_border,
                  size: 20, color: _fav ? Colors.amber : null),
              const Text('收藏', style: TextStyle(fontSize: 9, height: 1.1)),
            ]),
            onPressed: () async {
              final now = await Store.toggleFavorite(_favorite);
              if (!mounted) return;
              setState(() => _fav = now);
              ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(now ? '已收藏' : '已取消收藏')));
            },
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            onSelected: (v) {
              switch (v) {
                case 'other':
                  _openCrossSearch(vod.name, excludeCurrent: true);
                case 'watched':
                  _markWatchedAll();
                case 'progress':
                  _editWatchedEp();
                case 'clear':
                  _clearProgress();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'other', child: Text('其他来源')),
              PopupMenuItem(value: 'watched', child: Text('标记整部已观看')),
              PopupMenuItem(
                  value: 'progress', child: Text('追剧进度（看到第几集）')),
              PopupMenuItem(value: 'clear', child: Text('清除进度')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(
              builder: (ctx, constraints) {
                // iPad 宽屏双栏：左海报+简介，右选集+剧照，各自滚动；
                // 手机保持单栏原样。
                final wide = constraints.maxWidth >= 900;
                // TMDB 补全合并：源有海报不覆盖，缺失才用 TMDB；
                // 简介源为空/过短才用 TMDB；剧照两边并入同一画廊。
                final tmdb = _tmdb;
                final posterUrl = vod.pic.isNotEmpty
                    ? vod.pic
                    : (tmdb?.posterUrl ?? '');
                final posterHeaders =
                    vod.pic.isNotEmpty ? vod.picHeaders : const <String, String>{};
                final sourceContent =
                    (vod.content ?? '').replaceAll(RegExp(r'<[^>]+>'), '').trim();
                final overview = sourceContent.length >= 30
                    ? sourceContent
                    : ((tmdb?.overview ?? '').isNotEmpty
                        ? tmdb!.overview
                        : sourceContent);
                final allBackdrops = <String>[
                  ...vod.backdrops,
                  if (tmdb != null)
                    for (final b in tmdb.backdrops)
                      if (!vod.backdrops.contains(b)) b,
                ];
                final cs = Theme.of(context).colorScheme;
                final lineOrder = _orderedLineIndexes(vod);
                final curLine = vod.episodes.isEmpty
                    ? 0
                    : _lineIndex.clamp(0, vod.episodes.length - 1);
                final totalEps = vod.episodes.fold(
                    0, (m, l) => l.$2.length > m ? l.$2.length : m);
                final (contLine, contEp) = _continueTarget(vod);
                final contPos = _historyHit?.positionSec ?? 0;
                final contDuration = _historyHit?.durationSec ?? 0;
                final metaLine = [
                  if ((vod.year ?? '').isNotEmpty) vod.year!,
                  if ((vod.area ?? '').isNotEmpty) vod.area!,
                  if (vod.remarks.isNotEmpty) vod.remarks,
                ].join(' · ');
                // 参考式详情：头图渐隐融入底色、标题居中、
                // 大胶囊播放、操作行；音频/评论占位不假装。
                final heroUrl = allBackdrops.isNotEmpty
                    ? allBackdrops.first
                    : posterUrl;
                final heroHeaders = vod.backdrops.contains(heroUrl)
                    ? vod.picHeaders
                    : const <String, String>{};
                Widget detailAction(IconData icon, String label,
                    bool active, VoidCallback onTap) {
                  return GestureDetector(
                    onTap: onTap,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Icon(icon,
                            size: 27,
                            color: active
                                ? cs.primary
                                : cs.onSurfaceVariant),
                        const SizedBox(height: 3),
                        Text(label,
                            style: TextStyle(
                                fontSize: 11,
                                color: active
                                    ? cs.primary
                                    : cs.onSurfaceVariant)),
                      ]),
                    ),
                  );
                }

                final header = <Widget>[
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(_error!,
                        style: TextStyle(color: cs.error)),
                  ),
                Stack(children: [
                  AspectRatio(
                    aspectRatio: 0.82,
                    child: ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (rect) => const LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.white,
                          Colors.white,
                          Colors.transparent
                        ],
                        stops: [0, 0.6, 1],
                      ).createShader(rect),
                      child: heroUrl.isEmpty && vod.coverVideoUrl.isEmpty
                          ? Container(color: cs.surfaceContainerHighest)
                          : CoverImage(
                              url: heroUrl,
                              videoUrl: vod.coverVideoUrl,
                              headers: heroHeaders,
                              fit: BoxFit.cover,
                              cacheWidth: 1280,
                              placeholder: Container(
                                  color: cs.surfaceContainerHighest)),
                    ),
                  ),
                  Positioned(
                    left: 24,
                    right: 24,
                    bottom: 4,
                    child: ExpandableTitle(vod.name,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 30,
                            height: 1.2,
                            fontWeight: FontWeight.w800,
                            color: cs.onSurface)),
                  ),
                ]),
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(widget.site.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: cs.onPrimaryContainer)),
                  ),
                ),
                if (metaLine.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(metaLine,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 15, color: cs.onSurface)),
                ],
                if (tmdb != null && tmdb.genres.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Text(tmdb.genres.join(' · '),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 15, color: cs.onSurface)),
                ],
                if (vod.episodes.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                      _seasonGroups.length >= 2
                          ? '${vod.episodes.length} 条线路 · '
                              '共 ${_seasonGroups.length} 季 '
                              '$_allSeasonsEpCount 集'
                          : '${vod.episodes.length} 条线路 · $totalEps 个选集',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 13, color: cs.onSurfaceVariant)),
                ],
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: vod.episodes.isEmpty
                      ? null
                      : () => _play(contLine, contEp),
                  style: FilledButton.styleFrom(
                    // 参考界面：白底黑字大胶囊（浅色加阴影分界）
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.black87,
                    elevation:
                        Theme.of(context).brightness == Brightness.dark
                            ? 0
                            : 2,
                    shadowColor: Colors.black26,
                    minimumSize: const Size.fromHeight(56),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(28)),
                    textStyle: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                  icon: const Icon(Icons.play_arrow, size: 22),
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(vod.episodes.isEmpty
                        ? '暂无选集'
                        : _continueLabel(contPos, contDuration)),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    detailAction(
                        Icons.replay_circle_filled_outlined, '重播', false,
                        () {
                      if (vod.episodes.isNotEmpty) {
                        _play(contLine, 0);
                      }
                    }),
                    detailAction(
                        _watchedAll
                            ? Icons.check_circle
                            : Icons.check_circle_outline,
                        '已看',
                        _watchedAll,
                        _markWatchedAll),
                    detailAction(
                        _fav ? Icons.favorite : Icons.favorite_border,
                        '收藏',
                        _fav, () async {
                      final now = await Store.toggleFavorite(_favorite);
                      if (!mounted) return;
                      setState(() => _fav = now);
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                          content:
                              Text(now ? '已收藏' : '已取消收藏')));
                    }),
                    detailAction(
                        _watch ? Icons.bookmark : Icons.bookmark_border,
                        '待看',
                        _watch, () async {
                      final now = await Store.toggleWatchlist(_favorite);
                      if (!mounted) return;
                      setState(() => _watch = now);
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                          content:
                              Text(now ? '已加入待看' : '已移出待看')));
                    }),
                    detailAction(Icons.headphones_outlined, '音频', false,
                        () => ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                                content: Text('播放时在音轨菜单切换')))),
                    detailAction(Icons.chat_bubble_outline, '评论', false,
                        () => ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('暂无评论')))),
                  ],
                ),
                if (overview.isNotEmpty ||
                    (vod.director ?? '').isNotEmpty ||
                    (vod.actor ?? '').isNotEmpty) ...[
                  const SizedBox(height: 18),
                  if ((vod.director ?? '').isNotEmpty)
                    Text('导演：${vod.director}',
                        style: TextStyle(color: cs.onSurfaceVariant)),
                  if ((vod.actor ?? '').isNotEmpty)
                    Text('主演：${vod.actor}',
                        style: TextStyle(color: cs.onSurfaceVariant)),
                  if (overview.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(overview,
                        maxLines: _overviewExpanded ? null : 3,
                        overflow: _overviewExpanded
                            ? TextOverflow.visible
                            : TextOverflow.ellipsis,
                        style: TextStyle(
                            height: 1.45, color: cs.onSurfaceVariant)),
                    if (overview.length > 90)
                      TextButton(
                        onPressed: () => setState(
                            () => _overviewExpanded = !_overviewExpanded),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Text(_overviewExpanded ? '收起简介' : '展开简介'),
                          Icon(
                              _overviewExpanded
                                  ? Icons.keyboard_arrow_up
                                  : Icons.keyboard_arrow_down,
                              size: 18),
                        ]),
                      ),
                  ],
                ],
                if (tmdb != null && tmdb.rating > 0) ...[
                  const SizedBox(height: 14),
                  Center(
                    child: Text(
                        'TMDB ${tmdb.rating.toStringAsFixed(1)}',
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface)),
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () =>
                          _openCrossSearch(vod.name, excludeCurrent: true),
                      icon: const Icon(Icons.swap_horiz, size: 18),
                      label: const Text('其他来源'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _editWatchedEp,
                      icon: Icon(
                          _watchedAll
                              ? Icons.check_circle
                              : Icons.playlist_add_check,
                          size: 18),
                      label: Text(_watchStateLabel),
                    ),
                  ],
                ),
                if (tmdb != null && tmdb.cast.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Text('演职人员',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 150,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: tmdb.cast.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (ctx, i) {
                        final c = tmdb.cast[i];
                        return SizedBox(
                          width: 96,
                          child: Column(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(32),
                                child: c.avatarUrl.isEmpty
                                    ? Container(
                                        width: 96,
                                        height: 96,
                                        color: Colors.white10,
                                        child: const Icon(Icons.person_outline),
                                      )
                                    : CoverImage(
                                        url: c.avatarUrl,
                                        width: 96,
                                        height: 96,
                                        fit: BoxFit.cover,
                                        cacheWidth: 240,
                                        placeholder: Container(
                                          width: 96,
                                          height: 96,
                                          color: Colors.white10,
                                          child:
                                              const Icon(Icons.person_outline),
                                        ),
                                      ),
                              ),
                              const SizedBox(height: 4),
                              Text(c.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(fontSize: 12)),
                              if (c.character.isNotEmpty)
                                Text(c.character,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                        fontSize: 11,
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
                ];
                final rest = <Widget>[
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 12),
                  leading: const Icon(Icons.info_outline),
                  title: const Text('媒体信息'),
                  subtitle: Text(widget.site.type == 9
                      ? '分辨率 / 编码 / 码率 / 声道 / 大小 / 路径'
                      : '分辨率 / 编码 / 码率 / 声道 / 大小'),
                  onExpansionChanged: (open) {
                    if (open) _loadMediaInfo();
                  },
                  children: [
                    if (_mediaLoading)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Center(child: CircularProgressIndicator()),
                      )
                    else if (_mediaSections != null) ...[
                      for (final section in _mediaSections!) ...[
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(section.title,
                              style:
                                  Theme.of(context).textTheme.titleSmall),
                        ),
                        const SizedBox(height: 4),
                        for (final row in section.rows)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SizedBox(
                                  width: 110,
                                  child: Text(row.$1,
                                      style: TextStyle(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurfaceVariant)),
                                ),
                                Expanded(child: SelectableText(row.$2)),
                              ],
                            ),
                          ),
                        const SizedBox(height: 10),
                      ],
                      if (_mediaNote != null)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(_mediaNote!,
                              style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant)),
                        ),
                    ],
                  ],
                ),
                const SizedBox(height: 16),
                if (vod.episodes.isNotEmpty) ...[
                  Row(
                    children: [
                      const Expanded(
                        child: Text('选择播放线路',
                            style: TextStyle(
                                fontSize: 20, fontWeight: FontWeight.w700)),
                      ),
                      TextButton.icon(
                        onPressed: () =>
                            setState(() => _smartLines = !_smartLines),
                        icon: const Icon(Icons.swap_vert, size: 18),
                        label: Text(_smartLines ? '智能推荐' : '原始顺序'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 48,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: lineOrder.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 10),
                      itemBuilder: (ctx, i) {
                        final li = lineOrder[i];
                        final selected = li == curLine;
                        var label = vod.episodes[li].$1;
                        if (_smartLines &&
                            i == 0 &&
                            vod.episodes.length > 1 &&
                            !label.contains('推荐')) {
                          label = '$label【推荐】';
                        }
                        return Material(
                          color: selected
                              ? cs.primaryContainer
                              : cs.surfaceContainerHighest
                                  .withValues(alpha: 0.7),
                          borderRadius: BorderRadius.circular(24),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(24),
                            onTap: () => setState(() => _lineIndex = li),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 20, vertical: 13),
                              child: Text(label,
                                  style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: selected
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: selected
                                          ? cs.onPrimaryContainer
                                          : cs.onSurface)),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  if (_seasonGroups.length >= 2) ...[
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        const Expanded(
                          child: Text('选季',
                              style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700)),
                        ),
                        Text(
                            '共 ${_seasonGroups.length} 季 · '
                            '全部 $_allSeasonsEpCount 集',
                            style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 44,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: _seasonGroups.length + 1,
                        separatorBuilder: (_, __) =>
                            const SizedBox(width: 10),
                        itemBuilder: (ctx, i) {
                          // 第一颗是「全部季」，其后逐季
                          final isAll = i == 0;
                          final group =
                              isAll ? null : _seasonGroups[i - 1];
                          final isCurrentSeason =
                              group != null &&
                                  group.season == _currentSeason;
                          final selected = isAll
                              ? _allSeasonsView
                              : (!_allSeasonsView && isCurrentSeason);
                          final label = isAll
                              ? '全部季 · $_allSeasonsEpCount 集'
                              : '第${group!.season}季 · '
                                  '${_seasonEpCount(group.vod)} 集';
                          return Material(
                            color: selected
                                ? cs.primaryContainer
                                : cs.surfaceContainerHighest
                                    .withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(22),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(22),
                              onTap: () {
                                if (isAll) {
                                  setState(() =>
                                      _allSeasonsView = !_allSeasonsView);
                                } else if (isCurrentSeason) {
                                  setState(
                                      () => _allSeasonsView = false);
                                } else {
                                  // 切到该季详情（带已聚合各季，
                                  // 不重复搜索；线路/进度按该季走）
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => DetailPage(
                                        site: widget.site,
                                        vod: group!.vod,
                                        seasonGroups: _seasonGroups,
                                      ),
                                    ),
                                  );
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 16, vertical: 11),
                                child: Text(label,
                                    style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: selected
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: selected
                                            ? cs.onPrimaryContainer
                                            : cs.onSurface)),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      const Expanded(
                        child: Text('选集',
                            style: TextStyle(
                                fontSize: 20, fontWeight: FontWeight.w700)),
                      ),
                      Material(
                        color:
                            cs.surfaceContainerHighest.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(20),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () =>
                              setState(() => _epAscending = !_epAscending),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 8),
                            child: Row(mainAxisSize: MainAxisSize.min, children: [
                              Text(_epAscending ? '正序' : '倒序'),
                              Icon(
                                  _epAscending
                                      ? Icons.arrow_upward
                                      : Icons.arrow_downward,
                                  size: 16),
                            ]),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _epSearch,
                    decoration: InputDecoration(
                      hintText: '查找选集',
                      prefixIcon: const Icon(Icons.search),
                      filled: true,
                      fillColor:
                          cs.surfaceContainerHighest.withValues(alpha: 0.55),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(16),
                        borderSide: BorderSide.none,
                      ),
                      suffixIcon: _epQuery.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () {
                                _epSearch.clear();
                                setState(() => _epQuery = '');
                              },
                            ),
                    ),
                    onChanged: (v) => setState(() => _epQuery = v.trim()),
                  ),
                  const SizedBox(height: 12),
                  if (_allSeasonsView && _seasonGroups.length >= 2)
                    // 全部季：按季分组展示，每组集数与选集，
                    // 点任意一集带该季标题/线路进播放页。
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final group in _seasonGroups) ...[
                          Padding(
                            padding:
                                const EdgeInsets.only(top: 8, bottom: 8),
                            child: Text(
                              '第${group.season}季 · '
                              '${_seasonEpCount(group.vod)} 集'
                              '${group.season == _currentSeason ? '（当前）' : ''}',
                              style: const TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700),
                            ),
                          ),
                          Builder(builder: (ctx) {
                            final isCur =
                                group.season == _currentSeason;
                            // 当前季用上方选的线路，其余季用同名/
                            // 集数最多线路，集序号与播放一致。
                            final li = isCur
                                ? curLine
                                : _seasonLineIndex(group.vod);
                            final eps = group.vod.episodes[li].$2;
                            return _episodeGrid(
                              eps: eps,
                              wide: wide,
                              onTap: (ei) => isCur
                                  ? _play(curLine, ei)
                                  : _play(li, ei,
                                      seasonVod: group.vod),
                              markWatched: isCur,
                              currentEp: isCur && curLine == contLine
                                  ? contEp
                                  : null,
                              currentPos: isCur ? contPos : 0,
                            );
                          }),
                          const SizedBox(height: 8),
                        ],
                      ],
                    )
                  else
                    _episodeGrid(
                      eps: vod.episodes[curLine].$2,
                      wide: wide,
                      onTap: (ei) => _play(curLine, ei),
                      markWatched: true,
                      currentEp: curLine == contLine ? contEp : null,
                      currentPos: contPos,
                    ),
                  const SizedBox(height: 20),
                ],
                if (vod.episodes.isEmpty && allBackdrops.isEmpty)
                  const Text('暂无可播放选集'),
                if (_videos.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('预告片',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 132,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: _videos.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (ctx, i) {
                        final v = _videos[i];
                        return InkWell(
                          onTap: () => _openTrailer(v),
                          child: SizedBox(
                            width: 160,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Stack(
                                  alignment: Alignment.center,
                                  children: [
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(8),
                                      child: CoverImage(
                                        url: v.thumbUrl,
                                        width: 160,
                                        height: 90,
                                        fit: BoxFit.cover,
                                        cacheWidth: 480,
                                        placeholder: Container(
                                          width: 160,
                                          height: 90,
                                          color: Colors.white10,
                                          child: const Icon(
                                              Icons.ondemand_video_outlined),
                                        ),
                                      ),
                                    ),
                                    const Icon(Icons.play_circle_fill,
                                        size: 36, color: Colors.white70),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  v.name.isEmpty
                                      ? (v.type == 'Teaser'
                                          ? '先导预告'
                                          : '预告片')
                                      : v.name,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_similar.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('相似推荐（点击跨源搜索）',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 196,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: _similar.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (ctx, i) {
                        final s = _similar[i];
                        return InkWell(
                          onTap: () =>
                              _openCrossSearch(s.title, excludeCurrent: false),
                          child: SizedBox(
                            width: 92,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: s.posterUrl.isEmpty
                                      ? Container(
                                          width: 92,
                                          height: 138,
                                          color: Colors.white10,
                                          child: const Icon(
                                              Icons.movie_outlined),
                                        )
                                      : CoverImage(
                                          url: s.posterUrl,
                                          width: 92,
                                          height: 138,
                                          fit: BoxFit.cover,
                                          cacheWidth: 276,
                                          placeholder: Container(
                                            width: 92,
                                            height: 138,
                                            color: Colors.white10,
                                            child: const Icon(
                                                Icons.movie_outlined),
                                          ),
                                        ),
                                ),
                                const SizedBox(height: 4),
                                Text(s.title,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12)),
                                Text(
                                  [
                                    if (s.year.isNotEmpty) s.year,
                                    if (s.rating > 0)
                                      '★ ${s.rating.toStringAsFixed(1)}',
                                  ].join(' · '),
                                  maxLines: 1,
                                  style: TextStyle(
                                      fontSize: 11,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (allBackdrops.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('剧照（${allBackdrops.length}）',
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 140,
                      childAspectRatio: 0.75,
                      crossAxisSpacing: 8,
                      mainAxisSpacing: 8,
                    ),
                    itemCount: allBackdrops.length,
                    itemBuilder: (ctx, i) => InkWell(
                      onTap: () => showDialog<void>(
                        context: context,
                        builder: (dctx) => Dialog(
                          insetPadding: const EdgeInsets.all(12),
                          child: InteractiveViewer(
                            child: Image.network(allBackdrops[i],
                                // 源剧照带防盗链头，TMDB 剧照不用。
                                headers: vod.backdrops.contains(allBackdrops[i])
                                    ? vod.picHeaders
                                    : null,
                                fit: BoxFit.contain),
                          ),
                        ),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: CoverImage(
                          url: allBackdrops[i],
                          headers: vod.backdrops.contains(allBackdrops[i])
                              ? vod.picHeaders
                              : const {},
                          width: double.infinity,
                          fit: BoxFit.cover,
                          placeholder: Container(
                              color: Colors.white10,
                              width: double.infinity,
                              child: const Icon(Icons.image_outlined)),
                        ),
                      ),
                    ),
                  ),
                ],
                ];
                if (!wide) {
                  return ListView(
                    padding: const EdgeInsets.all(16),
                    children: [...header, const SizedBox(height: 20), ...rest],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 380,
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(24, 20, 12, 32),
                        children: header,
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(20, 20, 24, 32),
                        children: rest,
                      ),
                    ),
                  ],
                );
              },
            )
    );
  }
}

/// 跨源同名搜索面板：「其他来源」与相似推荐点击共用。
///
/// 站点池（低成本优先）：收藏/待看里的站点 > 已订阅且已缓存
/// 站点列表的订阅（置顶订阅优先，不为搜索现拉订阅）。
/// 防卡顿：CMS 6 并发 / 插件类 3 并发 / py 串行（与健康检测
/// 同口径），单站 12 秒超时，总量上限 80 站，可随时取消
/// （进行中的请求结果忽略，不再排队新站）。结果增量上屏，
/// 按标题吻合度排序；收藏/待看里同名的直接列为已知来源。
class _CrossSourceSheet extends StatefulWidget {
  final String keyword;
  final String? year;

  /// 排除当前站（key|api）；相似推荐搜索时为 null 不排除。
  final String? excludeSiteId;

  /// 排除当前影片本身（收藏 key 形状），防收藏种子把自己列出来。
  final String? excludeVodKey;
  final void Function(Site site, Vod vod) onPick;

  const _CrossSourceSheet({
    required this.keyword,
    this.year,
    this.excludeSiteId,
    this.excludeVodKey,
    required this.onPick,
  });

  @override
  State<_CrossSourceSheet> createState() => _CrossSourceSheetState();
}

class _CrossSourceSheetState extends State<_CrossSourceSheet> {
  final _results = <({Site site, Vod vod, double score, String origin})>[];
  final _seenResult = <String>{};
  int _done = 0;
  int _total = 0;
  bool _running = true;
  bool _cancelled = false;
  String _note = '';

  String get _query {
    final clean = Tmdb.cleanTitle(widget.keyword);
    return clean.isEmpty ? widget.keyword.trim() : clean;
  }

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    _cancelled = true;
    super.dispose();
  }

  static String _norm(String s) => Tmdb.cleanTitle(s)
      .toLowerCase()
      .replaceAll(RegExp(r'[\s:：·\-—_.,，。!！?？《》<>\[\]()（）]+'), '');

  static double _dice(String a, String b) {
    if (a.length < 2 || b.length < 2) return a == b ? 1 : 0;
    Set<String> grams(String s) =>
        {for (var i = 0; i + 1 < s.length; i++) s.substring(i, i + 2)};
    final ga = grams(a), gb = grams(b);
    return 2 * ga.intersection(gb).length / (ga.length + gb.length);
  }

  /// 标题吻合分：等名 100，包含 70，其余 Dice 折算；年份对上加分。
  double _score(Vod vod) {
    final q = _norm(_query);
    final c = _norm(vod.name);
    if (q.isEmpty || c.isEmpty) return 0;
    double s;
    if (c == q) {
      s = 100;
    } else if (c.contains(q) || q.contains(c)) {
      s = 70;
    } else {
      s = _dice(q, c) * 60;
    }
    final wantYear = RegExp(r'(19|20)\d{2}')
        .firstMatch(widget.year ?? '')
        ?.group(0);
    final gotYear =
        RegExp(r'(19|20)\d{2}').firstMatch(vod.year ?? '')?.group(0);
    if (wantYear != null && gotYear != null) {
      s += wantYear == gotYear ? 15 : -10;
    }
    return s;
  }

  void _addResult(Site site, Vod vod, String origin) {
    final key = '${site.key}|${site.api}|${vod.id}';
    if (!_seenResult.add(key)) return;
    _results.add((site: site, vod: vod, score: _score(vod), origin: origin));
    _results.sort((a, b) => b.score.compareTo(a.score));
  }

  Future<void> _run() async {
    // ---- 组站点池 ----
    final pool = <({Site site, int priority, int order})>[];
    final seenSite = <String>{};
    var order = 0;
    void addSite(Site site, int priority) {
      final id = '${site.key}|${site.api}';
      if (id == widget.excludeSiteId) return;
      if (!site.searchable) return;
      final api = site.api.trim().toLowerCase();
      if (site.type == 3 && api.startsWith('csp_')) return; // jar 跑不了
      if (!seenSite.add(id)) return;
      pool.add((site: site, priority: priority, order: order++));
    }

    List<Favorite> favs = const [];
    List<Favorite> watch = const [];
    try {
      favs = await Store.loadFavorites();
      watch = await Store.loadWatchlist();
    } catch (_) {}
    // 收藏/待看同名种子：已知来源不用搜，直接列（也覆盖站搜不到的情况）
    for (final (list, origin) in [(favs, '收藏中'), (watch, '待看中')]) {
      for (final f in list) {
        if (f.key == widget.excludeVodKey) continue;
        if (_score(f.toVod()) >= 70) _addResult(f.site, f.toVod(), origin);
      }
    }
    for (final f in favs) {
      addSite(f.site, 0);
    }
    for (final f in watch) {
      addSite(f.site, 0);
    }

    var uncachedSubs = 0;
    try {
      final subs = (await Store.loadSubscriptions())
          .where((s) => s.enabled)
          .toList()
        ..sort((a, b) => (b.pinned ? 1 : 0).compareTo(a.pinned ? 1 : 0));
      final prefs = await Store.loadSitePrefs();
      for (final sub in subs) {
        if (_cancelled) return;
        // 只用已缓存站点列表，不为一次搜索现拉全部订阅
        final sites = await TvBox.cachedSites(sub.url);
        if (sites == null) {
          uncachedSubs++;
          continue;
        }
        for (final site in sites) {
          final pref = prefs[Store.sitePrefKey(sub.url, site)];
          if (pref != null && !pref.enabled) continue;
          addSite(site, sub.pinned ? 1 : 2);
        }
      }
    } catch (_) {}

    pool.sort((a, b) => a.priority != b.priority
        ? a.priority.compareTo(b.priority)
        : a.order.compareTo(b.order));
    const cap = 80;
    final capped = pool.length > cap;
    final sites = [for (final e in pool.take(cap)) e.site];
    if (!mounted) return;
    setState(() {
      _total = sites.length;
      _note = [
        if (capped) '站点较多，只搜优先的 $cap 个（收藏/置顶在前）',
        if (uncachedSubs > 0) '$uncachedSubs 个订阅未缓存站点列表，未参与',
        if (sites.isEmpty) '没有可搜索的站点：先打开一次订阅缓存站点，或收藏几个来源',
      ].join('；');
    });
    if (sites.isEmpty) {
      setState(() => _running = false);
      return;
    }

    // ---- 分队列并发搜索 ----
    final cmsQ = <Site>[], pluginQ = <Site>[], pyQ = <Site>[];
    for (final site in sites) {
      final api = site.api.trim().toLowerCase();
      if (site.type == 3 &&
          api.split('?').first.split('#').first.endsWith('.py')) {
        pyQ.add(site);
      } else if (site.type >= 3) {
        pluginQ.add(site);
      } else {
        cmsQ.add(site);
      }
    }

    Future<void> searchOne(Site site) async {
      try {
        final spider = await spiderForAsync(site);
        final vods = spider != null
            ? await spider.search(_query).timeout(
                const Duration(seconds: 12))
            : await TvBox.search(site, _query)
                .timeout(const Duration(seconds: 12));
        if (_cancelled || !mounted) return;
        final scored = [
          for (final v in vods)
            if (v.id.isNotEmpty && v.name.isNotEmpty) (_score(v), v)
        ]..sort((a, b) => b.$1.compareTo(a.$1));
        var added = 0;
        for (final (score, vod) in scored) {
          if (score < 45 || added >= 3) break;
          _addResult(site, vod, site.name);
          added++;
        }
      } catch (_) {
        // 单站失败/超时不阻断其余站
      }
      _done++;
      if (mounted && !_cancelled) setState(() {});
    }

    Future<void> runQueue(List<Site> q, int workers) async {
      var next = 0;
      Future<void> worker() async {
        while (next < q.length) {
          if (_cancelled || !mounted) return;
          await searchOne(q[next++]);
        }
      }

      await Future.wait(List.generate(
          workers.clamp(1, q.isEmpty ? 1 : q.length), (_) => worker()));
    }

    await Future.wait([
      runQueue(cmsQ, 6),
      runQueue(pluginQ, 3),
      runQueue(pyQ, 1),
    ]);
    if (mounted && !_cancelled) setState(() => _running = false);
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.8,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 8, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text('跨源搜索：$_query',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium),
                  ),
                  if (_running)
                    TextButton(
                      onPressed: () => setState(() {
                        _cancelled = true;
                        _running = false;
                      }),
                      child: const Text('取消搜索'),
                    ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                _running
                    ? '已搜 $_done/$_total 个站 · 找到 ${_results.length} 个来源'
                    : _cancelled
                        ? '已取消（进行中的请求结果已忽略）· 找到 ${_results.length} 个来源'
                        : '搜完 $_total 个站 · 找到 ${_results.length} 个来源',
                style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
            if (_note.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 0),
                child: Text(_note,
                    style: TextStyle(
                        fontSize: 12,
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant)),
              ),
            if (_running)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: LinearProgressIndicator(
                    value: _total > 0 ? _done / _total : null),
              ),
            const SizedBox(height: 8),
            Expanded(
              child: _results.isEmpty
                  ? Center(
                      child: Text(_running
                          ? '搜索中…'
                          : '其他来源没找到同名片，可换个源手动搜'),
                    )
                  : ListView.builder(
                      itemCount: _results.length,
                      itemBuilder: (ctx, i) {
                        final r = _results[i];
                        final meta = [
                          r.origin,
                          if ((r.vod.year ?? '').isNotEmpty) r.vod.year!,
                          if (r.vod.remarks.isNotEmpty) r.vod.remarks,
                        ].join(' · ');
                        return ListTile(
                          leading: r.vod.pic.isEmpty
                              ? const SizedBox(
                                  width: 40,
                                  height: 56,
                                  child: Icon(Icons.movie_outlined))
                              : ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: CoverImage(
                                    url: r.vod.pic,
                                    headers: r.vod.picHeaders,
                                    width: 40,
                                    height: 56,
                                    fit: BoxFit.cover,
                                    cacheWidth: 120,
                                    placeholder: const SizedBox(
                                        width: 40,
                                        height: 56,
                                        child: Icon(Icons.movie_outlined)),
                                  ),
                                ),
                          title: Text(r.vod.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(meta,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => widget.onPick(r.site, r.vod),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
