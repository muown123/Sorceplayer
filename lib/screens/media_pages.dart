import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart'
    show FilePickerResult, FileType, PlatformFile;
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import '../widgets/expandable_title.dart';
import '../widgets/clearable_search_field.dart';
import '../widgets/responsive.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/option_sheet.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../services/comic_cache.dart';
import '../services/comic_translate.dart';
import '../services/cover_image.dart';
import '../services/discover_layout.dart';
import '../services/hd_image.dart';
import '../services/favorites.dart';
import '../services/plugin_registry.dart';
import '../services/source_times.dart';
import '../services/file_pick.dart';
import '../services/local_files.dart';
import '../services/link_extract.dart';
import '../services/media_sources.dart';
import '../services/plugin_guard.dart';
import '../services/music_player_service.dart';
import '../services/tvbox.dart';
import '../services/offline.dart';
import '../services/zip_import.dart';
import '../services/store.dart';
import '../services/venera_spider.dart';
import '../widgets/glass.dart';
import 'audiobook_page.dart';
import 'group_picker.dart';
import 'name_remark_dialog.dart';
import 'source_config_page.dart';

/// 音乐 / 漫画 / 小说页面：源管理（链接+文件）、浏览、搜索、
/// 详情、漫画/小说阅读器、音乐播放器。排版仿映匣：
/// 继续阅读 / 收藏 / 浏览 + 源选择器，海报网格，黑底大标题。

const _progressKey = 'media_read_progress';
const _mediaFavKey = Favorites.mediaKey;

Future<List<Map<String, dynamic>>> _loadProgress() =>
    Store.loadJsonList(_progressKey);
Future<List<Map<String, dynamic>>> _loadMediaFavs() =>
    Store.loadJsonList(_mediaFavKey);

Future<void> _saveProgress(Map<String, dynamic> entry) async {
  if (await Store.loadIncognito()) return;
  final list = await _loadProgress()
    ..removeWhere((e) => e['key'] == entry['key'])
    ..insert(0, entry);
  await Store.saveJsonList(_progressKey, list.take(100).toList());
}

String _fmtDur(int sec) =>
    '${(sec ~/ 60).toString().padLeft(2, '0')}:${(sec % 60).toString().padLeft(2, '0')}';

Widget _cover(String url, {double? width, double? height}) {
  if (url.isEmpty) {
    return Container(
      width: width,
      height: height,
      color: const Color(0xFF2A2A2E),
      child: const Icon(Icons.image_not_supported_outlined,
          color: Colors.white38),
    );
  }
  // 封面走磁盘缓存+按显示尺寸解码，重复进入/滚动不重下。
  return CoverImage(
    url: url,
    width: width,
    height: height,
    // 详情封面常是原图（FoamGirl 走代理的原图可超 5MB），
    // 默认上限会把真图拒掉只剩黑占位；封面与正文同上限。
    maxBytes: 25 * 1024 * 1024,
    cacheWidth: ((width ?? 112) * 3).round(),
    placeholder: Container(
      width: width,
      height: height,
      color: const Color(0xFF2A2A2E),
      child: const Icon(Icons.broken_image_outlined, color: Colors.white38),
    ),
  );
}

/// 所有分类源统一菜单（订阅/直播/音乐/漫画/小说/听书同款）：
/// 复制链接/改名备注/置顶/上移/下移/禁用/移动到分组/删除。
List<PopupMenuEntry<String>> sourceMenuItems(
        {required bool pinned, required bool enabled, bool redetect = false}) =>
    [
      const PopupMenuItem(value: 'copy', child: Text('复制链接')),
      const PopupMenuItem(value: 'rename', child: Text('改名 / 备注')),
      PopupMenuItem(value: 'pin', child: Text(pinned ? '取消置顶' : '置顶')),
      const PopupMenuItem(value: 'up', child: Text('上移')),
      const PopupMenuItem(value: 'down', child: Text('下移')),
      PopupMenuItem(value: 'toggle', child: Text(enabled ? '禁用' : '启用')),
      const PopupMenuItem(value: 'group', child: Text('移动到分组')),
      if (redetect)
        const PopupMenuItem(value: 'redetect', child: Text('重新识别')),
      const PopupMenuItem(value: 'config', child: Text('源配置')),
      const PopupMenuItem(value: 'delete', child: Text('删除')),
    ];

/// 长按源条目弹同款菜单（位置取屏幕中部偏右，与三点菜单一致）。
Future<void> showSourceMenu(
    BuildContext context,
    List<PopupMenuEntry<String>> items,
    Future<void> Function(String) onSelected) async {
  final size = MediaQuery.sizeOf(context);
  final v = await showMenu<String>(
    context: context,
    position: RelativeRect.fromLTRB(
        size.width * 0.45, size.height * 0.32, 24, 0),
    items: items,
  );
  if (v != null) await onSelected(v);
}

/// 批量导入时「全部覆盖 / 全部跳过」的共享决策。
class _BatchOverwrite {
  bool? all;
}

/// 添加源：链接 / 文件（可多选批量），识别格式后保存。返回是否有成功。
Future<bool> addMediaSource(BuildContext context, MediaKind kind) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => OptionSheetBody(title: '添加${kind.label}源', children: [
          OptionTile(
            icon: Icons.link,
            title: '添加${kind.label}源链接',
            subtitle: 'iDuanju 订阅 / 单插件等链接，可一次粘贴多个',
            onTap: () => Navigator.pop(ctx, 'link'),
          ),
          OptionTile(
            icon: Icons.file_upload_outlined,
            title: '导入${kind.label}源文件',
            subtitle: '从文件 App 选择源文件，可多选批量导入',
            onTap: () => Navigator.pop(ctx, 'file'),
          ),
        ]),
  );
  if (choice == null || !context.mounted) return false;

  String? origin;
  if (choice == 'link') {
    final nameCtl = TextEditingController();
    final urlCtl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('添加${kind.label}源链接'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtl,
              decoration:
                  sourceFieldDecoration(ctx, label: '名称（可空，自动取源名）'),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: urlCtl,
              minLines: 1,
              maxLines: 5,
              decoration: sourceFieldDecoration(
                ctx,
                label: '源链接',
                hint: '可多个，换行/空格/逗号分隔',
                suffixIcon: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: FilledButton.tonalIcon(
                    onPressed: () async {
                      final data =
                          await Clipboard.getData(Clipboard.kTextPlain);
                      final text = data?.text?.trim() ?? '';
                      if (text.isEmpty) return;
                      urlCtl.text = text;
                      urlCtl.selection =
                          TextSelection.collapsed(offset: text.length);
                    },
                    icon: const Icon(Icons.content_paste, size: 18),
                    label: const Text('粘贴链接'),
                  ),
                ),
              ),
              keyboardType: TextInputType.multiline,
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
    if (ok != true || urlCtl.text.trim().isEmpty || !context.mounted) {
      return false;
    }
    origin = urlCtl.text.trim();
    final extracted = LinkExtract.extract(origin);
    if (extracted.links.length <= 1) {
      final link = extracted.links.isEmpty ? null : extracted.links.single;
      final r = await _saveEntry(context, kind, link?.url ?? origin,
          manualName: nameCtl.text.trim().isNotEmpty
              ? nameCtl.text.trim()
              : (link?.name ?? ''));
      return r.$1 == 'added' || r.$1 == 'updated';
    }
    // 批量链接：分组只选一次，逐个导入，重复可全部覆盖/全部跳过，
    // 最后汇总成功/跳过/失败及原因，不静默丢弃。
    final presetGroup = await pickGroup(context);
    if (presetGroup == null || !context.mounted) return false;
    final batch = _BatchOverwrite();
    final outcomes = <(String, String, String)>[];
    // 原文最多 4 路并发预取，保存仍逐个串行（防并发写同一
    // 列表互相覆盖、重复弹窗叠加）；总耗时约原来的 1/4。
    final prefetched = _prefetchTexts(
        [for (final link in extracted.links) link.url]);
    for (var i = 0; i < extracted.links.length; i++) {
      final link = extracted.links[i];
      if (!context.mounted) break;
      final (text, error) = await prefetched[i];
      if (error != null) {
        outcomes.add((
          link.name.isNotEmpty ? link.name : link.url,
          'failed',
          '$error'.replaceFirst('Exception: ', ''),
        ));
        continue;
      }
      final (status, detail) = await _saveEntry(context, kind, link.url,
          manualName: link.name,
          textOverride: text,
          presetGroup: presetGroup,
          batch: batch,
          quiet: true);
      outcomes.add((
        link.name.isNotEmpty ? link.name : link.url,
        status,
        detail,
      ));
    }
    for (var i = 0; i < extracted.duplicateCount; i++) {
      outcomes.add(('重复链接', 'skipped', '粘贴内容里重复，未重复导入'));
    }
    if (context.mounted) {
      await _showMediaImportSummary(context, outcomes);
    }
    return outcomes.any((o) => o.$2 == 'added' || o.$2 == 'updated');
  }

  // 文件导入（可多选批量）：复制到 App 文档目录 media_sources/<kind>/，
  // 逐个识别路由，重复可全部覆盖/全部跳过，最后汇总。
  const exts = ['json', 'js', 'idjplugin', 'txt', 'zip', 'opml', 'xml'];
  FilePickerResult? result;
  try {
    result = await FilePick.pick(
      type: FileType.custom,
      allowedExtensions: exts,
      withData: true,
      allowMultiple: true,
    );
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('$e'.replaceFirst('Exception: ', ''))));
    }
    return false;
  }
  final files = result?.files ?? const <PlatformFile>[];
  if (files.isEmpty || !context.mounted) return false;
  final batch = files.length > 1 ? _BatchOverwrite() : null;
  String? presetGroup;
  if (batch != null) {
    presetGroup = await pickGroup(context);
    if (presetGroup == null || !context.mounted) return false;
  }
  final outcomes = <(String, String, String)>[];
  for (final f in files) {
    final ext =
        f.name.contains('.') ? f.name.split('.').last.toLowerCase() : '';
    if (!exts.contains(ext)) {
      outcomes.add((f.name, 'failed', '不支持的格式 .$ext'));
      continue;
    }
    if (!context.mounted) break;
    final (status, detail) = await _importMediaFile(
        context, kind, f,
        presetGroup: presetGroup, batch: batch, quiet: batch != null);
    outcomes.add((f.name, status, detail));
  }
  final anyOk =
      outcomes.any((o) => o.$2 == 'added' || o.$2 == 'updated');
  if (batch != null && context.mounted) {
    await _showMediaImportSummary(context, outcomes);
  }
  return anyOk;
}

/// 批量预取源原文：最多 4 路并发，逐条返回 (原文, 错误)，
/// 错误不抛、由汇总如实标注。
List<Future<(String?, Object?)>> _prefetchTexts(List<String> urls) {
  var running = 0;
  final queue = <Completer<void>>[];
  Future<(String?, Object?)> one(String url) async {
    if (running >= 4) {
      final waiter = Completer<void>();
      queue.add(waiter);
      await waiter.future;
    }
    running++;
    try {
      return (await MediaSources.fetchText(url), null);
    } catch (e) {
      return (null, e);
    } finally {
      running--;
      if (queue.isNotEmpty) queue.removeAt(0).complete();
    }
  }

  return [for (final url in urls) one(url)];
}

