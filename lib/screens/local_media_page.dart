import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart' show FilePickerResult, FileType;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../services/file_pick.dart';
import '../services/store.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/responsive.dart';
import 'player_page.dart';

/// 本地文件区：本机（App 文档目录）/ 添加文件夹 / 播放文件 /
/// 从照片播放 / 播放链接。图片走查看器，视频走现有播放器。
const _imageExts = {
  'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic', 'heif', 'avif',
};
const _videoExts = {
  'mp4', 'mov', 'm4v', 'mkv', 'avi', 'webm', 'flv', 'ts', 'm2ts',
  'wmv', '3gp', 'mpg', 'mpeg',
};

String _ext(String path) {
  final i = path.lastIndexOf('.');
  return i < 0 ? '' : path.substring(i + 1).toLowerCase();
}

bool isLocalImage(String path) => _imageExts.contains(_ext(path));
bool isLocalVideo(String path) => _videoExts.contains(_ext(path));

class LocalMediaItem {
  final String path;
  final int size;
  final DateTime modified;
  const LocalMediaItem(this.path, this.size, this.modified);
  String get name => path.split(Platform.pathSeparator).last;
  bool get isVideo => isLocalVideo(path);
  String get sizeLabel {
    if (size >= 1 << 30) return '${(size / (1 << 30)).toStringAsFixed(1)} GB';
    if (size >= 1 << 20) return '${(size / (1 << 20)).toStringAsFixed(1)} MB';
    if (size >= 1 << 10) return '${(size / (1 << 10)).toStringAsFixed(0)} KB';
    return '$size B';
  }
}

/// 递归扫描目录里的图片/视频（上限 3000，跳过隐藏目录）。
Future<List<LocalMediaItem>> scanLocalMedia(String root) async {
  final out = <LocalMediaItem>[];
  final dir = Directory(root);
  if (!await dir.exists()) return out;
  try {
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      if (e.path.split(Platform.pathSeparator).any((s) => s.startsWith('.') || s == 'private_vault')) {
        continue;
      }
      if (!isLocalImage(e.path) && !isLocalVideo(e.path)) continue;
      try {
        final st = await e.stat();
        out.add(LocalMediaItem(e.path, st.size, st.modified));
      } catch (_) {}
      if (out.length >= 3000) break;
    }
  } catch (_) {
    // 外部文件夹权限失效等：返回已扫到的，页面会提示重新添加。
  }
  out.sort((a, b) => b.modified.compareTo(a.modified));
  return out;
}

void openLocalItem(BuildContext context, List<LocalMediaItem> all,
    LocalMediaItem item) {
  if (item.isVideo) {
    final videos = all.where((e) => e.isVideo).toList();
    final idx = videos.indexOf(item);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          title: item.name,
          url: Uri.file(item.path).toString(),
          record: false,
          lines: [
            ('本地', [for (final v in videos) (v.name, Uri.file(v.path).toString())])
          ],
          episodeIndex: idx < 0 ? 0 : idx,
        ),
      ),
    );
  } else {
    final images = all.where((e) => !e.isVideo).toList();
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LocalImageViewer(
            images: images, initialIndex: images.indexOf(item).clamp(0, 1 << 30)),
      ),
    );
  }
}

/// 本机 / 文件夹媒体列表页。
class LocalMediaPage extends StatefulWidget {
  final String title;

  /// 要扫描的目录；null = App 文档目录（本机）。
  final String? root;
  const LocalMediaPage({super.key, required this.title, this.root});

  @override
  State<LocalMediaPage> createState() => _LocalMediaPageState();
}

