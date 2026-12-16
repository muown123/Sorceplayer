import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/live.dart';
import 'player_page.dart';

/// 直播页：M3U/TXT 频道按分组展示，点击播放。
class LivePage extends StatefulWidget {
  final Subscription source;
  const LivePage({super.key, required this.source});

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  List<LiveChannel> _channels = [];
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
      if (!mounted) return;
      setState(() {
        _channels = channels;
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
                  children: [
                    for (final entry in groups.entries)
                      ExpansionTile(
                        title: Text('${entry.key}（${entry.value.length}）'),
                        children: [
                          for (final ch in entry.value)
                            ListTile(
                              leading: const Icon(Icons.live_tv),
                              title: Text(ch.name),
                              onTap: () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => PlayerPage(
                                      title: ch.name, url: ch.url, record: false),
                                ),
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
    );
  }
}