/// 导入单个媒体源文件，返回 (状态, 说明)。
Future<(String, String)> _importMediaFile(
    BuildContext context, MediaKind kind, PlatformFile f,
    {String? presetGroup, _BatchOverwrite? batch, bool quiet = false}) async {
  void toast(String msg) {
    if (!quiet && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  try {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/media_sources/${kind.name}');
    await dir.create(recursive: true);
    final dest = File('${dir.path}/${f.name}');
    final bytes = f.bytes ??
        (f.path != null ? await File(f.path!).readAsBytes() : null);
    if (bytes == null) return ('failed', '无法读取所选文件');
    if (ZipImport.isZip(bytes) || f.name.toLowerCase().endsWith('.zip')) {
      final zip = await ZipImport.extract(bytes, f.name);
      if (!context.mounted) return ('failed', '页面已关闭');
      if (zip.format == 'ctts') {
        final group = presetGroup ?? await pickGroup(context);
        if (group == null || !context.mounted) {
          return ('skipped', '已取消选分组');
        }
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
        await MediaSources.save(MediaKind.audiobook, entries);
        MediaSources.invalidateCaches();
        toast('已导入听书插件「${zip.name}」，到「听书」页使用');
        return (oldIdx >= 0 ? 'updated' : 'added',
            oldIdx >= 0 ? '听书插件已覆盖更新' : '');
      }
      final msg = zip.format == 'cat'
          ? '这是猫源（Node 服务端 bundle），请到点播源「导入文件」添加，引擎待接入'
          : 'zip 里没有可识别的${kind.label}源';
      toast(msg);
      return ('failed', msg);
    }
    final origin = 'media_sources/${kind.name}/${f.name}';
    if (!context.mounted) return ('failed', '页面已关闭');
    // 先识别/问覆盖再写文件，取消时不破坏旧文件。
    return _saveEntry(context, kind, origin,
        textOverride: utf8.decode(bytes, allowMalformed: true),
        writeFile: () => dest.writeAsBytes(bytes, flush: true),
        presetGroup: presetGroup,
        batch: batch,
        quiet: quiet);
  } catch (e) {
    toast('导入文件失败：$e');
    return ('failed', '$e'.replaceFirst('Exception: ', ''));
  }
}

String _importStatusLabel(String st) =>
    st == 'updated' ? '覆盖' : st == 'skipped' ? '跳过' : '失败';

String _importDetailSuffix(String d) => d.isEmpty ? '' : '：$d';

/// 批量导入汇总弹窗。
Future<void> _showMediaImportSummary(
    BuildContext context, List<(String, String, String)> outcomes) async {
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

/// 返回 (状态, 说明)：added/updated/skipped/failed。
Future<(String, String)> _saveEntry(
    BuildContext context, MediaKind kind, String origin,
    {String manualName = '',
    String? textOverride,
    Future<void> Function()? writeFile,
    String? presetGroup,
    _BatchOverwrite? batch,
    bool quiet = false}) async {
  void toast(String msg) {
    if (!quiet && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  try {
    final text = textOverride ?? await MediaSources.fetchText(origin);
    final format = MediaSources.detectFormat(text);
    if (format == 'unknown') {
      toast('识别不了这个源的格式，检查链接/文件是否完整');
      return ('failed', '识别不了格式');
    }
    // 格式与页面类别对不上时指路，不乱存。
    final expect = switch (format) {
      'venera' || 'venera-repo' => MediaKind.comic,
      // Legado 按 bookSourceType 路由（压缩包先解码再判类型）
      'legado' => MediaSources.legadoKindOf(text),
      'lx' => MediaKind.music,
      'ctts' => MediaKind.audiobook,
      _ => kind,
    };
    // Legado 直接存到它自己的分类（在漫画页加漫画书源、小说页加
    // 小说书源、听书页加音频源都对得上；对不上时下方指路）。
    final targetKind = format == 'legado' ? expect : kind;
    if (expect != kind && targetKind == kind) {
      toast('这是${expect.label}源，请到「${expect.label}」页添加');
      return ('failed', '这是${expect.label}源，请到「${expect.label}」页添加');
    }
    final name = manualName.isNotEmpty
        ? manualName
        : MediaSources.suggestName(origin, text, format);
    final entries = await MediaSources.load(targetKind);
    final idx = entries.indexWhere((e) => e.origin == origin);
    final version = TvBox.parseVersion(text) ?? '';
    var group = idx >= 0 ? entries[idx].group : '';
    if (idx < 0) {
      if (presetGroup != null) {
        group = presetGroup;
      } else {
        if (!context.mounted) return ('failed', '页面已关闭');
        final picked = await pickGroup(context);
        if (picked == null) return ('skipped', '已取消选分组');
        group = picked;
      }
    }
    var entry = MediaSourceEntry(
      kind: targetKind,
      name: name,
      origin: origin,
      format: format,
      addedAtMs: DateTime.now().millisecondsSinceEpoch,
      version: version,
      group: group,
      userNamed: manualName.isNotEmpty,
    );
    if (idx >= 0) {
      // 覆盖更新保留用户改的名/备注/分组，自动名不覆盖 userNamed。
      final old = entries[idx];
      entry = entry.copyWith(
          group: old.group,
          remark: old.remark,
          name: old.userNamed && manualName.isEmpty ? old.name : entry.name,
          userNamed: old.userNamed || entry.userNamed,
          pinned: old.pinned,
          enabled: old.enabled,
          addedAtMs: old.addedAtMs,
          updatedAtMs: DateTime.now().millisecondsSinceEpoch);
    }
    var updated = false;
    if (idx >= 0) {
      if (!context.mounted) return ('failed', '页面已关闭');
      final bool? overwrite;
      if (batch?.all != null) {
        overwrite = batch!.all;
      } else {
        overwrite = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('该源已存在'),
            content: Text(
                '「${entries[idx].name}」已经添加过了，链接相同。${TvBox.versionLine(entries[idx].version, version)}是否覆盖更新？'),
            actions: [
              if (batch != null)
                TextButton(
                    onPressed: () {
                      batch.all = false;
                      Navigator.pop(ctx, false);
                    },
                    child: const Text('全部跳过')),
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(batch != null ? '跳过' : '取消')),
              if (batch != null)
                TextButton(
                    onPressed: () {
                      batch.all = true;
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
      if (overwrite != true) return ('skipped', '已存在，未覆盖');
      updated = true;
      entries[idx] = entry;
    } else {
      entries.add(entry);
    }
    await writeFile?.call();
    await MediaSources.save(targetKind, entries);
    // 覆盖更新后清代码缓存，下次展开强制拉新代码立即生效。
    MediaSources.invalidateCaches();
    final vText = version.isEmpty
        ? ''
        : ' v${version.replaceFirst(RegExp(r'^v', caseSensitive: false), '')}';
    toast(updated
        ? '已覆盖更新「$name」${version.isEmpty ? '（版本未知）' : '至$vText'}'
        : MediaSources.engineReady(format)
            ? '已添加「$name」$vText'
            : '已保存「$name」$vText（${MediaSources.formatLabel(format)}引擎下一版接入）');
    return (updated ? 'updated' : 'added', updated ? '已覆盖更新' : '');
  } catch (e) {
    toast('添加失败：$e');
    return ('failed', '$e'.replaceFirst('Exception: ', ''));
  }
}

/// 源管理页：列表、删除、长按复制链接、添加。
class MediaSourceManagePage extends StatefulWidget {
  final MediaKind kind;
  const MediaSourceManagePage({super.key, required this.kind});

  @override
  State<MediaSourceManagePage> createState() => _MediaSourceManagePageState();
}

class _MediaSourceManagePageState extends State<MediaSourceManagePage> {
  List<MediaSourceEntry> _entries = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await MediaSources.load(widget.kind);
    if (!mounted) return;
    setState(() {
      _entries = list;
      _loading = false;
    });
  }

  Future<void> _rename(int i) async {
    final r = await showNameRemarkDialog(context,
        name: _entries[i].name, remark: _entries[i].remark);
    if (r == null) return;
    _entries[i] = _entries[i]
        .copyWith(name: r.name, remark: r.remark, userNamed: true);
    await MediaSources.save(widget.kind, _entries);
    await _load();
  }

  /// 与点播源同款菜单动作（复制/改名/置顶/上下移/禁用/分组/重新识别/删除）。
  Future<void> _menuAction(int i, String v) async {
    final e = _entries[i];
    switch (v) {
      case 'copy':
        await Clipboard.setData(ClipboardData(text: e.origin));
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('链接已复制')));
        }
      case 'rename':
        await _rename(i);
      case 'pin':
        _entries[i] = e.copyWith(pinned: !e.pinned);
        await MediaSources.save(widget.kind, _entries);
        await _load();
      case 'toggle':
        _entries[i] = e.copyWith(enabled: !e.enabled);
        await MediaSources.save(widget.kind, _entries);
        await _load();
      case 'up':
        if (i > 0) {
          _entries.insert(i - 1, _entries.removeAt(i));
          await MediaSources.save(widget.kind, _entries);
          await _load();
        }
      case 'down':
        if (i < _entries.length - 1) {
          _entries.insert(i + 1, _entries.removeAt(i));
          await MediaSources.save(widget.kind, _entries);
          await _load();
        }
      case 'group':
        final picked = await pickGroup(context, current: e.group);
        if (picked == null) return;
        _entries[i] = e.copyWith(group: picked);
        await MediaSources.save(widget.kind, _entries);
        await _load();
      case 'redetect':
        try {
          final fixed = await MediaSources.redetect(e);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text(fixed.format == e.format
                    ? '格式无变化：${MediaSources.formatLabel(e.format)}'
                    : '已重新识别为 ${MediaSources.formatLabel(fixed.format)}')));
          }
        } catch (err) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('重新识别失败：$err')));
          }
        }
        await _load();
      case 'config':
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) =>
                SourceConfigPage(title: e.name, configKey: e.origin),
          ),
        );
      case 'delete':
        if (!mounted) return;
        final ok = await confirmDelete(context,
            title: '删除${widget.kind.label}源',
            content: '删除「${e.name}」？该${widget.kind.label}源将从列表移除，之后需重新添加。');
        if (!ok || !mounted) return;
        _entries.removeAt(i);
        await MediaSources.save(widget.kind, _entries);
        MediaSources.invalidateCaches();
        await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('${widget.kind.label}源管理')),
      floatingActionButton: FloatingActionButton(
        onPressed: () async {
          if (await addMediaSource(context, widget.kind)) await _load();
        },
        child: const Icon(Icons.add),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _entries.isEmpty
              ? Center(
                  child: Text('还没有${widget.kind.label}源\n点右下角 + 添加链接或文件',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)))
              : ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: _entries.length,
                  itemBuilder: (ctx, i) {
                    final e = _entries[i];
                    return Card(
                      child: ListTile(
                        leading: Icon(e.isFile
                            ? Icons.insert_drive_file_outlined
                            : Icons.link),
                        title: Text(e.name,
                            style: e.enabled
                                ? null
                                : TextStyle(
                                    color: Theme.of(ctx)
                                        .colorScheme
                                        .onSurfaceVariant)),
                        subtitle: Text(withRemark(
                            '${MediaSources.formatLabel(e.format)}${e.version.isEmpty ? '' : ' · v${e.version.replaceFirst(RegExp(r'^v', caseSensitive: false), '')}'}${MediaSources.engineReady(e.format) ? '' : ' · 引擎下一版'}${e.isFile ? ' · 本地文件' : ''}${SourceTimes.label(e.addedAtMs, e.updatedAtMs).isEmpty ? '' : ' · ${SourceTimes.label(e.addedAtMs, e.updatedAtMs)}'}',
                            e.remark)),
                        onLongPress: () => showSourceMenu(
                            ctx,
                            sourceMenuItems(
                                pinned: e.pinned,
                                enabled: e.enabled,
                                redetect: true),
                            (v) => _menuAction(i, v)),
                        trailing: PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert),
                          onSelected: (v) => _menuAction(i, v),
                          itemBuilder: (ctx) => sourceMenuItems(
                              pinned: e.pinned,
                              enabled: e.enabled,
                              redetect: true),
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

String _emptyHint(MediaKind kind) => switch (kind) {
      MediaKind.music => '可添加 MusicFree .js 源/订阅或 iDuanju 订阅',
      MediaKind.comic => '可添加 Venera .js 源/仓库或 iDuanju 订阅',
      MediaKind.novel => '可添加 Legado 书源或 iDuanju 订阅',
      MediaKind.audiobook => '可导入听书插件 zip，或添加 Legado 书源',
    };


/// 仓库/订阅/源包的源列表页：点仓库先看源列表（名称/版本/描述），
/// 点单个源才加载其代码进浏览；只处理当前条目，不牵连其他源。
class RepoSourceListPage extends StatefulWidget {
  final MediaKind kind;
  final MediaSourceEntry entry;
  final bool audiobook;
  const RepoSourceListPage(
      {super.key,
      required this.kind,
      required this.entry,
      this.audiobook = false});

  @override
  State<RepoSourceListPage> createState() => _RepoSourceListPageState();
}

class _RepoSourceListPageState extends State<RepoSourceListPage> {
  List<MediaPlugin> _plugins = [];

  /// 子源添加/更新时间表（键=条目origin|插件标识）。
  Map<String, ({int added, int updated, String sig})> _pluginTimes = {};
  bool _loading = true;
  String? _error;
  final _searchCtl = TextEditingController();
  String _query = '';

  /// 子源检测结果（键=manifestUrl）：ok 绿/失效红/需确认橙，
  /// 与影视订阅检测同一套显示。_checkingKeys 检测中转圈。
  final _checkResults = <String, ({int state, String msg, int ms})>{};
  final _checkingKeys = <String>{};
  bool _checking = false;
  int _checkDone = 0;
  int _checkGen = 0;

  /// 检测全部子源（漫画/小说/音乐/听书通用）：3 并发，
  /// 单源封顶 15 秒，探针模式不弹验证窗，命中标需确认。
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
    final list = List<MediaPlugin>.of(_plugins);
    setState(() {
      _checking = true;
      _checkDone = 0;
      _checkResults.clear();
      _checkingKeys.clear();
    });
    var next = 0;
    Future<void> worker() async {
      while (next < list.length && gen == _checkGen) {
        final plugin = list[next++];
        if (mounted) setState(() => _checkingKeys.add(plugin.manifestUrl));
        final sw = Stopwatch()..start();
        ({int state, String msg, int ms}) result;
        try {
          final r = await PluginGuard.probe(
                  () => IdjMedia(plugin).probe())
              .timeout(const Duration(seconds: 15));
          final need = r.msg.startsWith('需确认');
          result = (
            state: r.ok ? 0 : (need ? 1 : 2),
            msg: r.ok && sw.elapsedMilliseconds > 5000
                ? r.msg.replaceFirst('可用', '可用 · 较慢')
                : r.msg,
            ms: sw.elapsedMilliseconds,
          );
        } on TimeoutException {
          result = (state: 2, msg: '失效 · 超时（15 秒）', ms: sw.elapsedMilliseconds);
        } catch (e) {
          final msg = IdjMedia.cleanError(e);
          final need = IdjMedia.isBlockedError(msg) ||
              msg.contains('需验证') ||
              msg.contains('需授权');
          result = (
            state: need ? 1 : 2,
            msg: '${need ? '需确认' : '失效'} · $msg',
            ms: sw.elapsedMilliseconds,
          );
        }
        if (!mounted || gen != _checkGen) return;
        setState(() {
          _checkingKeys.remove(plugin.manifestUrl);
          _checkResults[plugin.manifestUrl] = result;
          _checkDone++;
        });
      }
    }

    await Future.wait([for (var i = 0; i < 3; i++) worker()]);
    if (!mounted || gen != _checkGen) return;
    setState(() => _checking = false);
    final ok = _checkResults.values.where((r) => r.state == 0).length;
    final warn = _checkResults.values.where((r) => r.state == 1).length;
    final bad = _checkResults.values.where((r) => r.state == 2).length;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('检测完成：可用 $ok · 需确认 $warn · 失效 $bad / ${list.length}')));
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      _plugins = await MediaSources.expand(widget.entry);
      // 子源时间对账：首次见到记添加、定义变化记更新。
      final prefix = '${widget.entry.origin}|';
      await SourceTimes.reconcileKeyed(prefix, {
        for (final pl in _plugins)
          '$prefix${pl.manifestUrl}': SourceTimes.sigOf(
              '${pl.name}|${pl.version}|${pl.type}|${pl.format}|${pl.description}'),
      });
      _pluginTimes = await SourceTimes.loadSiteTimes();
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final shown = _query.isEmpty
        ? _plugins
        : _plugins
            .where((p) =>
                p.name.toLowerCase().contains(_query.toLowerCase()) ||
                p.description.toLowerCase().contains(_query.toLowerCase()))
            .toList();
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.entry.name),
        actions: [
          TextButton.icon(
            onPressed: _plugins.isEmpty ? null : _runCheck,
            icon: Icon(_checking ? Icons.stop_circle_outlined : Icons.fact_check_outlined),
            label: Text(_checking ? '取消' : '检测'),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新源列表',
            onPressed: () {
              MediaSources.invalidateCaches();
              _load();
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _searchCtl,
              decoration: InputDecoration(
                hintText: '搜索源（共 ${_plugins.length} 个）',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear),
                        tooltip: '清空',
                        onPressed: () => setState(() {
                          _searchCtl.clear();
                          _query = '';
                        }),
                      ),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(28)),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _query = v.trim()),
            ),
          ),
          if (_checking || _checkResults.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(
                      value: _plugins.isEmpty
                          ? null
                          : _checkDone / _plugins.length),
                  const SizedBox(height: 6),
                  Text(_checking
                      ? '检测中 $_checkDone/${_plugins.length}…（单源最多 15 秒，可取消）'
                      : '可用 ${_checkResults.values.where((r) => r.state == 0).length} · '
                          '需确认 ${_checkResults.values.where((r) => r.state == 1).length} · '
                          '失效 ${_checkResults.values.where((r) => r.state == 2).length} / 共 ${_plugins.length}'),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text('源列表加载失败：$_error',
                              textAlign: TextAlign.center),
                        ),
                      )
                    : shown.isEmpty
                        ? Center(
                            child: Text('没有找到名字含「$_query」的源',
                                style: TextStyle(
                                    color: cs.onSurfaceVariant)))
                        : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 32),
                        itemCount: shown.length,
                        itemBuilder: (ctx, i) {
                          final plugin = shown[i];
                          final rec = _pluginTimes[
                              '${widget.entry.origin}|${plugin.manifestUrl}'];
                          final chk = _checkResults[plugin.manifestUrl];
                          final checkingOne =
                              _checkingKeys.contains(plugin.manifestUrl);
                          final sub = [
                            if (checkingOne) '检测中…',
                            if (chk != null)
                              '${chk.msg} · ${(chk.ms / 1000).toStringAsFixed(1)} 秒',
                            if (plugin.version.isNotEmpty)
                              'v${plugin.version}',
                            if (rec != null &&
                                SourceTimes.label(rec.added, rec.updated)
                                    .isNotEmpty)
                              SourceTimes.label(rec.added, rec.updated),
                            if (plugin.description.isNotEmpty)
                              plugin.description,
                          ].join(' · ');
                          return ListTile(
                            leading: checkingOne
                                ? const SizedBox(
                                    width: 24,
                                    height: 24,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2.5))
                                : Icon(
                                    chk != null
                                        ? switch (chk.state) {
                                            0 => Icons.check_circle,
                                            1 => Icons.warning_amber_rounded,
                                            _ => Icons.cancel,
                                          }
                                        : switch (widget.kind) {
                                            MediaKind.music =>
                                              Icons.music_note,
                                            MediaKind.comic =>
                                              Icons.menu_book,
                                            MediaKind.novel => Icons.book,
                                            MediaKind.audiobook =>
                                              Icons.headphones,
                                          },
                                    color: chk != null
                                        ? switch (chk.state) {
                                            0 => Colors.green,
                                            1 => Colors.orange,
                                            _ => Colors.red,
                                          }
                                        : cs.primary,
                                  ),
                            title: Text(plugin.name),
                            subtitle: sub.isEmpty
                                ? null
                                : Text(sub,
                                    maxLines: chk != null && chk.state != 0
                                        ? null
                                        : 2,
                                    overflow: chk != null && chk.state != 0
                                        ? null
                                        : TextOverflow.ellipsis),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => MediaHomePage(
                                  kind: widget.kind,
                                  audiobook: widget.audiobook,
                                  initialPlugin: plugin,
                                  onlyEntry: widget.entry,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

/// 音乐/漫画/小说主页（仿映匣漫画页排版）。
class MediaHomePage extends StatefulWidget {
  final MediaKind kind;

  /// 听书流程：选书进详情后章节点开进朗读/音频播放。
  final bool audiobook;
  final MediaPlugin? initialPlugin;

  /// 从点播源页点某个源条目进来时带上，默认选中该条目展开的第一个插件
  /// （仓库/订阅展开多个时定位到被点的那个源，不总是列表第一个）。
  final MediaSourceEntry? initialEntry;

  /// 只加载这一个条目（从点播源点某个源/仓库列表点单个源进来）：
  /// 不牵连展开其他已导入条目。
  final MediaSourceEntry? onlyEntry;
  const MediaHomePage(
      {super.key,
      required this.kind,
      this.audiobook = false,
      this.initialPlugin,
      this.initialEntry,
      this.onlyEntry});

  @override
  State<MediaHomePage> createState() => _MediaHomePageState();
}

class _MediaHomePageState extends State<MediaHomePage> {
  List<MediaSourceEntry> _entries = [];
  List<MediaPlugin> _plugins = [];
  MediaPlugin? _plugin;
  List<({String id, String name})> _cats = [];
  String? _catId;
  List<MediaItem> _items = [];
  List<Map<String, dynamic>> _tracks = [];
  List<Map<String, dynamic>> _progress = [];
  List<Map<String, dynamic>> _favs = [];
  bool _loading = true;
  String? _error;

  /// 源首页继续阅读 / 收藏显隐（设置里可关，默认显示）。
  bool _showContinue = true;
  bool _showFavorites = true;

  /// 加载步骤（崩溃/卡死时页面能看出卡在哪一步）。
  String _step = '';
  final _searchCtl = TextEditingController();

  MediaKind get kind => widget.kind;
  bool get _isMusic => kind == MediaKind.music;

  /// 听书流程：kind=audiobook 或从听书页带 audiobook 标记进来，
  /// 标题/浏览/搜索都按听书显示，不再落成「小说」。
  bool get _isAudiobook => widget.audiobook || kind == MediaKind.audiobook;
  String get _label => _isAudiobook ? '听书' : kind.label;

  @override
  void initState() {
    super.initState();
    _loadAll();
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    setState(() {
      _loading = true;
      _error = null;
      _step = '';
    });
    try {
      // 本地读取全部并行发起，不串行等（进入漫画页先快一截）。
      final entriesF = widget.onlyEntry != null
          ? Future.value([widget.onlyEntry!])
          : MediaSources.load(kind);
      final togglesF = DiscoverLayout.loadMediaHomeToggles();
      final progressF = _loadProgress();
      final favsF = _loadMediaFavs();
      final disabledF = PluginRegistry.disabledManifests();
      _entries = await entriesF;
      final disabled = await disabledF;
      final enabled = _entries.where((e) => e.enabled).toList();

      Future<List<MediaPlugin>> expandOne(MediaSourceEntry e) async {
        try {
          return (await MediaSources.expand(e))
              .where((pl) => !disabled.contains(pl.manifestUrl))
              .toList();
        } catch (_) {
          return <MediaPlugin>[];
        }
      }

      // 优先展开要浏览的那个源（指定源/上次源所在条目/第一个），
      // 先出列表；其余源后台展开供切换，不拖住进入
      // （原先全部展开完才浏览，源多时进漫画页干等）。
      var priority = 0;
      for (var i = 0; i < enabled.length; i++) {
        if (enabled[i].origin == widget.initialEntry?.origin ||
            enabled[i].origin == _plugin?.manifestUrl) {
          priority = i;
          break;
        }
      }
      final expanded = List<List<MediaPlugin>?>.filled(enabled.length, null);
      if (enabled.isNotEmpty) {
        expanded[priority] = await expandOne(enabled[priority]);
      }
      // 优先源展开为空（失效/被停用）才等全部展开找可用源。
      if (enabled.isEmpty || (expanded[priority]?.isEmpty ?? true)) {
        final all = await Future.wait(enabled.map(expandOne));
        for (var i = 0; i < enabled.length; i++) {
          expanded[i] = all[i];
        }
      }
      void rebuildPlugins() {
        _plugins = [];
        for (final list in expanded) {
          if (list != null) _plugins.addAll(list);
        }
      }

      rebuildPlugins();
      if (_plugin == null ||
          !_plugins.any((p) => p.manifestUrl == _plugin!.manifestUrl)) {
        MediaPlugin? preferred;
        for (final p in _plugins) {
          if (p.manifestUrl == widget.initialPlugin?.manifestUrl) {
            preferred = p;
            break;
          }
        }
        // 从点播订阅点进的媒体插件不在媒体条目里：直接选中
        // 它并置入切换列表，不落到别的源/空页。
        if (preferred == null && widget.initialPlugin != null) {
          preferred = widget.initialPlugin;
          _plugins = [preferred!, ..._plugins];
        }
        _plugin =
            preferred ?? (_plugins.isEmpty ? null : _plugins.first);
      }
      // 浏览与本地数据（开关/进度/收藏）、其余源展开并行。
      final Future<void> browseF;
      if (_plugin != null) {
        browseF = _loadBrowse();
      } else {
        browseF = Future<void>.value();
      }
      final restF = () async {
        var changed = false;
        await Future.wait([
          for (var i = 0; i < enabled.length; i++)
            if (expanded[i] == null)
              expandOne(enabled[i]).then((list) {
                expanded[i] = list;
                changed = true;
              }),
        ]);
        if (changed && mounted) setState(rebuildPlugins);
      }();
      final toggles = await togglesF;
      _showContinue = toggles.continueReading;
      _showFavorites = toggles.favorites;
      _progress = (await progressF)
          .where((e) => e['kind'] == kind.name)
          .toList();
      // 听书流程收藏 kind=audiobook，Legado 书源旧收藏 kind=novel，一并显示。
      _favs = (await favsF)
          .where((e) => _isAudiobook
              ? (e['kind'] == 'audiobook' || e['kind'] == 'novel')
              : e['kind'] == kind.name)
          .toList();
      await browseF;
      // 其余源展开不阻塞首屏，后台补齐切换列表。
      unawaited(restF);
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _loadBrowse() async {
    final plugin = _plugin;
    if (plugin == null) return;
    final media = IdjMedia(plugin);
    if (_isMusic) {
      // 音乐默认榜单；失败显示原因（不再静默，用户能看出卡在哪），
      // 仍可搜索。展开/加载全程有桥层超时兜底，不闪退。
      if (mounted) setState(() => _step = '加载榜单：${plugin.name}…');
      try {
        final charts = await media.charts();
        _tracks = charts.isEmpty ? [] : charts.first.tracks;
        if (_tracks.isEmpty) _error = '榜单为空，可直接搜索歌曲';
      } catch (e) {
        _tracks = [];
        _error = '榜单加载失败：$e（可直接搜索，或切换源）';
      }
      return;
    }
    final (cats, items) = await media.home();
    _cats = cats;
    _catId = null;
    _items = items;
    _prefetchItems(media, items);
  }

  /// 预取前几本详情+首屏封面，点开秒显（后台，不阻塞列表）。
  void _prefetchItems(IdjMedia media, List<MediaItem> items) {
    if (_isMusic) return;
    for (final it in items.take(6)) {
      media.prefetchDetail(it.id);
    }
    CoverImage.prefetchAll([
      for (final it in items.take(12))
        if (it.cover.isNotEmpty)
          (url: it.cover, headers: const <String, String>{}),
    ]);
  }

  Future<void> _pickCategory(String? id) async {
    final plugin = _plugin;
    if (plugin == null) return;
    setState(() {
      _loading = true;
      _catId = id;
    });
    try {
      final media = IdjMedia(plugin);
      if (id == null) {
        final home = await media.home();
        _items = home.$2;
      } else {
        _items = await media.category(id, 1);
      }
      _prefetchItems(media, _items);
      _error = null;
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _search(String keyword) async {
    final plugin = _plugin;
    if (plugin == null || keyword.trim().isEmpty) return;
    setState(() => _loading = true);
    try {
      final media = IdjMedia(plugin);
      if (_isMusic) {
        _tracks = await media.musicSearch(keyword.trim(), 1);
        if (_tracks.isEmpty) _error = '没搜到，换个关键词或换个源试试';
      } else {
        _items = await media.search(keyword.trim(), 1);
        _prefetchItems(media, _items);
        _catId = null;
        if (_items.isEmpty) _error = '没搜到，换个关键词或换个源试试';
      }
    } catch (e) {
      _error = '搜索失败：$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _switchPlugin() async {
    if (_plugins.isEmpty) return;
    final picked = await showModalBottomSheet<MediaPlugin>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('切换源')),
            for (final p in _plugins)
              ListTile(
                title: Text(p.name),
                trailing: p.manifestUrl == _plugin?.manifestUrl
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(ctx, p),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked.manifestUrl == _plugin?.manifestUrl) return;
    setState(() {
      _plugin = picked;
      _loading = true;
      _error = null;
    });
    try {
      await _loadBrowse();
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  void _openItem(MediaItem item) {
    final plugin = _plugin;
    if (plugin == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            MediaDetailPage(
                kind: kind,
                plugin: plugin,
                item: item,
                audiobook: _isAudiobook),
      ),
    ).then((_) => _loadAll());
  }

  void _openProgress(Map<String, dynamic> e) {
    final plugin = MediaPlugin.fromJson(
        (e['plugin'] as Map).cast<String, dynamic>());
    if (e['kind'] == 'music' && e['track'] is Map) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => MusicPlayerPage(
            plugin: plugin,
            tracks: [(e['track'] as Map).cast<String, dynamic>()],
            index: 0,
          ),
        ),
      ).then((_) => _loadAll());
      return;
    }
    _plugin = plugin;
    _openItem(MediaItem(
      id: '${e['itemId']}',
      title: '${e['title']}',
      cover: '${e['cover'] ?? ''}',
    ));
  }

  /// [compact] 给继续阅读/收藏用：标题小一号、上下收窄，
  /// 把版面让给源本身的内容。
  Widget _sectionTitle(String title, {bool compact = false}) => Padding(
        padding: compact
            ? const EdgeInsets.fromLTRB(16, 12, 16, 6)
            : const EdgeInsets.fromLTRB(16, 20, 16, 10),
        child: Row(
          children: [
            Text(title,
                style: TextStyle(
                    fontSize: compact ? 16 : 20,
                    fontWeight: FontWeight.w600)),
            const Spacer(),
            Icon(Icons.chevron_right,
                size: compact ? 20 : null,
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ],
        ),
      );

  /// [compact] = 继续阅读/收藏的小卡：68 宽、封面 68×90（音乐方图
  /// 68×68）、标题单行；默认大卡只给浏览网格用。
  Widget _posterCard({
    required String title,
    required String cover,
    required String subtitle,
    required VoidCallback onTap,
    bool compact = false,
  }) {
    final w = compact ? 68.0 : 112.0;
    final h = compact ? (_isMusic ? 68.0 : 90.0) : 150.0;
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: w,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(compact ? 8 : 12),
              child: _cover(cover, width: w, height: h),
            ),
            SizedBox(height: compact ? 4 : 6),
            Text(title,
                maxLines: compact ? 1 : 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: compact ? 12 : 14)),
            if (subtitle.isNotEmpty)
              Text(subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      TextStyle(
                          fontSize: compact ? 11 : 12,
                          color: Theme.of(context)
                              .colorScheme
                              .onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Widget _trackTile(Map<String, dynamic> t, int index) {
    return ListTile(
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: _cover('${t['cover'] ?? ''}', width: 48, height: 48),
      ),
      title: Text('${t['title'] ?? ''}',
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
          '${t['artist'] ?? ''}${(t['album'] ?? '').toString().isNotEmpty ? ' · ${t['album']}' : ''}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(_fmtDur((t['duration'] as num?)?.toInt() ?? 0),
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
          Builder(builder: (ctx) {
            final plugin = _plugin;
            final fav = plugin != null &&
                _favs.any((e) => e['key'] == Favorites.musicKey(plugin, t));
            return IconButton(
              tooltip: fav ? '取消收藏' : '收藏',
              icon: Icon(fav ? Icons.favorite : Icons.favorite_border,
                  color: fav ? Colors.pinkAccent : null),
              onPressed: plugin == null
                  ? null
                  : () async {
                      final now = await Favorites.toggleMedia(
                          Favorites.musicEntry(plugin, t));
                      _favs = (await _loadMediaFavs())
                          .where((e) => e['kind'] == 'music')
                          .toList();
                      if (mounted) {
                        setState(() {});
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content:
                                Text(now ? '已收藏到我喜欢的歌曲' : '已取消收藏')));
                      }
                    },
            );
          }),
        ],
      ),
      onTap: () {
        final plugin = _plugin;
        if (plugin == null) return;
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => MusicPlayerPage(
                plugin: plugin, tracks: _tracks, index: index),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      floatingActionButton: _isMusic ? const _MusicFab() : null,
      floatingActionButtonLocation: const _RightMiddleFabLocation(),
      appBar: AppBar(
        title: Text(_label),
        actions: [
          IconButton(
            tooltip: '源管理',
            icon: const Icon(Icons.tune),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => MediaSourceManagePage(kind: kind)),
            ).then((_) => _loadAll()),
          ),
        ],
      ),
      body: _loading
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const CircularProgressIndicator(),
                if (_step.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(_step,
                      style: Theme.of(context).textTheme.bodySmall),
                ],
              ]),
            )
          : RefreshIndicator(
              onRefresh: () async { IdjMedia.clearResultCache(); await _loadAll(); },
              child: ListView(
                children: [
                  // 继续阅读/收藏只占小一行（封面 68×90、标题单行），
                  // 版面主要给下面的源内容；设置里可整栏关掉。
                  if (!_isMusic && _showContinue && _progress.isNotEmpty) ...[
                    _sectionTitle(_isAudiobook ? '继续听' : '继续阅读',
                        compact: true),
                    SizedBox(
                      height: 126,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: _progress.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 10),
                        itemBuilder: (ctx, i) {
                          final e = _progress[i];
                          return _posterCard(
                            title: '${e['title']}',
                            cover: '${e['cover'] ?? ''}',
                            subtitle: '${e['chapterName'] ?? ''}',
                            onTap: () => _openProgress(e),
                            compact: true,
                          );
                        },
                      ),
                    ),
                  ],
                  if (_showFavorites && _favs.isNotEmpty) ...[
                    _sectionTitle(_isMusic ? '我喜欢的歌曲' : '收藏',
                        compact: true),
                    SizedBox(
                      height: _isMusic ? 104 : 126,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        itemCount: _favs.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 10),
                        itemBuilder: (ctx, i) {
                          final e = _favs[i];
                          return _posterCard(
                            title: '${e['title']}',
                            cover: '${e['cover'] ?? ''}',
                            subtitle: '${e['pluginName'] ?? ''}',
                            onTap: () => _openProgress(e),
                            compact: true,
                          );
                        },
                      ),
                    ),
                  ],
                  _sectionTitle(_isMusic ? '浏览音乐' : '浏览$_label'),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        Expanded(
                          child: FilledButton.tonal(
                            onPressed: _switchPlugin,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Flexible(
                                  child: Text(
                                      _plugin?.name ??
                                          (_entries.isEmpty
                                              ? '未添加源'
                                              : '已保存 ${_entries.length} 个源'),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                ),
                                const Icon(Icons.chevron_right, size: 18),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        IconButton.filledTonal(
                          tooltip: '添加源',
                          icon: const Icon(Icons.add),
                          onPressed: () async {
                            if (await addMediaSource(context, kind)) {
                              await _loadAll();
                            }
                          },
                        ),
                        const SizedBox(width: 6),
                        IconButton.filledTonal(
                          tooltip: '切换源',
                          icon: const Icon(Icons.swap_horiz),
                          onPressed: _switchPlugin,
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                    child: ClearableSearchField(
                      controller: _searchCtl,
                      decoration: InputDecoration(
                        hintText: _isMusic ? '搜索歌曲 / 歌手' : '搜索$_label',
                        prefixIcon: const Icon(Icons.search),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(28),
                          borderSide: BorderSide.none,
                        ),
                        filled: true,
                      ),
                      textInputAction: TextInputAction.search,
                      onSubmitted: _search,
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(_error!,
                          style: const TextStyle(color: Colors.orangeAccent)),
                    ),
                  if (_plugin == null)
                    Padding(
                      padding: const EdgeInsets.all(32),
                      child: Column(
                        children: [
                          Text(
                              _entries.isEmpty
                                  ? '还没有$_label源\n${_emptyHint(kind)}'
                                  : '已保存 ${_entries.length} 个源，但暂时加载失败\n${_emptyHint(kind)}\n可在源管理里点「重新识别」重试',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
                          const SizedBox(height: 16),
                          FilledButton(
                            onPressed: () async {
                              if (await addMediaSource(context, kind)) {
                                await _loadAll();
                              }
                            },
                            child: Text('添加$_label源'),
                          ),
                        ],
                      ),
                    )
                  else if (_isMusic)
                    ..._tracks.asMap().entries.map(
                        (e) => _trackTile(e.value, e.key))
                  else ...[
                    if (_cats.isNotEmpty)
                      SizedBox(
                        height: 44,
                        child: LiquidChipRow(
                          labels: [
                            '推荐',
                            for (final c in _cats) c.name
                          ],
                          selectedIndex: _catId == null
                              ? 0
                              : _cats.indexWhere((c) => c.id == _catId) + 1,
                          onTap: (i) => _pickCategory(
                              i == 0 ? null : _cats[i - 1].id),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate:
                            SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: posterColumns(context),
                          mainAxisSpacing: 16,
                          crossAxisSpacing: 12,
                          childAspectRatio: 0.52,
                        ),
                        itemCount: _items.length,
                        itemBuilder: (ctx, i) {
                          final item = _items[i];
                          return _posterCard(
                            title: item.title,
                            cover: item.cover,
                            subtitle: item.remarks.isNotEmpty
                                ? item.remarks
                                : item.author,
                            onTap: () => _openItem(item),
                          );
                        },
                      ),
                    ),
                  ],
                  const SizedBox(height: 24),
                ],
              ),
            ),
    );
  }
}


