import 'package:flutter/material.dart';

import '../services/player_controls.dart';
import '../widgets/responsive.dart';

/// 播放手势设置页（按参考截图）：倍速速度、单击/双击动作、震动反馈、
/// 双指缩放/移动/重置、水平/垂直滑动、长按播放暂停键退出。
/// 全部写入 PlayerControls 持久化，播放页打开时读取真实生效。
class PlayerGesturesPage extends StatefulWidget {
  const PlayerGesturesPage({super.key});

  @override
  State<PlayerGesturesPage> createState() => _PlayerGesturesPageState();
}

class _PlayerGesturesPageState extends State<PlayerGesturesPage> {
  PlayerControls? _c;

  static const _speeds = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0, 4.0, 6.0, 8.0];

  @override
  void initState() {
    super.initState();
    PlayerControls.load().then((c) {
      if (mounted) setState(() => _c = c);
    });
  }

  void _apply(void Function(PlayerControls c) change) {
    final c = _c;
    if (c == null) return;
    setState(() => change(c));
    c.save();
  }

  String _speedLabel(double s) => '${s.toStringAsFixed(2)} X';

  Widget _switch(String title, bool value, ValueChanged<bool> onChanged) {
    return SwitchListTile(
      title: Text(title),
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

  Widget _section(String? title, List<Widget> children,
      {String? footer}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 24),
        if (title != null) ...[
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
        ],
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
        if (footer != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(footer, style: const TextStyle(fontSize: 12)),
          ),
      ],
    );
  }

  double _nearestSpeed(double s) =>
      _speeds.reduce((a, b) => (a - s).abs() <= (b - s).abs() ? a : b);

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      appBar: AppBar(title: const Text('播放手势')),
      body: c == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                _section('倍速播放速度设置', [
                  _picker<double>(
                    '长按/双击 左边屏幕倍速',
                    _nearestSpeed(c.gestureLeftSpeed),
                    [for (final s in _speeds) (s, _speedLabel(s))],
                    (v) => _apply((c) => c.gestureLeftSpeed = v),
                  ),
                  _picker<double>(
                    '长按/双击 右边屏幕倍速',
                    _nearestSpeed(c.gestureRightSpeed),
                    [for (final s in _speeds) (s, _speedLabel(s))],
                    (v) => _apply((c) => c.gestureRightSpeed = v),
                  ),
                ], footer: '对长按屏幕倍速和双击手势[倍速播放]生效'),
                _section('单击手势', [
                  _picker<String>(
                    '单击屏幕中间',
                    c.singleTapCenter,
                    const [
                      ('toggleControls', '显示/隐藏控制栏'),
                      ('playPause', '播放/暂停'),
                      ('none', '无动作'),
                    ],
                    (v) => _apply((c) => c.singleTapCenter = v),
                  ),
                  _picker<String>(
                    '单击屏幕两边',
                    c.singleTapSides,
                    const [
                      ('toggleControls', '显示/隐藏控制栏'),
                      ('playPause', '播放/暂停'),
                      ('none', '无动作'),
                    ],
                    (v) => _apply((c) => c.singleTapSides = v),
                  ),
                ]),
                _section('双击手势', [
                  _picker<String>(
                    '双击屏幕中间',
                    c.doubleTapCenter,
                    const [
                      ('playPause', '播放/暂停'),
                      ('seek', '快退快进'),
                      ('speed', '倍速播放'),
                      ('none', '无动作'),
                    ],
                    (v) => _apply((c) => c.doubleTapCenter = v),
                  ),
                  _picker<String>(
                    '双击屏幕两边',
                    c.doubleTapSides,
                    const [
                      ('seek', '快退快进'),
                      ('playPause', '播放/暂停'),
                      ('speed', '倍速播放'),
                      ('none', '无动作'),
                    ],
                    (v) => _apply((c) => c.doubleTapSides = v),
                  ),
                ]),
                _section('震动反馈', [
                  _switch('双击屏幕', c.hapticDoubleTap,
                      (v) => _apply((c) => c.hapticDoubleTap = v)),
                  _switch('长按屏幕', c.hapticLongPress,
                      (v) => _apply((c) => c.hapticLongPress = v)),
                  _switch('滑动调节进度', c.hapticSlideSeek,
                      (v) => _apply((c) => c.hapticSlideSeek = v)),
                  _switch('拖动进度条', c.hapticSeekBarDrag,
                      (v) => _apply((c) => c.hapticSeekBarDrag = v)),
                ]),
                _section(null, [
                  _switch('双指缩放画面', c.pinchZoom,
                      (v) => _apply((c) => c.pinchZoom = v)),
                  _switch('记住缩放大小', c.rememberZoom, (v) {
                    _apply((c) {
                      c.rememberZoom = v;
                      if (!v) {
                        c.savedZoomScale = 1.0;
                        c.savedZoomDx = 0;
                        c.savedZoomDy = 0;
                      }
                    });
                  }),
                  _switch('双指移动画面', c.pinchMove,
                      (v) => _apply((c) => c.pinchMove = v)),
                  _switch('双指单击重置画面', c.twoFingerTapReset,
                      (v) => _apply((c) => c.twoFingerTapReset = v)),
                ]),
                _section(null, [
                  _switch('水平滑动调节进度', c.horizontalSeek,
                      (v) => _apply((c) => c.horizontalSeek = v)),
                ]),
                _section(null, [
                  _switch('左边垂直滑动调节亮度', c.verticalLeftBrightness,
                      (v) => _apply((c) {
                            c.verticalLeftBrightness = v;
                            c.verticalVolumeBrightness =
                                c.verticalLeftBrightness ||
                                    c.verticalRightVolume;
                          })),
                  _switch('右边垂直滑动调节音量', c.verticalRightVolume,
                      (v) => _apply((c) {
                            c.verticalRightVolume = v;
                            c.verticalVolumeBrightness =
                                c.verticalLeftBrightness ||
                                    c.verticalRightVolume;
                          })),
                  _switch('中间垂直滑动切换媒体', c.verticalCenterSwitchMedia,
                      (v) => _apply(
                          (c) => c.verticalCenterSwitchMedia = v)),
                ], footer: '中间垂直滑动：上滑下一集、下滑上一集（横屏时生效）'),
                _section(null, [
                  _switch('长按播放暂停键退出播放器', c.longPressPlayPauseExit,
                      (v) => _apply((c) => c.longPressPlayPauseExit = v)),
                ]),
              ],
            ),
    );
  }
}
