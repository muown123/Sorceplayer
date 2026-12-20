import 'package:flutter/material.dart';

import '../models/models.dart';
import '../screens/cloud_drive_page.dart';
import '../screens/live_page.dart';
import '../screens/guangya_page.dart';
import '../screens/local_media_page.dart';
import '../screens/site_page.dart';
import '../services/cloud_drives.dart';
import '../services/store.dart';
import 'cloud_icons.dart';

/// 资源库统一卡片网格（2026-12-20 23:58 Fujii 定版）：
/// 默认顺序 = 上方 4 卡（本地文件/相册视频/网络链接/媒体库），
/// 其下网盘、Emby/Jellyfin 服务器、AList 等按添加顺序依次排列，
/// 本地私密/IPTV/账户在最后。全部卡片（含上方 4 卡）长按拖动
/// 自定义排序，顺序落盘（library_order_v1）；新添加的服务器/AList
/// 不在已存顺序里时按默认序追加到后面，不打乱已排好的。
class LibraryGridItem {
  final String id;
  final Widget child;
  const LibraryGridItem(this.id, this.child);
}

class LibraryReorderGrid extends StatefulWidget {
  final List<LibraryGridItem> items;
  final int columns;
  const LibraryReorderGrid(
      {super.key, required this.items, this.columns = 2});

  @override
  State<LibraryReorderGrid> createState() => _LibraryReorderGridState();
}

class _LibraryReorderGridState extends State<LibraryReorderGrid> {
  static const _orderKey = 'library_order_v1';
  List<String> _order = [];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadOrder();
  }

  Future<void> _loadOrder() async {
    final saved = await Store.loadJsonList(_orderKey);
    if (!mounted) return;
    setState(() {
      _order = [for (final e in saved) '${e['id'] ?? ''}']
          .where((e) => e.isNotEmpty)
          .toList();
      _loaded = true;
    });
  }

  /// 按已存顺序排现有卡片；新卡片（新加服务器等）按默认序追加。
  List<LibraryGridItem> get _sorted {
    final byId = {for (final e in widget.items) e.id: e};
    final out = <LibraryGridItem>[];
    for (final id in _order) {
      final item = byId.remove(id);
      if (item != null) out.add(item);
    }
    for (final e in widget.items) {
      if (byId.containsKey(e.id)) out.add(e);
    }
    return out;
  }

  Future<void> _move(String draggedId, String targetId) async {
    if (draggedId == targetId) return;
    final ids = [for (final e in _sorted) e.id];
    final from = ids.indexOf(draggedId);
    final to = ids.indexOf(targetId);
    if (from < 0 || to < 0) return;
    ids.removeAt(from);
    ids.insert(to, draggedId);
    setState(() => _order = ids);
    await Store.saveJsonList(_orderKey, [
      for (final id in ids) {'id': id}
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final items = _loaded ? _sorted : widget.items;
    return LayoutBuilder(builder: (context, box) {
      const spacing = 12.0;
      const extent = 126.0;
      final cellW =
          (box.maxWidth - spacing * (widget.columns - 1)) / widget.columns;
      return GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: widget.columns,
          mainAxisSpacing: 10,
          crossAxisSpacing: spacing,
          mainAxisExtent: extent,
        ),
        itemCount: items.length,
        itemBuilder: (_, i) {
          final item = items[i];
          return DragTarget<String>(
            key: ValueKey(item.id),
            onWillAcceptWithDetails: (d) => d.data != item.id,
            onAcceptWithDetails: (d) => _move(d.data, item.id),
            builder: (context, candidate, _) => LongPressDraggable<String>(
              data: item.id,
              feedback: Material(
                color: Colors.transparent,
                elevation: 12,
                borderRadius: BorderRadius.circular(24),
                child: SizedBox(
                    width: cellW, height: extent, child: item.child),
              ),
              childWhenDragging: Opacity(opacity: 0.35, child: item.child),
              child: candidate.isEmpty
                  ? item.child
                  : DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(
                            color: Theme.of(context).colorScheme.primary,
                            width: 2),
                      ),
                      child: item.child,
                    ),
            ),
          );
        },
      );
    });
  }
}

