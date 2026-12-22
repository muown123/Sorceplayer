import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/cover_image.dart';
import '../services/icon_library.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/clearable_search_field.dart';

/// 自定义图标库：添加图标库 JSON 链接（如 Rex-icons.json），
/// 图标清单本地缓存，网格点选返回图标图片地址。
/// [pick] 为 true 时是选择模式（点图标 pop 返回 url，顶部
/// 「从相册选择」pop 返回 data URI），false 时是管理模式
/// （设置里进来，只增删/刷新库，无相册入口）。
class IconLibraryPage extends StatefulWidget {
  final bool pick;
  const IconLibraryPage({super.key, this.pick = true});

  @override
  State<IconLibraryPage> createState() => _IconLibraryPageState();
}

class _IconLibraryPageState extends State<IconLibraryPage> {
  List<IconLibrary> _libs = [];
  bool _loading = true;
  String? _busyUrl; // 正在拉取的库链接

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final libs = await IconLibraries.load();
    if (!mounted) return;
    setState(() {
      _libs = libs;
      _loading = false;
    });
    // 还没拉过清单的库（如预置的 Rex 库）打开时自动拉一次并缓存。
    for (final lib in libs.where((e) => e.icons.isEmpty)) {
      _refresh(lib, silent: true);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _persist() => IconLibraries.save(_libs);

  Future<void> _refresh(IconLibrary lib, {bool silent = false}) async {
    if (_busyUrl == lib.url) return;
    setState(() => _busyUrl = lib.url);
    try {
      final fresh = await IconLibraries.fetch(lib.url);
      if (!mounted) return;
      setState(() {
        _libs = [
          for (final e in _libs) e.url == lib.url ? fresh : e,
        ];
      });
      await _persist();
      if (!silent) _toast('已更新：${fresh.name}（${fresh.icons.length} 个图标）');
    } catch (e) {
      if (!silent) _toast('$e');
    } finally {
      if (mounted) setState(() => _busyUrl = null);
    }
  }

  /// 添加图标库：可一次粘贴多个链接（每行一个），逐个拉取
  /// 校验，已添加的跳过，失败的不影响其余。
  Future<void> _addLibrary() async {
    final ctl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加图标库'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: TextInputType.url,
          minLines: 1,
          maxLines: 5,
          decoration: const InputDecoration(
            labelText: '图标库链接（JSON，可多个，每行一个）',
            hintText: 'https://…/Rex-icons.json',
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('添加')),
        ],
      ),
    );
    if (raw == null || raw.isEmpty || !mounted) return;
    final urls = raw
        .split(RegExp(r'[\n\r,，\s]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList();
    var added = 0;
    var skipped = 0;
    final failed = <String>[];
    for (final url in urls) {
      if (!mounted) return;
      if (_libs.any((e) => e.url == url)) {
        skipped++;
        continue;
      }
      setState(() => _busyUrl = url);
      try {
        final lib = await IconLibraries.fetch(url);
        if (!mounted) return;
        setState(() => _libs = [..._libs, lib]);
        await _persist();
        added++;
      } catch (e) {
        failed.add('$url（$e）');
      } finally {
        if (mounted) setState(() => _busyUrl = null);
      }
    }
    if (!mounted) return;
    if (urls.length == 1 && added == 1) {
      _toast('已添加：${_libs.last.name}（${_libs.last.icons.length} 个图标）');
    } else {
      _toast('图标库：新增 $added 个'
          '${skipped > 0 ? '，已存在跳过 $skipped 个' : ''}'
          '${failed.isEmpty ? '' : '，失败 ${failed.length} 个'}');
    }
  }

  /// 从相册选择（原卡片菜单并列入口，2026-12-22 移到这里）：
  /// 选图参数与原逻辑一致（256 上限、质量 85），返回
  /// data URI，调用方原样落盘显示。
  Future<void> _pickFromAlbum() async {
    try {
      final picked = await ImagePicker().pickImage(
          source: ImageSource.gallery,
          maxWidth: 256,
          maxHeight: 256,
          imageQuality: 85);
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      if (bytes.isEmpty) {
        _toast('没读到这张图片，换一张试试');
        return;
      }
      if (!mounted) return;
      Navigator.pop(
          context, 'data:image/jpeg;base64,${base64Encode(bytes)}');
    } catch (_) {
      // 相册权限被拒/选图失败不能装没事，明示原因。
      _toast('打开相册失败，请在系统设置里允许访问照片后重试');
    }
  }

  Future<void> _deleteLibrary(IconLibrary lib) async {
    final ok = await confirmDelete(context,
        title: '删除图标库', content: '删除「${lib.name}」？已选用的图标不受影响。');
    if (!ok || !mounted) return;
    setState(() => _libs = _libs.where((e) => e.url != lib.url).toList());
    await _persist();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.pick ? '从图标库选择' : '自定义图标库'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_link),
            tooltip: '添加图标库链接',
            onPressed: _addLibrary,
          ),
        ],
      ),
      body: Column(children: [
        if (widget.pick)
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('从相册选择'),
            trailing: const Icon(Icons.chevron_right),
            onTap: _pickFromAlbum,
          ),
        if (widget.pick) const Divider(height: 1, indent: 16, endIndent: 16),
        Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _libs.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('还没有图标库，添加一个图标库 JSON 链接',
                            textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _addLibrary,
                          icon: const Icon(Icons.add_link),
                          label: const Text('添加图标库'),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.builder(
                  itemCount: _libs.length,
                  itemBuilder: (_, i) {
                    final lib = _libs[i];
                    final busy = _busyUrl == lib.url;
                    return ListTile(
                      leading: const Icon(Icons.collections_outlined),
                      title: Text(lib.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                          lib.icons.isEmpty
                              ? (busy ? '正在拉取…' : '未拉取，点按拉取')
                              : '${lib.icons.length} 个图标'
                                  '${lib.description.isEmpty ? '' : ' · ${lib.description}'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        if (busy)
                          const SizedBox(
                              width: 20,
                              height: 20,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2))
                        else
                          IconButton(
                            icon: const Icon(Icons.refresh),
                            tooltip: '更新图标库',
                            onPressed: () => _refresh(lib),
                          ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: '删除图标库',
                          onPressed: () => _deleteLibrary(lib),
                        ),
                      ]),
                      onTap: () async {
                        if (lib.icons.isEmpty) {
                          await _refresh(lib);
                          return;
                        }
                        if (!mounted) return;
                        final picked = await Navigator.push<String>(
                          context,
                          MaterialPageRoute(
                              builder: (_) => _IconGridPage(
                                  library: lib, pick: widget.pick)),
                        );
                        if (picked != null && mounted && widget.pick) {
                          Navigator.pop(context, picked);
                        }
                      },
                    );
                  },
                )),
      ]),
    );
  }
}

