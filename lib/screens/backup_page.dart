import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../services/backup.dart';
import '../services/file_pick.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/responsive.dart';

/// 备份与恢复 + 缓存分项清理（设置「缓存与数据」进入）。
/// 导出 JSON 打包分享/存文件，导入文件或粘贴文本，
/// 合并（默认去重补齐）或整段覆盖二选一。
/// 敏感项（Cookie/密码/token/API Key）永不导出，页面明示；
/// 订阅链接可能带 ticket，备份文件按私密文件保管。
class BackupPage extends StatefulWidget {
  const BackupPage({super.key});

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  Map<String, int> _counts = {};
  final Set<String> _selected = {...BackupService.sections};
  List<CacheCategory> _caches = [];
  bool _loadingCache = true;
  bool _busy = false;
  String? _clearingId;

  @override
  void initState() {
    super.initState();
    _loadCounts();
    _loadCaches();
  }

  Future<void> _loadCounts() async {
    final counts = await BackupService.sectionCounts();
    if (mounted) setState(() => _counts = counts);
  }

  Future<void> _loadCaches() async {
    setState(() => _loadingCache = true);
    final caches = await CacheService.measureAll();
    if (!mounted) return;
    setState(() {
      _caches = caches;
      _loadingCache = false;
    });
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  String _fileName() {
    final now = DateTime.now();
    String p2(int n) => n.toString().padLeft(2, '0');
    return 'sorce-backup-${now.year}${p2(now.month)}${p2(now.day)}'
        '-${p2(now.hour)}${p2(now.minute)}.json';
  }

  Future<String?> _exportText() async {
    if (_selected.isEmpty) {
      _toast('先勾选要备份的内容');
      return null;
    }
    final data = await BackupService.exportData(_selected);
    return BackupService.encode(data);
  }

  /// 导出到文件：系统保存对话框选位置；平台不支持时落到
  /// App 文档目录 backup/ 并给出路径。
  Future<void> _exportToFile() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final text = await _exportText();
      if (text == null) return;
      final name = _fileName();
      String? path;
      try {
        path = await FilePicker.platform.saveFile(
          dialogTitle: '保存 Sorce 备份',
          fileName: name,
          type: FileType.custom,
          allowedExtensions: ['json'],
          bytes: Uint8List.fromList(utf8.encode(text)),
        );
      } catch (_) {
        path = null;
      }
      if (path != null) {
        _toast('备份已保存：$name');
        return;
      }
      // 用户取消与平台不支持无法区分：再确认是否存到 App 目录，
      // 避免取消了还硬塞一份文件。
      if (!mounted) return;
      final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('保存到 App 文档目录？'),
              content: const Text('没有选保存位置。可以先存到 App 文档目录的 '
                  'backup 文件夹，之后用文件管理器取走；'
                  '或取消后改用「复制备份文本」。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('保存')),
              ],
            ),
          ) ??
          false;
      if (!ok) return;
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory('${docs.path}/backup');
      await dir.create(recursive: true);
      final file = File('${dir.path}/$name');
      await file.writeAsString(text, flush: true);
      _toast('备份已保存到 ${file.path}');
    } catch (e) {
      _toast('导出失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportToClipboard() async {
    final text = await _exportText();
    if (text == null) return;
    await Clipboard.setData(ClipboardData(text: text));
    _toast('备份文本已复制（${(text.length / 1024).toStringAsFixed(1)} KB），'
        '粘贴保存即可，勿发给他人');
  }

  Future<void> _importFromFile() async {
    try {
      final result = await FilePick.pick(
        type: FileType.custom,
        allowedExtensions: ['json', 'txt'],
        withData: true,
      );
      final file = result?.files.firstOrNull;
      if (file == null) return;
      final text = file.bytes != null
          ? utf8.decode(file.bytes!)
          : await File(file.path!).readAsString();
      await _previewImport(text);
    } catch (e) {
      _toast('读取备份失败：$e');
    }
  }

  Future<void> _importFromPaste() async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('粘贴备份文本'),
        content: TextField(
          controller: ctl,
          maxLines: 8,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            hintText: '粘贴 sorce-backup JSON 全文',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('下一步')),
        ],
      ),
    );
    if (text == null || text.isEmpty) return;
    await _previewImport(text);
  }

  /// 导入预览：勾选段 + 合并/覆盖，确认后执行并报告条数。
  Future<void> _previewImport(String text) async {
    final Map<String, dynamic> backup;
    try {
      backup = BackupService.decode(text);
    } catch (e) {
      _toast('$e');
      return;
    }
    final counts = BackupService.previewCounts(backup);
    if (counts.isEmpty) {
      _toast('备份文件里没有可导入的内容');
      return;
    }
    final picked = {...counts.keys};
    var overwrite = false;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('导入备份'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final s in BackupService.sections)
                  if (counts.containsKey(s))
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                          '${BackupService.sectionLabel(s)}（${counts[s]} 条）'),
                      value: picked.contains(s),
                      onChanged: (v) => setLocal(() =>
                          v == true ? picked.add(s) : picked.remove(s)),
                    ),
                const SizedBox(height: 8),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('合并')),
                    ButtonSegment(value: true, label: Text('覆盖')),
                  ],
                  selected: {overwrite},
                  onSelectionChanged: (v) =>
                      setLocal(() => overwrite = v.first),
                ),
                const SizedBox(height: 8),
                Text(
                  overwrite
                      ? '覆盖：勾选段整段替换为备份内容，本地独有条目会被删掉。'
                      : '合并：本地条目保留，备份里缺的补进来，不覆盖手改的名字/备注。',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed:
                    picked.isEmpty ? null : () => Navigator.pop(ctx, true),
                child: const Text('导入')),
          ],
        ),
      ),
    );
    if (go != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await BackupService.importData(backup,
          selected: picked, overwrite: overwrite);
      await _loadCounts();
      final summary = result.entries
          .map((e) =>
              '${BackupService.sectionLabel(e.key)} ${overwrite ? '写入' : '新增'} ${e.value} 条')
          .join('，');
      _toast('导入完成：$summary。订阅/收藏回对应页刷新可见，'
          '主题等设置可能需重启 App 生效');
    } catch (e) {
      _toast('导入失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearCache(CacheCategory c) async {
    final warn = switch (c.id) {
      CacheService.offline => '已离线下载的视频/漫画会被删除，需要时重新下载。',
      CacheService.danmaku => '你导入的本地弹幕文件也会被删除。',
      _ => '不影响订阅、收藏和历史，下次打开自动重新拉取。',
    };
    final ok = await confirmDelete(context,
        title: '清理${c.label}',
        content: '当前占用 ${c.sizeLabel}（${c.files} 个文件）。$warn',
        confirmLabel: '清理');
    if (!ok || !mounted) return;
    setState(() => _clearingId = c.id);
    try {
      final freed = await CacheService.clear(c.id);
      _toast('${c.label}已清理（约 '
          '${(freed / 1024 / 1024).toStringAsFixed(1)} MB）');
      await _loadCaches();
    } catch (e) {
      _toast('清理失败：$e');
    } finally {
      if (mounted) setState(() => _clearingId = null);
    }
  }

  Future<void> _clearAllCaches() async {
    final total = _caches.fold<int>(0, (a, c) => a + c.bytes);
    final ok = await confirmDelete(context,
        title: '清理全部缓存',
        content: '共约 ${(total / 1024 / 1024).toStringAsFixed(1)} MB。'
            '含离线下载内容与本地导入弹幕，清理后需重新下载/导入；'
            '订阅、收藏、历史不受影响。',
        confirmLabel: '全部清理');
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      var freed = 0;
      for (final c in _caches) {
        freed += await CacheService.clear(c.id);
      }
      _toast('缓存已全部清理（约 '
          '${(freed / 1024 / 1024).toStringAsFixed(1)} MB）');
      await _loadCaches();
    } catch (e) {
      _toast('清理失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.only(top: 24, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );

  @override
  Widget build(BuildContext context) {
    final totalCache = _caches.fold<int>(0, (a, c) => a + c.bytes);
    return Scaffold(
      appBar: AppBar(title: const Text('备份与缓存')),
      body: ListView(
        padding: centeredPadding(context, bottom: 32),
        children: [
          _sectionTitle('数据备份'),
          Card(
            child: Column(
              children: [
                for (final s in BackupService.sections) ...[
                  CheckboxListTile(
                    secondary: Icon(switch (s) {
                      BackupService.sectionSubscriptions =>
                        Icons.subscriptions_outlined,
                      BackupService.sectionFavorites =>
                        Icons.star_outline,
                      BackupService.sectionHistory => Icons.history,
                      _ => Icons.settings_outlined,
                    }),
                    title: Text(
                        '${BackupService.sectionLabel(s)}（${_counts[s] ?? 0} 条）'),
                    subtitle: Text(BackupService.sectionDesc(s)),
                    value: _selected.contains(s),
                    onChanged: (v) => setState(() =>
                        v == true ? _selected.add(s) : _selected.remove(s)),
                  ),
                  if (s != BackupService.sections.last)
                    const Divider(height: 1),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _busy ? null : _exportToFile,
                  icon: const Icon(Icons.save_alt_outlined),
                  label: const Text('导出到文件'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _exportToClipboard,
                  icon: const Icon(Icons.copy_outlined),
                  label: const Text('复制备份文本'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _importFromFile,
                  icon: const Icon(Icons.folder_open_outlined),
                  label: const Text('从文件导入'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _importFromPaste,
                  icon: const Icon(Icons.content_paste_outlined),
                  label: const Text('粘贴导入'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            '不导出：源配置里的 Cookie/账号/密码/token、TMDB 与弹幕 API Key、'
            '插件验证 Cookie——换机后需重新填写。订阅链接本身可能带 ticket，'
            '备份文件请按私密文件保管，不要发给他人。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          _sectionTitle('缓存分项清理'),
          Card(
            child: _loadingCache
                ? const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  )
                : Column(
                    children: [
                      for (final c in _caches) ...[
                        ListTile(
                          leading: Icon(switch (c.id) {
                            CacheService.image => Icons.image_outlined,
                            CacheService.offline =>
                              Icons.download_done_outlined,
                            CacheService.danmaku =>
                              Icons.subtitles_outlined,
                            CacheService.module =>
                              Icons.extension_outlined,
                            _ => Icons.api_outlined,
                          }),
                          title: Text(c.label),
                          subtitle: Text(c.desc),
                          trailing: _clearingId == c.id
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2))
                              : Text(c.bytes == 0
                                  ? '无缓存'
                                  : '${c.sizeLabel}\n${c.files} 个文件',
                                  textAlign: TextAlign.right),
                          onTap: (c.bytes == 0 || _clearingId != null)
                              ? null
                              : () => _clearCache(c),
                        ),
                        if (c != _caches.last) const Divider(height: 1),
                      ],
                    ],
                  ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: (_busy || _loadingCache || totalCache == 0)
                ? null
                : _clearAllCaches,
            icon: const Icon(Icons.cleaning_services_outlined),
            label: Text('清理全部缓存'
                '（约 ${(totalCache / 1024 / 1024).toStringAsFixed(1)} MB）'),
          ),
          const SizedBox(height: 12),
          Text(
            '点某一项单独清理。导入的源文件与本地媒体不在缓存范围内，不会被清。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
