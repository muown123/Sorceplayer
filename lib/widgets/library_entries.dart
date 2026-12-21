import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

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

  /// 长按松手未拖动时弹出的编辑菜单（拖动则排序）。
  final VoidCallback? onMenu;
  const LibraryGridItem(this.id, this.child, {this.onMenu});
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
            builder: (context, candidate, _) => _DraggableCard(
              item: item,
              cellW: cellW,
              extent: extent,
              candidate: candidate.isNotEmpty,
            ),
          );
        },
      );
    });
  }
}


/// 长按拖动排序；长按后原地松手（位移<14）弹编辑菜单。
class _DraggableCard extends StatefulWidget {
  final LibraryGridItem item;
  final double cellW;
  final double extent;
  final bool candidate;
  const _DraggableCard(
      {required this.item,
      required this.cellW,
      required this.extent,
      required this.candidate});
  @override
  State<_DraggableCard> createState() => _DraggableCardState();
}

class _DraggableCardState extends State<_DraggableCard> {
  Offset? _start;
  double _moved = 0;
  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return LongPressDraggable<String>(
      data: item.id,
      onDragStarted: () {
        _start = null;
        _moved = 0;
      },
      onDragUpdate: (d) {
        _start ??= d.globalPosition;
        final m = (d.globalPosition - _start!).distance;
        if (m > _moved) _moved = m;
      },
      onDragEnd: (_) {
        if (_moved < 14 && item.onMenu != null) {
          WidgetsBinding.instance
              .addPostFrameCallback((_) => item.onMenu!());
        }
      },
      feedback: Material(
        color: Colors.transparent,
        elevation: 12,
        borderRadius: BorderRadius.circular(24),
        child: SizedBox(
            width: widget.cellW, height: widget.extent, child: item.child),
      ),
      childWhenDragging: Opacity(opacity: 0.35, child: item.child),
      child: !widget.candidate
          ? item.child
          : DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                    color: Theme.of(context).colorScheme.primary, width: 2),
              ),
              child: item.child,
            ),
    );
  }
}

/// 上方 4 卡：本地文件 / 相册视频 / 网络链接 / 媒体库。
List<LibraryGridItem> libraryTopItems(BuildContext context,
    {required VoidCallback onMediaLibrary}) {
  return [
    _item('top:local', Icons.folder, Colors.amber, '本地文件', '本机 / 文件夹 / 播放文件', () => _localSheet(context), titleSize: 18),
    _item('top:photos', Icons.photo_library, Colors.blue, '相册视频', '从照片播放', () => playFromPhotos(context), titleSize: 18),
    _item('top:link', Icons.link, Colors.teal, '网络链接', 'm3u8 / mp4 直链', () => playFromLink(context), titleSize: 18),
    _item('top:media', Icons.video_library, Colors.greenAccent, '媒体库', 'Emby / Jellyfin / AList', onMediaLibrary, titleSize: 18),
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
      _item('cloud:$key', icon, color, kind.label, sub,
          () => push(CloudDrivePage(kind: kind)),
          iconKey: key),
    _item('cloud:guangya', Icons.wb_sunny, Colors.amber, '光鸭云盘',
        '短信/扫码登录', () => push(const GuangyaPage()),
        iconKey: 'guangya'),
  ];
}

/// AList 等已添加的服务器类站点卡片（type 10）。
List<LibraryGridItem> librarySiteItems(
    BuildContext context, List<Site> sites) {
  return [
    for (final site in sites)
      _item(
          'site:${site.key}',
          Icons.storage,
          Colors.teal,
          site.name,
          site.type == 10 ? 'AList' : '服务器',
          () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => SitePage(site: site)))),
  ];
}

/// 本地私密 / IPTV / 账户（默认序最后，同样可拖）。
List<LibraryGridItem> libraryExtraItems(BuildContext context) {
  void push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  return [
    _item('extra:private', Icons.lock, Colors.indigoAccent, '本地私密',
        'PIN 锁定空间', () => openLocalPrivate(context),
        titleSize: 18),
    _item('extra:iptv', Icons.live_tv, Colors.redAccent, 'IPTV', '直播列表',
        () => _iptv(context),
        titleSize: 18),
    _item(
        'account:bilibili',
        Icons.live_tv,
        Colors.pinkAccent,
        '哔哩哔哩',
        '免登录看 · 登录提画质',
        () => push(const SitePage(
            site: Site(
                key: 'bilibili',
                name: '哔哩哔哩',
                type: 14,
                api: 'bilibili://'))),
        iconKey: 'bilibili'),
    _item(
        'account:douyin',
        Icons.music_note,
        Theme.of(context).colorScheme.onSurfaceVariant,
        '抖音',
        '热搜榜 · 点登录填Cookie',
        () => push(const SitePage(
            site: Site(key: 'douyin', name: '抖音', type: 15, api: 'douyin://'))),
        iconKey: 'douyin'),
    _item(
        'account:hongguo',
        Icons.person,
        Colors.indigoAccent,
        '红果短剧',
        '需App签名 · 看说明',
        () => push(const SitePage(
            site: Site(
                key: 'hongguo',
                name: '红果短剧',
                type: 16,
                api: 'hongguo://'))),
        iconKey: 'hongguo'),
  ];
}


