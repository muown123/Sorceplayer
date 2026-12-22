import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart'
    show FilePickerResult, FileType, PlatformFile;
import 'package:flutter/material.dart';
import '../widgets/responsive.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/option_sheet.dart';
import '../widgets/swipe_delete.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import '../services/deep_link.dart';
import '../services/file_pick.dart';
import '../services/source_router.dart';
import '../services/source_check.dart';
import '../services/source_check_schedule.dart';
import '../services/store.dart';
import '../services/media_sources.dart';
import '../services/source_detect.dart';
import '../services/zip_import.dart';
import '../services/tvbox.dart';
import '../services/jar_hint.dart';
import '../services/local_files.dart';
import '../services/link_extract.dart';
import 'audiobook_page.dart';
import 'detail_page.dart';
import 'group_picker.dart';
import 'html_page.dart';
import 'live_page.dart';
import 'local_media_page.dart';
import 'media_pages.dart';
import 'name_remark_dialog.dart';
import 'settings_page.dart';
import 'source_config_page.dart';
import '../services/source_config.dart';
import '../services/source_overview.dart';
import 'player_page.dart';
import 'scan_page.dart';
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
  List<SourceGroup> _groups = [];
  List<WatchHistory> _history = [];
  List<Favorite> _favorites = [];
  bool _loading = true;

  // 批量导入状态：quiet 时逐个提示不弹、最后汇总；
  // overwriteAll 为用户在重复弹窗选的「全部覆盖/全部跳过」；
  // approvedOverwrite 是写文件前已确认覆盖的条目，保存时不再重复问。
  bool _batchQuiet = false;
  bool? _batchOverwriteAll;
  final Set<String> _approvedOverwrite = {};
  String _lastToast = '';

  @override
  void initState() {
    super.initState();
    _load();
    // sorce:// 专用链接添加源后刷新列表（本页 IndexedStack 保活）
    DeepLink.revision.addListener(_onDeepLinkAdded);
  }

  void _onDeepLinkAdded() => _load();

  @override
  void dispose() {
    DeepLink.revision.removeListener(_onDeepLinkAdded);
    super.dispose();
  }

  Future<void> _load() async {
    // Emby 独立分类：先迁移旧订阅里的服务器（搬走不丢），
    // 点播源列表不再出现 Emby/Jellyfin。
    await Store.loadEmbyServers();
    // 五路本地读取并行，不再串行等盘
    final loaded = await Future.wait<dynamic>([
      Store.loadSubscriptions(),
      Store.loadLiveSources(),
      Store.loadHistory(),
      Store.loadFavorites(),
      _loadExtra(),
    ]);
    final subs = loaded[0] as List<Subscription>;
    final lives = loaded[1] as List<Subscription>;
    final history = loaded[2] as List<WatchHistory>;
    final favorites = loaded[3] as List<Favorite>;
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
    var group = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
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
              keyboardType: TextInputType.multiline,
              minLines: 1,
              maxLines: 5,
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.folder_outlined),
              title: const Text('分组'),
              subtitle: Text(group.isEmpty ? '未分组' : group),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                final picked = await pickGroup(ctx, current: group);
                if (picked != null) setLocal(() => group = picked);
              },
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
      ),
    );
    if (ok != true || urlCtl.text.trim().isEmpty) return null;
    final url = urlCtl.text.trim();
    return Subscription(
      name: nameCtl.text.trim().isEmpty ? url : nameCtl.text.trim(),
      url: url,
      group: group,
      userNamed: nameCtl.text.trim().isNotEmpty,
    );
  }

  String _normKey(String url) => LocalFiles.isLocalRef(url)
      ? LocalFiles.storedRef(url).trim().toLowerCase()
      : TvBox.normalizeUrl(url).trim().toLowerCase();

  /// 重复导入提示：只问是否覆盖（覆盖 / 取消），不重复导入。
  /// 批量导入时多「全部覆盖 / 全部跳过」，选一次后面不再逐个问。
  /// 返回 true 表示覆盖，false/null 表示取消。
  Future<bool?> _askDuplicate(Subscription existing,
      {String? newVersion}) async {
    if (_approvedOverwrite.contains(_normKey(existing.url))) return true;
    if (_batchQuiet && _batchOverwriteAll != null) {
      return _batchOverwriteAll;
    }
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('该订阅已存在'),
        content: Text(
            '「${existing.name}」已经导入过了，链接相同。${TvBox.versionLine(existing.version, newVersion)}是否覆盖更新？'),
        actions: [
          if (_batchQuiet)
            TextButton(
                onPressed: () {
                  _batchOverwriteAll = false;
                  Navigator.pop(ctx, false);
                },
                child: const Text('全部跳过')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(_batchQuiet ? '跳过' : '取消')),
          if (_batchQuiet)
            TextButton(
                onPressed: () {
                  _batchOverwriteAll = true;
                  Navigator.pop(ctx, true);
                },
                child: const Text('全部覆盖')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('覆盖')),
        ],
      ),
    );
  }

  /// 名称留空（=链接）时自动取源的默认名字作备注。
  Future<Subscription> _withAutoName(Subscription sub) async {
    var out = sub;
    if (!out.userNamed && out.name == out.url) {
      out = out.copyWith(name: await TvBox.suggestName(out.url));
    }
    if (out.version.isEmpty) {
      final v = await TvBox.fetchVersion(out.url);
      if (v != null) out = out.copyWith(version: v);
    }
    return out;
  }

  /// 一个入口粘贴任意链接：拉原文识别格式后分流——
  /// 媒体类（音乐/漫画/小说/听书）进对应分类，直播类
  /// （M3U/TXT/AngelLive）进直播源，其余（TVBox/HG/iDuanju/
  /// Rex/py/js/AList/RSS）进点播订阅。识别/拉取失败时按
  /// 后缀兜底（.py/.m3u），再不行走原订阅流程不阻断添加。
  Future<void> _addSubscription() async {
    final asked = await _askSource(
        '添加来源', '粘贴链接，可一次多个（换行/空格/逗号分隔，或名称+链接）');
    if (asked == null) return;
    final extracted = LinkExtract.extract(asked.url);
    if (extracted.links.length <= 1) {
      final link = extracted.links.isEmpty ? null : extracted.links.single;
      await _addOneSource(link == null
          ? asked
          : asked.copyWith(
              url: link.url,
              name: asked.userNamed
                  ? asked.name
                  : (link.name.isNotEmpty ? link.name : link.url),
              userNamed: asked.userNamed || link.name.isNotEmpty));
      return;
    }
    // 批量：逐个识别导入，重复只问是否覆盖（可全部覆盖/全部跳过），
    // 逐个提示静默，最后汇总成功/重复跳过/失败及原因。
    _batchQuiet = true;
    _batchOverwriteAll = null;
    final progress = ValueNotifier<String>('准备导入…');
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('批量导入'),
        content: ValueListenableBuilder<String>(
          valueListenable: progress,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Text(v, maxLines: 2, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
      ),
    );
    final outcomes = <(String, String, String)>[];
    try {
      for (var i = 0; i < extracted.links.length; i++) {
        final link = extracted.links[i];
        progress.value =
            '正在导入 ${i + 1}/${extracted.links.length}：${link.name.isNotEmpty ? link.name : link.url}';
        final (status, detail) = await _addOneSource(Subscription(
          name: link.name.isNotEmpty ? link.name : link.url,
          url: link.url,
          group: asked.group,
          userNamed: link.name.isNotEmpty,
        ));
        outcomes.add((
          link.name.isNotEmpty ? link.name : link.url,
          status,
          detail,
        ));
        if (!mounted) break;
      }
      // 输入内重复链接不重复导入，计入跳过并说明
      for (var i = 0; i < extracted.duplicateCount; i++) {
        outcomes.add(('重复链接', 'skipped', '粘贴内容里重复，未重复导入'));
      }
    } finally {
      _batchQuiet = false;
      _batchOverwriteAll = null;
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      progress.dispose();
    }
    await _load();
    if (!mounted) return;
    await _showImportSummary(outcomes);
  }

  /// 导入单个链接，返回 (状态, 说明)：added/updated/skipped/failed。
  Future<(String, String)> _addOneSource(Subscription asked) async {
    final lowerPath =
        (Uri.tryParse(TvBox.normalizeUrl(asked.url))?.path ?? '')
            .toLowerCase();
    if (lowerPath.endsWith('.db') || lowerPath.endsWith('.sqlite')) {
      // SQLite 是二进制：下载到本地再作本地源库打开
      try {
        final docs = await getApplicationDocumentsDirectory();
        final dir = Directory('${docs.path}/imported_files');
        await dir.create(recursive: true);
        final fileName = lowerPath.split('/').last;
        final dest = File('${dir.path}/$fileName');
        final client = HttpClient();
        try {
          final req = await client
              .getUrl(Uri.parse(TvBox.normalizeUrl(asked.url)));
          final resp = await req.close();
          if (resp.statusCode != 200) {
            throw Exception('HTTP ${resp.statusCode}');
          }
          await resp.pipe(dest.openWrite());
        } finally {
          client.close(force: true);
        }
        final status = await _saveSub(Subscription(
          name: asked.userNamed
              ? asked.name
              : fileName.replaceAll(
                  RegExp(r'\.(db|sqlite)$', caseSensitive: false), ''),
          url: 'imported_files/$fileName',
          group: asked.group,
          userNamed: asked.userNamed,
        ));
        await _load();
        _toast('已导入 SQLite 本地源库');
        return (status, status == 'skipped' ? '已存在，未覆盖' : '');
      } catch (e) {
        _toast('源库下载失败：$e');
        return ('failed', '源库下载失败：$e');
      }
    }
    var fetchError = '';
    try {
      final text = await MediaSources.fetchText(asked.url);
      final detected = SourceDetect.detect(text, fileName: asked.url);
      final mediaKind = switch (detected.target) {
        'music' => MediaKind.music,
        'comic' => MediaKind.comic,
        'novel' => MediaKind.novel,
        'audiobook' => MediaKind.audiobook,
        _ => null,
      };
      if (mediaKind != null && detected.format != 'unknown') {
        final entry = MediaSourceEntry(
          kind: mediaKind,
          name: asked.userNamed
              ? asked.name
              : MediaSources.suggestName(asked.url, text, detected.format),
          origin: asked.url,
          format: detected.format,
          addedAtMs: DateTime.now().millisecondsSinceEpoch,
          group: asked.group,
          userNamed: asked.userNamed,
        );
        final entries = await MediaSources.load(mediaKind);
        final oldIdx = entries.indexWhere((e) => e.origin == entry.origin);
        if (oldIdx >= 0) {
          final overwrite = await _askDuplicate(Subscription(
              name: entries[oldIdx].name, url: entries[oldIdx].origin));
          if (overwrite != true) return ('skipped', '已存在，未覆盖');
          final old = entries[oldIdx];
          entries[oldIdx] = entry.copyWith(
              group: old.group,
              remark: old.remark,
              name: old.userNamed ? old.name : entry.name,
              userNamed: old.userNamed,
              pinned: old.pinned,
              enabled: old.enabled);
        } else {
          entries.add(entry);
        }
        await MediaSources.save(mediaKind, entries);
        MediaSources.invalidateCaches();
        await _load();
        _toast('已导入${detected.label}「${entry.name}」，到「${mediaKind.label}」页使用');
        return (oldIdx >= 0 ? 'updated' : 'added',
            oldIdx >= 0 ? '已覆盖更新' : '已导入${detected.label}');
      }
      if (detected.isEncrypted) {
        // 确凿加密（文件头/.webox.enc/.sjs）：按实际种类说清，
        // 添加时就拦，不存进去点开才报错。
        _toast(detected.encryptedMessage);
        return ('failed', detected.encryptedMessage);
      }
      if (detected.format == 'rex' && !asked.userNamed) {
        // Rex 明文模块链接：用 WidgetMetadata.title 自动命名
        final title = RegExp(r'title\s*:\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(text)
            ?.group(1);
        if (title != null && title.isNotEmpty) {
          final status = await _saveSub(asked.copyWith(name: title));
          await _load();
          _toast('已添加 Rex 模块「$title」');
          return (status, status == 'skipped' ? '已存在，未覆盖' : '');
        }
      }
      if (detected.target == 'live') {
        final status = await _saveLive(asked);
        _toast('已导入${detected.label}，到直播源打开');
        return (status, status == 'skipped' ? '已存在，未覆盖' : '已导入${detected.label}');
      }
    } catch (e) {
      // 拉取/识别失败按后缀兜底，再不行走原订阅流程不阻断添加，
      // 但汇总里如实标注拉取失败原因，不冒充识别成功。
      fetchError = '$e'.replaceFirst('Exception: ', '');
      if (lowerPath.endsWith('.m3u')) {
        final status = await _saveLive(asked);
        return (status, status == 'skipped' ? '已存在，未覆盖' : '');
      }
    }
    var sub = await _withAutoName(asked);
    final key = _normKey(sub.url);
    final idx = _subs.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite =
          await _askDuplicate(_subs[idx], newVersion: sub.version);
      if (overwrite != true) return ('skipped', '已存在，未覆盖');
      sub = sub.copyWith(
          pinned: _subs[idx].pinned,
          enabled: _subs[idx].enabled,
          group: _subs[idx].group,
          remark: _subs[idx].remark,
          name: _subs[idx].userNamed ? _subs[idx].name : sub.name,
          userNamed: _subs[idx].userNamed || sub.userNamed);
      setState(() => _subs = [..._subs]..[idx] = sub);
      await Store.saveSubscriptions(_subs);
      await TvBox.invalidateCache(sub.url);
      _showUpdatedToast(sub);
      return ('updated', '已覆盖更新');
    }
    setState(() => _subs = [..._subs, sub]);
    await Store.saveSubscriptions(_subs);
    return ('added',
        fetchError.isEmpty ? '' : '拉取识别失败（$fetchError），已按订阅保存');
  }

  /// 添加源菜单：一个链接入口自动识别全格式分流 + 导入文件
  /// Emby/Jellyfin 不在这里添加，走底栏独立 Emby 分类。
  Future<void> _showAddMenu() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => OptionSheetBody(title: '添加来源', children: [
        OptionTile(
          icon: Icons.link,
          title: '添加链接',
          subtitle:
              '粘贴任意包含链接的内容自动识别：TVBox · M3U · Venera · Legado · LX Music · AList · AngelLive · RSS · 播客',
          onTap: () => Navigator.pop(ctx, 'sub'),
        ),
        OptionTile(
          icon: Icons.qr_code_scanner,
          title: '扫码添加',
          subtitle: '扫 sorce:// 专用链接或订阅链接二维码',
          onTap: () => Navigator.pop(ctx, 'scan'),
        ),
        OptionTile(
          icon: Icons.file_upload_outlined,
          title: '导入文件',
          subtitle: '.py/.js/.json/.m3u/.txt/.xml/.db/.zip 自动识别，可多选批量导入',
          onTap: () => Navigator.pop(ctx, 'pyfile'),
        ),
        OptionTile(
          icon: Icons.folder_open_outlined,
          title: '导入数据库文件夹',
          subtitle: 'AiniPlayer 式：文件夹里放 .db 库，设置即用',
          onTap: () => Navigator.pop(ctx, 'dbfolder'),
        ),
        OptionTile(
          icon: Icons.language_outlined,
          title: '打开网页 / HTML',
          subtitle: '粘贴网页链接在 App 内浏览，可提取视频/图片',
          onTap: () => Navigator.pop(ctx, 'html'),
        ),
      ]),
    );
    if (v == 'sub') await _addSubscription();
    if (v == 'scan' && mounted) {
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => const ScanPage()));
    }
    if (v == 'pyfile') await _importFile();
    if (v == 'dbfolder') await _importDbFolder();
    if (v == 'html') {
      final asked = await _askSource('打开网页 / HTML', '粘贴网页链接');
      if (asked != null && mounted) {
        await Navigator.push(
            context,
            MaterialPageRoute(
                builder: (_) => HtmlPage(
                    title: asked.name, url: TvBox.normalizeUrl(asked.url))));
      }
    }
  }

  /// 返回 added / updated / skipped，批量导入靠它汇总。
  Future<String> _saveSub(Subscription sub) async {
    if (sub.version.isEmpty) {
      final v = await TvBox.fetchVersion(sub.url);
      if (v != null) sub = sub.copyWith(version: v);
    }
    final key = _normKey(sub.url);
    final idx = _subs.indexWhere((s) => _normKey(s.url) == key);
    var updated = false;
    if (idx >= 0) {
      final overwrite =
          await _askDuplicate(_subs[idx], newVersion: sub.version);
      if (overwrite != true) return 'skipped';
      updated = true;
      setState(() => _subs = [..._subs]
        ..[idx] = sub.copyWith(
            pinned: _subs[idx].pinned,
            enabled: _subs[idx].enabled,
            group: _subs[idx].group,
            remark: _subs[idx].remark,
            name: _subs[idx].userNamed ? _subs[idx].name : sub.name,
            userNamed: _subs[idx].userNamed || sub.userNamed));
    } else {
      setState(() => _subs = [..._subs, sub]);
    }
    await Store.saveSubscriptions(_subs);
    if (updated) await TvBox.invalidateCache(sub.url);
    if (updated) _showUpdatedToast(_subs[idx]);
    return updated ? 'updated' : 'added';
  }

  void _toast(String msg) {
    _lastToast = msg;
    if (_batchQuiet) return;
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  /// 覆盖订阅后停留在列表页：下方小字提示 8 秒，
  /// 右边「进入」打开该订阅、「关闭」立即收起。
  void _showUpdatedToast(Subscription sub) {
    if (!mounted || _batchQuiet) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      duration: const Duration(seconds: 8),
      content: Row(children: [
        Expanded(
          child: Text(
            sub.version.isEmpty
                ? '这个订阅已更新'
                : '这个订阅已更新至 v${sub.version.replaceFirst(RegExp(r'^v', caseSensitive: false), '')}',
            style: const TextStyle(fontSize: 13),
          ),
        ),
        TextButton(
          onPressed: () {
            messenger.hideCurrentSnackBar();
            _openSubscription(sub, forceFresh: true);
          },
          child: const Text('进入'),
        ),
        TextButton(
          onPressed: messenger.hideCurrentSnackBar,
          child: const Text('关闭'),
        ),
      ]),
    ));
  }

  /// 移动到分组（订阅/直播）。
  Future<void> _moveToGroup(int i, bool isLive) async {
    final list = isLive ? _lives : _subs;
    final picked = await pickGroup(context, current: list[i].group);
    if (picked == null) return;
    final next = [...list]..[i] = list[i].copyWith(group: picked);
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
    await _load();
  }

  String _sizeText(int bytes) => bytes >= 1024 * 1024 * 1024
      ? '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB'
      : '${(bytes / 1024 / 1024).toStringAsFixed(0)} MB';

  /// 大库导入确认：1.1GB 级数据库复制/解压占双倍存储，先说清。
  Future<bool> _confirmLarge(int bytes, String what) async {
    if (bytes < 300 * 1024 * 1024) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('大文件导入'),
        content: Text('$what 约 ${_sizeText(bytes)}，导入会复制进 App '
            '占用相近存储空间（解压期间峰值更高）。确认手机剩余空间充足后继续。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('继续导入')),
        ],
      ),
    );
    return ok == true;
  }

  /// 带进度弹窗执行导入任务（progress 0~1，null 不确定进度）。
  Future<T> _withProgress<T>(
      String title, Future<T> Function(void Function(double?) report) task) async {
    final progress = ValueNotifier<double?>(null);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: ValueListenableBuilder<double?>(
          valueListenable: progress,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: v),
              const SizedBox(height: 12),
              Text(v == null ? '处理中…' : '${(v * 100).toStringAsFixed(0)}%'),
            ],
          ),
        ),
      ),
    );
    try {
      return await task((v) => progress.value = v);
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      progress.dispose();
    }
  }

  /// AiniPlayer 式数据库文件夹：选文件夹，里面 .db 即源库，
  /// 不复制文件（省存储）；iOS 外部文件夹权限重启后可能失效，
  /// 失效时打开报错、重新选一次即可，长期用建议导入 zip/db。
  Future<void> _importDbFolder() async {
    try {
      final dirPath = await FilePick.pickDirectory();
      if (dirPath == null || !mounted) return;
      var count = 0;
      await for (final e
          in Directory(dirPath).list(recursive: true, followLinks: false)) {
        if (e is File &&
            RegExp(r'\.(db|sqlite3?)$', caseSensitive: false)
                .hasMatch(e.path)) {
          count++;
        }
      }
      if (count == 0) {
        _toast('该文件夹里没有 .db 数据库文件');
        return;
      }
      final group = await pickGroup(context);
      if (group == null || !mounted) return;
      final name = dirPath
          .replaceAll(RegExp(r'/+$'), '')
          .split('/')
          .last;
      await _saveSub(Subscription(
        name: name.isEmpty ? '本地数据库' : name,
        url: Uri.directory(dirPath).toString(),
        group: group,
      ));
      await _load();
      _toast('已导入数据库文件夹「$name」（$count 个库）');
    } catch (e) {
      _toast('导入文件夹失败：$e');
    }
  }

  /// 导入文件（全格式，可多选批量）：.py/.js/.json/.m3u/.txt/.zip/.sjs
  /// 内容自动识别，按目标分流到点播/直播/音乐/漫画/小说/听书；
  /// 批量时分组只选一次、逐个导入、重复可全部覆盖/全部跳过，
  /// 最后汇总成功（新增/覆盖）/跳过/失败，不逐个弹提示。
  Future<void> _importFile() async {
    // withData:false —— 1.1GB 数据库 zip/db 不能整文件读进内存，
    // 大文件走路径流式复制/解压，小源文件才读字节识别。
    const exts = [
      'py', 'js', 'json', 'm3u', 'txt', 'xml', 'db', 'sqlite', 'sqlite3',
      'html', 'htm', 'zip', 'enc', 'sjs', 'opml'
    ];
    FilePickerResult? result;
    try {
      result = await FilePick.pick(
        type: FileType.custom,
        allowedExtensions: exts,
        withData: false,
        allowMultiple: true,
      );
    } catch (e) {
      _toast('$e'.replaceFirst('Exception: ', ''));
      return;
    }
    final files = result?.files ?? const <PlatformFile>[];
    if (files.isEmpty || !mounted) return;
    final totalSize = files.fold<int>(0, (a, f) => a + f.size);
    if (!await _confirmLarge(
        totalSize, files.length > 1 ? '所选 ${files.length} 个文件' : '该文件')) {
      return;
    }
    if (!mounted) return;
    final group = await pickGroup(context);
    if (group == null || !mounted) return;

    if (files.length == 1) {
      _lastToast = '';
      final (status, detail) = await _importOneFile(files.single, group);
      if (status == 'failed' && _lastToast.isEmpty) {
        _toast('导入文件失败：$detail');
      }
      return;
    }

    // 批量：进度弹窗 + 逐个导入（串行，避免并发写同一列表互相覆盖）
    _batchQuiet = true;
    _batchOverwriteAll = null;
    final progress = ValueNotifier<String>('准备导入…');
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('批量导入'),
        content: ValueListenableBuilder<String>(
          valueListenable: progress,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Text(v),
            ],
          ),
        ),
      ),
    );
    final outcomes = <(String, String, String)>[]; // 文件名, 状态, 说明
    try {
      for (var i = 0; i < files.length; i++) {
        final f = files[i];
        progress.value = '正在导入 ${i + 1}/${files.length}：「${f.name}」';
        final ext =
            f.name.contains('.') ? f.name.split('.').last.toLowerCase() : '';
        if (!exts.contains(ext)) {
          outcomes.add((f.name, 'failed', '不支持的格式 .$ext'));
          continue;
        }
        _lastToast = '';
        final (status, detail) = await _importOneFile(f, group);
        outcomes.add((f.name, status, detail));
        if (!mounted) break;
      }
    } finally {
      _batchQuiet = false;
      _batchOverwriteAll = null;
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      progress.dispose();
    }
    await _load();
    if (!mounted) return;
    await _showImportSummary(outcomes);
  }

  static String _importStatusLabel(String st) =>
      st == 'updated' ? '覆盖' : st == 'skipped' ? '跳过' : '失败';

  static String _importDetailSuffix(String d) => d.isEmpty ? '' : '：$d';

  /// 批量导入汇总：新增/覆盖更新/跳过/失败计数 + 非新增逐条说明。
  Future<void> _showImportSummary(
      List<(String, String, String)> outcomes) async {
    int count(String st) => outcomes.where((o) => o.$2 == st).length;
    final added = count('added');
    final updated = count('updated');
    final skipped = count('skipped');
    final failed = count('failed');
    final others = outcomes.where((o) => o.$2 != 'added').toList();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('批量导入完成'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('共 ${outcomes.length} 个：新增 $added'
                  '${updated > 0 ? '，覆盖更新 $updated' : ''}'
                  '${skipped > 0 ? '，跳过 $skipped' : ''}'
                  '${failed > 0 ? '，失败 $failed' : ''}'),
              if (others.isNotEmpty) ...[
                const SizedBox(height: 12),
                for (final o in others)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      '${_importStatusLabel(o.$2)}「${o.$1}」${_importDetailSuffix(o.$3)}',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          FilledButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('好')),
        ],
      ),
    );
  }

  /// 导入单个文件，返回 (状态, 说明)：added/updated/skipped/failed。
  Future<(String, String)> _importOneFile(
      PlatformFile f, String group) async {
    try {
      final lowerName = f.name.toLowerCase();
      final isDb = RegExp(r'\.(db|sqlite3?)$').hasMatch(lowerName);
      final isZip = lowerName.endsWith('.zip');
      if ((isDb || isZip) && f.path == null) {
        return ('failed', '无法读取所选文件路径');
      }

      if (isDb) {
        final url = 'imported_files/${f.name}';
        final idx = _subs.indexWhere((s) => _normKey(s.url) == _normKey(url));
        if (idx >= 0) {
          final overwrite = await _askDuplicate(_subs[idx]);
          if (overwrite != true) return ('skipped', '已存在，未覆盖');
          _approvedOverwrite.add(_normKey(url));
        }
        // 数据库流式复制进 App（不读内存），进度可见
        final docs = await getApplicationDocumentsDirectory();
        final dir = Directory('${docs.path}/imported_files');
        await dir.create(recursive: true);
        final dest = File('${dir.path}/${f.name}');
        await _withProgress('导入数据库', (report) async {
          final sink = dest.openWrite();
          var copied = 0;
          await for (final chunk in File(f.path!).openRead()) {
            sink.add(chunk);
            copied += chunk.length;
            if (f.size > 0) report(copied / f.size);
          }
          await sink.flush();
          await sink.close();
        });
        final status = await _saveSub(Subscription(
          name: f.name.replaceAll(
              RegExp(r'\.(db|sqlite3?)$', caseSensitive: false), ''),
          url: url,
          group: group,
        ));
        await _load();
        _toast('已导入 SQLite 本地源库「${f.name}」');
        return (status, status == 'updated' ? '本地源库已覆盖更新' : '');
      }

      if (isZip) {
        final zip = await _withProgress(
            '解压源包',
            (report) => ZipImport.extractFile(f.path!, f.name,
                onProgress: (done, total) =>
                    report(total == 0 ? null : done / total)));
        if (zip.format == 'sqlite') {
          final status = await _saveSub(Subscription(
            name: zip.name,
            url: '${LocalFiles.storedRef(zip.dir)}/',
            group: group,
          ));
          await _load();
          _toast('已导入数据库库「${zip.name}」（${zip.dbPaths.length} 个库）');
          return (status, status == 'updated' ? '数据库库已覆盖更新' : '');
        }
        if (zip.format == 'ctts') {
          final entry = MediaSourceEntry(
            kind: MediaKind.audiobook,
            name: zip.name,
            origin: '${LocalFiles.storedRef(zip.dir)}/',
            format: 'ctts',
            addedAtMs: DateTime.now().millisecondsSinceEpoch,
            version: zip.version,
            group: group,
          );
          final entries = await MediaSources.load(MediaKind.audiobook);
          final oldIdx = entries.indexWhere((e) => e.origin == entry.origin);
          if (oldIdx >= 0) {
            final old = entries[oldIdx];
            final overwrite = await _askDuplicate(
                Subscription(
                    name: old.name, url: old.origin, version: old.version),
                newVersion: zip.version);
            if (overwrite != true) return ('skipped', '已存在，未覆盖');
            entries.removeAt(oldIdx);
            entries.add(entry.copyWith(
                group: old.group,
                remark: old.remark,
                name: old.userNamed ? old.name : entry.name,
                userNamed: old.userNamed,
                pinned: old.pinned,
                enabled: old.enabled));
          } else {
            entries.add(entry);
          }
          await MediaSources.save(MediaKind.audiobook, entries);
          MediaSources.invalidateCaches();
          await _load();
          _toast('已导入听书插件「${zip.name}」，到「听书」页展开使用');
          return (oldIdx >= 0 ? 'updated' : 'added',
              oldIdx >= 0 ? '听书插件已覆盖更新' : '');
        }
        if (zip.format == 'cat') {
          final indexRel = zip.files.firstWhere(
              (e) => e.split('/').last == 'index.js',
              orElse: () => 'index.js');
          final sub = Subscription(
            name: '${zip.name}（猫源·引擎待接入）',
            url: '${LocalFiles.storedRef(zip.dir)}/$indexRel',
            group: group,
          );
          final status = await _saveSub(sub);
          await _load();
          _toast('已识别猫源并保存：猫源是 Node 服务端 bundle，'
              '当前版本引擎待接入，暂不能直接播放');
          return (status, '猫源引擎待接入');
        }
        if (zip.format == 'vod') {
          final status = await _saveSub(Subscription(
            name: zip.name,
            url: '${LocalFiles.storedRef(zip.dir)}/${zip.entry}',
            group: group,
          ));
          await _load();
          _toast('已导入 TVBox 源包「${zip.name}」');
          return (status, status == 'updated' ? '源包已覆盖更新' : '');
        }
        // 普通 zip：取包内第一个源文件按内容识别
        final inner = zip.files.firstWhere(
            (e) => RegExp(r'\.(py|js|json|m3u|txt|xml|sjs)$',
                caseSensitive: false)
                .hasMatch(e),
            orElse: () => '');
        if (inner.isEmpty) {
          _toast('zip 里没有可识别的源文件（py/js/json/m3u/txt/sjs）');
          return ('failed', 'zip 里没有可识别的源文件');
        }
        final innerBytes = await File('${zip.dir}/$inner').readAsBytes();
        return _importBytes(inner.split('/').last, innerBytes, group);
      }
      final bytes = f.bytes ??
          (f.path != null ? await File(f.path!).readAsBytes() : null);
      if (bytes == null) return ('failed', '无法读取所选文件');
      return _importBytes(f.name, bytes, group);
    } catch (e) {
      return ('failed', '$e'.replaceFirst('Exception: ', ''));
    }
  }

  /// 按内容识别单个源文件并路由保存，返回 (状态, 说明)。
  /// 重复条目在写文件前先问覆盖，跳过时旧文件不被破坏。
  Future<(String, String)> _importBytes(
      String fileName, List<int> bytes, String group) async {
    final text = utf8.decode(bytes, allowMalformed: true);
    final detected = SourceDetect.detect(text, fileName: fileName);
    if (detected.isEncrypted) {
      _toast(detected.encryptedMessage);
      return ('failed', '${detected.label}，无法解密');
    }
    if (detected.format == 'unknown') {
      _toast('识别不了「$fileName」的格式，检查文件是否完整');
      return ('failed', '识别不了格式');
    }
    final baseName = fileName.replaceAll(
        RegExp(r'\.(py|js|json|m3u|txt|xml|db|zip)$', caseSensitive: false), '');
    final version = TvBox.parseVersion(text) ?? '';

    // 媒体类：存到对应 kind（听书独立 audiobook，不再混进小说）
    final mediaKind = switch (detected.target) {
      'music' => MediaKind.music,
      'comic' => MediaKind.comic,
      'novel' => MediaKind.novel,
      'audiobook' => MediaKind.audiobook,
      _ => null,
    };
    if (mediaKind != null) {
      final origin = 'media_sources/${mediaKind.name}/$fileName';
      final entries = await MediaSources.load(mediaKind);
      final oldIdx = entries.indexWhere((e) => e.origin == origin);
      if (oldIdx >= 0) {
        final old = entries[oldIdx];
        final overwrite = await _askDuplicate(
            Subscription(name: old.name, url: old.origin, version: old.version),
            newVersion: version);
        if (overwrite != true) return ('skipped', '已存在，未覆盖');
      }
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/media_sources/${mediaKind.name}');
      await dir.create(recursive: true);
      final dest = File('${dir.path}/$fileName');
      await dest.writeAsBytes(bytes, flush: true);
      await LocalFiles.saveEmbedded(origin, text);
      final entry = MediaSourceEntry(
        kind: mediaKind,
        name: MediaSources.suggestName(origin, text, detected.format),
        origin: origin,
        format: detected.format,
        addedAtMs: DateTime.now().millisecondsSinceEpoch,
        version: version,
        group: group,
      );
      if (oldIdx >= 0) {
        final old = entries.removeAt(oldIdx);
        entries.add(entry.copyWith(
            group: old.group,
            remark: old.remark,
            name: old.userNamed ? old.name : entry.name,
            userNamed: old.userNamed,
            pinned: old.pinned,
            enabled: old.enabled));
      } else {
        entries.add(entry);
      }
      await MediaSources.save(mediaKind, entries);
      MediaSources.invalidateCaches();
      await _load();
      _toast(detected.engineReady
          ? '已导入${detected.label}「${entry.name}」，到「${mediaKind.label}」页使用'
          : '已识别${detected.label}并保存，引擎待接入');
      return (oldIdx >= 0 ? 'updated' : 'added',
          oldIdx >= 0 ? '${detected.label}已覆盖更新' : '');
    }

    // 点播/直播类：复制到 imported_files/ 以 file:// 建条目
    final url = 'imported_files/$fileName';
    final isLive = detected.target == 'live';
    final existingList = isLive ? _lives : _subs;
    final existIdx =
        existingList.indexWhere((e) => _normKey(e.url) == _normKey(url));
    if (existIdx >= 0) {
      final overwrite =
          await _askDuplicate(existingList[existIdx], newVersion: version);
      if (overwrite != true) return ('skipped', '已存在，未覆盖');
      _approvedOverwrite.add(_normKey(url));
    }
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/imported_files');
    await dir.create(recursive: true);
    final dest = File('${dir.path}/$fileName');
    await dest.writeAsBytes(bytes, flush: true);
    // py 等文本源源码再存一份内嵌副本，Documents 文件丢了可恢复
    await LocalFiles.saveEmbedded(url, text);
    // 单插件（HG/iDuanju）用 manifest.name 作源名，不用文件名
    var displayName = baseName;
    if (detected.format == 'hg' || detected.format == 'idj-plugin') {
      displayName =
          MediaSources.suggestName(fileName, text, detected.format);
    }
    final sub = Subscription(
      name: displayName,
      url: url,
      version: version,
      group: group,
    );
    if (isLive) {
      final idx = _lives.indexWhere((e) => _normKey(e.url) == _normKey(sub.url));
      setState(() {
        if (idx >= 0) {
          _lives = [..._lives]
            ..[idx] = sub.copyWith(
                pinned: _lives[idx].pinned,
                enabled: _lives[idx].enabled,
                group: _lives[idx].group,
                remark: _lives[idx].remark,
                name: _lives[idx].userNamed ? _lives[idx].name : sub.name,
                userNamed: _lives[idx].userNamed);
        } else {
          _lives = [..._lives, sub];
        }
      });
      await Store.saveLiveSources(_lives);
      await _load();
      _toast(detected.engineReady
          ? '已导入${detected.label}「$displayName」'
          : '已识别${detected.label}并保存，引擎待接入');
      return (idx >= 0 ? 'updated' : 'added',
          idx >= 0 ? '直播源已覆盖更新' : '');
    }
    final status = await _saveSub(sub);
    await _load();
    // 覆盖更新时 _saveSub 已弹 8 秒提示（批量时汇总），不再叠一条。
    if (status == 'added') {
      _toast(detected.engineReady
          ? '已导入${detected.label}「$displayName」'
          : '已识别${detected.label}并保存，引擎待接入');
    }
    return (status, status == 'updated' ? '已覆盖更新' : '');
  }

  /// 保存直播源条目（统一链接入口分流进来，含重复覆盖提示）。
  Future<String> _saveLive(Subscription asked) async {
    var live = await _withAutoName(asked);
    final key = _normKey(live.url);
    final idx = _lives.indexWhere((s) => _normKey(s.url) == key);
    if (idx >= 0) {
      final overwrite =
          await _askDuplicate(_lives[idx], newVersion: live.version);
      if (overwrite != true) return 'skipped';
      live = live.copyWith(
          pinned: _lives[idx].pinned,
          enabled: _lives[idx].enabled,
          group: _lives[idx].group,
          remark: _lives[idx].remark,
          name: _lives[idx].userNamed ? _lives[idx].name : live.name,
          userNamed: _lives[idx].userNamed || live.userNamed);
      setState(() => _lives = [..._lives]..[idx] = live);
      await Store.saveLiveSources(_lives);
      return 'updated';
    }
    setState(() => _lives = [..._lives, live]);
    await Store.saveLiveSources(_lives);
    return 'added';
  }

  Future<void> _openSubscription(Subscription sub,
      {bool forceFresh = false}) async {
    if (LocalFiles.isLocalRef(sub.url) &&
        sub.url.toLowerCase().endsWith('/index.js')) {
      final dir = (await LocalFiles.resolvePath(sub.url))
          .replaceAll(RegExp(r'/[^/]+$'), '');
      if (await File('$dir/index.config.js').exists()) {
        _toast('猫源是 Node 服务端 bundle（Fastify 本地服务），'
            '当前版本引擎待接入，暂不能直接播放');
        return;
      }
    }
    if (!mounted) return;
    // 有磁盘/内存缓存先秒进站点列表，后台刷新回写缓存与计数，
    // 下次进入即新版；覆盖更新后 forceFresh 强制拉新。
    if (!forceFresh) {
      final cached = await TvBox.cachedSites(sub.url);
      if (!mounted) return;
      if (cached != null && cached.isNotEmpty) {
        TvBox.refreshInBackground(sub.url, onUpdated: (count) {
          _saveCount(sub.url, count);
        });
        // 预取前几个便宜源首页，用户选站期间后台拉好
        // （prefetchHome 内部只放行 CMS/直连类，插件不预取）。
        for (final site in cached.take(3)) {
          SitePage.prefetchHome(site);
        }
        await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => _SiteListPage(sub: sub, sites: cached)),
        );
        return;
      }
    }
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      final sites =
          await TvBox.fetchSites(sub.url, forceRefresh: forceFresh);
      await _saveCount(sub.url, sites.length);
      if (!mounted) return;
      Navigator.pop(context);
      if (sites.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('订阅里没有可用站点')),
        );
        return;
      }
      for (final site in sites.take(3)) {
        SitePage.prefetchHome(site);
      }
      await Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => _SiteListPage(sub: sub, sites: sites)),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.pop(context);
      final msg = '$e'.replaceFirst('Exception: ', '');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(msg.contains('PathNotFoundException') ||
                    msg.contains('No such file')
                ? LocalFiles.missingMessage(sub.url)
                : '订阅加载失败：$msg')),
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

  /// 改名/备注（订阅/直播源）：改过的名标记 userNamed，自动名不再覆盖。
  Future<void> _renameSource(int i, bool isLive) async {
    final list = isLive ? _lives : _subs;
    final r = await showNameRemarkDialog(context,
        name: list[i].name, remark: list[i].remark);
    if (r == null) return;
    final next = [...list]
      ..[i] = list[i]
          .copyWith(name: r.name, remark: r.remark, userNamed: true);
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

  /// 订阅/直播菜单动作（长按与三点共用同一套菜单）。
  Future<void> _subMenuAction(int i, bool isLive, String v) async {
    final list = isLive ? _lives : _subs;
    if (v == 'config') {
      final url = list[i].url;
      final isServer =
          url.startsWith('emby://') || url.startsWith('jellyfin://');
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SourceConfigPage(
            title: list[i].name,
            configKey: isServer
                ? url.replaceFirst(RegExp(r'^(emby|jellyfin)://'), '')
                : url,
            isServer: isServer,
            needs: isServer
                ? SourceConfigNeeds.server
                : SourceConfigNeeds.entry,
          ),
        ),
      );
      return;
    }
    if (v == 'copy') {
      await _copyLink(list[i]);
    } else if (v == 'rename') {
      await _renameSource(i, isLive);
    } else if (v == 'group') {
      await _moveToGroup(i, isLive);
    } else if (v == 'delete') {
      if (!mounted) return;
      if (!isLive) {
        // 订阅删除与概览同一入口：二次确认写清级联清理
        // （变量/Cookie/账号/分组/检测/引用网盘退出）。
        final report =
            await confirmAndDeleteSubscription(context, list[i]);
        if (report == null || !mounted) return;
        _siteCounts.remove(list[i].url);
        await _load();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content:
                  Text('已删除「${list[i].name}」（清理：${report.summary}）')));
        }
        return;
      }
      final ok = await confirmDelete(context,
          title: '删除直播源',
          content: '删除「${list[i].name}」？该直播源将从列表移除，之后需重新添加。');
      if (!ok || !mounted) return;
      final next = [...list]..removeAt(i);
      setState(() => _lives = next);
      await Store.saveLiveSources(next);
    } else {
      await _manageSource(list, i, v, isLive);
    }
  }

  /// 音乐/漫画/小说/听书菜单动作，与订阅同款。
  Future<void> _mediaMenuAction(
      MediaKind kind, MediaSourceEntry entry, String v) async {
    if (v == 'config') {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SourceConfigPage(
              title: entry.name, configKey: entry.origin),
        ),
      );
      return;
    }
    if (v == 'copy') {
      await Clipboard.setData(ClipboardData(text: entry.origin));
      _toast('链接已复制');
      return;
    }
    if (v == 'rename') {
      final r = await showNameRemarkDialog(context,
          name: entry.name, remark: entry.remark);
      if (r == null) return;
      final entries = await MediaSources.load(kind);
      final idx = entries.indexWhere((x) => x.origin == entry.origin);
      if (idx < 0) return;
      entries[idx] = entries[idx]
          .copyWith(name: r.name, remark: r.remark, userNamed: true);
      await MediaSources.save(kind, entries);
      await _load();
      return;
    }
    if (v == 'group') {
      final picked = await pickGroup(context, current: entry.group);
      if (picked == null) return;
      final entries = await MediaSources.load(kind);
      final idx = entries.indexWhere((x) => x.origin == entry.origin);
      if (idx < 0) return;
      entries[idx] = entries[idx].copyWith(group: picked);
      await MediaSources.save(kind, entries);
      await _load();
      return;
    }
    final entries = await MediaSources.load(kind);
    final idx = entries.indexWhere((x) => x.origin == entry.origin);
    if (idx < 0) return;
    switch (v) {
      case 'pin':
        entries[idx] = entries[idx].copyWith(pinned: !entries[idx].pinned);
      case 'toggle':
        entries[idx] =
            entries[idx].copyWith(enabled: !entries[idx].enabled);
      case 'up':
        if (idx == 0) return;
        entries.insert(idx - 1, entries.removeAt(idx));
      case 'down':
        if (idx >= entries.length - 1) return;
        entries.insert(idx + 1, entries.removeAt(idx));
      case 'delete':
        if (!mounted) return;
        final ok = await confirmDelete(context,
            title: '删除${kind.label}源',
            content: '删除「${entry.name}」？该${kind.label}源将从列表移除，之后需重新添加。');
        if (!ok || !mounted) return;
        entries.removeAt(idx);
        MediaSources.invalidateCaches();
      default:
        return;
    }
    await MediaSources.save(kind, entries);
    await _load();
  }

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
          sourceName: h.sourceName,
          historyKind: h.kind,
        ),
      ),
    );
    await _load();
  }

  // ---- 映匣式点播源页 ----
  String _query = '';
  String _filter = '全部';
  bool _showDisabled = true;
  // 管理默认收起成一个盒子，点开才展开里面的功能。
  bool _manageExpanded = false;
  // 点播源各分类（订阅/直播/媒体源及组；网盘/本地文件/账户已移资源库上方）可点标题旁
  // 箭头收起，免得订阅过多不停下滑；状态落盘记住。
  Set<String> _collapsed = {};
  // 分组默认：未分组展开、其余分组收起（2026-12-21）。
  // 手动展开过的分组记在这里落盘，下次仍展开；收起则移出。
  Set<String> _expandedGroups = {};

  bool _isGroupKey(String key) => key.contains('组:');
  bool _isUngroupedKey(String key) => key.endsWith('组:未分组');

  bool _isCollapsed(String key) {
    if (_query.isNotEmpty) return false;
    if (_isGroupKey(key) && !_isUngroupedKey(key)) {
      return !_expandedGroups.contains(key);
    }
    return _collapsed.contains(key);
  }

  void _toggleCollapsed(String key) {
    setState(() {
      if (_isGroupKey(key) && !_isUngroupedKey(key)) {
        if (!_expandedGroups.remove(key)) _expandedGroups.add(key);
        _collapsed.remove(key);
      } else {
        if (!_collapsed.remove(key)) _collapsed.add(key);
      }
    });
    Store.saveJsonList('home_collapsed_sections',
        [for (final k in _collapsed) {'key': k}]);
    Store.saveJsonList('home_expanded_group_sections',
        [for (final k in _expandedGroups) {'key': k}]);
  }

  Widget _collapseChevron(String key) => AnimatedRotation(
        turns: _isCollapsed(key) ? -0.25 : 0,
        duration: const Duration(milliseconds: 180),
        child: Icon(Icons.expand_more,
            color: Theme.of(context).colorScheme.onSurfaceVariant),
      );
  Map<String, int> _siteCounts = {};
  final Map<MediaKind, List<MediaSourceEntry>> _media = {};

  int get _siteTotal =>
      _siteCounts.values.fold(0, (a, b) => a + b);
  int get _mediaTotal =>
      _media.values.fold(0, (a, l) => a + l.length);

  Future<void> _loadExtra() async {
    final counts = await Store.loadJsonList('sub_site_counts');
    _siteCounts = {
      for (final c in counts) '${c['url']}': (c['count'] as num?)?.toInt() ?? 0
    };
    for (final kind in MediaKind.values) {
      _media[kind] = await MediaSources.load(kind);
    }
    _groups = await Store.loadGroups();
    final collapsed = await Store.loadJsonList('home_collapsed_sections');
    _collapsed = {for (final c in collapsed) '${c['key']}'}..remove('');
    final expanded =
        await Store.loadJsonList('home_expanded_group_sections');
    _expandedGroups = {for (final c in expanded) '${c['key']}'}..remove('');
  }

  Future<void> _saveCount(String url, int count) async {
    _siteCounts[url] = count;
    await Store.saveJsonList('sub_site_counts', [
      for (final e in _siteCounts.entries) {'url': e.key, 'count': e.value}
    ]);
  }

  Future<void> _refreshAll() async {
    var ok = 0;
    for (final sub in _subs.where((s) => s.enabled)) {
      try {
        final sites =
            await TvBox.fetchSites(sub.url, forceRefresh: true);
        await _saveCount(sub.url, sites.length);
        ok++;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('全部更新完成：$ok/${_subs.length} 个订阅可用')));
  }

  void _soon(String what) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(what),
        content: const Text('这个功能还没接入，后续版本加上。'),
        actions: [
          FilledButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  Widget _statCell(IconData icon, Color color, String count, String label,
      String filter) {
    return GestureDetector(
      onTap: () => setState(() => _filter = filter),
      child: Row(
        children: [
          Icon(icon, color: color, size: 30),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(count,
                  style: TextStyle(
                      fontSize: 24, fontWeight: FontWeight.w600)),
              Text('$label >',
                  style: TextStyle(
                      color:
                          Theme.of(context).colorScheme.onSurfaceVariant)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _sectionHead(String title,
      {String? action, VoidCallback? onAction, String? section}) {
    final head = Text(title,
        style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600));
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 16, 2, 8),
      child: Row(
        children: [
          if (section != null)
            InkWell(
              onTap: () => _toggleCollapsed(section),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  head,
                  const SizedBox(width: 2),
                  _collapseChevron(section),
                ]),
              ),
            )
          else
            head,
          const Spacer(),
          if (action != null)
            TextButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }

  Widget _rowCard({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    String? trailing,
    bool dim = false,
    VoidCallback? onTap,
    VoidCallback? onLongPress,
    Widget? menu,
    Future<void> Function()? onSwipeDelete,
    String? swipeKey,
  }) {
    final cs = Theme.of(context).colorScheme;
    final card = Container(
      margin: onSwipeDelete == null
          ? const EdgeInsets.only(bottom: 10)
          : EdgeInsets.zero,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
      ),
      child: ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        leading: Icon(icon, color: dim ? cs.onSurfaceVariant : iconColor,
            size: 32),
        title: Text(title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: dim ? cs.onSurfaceVariant : null)),
        subtitle: Text(subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: cs.onSurfaceVariant)),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (trailing != null) ...[
              Container(
                width: 8,
                height: 8,
                decoration: const BoxDecoration(
                    color: Colors.green, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text(trailing,
                  style: TextStyle(color: cs.onSurfaceVariant)),
              const SizedBox(width: 4),
            ],
            if (menu != null) menu,
            Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
          ],
        ),
        onTap: onTap,
        onLongPress: onLongPress,
      ),
    );
    if (onSwipeDelete == null) return card;
    return SwipeDelete(
      key: swipeKey == null ? null : ValueKey(swipeKey),
      margin: const EdgeInsets.only(bottom: 10),
      onDelete: onSwipeDelete,
      child: card,
    );
  }

  /// 管理盒子内的一行功能（比外面行卡紧凑，简介小字）。
  Widget _manageTile({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Icon(icon, color: iconColor, size: 24),
      title: Text(title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15)),
      subtitle: Text(subtitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
      trailing: trailing ??
          Icon(Icons.chevron_right, size: 20, color: cs.onSurfaceVariant),
      onTap: onTap,
    );
  }

  /// 管理收进一个盒子：默认收起，只露标题 + 小字简介
  /// （大致功能：分组管理、检测源、批量开关等），点开才展开全部功能。
  Widget _manageBox() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(24),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          ListTile(
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            leading: Icon(Icons.tune, color: cs.primary, size: 28),
            title: const Text('管理',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
            subtitle: Text(
              '分组管理 · 检测源 · 批量开关 · 隐藏/显示源 · 排序等',
              maxLines: 2,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            trailing: AnimatedRotation(
              turns: _manageExpanded ? 0.5 : 0,
              duration: const Duration(milliseconds: 200),
              child: Icon(Icons.expand_more, color: cs.onSurfaceVariant),
            ),
            onTap: () =>
                setState(() => _manageExpanded = !_manageExpanded),
          ),
          if (_manageExpanded) ...[
            Divider(height: 1, indent: 16, endIndent: 16,
                color: cs.outlineVariant),
            _manageTile(
                icon: Icons.folder_outlined,
                iconColor: Colors.lightBlue,
                title: '分组管理',
                subtitle: '新建 / 重命名 / 删除分组',
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const GroupManagePage()),
                  );
                  await _load();
                }),
            _manageTile(
                icon: Icons.visibility_off_outlined,
                iconColor: cs.onSurfaceVariant,
                title: '隐藏或显示源',
                subtitle: _showDisabled ? '全部显示' : '已隐藏禁用源',
                trailing: Switch(
                  value: _showDisabled,
                  onChanged: (v) => setState(() => _showDisabled = v),
                ),
                onTap: () =>
                    setState(() => _showDisabled = !_showDisabled)),
            _manageTile(
                icon: Icons.check_circle,
                iconColor: Colors.green,
                title: '检测源',
                subtitle: '找出失效的源（进订阅后点检测）',
                onTap: () {
                  if (_subs.isNotEmpty) {
                    _openSubscription(_subs.first);
                  }
                }),
            _manageTile(
                icon: Icons.toggle_on,
                iconColor: Colors.green,
                title: '批量开关订阅',
                subtitle: '一次开关多个',
                onTap: () => _batchPage(delete: false)),
            _manageTile(
                icon: Icons.delete_sweep_outlined,
                iconColor: Colors.redAccent,
                title: '移除订阅',
                subtitle: '一次移除多个',
                onTap: () => _batchPage(delete: true)),
            _manageTile(
                icon: Icons.swap_vert,
                iconColor: Colors.blue,
                title: '调整订阅顺序',
                subtitle: '拖动排序',
                onTap: _reorderPage),
            _manageTile(
                icon: Icons.sort,
                iconColor: Colors.indigoAccent,
                title: '自定义搜索顺序',
                subtitle: '关',
                onTap: () => _soon('自定义搜索顺序')),
            _manageTile(
                icon: Icons.key,
                iconColor: Colors.amber,
                title: '插件源变量',
                subtitle: '提供给插件源的 Cookie 和登录信息',
                onTap: () => _soon('插件源变量')),
            _manageTile(
                icon: Icons.dns_outlined,
                iconColor: Colors.teal,
                title: 'DNS over HTTPS',
                subtitle: '关',
                onTap: () => _soon('DNS over HTTPS')),
            _manageTile(
                icon: Icons.autorenew,
                iconColor: Colors.green,
                title: '自动更新订阅',
                subtitle: '每天',
                onTap: () => _soon('自动更新订阅')),
            const SizedBox(height: 6),
          ],
        ],
      ),
    );
  }

  String _hostOf(String url) {
    if (LocalFiles.isLocalRef(url)) return '从文件添加';
    return Uri.tryParse(url)?.host ?? url;
  }

  Future<void> _batchPage({required bool delete}) async {
    final picked = <int>{};
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(delete ? '移除订阅' : '批量开关订阅'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                for (var i = 0; i < _subs.length; i++)
                  delete
                      ? CheckboxListTile(
                          title: Text(_subs[i].name),
                          value: picked.contains(i),
                          onChanged: (v) => setLocal(() =>
                              v == true ? picked.add(i) : picked.remove(i)),
                        )
                      : SwitchListTile(
                          title: Text(_subs[i].name),
                          value: _subs[i].enabled,
                          onChanged: (v) async {
                            await _manageSource(_subs, i, 'toggle', false);
                            setLocal(() {});
                          },
                        ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('关闭')),
            if (delete)
              FilledButton(
                onPressed: picked.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: Text('移除 ${picked.length} 个'),
              ),
          ],
        ),
      ),
    );
    if (delete && result == true && picked.isNotEmpty) {
      if (!mounted) return;
      final names = picked.map((i) => _subs[i].name).join('、');
      final ok = await confirmDelete(context,
          title: '批量删除订阅',
          content: '删除选中的 ${picked.length} 个订阅（$names）？之后需重新添加。');
      if (!ok || !mounted) return;
      setState(() {
        _subs = [
          for (var i = 0; i < _subs.length; i++)
            if (!picked.contains(i)) _subs[i]
        ];
      });
      await Store.saveSubscriptions(_subs);
    }
    await _load();
  }

  Future<void> _reorderPage() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) => Scaffold(
            appBar: AppBar(title: const Text('调整订阅顺序')),
            body: ReorderableListView(
              children: [
                for (var i = 0; i < _subs.length; i++)
                  ListTile(
                    key: ValueKey(_subs[i].url),
                    leading: const Icon(Icons.drag_handle),
                    title: Text(_subs[i].name),
                  ),
              ],
              onReorder: (oldI, newI) async {
                if (newI > oldI) newI--;
                final next = [..._subs];
                next.insert(newI, next.removeAt(oldI));
                setState(() => _subs = next);
                setLocal(() {});
                await Store.saveSubscriptions(next);
              },
            ),
          ),
        ),
      ),
    );
    await _load();
  }


  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    bool show(String section) => _filter == '全部' || _filter == section;
    final subs = [
      for (final i in _order(_subs))
        if ((_showDisabled || _subs[i].enabled) &&
            (_query.isEmpty || _subs[i].name.contains(_query)))
          i
    ];
    return Scaffold(
      body: Column(
        children: [
          CompactRootHeader(title: '点播源', actions: [
            IconButton.filledTonal(
              icon: const Icon(Icons.add),
              onPressed: _showAddMenu,
            ),
          ]),
          Expanded(
            child: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                // 上滑跳位修复（2026-12-21）：首项概览区约750高、
                // 行卡约76高，高度差极大。默认 cacheExtent 250 时
                // 子项离开缓存区即回收，SliverList 按平均高度估算
                // 滚动偏移，上滑收底栏触发整页重排时估算修正，
                // 页面跳到别的位置。加大缓存保住全部子项的真实
                // 高度，不再估算。本页子项至多百余行，全建可接受。
                cacheExtent: 10000,
                padding: centeredPadding(context, maxWidth: 980, top: 6), // 底栏留白
                children: [
                  SourceOverviewSection(onChanged: _load),
                  const SizedBox(height: 14),
                  TextField(
                    decoration: InputDecoration(
                      hintText: '查找订阅中的站点',
                      prefixIcon: const Icon(Icons.search),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(28),
                        borderSide: BorderSide.none,
                      ),
                      filled: true,
                    ),
                    onChanged: (v) => setState(() => _query = v.trim()),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    height: 42,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final f in [
                          '全部',
                          '订阅',
                          '直播',
                          '音乐',
                          '漫画',
                          '小说',
                          '听书',
                          '管理'
                        ])
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(
                              label: Text(f),
                              selected: _filter == f,
                              onSelected: (_) => setState(() {
                                _filter = f;
                                // 底部「管理」默认收起（2026-12-21）：
                                // 切分类一律收起，点管理盒子标题才展开。
                                // 本页 IndexedStack 保活，不重置会一直展开。
                                _manageExpanded = false;
                                // 单独切到某分类时展开它，
                                // 不然整页只剩一个收起的标题。
                                _collapsed.remove(f);
                              }),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (show('订阅')) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(2, 20, 2, 10),
                      child: Row(
                        children: [
                          InkWell(
                            onTap: () => _toggleCollapsed('订阅'),
                            borderRadius: BorderRadius.circular(8),
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 2),
                              child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text('订阅  ${_subs.length}',
                                        style: const TextStyle(
                                            fontSize: 20,
                                            fontWeight: FontWeight.w600)),
                                    const SizedBox(width: 2),
                                    _collapseChevron('订阅'),
                                  ]),
                            ),
                          ),
                          const Spacer(),
                          TextButton.icon(
                            onPressed: _refreshAll,
                            icon: const Icon(Icons.refresh, size: 18),
                            label: const Text('全部更新'),
                          ),
                          TextButton.icon(
                            onPressed: _showAddMenu,
                            icon: const Icon(Icons.add, size: 18),
                            label: const Text('添加'),
                          ),
                        ],
                      ),
                    ),
                    if (!_isCollapsed('订阅')) ...[
                    if (subs.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text('还没有订阅，点右上角 + 添加',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: cs.onSurfaceVariant)),
                      ),
                    for (final (gname, gidxs) in groupSections(
                        subs, _groups, (i) => _subs[i].group)) ...[
                      if (_groups.isNotEmpty)
                        InkWell(
                          onTap: () => _toggleCollapsed('订阅组:$gname'),
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(2, 12, 2, 8),
                            child: Row(children: [
                              const Icon(Icons.folder_outlined, size: 18),
                              const SizedBox(width: 6),
                              Text(gname,
                                  style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600)),
                              const SizedBox(width: 8),
                              Text('${gidxs.length}',
                                  style:
                                      TextStyle(color: cs.onSurfaceVariant)),
                              _collapseChevron('订阅组:$gname'),
                            ]),
                          ),
                        ),
                      if (!_isCollapsed('订阅组:$gname'))
                      for (final i in gidxs)
                      _rowCard(
                        icon: Icons.movie_filter,
                        iconColor: Colors.indigoAccent,
                        title: _subs[i].name,
                        subtitle: withRemark(
                            _subs[i].version.isEmpty
                                ? _hostOf(_subs[i].url)
                                : '${_hostOf(_subs[i].url)} · v${_subs[i].version.replaceFirst(RegExp(r'^v', caseSensitive: false), '')}',
                            _subs[i].remark),
                        trailing: _siteCounts[_subs[i].url] != null
                            ? '${_siteCounts[_subs[i].url]} 个来源'
                            : null,
                        dim: !_subs[i].enabled,
                        onTap: () => _subs[i].enabled
                            ? _openSubscription(_subs[i])
                            : _disabledToast(),
                        onLongPress: () => showSourceMenu(
                            context,
                            sourceMenuItems(
                                pinned: _subs[i].pinned,
                                enabled: _subs[i].enabled),
                            (v) => _subMenuAction(i, false, v)),
                        menu: PopupMenuButton<String>(
                          onSelected: (v) => _subMenuAction(i, false, v),
                          itemBuilder: (ctx) => sourceMenuItems(
                              pinned: _subs[i].pinned,
                              enabled: _subs[i].enabled),
                        ),
                        swipeKey: 'sub-${_subs[i].url}',
                        onSwipeDelete: () => _subMenuAction(i, false, 'delete'),
                      ),
                    ],
                    ],
                  ],
                  if (show('直播')) ...[
                    _sectionHead('直播  ${_lives.length}',
                        action: '+ 添加',
                        onAction: _addSubscription,
                        section: '直播'),
                    if (!_isCollapsed('直播')) ...[
                    for (final (gname, gidxs) in groupSections(
                        List.generate(_lives.length, (i) => i),
                        _groups,
                        (i) => _lives[i].group)) ...[
                      if (_groups.isNotEmpty)
                        InkWell(
                          onTap: () => _toggleCollapsed('直播组:$gname'),
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(2, 12, 2, 8),
                            child: Row(children: [
                              const Icon(Icons.folder_outlined, size: 18),
                              const SizedBox(width: 6),
                              Text(gname,
                                  style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600)),
                              const SizedBox(width: 8),
                              Text('${gidxs.length}',
                                  style:
                                      TextStyle(color: cs.onSurfaceVariant)),
                              _collapseChevron('直播组:$gname'),
                            ]),
                          ),
                        ),
                      if (!_isCollapsed('直播组:$gname'))
                      for (final i in gidxs)
                      _rowCard(
                        icon: Icons.sensors,
                        iconColor: Colors.redAccent,
                        title: _lives[i].name,
                        subtitle:
                            withRemark(_hostOf(_lives[i].url), _lives[i].remark),
                        trailing: '1 个直播',
                        dim: !_lives[i].enabled,
                        onTap: () => _lives[i].enabled
                            ? Navigator.push(
                                context,
                                MaterialPageRoute(
                                    builder: (_) =>
                                        LivePage(source: _lives[i])),
                              )
                            : _disabledToast(),
                        onLongPress: () => showSourceMenu(
                            context,
                            sourceMenuItems(
                                pinned: _lives[i].pinned,
                                enabled: _lives[i].enabled),
                            (v) => _subMenuAction(i, true, v)),
                        menu: PopupMenuButton<String>(
                          onSelected: (v) => _subMenuAction(i, true, v),
                          itemBuilder: (ctx) => sourceMenuItems(
                              pinned: _lives[i].pinned,
                              enabled: _lives[i].enabled),
                        ),
                        swipeKey: 'live-${_lives[i].url}',
                        onSwipeDelete: () => _subMenuAction(i, true, 'delete'),
                      ),
                    ],
                    ],
                  ],
                  for (final kind in MediaKind.values)
                    if (show(kind.label)) ...[
                      _sectionHead(
                          '${kind.label}  ${_media[kind]?.length ?? 0}',
                          action: '+ 添加',
                          section: kind.label,
                          onAction: () async {
                            if (await addMediaSource(context, kind)) {
                              await _load();
                            }
                          }),
                      if (!_isCollapsed(kind.label)) ...[
                      for (final e in () {
                        final list = (_media[kind] ?? [])
                            .where((e) => _showDisabled || e.enabled)
                            .toList();
                        final order = List.generate(list.length, (i) => i)
                          ..sort((a, b) {
                            final pa = list[a].pinned ? 0 : 1;
                            final pb = list[b].pinned ? 0 : 1;
                            return pa != pb ? pa - pb : a - b;
                          });
                        return [for (final i in order) list[i]];
                      }())
                        _rowCard(
                          icon: switch (kind) {
                            MediaKind.music => Icons.music_note,
                            MediaKind.comic => Icons.menu_book,
                            MediaKind.novel => Icons.book,
                            MediaKind.audiobook => Icons.headphones,
                          },
                          iconColor: switch (kind) {
                            MediaKind.music => Colors.pinkAccent,
                            MediaKind.comic => Colors.amber,
                            MediaKind.novel => Colors.greenAccent,
                            MediaKind.audiobook => Colors.tealAccent,
                          },
                          title: e.name,
                          subtitle: withRemark(
                              '${MediaSources.formatLabel(e.format)}${MediaSources.engineReady(e.format) ? '' : ' · 引擎待接入'}${e.group.isEmpty ? '' : ' · ${e.group}'}',
                              e.remark),
                          dim: !e.enabled,
                          onLongPress: () => showSourceMenu(
                              context,
                              sourceMenuItems(
                                  pinned: e.pinned, enabled: e.enabled),
                              (v) => _mediaMenuAction(kind, e, v)),
                          menu: PopupMenuButton<String>(
                            onSelected: (v) => _mediaMenuAction(kind, e, v),
                            itemBuilder: (_) => sourceMenuItems(
                                pinned: e.pinned, enabled: e.enabled),
                          ),
                          swipeKey: 'media-${kind.name}-${e.origin}',
                          onSwipeDelete: () =>
                              _mediaMenuAction(kind, e, 'delete'),
                          // 听书源直接进独立听书页，不落小说页。
                          onTap: () => e.enabled
                              ? Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          kind == MediaKind.audiobook
                                              ? AudiobookPage(initialEntry: e)
                                              : e.isRepo
                                                  ? RepoSourceListPage(
                                                      kind: kind, entry: e)
                                                  : MediaHomePage(
                                                      kind: kind,
                                                      initialEntry: e,
                                                      onlyEntry: e)),
                                ).then((_) => _load())
                              : _disabledToast(),
                        ),
                      if ((_media[kind] ?? []).isEmpty)
                        _rowCard(
                          icon: Icons.add,
                          iconColor: cs.onSurfaceVariant,
                          title: '添加${kind.label}源',
                          subtitle: '链接或文件都可以',
                          onTap: () async {
                            if (await addMediaSource(context, kind)) {
                              await _load();
                            }
                          },
                        ),
                      ],
                    ],
                  if (show('管理')) ...[
                    const SizedBox(height: 16),
                    _manageBox(),
                  ],
                ],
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
  if (api.startsWith('csp_')) return JarHint.label(site.api);
  return '爬虫源';
}