/// 漫画下载选择：当前章 / 选章节多选 / 全部章节，不再点下载就全下。
Future<void> showComicDownloadSheet(
  BuildContext context, {
  required MediaPlugin plugin,
  required String itemId,
  required String title,
  required String cover,
  required List<MediaChapter> chapters,
  required int currentIndex,
  VoidCallback? onDone,
}) async {
  if (chapters.isEmpty) return;
  final downloaded = await Offline.downloadedComicIds(title, plugin.name);
  bool isDone(int i) =>
      downloaded.contains(Offline.comicId(title, chapters[i].name, plugin.name));
  final doneCount = [for (var i = 0; i < chapters.length; i++) i]
      .where(isDone)
      .length;
  if (!context.mounted) return;

  Future<void> start(List<int> indices) async {
    final media = IdjMedia(plugin);
    await runComicDownload(context, title, (onProgress, control) {
      return Offline.downloadComicChapters(
        title: title,
        coverUrl: cover,
        sourceName: plugin.name,
        control: control,
        onProgress: onProgress,
        chapters: [
          for (final i in indices)
            (
              name: chapters[i].name,
              fetchImages: () => media.pages(itemId, chapters[i].id),
            )
        ],
      );
    });
    onDone?.call();
  }

  Future<void> pick() async {
    final selected = <int>{
      if (!isDone(currentIndex)) currentIndex,
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('选择要下载的章节（已选 ${selected.length}）'),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    TextButton(
                      onPressed: () => setLocal(() {
                        for (var i = 0; i < chapters.length; i++) {
                          if (!isDone(i)) selected.add(i);
                        }
                      }),
                      child: const Text('全选未下载'),
                    ),
                    TextButton(
                      onPressed: () => setLocal(() {
                        final next = <int>{};
                        for (var i = 0; i < chapters.length; i++) {
                          if (!isDone(i) && !selected.contains(i)) {
                            next.add(i);
                          }
                        }
                        selected
                          ..clear()
                          ..addAll(next);
                      }),
                      child: const Text('反选'),
                    ),
                    TextButton(
                      onPressed: () => setLocal(selected.clear),
                      child: const Text('清空'),
                    ),
                  ],
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: chapters.length,
                    itemBuilder: (ctx, i) => CheckboxListTile(
                      dense: true,
                      value: isDone(i) || selected.contains(i),
                      onChanged: isDone(i)
                          ? null
                          : (v) => setLocal(() {
                                if (v == true) {
                                  selected.add(i);
                                } else {
                                  selected.remove(i);
                                }
                              }),
                      title: Text(chapters[i].name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: isDone(i) ? const Text('已下载') : null,
                      secondary: isDone(i)
                          ? const Icon(Icons.check_circle,
                              color: Colors.green, size: 20)
                          : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(ctx, true),
              child: Text('下载 ${selected.length} 章'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && selected.isNotEmpty && context.mounted) {
      await start(selected.toList()..sort());
    }
  }

  await showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.download),
            title: Text('下载当前章「${chapters[currentIndex].name}」'),
            subtitle: isDone(currentIndex) ? const Text('已下载') : null,
            enabled: !isDone(currentIndex),
            onTap: () {
              Navigator.pop(ctx);
              start([currentIndex]);
            },
          ),
          ListTile(
            leading: const Icon(Icons.checklist),
            title: const Text('选择章节下载'),
            subtitle: Text('共 ${chapters.length} 章，已下载 $doneCount 章'),
            onTap: () {
              Navigator.pop(ctx);
              pick();
            },
          ),
          ListTile(
            leading: const Icon(Icons.library_add_check_outlined),
            title: const Text('下载全部章节'),
            subtitle: Text(doneCount > 0
                ? '已下载的 $doneCount 章自动跳过'
                : '共 ${chapters.length} 章'),
            onTap: () {
              Navigator.pop(ctx);
              start([for (var i = 0; i < chapters.length; i++) i]);
            },
          ),
        ],
      ),
    ),
  );
}

/// 漫画/小说详情：简介 + 章节列表 + 继续阅读 + 收藏。
class MediaDetailPage extends StatefulWidget {
  final MediaKind kind;
  final MediaPlugin plugin;
  final MediaItem item;

  /// 听书流程：章节点开进 TTS 朗读页（音频源进音频播放器）。
  final bool audiobook;
  const MediaDetailPage({
    super.key,
    required this.kind,
    required this.plugin,
    required this.item,
    this.audiobook = false,
  });

  @override
  State<MediaDetailPage> createState() => _MediaDetailPageState();
}

class _MediaDetailPageState extends State<MediaDetailPage> {
  bool _loading = true;
  String? _error;
  String _title = '';
  String _coverUrl = '';
  String _desc = '';
  String _author = '';
  // D 组详情扩展：画师/连载状态/最近更新/题材标签/章节日期。
  // 数据来自源（Venera 详情 tags 等）；源没给就留空不显示，
  // 不编造。非 Venera 源只能从列表 remarks 保守解析。
  String _artist = '';
  String _status = '';
  String _updateTime = '';
  List<String> _tags = [];
  List<String> _chapterDates = [];
  ComicBookState _bookState = ComicBookState();
  ComicCacheSettings _cacheSettings = ComicCacheSettings();
  // 章节筛选：all / unread / cached / bookmark
  String _chapterFilter = 'all';
  List<MediaChapter> _chapters = [];
  bool _fav = false;
  Map<String, dynamic>? _progress;
  Set<String> _downloadedIds = {};
  // 漫画章节预览图：当前预览章 + 图片列表（三列小图懒加载）。
  int _previewIndex = 0;
  List<({String url, Map<String, String> headers})> _previewImages = [];
  bool _previewLoading = false;
  String? _previewError;
  int _previewToken = 0;

  /// 预览检测出被拦（会员/限流）的章节下标：chip 带锁，
  /// 点阅读先提示，不进阅读器加载半天。
  final Set<int> _blockedChapters = {};
  bool _checkingChapter = false;
  // 多图章预览分批显露：一进详情只加载首图作预览，
  // 往下滚近底部（或点底部按钮）再放下一批，避免整章图一起拉。
  static const int _previewBatch = 12; // 每批 4 行三列
  int _previewVisible = 0;
  final ScrollController _detailScrollCtl = ScrollController();
  // 预览定位：查看器翻到第 N 张返回后，详情页滚到该张位置。
  final GlobalKey _previewHeaderKey = GlobalKey();
  final GlobalKey _detailListKey = GlobalKey();
  final Map<int, GlobalKey> _previewItemKeys = {};

  @override
  void dispose() {
    _detailScrollCtl.dispose();
    super.dispose();
  }

  void _onDetailScroll() {
    if (!_detailScrollCtl.hasClients) return;
    final pos = _detailScrollCtl.position;
    if (pos.pixels >= pos.maxScrollExtent - 600) _revealMorePreview();
  }

  void _revealMorePreview() {
    if (_previewVisible >= _previewImages.length) return;
    setState(() {
      final next = _previewVisible + _previewBatch;
      _previewVisible =
          next > _previewImages.length ? _previewImages.length : next;
    });
  }

  String get _key =>
      '${widget.kind.name}|${widget.plugin.manifestUrl}|${widget.item.id}';

  @override
  void initState() {
    super.initState();
    _title = widget.item.title;
    _coverUrl = widget.item.cover;
    _detailScrollCtl.addListener(_onDetailScroll);
    _load();
  }

