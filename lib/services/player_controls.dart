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
  String doubleTapCenter; // playPause / seek / speed / none
  String doubleTapSides; // seek / playPause / speed / none

  // ---- 播放手势页（截图）----
  double gestureLeftSpeed; // 长按/双击左边屏幕倍速
  double gestureRightSpeed; // 长按/双击右边屏幕倍速
  String singleTapCenter; // toggleControls / playPause / none
  String singleTapSides;
  bool hapticDoubleTap;
  bool hapticLongPress;
  bool hapticSlideSeek;
  bool hapticSeekBarDrag;
  bool rememberZoom; // 记住缩放大小（及偏移）
  bool pinchMove; // 双指移动画面
  bool twoFingerTapReset; // 双指单击重置画面
  bool horizontalSeek; // 水平滑动调节进度
  bool verticalLeftBrightness;
  bool verticalRightVolume;
  bool verticalCenterSwitchMedia; // 中间垂直滑动切换媒体（上/下集）
  bool longPressPlayPauseExit; // 长按播放暂停键退出播放器
  double savedZoomScale;
  double savedZoomDx;
  double savedZoomDy;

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
  bool osdEnabled; // 左上角信息总开关，默认关：点击显示控件也不显示，设置里打开才显示
  bool osdTime;
  bool osdFps; // 源帧率（内核不提供渲染帧率）
  bool osdNetSpeed;
  bool osdPlaySpeed;
  bool osdPlayTime;
  bool osdBattery;
  bool osdTextBackground;
  String osdTextSize; // small/standard/large
  bool osdOnlyLandscape;
  bool osdPersistent; // 控制栏隐藏时左上角常驻（默认关，点击显示控件时才显）

  // ---- 播放设置面板（仿参考播放器，全部真接线）----
  String videoFit; // contain 适应/cover 填满/stretch 拉伸
  String videoAspectMode; // original/16:9/4:3
  bool smartFrame; // MPV interpolation 补帧（其他内核不生效）
  bool showVideoInfo; // 精简信息+徽标总显隐
  double subtitleScale;
  double subtitleOpacity;
  String subtitlePosition; // bottom/lower/top
  bool subtitleTranslate; // 在线翻译（免语言包，批量预取缓存）
  String subtitleTargetLang;
  bool subtitleBilingual;

  // ---- 媒体徽标（控制栏右下：1080 FullHD/AVC/AAC/2.0…）----
  bool badgeEnabled; // 总开关
  bool badgeResolution;
  bool badgeVideoCodec;
  bool badgeAudioCodec;
  bool badgeChannels;
  bool badgeHdr; // 杜比视界/HDR10/HLG
  bool badgeFps;
  bool badgeBitrate;
  bool badgeSampleRate;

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
    this.gestureLeftSpeed = 0.5,
    this.gestureRightSpeed = 3.0,
    this.singleTapCenter = 'toggleControls',
    this.singleTapSides = 'toggleControls',
    this.hapticDoubleTap = true,
    this.hapticLongPress = true,
    this.hapticSlideSeek = true,
    this.hapticSeekBarDrag = true,
    this.rememberZoom = false,
    this.pinchMove = false,
    this.twoFingerTapReset = true,
    this.horizontalSeek = true,
    this.verticalLeftBrightness = true,
    this.verticalRightVolume = true,
    this.verticalCenterSwitchMedia = false,
    this.longPressPlayPauseExit = false,
    this.savedZoomScale = 1.0,
    this.savedZoomDx = 0,
    this.savedZoomDy = 0,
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
    this.osdEnabled = false,
    this.osdTime = true,
    this.osdFps = false,
    this.osdNetSpeed = true,
    this.osdPlaySpeed = false,
    this.osdPlayTime = false,
    this.osdBattery = true,
    this.osdTextBackground = true,
    this.osdTextSize = 'standard',
    this.osdOnlyLandscape = false,
    this.osdPersistent = false,
    this.videoFit = 'contain',
    this.videoAspectMode = 'original',
    this.smartFrame = false,
    this.showVideoInfo = true,
    this.subtitleScale = 1.0,
    this.subtitleOpacity = 1.0,
    this.subtitlePosition = 'bottom',
    this.subtitleTranslate = false,
    this.subtitleTargetLang = 'zh-CN',
    this.subtitleBilingual = true,
    this.badgeEnabled = true,
    this.badgeResolution = true,
    this.badgeVideoCodec = true,
    this.badgeAudioCodec = true,
    this.badgeChannels = true,
    this.badgeHdr = true,
    this.badgeFps = true,
    this.badgeBitrate = true,
    this.badgeSampleRate = true,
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
        'gestureLeftSpeed': gestureLeftSpeed,
        'gestureRightSpeed': gestureRightSpeed,
        'singleTapCenter': singleTapCenter,
        'singleTapSides': singleTapSides,
        'hapticDoubleTap': hapticDoubleTap,
        'hapticLongPress': hapticLongPress,
        'hapticSlideSeek': hapticSlideSeek,
        'hapticSeekBarDrag': hapticSeekBarDrag,
        'rememberZoom': rememberZoom,
        'pinchMove': pinchMove,
        'twoFingerTapReset': twoFingerTapReset,
        'horizontalSeek': horizontalSeek,
        'verticalLeftBrightness': verticalLeftBrightness,
        'verticalRightVolume': verticalRightVolume,
        'verticalCenterSwitchMedia': verticalCenterSwitchMedia,
        'longPressPlayPauseExit': longPressPlayPauseExit,
        'savedZoomScale': savedZoomScale,
        'savedZoomDx': savedZoomDx,
        'savedZoomDy': savedZoomDy,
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
        'osdEnabled': osdEnabled,
        'osdTime': osdTime,
        'osdFps': osdFps,
        'osdNetSpeed': osdNetSpeed,
        'osdPlaySpeed': osdPlaySpeed,
        'osdPlayTime': osdPlayTime,
        'osdBattery': osdBattery,
        'osdTextBackground': osdTextBackground,
        'osdTextSize': osdTextSize,
        'osdOnlyLandscape': osdOnlyLandscape,
        'osdPersistent': osdPersistent,
        'videoFit': videoFit,
        'videoAspectMode': videoAspectMode,
        'smartFrame': smartFrame,
        'showVideoInfo': showVideoInfo,
        'subtitleScale': subtitleScale,
        'subtitleOpacity': subtitleOpacity,
        'subtitlePosition': subtitlePosition,
        'subtitleTranslate': subtitleTranslate,
        'subtitleTargetLang': subtitleTargetLang,
        'subtitleBilingual': subtitleBilingual,
        'badgeEnabled': badgeEnabled,
        'badgeResolution': badgeResolution,
        'badgeVideoCodec': badgeVideoCodec,
        'badgeAudioCodec': badgeAudioCodec,
        'badgeChannels': badgeChannels,
        'badgeHdr': badgeHdr,
        'badgeFps': badgeFps,
        'badgeBitrate': badgeBitrate,
        'badgeSampleRate': badgeSampleRate,
        'badgeAllV2': true,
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
    if (!const ['seek', 'playPause', 'speed', 'none']
        .contains(c.doubleTapSides)) {
      c.doubleTapSides = 'seek';
    }
    if (!const ['playPause', 'seek', 'speed', 'none']
        .contains(c.doubleTapCenter)) {
      c.doubleTapCenter = 'playPause';
    }
    c.gestureLeftSpeed =
        ((j['gestureLeftSpeed'] as num?)?.toDouble() ?? 0.5).clamp(0.25, 8.0);
    c.gestureRightSpeed =
        ((j['gestureRightSpeed'] as num?)?.toDouble() ?? 3.0).clamp(0.25, 8.0);
    c.singleTapCenter = '${j['singleTapCenter'] ?? c.singleTapCenter}';
    if (!const ['toggleControls', 'playPause', 'none']
        .contains(c.singleTapCenter)) {
      c.singleTapCenter = 'toggleControls';
    }
    c.singleTapSides = '${j['singleTapSides'] ?? c.singleTapSides}';
    if (!const ['toggleControls', 'playPause', 'none']
        .contains(c.singleTapSides)) {
      c.singleTapSides = 'toggleControls';
    }
    c.hapticDoubleTap = b('hapticDoubleTap', c.hapticDoubleTap);
    c.hapticLongPress = b('hapticLongPress', c.hapticLongPress);
    c.hapticSlideSeek = b('hapticSlideSeek', c.hapticSlideSeek);
    c.hapticSeekBarDrag = b('hapticSeekBarDrag', c.hapticSeekBarDrag);
    c.rememberZoom = b('rememberZoom', c.rememberZoom);
    c.pinchMove = b('pinchMove', c.pinchMove);
    c.twoFingerTapReset = b('twoFingerTapReset', c.twoFingerTapReset);
    c.horizontalSeek = b('horizontalSeek', c.horizontalSeek);
    // 旧版只有 verticalVolumeBrightness 总开关：关过则左右都关
    c.verticalLeftBrightness =
        b('verticalLeftBrightness', c.verticalVolumeBrightness);
    c.verticalRightVolume =
        b('verticalRightVolume', c.verticalVolumeBrightness);
    c.verticalCenterSwitchMedia =
        b('verticalCenterSwitchMedia', c.verticalCenterSwitchMedia);
    c.longPressPlayPauseExit =
        b('longPressPlayPauseExit', c.longPressPlayPauseExit);
    c.savedZoomScale =
        ((j['savedZoomScale'] as num?)?.toDouble() ?? 1.0).clamp(0.5, 4.0);
    c.savedZoomDx = (j['savedZoomDx'] as num?)?.toDouble() ?? 0;
    c.savedZoomDy = (j['savedZoomDy'] as num?)?.toDouble() ?? 0;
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
    c.osdEnabled = b('osdEnabled', c.osdEnabled);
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
    c.osdPersistent = b('osdPersistent', c.osdPersistent);
    c.videoFit = pick('videoFit', c.videoFit,
        const ['contain', 'cover', 'stretch']);
    c.videoAspectMode = pick('videoAspectMode', c.videoAspectMode,
        const ['original', '16:9', '4:3']);
    c.smartFrame = b('smartFrame', c.smartFrame);
    c.showVideoInfo = b('showVideoInfo', c.showVideoInfo);
    c.subtitleScale =
        ((j['subtitleScale'] as num?)?.toDouble() ?? 1.0).clamp(0.6, 2.0);
    c.subtitleOpacity =
        ((j['subtitleOpacity'] as num?)?.toDouble() ?? 1.0).clamp(0.3, 1.0);
    c.subtitlePosition = pick('subtitlePosition', c.subtitlePosition,
        const ['bottom', 'lower', 'top']);
    c.subtitleTranslate = b('subtitleTranslate', c.subtitleTranslate);
    c.subtitleTargetLang =
        pick('subtitleTargetLang', c.subtitleTargetLang,
            const ['zh-CN', 'zh-TW', 'en', 'ja', 'ko']);
    c.subtitleBilingual = b('subtitleBilingual', c.subtitleBilingual);
    c.badgeEnabled = b('badgeEnabled', c.badgeEnabled);
    c.badgeResolution = b('badgeResolution', c.badgeResolution);
    c.badgeVideoCodec = b('badgeVideoCodec', c.badgeVideoCodec);
    c.badgeAudioCodec = b('badgeAudioCodec', c.badgeAudioCodec);
    c.badgeChannels = b('badgeChannels', c.badgeChannels);
    c.badgeHdr = b('badgeHdr', c.badgeHdr);
    c.badgeFps = b('badgeFps', c.badgeFps);
    c.badgeBitrate = b('badgeBitrate', c.badgeBitrate);
    c.badgeSampleRate = b('badgeSampleRate', c.badgeSampleRate);
    // 徽标齐全（2026-12-21）：老存档 fps/码率/采样率是旧默认关，
    // 一次性全开，之后用户在设置里关的以存档为准。
    if (j['badgeAllV2'] != true) {
      c.badgeFps = true;
      c.badgeBitrate = true;
      c.badgeSampleRate = true;
    }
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
