import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 播放器操控设置（操控页全部开关/数值，持久化到本机）。
/// 默认值按参考截图：长按 3.0x、快进/快退 15 秒、双击中间播放暂停、
/// 双击两侧快进快退、快进快退按钮默认关、其余手势默认开。
class PlayerControls {
  bool seekBarDirect; // 拖动进度条时直接定位（关=松手才跳）
  bool verticalVolumeBrightness; // 全屏上下滑动：左亮度右音量
  bool pinchZoom; // 双指缩放画面
  bool lockedAllowGestures; // 锁定时允许长按和双击
  bool longPressFast; // 长按快进
  double longPressSpeed; // 默认长按倍速
  bool longPressSlideAdjust; // 快进时左右滑动调整速度
  bool longPressSwipeUpLock; // 快进时向上滑动锁定（松手保持倍速）
  String longPressRestore; // previous=长按前速度 / default=默认倍速 / one=1.0x
  bool followRotation; // 跟随设备旋转
  bool showRotateButton; // 显示转屏按钮
  bool showNextButton;
  bool showSeekButtons; // 快进与快退按钮
  bool showScreenshotButton;
  int forwardSec;
  int backSec;
  String doubleTapCenter; // playPause / none
  String doubleTapSides; // seek / playPause / none

  /// 独立播放亮度/音量（沿用上次，不改系统亮度：亮度为画面遮罩模拟，
  /// 零新依赖；音量为播放器音量）。亮度 0.2~1.0，音量 0~1.0。
  double playbackBrightness;
  double playbackVolume;

  /// 片段跳过模式：auto=胶囊倒计时后自动跳（可取消，取消后保留手动按钮）
  /// / capsule=只出胶囊手动跳 / off=不出胶囊不自动跳。
  String skipMode;
  int skipCountdownSec; // 自动跳倒计时秒数，0=立即跳

  // ---- 界面偏好 ----
  bool autoLandscape; // 观看视频时自动横屏（总开关）
  String enterOrientation; // forceLandscape/videoAspect/followDevice/portrait
  String switchOrientation; // unchanged/forceLandscape/videoAspect/followDevice/portrait
  String landscapeSide; // cameraLeft/cameraRight/both
  String progressTimeMode; // total/remaining/currentTotal
  int autoHideSec; // 控制栏自动隐藏秒数，0=不隐藏
  bool promptTitle; // 开始播放提示标题
  bool promptSkip; // 即将跳过片头/片尾提示
  bool promptSeek; // 快进快退提示
  bool promptNetLimit; // 网盘/网络限速提示（缓冲过久）

  // ---- OSD 信息显示（控制栏隐藏时常驻小字）----
  bool osdTime;
  bool osdFps; // 源帧率（内核不提供渲染帧率）
  bool osdNetSpeed;
  bool osdPlaySpeed;
  bool osdPlayTime;
  bool osdBattery;
  bool osdTextBackground;
  String osdTextSize; // small/standard/large
  bool osdOnlyLandscape;

  /// 自定义播放器按钮：顺序即显示顺序，hidden 里的不显示。
  /// 可选键：next/seekBack/seekForward/screenshot/cast/pip/fullscreen/episodes/skipMark
  List<String> buttonOrder;
  List<String> hiddenButtons;

  PlayerControls({
    this.seekBarDirect = false,
    this.verticalVolumeBrightness = true,
    this.pinchZoom = true,
    this.lockedAllowGestures = true,
    this.longPressFast = true,
    this.longPressSpeed = 3.0,
    this.longPressSlideAdjust = true,
    this.longPressSwipeUpLock = true,
    this.longPressRestore = 'previous',
    this.followRotation = true,
    this.showRotateButton = true,
    this.showNextButton = true,
    this.showSeekButtons = false,
    this.showScreenshotButton = true,
    this.forwardSec = 15,
    this.backSec = 15,
    this.doubleTapCenter = 'playPause',
    this.doubleTapSides = 'seek',
    this.playbackBrightness = 1.0,
    this.playbackVolume = 1.0,
    this.skipMode = 'auto',
    this.skipCountdownSec = 3,
    this.autoLandscape = true,
    this.enterOrientation = 'forceLandscape',
    this.switchOrientation = 'unchanged',
    this.landscapeSide = 'both',
    this.progressTimeMode = 'total',
    this.autoHideSec = 8,
    this.promptTitle = true,
    this.promptSkip = true,
    this.promptSeek = true,
    this.promptNetLimit = true,
    this.osdTime = true,
    this.osdFps = false,
    this.osdNetSpeed = true,
    this.osdPlaySpeed = false,
    this.osdPlayTime = false,
    this.osdBattery = true,
    this.osdTextBackground = true,
    this.osdTextSize = 'standard',
    this.osdOnlyLandscape = false,
    List<String>? buttonOrder,
    List<String>? hiddenButtons,
  })  : buttonOrder = buttonOrder ?? List.of(defaultButtonOrder),
        hiddenButtons = hiddenButtons ?? [];