  /// 日期格式化成普通日期 yyyy-MM-dd：认 ISO / 时间戳 /
  /// yyyy/MM/dd；相对时间（3天前）原样保留（是源给的数据）；
  /// 解析不了的长串丢弃，不编日期。
  static String fmtDate(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return '';
    if (RegExp(r'^\d{10,13}$').hasMatch(t)) {
      var ms = int.parse(t);
      if (t.length == 10) ms *= 1000;
      final d = DateTime.fromMillisecondsSinceEpoch(ms);
      return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
          '${d.day.toString().padLeft(2, '0')}';
    }
    final m = RegExp(r'(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(t);
    if (m != null) {
      return '${m[1]}-${m[2]!.padLeft(2, '0')}-${m[3]!.padLeft(2, '0')}';
    }
    final parsed = DateTime.tryParse(t);
    if (parsed != null) {
      return '${parsed.year}-${parsed.month.toString().padLeft(2, '0')}-'
          '${parsed.day.toString().padLeft(2, '0')}';
    }
    return t.length <= 12 ? t : '';
  }

  /// 非 Venera 源的保守解析：只从列表 remarks（短串）里
  /// 认连载状态与题材标签，认不出就留空。
  void _parseRemarksMeta() {
    final remarks = widget.item.remarks.trim();
    if (remarks.isEmpty) return;
    if (remarks.length <= 20) {
      final m = RegExp(r'(已完结|完结|连载中|连载)').firstMatch(remarks);
      if (m != null) _status = m[1]!;
    }
    if (_tags.isEmpty && remarks.length <= 80) {
      final parts = remarks
          .split(RegExp(r'[/、,，|·\s]+'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty && e.length <= 12)
          .toList();
      // 至少两个短词才当标签串，单个词多半是状态/备注
      if (parts.length >= 2) {
        _tags = parts
            .where((e) => !RegExp(r'^(已完结|完结|连载中|连载)$').hasMatch(e))
            .take(24)
            .toList();
      }
    }
  }

  Future<void> _load() async {
    try {
      var loaded = false;
      // Venera 漫画：直连原始详情拿扩展字段（作者/画师/状态/
      // 标签/更新时间/章节日期）。IdjMedia.detail 的记录类型
      // 只透传 title/cover/desc/author/chapters（media_sources
      // 不在本组可改范围），扩展字段会被剥掉，所以这里绕开它；
      // 代价是不走那层 5 分钟缓存。失败回退原路径。
      if (widget.kind == MediaKind.comic &&
          widget.plugin.format == 'venera') {
        try {
          final r = await VeneraSpider(
                  id: widget.plugin.manifestUrl, name: widget.plugin.name)
              .invokeRaw('detail', {'id': widget.item.id});
          if (r is Map) {
            _title = '${r['title'] ?? ''}'.isNotEmpty
                ? '${r['title']}'
                : _title;
            _coverUrl = widget.item.cover.isNotEmpty
                ? widget.item.cover
                : ('${r['cover'] ?? ''}'.isNotEmpty
                    ? '${r['cover']}'
                    : _coverUrl);
            _desc = '${r['desc'] ?? ''}';
            _author = '${r['author'] ?? ''}';
            _artist = '${r['artist'] ?? ''}';
            _status = '${r['status'] ?? ''}';
            _updateTime = fmtDate('${r['updateTime'] ?? ''}');
            const metaGroups = {
              '作者', '原作', '画师', '绘者', '作画', '状态', '连载状态',
              'Author', 'author', 'Authors', 'Artist', 'artist',
              'Artists', 'Illustrator', 'Status', 'status',
            };
            final seen = <String>{};
            _tags = [
              for (final t in (r['tags'] as List? ?? []))
                if (t is Map &&
                    !metaGroups.contains('${t['group'] ?? ''}') &&
                    seen.add('${t['name'] ?? ''}') &&
                    '${t['name'] ?? ''}'.isNotEmpty)
                  '${t['name']}',
            ].take(24).toList();
            final chapters = <MediaChapter>[];
            final dates = <String>[];
            for (final c in (r['chapters'] as List? ?? [])) {
              if (c is! Map) continue;
              chapters.add(MediaChapter(
                  id: '${c['id']}', name: '${c['name'] ?? ''}'));
              dates.add(fmtDate('${c['date'] ?? ''}'));
            }
            _chapters = chapters;
            _chapterDates = dates;
            loaded = true;
          }
        } catch (_) {
          loaded = false;
        }
      }
      if (!loaded) {
        final d = await IdjMedia(widget.plugin).detail(widget.item.id);
        _title = d.title.isNotEmpty ? d.title : _title;
        // 列表封面（缩略图）已验证能加载时优先用它；详情 cover
        // 常是原图直链/代理原图，易超限或被拦成黑图，无列表封面才用。
        _coverUrl = widget.item.cover.isNotEmpty
            ? widget.item.cover
            : (d.cover.isNotEmpty ? d.cover : _coverUrl);
        _desc = d.desc;
        _author = d.author;
        _chapters = d.chapters;
        _chapterDates = List.filled(_chapters.length, '');
        if (widget.kind == MediaKind.comic) _parseRemarksMeta();
      }
      if (_author.isEmpty && widget.item.author.isNotEmpty) {
        _author = widget.item.author;
      }
      final favsF = _loadMediaFavs();
      final progF = _loadProgress();
      final favs = await favsF;
      _fav = favs.any((e) => e['key'] == _key);
      final prog = await progF;
      final hits = prog.where((e) => e['key'] == _key).toList();
      _progress = hits.isEmpty ? null : hits.first;
      if (widget.kind == MediaKind.comic) {
        _bookState = await ComicReadState.load(_key);
        _cacheSettings = await ComicCacheSettings.load();
        _downloadedIds =
            await Offline.downloadedComicIds(_title, widget.plugin.name);
        if (_chapters.isNotEmpty) {
          final ci = _progress == null
              ? 0
              : _chapters
                  .indexWhere((c) => c.id == '${_progress!['chapterId']}');
          _loadPreview(ci < 0 ? 0 : ci);
        }
      }
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
  }

  /// 加载某章预览图列表（只拿 URL 列表；图片分批显露，
  /// 多图章先只显首图，滚动再懒加载其余，不整章预下）。
  Future<void> _loadPreview(int index, {bool force = false}) async {
    if (index < 0 || index >= _chapters.length) return;
    final token = ++_previewToken;
    setState(() {
      _previewIndex = index;
      _previewLoading = true;
      _previewError = null;
      _previewImages = [];
      _previewVisible = 0;
    });
    try {
      final imgs = await IdjMedia(widget.plugin)
          .pages(widget.item.id, _chapters[index].id, force: force);
      if (!mounted || token != _previewToken) return;
      setState(() {
        _blockedChapters.remove(index);
        _previewImages = imgs;
        // 图少直接全显；图多先只加载首图作预览，其余滚动分批。
        _previewVisible = imgs.length <= _previewBatch ? imgs.length : 1;
        _previewLoading = false;
      });
    } catch (e) {
      if (!mounted || token != _previewToken) return;
      final msg = IdjMedia.cleanError(e);
      setState(() {
        if (IdjMedia.isBlockedError(msg)) _blockedChapters.add(index);
        _previewError = msg;
        _previewLoading = false;
      });
    }
  }

  Future<bool> _savePreviewToAlbum(int i) async {
    try {
      if (!await Gal.hasPermission() && !await Gal.requestPermission()) {
        throw Exception('没有相册权限');
      }
      final img = _previewImages[i];
      final hd = img.url.startsWith('file://')
          ? null
          : await HdImage.fetchOriginal(img.url, img.headers,
              compareOriginal: true);
      final bytes = hd?.bytes ??
          await File(TvBox.filePath(img.url)).readAsBytes();
      if (bytes.isEmpty) throw Exception('图片下载为空');
      await Gal.putImageBytes(bytes, name: 'sorce_${_title}_${i + 1}');
      if (mounted) {
        final size =
            (hd != null && hd.width > 0) ? '（${hd.width}×${hd.height}）' : '';
        final small = hd != null && HdImage.isSmall(hd.width, hd.height)
            ? '，源图本身较小，未找到更大原图'
            : '';
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已保存高清原图到相册$size$small')));
      }
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
      return false;
    }
  }

  Future<void> _downloadPreviewOffline(int i) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
        SnackBar(content: Text('正在下载第 ${i + 1} 张到离线…')));
    try {
      final entry = await Offline.downloadComicImage(
        title: _title,
        episode: _chapters[_previewIndex].name,
        pageIndex: i,
        coverUrl: _coverUrl,
        sourceName: widget.plugin.name,
        image: _previewImages[i],
      );
      final size = entry.imageWidth > 0
          ? '（${entry.imageWidth}×${entry.imageHeight}）'
          : '';
      final small =
          HdImage.isSmall(entry.imageWidth, entry.imageHeight)
              ? '，源图本身较小，未找到更大原图'
              : '';
      final merged = entry.pages.length > 1
          ? '，已与同章离线图片合并（${entry.pagesLabel}）'
          : '';
      messenger.showSnackBar(SnackBar(
          content: Text('第 ${i + 1} 张已下载到离线$size$small$merged')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('下载失败：$e')));
    }
  }

  /// 长按预览图：保存高清原图 / 下载此图到离线。
  void _previewMenu(int i) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.save_alt),
              title: Text('保存第 ${i + 1} 张高清原图到相册'),
              onTap: () {
                Navigator.pop(ctx);
                _savePreviewToAlbum(i);
              },
            ),
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title: Text('下载第 ${i + 1} 张到离线'),
              onTap: () {
                Navigator.pop(ctx);
                _downloadPreviewOffline(i);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 点预览图进阅读对应页（全屏浮出，左右滑翻本章，下滑关闭回去）。
  /// 查看器里翻到第几张，返回后预览区自动定位到那张。
  Future<void> _openPreviewImage(int i) async {
    final result = await Navigator.push<int>(
      context,
      PageRouteBuilder<int>(
        // 透明路由：下滑关闭时能看到底下的详情页。
        opaque: false,
        transitionDuration: const Duration(milliseconds: 260),
        pageBuilder: (_, __, ___) => ComicImageViewerPage(
          images: _previewImages,
          initialIndex: i,
          title: '$_title · ${_chapters[_previewIndex].name}',
          onSaveToAlbum: _savePreviewToAlbum,
          onDownloadOffline: _downloadPreviewOffline,
        ),
        transitionsBuilder: (_, anim, __, child) => FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.92, end: 1).animate(
                CurvedAnimation(parent: anim, curve: Curves.easeOut)),
            child: child,
          ),
        ),
      ),
    );
    if (!mounted || result == null || result == i) return;
    if (result < 0 || result >= _previewImages.length) return;
    // 目标张还没显露（分批预览）先放出来再定位。
    if (_previewVisible <= result) {
      setState(() {
        final want = ((result ~/ _previewBatch) + 1) * _previewBatch;
        _previewVisible =
            want > _previewImages.length ? _previewImages.length : want;
      });
    }
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _scrollPreviewTo(result));
  }

  /// 把详情页滚到预览第 target 张：已建的直接 ensureVisible，
  /// 没建的按三列格子尺寸估算跳过去再修正（最多几轮）。
  Future<void> _scrollPreviewTo(int target) async {
    for (var attempt = 0; attempt < 8; attempt++) {
      if (!mounted || !_detailScrollCtl.hasClients) return;
      final itemCtx = _previewItemKeys[target]?.currentContext;
      if (itemCtx != null && itemCtx.mounted) {
        await Scrollable.ensureVisible(itemCtx,
            alignment: 0.05,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut);
        return;
      }
      final headerCtx = _previewHeaderKey.currentContext;
      final headerBox = headerCtx?.findRenderObject();
      if (headerBox is! RenderBox || !headerBox.hasSize) return;
      final pos = _detailScrollCtl.position;
      final listBox = _detailListKey.currentContext?.findRenderObject();
      final viewportTop = (listBox is RenderBox && listBox.hasSize)
          ? listBox.localToGlobal(Offset.zero).dy
          : 0.0;
      // 预览头在内容坐标里的底边 ≈ 三列格子区起点。
      final gridTop = pos.pixels +
          (headerBox.localToGlobal(Offset.zero).dy - viewportTop) +
          headerBox.size.height;
      final w = MediaQuery.sizeOf(context).width;
      final itemW = (w - 32 - 16) / 3;
      final rowH = itemW / 0.75 + 8;
      final dest = gridTop + (target ~/ 3) * rowH - 60;
      _detailScrollCtl
          .jumpTo(dest.clamp(0.0, pos.maxScrollExtent));
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
  }

  Future<void> _toggleFav() async {
    // 听书流程（ctts 或从听书页进的 Legado 书）收藏归听书分类，
    // 不再混进小说；key 保持旧格式，旧收藏仍能识别/取消。
    final favKind =
        (widget.audiobook || widget.kind == MediaKind.audiobook)
            ? 'audiobook'
            : widget.kind.name;
    final now = await Favorites.toggleMedia({
      'key': _key,
      'kind': favKind,
      'itemId': widget.item.id,
      'title': _title,
      'cover': _coverUrl,
      'subtitle': _author.isNotEmpty ? _author : widget.plugin.name,
      'pluginName': widget.plugin.name,
      'plugin': widget.plugin.toJson(),
      'addedAtMs': DateTime.now().millisecondsSinceEpoch,
    });
    if (mounted) {
      setState(() => _fav = now);
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(now ? '已收藏' : '已取消收藏')));
    }
  }

  Future<void> _downloadChapter(int index) async {
    final chapter = _chapters[index];
    final media = IdjMedia(widget.plugin);
    await runOfflineDownload(
      context,
      '$_title ${chapter.name}',
      (onProgress) async {
        if (widget.kind == MediaKind.comic) {
          final images = await media.pages(widget.item.id, chapter.id);
          return Offline.downloadComicChapter(
            title: _title,
            episode: chapter.name,
            coverUrl: _coverUrl,
            sourceName: widget.plugin.name,
            images: images,
            onProgress: onProgress,
          );
        }
        if (widget.plugin.audio) {
          final a = await media.audioUrl(widget.item.id, chapter.id);
          return Offline.downloadMedia(
            kind: 'music',
            title: _title,
            episode: chapter.name,
            coverUrl: _coverUrl,
            sourceName: widget.plugin.name,
            url: a.url,
            headers: a.headers,
            onProgress: onProgress,
          );
        }
        final c = await media.content(widget.item.id, chapter.id);
        return Offline.downloadNovelChapter(
          title: _title,
          episode: chapter.name,
          coverUrl: _coverUrl,
          sourceName: widget.plugin.name,
          paragraphs: c.paragraphs,
          images: c.images,
          onProgress: onProgress,
        );
      },
    );
  }

  /// 进入阅读器前检测章节（漫画）：预览已测出被拦直接提示；
  /// 未测过先在详情页检测（与预览共用同一请求/缓存），
  /// 会员/限流章留在详情页弹窗，不进阅读器加载半天才提示。
  /// 返回 true 才进阅读器（此时图片列表已缓存，秒开）。
  Future<bool> _checkComicChapter(int index,
      {bool force = false}) async {
    final chapter = _chapters[index];
    // 已下载走离线，不检测源站。
    if (_downloadedIds
        .contains(Offline.comicId(_title, chapter.name, widget.plugin.name))) {
      return true;
    }
    // 预览已成功：图片列表在缓存里，直接进。
    if (!force &&
        index == _previewIndex &&
        _previewImages.isNotEmpty &&
        _previewError == null) {
      return true;
    }
    // 预览已测出被拦：立即提示，不重新加载。
    if (!force &&
        index == _previewIndex &&
        _previewError != null &&
        _blockedChapters.contains(index)) {
      return _showBlockedDialog(index, _previewError!);
    }
    if (_checkingChapter) return false;
    _checkingChapter = true;
    var cancelled = false;
    // 检测弹窗：可取消（请求后台继续，结果进缓存，下次点开秒判）。
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: Row(
          children: [
            const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.5)),
            const SizedBox(width: 16),
            Expanded(child: Text('正在检测「${chapter.name}」…')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.pop(ctx);
            },
            child: const Text('取消'),
          ),
        ],
      ),
    );
    try {
      await IdjMedia(widget.plugin)
          .pages(widget.item.id, chapter.id, force: force);
      if (!mounted || cancelled) return false;
      Navigator.pop(context); // 关检测弹窗
      setState(() => _blockedChapters.remove(index));
      // 检测顺带把预览刷成这一章，回来详情直接有图。
      if (index != _previewIndex || _previewImages.isEmpty) {
        _loadPreview(index);
      }
      return true;
    } catch (e) {
      if (!mounted || cancelled) return false;
      Navigator.pop(context); // 关检测弹窗
      final msg = IdjMedia.cleanError(e);
      if (IdjMedia.isBlockedError(msg)) {
        setState(() {
          _blockedChapters.add(index);
          if (index == _previewIndex) _previewError = msg;
        });
        return _showBlockedDialog(index, msg);
      }
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('章节加载失败：$msg')));
      return false;
    } finally {
      _checkingChapter = false;
    }
  }

  /// 被拦提示弹窗：说清可能需要会员/限流，可仍要重试检测。
  Future<bool> _showBlockedDialog(int index, String msg) async {
    if (!mounted) return false;
    final retry = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('「${_chapters[index].name}」暂时看不了'),
        content: Text(msg),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('换一章')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('重试检测')),
        ],
      ),
    );
    if (retry != true || !mounted) return false;
    return _checkComicChapter(index, force: true);
  }

  Future<void> _openChapter(int index) async {
    // 漫画先检测再进阅读器（会员/限流章不进空白页干等）。
    if (widget.kind == MediaKind.comic && !widget.plugin.audio) {
      if (!await _checkComicChapter(index)) return;
      if (!mounted) return;
    }
    if (widget.plugin.audio) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => MusicPlayerPage(
            plugin: widget.plugin,
            tracks: [
              for (final c in _chapters)
                {
                  'id': c.id,
                  'bookId': widget.item.id,
                  'title': c.name,
                  'artist': _title,
                  'cover': _coverUrl,
                }
            ],
            index: index,
          ),
        ),
      ).then((_) => _load());
      return;
    }
    if ((widget.audiobook || widget.kind == MediaKind.audiobook) &&
        widget.kind != MediaKind.comic) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => TtsPlayerPage(
            plugin: widget.plugin,
            itemId: widget.item.id,
            title: _title,
            cover: _coverUrl,
            chapters: _chapters,
            index: index,
          ),
        ),
      ).then((_) => _load());
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => widget.kind == MediaKind.comic
            ? ComicReaderPage(
                plugin: widget.plugin,
                itemId: widget.item.id,
                title: _title,
                cover: _coverUrl,
                chapters: _chapters,
                index: index,
              )
            : NovelReaderPage(
                plugin: widget.plugin,
                itemId: widget.item.id,
                title: _title,
                cover: _coverUrl,
                chapters: _chapters,
                index: index,
              ),
      ),
    ).then((_) => _load());
  }

  int get _continueIndex {
    if (_progress == null) return 0;
    final i =
        _chapters.indexWhere((c) => c.id == '${_progress!['chapterId']}');
    return i < 0 ? 0 : i;
  }

  bool _isCached(int i) => _downloadedIds
      .contains(Offline.comicId(_title, _chapters[i].name, widget.plugin.name));

  /// 读过：阅读器记的已读集合，或进度章之前的章节（老用户
  /// 没记过已读集合时靠进度推断，不用从头标）。
  bool _isRead(int i) =>
      _bookState.readChapterIds.contains(_chapters[i].id) ||
      (_progress != null && i < _continueIndex);

  bool _isCurrent(int i) =>
      _progress != null && _chapters[i].id == '${_progress!['chapterId']}';

  bool _isBookmarked(int i) =>
      _bookState.bookmarkChapterIds.contains(_chapters[i].id);

  List<int> get _filteredChapterIndices {
    final all = [for (var i = 0; i < _chapters.length; i++) i];
    return switch (_chapterFilter) {
      'unread' => all.where((i) => !_isRead(i)).toList(),
      'cached' => all.where(_isCached).toList(),
      'bookmark' => all.where(_isBookmarked).toList(),
      _ => all,
    };
  }

  /// 章节标题+日期拆分：源给的日期优先；没给时只认标题尾部
  /// 明写的日期（如「第12话 2026-12-01」），拆出来单独显示；
  /// 都没有就不显示日期，绝不编。
  ({String title, String date}) _chapterTitleDate(int i) {
    final name = _chapters[i].name;
    final given = i < _chapterDates.length ? _chapterDates[i] : '';
    if (given.isNotEmpty) return (title: name, date: given);
    final m = RegExp(r'^(.*?)[\s·\-—]*(\d{4}[-/.]\d{1,2}[-/.]\d{1,2})\s*$')
        .firstMatch(name);
    if (m != null && m[1]!.trim().isNotEmpty) {
      return (title: m[1]!.trim(), date: fmtDate(m[2]!));
    }
    return (title: name, date: '');
  }

  Future<void> _toggleBookmark(int i) async {
    final now =
        await ComicReadState.toggleBookmark(_key, _chapters[i].id);
    if (!mounted) return;
    setState(() {
      if (now) {
        _bookState.bookmarkChapterIds.add(_chapters[i].id);
      } else {
        _bookState.bookmarkChapterIds.remove(_chapters[i].id);
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(now
            ? '已书签「${_chapters[i].name}」'
            : '已取消书签「${_chapters[i].name}」')));
  }

  Future<void> _refreshDownloaded() async {
    final ids =
        await Offline.downloadedComicIds(_title, widget.plugin.name);
    if (mounted) setState(() => _downloadedIds = ids);
  }

  /// 缓存接下来未读 N 章（从当前读到的位置往后，
  /// 跳过已读/已缓存）。受「仅 WiFi 缓存」开关管。
  Future<void> _cacheNextUnread(int count) async {
    final block = await ComicNet.cacheBlockReason(_cacheSettings);
    if (!mounted) return;
    if (block != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(block)));
      return;
    }
    final indices = pickNextUnreadChapters(
      chapters: _chapters,
      fromIndex: _continueIndex,
      count: count,
      readChapterIds: {
        for (var i = 0; i < _chapters.length; i++)
          if (_isRead(i)) _chapters[i].id,
      },
      isCached: _isCached,
    );
    if (indices.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('接下来没有未读且未缓存的章节了')));
      return;
    }
    final media = IdjMedia(widget.plugin);
    await runComicDownload(context, _title, (onProgress, control) {
      return Offline.downloadComicChapters(
        title: _title,
        coverUrl: _coverUrl,
        sourceName: widget.plugin.name,
        control: control,
        onProgress: onProgress,
        chapters: [
          for (final i in indices)
            (
              name: _chapters[i].name,
              fetchImages: () =>
                  media.pages(widget.item.id, _chapters[i].id),
            )
        ],
      );
    });
    await _refreshDownloaded();
  }

  /// 缓存设置弹层：缓存接下来未读 1/5/10 章 +
  /// 预缓存下一章开关（默认关）+ 仅 WiFi 缓存开关。
  void _showCacheSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(
                leading: Icon(Icons.download_for_offline_outlined),
                title: Text('缓存章节',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text('从当前读到的位置往后，跳过已读和已缓存'),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  children: [
                    for (final n in [1, 5, 10]) ...[
                      Expanded(
                        child: FilledButton.tonal(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _cacheNextUnread(n);
                          },
                          child: Text('接下来 $n 章'),
                        ),
                      ),
                      if (n != 10) const SizedBox(width: 10),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                secondary: const Icon(Icons.next_plan_outlined),
                title: const Text('预缓存下一章'),
                subtitle: const Text('阅读时后台下载下一章（默认关）'),
                value: _cacheSettings.precacheNext,
                onChanged: (v) {
                  setLocal(() => _cacheSettings.precacheNext = v);
                  _cacheSettings.save();
                },
              ),
              SwitchListTile(
                secondary: const Icon(Icons.wifi_outlined),
                title: const Text('仅 WiFi 缓存'),
                subtitle: const Text(
                    '移动网络时不启动缓存（按网络接口粗判，无 connectivity 包）'),
                value: _cacheSettings.wifiOnly,
                onChanged: (v) {
                  setLocal(() => _cacheSettings.wifiOnly = v);
                  _cacheSettings.save();
                },
              ),
              ListTile(
                leading: const Icon(Icons.checklist),
                title: const Text('选择章节下载 / 全部下载'),
                onTap: () {
                  Navigator.pop(ctx);
                  showComicDownloadSheet(
                    context,
                    plugin: widget.plugin,
                    itemId: widget.item.id,
                    title: _title,
                    cover: _coverUrl,
                    chapters: _chapters,
                    currentIndex: _continueIndex,
                    onDone: _refreshDownloaded,
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _startFromBeginning() async {
    if (_chapters.isEmpty) return;
    if (_progress != null && _continueIndex > 0) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('从头开始？'),
          content: Text(
              '当前读到「${_progress!['chapterName'] ?? ''}」，'
              '从头开始会把进度改到第一章。已读标记和书签保留。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('从头开始')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    _openChapter(0);
  }

  /// 换源：在其他已启用的漫画源里搜同名漫画，选一个跳过去。
  /// 并发分批搜（每批 6 个源，单源 15 秒超时），搜不到就明说
  /// 搜了多少个源，不假装有。
  Future<void> _switchSource() async {
    var cancelled = false;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: Row(
          children: [
            const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2.5)),
            const SizedBox(width: 16),
            Expanded(child: Text('正在其他漫画源里搜「$_title」…')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.pop(ctx);
            },
            child: const Text('取消'),
          ),
        ],
      ),
    );
    String norm(String t) =>
        t.replaceAll(RegExp(r'[\s\-_·:：,，.。!！?？《》【】\[\]()（）]'), '')
            .toLowerCase();
    final target = norm(_title);
    final results = <({MediaPlugin plugin, MediaItem item})>[];
    var searched = 0;
    try {
      final entries = (await MediaSources.load(MediaKind.comic))
          .where((e) => e.enabled)
          .toList();
      final plugins = <MediaPlugin>[];
      for (final e in entries) {
        if (cancelled) break;
        try {
          plugins.addAll(await MediaSources.expand(e)
              .timeout(const Duration(seconds: 15)));
        } catch (_) {}
      }
      final others = plugins
          .where((p) => p.manifestUrl != widget.plugin.manifestUrl)
          .take(40)
          .toList();
      for (var i = 0; i < others.length && !cancelled; i += 6) {
        final batch = others.skip(i).take(6);
        final batchResults = await Future.wait(batch.map((plugin) async {
          try {
            final items = await IdjMedia(plugin)
                .search(_title, 1)
                .timeout(const Duration(seconds: 15));
            searched++;
            return [
              for (final item in items)
                if (norm(item.title) == target ||
                    norm(item.title).contains(target) ||
                    target.contains(norm(item.title)))
                  (plugin: plugin, item: item),
            ];
          } catch (_) {
            searched++;
            return <({MediaPlugin plugin, MediaItem item})>[];
          }
        }));
        for (final r in batchResults) {
          results.addAll(r);
        }
      }
    } catch (_) {}
    if (!mounted || cancelled) return;
    Navigator.pop(context); // 关搜索弹窗
    if (results.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('其他源没搜到同名漫画（搜了 $searched 个源）')));
      return;
    }
    // 同名精确匹配排前面
    results.sort((a, b) => (norm(a.item.title) == target ? 0 : 1)
        .compareTo(norm(b.item.title) == target ? 0 : 1));
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints:
              BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text('换源：找到 ${results.length} 个',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: const Text('点一个跳到那个源的详情页'),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: results.length,
                  itemBuilder: (ctx, i) {
                    final r = results[i];
                    return ListTile(
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: _cover(r.item.cover, width: 42, height: 56),
                      ),
                      title: Text(r.item.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                          '${r.plugin.name}'
                          '${r.item.author.isEmpty ? '' : ' · ${r.item.author}'}'
                          '${r.item.remarks.isEmpty ? '' : ' · ${r.item.remarks}'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                      onTap: () {
                        Navigator.pop(ctx);
                        Navigator.pushReplacement(
                          context,
                          MaterialPageRoute(
                            builder: (_) => MediaDetailPage(
                              kind: MediaKind.comic,
                              plugin: r.plugin,
                              item: r.item,
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _infoChip(IconData icon, String text) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.75),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: scheme.onSurfaceVariant),
          const SizedBox(width: 4),
          Text(text,
              style: TextStyle(
                  fontSize: 12, color: scheme.onSurfaceVariant)),
        ],
      ),
    );
  }

  /// 详情头部：封面模糊放大做背景（无取色包，模糊封面本身
  /// 就是封面色）+ 清晰封面 + 标题（点开完整）+ 作者/画师 +
  /// 信息行 + 宽阅读按钮（带进度）+ 收藏/从头/换源/缓存 +
  /// 简介（更多展开）+ 题材标签。
  Widget _detailHeader(int continueIndex) {
    final scheme = Theme.of(context).colorScheme;
    final isComic = widget.kind == MediaKind.comic;
    final isAudio = widget.plugin.audio ||
        widget.audiobook ||
        widget.kind == MediaKind.audiobook;
    final readCount = isComic
        ? [for (var i = 0; i < _chapters.length; i++) i]
            .where(_isRead)
            .length
        : 0;
    final cachedCount = isComic
        ? [for (var i = 0; i < _chapters.length; i++) i]
            .where(_isCached)
            .length
        : 0;
    // 继续阅读进度文案：章 + 页（有页记录才写页）
    var progressSub = '';
    if (_progress != null && _chapters.isNotEmpty) {
      progressSub = '第 ${continueIndex + 1}/${_chapters.length} 章';
      final page = (_progress!['page'] as num?)?.toInt() ??
          (_bookState.lastChapterId ==
                  '${_progress!['chapterId']}'
              ? _bookState.lastPage
              : -1);
      final total = (_progress!['totalPages'] as num?)?.toInt() ??
          _bookState.lastTotalPages;
      if (page >= 0 && total > 0) {
        progressSub += ' · 第 ${page + 1}/$total 页';
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(16),
          child: Stack(
            children: [
              // 封面模糊放大背景（封面色氛围）+ 渐变压暗保文字可读
              Positioned.fill(
                child: _coverUrl.isEmpty
                    ? Container(color: scheme.surfaceContainerHighest)
                    : ImageFiltered(
                        imageFilter:
                            ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                        child: CoverImage(
                          url: _coverUrl,
                          fit: BoxFit.cover,
                          cacheWidth: 360,
                          maxBytes: 25 * 1024 * 1024,
                          placeholder: Container(
                              color: scheme.surfaceContainerHighest),
                        ),
                      ),
              ),
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        scheme.surface.withValues(alpha: 0.45),
                        scheme.surface.withValues(alpha: 0.88),
                      ],
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: _cover(_coverUrl, width: 118, height: 158),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ExpandableTitle(
                            _title,
                            maxLines: 2,
                            style: const TextStyle(
                                fontSize: 21,
                                fontWeight: FontWeight.w700,
                                height: 1.25),
                          ),
                          if (_author.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Text('作者：$_author',
                                style: TextStyle(
                                    color: scheme.onSurfaceVariant)),
                          ],
                          if (_artist.isNotEmpty &&
                              _artist != _author) ...[
                            const SizedBox(height: 2),
                            Text('画师：$_artist',
                                style: TextStyle(
                                    color: scheme.onSurfaceVariant)),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              if (_status.isNotEmpty)
                                _infoChip(Icons.autorenew, _status),
                              _infoChip(Icons.menu_book_outlined,
                                  '共 ${_chapters.length} 章'),
                              _infoChip(
                                  Icons.source_outlined, widget.plugin.name),
                              if (_updateTime.isNotEmpty)
                                _infoChip(Icons.update,
                                    '最近更新 $_updateTime'),
                              if (isComic && readCount > 0)
                                _infoChip(Icons.done_all,
                                    '已读 $readCount/${_chapters.length}'),
                              if (isComic && cachedCount > 0)
                                _infoChip(Icons.download_done,
                                    '已缓存 $cachedCount 章'),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        // 宽阅读/继续按钮：整行宽，带进度副文案
        SizedBox(
          width: double.infinity,
          height: 54,
          child: FilledButton(
            style: FilledButton.styleFrom(
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14)),
              padding: const EdgeInsets.symmetric(horizontal: 16),
            ),
            onPressed: _chapters.isEmpty
                ? null
                : () => _openChapter(continueIndex),
            child: Row(
              children: [
                Icon(isAudio ? Icons.headphones : Icons.play_arrow,
                    size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _progress == null
                            ? (isAudio ? '开始收听' : '开始阅读')
                            : '${isAudio ? '继续收听' : '继续阅读'}'
                                ' ${_progress!['chapterName'] ?? ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600),
                      ),
                      if (progressSub.isNotEmpty)
                        Text(progressSub,
                            style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onPrimary
                                    .withValues(alpha: 0.85))),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10)),
                onPressed: _toggleFav,
                icon: Icon(
                    _fav ? Icons.favorite : Icons.favorite_border,
                    size: 18,
                    color: _fav ? Colors.pinkAccent : null),
                label: Text(_fav ? '已收藏' : '收藏',
                    style: const TextStyle(fontSize: 13)),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 10)),
                onPressed: _chapters.isEmpty ? null : _startFromBeginning,
                icon: const Icon(Icons.replay, size: 18),
                label: const Text('从头开始',
                    style: TextStyle(fontSize: 13)),
              ),
            ),
            if (isComic) ...[
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 10)),
                  onPressed: _switchSource,
                  icon: const Icon(Icons.swap_horiz, size: 18),
                  label: const Text('换源',
                      style: TextStyle(fontSize: 13)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 10)),
                  onPressed: _chapters.isEmpty ? null : _showCacheSheet,
                  icon: const Icon(Icons.download_for_offline_outlined,
                      size: 18),
                  label: const Text('缓存',
                      style: TextStyle(fontSize: 13)),
                ),
              ),
            ] else ...[
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 10)),
                  onPressed: _chapters.isEmpty
                      ? null
                      : () => _downloadChapter(continueIndex),
                  icon: const Icon(Icons.download, size: 18),
                  label: const Text('下载',
                      style: TextStyle(fontSize: 13)),
                ),
              ),
            ],
          ],
        ),
        if (_desc.isNotEmpty) ...[
          const SizedBox(height: 16),
          // 简介：4 行收起，点「展开全文」看更多，再点收起
          ExpandableTitle(_desc,
              maxLines: 4,
              showExpandLabel: true,
              style: TextStyle(
                  color: scheme.onSurfaceVariant, height: 1.5)),
        ],
        if (_tags.isNotEmpty) ...[
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tag in _tags)
                Chip(
                  label: Text(tag, style: const TextStyle(fontSize: 12)),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// 章节整齐列表行：序号 + 标题 + 日期，读过变暗打勾，
  /// 正在读高亮标记，已缓存/被拦/书签图标，点行阅读，
  /// 眼睛按钮看预览图。
  Widget _chapterRow(int i) {
    final scheme = Theme.of(context).colorScheme;
    final read = _isRead(i);
    final current = _isCurrent(i);
    final cached = _isCached(i);
    final bookmarked = _isBookmarked(i);
    final td = _chapterTitleDate(i);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 3, 16, 3),
      child: Material(
        color: current
            ? scheme.primaryContainer.withValues(alpha: 0.55)
            : scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _openChapter(i),
          onLongPress: () => _loadPreview(i),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
            child: Row(
              children: [
                SizedBox(
                  width: 36,
                  child: Text('${i + 1}',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontWeight: current
                              ? FontWeight.w700
                              : FontWeight.normal)),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        td.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight:
                              current ? FontWeight.w700 : FontWeight.w500,
                          color: read && !current
                              ? scheme.onSurfaceVariant
                              : null,
                        ),
                      ),
                      if (td.date.isNotEmpty ||
                          _blockedChapters.contains(i))
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            [
                              if (td.date.isNotEmpty) td.date,
                              if (_blockedChapters.contains(i))
                                '可能需要会员/被限流',
                            ].join(' · '),
                            style: TextStyle(
                                fontSize: 12,
                                color: _blockedChapters.contains(i)
                                    ? Colors.orangeAccent
                                    : scheme.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                ),
                if (current)
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text('正在读',
                        style: TextStyle(
                            fontSize: 11,
                            color: scheme.onPrimary,
                            fontWeight: FontWeight.w600)),
                  ),
                if (read)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Icon(Icons.check_circle,
                        size: 18, color: scheme.primary),
                  ),
                if (cached)
                  const Padding(
                    padding: EdgeInsets.only(left: 6),
                    child: Icon(Icons.download_done,
                        size: 18, color: Colors.green),
                  ),
                if (_blockedChapters.contains(i))
                  const Padding(
                    padding: EdgeInsets.only(left: 6),
                    child: Icon(Icons.lock_outline,
                        size: 18, color: Colors.orangeAccent),
                  ),
                IconButton(
                  tooltip: bookmarked ? '取消书签' : '书签本章',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                      bookmarked
                          ? Icons.bookmark
                          : Icons.bookmark_border,
                      size: 20,
                      color: bookmarked ? Colors.amber : null),
                  onPressed: () => _toggleBookmark(i),
                ),
                IconButton(
                  tooltip: '预览本章图片',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.visibility_outlined,
                      size: 20,
                      color: i == _previewIndex ? scheme.primary : null),
                  onPressed: () => _loadPreview(i),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final continueIndex = _continueIndex;
    final isComic = widget.kind == MediaKind.comic;
    final filtered = isComic ? _filteredChapterIndices : const <int>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(_title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: _fav ? '取消收藏' : '收藏',
            icon: Icon(_fav ? Icons.favorite : Icons.favorite_border,
                color: _fav ? Colors.pinkAccent : null),
            onPressed: _toggleFav,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('加载失败：$_error',
                        style: const TextStyle(color: Colors.orangeAccent)),
                  ),
                )
              : CustomScrollView(
                  key: _detailListKey,
                  controller: _detailScrollCtl,
                  // 预览图三列网格走 sliver 懒加载，滚到哪加载到哪；
                  // cacheExtent 收小，避免提前拉下面好几行。
                  cacheExtent: 240,
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                      sliver: SliverToBoxAdapter(
                          child: _detailHeader(continueIndex)),
                    ),
                    // 章节区
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                      sliver: SliverToBoxAdapter(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                    isComic
                                        ? '章节（${_chapters.length}）'
                                        : '章节',
                                    style: const TextStyle(
                                        fontSize: 18,
                                        fontWeight: FontWeight.w600)),
                                if (isComic &&
                                    _chapterFilter != 'all') ...[
                                  const SizedBox(width: 8),
                                  Text('筛出 ${filtered.length} 章',
                                      style: TextStyle(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurfaceVariant,
                                          fontSize: 13)),
                                ],
                              ],
                            ),
                            if (isComic) ...[
                              const SizedBox(height: 10),
                              LiquidChipRow(
                                labels: const ['全部', '未读', '已缓存', '书签'],
                                selectedIndex: const [
                                  'all',
                                  'unread',
                                  'cached',
                                  'bookmark'
                                ].indexOf(_chapterFilter),
                                padding: EdgeInsets.zero,
                                onTap: (i) => setState(() =>
                                    _chapterFilter = const [
                                      'all',
                                      'unread',
                                      'cached',
                                      'bookmark'
                                    ][i]),
                              ),
                              const SizedBox(height: 6),
                            ] else ...[
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (var i = 0;
                                      i < _chapters.length;
                                      i++)
                                    ActionChip(
                                      label: Text(_chapters[i].name),
                                      onPressed: () => _openChapter(i),
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (isComic && filtered.isEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                          child: Text(
                            switch (_chapterFilter) {
                              'unread' => '没有未读章节了',
                              'cached' => '还没有缓存的章节，点上方「缓存」下载',
                              'bookmark' =>
                                '还没有书签章节，点章节行右侧的书签图标添加',
                              _ => '这一源没有章节',
                            },
                            style: TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant),
                          ),
                        ),
                      )
                    else if (isComic)
                      SliverList.builder(
                        itemCount: filtered.length,
                        itemBuilder: (ctx, idx) =>
                            _chapterRow(filtered[idx]),
                      ),
                    // 预览区（漫画）
                    if (isComic && _chapters.isNotEmpty)
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                        sliver: SliverToBoxAdapter(
                          child: Column(
                            key: _previewHeaderKey,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                        '预览图 · ${_chapters[_previewIndex].name}'
                                        '${_previewImages.isEmpty ? '' : '（${_previewImages.length} 张）'}',
                                        style: const TextStyle(
                                            fontSize: 18,
                                            fontWeight: FontWeight.w600)),
                                  ),
                                  TextButton.icon(
                                    onPressed: () =>
                                        _openChapter(_previewIndex),
                                    icon: const Icon(
                                        Icons.menu_book_outlined,
                                        size: 18),
                                    label: const Text('阅读本章'),
                                  ),
                                ],
                              ),
                              Text(
                                  _previewImages.length > _previewVisible
                                      ? '先显示首图预览 · 下滑继续加载（已显示 $_previewVisible/${_previewImages.length}）· 点图进对应页 · 长按保存高清原图'
                                      : '点图进对应页 · 长按保存高清原图',
                                  style: TextStyle(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                      fontSize: 12)),
                              const SizedBox(height: 10),
                              if (_previewLoading)
                                const Padding(
                                  padding:
                                      EdgeInsets.symmetric(vertical: 32),
                                  child: Center(
                                      child: CircularProgressIndicator()),
                                )
                              else if (_previewError != null)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 16),
                                  child: Row(
                                    children: [
                                      Expanded(
                                          child: Text(
                                              _blockedChapters
                                                      .contains(_previewIndex)
                                                  ? '$_previewError'
                                                  : '预览图加载失败：$_previewError',
                                              style: const TextStyle(
                                                  color:
                                                      Colors.orangeAccent))),
                                      TextButton(
                                          onPressed: () => _loadPreview(
                                              _previewIndex,
                                              force: true),
                                          child: const Text('重试')),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (isComic && _previewImages.isNotEmpty)
                      SliverPadding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        sliver: SliverGrid.builder(
                          gridDelegate:
                              const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 3,
                            mainAxisSpacing: 8,
                            crossAxisSpacing: 8,
                            childAspectRatio: 0.75,
                          ),
                          itemCount: _previewVisible,
                          itemBuilder: (ctx, i) {
                            final img = _previewImages[i];
                            final placeholder = Container(
                              color: Theme.of(ctx)
                                  .colorScheme
                                  .surfaceContainerHighest,
                              child: const Center(
                                  child: Icon(
                                      Icons.broken_image_outlined,
                                      color: Colors.white38)),
                            );
                            return GestureDetector(
                              key: _previewItemKeys.putIfAbsent(
                                  i, GlobalKey.new),
                              onTap: () => _openPreviewImage(i),
                              onLongPress: () => _previewMenu(i),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    img.url.startsWith('file://')
                                        ? Image.file(
                                            File(TvBox.filePath(img.url)),
                                            fit: BoxFit.cover,
                                            cacheWidth: 360,
                                            errorBuilder: (_, __, ___) =>
                                                placeholder,
                                          )
                                        : CoverImage(
                                            url: img.url,
                                            headers: img.headers,
                                            fit: BoxFit.cover,
                                            cacheDirName: 'comic_cache',
                                            maxBytes: 25 * 1024 * 1024,
                                            maxFiles: 2000,
                                            cacheWidth: 360,
                                            placeholder: placeholder,
                                          ),
                                    Positioned(
                                      left: 6,
                                      bottom: 6,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: Colors.black54,
                                          borderRadius:
                                              BorderRadius.circular(8),
                                        ),
                                        child: Text('${i + 1}',
                                            style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 11)),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    if (isComic &&
                        _previewVisible < _previewImages.length)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                          child: OutlinedButton.icon(
                            onPressed: _revealMorePreview,
                            icon: const Icon(Icons.expand_more),
                            label: Text(
                                '继续加载预览图（已显示 $_previewVisible/${_previewImages.length}）'),
                          ),
                        ),
                      ),
                    const SliverToBoxAdapter(
                        child: SizedBox(height: 24)),
                  ],
                ),
    );
  }
}
/// 漫画阅读器：竖向滚动图片，上一话/下一话，记进度。
class ComicReaderPage extends StatefulWidget {
  final MediaPlugin plugin;
  final String itemId;
  final String title;
  final String cover;
  final List<MediaChapter> chapters;
  final int index;

