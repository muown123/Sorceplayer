import 'dart:io';

import 'package:flutter/material.dart';
import '../widgets/responsive.dart';

import '../services/media_sources.dart';
import '../services/offline.dart';
import 'media_pages.dart';
import 'player_page.dart';

/// 离线缓存页：列表 / 离线播放阅读 / 删除 / 总占用。
class OfflinePage extends StatefulWidget {
  const OfflinePage({super.key});

  @override
  State<OfflinePage> createState() => _OfflinePageState();
}

class _OfflinePageState extends State<OfflinePage> {
  List<OfflineEntry> _entries = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await Offline.load();
    if (mounted) {
      setState(() {
        _entries = list;
        _loading = false;
      });
    }
  }

  Future<void> _open(OfflineEntry e) async {
    switch (e.kind) {
      case 'video':
      case 'music':
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => PlayerPage(
              title: e.title,
              episode: e.episode,
              url: Uri.file(e.localPath).toString(),
              record: false,
            ),
          ),
        );
      case 'comic':
        final images = await Offline.comicImages(e);
        if (!mounted) return;
        if (images.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('离线图片文件已丢失')));
          return;
        }
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => ComicReaderPage(
              plugin: const MediaPlugin(
                  name: '离线缓存', manifestUrl: 'offline', type: 'comic'),
              itemId: e.id,
              title: e.title,
              cover: e.cover,
              chapters: [MediaChapter(id: e.id, name: e.episode)],
              index: 0,
              localImages: images,
              localPageNumbers: e.pages,
            ),
          ),
        );
      case 'novel':
        try {
          final c = await Offline.novelContent(e);
          if (!mounted) return;
          await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => NovelReaderPage(
                plugin: const MediaPlugin(
                    name: '离线缓存', manifestUrl: 'offline', type: 'novel'),
                itemId: e.id,
                title: e.title,
                cover: e.cover,
                chapters: [MediaChapter(id: e.id, name: e.episode)],
                index: 0,
                localParagraphs: c.paragraphs,
                localImages: c.images,
              ),
            ),
          );
        } catch (err) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('离线正文读取失败：$err')));
          }
        }
    }
    await _load();
  }

  Future<void> _confirmDelete(OfflineEntry e) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除离线缓存'),
        content: Text('删除「${e.title} ${e.displayEpisode}」？本地文件会一并删除。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok == true) {
      await Offline.delete(e);
      await _load();
    }
  }

  IconData _kindIcon(String kind) => switch (kind) {
        'video' => Icons.movie_outlined,
        'music' => Icons.music_note,
        'comic' => Icons.menu_book,
        'novel' => Icons.book,
        _ => Icons.folder_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final total = _entries.fold(0, (a, e) => a + e.sizeBytes);
    return Scaffold(
      appBar: AppBar(title: const Text('离线缓存')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _entries.isEmpty
              ? Center(
                  child: Text(
                    '还没有离线缓存\n播放页/阅读页点下载即可离线看',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView(
                    padding: centeredPadding(context, bottom: 32),
                    children: [
                      Text(
                        '共 ${_entries.length} 项 · 占用 ${Offline.fmtSize(total)}',
                        style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant),
                      ),
                      const SizedBox(height: 12),
                      for (final e in _entries)
                        Dismissible(
                          key: ValueKey(e.id),
                          direction: DismissDirection.endToStart,
                          background: Container(
                            alignment: Alignment.centerRight,
                            padding: const EdgeInsets.only(right: 20),
                            margin: const EdgeInsets.only(bottom: 10),
                            decoration: BoxDecoration(
                              color: Colors.redAccent,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child:
                                const Icon(Icons.delete, color: Colors.white),
                          ),
                          confirmDismiss: (_) async {
                            await _confirmDelete(e);
                            return false;
                          },
                          child: Container(
                            margin: const EdgeInsets.only(bottom: 10),
                            decoration: BoxDecoration(
                              color: Theme.of(context)
                                  .colorScheme
                                  .surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 6),
                              leading: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: e.cover.isNotEmpty &&
                                        File(e.cover).existsSync()
                                    ? Image.file(File(e.cover),
                                        width: 48,
                                        height: 64,
                                        cacheWidth: 240,
                                        fit: BoxFit.cover)
                                    : Container(
                                        width: 48,
                                        height: 64,
                                        color: const Color(0xFF2A2A2E),
                                        child: Icon(_kindIcon(e.kind),
                                            color: Colors.white38),
                                      ),
                              ),
                              title: Text(
                                e.episode.isEmpty
                                    ? e.title
                                    : '${e.title} · ${e.displayEpisode}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${e.kindLabel}'
                                '${e.pages.isEmpty ? '' : ' · 已离线${e.pagesLabel}（共${e.pages.length}张）'}'
                                ' · ${Offline.fmtSize(e.sizeBytes)}'
                                '${e.sourceName.isEmpty ? '' : ' · ${e.sourceName}'}',
                                style: TextStyle(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant),
                              ),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => _open(e),
                              onLongPress: () => _confirmDelete(e),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
    );
  }
}
