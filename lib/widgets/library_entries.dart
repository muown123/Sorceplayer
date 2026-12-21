import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../models/models.dart';
import '../screens/cloud_drive_page.dart';
import '../screens/live_page.dart';
import '../screens/guangya_page.dart';
import '../screens/icon_library_page.dart';
import '../services/cover_image.dart';
import '../screens/local_media_page.dart';
import '../screens/site_page.dart';
import '../services/cloud_drives.dart';
import '../services/guangya.dart';
import '../services/store.dart';
import 'cloud_icons.dart';
import 'option_sheet.dart';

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

  /// 正在拖动的卡 id；拖动中其余卡片 AnimatedPositioned 让位。
  String? _draggingId;

  /// 起拖前的顺序快照：原地长按松手（弹菜单）时回滚预览排序。
  List<String>? _orderBeforeDrag;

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

  /// 拖动中实时预览排序（不落盘）：指针进入某卡范围，
  /// 被拖卡占其位、其余卡动画让位，换位给一次轻震动。
  void _previewMove(String draggedId, String targetId) {
    if (draggedId == targetId || _draggingId != draggedId) return;
    final ids = [for (final e in _sorted) e.id];
    final from = ids.indexOf(draggedId);
    final to = ids.indexOf(targetId);
    if (from < 0 || to < 0 || from == to) return;
    ids.removeAt(from);
    ids.insert(to, draggedId);
    setState(() => _order = ids);
    HapticFeedback.selectionClick();
  }

  void _dragStarted(String id) {
    _orderBeforeDrag = [for (final e in _sorted) e.id];
    setState(() => _draggingId = id);
    HapticFeedback.mediumImpact();
  }

  /// 松手：真拖动过（位移≥14）保留预览顺序并落盘；
  /// 原地长按回滚到起拖前顺序（随后弹编辑菜单）。
  Future<void> _dragEnded(String id, double moved) async {
    final before = _orderBeforeDrag;
    _orderBeforeDrag = null;
    if (moved < 14) {
      setState(() {
        _draggingId = null;
        if (before != null) _order = before;
      });
      return;
    }
    final ids = [for (final e in _sorted) e.id];
    setState(() {
      _draggingId = null;
      _order = ids;
    });
    HapticFeedback.lightImpact();
    await Store.saveJsonList(_orderKey, [
      for (final e in ids) {'id': e}
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final items = _loaded ? _sorted : widget.items;
    return LayoutBuilder(builder: (context, box) {
      const spacing = 12.0;
      const extent = 138.0;
      final cellW =
          (box.maxWidth - spacing * (widget.columns - 1)) / widget.columns;
      final rows =
          items.isEmpty ? 0 : (items.length + widget.columns - 1) ~/ widget.columns;
      // 不用 GridView：每卡 AnimatedPositioned 按预览顺序定位，
      // 拖动换位时其余卡平滑让位（GridView 换位是瞬移）。
      return SizedBox(
        width: box.maxWidth,
        height: rows == 0 ? 0 : rows * extent + (rows - 1) * 10,
        child: Stack(children: [
          for (var i = 0; i < items.length; i++)
            AnimatedPositioned(
              key: ValueKey(items[i].id),
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              left: (i % widget.columns) * (cellW + spacing),
              top: (i ~/ widget.columns) * (extent + 10),
              width: cellW,
              height: extent,
              child: DragTarget<String>(
                onWillAcceptWithDetails: (d) => d.data != items[i].id,
                onMove: (d) => _previewMove(d.data, items[i].id),
                onAcceptWithDetails: (d) => _previewMove(d.data, items[i].id),
                builder: (context, candidate, _) => _DraggableCard(
                  item: items[i],
                  cellW: cellW,
                  extent: extent,
                  dimmed: _draggingId != null && _draggingId != items[i].id,
                  onDragStarted: () => _dragStarted(items[i].id),
                  onDragEnded: (moved) => _dragEnded(items[i].id, moved),
                ),
              ),
            ),
        ]),
      );
    });
  }
}


/// 长按拖动排序（照参考图效果）：拖起卡半透明放大+大阴影+
/// 品牌色罩层，原位留虚线感占位框，其余卡动画让位，
/// 起拖/换位/落位震动；长按后原地松手（位移<14）弹编辑菜单。
class _DraggableCard extends StatefulWidget {
  final LibraryGridItem item;
  final double cellW;
  final double extent;

  /// 别卡拖动中：本卡略缩小，突出被拖卡。
  final bool dimmed;
  final VoidCallback onDragStarted;
  final ValueChanged<double> onDragEnded;
  const _DraggableCard(
      {required this.item,
      required this.cellW,
      required this.extent,
      required this.dimmed,
      required this.onDragStarted,
      required this.onDragEnded});
  @override
  State<_DraggableCard> createState() => _DraggableCardState();
}

class _DraggableCardState extends State<_DraggableCard> {
  Offset? _start;
  double _moved = 0;
  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final primary = Theme.of(context).colorScheme.primary;
    return LongPressDraggable<String>(
      data: item.id,
      delay: const Duration(milliseconds: 350),
      onDragStarted: () {
        _start = null;
        _moved = 0;
        widget.onDragStarted();
      },
      onDragUpdate: (d) {
        _start ??= d.globalPosition;
        final m = (d.globalPosition - _start!).distance;
        if (m > _moved) _moved = m;
      },
      onDragEnd: (_) {
        widget.onDragEnded(_moved);
        if (_moved < 14 && item.onMenu != null) {
          WidgetsBinding.instance
              .addPostFrameCallback((_) => item.onMenu!());
        }
      },
      // 拖起形态：180ms 内放大到 1.06、透明到 0.88，
      // 大软阴影 + 半透明品牌色罩层（参考图蓝色半透明卡）。
      feedback: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        builder: (context, t, child) => Transform.scale(
          scale: 1 + 0.06 * t,
          child: Opacity(opacity: 1 - 0.12 * t, child: child),
        ),
        child: Material(
          color: Colors.transparent,
          child: Container(
            width: widget.cellW,
            height: widget.extent,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(26),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.38),
                  blurRadius: 34,
                  spreadRadius: 2,
                  offset: const Offset(0, 16),
                ),
              ],
            ),
            child: Stack(children: [
              Positioned.fill(child: item.child),
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(26),
                      color: primary.withValues(alpha: 0.20),
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.28),
                          width: 1),
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ),
      ),
      // 占位：空框 + 淡填充 + 主题色描边，不放卡本体
      //（卡带 GlobalKey，与 feedback 同挂会重复 key）。
      childWhenDragging: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
        builder: (context, t, _) => Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            color: primary.withValues(alpha: 0.07 * t),
            border: Border.all(
                color: primary.withValues(alpha: 0.38 * t), width: 1.5),
          ),
        ),
      ),
      child: AnimatedScale(
        scale: widget.dimmed ? 0.97 : 1,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        child: item.child,
      ),
    );
  }
}