  /// 离线阅读：本地图片文件（非空时不走源）。
  final List<File>? localImages;

  /// 单张合并离线时每张的原章节张号（与 localImages 一一对应；
  /// 空 = 整章，张号即顺序号）。
  final List<int> localPageNumbers;
  const ComicReaderPage({
    super.key,
    required this.plugin,
    required this.itemId,
    required this.title,
    required this.cover,
    required this.chapters,
    required this.index,
    this.localImages,
    this.localPageNumbers = const [],
  });

  @override
  State<ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<ComicReaderPage> {
  late int _index = widget.index;
  List<({String url, Map<String, String> headers})> _images = [];
  // 单张合并离线时与 _images 对齐的原张号；空 = 张号即顺序号。
  List<int> _pageNumbers = [];
  bool _loading = true;
  String? _error;

  // D 组：当前页追踪（保存本页/翻译窗口/进度页码都靠它）
  final ScrollController _scrollCtl = ScrollController();
  final GlobalKey _listKey = GlobalKey();
  final Map<int, GlobalKey> _pageKeys = {};
  int _currentPage = 0;
  Timer? _viewportTimer;
  Timer? _progressTimer;
  bool _bookmarked = false;
  ComicCacheSettings _cacheSettings = ComicCacheSettings();
  final Set<int> _precacheTried = {};

  // D 组：漫画翻译（AI 视觉引擎，调度见 comic_translate.dart）
  late final ComicTranslateScheduler _translator =
      ComicTranslateScheduler(onChanged: () {
    if (mounted) setState(() {});
  });
  bool _translateOn = false;

  String get _bookKey =>
      'comic|${widget.plugin.manifestUrl}|${widget.itemId}';

  int _pageNumber(int i) =>
      i < _pageNumbers.length ? _pageNumbers[i] : i + 1;

  @override
  void initState() {
    super.initState();
    _scrollCtl.addListener(_onScroll);
    _initReaderExtras();
    _load();
  }

  @override
  void dispose() {
    _viewportTimer?.cancel();
    _progressTimer?.cancel();
    _translator.dispose();
    _scrollCtl.dispose();
    super.dispose();
  }

  Future<void> _initReaderExtras() async {
    final settings = await ComicTranslateSettings.load();
    _cacheSettings = await ComicCacheSettings.load();
    final state = await ComicReadState.load(_bookKey);
    if (!mounted) return;
    _translator.settings = settings;
    setState(() {
      _translateOn = settings.enabled && settings.configured;
      _bookmarked = state.bookmarkChapterIds
          .contains(widget.chapters[_index].id);
    });
    _translator.setEnabled(_translateOn);
  }

  void _onScroll() {
    _viewportTimer?.cancel();
    _viewportTimer =
        Timer(const Duration(milliseconds: 90), _updateViewport);
  }

  /// 按每页的实际渲染位置算当前页 + 屏上可见页，
  /// 喂给翻译调度器（当前页优先、屏上其他页、接下来 3 页，
  /// 已滑过的丢弃）和页码/进度记录。
  void _updateViewport() {
    if (!mounted || _images.isEmpty) return;
    final screenH = MediaQuery.sizeOf(context).height;
    final visible = <int>{};
    var best = _currentPage;
    var bestFrac = -1.0;
    for (final entry in _pageKeys.entries) {
      final ctx = entry.value.currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final bottom = top + box.size.height;
      final overlap =
          (bottom < screenH ? bottom : screenH) - (top > 0 ? top : 0);
      if (overlap <= 40) continue;
      visible.add(entry.key);
      final denom = box.size.height < screenH ? box.size.height : screenH;
      final frac = denom <= 0 ? 0.0 : overlap / denom;
      if (frac > bestFrac) {
        bestFrac = frac;
        best = entry.key;
      }
    }
    if (visible.isEmpty) return;
    if (best != _currentPage) {
      setState(() => _currentPage = best);
      _onPageChanged();
    }
    _translator.updateViewport(_currentPage, visible);
  }

  void _onPageChanged() {
    // 读到最后一页算读过本章
    if (_images.isNotEmpty && _currentPage >= _images.length - 1) {
      ComicReadState.markRead(
          _bookKey, widget.chapters[_index].id);
    }
    _progressTimer?.cancel();
    _progressTimer =
        Timer(const Duration(milliseconds: 700), _savePosition);
  }

  Future<void> _savePosition() async {
    if (_images.isEmpty) return;
    final chapter = widget.chapters[_index];
    await ComicReadState.savePosition(
      _bookKey,
      chapterId: chapter.id,
      page: _currentPage,
      totalPages: _images.length,
    );
    if (widget.plugin.manifestUrl == 'offline') return;
    await _saveProgress({
      'key': _bookKey,
      'kind': 'comic',
      'itemId': widget.itemId,
      'title': widget.title,
      'cover': widget.cover,
      'chapterId': chapter.id,
      'chapterName': chapter.name,
      'page': _currentPage,
      'totalPages': _images.length,
      'pluginName': widget.plugin.name,
      'plugin': widget.plugin.toJson(),
      'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 预缓存下一章（开关默认关）：开着且网络放行时，
  /// 本章加载完后台把下一章下到离线，不打断阅读。
  Future<void> _maybePrecacheNext() async {
    if (!_cacheSettings.precacheNext) return;
    final next = _index + 1;
    if (next >= widget.chapters.length) return;
    if (!_precacheTried.add(next)) return;
    if (widget.plugin.manifestUrl == 'offline') return;
    final chapter = widget.chapters[next];
    try {
      final block = await ComicNet.cacheBlockReason(_cacheSettings);
      if (block != null) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('预缓存下一章已跳过：$block')));
        }
        return;
      }
      final existing = await Offline.comicEntry(
          widget.title, chapter.name, widget.plugin.name);
      if (existing != null) return;
      final images =
          await IdjMedia(widget.plugin).pages(widget.itemId, chapter.id);
      await Offline.downloadComicChapter(
        title: widget.title,
        episode: chapter.name,
        coverUrl: widget.cover,
        sourceName: widget.plugin.name,
        images: images,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已预缓存下一章「${chapter.name}」')));
      }
    } catch (e) {
      // 预缓存失败不打扰阅读，只在下次进章时可再试
      _precacheTried.remove(next);
    }
  }