/// 单个图标库的图标网格：搜索 + 点选（图片走 CoverImage 缓存）。
class _IconGridPage extends StatefulWidget {
  final IconLibrary library;
  final bool pick;
  const _IconGridPage({required this.library, required this.pick});

  @override
  State<_IconGridPage> createState() => _IconGridPageState();
}

class _IconGridPageState extends State<_IconGridPage> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final icons = widget.library.icons
        .where((e) =>
            _query.isEmpty || e.name.toLowerCase().contains(_query))
        .toList();
    return Scaffold(
      appBar: AppBar(title: Text(widget.library.name)),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: ClearableSearchField(
            decoration: InputDecoration(
              hintText: '搜索图标（共 ${widget.library.icons.length} 个）',
              prefixIcon: const Icon(Icons.search),
              filled: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(16),
                borderSide: BorderSide.none,
              ),
            ),
            onChanged: (v) =>
                setState(() => _query = v.trim().toLowerCase()),
          ),
        ),
        Expanded(
          child: icons.isEmpty
              ? const Center(child: Text('没有匹配的图标'))
              : GridView.builder(
                  padding: const EdgeInsets.all(16),
                  gridDelegate:
                      const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 150,
                    mainAxisSpacing: 12,
                    crossAxisSpacing: 12,
                    childAspectRatio: 1.25,
                  ),
                  itemCount: icons.length,
                  itemBuilder: (_, i) {
                    final icon = icons[i];
                    return InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: widget.pick
                          ? () => Navigator.pop(context, icon.url)
                          : null,
                      child: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest
                              .withValues(alpha: 0.55),
                        ),
                        child: Column(children: [
                          Expanded(
                            child: CoverImage(
                              url: icon.url,
                              headers: const {
                                'User-Agent':
                                    'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
                                'Referer': 'https://rexfile.20110827.xyz/',
                              },
                              fit: BoxFit.contain,
                              hdUpgrade: false,
                              cacheWidth: 240,
                              cacheDirName: 'icon_cache',
                              maxBytes: 4 * 1024 * 1024,
                              placeholder: const Icon(
                                  Icons.image_outlined,
                                  size: 28),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(icon.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12)),
                        ]),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }
}
