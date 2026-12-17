import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'detail_page.dart';
import 'live_page.dart';
import 'settings_page.dart';
import 'player_page.dart';
import 'search_page.dart';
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
  List<Favorite> _favorites = [];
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
    final favorites = await Store.loadFavorites();
    if (!mounted) return;
    setState(() {
      _subs = subs;
      _lives = lives;
      _history = history;
      _favorites = favorites;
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
    final asked = await _askSource('添加 JSON 订阅', '订阅链接（TVBox 格式）');
    if (asked == null) return;
    var sub = await _withAutoName(asked);
    final key = _normKey(sub.url);
    final idx = _subs.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite = await _askDuplicate(_subs[idx]);
      if (overwrite != true) return;
      // 覆盖：更新已有条目的名称/链接并重新打开刷新。
      sub = sub.copyWith(pinned: _subs[idx].pinned, enabled: _subs[idx].enabled);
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
      setState(() => _subs = [..._subs]
        ..[idx] = sub.copyWith(pinned: _subs[idx].pinned, enabled: _subs[idx].enabled));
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
    final asked = await _askSource('添加 py 文件链接', '以 .py 结尾的链接');
    if (asked == null) return;
    var sub = await _withAutoName(asked);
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
    final asked = await _askSource('添加直播源', 'M3U / TXT 链接');
    if (asked == null) return;
    var live = await _withAutoName(asked);
    final key = _normKey(live.url);
    final idx = _lives.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite = await _askDuplicate(_lives[idx]);
      if (overwrite != true) return;
      live = live.copyWith(pinned: _lives[idx].pinned, enabled: _lives[idx].enabled);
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

  /// 显示顺序：置顶在前，其余保持手动排序；禁用不改变顺序只灰显。
  List<int> _order(List<Subscription> list) {
    final idx = List.generate(list.length, (i) => i);
    idx.sort((a, b) {
      final pa = list[a].pinned ? 0 : 1;
      final pb = list[b].pinned ? 0 : 1;
      return pa != pb ? pa - pb : a - b;
    });
    return idx;
  }

  /// 源管理菜单动作：置顶/上移/下移/启用禁用，作用于订阅或直播源列表。
  Future<void> _manageSource(
      List<Subscription> list, int i, String action, bool isLive) async {
    final next = [...list];
    switch (action) {
      case 'pin':
        next[i] = next[i].copyWith(pinned: !next[i].pinned);
      case 'toggle':
        next[i] = next[i].copyWith(enabled: !next[i].enabled);
      case 'up':
        if (i == 0) return;
        next.insert(i - 1, next.removeAt(i));
      case 'down':
        if (i >= next.length - 1) return;
        next.insert(i + 1, next.removeAt(i));
      default:
        return;
    }
    setState(() {
      if (isLive) {
        _lives = next;
      } else {
        _subs = next;
      }
    });
    if (isLive) {
      await Store.saveLiveSources(next);
    } else {
      await Store.saveSubscriptions(next);
    }
  }

  List<PopupMenuEntry<String>> _manageItems(Subscription sub) => [
        PopupMenuItem(
            value: 'pin', child: Text(sub.pinned ? '取消置顶' : '置顶')),
        const PopupMenuItem(value: 'up', child: Text('上移')),
        const PopupMenuItem(value: 'down', child: Text('下移')),
        PopupMenuItem(
            value: 'toggle', child: Text(sub.enabled ? '禁用' : '启用')),
      ];

  void _disabledToast() {
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该源已禁用，在右侧菜单里启用')));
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
      appBar: AppBar(
        title: const Text('Sorce'),
        actions: [
          IconButton(
            tooltip: '聚合搜索',
            icon: const Icon(Icons.search),
            onPressed: () async {
              await Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const SearchPage()));
              await _load();
            },
          ),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () async {
              await Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const SettingsPage()));
              await _load();
            },
          ),
        ],
      ),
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
                if (_favorites.isNotEmpty) ...[
                  Text('收藏/追剧',
                      style: Theme.of(context).textTheme.titleLarge),
                  const SizedBox(height: 8),
                  for (final f in _favorites)
                    Card(
                      child: ListTile(
                        leading: f.pic.isEmpty
                            ? const Icon(Icons.star, color: Colors.amber)
                            : ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: Image.network(f.pic,
                                    width: 40,
                                    height: 56,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, __, ___) => const Icon(
                                        Icons.star,
                                        color: Colors.amber)),
                              ),
                        title: Text(f.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            [f.site.name, if (f.remarks.isNotEmpty) f.remarks]
                                .join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        trailing: IconButton(
                          tooltip: '取消收藏',
                          icon: const Icon(Icons.star, color: Colors.amber),
                          onPressed: () async {
                            await Store.removeFavorite(f.key);
                            await _load();
                          },
                        ),
                        onTap: () async {
                          await Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) =>
                                  DetailPage(site: f.site, vod: f.toVod()),
                            ),
                          );
                          await _load();
                        },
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
                for (final i in _order(_subs))
                  Card(
                    child: ListTile(
                      leading: Icon(
                          _subs[i].pinned
                              ? Icons.push_pin
                              : Icons.rss_feed,
                          color: _subs[i].enabled ? null : Colors.grey),
                      title: Text(_subs[i].name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                          !_subs[i].enabled
                              ? '已禁用'
                              : (_subs[i].url.startsWith('file://')
                                  ? '本地 py 文件'
                                  : _subs[i].url),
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
                          } else {
                            await _manageSource(_subs, i, v, false);
                          }
                        },
                        itemBuilder: (_) => [
                          const PopupMenuItem(
                              value: 'copy', child: Text('复制链接')),
                          const PopupMenuItem(
                              value: 'refresh', child: Text('刷新订阅')),
                          ..._manageItems(_subs[i]),
                          const PopupMenuItem(
                              value: 'delete', child: Text('删除')),
                        ],
                      ),
                      onTap: () => _subs[i].enabled
                          ? _openSubscription(_subs[i])
                          : _disabledToast(),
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
                for (final i in _order(_lives))
                  Card(
                    child: ListTile(
                      leading: Icon(
                          _lives[i].pinned
                              ? Icons.push_pin
                              : Icons.live_tv,
                          color: _lives[i].enabled ? null : Colors.grey),
                      title: Text(_lives[i].name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(_lives[i].enabled ? _lives[i].url : '已禁用',
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: PopupMenuButton<String>(
                        icon: const Icon(Icons.more_vert),
                        onSelected: (v) async {
                          if (v == 'copy') {
                            await _copyLink(_lives[i]);
                          } else if (v == 'delete') {
                            setState(() => _lives = [..._lives]..removeAt(i));
                            await Store.saveLiveSources(_lives);
                          } else {
                            await _manageSource(_lives, i, v, true);
                          }
                        },
                        itemBuilder: (_) => [
                          const PopupMenuItem(
                              value: 'copy', child: Text('复制链接')),
                          ..._manageItems(_lives[i]),
                          const PopupMenuItem(
                              value: 'delete', child: Text('删除')),
                        ],
                      ),
                      onTap: () => _lives[i].enabled
                          ? Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) =>
                                      LivePage(source: _lives[i])),
                            )
                          : _disabledToast(),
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

class _SiteListPage extends StatefulWidget {
  final Subscription sub;
  final List<Site> sites;
  const _SiteListPage({required this.sub, required this.sites});

  @override
  State<_SiteListPage> createState() => _SiteListPageState();
}

class _CheckResult {
  final bool ok;
  final String msg;
  const _CheckResult(this.ok, this.msg);
}

class _SiteListPageState extends State<_SiteListPage> {
  final Map<int, _CheckResult> _results = {};
  Map<String, ({bool pinned, bool enabled})> _prefs = {};

  ({bool pinned, bool enabled}) _pref(Site site) =>
      _prefs[Store.sitePrefKey(widget.sub.url, site)] ??
      (pinned: false, enabled: true);

  /// 显示顺序：置顶在前、禁用沉底，其余保持订阅原序。
  List<int> get _order {
    final idx = List.generate(widget.sites.length, (i) => i);
    int rank(int i) {
      final p = _pref(widget.sites[i]);
      return !p.enabled ? 2 : (p.pinned ? 0 : 1);
    }

    idx.sort((a, b) {
      final d = rank(a) - rank(b);
      return d != 0 ? d : a - b;
    });
    return idx;
  }

  @override
  void initState() {
    super.initState();
    Store.loadSitePrefs().then((v) {
      if (mounted) setState(() => _prefs = v);
    });
  }

  Future<void> _togglePref(Site site, String action) async {
    final cur = _pref(site);
    final next = action == 'pin'
        ? (pinned: !cur.pinned, enabled: cur.enabled)
        : (pinned: cur.pinned, enabled: !cur.enabled);
    final key = Store.sitePrefKey(widget.sub.url, site);
    setState(() => _prefs = {..._prefs, key: next});
    await Store.saveSitePref(key, next);
  }
  bool _checking = false;
  bool _cancel = false;
  int _done = 0;

  Future<void> _checkAll() async {
    setState(() {
      _checking = true;
      _cancel = false;
      _done = 0;
      _results.clear();
    });
    for (var i = 0; i < widget.sites.length; i++) {
      if (_cancel || !mounted) break;
      final site = widget.sites[i];
      if (!_pref(site).enabled) {
        _results[i] = const _CheckResult(false, '已禁用 · 跳过检测');
        if (!mounted) return;
        setState(() => _done = i + 1);
        continue;
      }
      final sw = Stopwatch()..start();
      try {
        final spider = spiderFor(site);
        final (cats, vods) = spider != null
            ? await spider.home().timeout(const Duration(seconds: 20))
            : await TvBox.home(site).timeout(const Duration(seconds: 20));
        sw.stop();
        final ok = cats.isNotEmpty || vods.isNotEmpty;
        _results[i] = _CheckResult(
            ok, ok ? '可用 · ${sw.elapsedMilliseconds}ms' : '失效 · 无内容');
      } catch (e) {
        sw.stop();
        var msg = '$e'.replaceAll('Exception: ', '');
        if (msg.length > 60) msg = '${msg.substring(0, 60)}…';
        _results[i] = _CheckResult(false, '失效 · $msg');
      }
      if (!mounted) return;
      setState(() => _done = i + 1);
    }
    if (!mounted) return;
    setState(() => _checking = false);
    final okCount = _results.values.where((r) => r.ok).length;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_cancel
            ? '检测已取消：已测 $_done/${widget.sites.length}，可用 $okCount'
            : '检测完成：可用 $okCount / ${widget.sites.length}')));
  }

  @override
  Widget build(BuildContext context) {
    final sites = widget.sites;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.sub.name),
        actions: [
          if (_checking)
            TextButton(
              onPressed: () => setState(() => _cancel = true),
              child: const Text('取消检测'),
            )
          else
            TextButton.icon(
              onPressed: _checkAll,
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('检测'),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_checking || _results.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(
                      value: sites.isEmpty ? null : _done / sites.length),
                  const SizedBox(height: 6),
                  Text(_checking
                      ? '检测中 $_done/${sites.length}…'
                      : '可用 ${_results.values.where((r) => r.ok).length} · 失效 ${_results.values.where((r) => !r.ok).length} / 共 ${sites.length}'),
                ],
              ),
            ),
          Expanded(
            child: ListView.builder(
              itemCount: sites.length,
              itemBuilder: (ctx, pos) {
                final i = _order[pos];
                final site = sites[i];
                final pref = _pref(site);
                final r = _results[i];
                return ListTile(
                  leading: Icon(
                    r != null
                        ? (r.ok ? Icons.check_circle : Icons.cancel)
                        : (pref.pinned
                            ? Icons.push_pin
                            : Icons.movie_outlined),
                    color: r != null
                        ? (r.ok ? Colors.green : Colors.red)
                        : (pref.enabled ? null : Colors.grey),
                  ),
                  title: Text(site.name),
                  subtitle: Text(r?.msg ??
                      (!pref.enabled
                          ? '已禁用'
                          : (site.type == 7
                          ? 'iDuanju 插件源'
                          : (site.type == 3
                              ? _spiderLabel(site)
                              : 'CMS 源')))),
                  trailing: _checking && r == null && i == _done
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert),
                          onSelected: (v) => _togglePref(site, v),
                          itemBuilder: (_) => [
                            PopupMenuItem(
                                value: 'pin',
                                child: Text(pref.pinned ? '取消置顶' : '置顶')),
                            PopupMenuItem(
                                value: 'toggle',
                                child: Text(pref.enabled ? '禁用' : '启用')),
                          ],
                        ),
                  onTap: () => pref.enabled
                      ? Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => SitePage(site: site)),
                        )
                      : ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                              content: Text('该站点已禁用，在右侧菜单里启用'))),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
