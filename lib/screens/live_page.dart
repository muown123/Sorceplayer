import 'package:flutter/material.dart';
import '../widgets/responsive.dart';

import '../models/models.dart';
import '../services/favorites.dart';
import '../services/angellive_spider.dart';
import '../services/live.dart';
import '../services/store.dart';
import 'player_page.dart';

/// 直播页：M3U/TXT 频道按分组展示，点击播放，爱心/长按收藏频道。
class LivePage extends StatefulWidget {
  final Subscription source;
  const LivePage({super.key, required this.source});

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  List<LiveChannel> _channels = [];
  Set<String> _favKeys = {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final channels = await LiveParser.fetch(widget.source.url);
      final favs = await Favorites.loadMedia();
      if (!mounted) return;
      setState(() {
        _channels = channels;
        _favKeys = {
          for (final e in favs)
            if (e['kind'] == 'live') '${e['key']}'
        };
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '直播源加载失败：$e';
      });
    }
  }

  Future<void> _toggleFav(LiveChannel ch) async {
    final now = await Favorites.toggleMedia(Favorites.liveEntry(
      name: ch.name,
      url: ch.url,
      group: ch.group,
      sourceName: widget.source.name,
      sourceUrl: widget.source.url,
    ));
    if (!mounted) return;
    setState(() {
      if (now) {
        _favKeys.add(Favorites.liveKey(ch.url));
      } else {
        _favKeys.remove(Favorites.liveKey(ch.url));
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(now ? '已收藏频道「${ch.name}」' : '已取消收藏')));
  }

  @override
  Widget build(BuildContext context) {
    final groups = <String, List<LiveChannel>>{};
    for (final c in _channels) {
      groups.putIfAbsent(c.group, () => []).add(c);
    }
    return Scaffold(
      appBar: AppBar(title: Text(widget.source.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Text(_error!))
              : ListView(
                  padding: centeredPadding(context, top: 8, bottom: 32),
                  children: [
                    for (final entry in groups.entries)
                      ExpansionTile(
                        title: Text('${entry.key}（${entry.value.length}）'),
                        children: [
                          for (final ch in entry.value)
                            ListTile(
                              leading: const Icon(Icons.live_tv),
                              title: Text(ch.name),
                              trailing: IconButton(
                                tooltip: _favKeys
                                        .contains(Favorites.liveKey(ch.url))
                                    ? '取消收藏'
                                    : '收藏频道',
                                icon: Icon(
                                  _favKeys.contains(Favorites.liveKey(ch.url))
                                      ? Icons.favorite
                                      : Icons.favorite_border,
                                  color:
                                      _favKeys.contains(Favorites.liveKey(ch.url))
                                          ? Colors.pinkAccent
                                          : null,
                                ),
                                onPressed: () => _toggleFav(ch),
                              ),
                              onLongPress: () => _toggleFav(ch),
                              subtitle: ch.urls.length > 1
                                  ? Text('${ch.urls.length} 条线路')
                                  : null,
                              onTap: () async {
                                // 直播不记续播进度，但记浏览记录
                                // （类型·源名·时间，仿截图）。
                                await Store.upsertHistory(WatchHistory(
                                  title: ch.name,
                                  url: ch.url,
                                  updatedAtMs:
                                      DateTime.now().millisecondsSinceEpoch,
                                  kind: 'live',
                                  sourceName: widget.source.name,
                                ));
                                if (!context.mounted) return;
                                Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => PlayerPage(
                                    title: ch.name,
                                    url: ch.url,
                                    record: false,
                                    sourceName: widget.source.name,
                                    historyKind: 'live',
                                    // 同名多线路：播放页右上切线路
                                    lines: [
                                      for (var i = 0; i < ch.urls.length; i++)
                                        ('线路${i + 1}', [(ch.name, ch.urls[i])])
                                    ],
                                    resolver: (line, ep, raw) async {
                                      if (raw.startsWith('angellive://')) {
                                        return AngelLiveSpider.resolvePlay(
                                            raw);
                                      }
                                      return (
                                        url: raw,
                                        headers: const <String, String>{}
                                      );
                                    },
                                  ),
                                ),
                                );
                              },
                            ),
                        ],
                      ),
                  ],
                ),
    );
  }
}