class _SiteListPage extends StatefulWidget {
  final Subscription sub;
  final List<Site> sites;
  const _SiteListPage({required this.sub, required this.sites});

  @override
  State<_SiteListPage> createState() => _SiteListPageState();
}



class _SiteListPageState extends State<_SiteListPage> {
  late List<Site> _sites = widget.sites;
  final Map<int, SourceCheckResult> _results = {};
  bool _hideFailed = false;
  // 分组默认：未分组展开、其余分组收起（2026-12-21），点标题切换。
  final Set<String> _expandedSiteGroups = {};
  bool _ungroupedCollapsed = false;

  bool _siteGroupCollapsed(String gname) =>
      gname == '未分组' ? _ungroupedCollapsed : !_expandedSiteGroups.contains(gname);
  Map<
      String,
      ({
        bool pinned,
        bool enabled,
        String name,
        String remark,
        String group
      })> _prefs = {};
  List<SourceGroup> _groups = [];

  /// 歌单式单源引用（概览「加入分组」写的）：与旧单字段
  /// 站点偏好 group 是同一分组实体，分段显示两者都认，
  /// 避免概览加了分组、这里却显示未分组。
  List<GroupMember> _members = [];

  ({bool pinned, bool enabled, String name, String remark, String group})
      _pref(Site site) =>
          _prefs[Store.sitePrefKey(widget.sub.url, site)] ??
          (pinned: false, enabled: true, name: '', remark: '', group: '');

