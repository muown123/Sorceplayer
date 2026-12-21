import 'package:flutter/material.dart';

import '../services/player_controls.dart';
import '../widgets/responsive.dart';

/// 界面偏好 + OSD 信息显示（参考截图分组卡片，改完即存）。
/// 与操控页共用 PlayerControls 一份 JSON，备份自动带上。
class _ControlsPageBase extends StatefulWidget {
  final String title;
  final List<Widget> Function(
      BuildContext context, PlayerControls c, void Function(void Function(PlayerControls)) apply)
      sections;
  const _ControlsPageBase({required this.title, required this.sections});

  @override
  State<_ControlsPageBase> createState() => _ControlsPageBaseState();
}

class _ControlsPageBaseState extends State<_ControlsPageBase> {
  PlayerControls? _c;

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

  @override
  Widget build(BuildContext context) {
    final c = _c;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: c == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: widget.sections(context, c, _apply),
            ),
    );
  }
}

Widget _section(BuildContext context, String title, List<Widget> children) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 24),
      Text(title,
          style: Theme.of(context)
              .textTheme
              .titleMedium
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
      const SizedBox(height: 8),
      Card(
        child: Column(
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const Divider(height: 1, indent: 16, endIndent: 16),
              children[i],
            ],
          ],
        ),
      ),
    ],
  );
}

Widget _switch(String title, String? subtitle, bool value,
    ValueChanged<bool> onChanged) {
  return SwitchListTile(
    title: Text(title),
    subtitle: subtitle == null ? null : Text(subtitle),
    value: value,
    onChanged: onChanged,
  );
}