/// 上方 4 卡：本地文件 / 相册视频 / 网络链接 / 媒体库。
List<LibraryGridItem> libraryTopItems(BuildContext context,
    {required VoidCallback onMediaLibrary}) {
  return [
    _item('top:local', Icons.folder, Colors.amber, '本地文件', '本机 / 文件夹 / 播放文件', () => _localSheet(context), footerLeft: '本地'),
    _item('top:photos', Icons.photo_library, Colors.blue, '相册视频', '从照片播放', () => playFromPhotos(context), footerLeft: '相册'),
    _item('top:link', Icons.link, Colors.teal, '网络链接', 'm3u8 / mp4 直链', () => playFromLink(context), footerLeft: '直链'),
    _item('top:media', Icons.video_library, Colors.greenAccent, '媒体库', 'Emby / Jellyfin / AList', onMediaLibrary, footerLeft: '媒体库'),
  ];
}

/// 网盘卡片（内置，默认序在上方 4 卡之后、服务器之前）。
/// 照参考图：名称+绿/红点、右品牌图标、已用/总容量、
/// 类型+最近打开相对时间。已登录不显示扫码/Cookie 等
/// 登录方式；容量取不到显示「已登录」，不编造。
List<LibraryGridItem> libraryCloudItems(BuildContext context) {
  void push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  return [
    for (final (kind, icon, color, key) in [
      (CloudKind.quark, Icons.cloud, Colors.lightBlue, 'quark'),
      (CloudKind.uc, Icons.cloud, Colors.orange, 'uc'),
      (CloudKind.pan115, Icons.storage, Colors.teal, 'pan115'),
      (CloudKind.tianyi, Icons.cloud, Colors.redAccent, 'tianyi'),
      (CloudKind.baidu, Icons.cloud, Colors.indigoAccent, 'baidu'),
      (CloudKind.pikpak, Icons.cloud, Colors.blueAccent, 'pikpak'),
      (CloudKind.ali, Icons.cloud, Colors.deepPurpleAccent, 'ali'),
      (CloudKind.pan123, Icons.storage, Colors.green, 'pan123'),
      (CloudKind.xunlei, Icons.bolt, Colors.blueAccent, 'xunlei'),
      (CloudKind.yidong, Icons.cloud, Colors.blue, 'yidong'),
    ])
      _item('cloud:$key', icon, color, kind.label, '',
          () {
            CloudDrives.markOpened(kind);
            push(CloudDrivePage(kind: kind));
          },
          iconKey: key, cloudKind: kind, footerLeft: kind.label),
    _item('cloud:guangya', Icons.wb_sunny, Colors.amber, '光鸭云盘', '',
        () => push(const GuangyaPage()),
        iconKey: 'guangya', guangya: true, footerLeft: '光鸭云盘'),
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
          '',
          () => Navigator.push(context,
              MaterialPageRoute(builder: (_) => SitePage(site: site))),
          footerLeft: site.type == 10 ? 'AList' : '服务器'),
  ];
}