/// 上方 4 卡：本地文件 / 相册视频 / 网络链接 / 媒体库。
List<LibraryGridItem> libraryTopItems(BuildContext context,
    {required VoidCallback onMediaLibrary}) {
  return [
    LibraryGridItem(
        'top:local',
        _bigCard(context, Icons.folder, Colors.amber, '本地文件',
            '本机 / 文件夹 / 播放文件', () => _localSheet(context))),
    LibraryGridItem(
        'top:photos',
        _bigCard(context, Icons.photo_library, Colors.blue, '相册视频',
            '从照片播放', () => playFromPhotos(context))),
    LibraryGridItem(
        'top:link',
        _bigCard(context, Icons.link, Colors.teal, '网络链接',
            'm3u8 / mp4 直链', () => playFromLink(context))),
    LibraryGridItem(
        'top:media',
        _bigCard(context, Icons.video_library, Colors.greenAccent, '媒体库',
            'Emby / Jellyfin / AList', onMediaLibrary)),
  ];
}

/// 网盘卡片（内置，默认序在上方 4 卡之后、服务器之前）。
List<LibraryGridItem> libraryCloudItems(BuildContext context) {
  void push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  return [
    for (final (kind, icon, color, sub, key) in [
      (CloudKind.quark, Icons.cloud, Colors.lightBlue, '扫码/Cookie', 'quark'),
      (CloudKind.uc, Icons.cloud, Colors.orange, 'Cookie', 'uc'),
      (CloudKind.pan115, Icons.storage, Colors.teal, '扫码/Cookie', 'pan115'),
      (CloudKind.tianyi, Icons.cloud, Colors.redAccent, 'Cookie', 'tianyi'),
      (CloudKind.baidu, Icons.cloud, Colors.indigoAccent, 'Cookie', 'baidu'),
      (CloudKind.pikpak, Icons.cloud, Colors.blueAccent, '账号密码/token',
          'pikpak'),
      (CloudKind.ali, Icons.cloud, Colors.deepPurpleAccent, 'refresh_token',
          'ali'),
      (CloudKind.pan123, Icons.storage, Colors.green, '账号密码/token',
          'pan123'),
      (CloudKind.xunlei, Icons.bolt, Colors.blueAccent, '短信验证码', 'xunlei'),
      (CloudKind.yidong, Icons.cloud, Colors.blue, '网页短信登录', 'yidong'),
    ])
      LibraryGridItem(
          'cloud:$key',
          _card(context, icon, color, kind.label, sub,
              () => push(CloudDrivePage(kind: kind)),
              iconKey: key)),
    LibraryGridItem(
        'cloud:guangya',
        _card(context, Icons.wb_sunny, Colors.amber, '光鸭云盘', '短信/扫码登录',
            () => push(const GuangyaPage()),
            iconKey: 'guangya')),
  ];
}

/// AList 等已添加的服务器类站点卡片（type 10）。
List<LibraryGridItem> librarySiteItems(
    BuildContext context, List<Site> sites) {
  return [
    for (final site in sites)
      LibraryGridItem(
          'site:${site.key}',
          _card(
              context,
              Icons.storage,
              Colors.teal,
              site.name,
              site.type == 10 ? 'AList' : '服务器',
              () => Navigator.push(context,
                  MaterialPageRoute(builder: (_) => SitePage(site: site))))),
  ];
}