class _LocalMediaPageState extends State<LocalMediaPage> {
  List<LocalMediaItem> _items = [];
  bool _loading = true;
  String _filter = '全部';
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final root = widget.root ??
          (await getApplicationDocumentsDirectory()).path;
      final items = await scanLocalMedia(root);
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
        _error = items.isEmpty && widget.root != null &&
                !Directory(widget.root!).existsSync()
            ? '文件夹打不开（权限失效或已移动），回上一页重新添加一次。'
            : null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final shown = _items.where((e) {
      if (_filter == '视频') return e.isVideo;
      if (_filter == '图片') return !e.isVideo;
      return true;
    }).toList();
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: _load),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Row(
                    children: [
                      for (final f in ['全部', '视频', '图片'])
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(f),
                            selected: _filter == f,
                            onSelected: (_) => setState(() => _filter = f),
                          ),
                        ),
                      const Spacer(),
                      Text('${shown.length} 个',
                          style: TextStyle(color: cs.onSurfaceVariant)),
                    ],
                  ),
                ),
                Expanded(
                  child: shown.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                              _error ??
                                  (widget.root == null
                                      ? 'App 文档目录里还没有图片/视频。\n把文件放进「文件」App 的 Sorce 文件夹，或用「添加文件夹 / 播放文件 / 从照片播放」。'
                                      : '这个文件夹里没有图片/视频。'),
                              textAlign: TextAlign.center,
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                          ),
                        )
                      : GridView.builder(
                          padding: centeredPadding(context,
                              maxWidth: 1100, top: 8),
                          gridDelegate: posterDelegate(context,
                              childAspectRatio: 0.78),
                          itemCount: shown.length,
                          itemBuilder: (ctx, i) {
                            final e = shown[i];
                            return GestureDetector(
                              onTap: () => openLocalItem(context, shown, e),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(12),
                                      child: e.isVideo
                                          ? Container(
                                              width: double.infinity,
                                              color: cs.surfaceContainerHigh,
                                              child: const Icon(
                                                  Icons.play_circle_fill,
                                                  size: 44),
                                            )
                                          : Image.file(File(e.path),
                                              width: double.infinity,
                                              fit: BoxFit.cover,
                                              cacheWidth: 360,
                                              errorBuilder: (_, __, ___) =>
                                                  Container(
                                                color:
                                                    cs.surfaceContainerHigh,
                                                child: const Icon(
                                                    Icons.broken_image),
                                              )),
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(e.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12)),
                                  Text(e.sizeLabel,
                                      style: TextStyle(
                                          fontSize: 11,
                                          color: cs.onSurfaceVariant)),
                                ],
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

/// 图片查看器：左右滑动、双指缩放、保存到相册。
class LocalImageViewer extends StatefulWidget {
  final List<LocalMediaItem> images;
  final int initialIndex;
  const LocalImageViewer(
      {super.key, required this.images, this.initialIndex = 0});

  @override
  State<LocalImageViewer> createState() => _LocalImageViewerState();
}

class _LocalImageViewerState extends State<LocalImageViewer> {
  late final PageController _ctl =
      PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;

  Future<void> _save() async {
    final item = widget.images[_index];
    try {
      if (!await Gal.hasPermission() && !await Gal.requestPermission()) {
        throw Exception('没有相册权限');
      }
      await Gal.putImageBytes(await File(item.path).readAsBytes(),
          name: item.name.replaceAll(RegExp(r'\.[^.]+$'), ''));
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已保存到相册')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.images[_index];
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text('${_index + 1}/${widget.images.length} · ${item.name}',
            style: const TextStyle(fontSize: 14)),
        actions: [
          IconButton(
              icon: const Icon(Icons.save_alt),
              tooltip: '保存到相册',
              onPressed: _save),
        ],
      ),
      body: PageView.builder(
        controller: _ctl,
        itemCount: widget.images.length,
        onPageChanged: (i) => setState(() => _index = i),
        itemBuilder: (ctx, i) => InteractiveViewer(
          minScale: 0.5,
          maxScale: 5,
          child: Center(
            child: Image.file(File(widget.images[i].path),
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => const Icon(
                    Icons.broken_image,
                    color: Colors.white54,
                    size: 64)),
          ),
        ),
      ),
    );
  }
}

// ---- 入口动作（home_page 卡片调用）----

Future<void> openLocalDevice(BuildContext context) async {
  await Navigator.push(
    context,
    MaterialPageRoute(
        builder: (_) => const LocalMediaPage(title: '本机')),
  );
}