/// 本地私密 / IPTV / 账户（默认序最后，同样可拖）。
List<LibraryGridItem> libraryExtraItems(BuildContext context) {
  void push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));
  return [
    _item('extra:private', Icons.lock, Colors.indigoAccent, '本地私密',
        'PIN 锁定空间', () => openLocalPrivate(context),
        footerLeft: '本地'),
    _item('extra:iptv', Icons.live_tv, Colors.redAccent, 'IPTV', '直播列表',
        () => _iptv(context),
        footerLeft: '直播'),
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
        iconKey: 'bilibili', footerLeft: '视频'),
    _item(
        'account:douyin',
        Icons.music_note,
        Theme.of(context).colorScheme.onSurfaceVariant,
        '抖音',
        '热搜榜',
        () => push(const SitePage(
            site: Site(key: 'douyin', name: '抖音', type: 15, api: 'douyin://'))),
        iconKey: 'douyin', footerLeft: '视频'),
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
        iconKey: 'hongguo', footerLeft: '短剧'),
  ];
}


/// 统一卡片（照参考图）：深色染色渐变大圆角胶囊卡，
/// 左上名称 17 + 绿/红状态点、右上头像/品牌图标 44、
/// 中下容量或副信息 14、底行类型 13 + 相对时间 + ⋯。
/// 浅色主题同结构换浅染色。长按原地松手或点 ⋯ 弹编辑
/// 菜单：编辑名称 / 修改图标（相册选图）/ 恢复默认，
/// 落盘本机（library_card_custom_v1）。
class _LibraryCard extends StatefulWidget {
  final String id;
  final IconData icon;
  final Color color;
  final String title;

  /// 中下行：非网盘卡的副信息；网盘卡传空，由容量/登录态生成。
  final String subtitle;
  final VoidCallback onTap;
  final String? iconKey;

  /// 底行左侧类型（如 115 网盘 / AList / 本地）。
  final String footerLeft;

  /// 网盘卡：登录态/容量/最近打开从 CloudDrives 读。
  final CloudKind? cloudKind;

  /// 光鸭卡：登录态从 Guangya 读（无容量接口，不编造）。
  final bool guangya;
  const _LibraryCard(
      {super.key,
      required this.id,
      required this.icon,
      required this.color,
      required this.title,
      required this.subtitle,
      required this.onTap,
      this.iconKey,
      this.footerLeft = '',
      this.cloudKind,
      this.guangya = false});
  @override
  State<_LibraryCard> createState() => _LibraryCardState();
}