  /// 站点的显示分组：旧单字段优先，没有则取单源引用里的第一个。
  String _siteGroupOf(Site site) {
    final g = _pref(site).group;
    if (g.isNotEmpty) return g;
    for (final m in _members) {
      if (m.subUrl == widget.sub.url &&
          m.siteKey == site.key &&
          m.api == site.api) {
        return m.group;
      }
    }
    return '';
  }

  /// 显示顺序：置顶在前、禁用沉底，其余保持订阅原序。
  /// 缓存结果：itemBuilder 每行都取 _order，98 站订阅若每行
  /// 重排一次是 98 次排序，进页卡顿。_prefs 变化时失效。
  List<int>? _orderCache;
  Object? _orderPrefsRef;
  List<int> get _order {
    if (_orderCache != null && identical(_orderPrefsRef, _prefs)) {
      return _orderCache!;
    }
    final idx = List.generate(_sites.length, (i) => i);
    int rank(int i) {
      final p = _pref(_sites[i]);
      return !p.enabled ? 2 : (p.pinned ? 0 : 1);
    }

    idx.sort((a, b) {
      final d = rank(a) - rank(b);
      return d != 0 ? d : a - b;
    });
    _orderPrefsRef = _prefs;
    return _orderCache = idx;
  }

  @override
  void initState() {
    super.initState();
    Store.loadSitePrefs().then((v) {
      if (mounted) setState(() => _prefs = v);
    });
    Store.loadGroups().then((v) {
      if (mounted) setState(() => _groups = v);
    });
    Store.loadGroupMembers().then((v) {
      if (mounted) setState(() => _members = v);
    });
    Store.loadHideFailedSubs().then((v) {
      if (mounted) setState(() => _hideFailed = v.contains(widget.sub.url));
    });
    _reloadResults();
    // 后台自动检测写新结果时状态点跟着更新，不用重进页面。
    SourceChecker.resultsRevision.addListener(_reloadResults);
  }

