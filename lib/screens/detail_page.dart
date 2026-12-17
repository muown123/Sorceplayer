import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/source_router.dart';
import '../services/tvbox.dart';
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

  @override
  void initState() {
    super.initState();
    _load();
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

  Future<void> _play(String line, String epName, String url) async {
    var headers = <String, String>{};
    // 爬虫源（HG/WeBox/drpy/py）的选集地址多为 id 或待解析链接，
    // 先经 spider.play 解析；已是直链则直接播。
    final spider = spiderFor(widget.site);
    if (spider != null && !_isDirect(url)) {
      try {
        final r = await spider.play(line, url);
        url = r.url;
        headers = r.headers;
        if (r.parse && !_isDirect(url)) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('该地址需要网页嗅探，嗅探功能尚未支持')),
            );
          }
          return;
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('获取播放地址失败：$e')));
        }
        return;
      }
    }
    if (!_isDirect(url)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该地址需要网页嗅探，嗅探功能尚未支持')),
      );
      return;
    }
    if (!mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          title: widget.vod.name,
          episode: epName,
          url: url,
          pic: widget.vod.pic,
          headers: headers,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vod = _detail ?? widget.vod;
    return Scaffold(
      appBar: AppBar(title: Text(vod.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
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
                        child: Image.network(vod.pic,
                            width: 110, height: 154, fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) =>
                                const SizedBox(width: 110, height: 154)),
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
                const SizedBox(height: 20),
                for (final (line, eps) in vod.episodes) ...[
                  Text(line,
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final (epName, url) in eps)
                        OutlinedButton(
                          onPressed: () => _play(line, epName, url),
                          child: Text(epName),
                        ),
                    ],
                  ),
                  const SizedBox(height: 20),
                ],
                if (vod.episodes.isEmpty)
                  const Text('暂无可播放选集'),
              ],
            ),
    );
  }
}