class _LibraryCardState extends State<_LibraryCard> {
  static const _customKey = 'library_card_custom_v1';
  String _name = '';
  String _iconB64 = '';
  bool _cloudReady = false;

  @override
  void initState() {
    super.initState();
    _load();
    if (widget.cloudKind != null || widget.guangya) _loadCloud();
  }

  Future<void> _loadCloud() async {
    if (widget.cloudKind != null) {
      await CloudDrives.load();
      if (!mounted) return;
      setState(() => _cloudReady = true);
      // 后台刷容量（10 分钟缓存），回来再刷新卡面。
      final k = widget.cloudKind!;
      if (CloudDrives.loggedIn(k)) {
        await CloudDrives.quota(k);
        if (mounted) setState(() {});
      }
    } else {
      await Guangya.load();
      if (mounted) setState(() => _cloudReady = true);
    }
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

  /// 按给定值落盘（不依赖 State 是否还活着：菜单打开期间
  /// 父页刷新重建卡片，旧 State 被销毁也不能把动作吞掉）。
  Future<void> _saveValues(String name, String iconB64) async {
    final list = await Store.loadJsonList(_customKey);
    final out = [
      for (final e in list)
        if ('${e['id']}' != widget.id) e,
      if (name.isNotEmpty || iconB64.isNotEmpty)
        {'id': widget.id, 'name': name, 'icon': iconB64},
    ];
    await Store.saveJsonList(_customKey, out);
  }

  void _apply(String name, String iconB64) {
    _name = name;
    _iconB64 = iconB64;
    if (mounted) setState(() {});
  }

  Future<void> showMenu() async {
    HapticFeedback.mediumImpact();
    // 关键：先抓住根 Navigator。旧写法全程用卡片自己的 context +
    // mounted 把关，菜单开着时父页一刷新（在线探测/容量回来都会
    // setState 重建网格、新建 GlobalKey），卡片 State 就被销毁，
    // 点「编辑名称/修改图标」后 action 被 mounted 检查静默丢弃，
    // 表现为点了没反应。后续弹窗一律走根 Navigator，不受影响。
    final nav = Navigator.of(context, rootNavigator: true);
    final messenger = ScaffoldMessenger.of(context);
    final defaultTitle = widget.title;
    var name = _name;
    var iconB64 = _iconB64;
    void toast(String text) => messenger.showSnackBar(SnackBar(
        content: Text(text), duration: const Duration(seconds: 2)));

    final action = await showModalBottomSheet<String>(
      context: nav.context,
      showDragHandle: true,
      builder: (ctx) => OptionSheetBody(
          title: name.isEmpty ? defaultTitle : name,
          children: [
            OptionTile(
                icon: Icons.edit_outlined,
                title: '编辑名称',
                onTap: () => Navigator.pop(ctx, 'rename')),
            OptionTile(
                icon: Icons.account_circle_outlined,
                title: '修改图标',
                onTap: () => Navigator.pop(ctx, 'icon')),
            OptionTile(
                icon: Icons.photo_library_outlined,
                title: '从相册选择',
                onTap: () => Navigator.pop(ctx, 'album')),
            if (iconB64.isNotEmpty)
              OptionTile(
                  icon: Icons.image_not_supported_outlined,
                  title: '恢复默认图标',
                  onTap: () => Navigator.pop(ctx, 'resetIcon')),
            if (name.isNotEmpty || iconB64.isNotEmpty)
              OptionTile(
                  icon: Icons.restart_alt,
                  title: '恢复默认',
                  onTap: () => Navigator.pop(ctx, 'reset')),
          ]),
    );
    if (action == null) return;
    // 菜单关闭动画走完再开下一层，避免两个路由叠着抢焦点。
    await Future<void>.delayed(const Duration(milliseconds: 60));

    if (action == 'rename') {
      final ctl =
          TextEditingController(text: name.isEmpty ? defaultTitle : name);
      final ok = await showDialog<bool>(
        context: nav.context,
        builder: (ctx) => AlertDialog(
          title: const Text('编辑名称'),
          content: TextField(
              controller: ctl,
              autofocus: true,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => Navigator.pop(ctx, true),
              decoration: InputDecoration(
                labelText: '卡片名称',
                hintText: defaultTitle,
                suffixIcon: IconButton(
                  icon: const Icon(Icons.clear),
                  tooltip: '清空（恢复默认名）',
                  onPressed: ctl.clear,
                ),
              )),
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
      if (ok != true) return;
      final v = ctl.text.trim();
      name = (v.isEmpty || v == defaultTitle) ? '' : v;
      _apply(name, iconB64);
      await _saveValues(name, iconB64);
      HapticFeedback.lightImpact();
      toast(name.isEmpty ? '已恢复默认名称' : '名称已改为「$name」');
    } else if (action == 'icon') {
      final picked = await nav.push<String>(
          MaterialPageRoute(builder: (_) => const IconLibraryPage()));
      if (picked == null || picked.isEmpty) return;
      iconB64 = picked;
      _apply(name, iconB64);
      await _saveValues(name, iconB64);
      HapticFeedback.lightImpact();
      toast('图标已更新');
    } else if (action == 'album') {
      try {
        final picked = await ImagePicker().pickImage(
            source: ImageSource.gallery,
            maxWidth: 256,
            maxHeight: 256,
            imageQuality: 85);
        if (picked == null) return;
        final bytes = await picked.readAsBytes();
        if (bytes.isEmpty) {
          toast('没读到这张图片，换一张试试');
          return;
        }
        iconB64 = base64Encode(bytes);
        _apply(name, iconB64);
        await _saveValues(name, iconB64);
        HapticFeedback.lightImpact();
        toast('图标已更新');
      } catch (_) {
        // 相册权限被拒/选图失败不能装没事，明示原因。
        toast('打开相册失败，请在系统设置里允许访问照片后重试');
      }
    } else if (action == 'resetIcon') {
      iconB64 = '';
      _apply(name, iconB64);
      await _saveValues(name, iconB64);
      toast('已恢复默认图标');
    } else if (action == 'reset') {
      name = '';
      iconB64 = '';
      _apply(name, iconB64);
      await _saveValues(name, iconB64);
      toast('已恢复默认');
    }
  }

  Widget _iconWidget() {
    if (_iconB64.startsWith('http')) {
      return ClipOval(
        child: CoverImage(
            url: _iconB64,
            width: 44,
            height: 44,
            fit: BoxFit.cover,
            hdUpgrade: false,
            cacheWidth: 240,
            cacheDirName: 'icon_cache',
            placeholder: Icon(widget.icon, color: widget.color, size: 36)),
      );
    }
    if (_iconB64.isNotEmpty) {
      try {
        return ClipOval(
          child: Image.memory(base64Decode(_iconB64),
              width: 44, height: 44, fit: BoxFit.cover),
        );
      } catch (_) {}
    }
    if (widget.iconKey != null) {
      return BrandIcon(widget.iconKey!,
          size: 44,
          fallback: Icon(widget.icon, color: widget.color, size: 36));
    }
    return Icon(widget.icon, color: widget.color, size: 36);
  }

  static String _fmtBytes(int b) {
    if (b <= 0) return '0';
    const units = ['B', 'K', 'M', 'G', 'T', 'P'];
    var v = b.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    final text = v >= 100
        ? v.toStringAsFixed(0)
        : v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
    return '$text${units[i]}';
  }

  static String _relative(int ms) {
    if (ms <= 0) return '未打开';
    final diff = DateTime.now().millisecondsSinceEpoch - ms;
    if (diff < 60 * 1000) return '刚刚';
    if (diff < 3600 * 1000) return '${diff ~/ (60 * 1000)}分钟前';
    if (diff < 24 * 3600 * 1000) return '${diff ~/ (3600 * 1000)}小时前';
    if (diff < 30 * 24 * 3600 * 1000) {
      return '${diff ~/ (24 * 3600 * 1000)}天前';
    }
    if (diff < 365 * 24 * 3600 * 1000) {
      return '${diff ~/ (30 * 24 * 3600 * 1000)}月前';
    }
    return '${diff ~/ (365 * 24 * 3600 * 1000)}年前';
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final tint = widget.color;
    final fg = dark ? Colors.white : const Color(0xFF1A1C1E);
    final sub = fg.withValues(alpha: 0.62);

    // 状态点与中下行：网盘看登录态/容量，其余用副信息。
    bool? online;
    var mid = widget.subtitle;
    var relative = '';
    final k = widget.cloudKind;
    if (k != null) {
      if (!_cloudReady) {
        mid = '';
      } else if (!CloudDrives.loggedIn(k)) {
        online = false;
        mid = '未登录';
      } else if (CloudDrives.authExpired(k)) {
        online = false;
        mid = '登录已过期';
      } else {
        online = true;
        final q = CloudDrives.cachedQuota(k);
        mid = q != null
            ? '${_fmtBytes(q.used)} / ${_fmtBytes(q.total)}'
            : '已登录';
      }
      if (_cloudReady) relative = _relative(CloudDrives.lastOpenedMs(k));
    } else if (widget.guangya) {
      if (!_cloudReady) {
        mid = '';
      } else {
        online = Guangya.loggedIn;
        mid = Guangya.loggedIn ? '已登录' : '未登录';
      }
    }

    return GestureDetector(
      onTap: widget.onTap,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 14, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(26),
          gradient: LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: dark
                ? [
                    Color.alphaBlend(
                        tint.withValues(alpha: 0.16),
                        const Color(0xFF1B1C1E)),
                    Color.alphaBlend(
                        tint.withValues(alpha: 0.42),
                        const Color(0xFF141516)),
                  ]
                : [
                    Color.alphaBlend(tint.withValues(alpha: 0.10), Colors.white),
                    Color.alphaBlend(tint.withValues(alpha: 0.22), Colors.white),
                  ],
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Row(children: [
                  Flexible(
                    child: Text(_name.isEmpty ? widget.title : _name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: fg,
                            fontSize: 17,
                            height: 1.15,
                            fontWeight: FontWeight.w600)),
                  ),
                  if (online != null) ...[
                    const SizedBox(width: 5),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: online
                              ? const Color(0xFF2ECC71)
                              : const Color(0xFFE5484D),
                        ),
                      ),
                    ),
                  ],
                ]),
              ),
              const SizedBox(width: 8),
              SizedBox(
                  width: 44,
                  height: 44,
                  child: Center(
                      child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 260),
                    transitionBuilder: (child, anim) => ScaleTransition(
                        scale: anim,
                        child: FadeTransition(opacity: anim, child: child)),
                    child: KeyedSubtree(
                        key: ValueKey(_iconB64.hashCode),
                        child: _iconWidget()),
                  ))),
            ]),
            const Spacer(),
            if (mid.isNotEmpty)
              Text(mid,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: sub, fontSize: 14)),
            const SizedBox(height: 4),
            Row(children: [
              Expanded(
                child: Text(widget.footerLeft,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: sub, fontSize: 13)),
              ),
              if (relative.isNotEmpty)
                Text(relative, style: TextStyle(color: sub, fontSize: 13)),
              const SizedBox(width: 2),
              // ⋯ 点击区放大到 36×28（旧版只有图标大小，点不准
              // 也像没反应）；长按卡片同样弹此菜单。
              InkWell(
                onTap: showMenu,
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: 36,
                  height: 28,
                  child: Icon(Icons.more_horiz, size: 20, color: sub),
                ),
              ),
            ]),
          ],
        ),
      ),
    );
  }
}

/// 卡片 State 的 GlobalKey 按 id 缓存复用。旧写法每次 build 都
/// 新建 GlobalKey，父页任何一次 setState（在线探测、容量刷新）
/// 都会销毁全部卡片 State：自定义名/图标闪回默认、打开着的
/// 编辑菜单动作被吞。缓存后 State 跨重建保留。
final _cardKeys = <String, GlobalKey<_LibraryCardState>>{};

LibraryGridItem _item(String id, IconData icon, Color color, String title,
    String subtitle, VoidCallback onTap,
    {String? iconKey,
    String footerLeft = '',
    CloudKind? cloudKind,
    bool guangya = false}) {
  final key = _cardKeys.putIfAbsent(id, () => GlobalKey<_LibraryCardState>());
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
        footerLeft: footerLeft,
        cloudKind: cloudKind,
        guangya: guangya),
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