/// 添加文件夹：选文件夹扫描，并记住（下次点卡片直接进列表，
/// 长按可移除记录）。已添加过则直接打开最近一个。
Future<void> addLocalFolder(BuildContext context) async {
  final saved = await Store.loadJsonList('local_media_folders');
  if (saved.isNotEmpty && context.mounted) {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final f in saved)
              ListTile(
                leading: const Icon(Icons.folder),
                title: Text('${f['name']}'),
                subtitle: Text('${f['path']}',
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    final ok = await confirmDelete(ctx,
                        title: '移除文件夹记录',
                        content: '移除「${f['name']}」的记录？文件夹里的文件不会被删除。');
                    if (!ok) return;
                    saved.remove(f);
                    await Store.saveJsonList('local_media_folders', saved);
                    if (ctx.mounted) Navigator.pop(ctx, 'removed');
                  },
                ),
                onTap: () => Navigator.pop(ctx, '${f['path']}'),
              ),
            ListTile(
              leading: const Icon(Icons.create_new_folder_outlined),
              title: const Text('添加新文件夹'),
              onTap: () => Navigator.pop(ctx, ''),
            ),
          ],
        ),
      ),
    );
    if (choice == null || choice == 'removed' || !context.mounted) return;
    if (choice.isNotEmpty) {
      final name = choice.split(Platform.pathSeparator).last;
      await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => LocalMediaPage(title: name, root: choice)),
      );
      return;
    }
  }
  final path = await FilePick.pickDirectory();
  if (path == null || path.isEmpty || !context.mounted) return;
  final name = path.split(Platform.pathSeparator).last;
  saved.removeWhere((f) => f['path'] == path);
  saved.insert(0, {'name': name, 'path': path});
  await Store.saveJsonList('local_media_folders', saved.take(20).toList());
  if (!context.mounted) return;
  await Navigator.push(
    context,
    MaterialPageRoute(
        builder: (_) => LocalMediaPage(title: name, root: path)),
  );
}

/// 播放文件：选单个视频或图片。
Future<void> playLocalFile(BuildContext context) async {
  FilePickerResult? result;
  try {
    result = await FilePick.pick(
      type: FileType.custom,
      allowedExtensions: [..._videoExts, ..._imageExts],
    );
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('$e'.replaceFirst('Exception: ', ''))));
    }
    return;
  }
  final f = result?.files.single;
  if (f == null || f.path == null || !context.mounted) return;
  final item = LocalMediaItem(f.path!, f.size, DateTime.now());
  openLocalItem(context, [item], item);
}

/// 从照片播放：相册选视频或图片（可多选图片连看）。
Future<void> playFromPhotos(BuildContext context) async {
  final picker = ImagePicker();
  if (!context.mounted) return;
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.play_circle),
            title: const Text('选视频'),
            onTap: () => Navigator.pop(ctx, 'video'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library),
            title: const Text('选图片（可多选）'),
            onTap: () => Navigator.pop(ctx, 'image'),
          ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;
  try {
    if (choice == 'video') {
      final x = await picker.pickVideo(source: ImageSource.gallery);
      if (x == null || !context.mounted) return;
      final item = LocalMediaItem(x.path, await x.length(), DateTime.now());
      openLocalItem(context, [item], item);
    } else {
      final xs = await picker.pickMultiImage();
      if (xs.isEmpty || !context.mounted) return;
      final items = [
        for (final x in xs)
          LocalMediaItem(x.path, await x.length(), DateTime.now())
      ];
      if (!context.mounted) return;
      openLocalItem(context, items, items.first);
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('打开相册失败（检查相册权限）：$e')));
    }
  }
}

