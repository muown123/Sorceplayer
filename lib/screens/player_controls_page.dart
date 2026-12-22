import 'package:flutter/material.dart';

import '../services/player_controls.dart';
import '../services/store.dart';
import '../widgets/responsive.dart';

/// 操控设置页：手势/倍速快进/旋转/播放器按钮，改完即存、播放页下次打开生效。
class PlayerControlsPage extends StatefulWidget {
  const PlayerControlsPage({super.key});

  @override
  State<PlayerControlsPage> createState() => _PlayerControlsPageState();
}

class _PlayerControlsPageState extends State<PlayerControlsPage> {
  PlayerControls? _c;
  double _defaultSpeed = 1.0;
  bool _pipEnabled = true;

  static const _speeds = [0.5, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0];
  static const _longSpeeds = [1.5, 2.0, 2.5, 3.0, 4.0, 6.0, 8.0];
  static const _seekSecs = [5, 10, 15, 30, 60];

  @override
  void initState() {
    super.initState();
    PlayerControls.load().then((c) {
      if (mounted) setState(() => _c = c);
    });
    Store.loadDefaultSpeed().then((s) {
      if (mounted) setState(() => _defaultSpeed = s);
    });
    Store.loadPipEnabled().then((v) {
      if (mounted) setState(() => _pipEnabled = v);
    });
  }

  void _apply(void Function(PlayerControls c) change) {
    final c = _c;
    if (c == null) return;
    setState(() => change(c));
    c.save();
  }

  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toStringAsFixed(1)}x' : '${s}x';

  Widget _switch(String title, String? subtitle, bool value,
      ValueChanged<bool> onChanged) {
    return SwitchListTile(
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      value: value,
      onChanged: onChanged,
    );
  }

  Widget _picker<T>(String title, T value, List<(T, String)> options,
      ValueChanged<T> onChanged) {
    return ListTile(
      title: Text(title),
      trailing: DropdownButton<T>(
        value: value,
        underline: const SizedBox.shrink(),
        items: [
          for (final (v, label) in options)
            DropdownMenuItem(value: v, child: Text(label)),
        ],
        onChanged: (v) {
          if (v != null) onChanged(v);
        },
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 24),
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Card(
          child: Column(
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      appBar: AppBar(title: const Text('操控')),
      body: c == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                _section('手势', [
                  _switch(
                    '拖动进度条时直接定位',
                    '开始横向拖动后，进度随手指在进度条上的位置移动；关闭则松手才跳转',
                    c.seekBarDirect,
                    (v) => _apply((c) => c.seekBarDirect = v),
                  ),
                  _switch(
                    '全屏上下滑动调整音量和亮度',
                    '左半屏调亮度、右半屏调音量；亮度为画面遮罩模拟'
                        '（不改系统亮度），亮度/音量独立记忆、沿用上次',
                    c.verticalVolumeBrightness,
                    (v) => _apply((c) => c.verticalVolumeBrightness = v),
                  ),
                  _switch('双指缩放画面', '捏合或张开两指缩放画面，松手保持',
                      c.pinchZoom, (v) => _apply((c) => c.pinchZoom = v)),
                  _switch('锁定时允许长按和双击操作', null,
                      c.lockedAllowGestures,
                      (v) => _apply((c) => c.lockedAllowGestures = v)),
                  ListTile(
                    title: const Text('自定义'),
                    subtitle: const Text('播放器按钮顺序与显隐'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => const _CustomButtonsPage()),
                      );
                      final fresh = await PlayerControls.load();
                      if (mounted) setState(() => _c = fresh);
                    },
                  ),
                ]),
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    '普通视频可左右滑动调整进度。启用上下滑动后，左半屏调亮度、右半屏调音量。'
                    '启用双指缩放后，捏合或张开两指缩放画面。',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
                _section('倍速与快进', [
                  _picker<double>(
                    '默认播放速度',
                    _speeds.contains(_defaultSpeed) ? _defaultSpeed : 1.0,
                    [for (final s in _speeds) (s, _speedLabel(s))],
                    (v) async {
                      setState(() => _defaultSpeed = v);
                      await Store.saveDefaultSpeed(v);
                    },
                  ),
                  _switch('长按快进', null, c.longPressFast,
                      (v) => _apply((c) => c.longPressFast = v)),
                  _picker<double>(
                    '默认长按倍速',
                    _longSpeeds.contains(c.longPressSpeed)
                        ? c.longPressSpeed
                        : 3.0,
                    [for (final s in _longSpeeds) (s, _speedLabel(s))],
                    (v) => _apply((c) => c.longPressSpeed = v),
                  ),
                  _switch('快进时左右滑动调整速度', null,
                      c.longPressSlideAdjust,
                      (v) => _apply((c) => c.longPressSlideAdjust = v)),
                  _switch('快进时向上滑动锁定', '上滑后松手保持倍速，点一下恢复',
                      c.longPressSwipeUpLock,
                      (v) => _apply((c) => c.longPressSwipeUpLock = v)),
                  _picker<String>(
                    '长按松手时恢复至',
                    c.longPressRestore,
                    const [
                      ('previous', '长按前速度'),
                      ('default', '默认播放速度'),
                      ('one', '1.0x'),
                    ],
                    (v) => _apply((c) => c.longPressRestore = v),
                  ),
                ]),
                _section('片段跳过', [
                  _picker<String>(
                    '跳过模式',
                    c.skipMode,
                    const [
                      ('auto', '自动跳（胶囊倒计时，可取消）'),
                      ('capsule', '胶囊提示（手动点跳）'),
                      ('off', '关闭'),
                    ],
                    (v) => _apply((c) => c.skipMode = v),
                  ),
                  _picker<int>(
                    '自动跳倒计时',
                    const [0, 2, 3, 5].contains(c.skipCountdownSec)
                        ? c.skipCountdownSec
                        : 3,
                    const [
                      (0, '立即跳'),
                      (2, '2秒'),
                      (3, '3秒'),
                      (5, '5秒'),
                    ],
                    (v) => _apply((c) => c.skipCountdownSec = v),
                  ),
                  const ListTile(
                    title: Text('片头/片尾来源'),
                    subtitle: Text('Emby/Jellyfin 章节与跳过片段自动识别；'
                        '播放页「跳过标记」可手动标记并按剧记忆，'
                        '也可设本剧片头/片尾秒数与自动跳开关。'
                        '全局片头/片尾秒数在设置页。'),
                  ),
                  ListTile(
                    title: const Text('重置播放亮度/音量'),
                    subtitle: Text(
                        '当前亮度 ${(c.playbackBrightness * 100).round()}% · '
                        '音量 ${(c.playbackVolume * 100).round()}%'),
                    trailing: const Icon(Icons.restart_alt),
                    onTap: () => _apply((c) {
                      c.playbackBrightness = 1.0;
                      c.playbackVolume = 1.0;
                    }),
                  ),
                ]),
                _section('旋转', [
                  _switch('跟随设备旋转', null, c.followRotation,
                      (v) => _apply((c) => c.followRotation = v)),
                  _switch('显示转屏按钮', null, c.showRotateButton,
                      (v) => _apply((c) => c.showRotateButton = v)),
                ]),
                _section('播放器按钮', [
                  ListTile(
                    title: const Text('播放器按钮'),
                    subtitle: const Text('自定义顺序与显隐'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => const _CustomButtonsPage()),
                      );
                      final fresh = await PlayerControls.load();
                      if (mounted) setState(() => _c = fresh);
                    },
                  ),
                  _switch(
                    'App 内画中画',
                    '切到桌面自动小窗播放，点关闭直接退出；关闭后不显示画中画按钮',
                    _pipEnabled,
                    (v) async {
                      setState(() => _pipEnabled = v);
                      await Store.savePipEnabled(v);
                    },
                  ),
                  _switch('下一集按钮', null, c.showNextButton,
                      (v) => _apply((c) => c.showNextButton = v)),
                  _switch('快进与快退按钮', null, c.showSeekButtons,
                      (v) => _apply((c) => c.showSeekButtons = v)),
                  _switch('截图按钮', '截当前画面保存到相册',
                      c.showScreenshotButton,
                      (v) => _apply((c) => c.showScreenshotButton = v)),
                  _picker<int>(
                    '快进时长',
                    _seekSecs.contains(c.forwardSec) ? c.forwardSec : 15,
                    [for (final s in _seekSecs) (s, '$s秒')],
                    (v) => _apply((c) => c.forwardSec = v),
                  ),
                  _picker<int>(
                    '快退时长',
                    _seekSecs.contains(c.backSec) ? c.backSec : 15,
                    [for (final s in _seekSecs) (s, '$s秒')],
                    (v) => _apply((c) => c.backSec = v),
                  ),
                ]),
                _section('手势操作', [
                  _picker<String>(
                    '双击中间触发',
                    c.doubleTapCenter,
                    const [
                      ('playPause', '播放 / 暂停'),
                      ('seek', '快退快进'),
                      ('speed', '倍速播放'),
                      ('none', '无动作'),
                    ],
                    (v) => _apply((c) => c.doubleTapCenter = v),
                  ),
                  _picker<String>(
                    '双击两侧触发',
                    c.doubleTapSides,
                    const [
                      ('seek', '快进 / 快退'),
                      ('playPause', '播放 / 暂停'),
                      ('speed', '倍速播放'),
                      ('none', '无动作'),
                    ],
                    (v) => _apply((c) => c.doubleTapSides = v),
                  ),
                ]),
              ],
            ),
    );
  }
}

