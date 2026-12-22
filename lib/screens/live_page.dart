import 'dart:async';
import 'dart:io';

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

  /// 频道流抽样检测结果（键=频道首线路 url）：与影视/媒体
  /// 检测同一套显示，绿可用/橙需确认/红失效/灰跳过。
  final _checkResults = <String, ({int state, String msg, int ms})>{};
  final _checkingKeys = <String>{};
  bool _checking = false;
  int _checkDone = 0;
  int _checkTotal = 0;
  int _checkGen = 0;

  /// 抽样检测：频道可能几百个，全测太慢；均匀抽最多 30 个
  /// （含各分组），6 并发探流地址可达性，单频道封顶 15 秒。
  Future<void> _runCheck() async {
    if (_checking) {
      _checkGen++;
      setState(() {
        _checking = false;
        _checkingKeys.clear();
      });
      return;
    }
    final gen = ++_checkGen;
    final all = _channels;
    final step = all.length <= 30 ? 1 : all.length / 30;
    final sample = <LiveChannel>[
      for (var i = 0; i < all.length && i / step < 30; i += step.ceil())
        all[i],
    ];
    setState(() {
      _checking = true;
      _checkDone = 0;
      _checkTotal = sample.length;
      _checkResults.clear();
      _checkingKeys.clear();
    });
    var next = 0;
    Future<void> worker() async {
      while (next < sample.length && gen == _checkGen) {
        final ch = sample[next++];
        if (mounted) setState(() => _checkingKeys.add(ch.url));
        final result = await _probeChannel(ch);
        if (!mounted || gen != _checkGen) return;
        setState(() {
          _checkingKeys.remove(ch.url);
          _checkResults[ch.url] = result;
          _checkDone++;
        });
      }
    }

    await Future.wait([for (var i = 0; i < 6; i++) worker()]);
    if (!mounted || gen != _checkGen) return;
    setState(() => _checking = false);
    final ok = _checkResults.values.where((r) => r.state == 0).length;
    final bad = _checkResults.values.where((r) => r.state == 2).length;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            '抽样检测完成：可用 $ok · 失效 $bad / 抽样 ${sample.length}（共 ${all.length} 个频道）')));
  }

  Future<({int state, String msg, int ms})> _probeChannel(
      LiveChannel ch) async {
    final sw = Stopwatch()..start();
    ({int state, String msg, int ms}) r(int state, String msg) =>
        (state: state, msg: msg, ms: sw.elapsedMilliseconds);
    // 多线路逐条试，任一通算可用。
    String lastErr = '';
    for (final raw in ch.urls) {
      try {
        var url = raw;
        if (url.startsWith('angellive://')) {
          url = (await AngelLiveSpider.resolvePlay(url)
                  .timeout(const Duration(seconds: 15)))
              .url;
        } else if (url.startsWith('video://')) {
          url = (await LiveParser.resolvePlay(url)
                  .timeout(const Duration(seconds: 15)))
              .url;
        }
        if (!url.startsWith('http')) {
          return r(3, '跳过 · 非 http 流，点开确认');
        }
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 10);
        try {
          final req = await client.getUrl(Uri.parse(url));
          req.headers.set('User-Agent',
              'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15');
          req.headers.set('Range', 'bytes=0-4095');
          final remainMs =
              (15000 - sw.elapsedMilliseconds).clamp(1000, 15000);
          final resp = await req
              .close()
              .timeout(Duration(milliseconds: remainMs));
          final head = await resp
              .take(1)
              .fold<List<int>>([], (a, b) => a..addAll(b))
              .timeout(const Duration(seconds: 5));
          await resp.drain<void>().catchError((_) {});
          if (resp.statusCode >= 200 && resp.statusCode < 400) {
            final text = String.fromCharCodes(head.take(64));
            if (url.contains('.m3u8') &&
                !text.contains('#EXTM3U') &&
                head.isNotEmpty) {
              lastErr = '返回的不是播放列表';
              continue;
            }
            return r(0,
                '可用${sw.elapsedMilliseconds > 5000 ? ' · 较慢' : ''}');
          }
          lastErr = 'HTTP ${resp.statusCode}';
        } finally {
          client.close(force: true);
        }
      } on TimeoutException {
        lastErr = '超时';
      } catch (e) {
        lastErr = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      }
      if (sw.elapsedMilliseconds > 14000) break;
    }
    return r(2, '失效 · $lastErr');
  }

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
      appBar: AppBar(
        title: Text(widget.source.name),
        actions: [
          TextButton.icon(
            onPressed: _channels.isEmpty ? null : _runCheck,
            icon: Icon(_checking
                ? Icons.stop_circle_outlined
                : Icons.fact_check_outlined),
            label: Text(_checking ? '取消' : '检测'),
          ),
        ],
      ),
      body: Column(children: [
        if (_checking || _checkResults.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(
                    value: _checkTotal == 0
                        ? null
                        : _checkDone / _checkTotal),
                const SizedBox(height: 6),
                Text(_checking
                    ? '抽样检测中 $_checkDone/$_checkTotal…（共 ${_channels.length} 个频道抽样，单频道最多 15 秒，可取消）'
                    : '可用 ${_checkResults.values.where((r) => r.state == 0).length} · '
                        '失效 ${_checkResults.values.where((r) => r.state == 2).length} / 抽样 $_checkTotal（共 ${_channels.length} 个频道）'),
              ],
            ),
          ),
        Expanded(
            child: _loading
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
                              leading: _checkingKeys.contains(ch.url)
                                  ? const SizedBox(
                                      width: 24,
                                      height: 24,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2.5))
                                  : Icon(
                                      _checkResults[ch.url] != null
                                          ? switch (
                                              _checkResults[ch.url]!.state) {
                                              0 => Icons.check_circle,
                                              1 =>
                                                Icons.warning_amber_rounded,
                                              2 => Icons.cancel,
                                              _ =>
                                                Icons.remove_circle_outline,
                                            }
                                          : Icons.live_tv,
                                      color: _checkResults[ch.url] != null
                                          ? switch (
                                              _checkResults[ch.url]!.state) {
                                              0 => Colors.green,
                                              1 => Colors.orange,
                                              2 => Colors.red,
                                              _ => Colors.grey,
                                            }
                                          : null,
                                    ),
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
                              subtitle: () {
                                final chk = _checkResults[ch.url];
                                final parts = [
                                  if (_checkingKeys.contains(ch.url))
                                    '检测中…',
                                  if (chk != null)
                                    '${chk.msg} · ${(chk.ms / 1000).toStringAsFixed(1)} 秒',
                                  if (ch.urls.length > 1)
                                    '${ch.urls.length} 条线路',
                                ];
                                return parts.isEmpty
                                    ? null
                                    : Text(parts.join(' · '));
                              }(),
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
                                      return LiveParser.resolvePlay(raw);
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
        ),
      ]),
    );
  }
}
