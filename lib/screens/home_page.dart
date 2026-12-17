import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'live_page.dart';
import 'player_page.dart';
import 'site_page.dart';

/// 首页：订阅管理（JSON 订阅 + 直播源），空壳不内置任何源。
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<Subscription> _subs = [];
  List<Subscription> _lives = [];
  List<WatchHistory> _history = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final subs = await Store.loadSubscriptions();
    final lives = await Store.loadLiveSources();
    final history = await Store.loadHistory();
    if (!mounted) return;
    setState(() {
      _subs = subs;
      _lives = lives;
      _history = history;
      _loading = false;
    });
  }

  Future<Subscription?> _askSource(String title, String hint) async {
    final nameCtl = TextEditingController();
    final urlCtl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtl,
              decoration: const InputDecoration(labelText: '名称（可空）'),
            ),
            TextField(
              controller: urlCtl,
              decoration: InputDecoration(labelText: hint),
              keyboardType: TextInputType.url,
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('添加')),
        ],
      ),
    );
    if (ok != true || urlCtl.text.trim().isEmpty) return null;
    final url = urlCtl.text.trim();
    return Subscription(
      name: nameCtl.text.trim().isEmpty ? url : nameCtl.text.trim(),
      url: url,
    );
  }

  Future<void> _addSubscription() async {
    final sub = await _askSource('添加 JSON 订阅', '订阅链接（TVBox 格式）');
    if (sub == null) return;
    setState(() => _subs = [..._subs, sub]);
    await Store.saveSubscriptions(_subs);
  }

  Future<void> _addLive() async {
    final live = await _askSource('添加直播源', 'M3U / TXT 链接');
    if (live == null) return;
    setState(() => _lives = [..._lives, live]);
    await Store.saveLiveSources(_lives);
  }

  Future<void> _openSubscription(Subscription sub) async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      final sites = await TvBox.fetchSites(sub.url);
      if (!mounted) return;
      Navigator.pop(context);
      if (sites.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('订阅里没有可用站点')),
        );
        return;
      }
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => _SiteListPage(sub: sub, sites: sites)),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('订阅加载失败：$e')),
      );
    }
  }

  String _fmtSec(int sec) {
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final s = sec % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  Future<void> _resume(WatchHistory h) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          title: h.title,
          episode: h.episode,
          url: h.url,
          pic: h.pic,
        ),
      ),
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Sorce')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_history.isNotEmpty) ...[
                  Row(
                    children: [
                      Text('最近观看',
                          style: Theme.of(context).textTheme.titleLarge),
                      const Spacer(),
                      TextButton(
                        onPressed: () async {
                          await Store.clearHistory();
                          await _load();
                        },
                        child: const Text('清空'),
                      ),
                    ],
                  ),
                  for (final h in _history.take(20))
                    Card(
                      child: ListTile(
                        leading: h.pic.isEmpty
                            ? const Icon(Icons.history)
                            : ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: Image.network(h.pic,
                                    width: 40,
                                    height: 56,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, __, ___) =>
                                        const Icon(Icons.history)),
                              ),
                        title: Text(
                            h.episode.isEmpty
                                ? h.title
                                : '${h.title} ${h.episode}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const SizedBox(height: 4),
                            LinearProgressIndicator(value: h.progress),
                            const SizedBox(height: 4),
                            Text(h.durationSec > 0
                                ? '已看 ${_fmtSec(h.positionSec)} / ${_fmtSec(h.durationSec)}'
                                : '已看 ${_fmtSec(h.positionSec)}'),
                          ],
                        ),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            await Store.removeHistory(h.url);
                            await _load();
                          },
                        ),
                        onTap: () => _resume(h),
                      ),
                    ),
                  const SizedBox(height: 24),
                ],
                Row(
                  children: [
                    Text('JSON 订阅',
                        style: Theme.of(context).textTheme.titleLarge),
                    const Spacer(),
                    IconButton(
                        onPressed: _addSubscription,
                        icon: const Icon(Icons.add)),
                  ],
                ),
                if (_subs.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text('暂无订阅，点右上角 + 添加 TVBox 格式订阅链接'),
                  ),
                for (var i = 0; i < _subs.length; i++)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.rss_feed),
                      title: Text(_subs[i].name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(_subs[i].url,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () async {
                          setState(() => _subs = [..._subs]..removeAt(i));
                          await Store.saveSubscriptions(_subs);
                        },
                      ),
                      onTap: () => _openSubscription(_subs[i]),
                    ),
                  ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Text('直播源',
                        style: Theme.of(context).textTheme.titleLarge),
                    const Spacer(),
                    IconButton(
                        onPressed: _addLive, icon: const Icon(Icons.add)),
                  ],
                ),
                if (_lives.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text('暂无直播源，点右上角 + 添加 M3U / TXT 链接'),
                  ),
                for (var i = 0; i < _lives.length; i++)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.live_tv),
                      title: Text(_lives[i].name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(_lives[i].url,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () async {
                          setState(() => _lives = [..._lives]..removeAt(i));
                          await Store.saveLiveSources(_lives);
                        },
                      ),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => LivePage(source: _lives[i])),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

String _spiderLabel(Site site) {
  final api = site.api.toLowerCase();
  if (api.contains('drpy')) return 'drpy JS 源';
  if (api.endsWith('.py')) return 'py 源';
  if (api.startsWith('csp_')) return 'jar 爬虫源（iOS 不支持）';
  return '爬虫源';
}

class _SiteListPage extends StatelessWidget {
  final Subscription sub;
  final List<Site> sites;
  const _SiteListPage({required this.sub, required this.sites});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(sub.name)),
      body: ListView.builder(
        itemCount: sites.length,
        itemBuilder: (ctx, i) {
          final site = sites[i];
          return ListTile(
            leading: const Icon(Icons.movie_outlined),
            title: Text(site.name),
            subtitle: Text(
                site.type == 3 ? _spiderLabel(site) : 'CMS 源'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => SitePage(site: site)),
            ),
          );
        },
      ),
    );
  }
}