/// 自定义播放器按钮：拖动排序 + 开关显隐。
class _CustomButtonsPage extends StatefulWidget {
  const _CustomButtonsPage();

  @override
  State<_CustomButtonsPage> createState() => _CustomButtonsPageState();
}

class _CustomButtonsPageState extends State<_CustomButtonsPage> {
  PlayerControls? _c;

  @override
  void initState() {
    super.initState();
    PlayerControls.load().then((c) {
      if (mounted) setState(() => _c = c);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      appBar: AppBar(title: const Text('自定义播放器按钮')),
      body: c == null
          ? const Center(child: CircularProgressIndicator())
          : ReorderableListView(
              padding: centeredPadding(context, bottom: 32),
              header: const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('长按拖动排序，开关控制是否显示在播放页底部栏。'
                    '下一集/快进快退/截图/转屏还受操控页对应开关控制。'),
              ),
              onReorder: (oldIndex, newIndex) {
                setState(() {
                  if (newIndex > oldIndex) newIndex--;
                  final key = c.buttonOrder.removeAt(oldIndex);
                  c.buttonOrder.insert(newIndex, key);
                });
                c.save();
              },
              children: [
                for (final key in c.buttonOrder)
                  Card(
                    key: ValueKey(key),
                    child: SwitchListTile(
                      secondary: const Icon(Icons.drag_handle),
                      title: Text(PlayerControls.buttonLabels[key] ?? key),
                      value: !c.hiddenButtons.contains(key),
                      onChanged: (v) {
                        setState(() {
                          if (v) {
                            c.hiddenButtons.remove(key);
                          } else {
                            c.hiddenButtons.add(key);
                          }
                        });
                        c.save();
                      },
                    ),
                  ),
              ],
            ),
    );
  }
}