Widget _picker<T>(String title, String? subtitle, T value,
    List<(T, String)> options, ValueChanged<T> onChanged) {
  return ListTile(
    title: Text(title),
    subtitle: subtitle == null ? null : Text(subtitle),
    trailing: DropdownButton<T>(
      value: options.any((o) => o.$1 == value) ? value : options.first.$1,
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

/// 界面偏好：控制栏 / 屏幕方向 / 提示信息。
class PlayerInterfacePage extends StatelessWidget {
  const PlayerInterfacePage({super.key});

  @override
  Widget build(BuildContext context) {
    return _ControlsPageBase(
      title: '界面偏好',
      sections: (context, c, apply) => [
        _section(context, '控制栏', [
          _picker<String>(
            '进度条时间模式',
            '进度条右侧显示总时长、剩余时间，或当前/总时长',
            c.progressTimeMode,
            const [
              ('total', '总时长'),
              ('remaining', '剩余时间'),
              ('currentTotal', '当前/总时长'),
            ],
            (v) => apply((c) => c.progressTimeMode = v),
          ),
          _picker<int>(
            '自动隐藏',
            '播放中无操作后隐藏控制栏；暂停时不隐藏',
            const [0, 3, 5, 8, 10, 15].contains(c.autoHideSec)
                ? c.autoHideSec
                : 8,
            const [
              (0, '不隐藏'),
              (3, '3 秒'),
              (5, '5 秒'),
              (8, '8 秒'),
              (10, '10 秒'),
              (15, '15 秒'),
            ],
            (v) => apply((c) => c.autoHideSec = v),
          ),
        ]),
        _section(context, '屏幕方向', [
          _switch(
            '观看视频时自动横屏',
            '总开关：关闭后进入播放器不改变方向（仍受操控页「跟随设备旋转」控制）',
            c.autoLandscape,
            (v) => apply((c) => c.autoLandscape = v),
          ),
          _picker<String>(
            '进入播放器屏幕方向',
            c.autoLandscape ? null : '自动横屏已关闭，此项暂不生效',
            c.enterOrientation,
            const [
              ('forceLandscape', '强制横屏'),
              ('videoAspect', '按视频方向'),
              ('followDevice', '跟随设备'),
              ('portrait', '保持竖屏'),
            ],
            (v) => apply((c) => c.enterOrientation = v),
          ),
          _picker<String>(
            '切换视频后屏幕方向',
            '切集/切线路后是否重新调整方向',
            c.switchOrientation,
            const [
              ('unchanged', '无变化'),
              ('forceLandscape', '强制横屏'),
              ('videoAspect', '按视频方向'),
              ('followDevice', '跟随设备'),
              ('portrait', '保持竖屏'),
            ],
            (v) => apply((c) => c.switchOrientation = v),
          ),
          _picker<String>(
            '设备横屏方向',
            '全屏强制横屏时手机摄像头（刘海/灵动岛）在哪一侧；选定一边后不会翻到另一边',
            c.landscapeSide,
            const [
              ('cameraLeft', '摄像头在左边'),
              ('cameraRight', '摄像头在右边'),
              ('both', '两边都可以'),
            ],
            (v) => apply((c) => c.landscapeSide = v),
          ),
        ]),
        _section(context, '提示信息', [
          _switch('即将跳过片头/片尾', '关闭后不显示跳过胶囊（自动跳仍按操控页模式执行）',
              c.promptSkip, (v) => apply((c) => c.promptSkip = v)),
          _switch('快进快退提示', '双击/按钮快进快退、长按倍速时的中央提示',
              c.promptSeek, (v) => apply((c) => c.promptSeek = v)),
          _switch('网盘限速提示', '缓冲过久时提示可能被限速或网络较慢',
              c.promptNetLimit, (v) => apply((c) => c.promptNetLimit = v)),
        ]),
      ],
    );
  }
}

/// OSD 信息显示：点击显示控制栏时在顶栏显示；常驻需另开开关。
class PlayerOsdPage extends StatelessWidget {
  const PlayerOsdPage({super.key});

  @override
  Widget build(BuildContext context) {
    return _ControlsPageBase(
      title: 'OSD信息显示',
      sections: (context, c, apply) => [
        _section(context, 'OSD', [
          _switch('显示左上角信息',
              '默认关：全屏点击显示控制栏时，左上角也不显示时间/帧率/倍速/网速，'
              '右上角不显示电量。打开后才按下面各项显示',
              c.osdEnabled, (v) => apply((c) => c.osdEnabled = v)),
          _switch('控制栏隐藏时常驻显示',
              '默认关。打开「显示左上角信息」后，再打开此项，'
              '控制栏隐藏（未点击）时左上角也常驻显示；关着则只在点击显示控制栏时出现',
              c.osdPersistent, (v) => apply((c) {
                c.osdPersistent = v;
                if (v) c.osdEnabled = true;
              })),
          _switch('系统时间', '顶栏左上角显示当前时间', c.osdTime,
              (v) => apply((c) {
                c.osdTime = v;
                if (v) c.osdEnabled = true;
              })),
          _switch('实时帧率', '显示源帧率（如 25FPS）；播放内核不提供渲染帧率，拿不到时显示 --',
              c.osdFps, (v) => apply((c) {
                c.osdFps = v;
                if (v) c.osdEnabled = true;
              })),
          _switch('设备网速', '走本地代理时实测，直连时按缓冲估算并标注',
              c.osdNetSpeed, (v) => apply((c) {
                c.osdNetSpeed = v;
                if (v) c.osdEnabled = true;
              })),
          _switch('播放速度', '如 1.25x，顶栏左上角显示', c.osdPlaySpeed,
              (v) => apply((c) {
                c.osdPlaySpeed = v;
                if (v) c.osdEnabled = true;
              })),
          _switch('播放时间', '当前进度/总时长', c.osdPlayTime,
              (v) => apply((c) {
                c.osdPlayTime = v;
                if (v) c.osdEnabled = true;
              })),
          const SwitchListTile(
            title: Text('CPU 占用'),
            subtitle: Text('当前播放内核/平台不提供 CPU 占用数据，暂不支持显示'),
            value: false,
            onChanged: null,
          ),
          _switch('设备电量', '顶栏右上角显示电量百分比', c.osdBattery,
              (v) => apply((c) {
                c.osdBattery = v;
                if (v) c.osdEnabled = true;
              })),
        ]),
        _section(context, '媒体徽标', [
          _switch('显示媒体徽标', '控制栏右下角的分辨率/编码等徽标总开关',
              c.badgeEnabled, (v) => apply((c) => c.badgeEnabled = v)),
          _switch('分辨率', '如 1080 FullHD / 2160 4K UHD', c.badgeResolution,
              (v) => apply((c) => c.badgeResolution = v)),
          _switch('视频编码', '如 AVC / HEVC / AV1', c.badgeVideoCodec,
              (v) => apply((c) => c.badgeVideoCodec = v)),
          _switch('音频编码', '如 AAC / EAC3 / DTS', c.badgeAudioCodec,
              (v) => apply((c) => c.badgeAudioCodec = v)),
          _switch('声道', '如 2.0 / 5.1 / 7.1', c.badgeChannels,
              (v) => apply((c) => c.badgeChannels = v)),
          _switch('动态范围', '杜比视界 / HDR10 / HLG，有才显示', c.badgeHdr,
              (v) => apply((c) => c.badgeHdr = v)),
          _switch('帧率', '如 30 FPS，源清单/探测给出才显示', c.badgeFps,
              (v) => apply((c) => c.badgeFps = v)),
          _switch('码率', '如 3.0 Mb/s，源清单/探测给出才显示', c.badgeBitrate,
              (v) => apply((c) => c.badgeBitrate = v)),
          _switch('音频采样率', '如 48 kHz，探测给出才显示', c.badgeSampleRate,
              (v) => apply((c) => c.badgeSampleRate = v)),
        ]),
        _section(context, '高级设置', [
          _switch('文字背景', 'OSD 文字后加半透明底', c.osdTextBackground,
              (v) => apply((c) => c.osdTextBackground = v)),
          _picker<String>(
            '文字大小',
            null,
            c.osdTextSize,
            const [
              ('small', '小'),
              ('standard', '标准'),
              ('large', '大'),
            ],
            (v) => apply((c) => c.osdTextSize = v),
          ),
          _switch('仅横屏显示', '竖屏时不显示 OSD', c.osdOnlyLandscape,
              (v) => apply((c) => c.osdOnlyLandscape = v)),
        ]),
        const Padding(
          padding: EdgeInsets.only(top: 12),
          child: Text(
            '默认不显示：点击显示控制栏时左上角也没有这些信息。'
            '在设置里打开「显示左上角信息」后，时间/帧率/倍速/播放时间/网速'
            '在顶栏左侧、电量在右侧，各受上面开关控制；'
            '再打开「控制栏隐藏时常驻显示」，未点击时也常驻。',
            style: TextStyle(fontSize: 12),
          ),
        ),
      ],
    );
  }
}