/// 本地私密 / IPTV / 账户（默认序最后，同样可拖）。
List<LibraryGridItem> libraryExtraItems(BuildContext context) {
  void push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  return [
    LibraryGridItem(
        'extra:private',
        _bigCard(context, Icons.lock, Colors.indigoAccent, '本地私密',
            'PIN 锁定空间', () => openLocalPrivate(context))),
    LibraryGridItem(
        'extra:iptv',
        _bigCard(context, Icons.live_tv, Colors.redAccent, 'IPTV', '直播列表',
            () => _iptv(context))),
    LibraryGridItem(
        'account:bilibili',
        _card(context, Icons.live_tv, Colors.pinkAccent, '哔哩哔哩',
            '免登录看 · 登录提画质',
            () => push(const SitePage(
                site: Site(
                    key: 'bilibili',
                    name: '哔哩哔哩',
                    type: 14,
                    api: 'bilibili://'))),
            iconKey: 'bilibili')),
    LibraryGridItem(
        'account:douyin',
        _card(
            context,
            Icons.music_note,
            Theme.of(context).colorScheme.onSurfaceVariant,
            '抖音',
            '热搜榜 · 点登录填Cookie',
            () => push(const SitePage(
                site: Site(key: 'douyin', name: '抖音', type: 15, api: 'douyin://'))),
            iconKey: 'douyin')),
    LibraryGridItem(
        'account:hongguo',
        _card(context, Icons.person, Colors.indigoAccent, '红果短剧',
            '需App签名 · 看说明',
            () => push(const SitePage(
                site: Site(
                    key: 'hongguo',
                    name: '红果短剧',
                    type: 16,
                    api: 'hongguo://'))),
            iconKey: 'hongguo')),
  ];
}

Widget _bigCard(BuildContext context, IconData icon, Color color, String title,
    String subtitle, VoidCallback onTap) {
  final cs = Theme.of(context).colorScheme;
  return GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, color: color, size: 34),
          const SizedBox(height: 10),
          Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text(subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
        ],
      ),
    ),
  );
}

Widget _card(BuildContext context, IconData icon, Color color, String title,
    String subtitle, VoidCallback onTap,
    {String? iconKey}) {
  final cs = Theme.of(context).colorScheme;
  return GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (iconKey != null)
            BrandIcon(iconKey,
                size: 34,
                fallback: Icon(icon, color: color, size: 32))
          else
            Icon(icon, color: color, size: 32),
          const SizedBox(height: 9),
          Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          if (subtitle.isNotEmpty)
            Text(subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
        ],
      ),
    ),
  );
}

void _localSheet(BuildContext context) {
  showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.smartphone),
          title: const Text('本机'),
          subtitle: const Text('我的 iPhone'),
          onTap: () {
            Navigator.pop(ctx);
            openLocalDevice(context);
          },
        ),
        ListTile(
          leading: const Icon(Icons.create_new_folder_outlined),
          title: const Text('添加文件夹'),
          onTap: () {
            Navigator.pop(ctx);
            addLocalFolder(context);
          },
        ),
        ListTile(
          leading: const Icon(Icons.play_circle),
          title: const Text('播放文件'),
          onTap: () {
            Navigator.pop(ctx);
            playLocalFile(context);
          },
        ),
      ]),
    ),
  );
}

Future<void> _iptv(BuildContext context) async {
  final lives =
      (await Store.loadLiveSources()).where((e) => e.enabled).toList();
  if (!context.mounted) return;
  if (lives.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('还没有直播列表，去点播源添加直播订阅')));
    return;
  }
  if (lives.length == 1) {
    Navigator.push(
        context, MaterialPageRoute(builder: (_) => LivePage(source: lives.first)));
    return;
  }
  showModalBottomSheet<void>(
    context: context,
    builder: (ctx) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          for (final live in lives)
            ListTile(
              leading: const Icon(Icons.sensors),
              title: Text(live.name),
              onTap: () {
                Navigator.pop(ctx);
                Navigator.push(context,
                    MaterialPageRoute(builder: (_) => LivePage(source: live)));
              },
            ),
        ],
      ),
    ),
  );
}