  Future<void> _toggleBookmark() async {
    final chapter = widget.chapters[_index];
    final now = await ComicReadState.toggleBookmark(_bookKey, chapter.id);
    if (!mounted) return;
    setState(() => _bookmarked = now);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content:
            Text(now ? '已书签「${chapter.name}」' : '已取消书签')));
  }

  /// 翻译开关：没配置引擎先弹配置；关开会作废旧队列、
  /// 错误页重新排队（超时提示说的重试路径）。
  Future<void> _toggleTranslate() async {
    if (_translateOn) {
      setState(() => _translateOn = false);
      _translator.setEnabled(false);
      final settings = await ComicTranslateSettings.load();
      settings.enabled = false;
      await settings.save();
      return;
    }
    var settings = await ComicTranslateSettings.load();
    if (!settings.configured) {
      final ok = await _showTranslateSettings();
      if (ok != true || !mounted) return;
      settings = await ComicTranslateSettings.load();
      if (!settings.configured) return;
    }
    settings.enabled = true;
    await settings.save();
    _translator.settings = settings;
    setState(() => _translateOn = true);
    _translator.setEnabled(true);
    _updateViewport();
  }

  /// AI 引擎配置：OpenAI 兼容接口地址 / Key / 视觉模型。
  /// 项目里没有现成 AI 配置与 OCR 包，漫画翻译必须用户
  /// 自备引擎；填好存本地，Key 不进备份之外的任何地方。
  Future<bool?> _showTranslateSettings() async {
    final settings = await ComicTranslateSettings.load();
    if (!mounted) return false;
    final baseCtl = TextEditingController(text: settings.baseUrl);
    final keyCtl = TextEditingController(text: settings.apiKey);
    final modelCtl = TextEditingController(text: settings.model);
    final langCtl = TextEditingController(text: settings.targetLang);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('漫画翻译引擎'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '漫画页是图片，需要 AI 视觉模型识别+翻译。'
                '填你自己的 OpenAI 兼容接口（官方或中转均可，'
                '模型要支持看图）。配置只存在本机。',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: baseCtl,
                decoration: const InputDecoration(
                  labelText: '接口地址',
                  hintText: 'https://api.openai.com/v1',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: keyCtl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'API Key',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: modelCtl,
                decoration: const InputDecoration(
                  labelText: '视觉模型名',
                  hintText: '如 gpt-4o-mini / qwen-vl-max',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: langCtl,
                decoration: const InputDecoration(
                  labelText: '目标语言',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存')),
        ],
      ),
    );
    if (ok == true) {
      settings
        ..baseUrl = baseCtl.text.trim()
        ..apiKey = keyCtl.text.trim()
        ..model = modelCtl.text.trim()
        ..targetLang =
            langCtl.text.trim().isEmpty ? '简体中文' : langCtl.text.trim();
      await settings.save();
      _translator.settings = settings;
      if (mounted) setState(() {});
    }
    baseCtl.dispose();
    keyCtl.dispose();
    modelCtl.dispose();
    langCtl.dispose();
    return ok;
  }

  Future<void> _afterChapterLoaded() async {
    _currentPage = 0;
    _pageKeys.clear();
    if (_scrollCtl.hasClients) _scrollCtl.jumpTo(0);
    final state = await ComicReadState.load(_bookKey);
    if (mounted) {
      setState(() => _bookmarked =
          state.bookmarkChapterIds.contains(widget.chapters[_index].id));
    }
    await _translator.attach(_images);
    if (mounted) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _updateViewport());
    }
    _maybePrecacheNext();
  }

  Future<void> _load({bool force = false}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final chapter = widget.chapters[_index];
      // 离线优先：本章已下载就读本地（上一话/下一话同样），无网也能看。
      List<File>? local;
      if (widget.localImages != null && _index == widget.index) {
        local = widget.localImages;
      } else {
        final entry = await Offline.comicEntry(
            widget.title, chapter.name, widget.plugin.name);
        if (entry != null) local = await Offline.comicImages(entry);
      }
      if (local != null && local.isNotEmpty) {
        _images = local
            .map((f) =>
                (url: Uri.file(f.path).toString(), headers: <String, String>{}))
            .toList();
        _pageNumbers =
            widget.localPageNumbers.length == local.length &&
                    _index == widget.index
                ? widget.localPageNumbers
                : const [];
        if (mounted) setState(() => _loading = false);
        await _afterChapterLoaded();
        return;
      }
      _pageNumbers = const [];
      if (widget.plugin.manifestUrl == 'offline') {
        throw Exception('这一章没有离线缓存');
      }
      _images = await IdjMedia(widget.plugin)
          .pages(widget.itemId, chapter.id, force: force);
      // 整章图片后台并发预载到磁盘缓存（4 并发），滚动时直接读盘；
      // 下一话图片列表也预取，翻话不等。
      CoverImage.prefetchAll(_images, cacheDirName: 'comic_cache');
      if (_index + 1 < widget.chapters.length) {
        IdjMedia(widget.plugin)
            .prefetchPages(widget.itemId, widget.chapters[_index + 1].id);
      }
      await _saveProgress({
        'key': 'comic|${widget.plugin.manifestUrl}|${widget.itemId}',
        'kind': 'comic',
        'itemId': widget.itemId,
        'title': widget.title,
        'cover': widget.cover,
        'chapterId': chapter.id,
        'chapterName': chapter.name,
        'pluginName': widget.plugin.name,
        'plugin': widget.plugin.toJson(),
        'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
      });
      await _afterChapterLoaded();
    } catch (e) {
      _error = IdjMedia.cleanError(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _downloadChapter() async {
    await showComicDownloadSheet(
      context,
      plugin: widget.plugin,
      itemId: widget.itemId,
      title: widget.title,
      cover: widget.cover,
      chapters: widget.chapters,
      currentIndex: _index,
    );
  }

  Future<bool> _ensureAlbumPermission() async {
    if (await Gal.hasPermission()) return true;
    return Gal.requestPermission();
  }

  Future<bool> _saveImageToAlbum(int i, {bool toast = true}) async {
    try {
      if (!await _ensureAlbumPermission()) {
        throw Exception('没有相册权限');
      }
      final img = _images[i];
      // 高清原图：推导去缩略图参数并与原图比尺寸取大，不压缩。
      // 单张比对原图；整章批量（toast=false）推导合格直接用省流量。
      final ({Uint8List bytes, int width, int height, bool upgraded}) hd;
      if (img.url.startsWith('file://')) {
        final bytes = await File(TvBox.filePath(img.url)).readAsBytes();
        final d = HdImage.dimensions(bytes);
        hd = (bytes: bytes, width: d.width, height: d.height,
            upgraded: false);
      } else {
        hd = await HdImage.fetchOriginal(img.url, img.headers,
            compareOriginal: toast);
      }
      if (hd.bytes.isEmpty) throw Exception('图片下载为空');
      await Gal.putImageBytes(hd.bytes,
          name: 'sorce_${widget.title}_${_pageNumber(i)}');
      if (mounted && toast) {
        final size = hd.width > 0 ? '（${hd.width}×${hd.height}）' : '';
        final small = HdImage.isSmall(hd.width, hd.height)
            ? '，源图本身较小，未找到更大原图'
            : '';
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已保存高清原图到相册$size$small')));
      }
      return true;
    } catch (e) {
      if (mounted && toast) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
      return false;
    }
  }

  Future<void> _saveAllToAlbum() async {
    if (_images.isEmpty) return;
    var ok = 0;
    for (var i = 0; i < _images.length; i++) {
      if (await _saveImageToAlbum(i, toast: false)) ok++;
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('本章已保存 $ok/${_images.length} 张图片到相册')));
    }
  }

  /// 单张下载到离线（不是整章）：同章单张自动合并成一条并显示张号。
  Future<void> _downloadImageOffline(int i) async {
    final messenger = ScaffoldMessenger.of(context);
    final page = _pageNumber(i);
    messenger.showSnackBar(
        SnackBar(content: Text('正在下载第 $page 张到离线…')));
    try {
      final entry = await Offline.downloadComicImage(
        title: widget.title,
        episode: widget.chapters[_index].name,
        pageIndex: page - 1,
        coverUrl: widget.cover,
        sourceName: widget.plugin.name,
        image: _images[i],
      );
      final size = entry.imageWidth > 0
          ? '（${entry.imageWidth}×${entry.imageHeight}）'
          : '';
      final small =
          HdImage.isSmall(entry.imageWidth, entry.imageHeight)
              ? '，源图本身较小，未找到更大原图'
              : '';
      final merged = entry.pages.length > 1
          ? '，已与同章离线图片合并（${entry.pagesLabel}）'
          : '';
      messenger.showSnackBar(SnackBar(
          content: Text('第 $page 张已下载到离线$size$small$merged')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('下载失败：$e')));
    }
  }

  /// 长按单图菜单：保存到相册 / 下载此图到离线 / 保存本章全部。
  void _imageMenu(int i) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.save_alt),
              title: Text('保存第 ${_pageNumber(i)} 张到相册'),
              onTap: () {
                Navigator.pop(ctx);
                _saveImageToAlbum(i);
              },
            ),
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title: Text('下载第 ${_pageNumber(i)} 张到离线'),
              onTap: () {
                Navigator.pop(ctx);
                _downloadImageOffline(i);
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('保存本章全部图片到相册'),
              onTap: () {
                Navigator.pop(ctx);
                _saveAllToAlbum();
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 点击单图浮出：全屏查看，左右滑动翻页、双指/双击缩放，
  /// 下滑关闭回去，长按或顶栏按钮可下载单张（相册/离线）。
  /// 查看器里翻到第几页，返回后条漫自动定位到那一页。
  Future<void> _openImageViewer(int i) async {
    final result = await Navigator.push<int>(
      context,
      PageRouteBuilder<int>(
        // 透明路由：下滑关闭时能看到底下的阅读页。
        opaque: false,
        transitionDuration: const Duration(milliseconds: 260),
        pageBuilder: (_, __, ___) => ComicImageViewerPage(
          images: _images,
          initialIndex: i,
          pageNumbers: _pageNumbers,
          title: '${widget.title} · ${widget.chapters[_index].name}',
          onSaveToAlbum: _saveImageToAlbum,
          onDownloadOffline: _downloadImageOffline,
        ),
        transitionsBuilder: (_, anim, __, child) => FadeTransition(
          opacity: anim,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.92, end: 1).animate(
                CurvedAnimation(parent: anim, curve: Curves.easeOut)),
            child: child,
          ),
        ),
      ),
    );
    if (!mounted || result == null || result == i) return;
    if (result < 0 || result >= _images.length) return;
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _scrollToPage(result));
  }

  /// 条漫定位到第 target 页：已建的直接 ensureVisible 对齐顶部；
  /// 没建的（翻得远）按已建页平均高度估算跳过去，逐轮修正。
  Future<void> _scrollToPage(int target) async {
    if (!mounted || target < 0 || target >= _images.length) return;
    setState(() => _currentPage = target);
    _onPageChanged();
    final doublePage = MediaQuery.sizeOf(context).width >= 1000;
    for (var attempt = 0; attempt < 10; attempt++) {
      if (!mounted || !_scrollCtl.hasClients) return;
      final ctx = _pageKeys[target]?.currentContext;
      if (ctx != null && ctx.mounted) {
        await Scrollable.ensureVisible(ctx,
            alignment: 0.0,
            duration: Duration(milliseconds: attempt == 0 ? 300 : 120),
            curve: Curves.easeOut);
        // 图片从缓存载入后高度可能再变，稍等再对齐一次防漂移。
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final ctx2 = _pageKeys[target]?.currentContext;
        if (mounted && ctx2 != null && ctx2.mounted) {
          await Scrollable.ensureVisible(ctx2,
              alignment: 0.0,
              duration: const Duration(milliseconds: 120),
              curve: Curves.easeOut);
        }
        if (mounted) _updateViewport();
        return;
      }
      // 找离目标最近的已建页作锚点，按平均页高估算目标偏移。
      final listBox = _listKey.currentContext?.findRenderObject();
      if (listBox is! RenderBox || !listBox.hasSize) return;
      final viewportTop = listBox.localToGlobal(Offset.zero).dy;
      final pos = _scrollCtl.position;
      int? ref;
      double? refTop;
      var heightSum = 0.0;
      var heightCount = 0;
      for (final entry in _pageKeys.entries) {
        final c = entry.value.currentContext;
        if (c == null) continue;
        final box = c.findRenderObject();
        if (box is! RenderBox || !box.hasSize) continue;
        heightSum += box.size.height;
        heightCount++;
        if (ref == null ||
            (entry.key - target).abs() < (ref - target).abs()) {
          ref = entry.key;
          refTop = pos.pixels +
              (box.localToGlobal(Offset.zero).dy - viewportTop);
        }
      }
      if (ref == null || refTop == null || heightCount == 0) return;
      final avgH = heightSum / heightCount;
      final dist = doublePage
          ? (target ~/ 2) - (ref ~/ 2)
          : target - ref;
      final dest = refTop + dist * avgH;
      _scrollCtl.jumpTo(dest.clamp(0.0, pos.maxScrollExtent));
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
  }

  /// 译文覆盖层：有定位块就白底盖住原文气泡；
  /// 只有整页文本时在页底出半透明面板。
  Widget _translationOverlay(int i) {
    if (!_translateOn) return const SizedBox.shrink();
    final result = _translator.results[i];
    if (result == null || result.isEmpty) {
      return const SizedBox.shrink();
    }
    if (result.blocks.isEmpty) {
      return Positioned(
        left: 10,
        right: 10,
        bottom: 10,
        child: IgnorePointer(
          child: Container(
            constraints: const BoxConstraints(maxHeight: 220),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.78),
              borderRadius: BorderRadius.circular(10),
            ),
            child: SingleChildScrollView(
              child: Text(result.plainText,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 14, height: 1.45)),
            ),
          ),
        ),
      );
    }
    return Positioned.fill(
      child: IgnorePointer(
        child: LayoutBuilder(
          builder: (ctx, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            return Stack(
              children: [
                for (final b in result.blocks)
                  Positioned(
                    left: b.x * w,
                    top: b.y * h,
                    width: b.w * w,
                    height: b.h * h,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.94),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        b.text,
                        textAlign: TextAlign.center,
                        // 字号随气泡高度走，太小保底 9、太大封顶 20
                        style: TextStyle(
                          color: Colors.black87,
                          fontSize: (b.h * h * 0.34).clamp(9.0, 20.0),
                          height: 1.25,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _pageImage(int i) {
    final image = GestureDetector(
      onTap: () => _openImageViewer(i),
      onLongPress: () => _imageMenu(i),
      child: _images[i].url.startsWith('file://')
          ? Image.file(
              File(TvBox.filePath(_images[i].url)),
              width: double.infinity,
              fit: BoxFit.fitWidth,
              errorBuilder: (_, __, ___) => const SizedBox(
                height: 160,
                child: Center(
                    child: Icon(Icons.broken_image_outlined,
                        color: Colors.white38)),
              ),
            )
          : CoverImage(
              url: _images[i].url,
              headers: _images[i].headers,
              width: double.infinity,
              fit: BoxFit.fitWidth,
              cacheDirName: 'comic_cache',
              maxBytes: 25 * 1024 * 1024,
              maxFiles: 2000,
              showProgress: true,
              // 按屏幕宽解码，不整张原图进内存。
              cacheWidth: 1440,
              placeholder: const SizedBox(
                height: 160,
                child: Center(
                    child: Icon(Icons.broken_image_outlined,
                        color: Colors.white38)),
              ),
            ),
    );
    return KeyedSubtree(
      key: _pageKeys.putIfAbsent(i, GlobalKey.new),
      child: Stack(
        children: [
          image,
          _translationOverlay(i),
          if (_pageNumbers.isNotEmpty)
            // 单张合并离线：每张标原张号，免得合并后分不清是哪张。
            Positioned(
              top: 8,
              left: 8,
              child: IgnorePointer(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text('第${_pageNumber(i)}张',
                      style:
                          const TextStyle(color: Colors.white, fontSize: 12)),
                ),
              ),
            ),
          if (_translateOn &&
              (_translator.states[i] ==
                      ComicTranslatePageState.running ||
                  _translator.states[i] ==
                      ComicTranslatePageState.queued))
            Positioned(
              top: 8,
              right: 8,
              child: IgnorePointer(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                      _translator.states[i] ==
                              ComicTranslatePageState.running
                          ? '翻译中…'
                          : '待翻译',
                      style:
                          const TextStyle(color: Colors.white, fontSize: 12)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 翻译进度胶囊：第几页 / 等待数 / 引擎 / 小圆环；
  /// 当前页出错（尤其超时）变红并给出关开重试说明+重试按钮。
  Widget _translateCapsule() {
    final error = _translator.currentError;
    final progress = _translator.windowProgress;
    final waiting = _translator.waiting;
    final scheme = Theme.of(context).colorScheme;
    final isError = error != null;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: isError
            ? scheme.errorContainer.withValues(alpha: 0.96)
            : Colors.black.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(999),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withValues(alpha: 0.3), blurRadius: 10),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: isError
                ? Icon(Icons.error_outline,
                    size: 18, color: scheme.onErrorContainer)
                : CircularProgressIndicator(
                    strokeWidth: 2.5,
                    value: waiting == 0
                        ? 1
                        : (progress.total == 0
                            ? null
                            : progress.done / progress.total),
                    color: Colors.white,
                    backgroundColor: Colors.white24,
                  ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              isError
                  ? '第 ${_currentPage + 1} 页：$error'
                  : '第 ${_currentPage + 1}/${_images.length} 页'
                      ' · ${waiting > 0 ? '等待 $waiting 页' : '已译好'}'
                      ' · ${_translator.settings.engineLabel}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: isError ? scheme.onErrorContainer : Colors.white,
                fontSize: 12.5,
              ),
            ),
          ),
          if (isError)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: scheme.onErrorContainer,
                padding: const EdgeInsets.symmetric(horizontal: 6),
              ),
              onPressed: () => _translator.retryPage(_currentPage),
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chapter = widget.chapters[_index];
    return Scaffold(
      appBar: AppBar(
        title: Text(
            '${widget.title} · ${chapter.name}'
            '${_pageNumbers.isEmpty ? '' : ' · ${OfflineEntry.pagesLabelFor(_pageNumbers)}'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: _translateOn ? '关闭漫画翻译' : '打开漫画翻译（提前译）',
            icon: Icon(
              Icons.translate,
              color: _translateOn
                  ? Theme.of(context).colorScheme.primary
                  : null,
            ),
            onPressed: _toggleTranslate,
          ),
          IconButton(
            tooltip: '翻译引擎设置',
            icon: const Icon(Icons.tune),
            onPressed: _showTranslateSettings,
          ),
          IconButton(
            tooltip: _bookmarked ? '取消书签本章' : '书签本章',
            icon: Icon(
                _bookmarked ? Icons.bookmark : Icons.bookmark_border,
                color: _bookmarked ? Colors.amber : null),
            onPressed: _toggleBookmark,
          ),
          IconButton(
            tooltip: '保存本页到相册',
            icon: const Icon(Icons.save_alt),
            onPressed: _images.isEmpty
                ? null
                : () => _saveImageToAlbum(_currentPage),
          ),
          if (widget.localImages == null)
            IconButton(
              tooltip: '下载（可选章节）',
              icon: const Icon(Icons.download),
              onPressed: _downloadChapter,
            ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                  IdjMedia.isBlockedError(_error!)
                                      ? _error!
                                      : '加载失败：$_error',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                      color: Colors.orangeAccent)),
                              const SizedBox(height: 16),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  OutlinedButton(
                                    onPressed: () =>
                                        Navigator.pop(context),
                                    child: const Text('返回'),
                                  ),
                                  const SizedBox(width: 12),
                                  FilledButton(
                                    onPressed: () => _load(force: true),
                                    child: const Text('重试'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      )
                    : Builder(
                        builder: (ctx) {
                          // iPad：>=1000dp 双页并排，其余单页。
                          // 两边不留边：图片贴边全宽（双页中间也不留缝）。
                          final w = MediaQuery.sizeOf(ctx).width;
                          final doublePage = w >= 1000;
                          final rows = doublePage
                              ? (_images.length + 1) ~/ 2
                              : _images.length;
                          return ListView.builder(
                            key: _listKey,
                            controller: _scrollCtl,
                            // 预建前后约 3 屏，滚动不现加载。
                            cacheExtent: 3000,
                            padding: EdgeInsets.zero,
                            itemCount: rows,
                            itemBuilder: (ctx, r) {
                              if (!doublePage) return _pageImage(r);
                              final left = r * 2;
                              return Row(
                                crossAxisAlignment:
                                    CrossAxisAlignment.start,
                                children: [
                                  Expanded(child: _pageImage(left)),
                                  Expanded(
                                    child: left + 1 < _images.length
                                        ? _pageImage(left + 1)
                                        : const SizedBox.shrink(),
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),
          ),
          if (_translateOn && !_loading && _error == null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: _translateCapsule(),
              ),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            TextButton(
              onPressed: _index > 0
                  ? () {
                      _index--;
                      _load();
                    }
                  : null,
              child: const Text('上一话'),
            ),
            Text(
                '${_index + 1} / ${widget.chapters.length} 话'
                '${_images.isEmpty ? '' : ' · 第 ${_currentPage + 1}/${_images.length} 页'}',
                style: TextStyle(
                    color: Theme.of(context)
                        .colorScheme
                        .onSurfaceVariant)),
            TextButton(
              onPressed: _index < widget.chapters.length - 1
                  ? () {
                      // 翻到下一话 = 本章读过
                      ComicReadState.markRead(
                          _bookKey, widget.chapters[_index].id);
                      _index++;
                      _load();
                    }
                  : null,
              child: const Text('下一话'),
            ),
          ],
        ),
      ),
    );
  }
}
/// 漫画单图浮出查看器：全屏黑底，左右滑动翻本章图片，
/// 双指缩放 / 双击放大还原，单击显隐顶栏，长按下载单张，
/// 未放大时下滑跟手关闭回去（放大时下滑是平移图片）。
class ComicImageViewerPage extends StatefulWidget {
  final List<({String url, Map<String, String> headers})> images;
  final int initialIndex;
  // 单张合并离线时每张的原张号；空 = 张号即顺序号。
  final List<int> pageNumbers;
  final String title;
  final Future<bool> Function(int i) onSaveToAlbum;
  final Future<void> Function(int i) onDownloadOffline;
  const ComicImageViewerPage({
    super.key,
    required this.images,
    required this.initialIndex,
    this.pageNumbers = const [],
    required this.title,
    required this.onSaveToAlbum,
    required this.onDownloadOffline,
  });

  @override
  State<ComicImageViewerPage> createState() => _ComicImageViewerPageState();
}

class _ComicImageViewerPageState extends State<ComicImageViewerPage>
    with SingleTickerProviderStateMixin {
  late final PageController _pageCtl =
      PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;
  bool _barsVisible = true;

  int _pageNumber(int i) =>
      i < widget.pageNumbers.length ? widget.pageNumbers[i] : i + 1;
  final Map<int, TransformationController> _zoomCtls = {};
  TapDownDetails? _doubleTapPos;

  /// 当前页是否已放大：放大时单指拖动归 InteractiveViewer 平移，
  /// 不触发下滑关闭；未放大时平移关掉，下滑归关闭手势。
  bool _zoomed = false;

  /// 下滑关闭：跟手位移（只向下），松手过阈值/快甩则滑出关闭，
  /// 否则弹回。背景随位移变淡，露出底下的阅读/详情页。
  double _dragDy = 0;
  bool _closing = false;
  late final AnimationController _dragAnimCtl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 200));
  Animation<double>? _dragAnim;

  TransformationController _zoomCtl(int i) =>
      _zoomCtls.putIfAbsent(i, TransformationController.new);

  @override
  void initState() {
    super.initState();
    _dragAnimCtl.addListener(() {
      final anim = _dragAnim;
      if (anim != null && mounted) setState(() => _dragDy = anim.value);
    });
  }

  @override
  void dispose() {
    _dragAnimCtl.dispose();
    _pageCtl.dispose();
    for (final c in _zoomCtls.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _animateDragTo(double target, {required bool thenPop}) {
    _dragAnimCtl.stop();
    _dragAnim = Tween<double>(begin: _dragDy, end: target).animate(
        CurvedAnimation(parent: _dragAnimCtl, curve: Curves.easeOut));
    _dragAnimCtl.duration =
        Duration(milliseconds: thenPop ? 180 : 220);
    _dragAnimCtl.forward(from: 0).whenComplete(() {
      if (thenPop && mounted) Navigator.pop(context, _index);
    });
  }

  void _onDragEnd(DragEndDetails details) {
    if (_closing) return;
    final velocity = details.primaryVelocity ?? 0;
    final height = MediaQuery.sizeOf(context).height;
    if (_dragDy > 120 || (_dragDy > 40 && velocity > 600)) {
      _closing = true;
      _animateDragTo(height, thenPop: true);
    } else if (_dragDy > 0) {
      _animateDragTo(0, thenPop: false);
    }
  }

  void _toggleZoom(int i) {
    final ctl = _zoomCtl(i);
    if (ctl.value.getMaxScaleOnAxis() > 1.01) {
      ctl.value = Matrix4.identity();
      setState(() => _zoomed = false);
      return;
    }
    final pos = _doubleTapPos?.localPosition ?? Offset.zero;
    const scale = 2.5;
    ctl.value = Matrix4.translationValues(
            -pos.dx * (scale - 1), -pos.dy * (scale - 1), 0) *
        Matrix4.diagonal3Values(scale, scale, 1);
    setState(() => _zoomed = true);
  }

  void _menu(int i) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.save_alt),
              title: Text('保存第 ${_pageNumber(i)} 张到相册'),
              onTap: () {
                Navigator.pop(ctx);
                widget.onSaveToAlbum(i);
              },
            ),
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title: Text('下载第 ${_pageNumber(i)} 张到离线'),
              onTap: () {
                Navigator.pop(ctx);
                widget.onDownloadOffline(i);
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _image(int i) {
    final img = widget.images[i];
    final error = const Center(
        child: Icon(Icons.broken_image_outlined,
            color: Colors.white38, size: 64));
    return img.url.startsWith('file://')
        ? Image.file(File(TvBox.filePath(img.url)),
            fit: BoxFit.contain, errorBuilder: (_, __, ___) => error)
        : CoverImage(
            url: img.url,
            headers: img.headers,
            fit: BoxFit.contain,
            cacheDirName: 'comic_cache',
            maxBytes: 25 * 1024 * 1024,
            maxFiles: 2000,
            showProgress: true,
            cacheWidth: 2000,
            placeholder: error);
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height;
    final progress = height <= 0 ? 0.0 : (_dragDy / height).clamp(0.0, 1.0);
    // 返回带回当前页码：底下阅读/详情页据此定位到这一页，
    // 而不是停在点开时的那张。系统返回/顶栏返回也走这里。
    return PopScope<int>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) Navigator.pop(context, _index);
      },
      child: Scaffold(
      // 透明底 + 自绘黑幕：下滑时黑幕变淡、内容跟手下移，
      // 露出底下的阅读/详情页（路由 opaque:false）。
      backgroundColor: Colors.transparent,
      body: Container(
        color: Colors.black.withValues(alpha: 1 - progress),
        child: Transform.translate(
          offset: Offset(0, _dragDy),
          child: Transform.scale(
            scale: 1 - progress * 0.08,
            child: Stack(
              children: [
                PageView.builder(
                  controller: _pageCtl,
                  itemCount: widget.images.length,
                  onPageChanged: (i) => setState(() {
                    _index = i;
                    _zoomed =
                        _zoomCtl(i).value.getMaxScaleOnAxis() > 1.01;
                  }),
                  itemBuilder: (ctx, i) => GestureDetector(
                    onTap: () =>
                        setState(() => _barsVisible = !_barsVisible),
                    onDoubleTapDown: (d) => _doubleTapPos = d,
                    onDoubleTap: () => _toggleZoom(i),
                    onLongPress: () => _menu(i),
                    // 下滑关闭：放大时不挂此手势，拖动归图片平移。
                    onVerticalDragStart: _zoomed || _closing
                        ? null
                        : (_) => _dragAnimCtl.stop(),
                    onVerticalDragUpdate: _zoomed || _closing
                        ? null
                        : (d) => setState(() => _dragDy =
                            (_dragDy + d.delta.dy).clamp(0.0, height)),
                    onVerticalDragEnd:
                        _zoomed || _closing ? null : _onDragEnd,
                    onVerticalDragCancel: _zoomed || _closing
                        ? null
                        : () {
                            if (_dragDy > 0) {
                              _animateDragTo(0, thenPop: false);
                            }
                          },
                    child: InteractiveViewer(
                      transformationController: _zoomCtl(i),
                      minScale: 0.5,
                      maxScale: 5,
                      // 未放大关平移，下滑手势才抢得到；
                      // 双指缩放不受影响，放大后自动恢复平移。
                      panEnabled: _zoomed,
                      onInteractionUpdate: (_) {
                        final zoomed =
                            _zoomCtl(i).value.getMaxScaleOnAxis() > 1.01;
                        if (zoomed != _zoomed) {
                          setState(() => _zoomed = zoomed);
                        }
                      },
                      child: SizedBox.expand(child: _image(i)),
                    ),
                  ),
                ),
                if (_barsVisible) ...[
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: AppBar(
                      backgroundColor: Colors.black54,
                      foregroundColor: Colors.white,
                      title: Text(
                          '${widget.pageNumbers.isEmpty ? '' : '第${_pageNumber(_index)}张 · '}'
                          '${_index + 1}/${widget.images.length} · ${widget.title}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14)),
                      actions: [
                        IconButton(
                          tooltip: '保存此图到相册',
                          icon: const Icon(Icons.save_alt),
                          onPressed: () => widget.onSaveToAlbum(_index),
                        ),
                        IconButton(
                          tooltip: '下载此图到离线',
                          icon: const Icon(Icons.download_outlined),
                          onPressed: () =>
                              widget.onDownloadOffline(_index),
                        ),
                      ],
                    ),
                  ),
                  const Positioned(
                    left: 0,
                    right: 0,
                    bottom: 24,
                    child: IgnorePointer(
                      child: Text('下滑关闭 · 左右滑翻页 · 双击放大',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                              color: Colors.white54, fontSize: 12)),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}

/// 小说阅读器：段落排版，字号可调，上一章/下一章，记进度。
class NovelReaderPage extends StatefulWidget {
  final MediaPlugin plugin;
  final String itemId;
  final String title;
  final String cover;
  final List<MediaChapter> chapters;
  final int index;

  /// 离线阅读：本地段落/图片（非空时不走源）。
  final List<String>? localParagraphs;
  final List<File>? localImages;
  const NovelReaderPage({
    super.key,
    required this.plugin,
    required this.itemId,
    required this.title,
    required this.cover,
    required this.chapters,
    required this.index,
    this.localParagraphs,
    this.localImages,
  });

  @override
  State<NovelReaderPage> createState() => _NovelReaderPageState();
}

class _NovelReaderPageState extends State<NovelReaderPage> {
  late int _index = widget.index;
  List<String> _paragraphs = [];
  List<String> _images = [];
  bool _loading = true;
  String? _error;
  double _fontSize = 18;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<bool> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final chapter = widget.chapters[_index];
      if (widget.localParagraphs != null) {
        _paragraphs = widget.localParagraphs!;
        _images = (widget.localImages ?? [])
            .map((f) => Uri.file(f.path).toString())
            .toList();
        if (mounted) setState(() => _loading = false);
        return true;
      }
      final c =
          await IdjMedia(widget.plugin).content(widget.itemId, chapter.id);
      _paragraphs = c.paragraphs;
      _images = c.images;
      await _saveProgress({
        'key': 'novel|${widget.plugin.manifestUrl}|${widget.itemId}',
        'kind': 'novel',
        'itemId': widget.itemId,
        'title': widget.title,
        'cover': widget.cover,
        'chapterId': chapter.id,
        'chapterName': chapter.name,
        'pluginName': widget.plugin.name,
        'plugin': widget.plugin.toJson(),
        'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
    return _error == null;
  }

  @override
  Widget build(BuildContext context) {
    final chapter = widget.chapters[_index];
    return Scaffold(
      appBar: AppBar(
        title: Text(chapter.name,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: '听书',
            icon: const Icon(Icons.headphones_outlined),
            onPressed: _loading
                ? null
                : () => Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => TtsPlayerPage(
                          plugin: widget.plugin,
                          itemId: widget.itemId,
                          title: widget.title,
                          cover: widget.cover,
                          chapters: widget.chapters,
                          index: _index,
                          localParagraphs: widget.localParagraphs,
                        ),
                      ),
                    ),
          ),
          if (widget.localParagraphs == null)
            IconButton(
              tooltip: '下载本章到离线缓存',
              icon: const Icon(Icons.download),
              onPressed: () async {
                final chapter = widget.chapters[_index];
                await runOfflineDownload(
                  context,
                  '${widget.title} ${chapter.name}',
                  (onProgress) => Offline.downloadNovelChapter(
                    title: widget.title,
                    episode: chapter.name,
                    coverUrl: widget.cover,
                    sourceName: widget.plugin.name,
                    paragraphs: _paragraphs,
                    images: _images,
                    onProgress: onProgress,
                  ),
                );
              },
            ),
          IconButton(
            icon: const Icon(Icons.text_decrease),
            onPressed: () =>
                setState(() => _fontSize = (_fontSize - 1).clamp(14, 26)),
          ),
          IconButton(
            icon: const Icon(Icons.text_increase),
            onPressed: () =>
                setState(() => _fontSize = (_fontSize + 1).clamp(14, 26)),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                            IdjMedia.isBlockedError(_error!)
                                ? _error!
                                : '加载失败：$_error',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Colors.orangeAccent)),
                        const SizedBox(height: 16),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            OutlinedButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('返回'),
                            ),
                            const SizedBox(width: 12),
                            FilledButton(
                              onPressed: () => _load(),
                              child: const Text('重试'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              : ListView(
                  padding: centeredPadding(context, maxWidth: 760, bottom: 32),
                  children: [
                    Text(chapter.name,
                        style: const TextStyle(
                            fontSize: 22, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 16),
                    for (final p in _paragraphs)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: Text('　　$p',
                            style: TextStyle(
                                fontSize: _fontSize, height: 1.8)),
                      ),
                    for (final url in _images)
                      url.startsWith('file://')
                          ? Image.file(
                              File(TvBox.filePath(url)),
                              fit: BoxFit.fitWidth)
                          : Image.network(url, fit: BoxFit.fitWidth, cacheWidth: 1080, errorBuilder: (_, __, ___) => const SizedBox.shrink()),
                  ],
                ),
      bottomNavigationBar: SafeArea(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            TextButton(
              onPressed: _index > 0
                  ? () {
                      _index--;
                      _load();
                    }
                  : null,
              child: Text('上一章'),
            ),
            Text('${_index + 1} / ${widget.chapters.length}',
                style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant)),
            TextButton(
              onPressed: _index < widget.chapters.length - 1
                  ? () {
                      _index++;
                      _load();
                    }
                  : null,
              child: const Text('下一章'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 音乐播放页：封面、进度、上一首/下一首、音质、歌词。
class MusicPlayerPage extends StatefulWidget {
  final MediaPlugin plugin;
  final List<Map<String, dynamic>> tracks;
  final int index;
  const MusicPlayerPage({
    super.key,
    required this.plugin,
    required this.tracks,
    required this.index,
  });

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage> {
  final _svc = MusicPlayerService.instance;
  bool _showLyrics = false;
  bool _fav = false;
  int _favIndex = -1;
  final _lyricScroll = ScrollController();
  int _lastLyricLine = -2;

  Map<String, dynamic> get _track => _svc.track ?? widget.tracks[widget.index];

  @override
  void initState() {
    super.initState();
    _svc.addListener(_onSvc);
    // 返回不停止：播放器在全局服务里。同一队列（悬浮按钮回来/点正在播的歌）
    // 不重新解析；新队列才开播。
    if (!_svc.isSameQueue(widget.plugin, widget.tracks, widget.index)) {
      _svc.playQueue(widget.plugin, widget.tracks, widget.index);
    }
    _refreshFav();
  }

  @override
  void dispose() {
    // 只摘监听，不 dispose 播放器——音乐继续播，列表页悬浮按钮接管。
    _svc.removeListener(_onSvc);
    _lyricScroll.dispose();
    super.dispose();
  }

  void _onSvc() {
    if (!mounted) return;
    if (_svc.index != _favIndex) _refreshFav();
    setState(() {});
  }

  Future<void> _refreshFav() async {
    _favIndex = _svc.index;
    if (widget.plugin.audio) return; // 有声书章节不按歌曲收藏
    final fav = await Favorites.isMediaFav(
        Favorites.musicKey(_svc.plugin ?? widget.plugin, _track));
    if (mounted) setState(() => _fav = fav);
  }

  @override
  Widget build(BuildContext context) {
    final player = _svc.player;
    final pos = player?.value.position ?? Duration.zero;
    final dur = player?.value.duration ?? Duration.zero;
    final playing = player?.value.isPlaying ?? false;
    var currentLyric = -1;
    for (var i = 0; i < _svc.lyrics.length; i++) {
      final sec = _svc.lyrics[i].sec;
      if (sec >= 0 && sec <= pos.inSeconds) currentLyric = i;
    }
    // 当前行变化时把歌词滚到中间（行高固定 44，与 itemExtent 一致）。
    if (_showLyrics && currentLyric >= 0 && currentLyric != _lastLyricLine) {
      _lastLyricLine = currentLyric;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_lyricScroll.hasClients) return;
        final viewH = _lyricScroll.position.viewportDimension;
        final target = (currentLyric * 44 - viewH / 2 + 22)
            .clamp(0.0, _lyricScroll.position.maxScrollExtent);
        _lyricScroll.animateTo(target,
            duration: const Duration(milliseconds: 350),
            curve: Curves.easeOut);
      });
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.plugin.name),
        actions: [
          if (!widget.plugin.audio)
            IconButton(
              tooltip: _fav ? '取消收藏' : '收藏',
              icon: Icon(_fav ? Icons.favorite : Icons.favorite_border,
                  color: _fav ? Colors.pinkAccent : null),
              onPressed: () async {
                final now = await Favorites.toggleMedia(
                    Favorites.musicEntry(widget.plugin, _track));
                if (mounted) {
                  setState(() => _fav = now);
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text(now ? '已收藏到我喜欢的歌曲' : '已取消收藏')));
                }
              },
            ),
          IconButton(
            tooltip: '下载到离线缓存',
            icon: const Icon(Icons.download),
            onPressed: () async {
              final track = _track;
              await runOfflineDownload(
                context,
                '${track['title'] ?? ''}',
                (onProgress) async {
                  final r =
                      await IdjMedia(widget.plugin).playTrack(track, _svc.quality);
                  return Offline.downloadMedia(
                    kind: 'music',
                    title: '${track['title'] ?? '未知歌曲'}',
                    episode: '${track['artist'] ?? ''}',
                    coverUrl: '${track['cover'] ?? ''}',
                    sourceName: widget.plugin.name,
                    url: r.url,
                    headers: r.headers,
                    onProgress: onProgress,
                  );
                },
              );
            },
          ),
        ],
      ),
      body: Padding(
        padding: centeredPadding(context, maxWidth: 640, top: 24, bottom: 24),
        child: Column(
          children: [
            if (_showLyrics)
              // 点歌词必切到歌词区：有歌词滚动显示，加载中/无歌词
              // 也明说，不再只变按钮文字、界面不动。
              Expanded(
                child: _svc.lyrics.isEmpty
                    ? Center(
                        child: _svc.lyricsLoading
                            ? const Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  CircularProgressIndicator(),
                                  SizedBox(height: 12),
                                  Text('歌词加载中…'),
                                ],
                              )
                            : Text('暂无歌词',
                                style: TextStyle(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant)),
                      )
                    : ListView.builder(
                        controller: _lyricScroll,
                        itemExtent: 44,
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        itemCount: _svc.lyrics.length,
                        itemBuilder: (ctx, i) => Center(
                          child: Text(
                            _svc.lyrics[i].text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: i == currentLyric ? 18 : 15,
                              color: i == currentLyric
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                              fontWeight: i == currentLyric
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          ),
                        ),
                      ),
              )
            else ...[
              const Spacer(),
              GestureDetector(
                onTap: () => setState(() => _showLyrics = true),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: _cover('${_track['cover'] ?? ''}',
                      width: 260, height: 260),
                ),
              ),
              const Spacer(),
            ],
            Text('${_track['title'] ?? ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            SizedBox(height: 4),
            Text('${_track['artist'] ?? ''}',
                style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
            if (_svc.error != null) ...[
              const SizedBox(height: 12),
              Text(_svc.error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.orangeAccent)),
            ],
            const SizedBox(height: 16),
            Slider(
              value: dur.inSeconds == 0
                  ? 0
                  : (pos.inSeconds / dur.inSeconds).clamp(0.0, 1.0),
              onChanged: player == null
                  ? null
                  : (v) {
                      player.seekTo(
                          Duration(seconds: (v * dur.inSeconds).round()));
                    },
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(_fmtDur(pos.inSeconds),
                    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
                Text(_fmtDur(dur.inSeconds),
                    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              ],
            ),
            // 毛玻璃圆钮：主播放钮大一号，上下首小一号。
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                GlassCircleButton(
                  icon: Icons.skip_previous,
                  size: 48,
                  iconSize: 24,
                  tooltip: '上一首',
                  onPressed: _svc.hasPrev ? () => _svc.prev() : null,
                ),
                const SizedBox(width: 20),
                _svc.loading
                    ? const SizedBox(
                        width: 72,
                        height: 72,
                        child: Padding(
                          padding: EdgeInsets.all(18),
                          child: CircularProgressIndicator(strokeWidth: 3),
                        ))
                    : GlassCircleButton(
                        icon: playing ? Icons.pause : Icons.play_arrow,
                        size: 72,
                        iconSize: 36,
                        tooltip: playing ? '暂停' : '播放',
                        onPressed: () => _svc.toggle(),
                      ),
                const SizedBox(width: 20),
                GlassCircleButton(
                  icon: Icons.skip_next,
                  size: 48,
                  iconSize: 24,
                  tooltip: '下一首',
                  onPressed: _svc.hasNext ? () => _svc.next() : null,
                ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (final q in ['128k', '320k', 'flac'])
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: GlassPillButton(
                      label: q,
                      selected: _svc.quality == q,
                      onPressed: () => _svc.setQuality(q),
                    ),
                  ),
                const SizedBox(width: 12),
                GlassPillButton(
                  label: _showLyrics ? '封面' : '歌词',
                  onPressed: () =>
                      setState(() => _showLyrics = !_showLyrics),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 音乐列表页悬浮按钮：唱片旋转（播放时转、暂停停转），
/// 点按回音乐播放详情页，长按菜单 暂停/继续、停止、上一首、下一首；
/// 停止后队列清空，按钮自动隐藏。
/// 悬浮按钮位置：最右边贴边、垂直约 65%（中间偏下一点），不挡列表主要操作。
class _RightMiddleFabLocation extends FloatingActionButtonLocation {
  const _RightMiddleFabLocation();

  @override
  Offset getOffset(ScaffoldPrelayoutGeometry scaffoldGeometry) {
    final fabSize = scaffoldGeometry.floatingActionButtonSize;
    final scaffoldSize = scaffoldGeometry.scaffoldSize;
    return Offset(
      scaffoldSize.width - fabSize.width - 12,
      scaffoldSize.height * 0.65 - fabSize.height / 2,
    );
  }
}

class _MusicFab extends StatefulWidget {
  const _MusicFab();

  @override
  State<_MusicFab> createState() => _MusicFabState();
}

class _MusicFabState extends State<_MusicFab>
    with SingleTickerProviderStateMixin {
  final _svc = MusicPlayerService.instance;
  late final AnimationController _spin =
      AnimationController(vsync: this, duration: const Duration(seconds: 8));

  @override
  void initState() {
    super.initState();
    _svc.addListener(_sync);
    _sync();
  }

  @override
  void dispose() {
    _svc.removeListener(_sync);
    _spin.dispose();
    super.dispose();
  }

  void _sync() {
    if (_svc.isPlaying) {
      if (!_spin.isAnimating) _spin.repeat();
    } else {
      _spin.stop(); // 停在当前角度，不跳回
    }
    if (mounted) setState(() {});
  }

  void _openPlayer() {
    final plugin = _svc.plugin;
    if (plugin == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MusicPlayerPage(
            plugin: plugin, tracks: _svc.tracks, index: _svc.index),
      ),
    );
  }

  void _menu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.skip_previous),
              title: const Text('上一首'),
              enabled: _svc.hasPrev,
              onTap: () {
                Navigator.pop(ctx);
                _svc.prev();
              },
            ),
            ListTile(
              leading:
                  Icon(_svc.isPlaying ? Icons.pause : Icons.play_arrow),
              title: Text(_svc.isPlaying ? '暂停' : '继续播放'),
              onTap: () {
                Navigator.pop(ctx);
                _svc.toggle();
              },
            ),
            ListTile(
              leading: const Icon(Icons.skip_next),
              title: const Text('下一首'),
              enabled: _svc.hasNext,
              onTap: () {
                Navigator.pop(ctx);
                _svc.next();
              },
            ),
            ListTile(
              leading: const Icon(Icons.stop_circle_outlined),
              title: const Text('停止'),
              onTap: () {
                Navigator.pop(ctx);
                _svc.stop(); // 清队列，悬浮按钮随之关掉
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_svc.showFab) return const SizedBox.shrink();
    final cover = '${_svc.track?['cover'] ?? ''}';
    return GestureDetector(
      onTap: _openPlayer,
      onLongPress: _menu,
      child: Container(
        width: 58,
        height: 58,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          boxShadow: const [
            BoxShadow(color: Colors.black38, blurRadius: 8, offset: Offset(0, 3)),
          ],
          border: Border.all(color: Colors.white24, width: 2),
        ),
        child: RotationTransition(
          turns: _spin,
          child: ClipOval(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (cover.isNotEmpty)
                  CoverImage(
                      url: cover,
                      fit: BoxFit.cover,
                      cacheWidth: 720,
                      placeholder: const ColoredBox(
                          color: Color(0xFF2A2A2E),
                          child: Icon(Icons.music_note,
                              color: Colors.white54)))
                else
                  const ColoredBox(
                      color: Color(0xFF2A2A2E),
                      child:
                          Icon(Icons.music_note, color: Colors.white54)),
                Center(
                  child: Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Theme.of(context).scaffoldBackgroundColor,
                      border:
                          Border.all(color: Colors.black26, width: 1),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