  @override
  void dispose() {
    SourceChecker.resultsRevision.removeListener(_reloadResults);
    super.dispose();
  }

  void _reloadResults() {
    if (_checking) return; // 手动检测进行中以本页进度为准
    SourceChecker.loadAll().then((all) {
      if (!mounted || _checking) return;
      setState(() {
        for (var i = 0; i < _sites.length; i++) {
          final r = all[SourceChecker.keyOf(widget.sub.url, _sites[i])];
          if (r != null) _results[i] = r;
        }
      });
    });
  }

  Future<void> _togglePref(Site site, String action) async {
    final cur = _pref(site);
    if (action == 'rename') {
      final r = await showNameRemarkDialog(context,
          name: cur.name.isEmpty ? site.name : cur.name,
          remark: cur.remark);
      if (r == null) return;
      // 改回原名视为取消覆盖，存空。
      final next = (
        pinned: cur.pinned,
        enabled: cur.enabled,
        name: r.name == site.name ? '' : r.name,
        remark: r.remark,
        group: cur.group
      );
      final key = Store.sitePrefKey(widget.sub.url, site);
      setState(() => _prefs = {..._prefs, key: next});
      await Store.saveSitePref(key, next);
      return;
    }
    if (action == 'group') {
      final oldGroup = _siteGroupOf(site);
      final picked = await pickGroup(context, current: oldGroup);
      if (picked == null || !mounted) return;
      final next = (
        pinned: cur.pinned,
        enabled: cur.enabled,
        name: cur.name,
        remark: cur.remark,
        group: picked
      );
      final key = Store.sitePrefKey(widget.sub.url, site);
      setState(() => _prefs = {..._prefs, key: next});
      await Store.saveSitePref(key, next);
      // 单源引用表同步：选了分组就补一条引用（计数去重，
      // 不会算两次）；选未分组则删掉原显示分组那条引用。
      // 其他分组的引用不动（概览可多组共存）。
      final member = GroupMember(
          group: picked,
          subUrl: widget.sub.url,
          siteKey: site.key,
          api: site.api,
          name: cur.name.isEmpty ? site.name : cur.name);
      if (picked.isNotEmpty) {
        await Store.addGroupMember(member);
      } else if (oldGroup.isNotEmpty) {
        await Store.removeGroupMember(member.copyWith(group: oldGroup));
      }
      final groups = await Store.loadGroups();
      final members = await Store.loadGroupMembers();
      if (mounted) {
        setState(() {
          _groups = groups;
          _members = members;
        });
      }
      return;
    }
    final next = action == 'pin'
        ? (
            pinned: !cur.pinned,
            enabled: cur.enabled,
            name: cur.name,
            remark: cur.remark,
            group: cur.group
          )
        : (
            pinned: cur.pinned,
            enabled: !cur.enabled,
            name: cur.name,
            remark: cur.remark,
            group: cur.group
          );
    final key = Store.sitePrefKey(widget.sub.url, site);
    setState(() => _prefs = {..._prefs, key: next});
    await Store.saveSitePref(key, next);
  }
  bool _checking = false;
  bool _cancel = false;
  int _done = 0;
  final Set<int> _inFlight = {};