  static const defaultButtonOrder = [
    'next',
    'seekBack',
    'seekForward',
    'screenshot',
    'episodes',
    'skipMark',
    'cast',
    'pip',
    'fullscreen',
  ];

  static const buttonLabels = {
    'next': '下一集',
    'seekBack': '快退',
    'seekForward': '快进',
    'screenshot': '截图',
    'episodes': '选集',
    'skipMark': '跳过标记',
    'cast': '投屏',
    'pip': '画中画',
    'fullscreen': '转屏/全屏',
  };

  bool buttonVisible(String key) {
    if (hiddenButtons.contains(key)) return false;
    switch (key) {
      case 'next':
        return showNextButton;
      case 'seekBack':
      case 'seekForward':
        return showSeekButtons;
      case 'screenshot':
        return showScreenshotButton;
      case 'fullscreen':
        return showRotateButton;
      default:
        return true;
    }
  }

  static const _key = 'player_controls_v1';

  Map<String, dynamic> toJson() => {
        'seekBarDirect': seekBarDirect,
        'verticalVolumeBrightness': verticalVolumeBrightness,
        'pinchZoom': pinchZoom,
        'lockedAllowGestures': lockedAllowGestures,
        'longPressFast': longPressFast,
        'longPressSpeed': longPressSpeed,
        'longPressSlideAdjust': longPressSlideAdjust,
        'longPressSwipeUpLock': longPressSwipeUpLock,
        'longPressRestore': longPressRestore,
        'followRotation': followRotation,
        'showRotateButton': showRotateButton,
        'showNextButton': showNextButton,
        'showSeekButtons': showSeekButtons,
        'showScreenshotButton': showScreenshotButton,
        'forwardSec': forwardSec,
        'backSec': backSec,
        'doubleTapCenter': doubleTapCenter,
        'doubleTapSides': doubleTapSides,
        'playbackBrightness': playbackBrightness,
        'playbackVolume': playbackVolume,
        'skipMode': skipMode,
        'skipCountdownSec': skipCountdownSec,
        'autoLandscape': autoLandscape,
        'enterOrientation': enterOrientation,
        'switchOrientation': switchOrientation,
        'landscapeSide': landscapeSide,
        'progressTimeMode': progressTimeMode,
        'autoHideSec': autoHideSec,
        'promptTitle': promptTitle,
        'promptSkip': promptSkip,
        'promptSeek': promptSeek,
        'promptNetLimit': promptNetLimit,
        'osdTime': osdTime,
        'osdFps': osdFps,
        'osdNetSpeed': osdNetSpeed,
        'osdPlaySpeed': osdPlaySpeed,
        'osdPlayTime': osdPlayTime,
        'osdBattery': osdBattery,
        'osdTextBackground': osdTextBackground,
        'osdTextSize': osdTextSize,
        'osdOnlyLandscape': osdOnlyLandscape,
        'buttonOrder': buttonOrder,
        'hiddenButtons': hiddenButtons,
      };

