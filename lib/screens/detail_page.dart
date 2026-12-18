import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/hls_proxy.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import '../widgets/responsive.dart';
import 'player_page.dart';

/// 详情页：简介 + 线路/选集，点击播放。
class DetailPage extends StatefulWidget {
  final Site site;
  final Vod vod;
  const DetailPage({super.key, required this.site, required this.vod});

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> {
  Vod? _detail;
  bool _loading = true;
  String? _error;
  bool _fav = false;
  bool _watch = false;

  Favorite get _favorite => Favorite(
        site: widget.site,
        vodId: widget.vod.id,
        name: (_detail ?? widget.vod).name,
        pic: (_detail ?? widget.vod).pic,
        remarks: (_detail ?? widget.vod).remarks,
        addedAtMs: DateTime.now().millisecondsSinceEpoch,
      );

  @override
  void initState() {
    super.initState();
    _load();
    Store.isFavorite(_favorite.key).then((v) {
      if (mounted) setState(() => _fav = v);
    });
    Store.isInWatchlist(_favorite.key).then((v) {
      if (mounted) setState(() => _watch = v);
    });
  }

  Future<void> _load() async {
    try {
      final spider = spiderFor(widget.site);
      final d = spider != null
          ? await spider.detail(widget.vod.id)
          : await TvBox.detail(widget.site, widget.vod.id);
      if (!mounted) return;
      setState(() {
        _detail = d ?? widget.vod;
        _loading = false;
        if (d == null) _error = '详情加载失败';
      });
      _prefetchFirstEpisode();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '详情加载失败：$e';
      });
    }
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

  void _prefetchFirstEpisode() {
    final lines = (_detail ?? widget.vod).episodes;
    if (lines.isEmpty || lines.first.$2.isEmpty) return;
    final (line, eps) = lines.first;
    final (epName, rawUrl) = eps.first;
    _resolve(line, epName, rawUrl, quiet: true).then((r) {
      if (r != null) {
        // 预热清单去广告探测；无广告仍直连，不改变播放路径。
        HlsProxy.prepare(r.url, r.headers);
      }
    }).catchError((_) {});
  }

  /// 解析一集的播放地址（爬虫源先经 spider.play，直链直接用）。
  /// 失败返回 null 并 toast 原因（quiet 预取时静默）；
  /// 播放页切集/切线路也走这里。
  Future<({String url, Map<String, String> headers})?> _resolve(
      String line, String epName, String url,
      {bool quiet = false}) async {
    final cacheKey = '$line|$epName|$url';
    final hit = _resolveCache[cacheKey];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 10)) {
      return (url: hit.url, headers: hit.headers);
    }
    var headers = <String, String>{};
    final spider = spiderFor(widget.site);
    if (spider != null && !_isDirect(url)) {
      try {
        final r = await spider.play(line, url);
        url = r.url;
        headers = r.headers;
        if (r.parse && !_isDirect(url)) {
          if (!quiet && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('该地址需要网页嗅探，嗅探功能尚未支持')),
            );
          }
          return null;
        }
      } catch (e) {
        if (!quiet && mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('获取播放地址失败：$e')));
        }
        return null;
      }
    }
    if (spider == null && !_isDirect(url)) {
      if (!quiet && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('该地址需要网页嗅探，嗅探功能尚未支持')),
        );
      }
      return null;
    }
    if (!url.startsWith('http')) return null;
    _resolveCache[cacheKey] =
        (url: url, headers: headers, at: DateTime.now());
    return (url: url, headers: headers);
  }

  Future<void> _play(int lineIdx, int epIdx) async {
    final lines = (_detail ?? widget.vod).episodes;
    final (line, eps) = lines[lineIdx];
    final (epName, rawUrl) = eps[epIdx];
    final r = await _resolve(line, epName, rawUrl);
    if (r == null || !mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          title: widget.vod.name,
          episode: epName,
          url: r.url,
          pic: widget.vod.pic,
          headers: r.headers,
          // 播放上下文：选集抽屉/下一集/切线路靠它
          lines: lines,
          lineIndex: lineIdx,
          episodeIndex: epIdx,
          resolver: _resolve,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vod = _detail ?? widget.vod;
    return Scaffold(
      appBar: AppBar(
        title: Text(vod.name),
        actions: [
          IconButton(
            tooltip: _watch ? '移出待看' : '加入待看',
            icon: Icon(_watch ? Icons.bookmark : Icons.bookmark_border,
                color: _watch ? Colors.tealAccent : null),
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
            icon: Icon(_fav ? Icons.star : Icons.star_border,
                color: _fav ? Colors.amber : null),
            onPressed: () async {
              final now = await Store.toggleFavorite(_favorite);
              if (!mounted) return;
              setState(() => _fav = now);
              ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(now ? '已收藏' : '已取消收藏')));
            },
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
                final header = <Widget>[
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(_error!,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (vod.pic.isNotEmpty)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: CoverImage(
                            url: vod.pic,
                            headers: vod.picHeaders,
                            width: wide ? 160 : 110,
                            height: wide ? 224 : 154,
                            fit: BoxFit.cover,
                            cacheWidth: 330,
                            placeholder: SizedBox(
                                width: wide ? 160 : 110,
                                height: wide ? 224 : 154)),
                      ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Text(
                        [
                          if (vod.year != null) '年份：${vod.year}',
                          if (vod.area != null) '地区：${vod.area}',
                          if (vod.director != null) '导演：${vod.director}',
                          if (vod.actor != null) '演员：${vod.actor}',
                        ].join('\n'),
                      ),
                    ),
                  ],
                ),
                if ((vod.content ?? '').isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Text(vod.content!.replaceAll(RegExp(r'<[^>]+>'), '')),
                ],
                ];
                final rest = <Widget>[
                for (var li = 0; li < vod.episodes.length; li++) ...[
                  Text(vod.episodes[li].$1,
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var ei = 0; ei < vod.episodes[li].$2.length; ei++)
                        OutlinedButton(
                          onPressed: () => _play(li, ei),
                          child: Text(vod.episodes[li].$2[ei].$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: 20),
                ],
                if (vod.episodes.isEmpty && vod.backdrops.isEmpty)
                  const Text('暂无可播放选集'),
                if (vod.backdrops.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text('剧照（${vod.backdrops.length}）',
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
                    itemCount: vod.backdrops.length,
                    itemBuilder: (ctx, i) => InkWell(
                      onTap: () => showDialog<void>(
                        context: context,
                        builder: (dctx) => Dialog(
                          insetPadding: const EdgeInsets.all(12),
                          child: InteractiveViewer(
                            child: Image.network(vod.backdrops[i],
                                fit: BoxFit.contain),
                          ),
                        ),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: CoverImage(
                          url: vod.backdrops[i],
                          headers: vod.picHeaders,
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