/// 播放链接：粘贴 m3u8/mp4 等直链观看，带历史。
Future<void> playFromLink(BuildContext context) async {
  final ctl = TextEditingController();
  final clip = await Clipboard.getData(Clipboard.kTextPlain);
  final clipText = clip?.text?.trim() ?? '';
  if (RegExp(r'^https?://\S+$').hasMatch(clipText)) ctl.text = clipText;
  var history = await Store.loadJsonList('play_link_history');
  if (!context.mounted) return;
  final url = await showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        title: const Text('播放链接'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: ctl,
                autofocus: true,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  hintText: '粘贴 m3u8 / mp4 等播放链接',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
              ),
              if (history.isNotEmpty) ...[
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text('最近播放',
                      style: TextStyle(
                          color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final h in history.take(10))
                        ListTile(
                          dense: true,
                          title: Text('${h['url']}',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: IconButton(
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () async {
                              history.remove(h);
                              await Store.saveJsonList(
                                  'play_link_history', history);
                              setLocal(() {});
                            },
                          ),
                          onTap: () => Navigator.pop(ctx, '${h['url']}'),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('播放')),
        ],
      ),
    ),
  );
  if (url == null || url.isEmpty || !context.mounted) return;
  var link = url;
  if (!link.contains('://')) link = 'https://$link';
  history.removeWhere((h) => h['url'] == link);
  history.insert(0, {'url': link, 'at': DateTime.now().millisecondsSinceEpoch});
  await Store.saveJsonList('play_link_history', history.take(30).toList());
  if (!context.mounted) return;
  final name = Uri.tryParse(link)?.pathSegments.lastOrNull ?? '播放链接';
  await Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => PlayerPage(
        title: name.isEmpty ? '播放链接' : Uri.decodeComponent(name),
        url: link,
      ),
    ),
  );
}


/// 本地私密：PIN 锁定的私密空间（App 文档目录 private_vault，
/// 本地文件扫描会跳过它）。首次设置 PIN，之后验证；可导入文件进来。
Future<void> openLocalPrivate(BuildContext context) async {
  final saved = await Store.loadJsonList('local_private_pin');
  final hash = saved.isEmpty ? '' : '${saved.first['hash'] ?? ''}';
  if (!context.mounted) return;
  final pin = await showDialog<String>(
    context: context,
    builder: (ctx) {
      final ctl = TextEditingController();
      return AlertDialog(
        title: Text(hash.isEmpty ? '设置私密空间 PIN' : '输入 PIN'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          obscureText: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
              hintText: hash.isEmpty ? '设置 4-8 位数字 PIN' : '私密空间 PIN'),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: Text(hash.isEmpty ? '设置并进入' : '进入')),
        ],
      );
    },
  );
  if (pin == null || pin.isEmpty || !context.mounted) return;
  final digest = sha256.convert(utf8.encode('sorce-private|$pin')).toString();
  if (hash.isEmpty) {
    if (!RegExp(r'^\d{4,8}$').hasMatch(pin)) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('PIN 需为 4-8 位数字')));
      return;
    }
    await Store.saveJsonList('local_private_pin', [
      {'hash': digest}
    ]);
  } else if (digest != hash) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('PIN 不对')));
    return;
  }
  final docs = await getApplicationDocumentsDirectory();
  final vault = Directory('${docs.path}/private_vault');
  await vault.create(recursive: true);
  if (!context.mounted) return;
  final action = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.lock),
          title: const Text('打开私密空间'),
          onTap: () => Navigator.pop(ctx, 'open'),
        ),
        ListTile(
          leading: const Icon(Icons.file_download_outlined),
          title: const Text('导入文件到私密空间'),
          subtitle: const Text('复制一份进来，原文件不动'),
          onTap: () => Navigator.pop(ctx, 'import'),
        ),
      ]),
    ),
  );
  if (action == null || !context.mounted) return;
  if (action == 'import') {
    final result = await FilePick.pick(
        type: FileType.custom,
        allowedExtensions: [..._videoExts, ..._imageExts]);
    final f = result?.files.single;
    if (f?.path == null || !context.mounted) return;
    final name = f!.path!.split(Platform.pathSeparator).last;
    await File(f.path!).copy('${vault.path}/$name');
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已导入「$name」到私密空间')));
  }
  if (!context.mounted) return;
  await Navigator.push(
    context,
    MaterialPageRoute(
        builder: (_) => LocalMediaPage(title: '本地私密', root: vault.path)),
  );
}