  factory PlayerControls.fromJson(Map<String, dynamic> j) {
    final c = PlayerControls();
    bool b(String k, bool d) => j[k] is bool ? j[k] as bool : d;
    c.seekBarDirect = b('seekBarDirect', c.seekBarDirect);
    c.verticalVolumeBrightness =
        b('verticalVolumeBrightness', c.verticalVolumeBrightness);
    c.pinchZoom = b('pinchZoom', c.pinchZoom);
    c.lockedAllowGestures = b('lockedAllowGestures', c.lockedAllowGestures);
    c.longPressFast = b('longPressFast', c.longPressFast);
    c.longPressSpeed =
        (j['longPressSpeed'] as num?)?.toDouble() ?? c.longPressSpeed;
    c.longPressSlideAdjust =
        b('longPressSlideAdjust', c.longPressSlideAdjust);
    c.longPressSwipeUpLock =
        b('longPressSwipeUpLock', c.longPressSwipeUpLock);
    c.longPressRestore = '${j['longPressRestore'] ?? c.longPressRestore}';
    c.followRotation = b('followRotation', c.followRotation);
    c.showRotateButton = b('showRotateButton', c.showRotateButton);
    c.showNextButton = b('showNextButton', c.showNextButton);
    c.showSeekButtons = b('showSeekButtons', c.showSeekButtons);
    c.showScreenshotButton =
        b('showScreenshotButton', c.showScreenshotButton);
    c.forwardSec = (j['forwardSec'] as num?)?.toInt() ?? c.forwardSec;
    c.backSec = (j['backSec'] as num?)?.toInt() ?? c.backSec;
    c.doubleTapCenter = '${j['doubleTapCenter'] ?? c.doubleTapCenter}';
    c.doubleTapSides = '${j['doubleTapSides'] ?? c.doubleTapSides}';
    c.playbackBrightness =
        ((j['playbackBrightness'] as num?)?.toDouble() ?? 1.0)
            .clamp(0.2, 1.0);
    c.playbackVolume =
        ((j['playbackVolume'] as num?)?.toDouble() ?? 1.0).clamp(0.0, 1.0);
    final mode = '${j['skipMode'] ?? 'auto'}';
    c.skipMode = const ['auto', 'capsule', 'off'].contains(mode)
        ? mode
        : 'auto';
    c.skipCountdownSec =
        ((j['skipCountdownSec'] as num?)?.toInt() ?? 3).clamp(0, 10);
    c.autoLandscape = b('autoLandscape', c.autoLandscape);
    String pick(String k, String d, List<String> allowed) {
      final v = '${j[k] ?? d}';
      return allowed.contains(v) ? v : d;
    }

    c.enterOrientation = pick('enterOrientation', c.enterOrientation,
        const ['forceLandscape', 'videoAspect', 'followDevice', 'portrait']);
    c.switchOrientation = pick('switchOrientation', c.switchOrientation,
        const ['unchanged', 'forceLandscape', 'videoAspect', 'followDevice', 'portrait']);
    c.landscapeSide = pick('landscapeSide', c.landscapeSide,
        const ['cameraLeft', 'cameraRight', 'both']);
    c.progressTimeMode = pick('progressTimeMode', c.progressTimeMode,
        const ['total', 'remaining', 'currentTotal']);
    c.autoHideSec = ((j['autoHideSec'] as num?)?.toInt() ?? 8).clamp(0, 60);
    c.promptTitle = b('promptTitle', c.promptTitle);
    c.promptSkip = b('promptSkip', c.promptSkip);
    c.promptSeek = b('promptSeek', c.promptSeek);
    c.promptNetLimit = b('promptNetLimit', c.promptNetLimit);
    c.osdTime = b('osdTime', c.osdTime);
    c.osdFps = b('osdFps', c.osdFps);
    c.osdNetSpeed = b('osdNetSpeed', c.osdNetSpeed);
    c.osdPlaySpeed = b('osdPlaySpeed', c.osdPlaySpeed);
    c.osdPlayTime = b('osdPlayTime', c.osdPlayTime);
    c.osdBattery = b('osdBattery', c.osdBattery);
    c.osdTextBackground = b('osdTextBackground', c.osdTextBackground);
    c.osdTextSize = pick('osdTextSize', c.osdTextSize,
        const ['small', 'standard', 'large']);
    c.osdOnlyLandscape = b('osdOnlyLandscape', c.osdOnlyLandscape);
    final order = (j['buttonOrder'] as List?)?.map((e) => '$e').toList();
    if (order != null && order.isNotEmpty) {
      // 新版本新增的按钮补到末尾，老顺序保留
      c.buttonOrder = [
        ...order.where(defaultButtonOrder.contains),
        ...defaultButtonOrder.where((k) => !order.contains(k)),
      ];
    }
    c.hiddenButtons =
        (j['hiddenButtons'] as List?)?.map((e) => '$e').toList() ?? [];
    return c;
  }

  static Future<PlayerControls> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return PlayerControls();
    try {
      return PlayerControls.fromJson(
          (jsonDecode(raw) as Map).cast<String, dynamic>());
    } catch (_) {
      return PlayerControls();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(toJson()));
  }
}
