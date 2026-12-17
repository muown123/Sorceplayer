import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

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
              decoration: const InputDecoration(labelText: '名称（可空，自动取源名）'),
            ),
            TextField(
              controller: urlCtl,
              decoration: InputDecoration(
                labelText: hint,
                suffixIcon: TextButton(
                  onPressed: () async {
                    final data =
                        await Clipboard.getData(Clipboard.kTextPlain);
                    final text = data?.text?.trim() ?? '';
                    if (text.isEmpty) return;
                    urlCtl.text = text;
                    urlCtl.selection = TextSelection.collapsed(
                        offset: urlCtl.text.length);
                  },
                  child: const Text('粘贴'),
                ),
              ),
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

  String _normKey(String url) => url.startsWith('file://')
      ? url.trim().toLowerCase()
      : TvBox.normalizeUrl(url).trim().toLowerCase();

  /// 重复导入提示：只问是否覆盖（覆盖 / 取消），不重复导入。
  /// 返回 true 表示覆盖，false/null 表示取消。
  Future<bool?> _askDuplicate(Subscription existing) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('该订阅已存在'),
        content: Text('「${existing.name}」已经导入过了，链接相同。是否覆盖？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('覆盖')),
        ],
      ),
    );
  }

  /// 名称留空（=链接）时自动取源的默认名字作备注。
  Future<Subscription> _withAutoName(Subscription sub) async {
    if (sub.name != sub.url) return sub;
    final n = await TvBox.suggestName(sub.url);
    return Subscription(name: n, url: sub.url);
  }

  Future<void> _addSubscription() async {
    var sub = await _askSource('添加 JSON 订阅', '订阅链接（TVBox 格式）');
    if (sub == null) return;
    sub = await _withAutoName(sub);
    final key = _normKey(sub.url);
    final idx = _subs.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite = await _askDuplicate(_subs[idx]);
      if (overwrite != true) return;
      // 覆盖：更新已有条目的名称/链接并重新打开刷新。
      setState(() => _subs = [..._subs]..[idx] = sub);
      await Store.saveSubscriptions(_subs);
      await _openSubscription(sub);
      return;
    }
    setState(() => _subs = [..._subs, sub]);
    await Store.saveSubscriptions(_subs);
  }

  /// 添加源菜单：订阅链接 / 导入 py 文件 / py 文件链接。
  Future<void> _showAddMenu() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('添加订阅链接'),
              subtitle: const Text('TVBox / HG / iDuanju 等订阅链接'),
              onTap: () => Navigator.pop(ctx, 'sub'),
            ),
            ListTile(
              leading: const Icon(Icons.file_upload_outlined),
              title: const Text('导入 py 文件'),
              subtitle: const Text('从文件 App 选择 .py 源文件'),
              onTap: () => Navigator.pop(ctx, 'pyfile'),
            ),
            ListTile(
              leading: const Icon(Icons.code),
              title: const Text('py 文件链接'),
              subtitle: const Text('链接以 .py 结尾可直接添加，无需订阅'),
              onTap: () => Navigator.pop(ctx, 'pylink'),
            ),
          ],
        ),
      ),
    );
    if (v == 'sub') await _addSubscription();
    if (v == 'pyfile') await _importPyFile();
    if (v == 'pylink') await _addPyLink();
  }

  Future<void> _saveSub(Subscription sub) async {
    final key = _normKey(sub.url);
    final idx = _subs.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite = await _askDuplicate(_subs[idx]);
      if (overwrite != true) return;
      setState(() => _subs = [..._subs]..[idx] = sub);
    } else {
      setState(() => _subs = [..._subs, sub]);
    }
    await Store.saveSubscriptions(_subs);
  }

  /// 导入本地 .py 文件：复制到 App 文档目录 py_sources/，以 file:// 建站。
  Future<void> _importPyFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['py'],
      withData: true,
    );
    final f = result?.files.single;
    if (f == null) return;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/py_sources');
      await dir.create(recursive: true);
      final dest = File('${dir.path}/${f.name}');
      if (f.bytes != null) {
        await dest.writeAsBytes(f.bytes!, flush: true);
      } else if (f.path != null) {
        await File(f.path!).copy(dest.path);
      } else {
        throw Exception('无法读取所选文件');
      }
      final name = f.name.replaceAll(RegExp(r'\.py$', caseSensitive: false), '');
      await _saveSub(Subscription(name: name, url: dest.uri.toString()));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已导入 py 源「$name」，点开即可使用')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导入 py 文件失败：$e')),
      );
    }
  }

  /// py 文件链接：以 .py 结尾（可带 ?query）的链接直接添加为一个站。
  Future<void> _addPyLink() async {
    var sub = await _askSource('添加 py 文件链接', '以 .py 结尾的链接');
    if (sub == null) return;
    sub = await _withAutoName(sub);
    final path = Uri.tryParse(TvBox.normalizeUrl(sub.url))?.path ?? '';
    if (!path.toLowerCase().endsWith('.py')) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('链接不是以 .py 结尾，请检查；订阅链接请用「添加订阅链接」')),
      );
      return;
    }
    await _saveSub(sub);
  }

  Future<void> _addLive() async {
    var live = await _askSource('添加直播源', 'M3U / TXT 链接');
    if (live == null) return;
    live = await _withAutoName(live);
    final key = _normKey(live.url);
    final idx = _lives.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite = await _askDuplicate(_lives[idx]);
      if (overwrite != true) return;
      setState(() => _lives = [..._lives]..[idx] = live);
      await Store.saveLiveSources(_lives);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => LivePage(source: live)),
      );
      return;
    }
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

  /// 长按订阅/直播源条目：复制链接到剪贴板。
  Future<void> _copyLink(Subscription sub) async {
    await Clipboard.setData(ClipboardData(text: sub.url));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('链接已复制')),
    );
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
                        onPressed: _showAddMenu,
                        icon: const Icon(Icons.add)),
                  ],
                ),
                if (_subs.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text('暂无订阅，点右上角 + 添加订阅链接，或导入 py 文件'),
                  ),
                for (var i = 0; i < _subs.length; i++)
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.rss_feed),
                      title: Text(_subs[i].name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(_subs[i].url.startsWith('file://') ? '本地 py 文件' : _subs[i].url,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: PopupMenuButton<String>(
                        icon: const Icon(Icons.more_vert),
                        onSelected: (v) async {
                          if (v == 'copy') {
                            await _copyLink(_subs[i]);
                          } else if (v == 'refresh') {
                            await _openSubscription(_subs[i]);
                          } else if (v == 'delete') {
                            setState(() => _subs = [..._subs]..removeAt(i));
                            await Store.saveSubscriptions(_subs);
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'copy', child: Text('复制链接')),
                          PopupMenuItem(value: 'refresh', child: Text('刷新订阅')),
                          PopupMenuItem(value: 'delete', child: Text('删除')),
                        ],
                      ),
                      onTap: () => _openSubscription(_subs[i]),
                      onLongPress: () => _copyLink(_subs[i]),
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
                      trailing: PopupMenuButton<String>(
                        icon: const Icon(Icons.more_vert),
                        onSelected: (v) async {
                          if (v == 'copy') {
                            await _copyLink(_lives[i]);
                          } else if (v == 'delete') {
                            setState(() => _lives = [..._lives]..removeAt(i));
                            await Store.saveLiveSources(_lives);
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'copy', child: Text('复制链接')),
                          PopupMenuItem(value: 'delete', child: Text('删除')),
                        ],
                      ),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => LivePage(source: _lives[i])),
                      ),
                      onLongPress: () => _copyLink(_lives[i]),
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
                site.type == 7 ? 'iDuanju 插件源' : (site.type == 3 ? _spiderLabel(site) : 'CMS 源')),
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