/// 统一卡片：左上名称、右上图标（36 固定盒，上下列冲齐）、
/// 左下副信息、右下 ⋯。长按原地松手或点 ⋯ 弹编辑菜单：
/// 编辑名称 / 修改图标（相册选图）/ 恢复默认，落盘本机
/// （library_card_custom_v1，按卡片 id 存名称与图标 base64）。
class _LibraryCard extends StatefulWidget {
  final String id;
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final String? iconKey;
  final double titleSize;
  const _LibraryCard(
      {super.key,
      required this.id,
      required this.icon,
      required this.color,
      required this.title,
      required this.subtitle,
      required this.onTap,
      this.iconKey,
      this.titleSize = 16});
  @override
  State<_LibraryCard> createState() => _LibraryCardState();
}

class _LibraryCardState extends State<_LibraryCard> {
  static const _customKey = 'library_card_custom_v1';
  String _name = '';
  String _iconB64 = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await Store.loadJsonList(_customKey);
    for (final e in list) {
      if ('${e['id']}' == widget.id && mounted) {
        setState(() {
          _name = '${e['name'] ?? ''}';
          _iconB64 = '${e['icon'] ?? ''}';
        });
      }
    }
  }

  Future<void> _save() async {
    final list = await Store.loadJsonList(_customKey);
    final out = [
      for (final e in list)
        if ('${e['id']}' != widget.id) e,
      if (_name.isNotEmpty || _iconB64.isNotEmpty)
        {'id': widget.id, 'name': _name, 'icon': _iconB64},
    ];
    await Store.saveJsonList(_customKey, out);
  }

  Future<void> showMenu() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(_name.isEmpty ? widget.title : _name,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w700)),
            ),
          ),
          ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('编辑名称'),
              onTap: () => Navigator.pop(ctx, 'rename')),
          ListTile(
              leading: const Icon(Icons.account_circle_outlined),
              title: const Text('修改图标'),
              subtitle: const Text('从相册选择图片'),
              onTap: () => Navigator.pop(ctx, 'icon')),
          if (_name.isNotEmpty || _iconB64.isNotEmpty)
            ListTile(
                leading: const Icon(Icons.restart_alt),
                title: const Text('恢复默认'),
                subtitle: const Text('名称与图标都恢复'),
                onTap: () => Navigator.pop(ctx, 'reset')),
          const SizedBox(height: 8),
        ]),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'rename') {
      final ctl =
          TextEditingController(text: _name.isEmpty ? widget.title : _name);
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('编辑名称'),
          content: TextField(
              controller: ctl,
              autofocus: true,
              decoration: const InputDecoration(labelText: '卡片名称')),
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
      if (ok == true && mounted) {
        setState(() {
          final v = ctl.text.trim();
          _name = (v.isEmpty || v == widget.title) ? '' : v;
        });
        await _save();
      }
    } else if (action == 'icon') {
      final picked = await ImagePicker().pickImage(
          source: ImageSource.gallery, maxWidth: 256, maxHeight: 256, imageQuality: 85);
      if (picked == null || !mounted) return;
      final bytes = await picked.readAsBytes();
      if (!mounted) return;
      setState(() => _iconB64 = base64Encode(bytes));
      await _save();
    } else if (action == 'reset') {
      setState(() {
        _name = '';
        _iconB64 = '';
      });
      await _save();
    }
  }

  Widget _iconWidget() {
    if (_iconB64.isNotEmpty) {
      try {
        return ClipRRect(
          borderRadius: BorderRadius.circular(9),
          child: Image.memory(base64Decode(_iconB64),
              width: 36, height: 36, fit: BoxFit.cover),
        );
      } catch (_) {}
    }
    if (widget.iconKey != null) {
      return BrandIcon(widget.iconKey!,
          size: 36,
          fallback: Icon(widget.icon, color: widget.color, size: 32));
    }
    return Icon(widget.icon, color: widget.color, size: 32);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: widget.onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(22),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Text(_name.isEmpty ? widget.title : _name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: widget.titleSize,
                        height: 1.15,
                        fontWeight: FontWeight.w700)),
              ),
              const SizedBox(width: 8),
              SizedBox(width: 36, height: 36, child: Center(child: _iconWidget())),
            ]),
            const Spacer(),
            Row(children: [
              Expanded(
                child: Text(widget.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
              ),
              InkWell(
                onTap: showMenu,
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(Icons.more_horiz,
                      size: 18, color: cs.onSurfaceVariant),
                ),
              ),
            ]),
          ],
        ),
      ),
    );
  }
}

LibraryGridItem _item(String id, IconData icon, Color color, String title,
    String subtitle, VoidCallback onTap,
    {String? iconKey, double titleSize = 16}) {
  final key = GlobalKey<_LibraryCardState>();
  return LibraryGridItem(
    id,
    _LibraryCard(
        key: key,
        id: id,
        icon: icon,
        color: color,
        title: title,
        subtitle: subtitle,
        onTap: onTap,
        iconKey: iconKey,
        titleSize: titleSize),
    onMenu: () => key.currentState?.showMenu(),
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