  Future<void> _persistResults() async {
    final all = await SourceChecker.loadAll();
    for (final e in _results.entries) {
      all[SourceChecker.keyOf(widget.sub.url, _sites[e.key])] = e.value;
    }
    await SourceChecker.saveAll(all);
  }

  /// 批量检测：单站最多 15 秒、多队列并发、进度可取消，
  /// 探针模式不弹验证/授权窗，命中标黄。结果持久化，
  /// 下次进订阅直接看上次状态。
  Future<void> _checkAll() async {
    setState(() {
      _checking = true;
      _cancel = false;
      _done = 0;
      _results.clear();
      _inFlight.clear();
    });
    final totalSw = Stopwatch()..start();
    var lastPaintMs = 0;
    await SourceChecker.checkAll(
      _sites,
      enabledOf: (i) => _pref(_sites[i]).enabled,
      isCancelled: () => _cancel || !mounted,
      onProgress: (done, i, r) {
        _done = done;
        _results[i] = r;
        // 151 站逐个 setState 重建整列表，与 JS evaluate 抢
        // 主线程；节流到 300ms 一刷，最后一个必刷。
        final now = totalSw.elapsedMilliseconds;
        if (mounted &&
            (done >= _sites.length || now - lastPaintMs >= 300)) {
          lastPaintMs = now;
          setState(() {});
        }
      },
    );
    totalSw.stop();
    await _persistResults();
    if (!_cancel) await SourceCheckSchedule.markCheckedNow();
    if (!mounted) return;
    setState(() => _checking = false);
    final ok = _results.values.where((r) => r.ok).length;
    final warn = _results.values
        .where((r) => r.status == SourceCheckStatus.needAction)
        .length;
    final secs = (totalSw.elapsedMilliseconds / 1000).toStringAsFixed(1);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_cancel
            ? '检测已取消：已测 $_done/${_sites.length}，可用 $ok，需处理 $warn（$secs 秒）'
            : '检测完成：可用 $ok · 需处理 $warn / ${_sites.length}（$secs 秒）')));
  }

  Future<void> _checkOne(int i) async {
    setState(() => _inFlight.add(i));
    final r = await SourceChecker.checkOne(_sites[i],
        enabled: _pref(_sites[i]).enabled);
    _results[i] = r;
    _inFlight.remove(i);
    await _persistResults();
    if (mounted) setState(() {});
  }

  /// 左滑/菜单删除单个源：二次确认后记入已删名单，
  /// 刷新订阅不复活（见 Store.deleteSite）。
  Future<void> _deleteSite(Site site) async {
    final deleted = await confirmAndDeleteSite(context, widget.sub, site,
        displayName: _pref(site).name);
    if (!deleted || !mounted) return;
    setState(() {
      _sites = _sites.where((x) => x != site).toList();
      _orderCache = null;
      // 检测结果按下标存，删行后下标错位，整表清掉重测。
      _results.clear();
      _inFlight.clear();
    });
    await Store.saveSubSiteCount(widget.sub.url, _sites.length);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已删除源「${site.name}」，刷新订阅不会回来')));
    }
  }

  /// 一键禁用全部失效源（红标；黄标需验证的不动）。
  Future<void> _disableFailed() async {
    final failed = [
      for (final e in _results.entries)
        if (e.value.status == SourceCheckStatus.failed &&
            _pref(_sites[e.key]).enabled)
          e.key
    ];
    if (failed.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('禁用失效源'),
        content: Text('将禁用 ${failed.length} 个检测失效的源'
            '（需验证的不会禁用）。禁用后仍在列表里，可随时启用；也可在设置→源管理批量恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('禁用')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    for (final i in failed) {
      final site = _sites[i];
      final cur = _pref(site);
      final next = (
        pinned: cur.pinned,
        enabled: false,
        name: cur.name,
        remark: cur.remark,
        group: cur.group
      );
      final key = Store.sitePrefKey(widget.sub.url, site);
      _prefs = {..._prefs, key: next};
      await Store.saveSitePref(key, next);
    }
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已禁用 ${failed.length} 个失效源')));
    }
  }

  List<int> get _visibleOrder => _hideFailed
      ? _order
          .where((i) =>
              _results[i]?.status != SourceCheckStatus.failed)
          .toList()
      : _order;

  @override
  Widget build(BuildContext context) {
    final sites = _sites;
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
                      ? '检测中 $_done/${sites.length}…（单站最多 15 秒，可取消）'
                      : '可用 ${_results.values.where((r) => r.ok).length} · '
                          '需处理 ${_results.values.where((r) => r.status == SourceCheckStatus.needAction).length} · '
                          '失效 ${_results.values.where((r) => r.status == SourceCheckStatus.failed).length} / 共 ${sites.length}'),
                  if (!_checking && _results.isNotEmpty)
                    Wrap(spacing: 8, children: [
                      FilterChip(
                        label: const Text('隐藏失效'),
                        selected: _hideFailed,
                        onSelected: (v) {
                          setState(() => _hideFailed = v);
                          Store.saveHideFailed(widget.sub.url, v);
                        },
                      ),
                      ActionChip(
                        label: const Text('一键禁用失效源'),
                        onPressed: _disableFailed,
                      ),
                    ]),
                ],
              ),
            ),
          Expanded(
            child: Builder(builder: (ctx) {
              final order = _visibleOrder;
              final hasGroups =
                  order.any((i) => _siteGroupOf(sites[i]).isNotEmpty);
              // 有单源分组时按分组分段显示（未分组最后），
              // 段内仍是置顶/禁用沉底顺序。旧单字段与单源
              // 引用同一口径（_siteGroupOf）。
              final sections = hasGroups
                  ? groupSections(order, _groups,
                      (i) => _siteGroupOf(sites[i]))
                  : [('', order)];
              final rows = <Object>[
                for (final (gname, idxs) in sections) ...[
                  if (hasGroups) (gname, idxs.length),
                  if (!hasGroups || !_siteGroupCollapsed(gname)) ...idxs,
                ]
              ];
              return ListView.builder(
                itemCount: rows.length,
                itemBuilder: (ctx, pos) {
                  final row = rows[pos];
                  if (row is (String, int)) {
                    final (gname, count) = row;
                    final collapsed = _siteGroupCollapsed(gname);
                    return InkWell(
                      onTap: () => setState(() {
                        if (gname == '未分组') {
                          _ungroupedCollapsed = !_ungroupedCollapsed;
                        } else if (!_expandedSiteGroups.remove(gname)) {
                          _expandedSiteGroups.add(gname);
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                        child: Row(children: [
                          const Icon(Icons.folder_outlined, size: 18),
                          const SizedBox(width: 6),
                          Text(gname,
                              style: const TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w600)),
                          const SizedBox(width: 8),
                          Text('$count',
                              style: TextStyle(
                                  color: Theme.of(ctx)
                                      .colorScheme
                                      .onSurfaceVariant)),
                          AnimatedRotation(
                            turns: collapsed ? -0.25 : 0,
                            duration: const Duration(milliseconds: 180),
                            child: Icon(Icons.expand_more,
                                color: Theme.of(ctx)
                                    .colorScheme
                                    .onSurfaceVariant),
                          ),
                        ]),
                      ),
                    );
                  }
                  final i = row as int;
                  final site = sites[i];
                  final pref = _pref(site);
                  final r = _results[i];
                  final grey = pref.enabled
                      ? null
                      : Theme.of(ctx).colorScheme.onSurfaceVariant;
                  // 每源独立边框卡（2026-12-21 参考图）：明显描边+
                  // 圆角+轻阴影，卡间距隔开，开关/三点保留。
                  return SwipeDelete(
                    key: ValueKey('site-${site.key}|${site.api}'),
                    borderRadius: 18,
                    margin: const EdgeInsets.fromLTRB(16, 5, 16, 5),
                    onDelete: () => _deleteSite(site),
                    child: Opacity(
                    opacity: pref.enabled ? 1 : 0.55,
                    child: Container(
                      decoration: BoxDecoration(
                        color: Theme.of(ctx).colorScheme.surface,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                            color: Theme.of(ctx)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.22),
                            width: 1),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.05),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: ListTile(
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18)),
                      dense: true,
                      visualDensity:
                          const VisualDensity(horizontal: -2, vertical: -4),
                      contentPadding:
                          const EdgeInsets.fromLTRB(12, 0, 0, 0),
                      minVerticalPadding: 2,
                      minLeadingWidth: 22,
                      horizontalTitleGap: 8,
                      leading: Icon(
                        r != null
                            ? switch (r.status) {
                                SourceCheckStatus.ok => Icons.check_circle,
                                SourceCheckStatus.needAction =>
                                  Icons.warning_amber_rounded,
                                SourceCheckStatus.failed => Icons.cancel,
                                SourceCheckStatus.skipped =>
                                  Icons.remove_circle_outline,
                              }
                            : (pref.pinned
                                ? Icons.push_pin
                                : Icons.movie_outlined),
                        color: r != null
                            ? switch (r.status) {
                                SourceCheckStatus.ok => Colors.green,
                                SourceCheckStatus.needAction => Colors.orange,
                                SourceCheckStatus.failed => Colors.red,
                                SourceCheckStatus.skipped => Colors.grey,
                              }
                            : (pref.enabled ? null : Colors.grey),
                        size: 20,
                      ),
                      title: Text(
                          pref.name.isEmpty ? site.name : pref.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: grey, fontSize: 16, fontWeight: FontWeight.w600, height: 1.15)),
                      subtitle: Text(
                          withRemark(
                              r?.msg ??
                                  (!pref.enabled
                                      ? '已禁用'
                                      : (site.type == 7
                                          ? 'iDuanju 插件源'
                                          : (site.type == 3
                                              ? _spiderLabel(site)
                                              : 'CMS 源'))),
                              pref.remark),
                          // 失效原因完整展示：不截断、多行换行
                          // （2026-12-21 截图，原因被省略号吃掉）。
                          softWrap: true,
                          style: TextStyle(
                              color: grey, fontSize: 12.5, height: 1.25)),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 36,
                            height: 32,
                            child: Transform.scale(
                              scale: 0.82,
                              child: Switch(
                                value: pref.enabled,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                onChanged: (_) =>
                                    _togglePref(site, 'toggle'),
                              ),
                            ),
                          ),
                          if (_inFlight.contains(i) ||
                              (_checking && r == null))
                            const SizedBox(
                                width: 28,
                                height: 20,
                                child: Center(
                                    child: SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                            strokeWidth: 2))))
                          else
                            PopupMenuButton<String>(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 24, minHeight: 32),
                              iconSize: 20,
                              icon: const Icon(Icons.more_vert),
                              onSelected: (v) => v == 'recheck'
                                  ? _checkOne(i)
                                  : v == 'delete'
                                      ? _deleteSite(site)
                                      : _togglePref(site, v),
                              itemBuilder: (_) => [
                                const PopupMenuItem(
                                    value: 'recheck', child: Text('重新检测')),
                                const PopupMenuItem(
                                    value: 'rename',
                                    child: Text('改名 / 备注')),
                                const PopupMenuItem(
                                    value: 'group',
                                    child: Text('移动到分组')),
                                PopupMenuItem(
                                    value: 'pin',
                                    child:
                                        Text(pref.pinned ? '取消置顶' : '置顶')),
                                PopupMenuItem(
                                    value: 'toggle',
                                    child:
                                        Text(pref.enabled ? '禁用' : '启用')),
                                const PopupMenuItem(
                                    value: 'delete', child: Text('删除源')),
                              ],
                            ),
                        ],
                      ),
                      onTap: () => pref.enabled
                          ? Navigator.push(
                              context,
                              MaterialPageRoute(
                                  builder: (_) => site.type == 13
                                      ? HtmlPage(
                                          title: site.name, url: site.api)
                                      : SitePage(site: site)),
                            )
                          : ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                  content: Text('该站点已禁用，打开右侧开关启用'))),
                      ),
                    ),
                    ),
                  );
                },
              );
            }),
          ),
        ],
      ),
    );
  }
}
