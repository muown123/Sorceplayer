import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:native_picture_in_picture/native_picture_in_picture.dart';
import 'package:native_picture_in_picture/pip_event.dart';
import 'package:file_picker/file_picker.dart' show FileType;
import 'package:video_player/video_player.dart';

import '../models/models.dart';
import '../services/hls_proxy.dart';
import '../services/kernel_video_controller.dart';
import '../services/player_kernel.dart';
import '../services/remux_proxy.dart';
import '../services/dlna_cast.dart';
import '../services/offline.dart';
import '../services/py_spider.dart';
import '../services/player_controls.dart';
import '../services/danmaku.dart';
import '../services/file_pick.dart';
import '../services/cover_image.dart';
import '../services/emby_spider.dart';
import '../services/media_probe.dart';
import '../services/music_player_service.dart';
import '../services/store.dart';
import '../services/subtitle_translate.dart';
import '../widgets/danmaku_overlay.dart';
import '../widgets/clearable_search_field.dart';
import '../widgets/glass.dart';

/// 一集地址解析器：详情页注入，爬虫源经 spider.play，直链原样返回。
typedef EpisodeResolver = Future<({String url, Map<String, String> headers})?>
    Function(String line, String epName, String rawUrl);

/// 备用播放地址解析器（Emby 直放↔转码候选链）：主地址失败
/// 自动切备用，不再一条地址判死。
typedef FallbackResolver
    = Future<List<({String url, Map<String, String> headers})>> Function(
        String line, String epName, String rawUrl);

/// 播放页：m3u8 / mp4 直链播放（AVPlayer / ExoPlayer / Windows 插件）。
///
/// 手势：横滑调进度（松手跳转，预览气泡显时间+章节名）、全屏左半屏
/// 竖滑调亮度（遮罩模拟，不改系统亮度，独立记忆沿用上次）、右半屏
/// 竖滑调音量（同样记忆）、双击两侧/中间、单击显隐控制栏、长按倍速。
/// 片段跳过：Emby/Jellyfin 章节与 MediaSegments、手动标记（按剧记忆）、
/// 每剧片头/片尾秒数；自动模式出倒计时胶囊（可取消，取消后保留手动
/// 按钮），胶囊模式只出手动按钮。底部按钮按操控页排序/显隐渲染。
/// 选集抽屉 / 下一集 / 切线路靠 [lines]+[resolver] 播放上下文，
/// 直播与历史直达不传上下文时自动隐藏相关按钮。
/// 清晰度：m3u8 主清单解析多码率档位切换（保进度/倍速）。
/// record=true 时记观看历史，有上次进度直接从头播、进度条附近
/// 浮小胶囊问是否从记忆播放（4 秒消失）；直播传 record=false。
class PlayerPage extends StatefulWidget {
  final String title;
  final String episode;
  final String url;
  final String pic;
  final Map<String, String> headers;
  final bool record;

  /// 观看历史里显示的来源源名与类型（影视/直播）。
  final String sourceName;
  final String historyKind;

  /// 播放上下文：全部线路与选集 [(线路名, [(集名, 原始地址), ...]), ...]
  final List<(String, List<(String, String)>)> lines;

  /// 选集面板每集卡片信息，与 [lines] 同构对齐（季/线路→集）：
  /// image=剧照（空则用海报 [pic] 兜底），title=如 S01E01 第 1 集
  /// （空则用集名），info=如 1920P · 60FPS · 47:09 · 4.88G
  /// （有什么显示什么，空则不显示第二行）。点播源不传，
  /// 面板退化为海报+集名，不编造信息。
  final List<List<({String image, String title, String info})>> episodeCards;
  final int lineIndex;
  final int episodeIndex;
  final EpisodeResolver? resolver;

  /// 首集备用地址（主地址初始化失败/长时间缓冲时自动切换）。
  final List<({String url, Map<String, String> headers})> fallbacks;
  final FallbackResolver? fallbackResolver;

  /// 点播放立刻进页：url 传空，地址解析在播放页内进行
  /// （转圈+「正在解析」提示），不在详情页等解析完才跳转；
  /// 解析超时/失败自动试下一线路，全失败在播放页报错可重试。
  final bool resolveOnOpen;

  const PlayerPage({
    super.key,
    required this.title,
    this.episode = '',
    required this.url,
    this.pic = '',
    this.headers = const {},
    this.record = true,
    this.sourceName = '',
    this.historyKind = 'video',
    this.lines = const [],
    this.episodeCards = const [],
    this.lineIndex = 0,
    this.episodeIndex = 0,
    this.resolver,
    this.fallbacks = const [],
    this.fallbackResolver,
    this.resolveOnOpen = false,
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage>
    with WidgetsBindingObserver {
  KernelVideoController? _video;
  PlayerKernel? _kernelOverride; // 播放中手动选的内核（本页会话）
  bool _manualKernelChoice = false; // 用户本页手动选过内核（尊重选择）
  // AV1 系统内核解不了的地址（本会话实证过）：同地址再播
  // 直接 MPV，不再先撞一次黑屏/报错；没实证过不预切。
  static final Set<String> _av1SystemFailedUrls = {};
  String? _av1TriedUrl; // 本地址已试过 AV1 切 MPV，防循环
  bool _av1Switching = false;
  // 离线缓存兜底：播缓存时历史仍记在线地址，继续观看一条
  // 不分裂；源被删后点继续观看在线失败自动改播缓存。
  String? _historyUrlOverride;
  String? _historySourceName;
  bool _cacheFallbackTried = false;
  bool _recordOfflineCache = false; // 离线页进来的缓存也记继续观看
  PlayerKernel _activeKernel = PlayerKernel.system;
  // 播放设置面板：定时关闭 / 外挂字幕+在线翻译预取
  Timer? _sleepTimer;
  int _sleepMinutes = 0; // 0=关
  List<SubtitleCue> _extSubCues = const [];
  String _extSubName = '';
  String _extSubEpisode = '';
  int _subTranslateDone = 0;
  int _subTranslateGen = 0; // 换字幕/关翻译时作废旧预取
  final Map<String, String> _embeddedTranslated = {};
  final Set<String> _embeddedTranslating = {};
  String? _error;
  Timer? _saveTimer;
  Timer? _hideTimer;
  int _lastSavedSec = -1;

  // 当前集状态（切集/切线路/切清晰度时更新）
  late String _episode;
  late String _url;
  late Map<String, String> _headers;
  List<({String url, Map<String, String> headers})> _fallbacks = const [];
  // 候选链诊断：当前序号/总数/每条失败原因（切集/切线路重置）。
  // 初始总数 = 主地址 + widget.fallbacks；切集时 fallbackResolver
  // 返回含主地址的全部候选，总数即其长度。
  int _candidateIndex = 1;
  int _candidateTotal = 1;
  final List<String> _candidateFailures = [];
  // 本集全部候选（主+备用）：全失败后逐条探测 HTTP 状态做诊断，
  // 截图能看出是 401/400/404 还是清单正常但播放器解不了。
  List<({String url, Map<String, String> headers})> _allCandidates = const [];
  bool _candidateSwitching = false; // _onTick 触发的切换防重复
  bool _playbackErrorShown = false; // hasError 无备用时只报一次
  // 播放中网络类错误自动重试：同地址保进度重开，最多 2 次；
  // 位置比上次重试推进 30 秒以上视为已恢复，计数清零，
  // 避免刚起播就反复断连时无限重开。
  int _playbackAutoRetries = 0;
  Duration _lastAutoRetryPos = Duration.zero;
  bool _autoRetrying = false; // _onTick 重入防护
  int _openDepth = 0; // _open 进行中（含递归切候选），旧播放器 tick 不抢切
  // 卡死看门狗基线：位置最后一次推进的时刻/位置
  Duration _lastProgressPos = Duration.zero;
  DateTime? _lastProgressAt;
  // 后台/回前台宽限：后台期间位置不推进（主播放器暂停或
  // 纹理停更）不是卡死，看门狗计时必须暂停；回前台后给
  // 一段宽限等 PiP 交接/重同步完成、位置恢复推进，宽限内
  // 不判卡死、不切候选。旧版基线停在进后台前，回前台
  // 首个 tick 就算出「停滞远超 12 秒」误切候选，候选再
  // 冷启动超时就整页播放失败（2026-12-22 截图）。
  bool _inBackground = false;
  DateTime? _foregroundGraceUntil;
  Timer? _foregroundGraceTimer;
  bool get _inForegroundGrace =>
      _foregroundGraceUntil != null &&
      DateTime.now().isBefore(_foregroundGraceUntil!);
  // 黑屏看门狗：位置在走但视频尺寸为 0（无画面轨/解码黑屏）
  DateTime? _blackSince;
  bool _blackHintShown = false;
  // seek 生效校验：目标/发出时刻，长时间没到位切候选
  Duration? _seekTargetCheck;
  DateTime? _seekCheckAt;
  late int _lineIdx;
  late int _epIdx;
  bool _switching = false;

  // 控制栏与手势
  bool _showControls = true;
  String? _gestureHint;
  Timer? _hintTimer; // 短提示自动消失（切换内核等 ≤3 秒）
  double _brightness = 1.0; // 0.2~1.0，遮罩模拟
  double _volume = 1.0;
  Duration? _seekPreview;
  double _dragStartX = 0;
  Duration _dragStartPos = Duration.zero;
  bool _draggingSeek = false;
  bool _edgeBackDrag = false; // 左边缘右滑返回（不触发横滑 seek）
  double _edgeBackDx = 0;
  bool _longPressSpeed = false;
  PlayerControls _controls = PlayerControls();
  bool _locked = false; // 锁定：隐藏控制栏，只留解锁按钮
  double _zoomScale = 1.0; // 双指缩放画面
  final Map<int, Offset> _pointers = {};
  double _pinchStartDist = 0;
  double _pinchStartScale = 1.0;
  Offset _zoomOffset = Offset.zero; // 双指移动画面偏移
  Offset _pinchStartCenter = Offset.zero;
  Offset _pinchStartOffset = Offset.zero;
  DateTime? _twoFingerDownAt;
  Offset? _twoFingerDownCenter;
  bool _twoFingerMoved = false;
  Offset _lastTapPos = Offset.zero;
  double _longPressBaseSpeed = 3.0;
  double? _speedBeforeGestureToggle;
  double _verticalDragAccum = 0;
  bool _verticalSwitchFired = false;
  DateTime? _lastSeekBarHaptic;
  double _speedBeforeLongPress = 1.0;
  double _longPressCurrentSpeed = 3.0;
  bool _longPressLocked = false; // 上滑锁定倍速，松手保持
  Offset _longPressStart = Offset.zero;
  DateTime? _lastDirectSeek;
  bool _seekInFlight = false; // 上一次 seek 未完成时合并后续目标
  Duration? _pendingSeek;
  DateTime? _lastSeekPrefetchAt;
  int _lastSeekPrefetchSec = -1;
  final GlobalKey _shotKey = GlobalKey();

  // 跳片头/片尾（设置页可改，秒）+ 每剧记忆 + 章节片段
  int _skipIntro = 0;
  int _skipOutro = 0;
  bool _autoNextFired = false;
  SkipProfile _skipProfile = SkipProfile();
  List<EmbyChapter> _chapters = const [];
  List<EmbySkipSegment> _embySegments = const [];
  String? _activeSkipKey; // 当前所在可跳片段 key
  final Set<String> _dismissedSkipKeys = {}; // 本集点了×的片段
  final Set<String> _cancelledSkipKeys = {}; // 本集取消了自动跳的片段
  final Set<String> _doneSkipKeys = {}; // 本集已自动/手动跳过的片段
  Timer? _skipCountdownTimer;
  int? _skipCountdownLeft; // 自动跳倒计时剩余秒，null=不在倒计时
  // 跳过提示限时显示：进片段触发后只显示 6 秒（片头另限
  // 开播/片段开始后 8 秒内触发），过期本集不再出，拖回
  // 片段之前重新进入可再出。
  String? _skipPromptKey;
  DateTime? _skipPromptShownAt;
  final Set<String> _skipPromptExpiredKeys = {};
  String? _verticalHintKind; // brightness / volume，侧边指示条
  Timer? _verticalHintTimer;

  /// 倍速档位（含 Fujii 要的 3/6/8 倍；iOS AVPlayer 高倍速可能被系统限速）。
  static const List<double> _speeds = [0.5, 1.0, 1.25, 1.5, 2.0, 3.0, 6.0, 8.0];
  double _speed = 1.0;

  double _adsStrippedSec = 0; // 本次播放去掉的前置广告秒数（>0 显示提示）
  bool _downloading = false;
  bool _seeking = false; // seek 后等缓冲，显示指示
  int? _resumeHintSec; // 续播小胶囊显示的记忆位置（秒），null 不显示
  Timer? _resumeHintTimer;
  Timer? _tapSeekTimer;
  Duration? _tapSeekTarget;

  // 清晰度档位：[(标签, 地址)]，空表示单档/非 m3u8
  List<(String, String)> _qualities = [];
  String? _qualityLabel;
  final Map<String, int> _qualitySortKey = {};

  // 右下媒体徽标（1080 FullHD / AVC / AAC / 2.0）的深探测
  // 结果，按地址缓存；清单/重封装已给的字段不靠它。
  MediaProbe? _badgeProbe;
  String _badgeProbeUrl = '';
  static final Map<String, MediaProbe> _badgeProbeCache = {};

  // 画中画：video_player 是纹理渲染拿不到 AVPlayerLayer，PiP 用
  // native_picture_in_picture 的第二原生播放器（iOS AVKit /
  // Android ExoPlayer），与主播放器同步位置、互斥出声。
  // 仅 iOS/Android；Windows 无实现，按钮隐藏。
  final NativePictureInPicture _pip = NativePictureInPicture();
  StreamSubscription<PipEvent>? _pipSub;
  bool _pipSupported = false;
  bool _pipReady = false;
  bool _pipActive = false;
  bool _wasPlayingBeforePip = false;
  bool _pipEnabled = true; // 设置开关，默认开
  bool _pipStarting = false; // 已请求 startPiP、willStart 未到，防重复触发
  // PiP 集终接播：PiP 激活时主播放器暂停、_onTick 的自动
  // 下一集永远等不到位置推进，靠轮询原生播放器位置判定集终。
  Timer? _pipWatchTimer;
  bool _pipNextFired = false; // 本集已触发 PiP 接播，防重复
  bool _pipSwitchingEpisode = false; // PiP 接播解析/起播中
  Duration _pipLastPos = Duration.zero; // PiP 最近位置（存进度用）
  DateTime? _pipLastAdvanceAt; // PiP 位置最后推进时刻
  Future<void>? _pipSetupFuture; // PiP setup 在途去重
  String? _pipSetupUrl;
  bool _allowPop = false; // 返回拦截放行标记（见 PopScope）

  // 弹幕：设置 + 当前集条目；序号防切集后旧请求回填串集
  DanmakuSettings? _danmakuSettings;
  List<DanmakuItem> _danmakuItems = const [];
  int _danmakuSeq = 0;
  String? _danmakuHintText;
  List<DanmakuCandidate> _danmakuCandidates = const [];
  String _danmakuMatched = '';
  String _danmakuReason = '';
  bool _danmakuOn = true; // 本次播放弹幕显隐（设置里关=连按钮都不显示）
  List<DanmakuApiStatus> _danmakuApiStatuses = const [];
  bool _danmakuLoading = false;
  Timer? _danmakuRetryTimer; // 自动加载失败后播放中延迟重试
  int _danmakuRetries = 0;
  String? _danmakuRetryEpisode;
  // DLNA 投屏：设备非空=投屏中，本地暂停，控制走电视
  CastDevice? _castDevice;
  bool _castPlaying = false;
  Duration _castPos = Duration.zero;
  Duration _castDur = Duration.zero;
  int? _castVolume;
  Timer? _castTimer;
  bool _castBusy = false;

  // 观看页顶栏：时钟/网速/电量（截图式布局）
  Timer? _clockTimer;
  DateTime _now = DateTime.now();
  int? _batteryLevel;
  double _netBps = 0; // 内部采样网速（字节/秒），500ms 平滑衰减
  bool _netMeasured = false; // true=代理实测，false=缓冲估算
  // 显示快照：每 2 秒更新一次（比采样慢四倍），数字不跳太快；
  // 其他重绘（进度/控制栏）也只读快照，不会绕过这个节奏。
  double _netBpsShown = 0;
  bool _netMeasuredShown = false;
  int _lastNetBytes = 0; // 上次采样时代理累计字节（增量算速）
  DateTime? _lastNetTickAt;
  DateTime? _lastMeasuredAt; // 最近一次实测到下载字节的时刻
  int _clockTicks = 0;
  bool _openedOnce = false; // 首开用进入方向，之后切集用切换方向
  Size _lastVideoSize = Size.zero; // 横竖屏实时判定基线
  bool _manualOrientation = false; // 用户手动转屏后本集不再自动转
  // 方向请求串行链：iOS 上旋转动画未结束就叠发下一次
  // setPreferredOrientations（或在 pop 动画/dispose 里发），
  // 窗口几何更新会丢，Flutter 还按旧方向尺寸布局、整屏被
  // 拉伸压扁且卡住（2026-12-21 用户截图）。所有方向请求
  // 排队执行、等窗口尺寸真的变到目标方向再发下一步。
  Future<void> _orientationChain = Future<void>.value();
  String _lastOrientationKey = ''; // 上次已请求的方向集合，去重
  bool _orientationRestoredForExit = false; // 退出前已恢复，dispose 不再叠发
  bool _orientationToggling = false; // 手动转屏在途，防连点叠发
  bool _exiting = false; // 退出流程在途，防重复 pop
  DateTime? _bufferingSince; // 网盘限速提示：缓冲开始时刻
  DateTime? _lastNetLimitHintAt;
  Duration _lastBufferedEnd = Duration.zero;
  DateTime? _lastBufferSampleAt;

  bool? _lastMainPlaying; // 主播放器播放态变化时同步原生播放器
  String? _pipSourceUrl; // 已喂给原生播放器的原始地址，去重防重复 init
  // Emby 流延迟 PiP：起播时只记地址、不 setup（第二原生播放器会
  // 再拉一路转码/直放抢带宽、甚至顶掉主会话），真要进 PiP 时
  // _startPip 再 setup。非 Emby 起播即 setup，行为不变。
  String? _pipPlayUrl;
  String? _pipRawUrl;
  Map<String, String> _pipHeaders = const {};
  // 当前集是否经本地重封装（mkv/ts/m2ts→HLS）：PiP 直接用重封装
  // playlist 地址，不再套 HlsProxy；投屏仍用原始 _url 给电视。
  bool _pipIsRemux = false;

  bool get _hasContext =>
      widget.lines.isNotEmpty &&
      (widget.resolver != null || widget.fallbackResolver != null);
  bool get _pipReadyForCurrent => _pipReady && _pipSourceUrl == _url;
  bool get _pipCanStart =>
      _pipEnabled &&
      (Platform.isIOS || Platform.isAndroid) &&
      _pipRawUrl != null &&
      _pipRawUrl == _url;
  bool get _hasNext =>
      _hasContext && _epIdx + 1 < widget.lines[_lineIdx].$2.length;
  String get _displayTitle =>
      _episode.isEmpty ? widget.title : '${widget.title} $_episode';
  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toInt()}x' : '${s}x';

  // 记忆倍速：播放页手动选的倍速落盘为默认倍速，
  // 下一集/下次进视频/重启 App 都沿用；长按临时快进不记。
  void _rememberSpeed([double? s]) =>
      unawaited(Store.saveDefaultSpeed(s ?? _speed));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _landscape = _viewIsLandscape;
    _episode = widget.episode;
    _url = widget.url;
    _headers = widget.headers;
    _fallbacks = widget.fallbacks;
    _allCandidates = [
      if (widget.url.isNotEmpty) (url: widget.url, headers: widget.headers),
      ...widget.fallbacks,
    ];
    _resetCandidateTracking(1 + widget.fallbacks.length);
    _lineIdx = widget.lineIndex;
    _epIdx = widget.episodeIndex;
    // 开播只显示加载圈圈，不显示解析/连接等文字提示。
    // 网速/时钟采样从进页就开始（不等起播完成）：500ms 一采，
    // 控制栏显隐都不停，左上角网速常驻；显示快照每四拍
    // （2 秒）才更新，再放慢一倍，采样节奏不变、平滑加重。
    _lastNetBytes = HlsProxy.netBytesTotal;
    _lastNetTickAt = DateTime.now();
    _clockTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final prevLabel = _netSpeedLabel;
      final prevClock = _clockLabel;
      _now = DateTime.now();
      _sampleNetSpeed();
      ++_clockTicks;
      // 显示快照每 1 秒更新：暂停续缓存时速度实时变动、
      // 缓存条同步增长（采样 500ms 不停，暂停也不停）
      if (_clockTicks % 2 == 1) {
        _netBpsShown = _netBps;
        _netMeasuredShown = _netMeasured;
      }
      if (_clockTicks % 60 == 0) unawaited(_refreshBattery());
      // 采样不停；仅显示有变化（或控制栏/OSD 播放时间需刷新）时重绘
      if (mounted &&
          (_showControls ||
              _controls.osdPlayTime ||
              _netSpeedLabel != prevLabel ||
              _clockLabel != prevClock)) {
        setState(() {});
      }
    });
    _init();
  }

  Future<void> _init() async {
    // 设置并行读，不串行挡起播
    final vals = await Future.wait<dynamic>([
      Store.loadSkipIntro(),
      Store.loadSkipOutro(),
      Store.loadDefaultSpeed(),
      Store.loadPipEnabled(),
      DanmakuSettings.load(),
      PlayerControls.load(),
      Store.loadSkipProfile(widget.title),
    ]);
    _skipIntro = vals[0] as int;
    _skipOutro = vals[1] as int;
    _speed = vals[2] as double;
    _pipEnabled = vals[3] as bool;
    _danmakuSettings = vals[4] as DanmakuSettings;
    _controls = vals[5] as PlayerControls;
    _skipProfile = vals[6] as SkipProfile;
    // 独立播放亮度/音量：沿用上次（遮罩模拟，不改系统亮度）
    _brightness = _controls.playbackBrightness;
    _volume = _controls.playbackVolume;
    if (_controls.rememberZoom) {
      _zoomScale = _controls.savedZoomScale;
      _zoomOffset = Offset(_controls.savedZoomDx, _controls.savedZoomDy);
    }
    // 视频与音乐互斥：进播放页先停音乐，防双路声音
    if (MusicPlayerService.instance.isPlaying) {
      unawaited(MusicPlayerService.instance.pause());
    }
    if (_controls.autoLandscape) {
      // 不预转横屏：等 _open 拿到视频尺寸再判横/竖，竖屏视频
      // 即使开了自动横屏也保持竖屏。显式竖屏/跟随设备先行。
      if (_controls.enterOrientation == 'portrait' ||
          _controls.enterOrientation == 'followDevice') {
        unawaited(_applyOrientationMode(_controls.enterOrientation));
      }
    } else if (!_controls.followRotation) {
      // 不跟随旋转：锁竖屏，转屏按钮手动切横屏
      unawaited(_applyOrientationMode('portrait'));
    }
    // 弹幕后台拉，与起播并行，不挡首帧；直播跳过
    unawaited(_loadDanmaku());
    if (widget.resolveOnOpen && _hasContext) {
      // 点播放立刻进页：解析在页内做，转圈+提示，失败自动换线
      await _resolveAndOpen(_lineIdx, _epIdx, initial: true);
    } else {
      // 离线页进来的缓存（record=false）：认出是离线条目就
      // 记继续观看，源删了也能从继续观看回到这集缓存。
      if (!widget.record && _url.startsWith('file://')) {
        final entry = await Offline.videoEntryFor(
            title: widget.title, episode: _episode);
        if (entry != null &&
            Offline.playableUri(entry) == _url) {
          _recordOfflineCache = true;
          _historyUrlOverride =
              entry.originUrl.isNotEmpty ? entry.originUrl : _url;
          if (entry.sourceName.isNotEmpty) {
            _historySourceName = entry.sourceName;
          }
        }
      }
      // 继续观看直达：精确命中缓存优先播缓存（源删了也播）
      final fromCache = widget.record &&
          await _openFromCacheIfExact(_url,
              resume: true, applySkipIntro: true);
      if (!fromCache) {
        await _open(_url, _headers,
            resume: widget.record || _recordOfflineCache,
            applySkipIntro: true);
      }
    }
    if (widget.record || _recordOfflineCache) {
      _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        _save();
        // PiP 原生播放器与主播放器同步播放（插件负责静默待命、
        // 进 PiP 才出声）；只在漂移超 3 秒时 seek 对齐，
        // 每 5 秒硬 seek 会让原生播放器反复缓冲、自动 PiP 起不来。
        final v = _video;
        if (_pipEnabled && _pipReadyForCurrent && !_pipActive && v != null) {
          unawaited(_syncPipDrift(v));
        }
      });
    }
    _armHideTimer();
    unawaited(_refreshBattery());
  }

  Future<void> _refreshBattery() async {
    try {
      final level = await Battery().batteryLevel;
      if (mounted && level != _batteryLevel) {
        setState(() => _batteryLevel = level);
      }
    } catch (_) {
      // 平台不支持电量读取时顶栏不显示百分比，不假装
    }
  }

  /// 网速持续采样（500ms）：代理累计字节增量算实测速率并
  /// EMA 平滑；HLS 分片是突发下载、缓冲够了会停几秒，旧实现
  /// 一停就归零变「-- KB/s」，看着像偶尔蹦一下。现无下载时
  /// 平滑衰减到 0 并常驻显示「0 KB/s」，下一片来了立刻回升。
  /// 长时间无实测字节（直连/bypass）才用缓冲推进×码率估算。
  void _sampleNetSpeed() {
    final now = DateTime.now();
    final lastAt = _lastNetTickAt;
    _lastNetTickAt = now;
    if (lastAt == null) {
      _lastNetBytes = HlsProxy.netBytesTotal;
      return;
    }
    final dt = now.difference(lastAt).inMilliseconds / 1000.0;
    if (dt < 0.2) return;
    final total = HlsProxy.netBytesTotal;
    final delta = total - _lastNetBytes;
    _lastNetBytes = total;
    // 缓冲终点基线每拍都更新，切估算时不拿旧基线算出假峰值
    var bufferedEnd = Duration.zero;
    final v = _video;
    if (v != null && v.value.isInitialized) {
      for (final r in v.value.buffered) {
        if (r.end > bufferedEnd) bufferedEnd = r.end;
      }
    }
    final prevBufferedEnd = _lastBufferedEnd;
    final prevBufferAt = _lastBufferSampleAt;
    _lastBufferedEnd = bufferedEnd;
    _lastBufferSampleAt = now;
    if (delta > 0) {
      _netMeasured = true;
      _lastMeasuredAt = now;
      // 近 3 秒滑动窗口速率（代理侧采样）比 500ms 瞬时增量稳得多：
      // HLS 分片突发下载，瞬时值会在 0 与峰值间跳。窗口值再轻 EMA。
      final window = HlsProxy.bytesPerSecond();
      final inst = window > 0 ? window : delta / dt;
      _netBps = _netBps <= 0 ? inst : _netBps * 0.75 + inst * 0.25;
      return;
    }
    final measuredAt = _lastMeasuredAt;
    if (measuredAt != null &&
        now.difference(measuredAt) < const Duration(seconds: 15)) {
      // 实测流只是暂时没下（缓冲已够）：2 秒内保持读数（分片间隔），
      // 之后缓慢衰减，不消失、不跳水
      _netMeasured = true;
      if (now.difference(measuredAt) > const Duration(seconds: 2)) {
        _netBps *= 0.92;
      }
      if (_netBps < 512) _netBps = 0;
      return;
    }
    // 估算兜底：缓冲终点推进速度 × 流码率，同样平滑衰减
    _netMeasured = false;
    final kbps = _streamBitrateKbps();
    if (prevBufferAt != null &&
        bufferedEnd > prevBufferedEnd &&
        kbps > 0) {
      final bdt = now.difference(prevBufferAt).inMilliseconds / 1000.0;
      final grownSec =
          (bufferedEnd - prevBufferedEnd).inMilliseconds / 1000.0;
      if (bdt > 0.2) {
        final inst = grownSec / bdt * kbps * 1000 / 8;
        _netBps = _netBps <= 0 ? inst : _netBps * 0.75 + inst * 0.25;
        return;
      }
    }
    _netBps *= 0.92;
    if (_netBps < 512) _netBps = 0;
  }

  int _streamBitrateKbps() {
    // 清单信息 + 文件名/标题里的编码标记（1080P/H264/AAC/60FPS/HDR…）
    // 一起解析，探测没拿到时徽标也不只剩分辨率一个。
    var decodedUrl = _url;
    try { decodedUrl = Uri.decodeFull(_url); } catch (_) {}
    final info =
        '${HlsProxy.streamInfoFor(_url) ?? ''} $decodedUrl ${widget.title} $_episode ${_qualityLabel ?? ''}'
            .toUpperCase();
    final m = RegExp(r'(\d+)kbps').firstMatch(info);
    return m == null ? 0 : int.parse(m.group(1)!);
  }

  String get _netSpeedLabel {
    if (_netBpsShown <= 0) return '0 KB/s'; // 常驻显示，不闪 --
    final kb = _netBpsShown / 1024;
    if (kb >= 1024) return '${(kb / 1024).toStringAsFixed(1)} MB/s';
    return '${kb.round()} KB/s';
  }

  /// 加载样式（参考图）：中央菊花转圈 + 下方网速，无其他文字。
  /// 只在首帧前（未初始化）显示，播放中不出圈不出提示。
  Widget _loadingOverlay() => IgnorePointer(
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CupertinoActivityIndicator(
                  radius: 14, color: Colors.white70),
              const SizedBox(height: 10),
              Text(_netSpeedLabel,
                  style: const TextStyle(color: Colors.white, fontSize: 13)),
            ],
          ),
        ),
      );

  String get _clockLabel =>
      '${_now.hour.toString().padLeft(2, '0')}:'
      '${_now.minute.toString().padLeft(2, '0')}';

  /// 媒体徽标深探测：HLS/MP4 后台探首分片/moov 补音频编码、
  /// 声道、帧率等清单没声明的字段。Emby 会话地址不探
  /// （额外会话可能顶掉单并发播放），本地文件不探。
  Future<void> _loadBadgeProbe(String url, Map<String, String> headers) async {
    if (_badgeProbeUrl == url) return;
    _badgeProbeUrl = url;
    final cached = _badgeProbeCache[url];
    if (cached != null) {
      if (mounted) setState(() => _badgeProbe = cached);
      return;
    }
    if (mounted && _badgeProbe != null) {
      setState(() => _badgeProbe = null);
    }
    final lower = url.toLowerCase();
    if (!lower.startsWith('http') ||
        lower.contains('playsessionid') ||
        lower.contains('api_key=') ||
        lower.contains('/videos/')) {
      return;
    }
    try {
      MediaProbe? probe;
      if (HlsProxy.isHls(url)) {
        final client = http.Client();
        try {
          final req = http.Request('GET', Uri.parse(url))
            ..headers.addAll(HlsProxy.withBrowserUa(headers));
          final resp =
              await client.send(req).timeout(const Duration(seconds: 8));
          if (resp.statusCode != 200 && resp.statusCode != 206) return;
          final bytes = <int>[];
          await for (final chunk
              in resp.stream.timeout(const Duration(seconds: 8))) {
            bytes.addAll(chunk);
            if (bytes.length >= 512 * 1024) break;
          }
          final text = utf8.decode(bytes, allowMalformed: true);
          if (!text.contains('#EXTM3U')) return;
          probe = await MediaProbeService.probeHls(url, text, headers);
        } finally {
          client.close();
        }
      } else if (RegExp(r'\.(mp4|mov|m4v)(\?|$)').hasMatch(lower)) {
        probe = await MediaProbeService.probeMp4(url, headers);
      } else {
        return;
      }
      if (_badgeProbeCache.length >= 20) {
        _badgeProbeCache.remove(_badgeProbeCache.keys.first);
      }
      _badgeProbeCache[url] = probe;
      if (mounted && _badgeProbeUrl == url) {
        setState(() => _badgeProbe = probe);
        // 探测刚确认 AV1 且系统内核没出画面：立刻切 MPV，
        // 不等黑屏看门狗满 4 秒；有画面（能硬解）不切。
        final v = _video;
        if (Av1Decode.isAv1Codec(probe.videoCodec) &&
            v != null &&
            v.value.isPlaying &&
            v.value.position.inSeconds > 2 &&
            (v.value.size.width <= 0 || v.value.size.height <= 0)) {
          _maybeSwitchMpvForAv1(
              reason: 'AV1 无画面', pos: v.value.position);
        }
      }
    } catch (_) {
      // 探测失败徽标就只显清单/重封装已知的部分，不报错
    }
  }

  /// 媒体信息数据：探测 > MKV 重封装 > master 清单 >
  /// 播放器实际尺寸/画质标签。拿不到的字段为空/0，不编造。
  /// 右下徽标与进度条左上精简信息共用同一份数据。
  ({
    int width,
    int height,
    String videoCodec,
    String audioCodec,
    String channelsLabel,
    String hdr,
    double fps,
    int bitrateBps,
    int sampleRate,
    String format,
  }) _mediaInfoData(KernelVideoController v) {
    final probe = _badgeProbeUrl == _url ? _badgeProbe : null;
    final remux = RemuxProxy.badgeInfoFor(_url);
    final info = HlsProxy.streamInfoFor(_url) ?? '';
    final size = v.value.size;

    var width = probe?.width ?? 0;
    var height = probe?.height ?? 0;
    if (width <= 0 && remux != null) width = remux.width;
    if (height <= 0 && remux != null) height = remux.height;
    if (width <= 0 && size.width > 0) width = size.width.round();
    if (height <= 0 && size.height > 0) height = size.height.round();
    if (height <= 0) {
      final m = RegExp(r'(\d+)P').firstMatch(info) ??
          RegExp(r'(\d+)p').firstMatch(_qualityLabel ?? '');
      if (m != null) height = int.parse(m.group(1)!);
    }

    String pickCodec(String? a, String? b, List<String> tokens) {
      if (a != null && a.isNotEmpty) return a;
      if (b != null && b.isNotEmpty) return b;
      for (final t in tokens) {
        if (info.contains(t)) return t;
      }
      return '';
    }

    var videoCodec = pickCodec(probe?.videoCodec, remux?.videoCodec,
        const ['杜比视界', 'HEVC', 'H265', 'AV1', 'H264', 'AVC', 'VP9']);
    videoCodec = switch (videoCodec) {
      'H264' || 'H.264' || 'AVC' => 'AVC',
      'H265' => 'HEVC',
      '杜比视界' => 'DV',
      _ => videoCodec.toUpperCase(),
    };
    var audioCodec = pickCodec(probe?.audioCodec, remux?.audioCodec,
        const ['TRUEHD', 'DTS-HD', 'DTS', 'EAC3', 'AC3', 'FLAC', 'AAC', 'OPUS', 'MP3']);
    audioCodec = audioCodec.toUpperCase().replaceAll('-', '');

    var channels = probe?.channels ?? 0;
    if (channels <= 0 && remux != null) channels = remux.channels;
    var channelsLabel = '';
    if (channels > 0) {
      channelsLabel = switch (channels) {
        1 => '1.0',
        2 => '2.0',
        6 => '5.1',
        8 => '7.1',
        _ => '${channels}ch',
      };
    } else {
      final m = RegExp(r'([\d.]+)CH').firstMatch(info) ??
          RegExp(r'\b(7\.1|5\.1|2\.0|1\.0)\b').firstMatch(info);
      if (m != null) channelsLabel = m.group(1)!;
    }

    final hdr = (probe?.isDolbyVision ?? false) ||
            info.contains('杜比视界') || info.contains('DOLBY') || info.contains(' DV ')
        ? '杜比视界'
        : (probe?.range ?? '').toUpperCase().contains('HDR')
            ? 'HDR'
            : (probe?.range ?? '').toUpperCase().contains('HLG') ||
                    info.contains('HLG')
                ? 'HLG'
                : info.contains('HDR')
                    ? 'HDR'
                    : '';

    var fps = probe?.frameRate ?? 0;
    if (fps <= 0) {
      final m = RegExp(r'(\d+(?:\.\d+)?)\s?FPS').firstMatch(info);
      if (m != null) fps = double.tryParse(m.group(1)!) ?? 0;
    }
    var bitrateBps = probe?.bitrateBps ?? 0;
    if (bitrateBps <= 0) bitrateBps = _streamBitrateKbps() * 1000;
    final sampleRate = probe?.sampleRate ?? 0;
    final format = HlsProxy.isHls(_url)
        ? 'HLS'
        : (RegExp(r'\.(mp4|mkv|mov|m4v|avi|flv|wmv|webm|ts|m2ts)(\?|#|$)')
                .firstMatch(_url.toLowerCase())
                ?.group(1)
                ?.toUpperCase() ??
            '');
    return (
      width: width,
      height: height,
      videoCodec: videoCodec,
      audioCodec: audioCodec,
      channelsLabel: channelsLabel,
      hdr: hdr,
      fps: fps,
      bitrateBps: bitrateBps,
      sampleRate: sampleRate,
      format: format,
    );
  }

  /// 进度条左上方精简媒体信息一排（去码率/下载）：
  /// H.264 · 1080 · 30 fps · AAC · 48 kHz · 2.0。
  /// 1920x1080 只显短边 1080，不显完整尺寸。只随控制栏
  /// （点屏）显示，调用处在 _showControls 分支内；网速不动。
  String _conciseMediaInfoLabel(KernelVideoController v) {
    final d = _mediaInfoData(v);
    final codec = switch (d.videoCodec) {
      'AVC' => 'H264',
      'DV' => '杜比视界',
      _ => d.videoCodec,
    };
    final short = d.width > 0 && d.width < d.height ? d.width : d.height;
    final parts = <String>[
      _activeKernel == PlayerKernel.system ? 'HW' : 'SW',
      if (codec.isNotEmpty) codec,
      if (short > 0) '${short}P',
      if (d.hdr.isNotEmpty && d.videoCodec != 'DV') d.hdr,
      if (d.fps >= 1 && d.fps <= 240)
        '${d.fps % 1 == 0 ? d.fps.round() : d.fps.toStringAsFixed(2)}FPS',
      if (d.bitrateBps > 0) '${(d.bitrateBps / 1000).round()}kbps',
      if (d.audioCodec.isNotEmpty) d.audioCodec,
      if (d.sampleRate > 0)
        d.sampleRate % 1000 == 0
            ? '${d.sampleRate ~/ 1000}kHz'
            : '${(d.sampleRate / 1000).toStringAsFixed(1)}kHz',
      if (d.channelsLabel.isNotEmpty) d.channelsLabel,
      if (d.format.isNotEmpty) d.format,
    ];
    return parts.join('  ');
  }

  /// 右下媒体徽标：[(主文字, 副文字, 颜色, 是否带喇叭图标)]，
  /// 副文字仅分辨率徽标有；显示哪些由设置自选。
  List<(String, String, Color, bool)> _mediaBadges(KernelVideoController v) {
    if (!_controls.badgeEnabled) return const [];
    final d = _mediaInfoData(v);
    final width = d.width;
    final height = d.height;
    final videoCodec = d.videoCodec;
    final audioCodec = d.audioCodec;
    final channelsLabel = d.channelsLabel;
    final hdr = d.hdr;
    final fps = d.fps;
    final bitrateBps = d.bitrateBps;
    final sampleRate = d.sampleRate;

    final badges = <(String, String, Color, bool)>[
      (_activeKernel == PlayerKernel.system ? 'HW' : 'SW', '', const Color(0xFF69F0AE), false),
    ];
    if (_controls.badgeResolution && height > 0) {
      final short = width > 0 && width < height ? width : height;
      final (main, sub) = switch (short) {
        >= 2000 => ('2160', '4K UHD'),
        >= 1400 => ('1440', 'QHD'),
        >= 1000 => ('1080', 'FullHD'),
        >= 700 => ('720', 'HD'),
        >= 460 => ('480', 'SD'),
        _ => ('${short}P', ''),
      };
      badges.add((main, sub, const Color(0xFFFFC24B), false));
    }
    if (_controls.badgeHdr && hdr.isNotEmpty && videoCodec != 'DV') {
      badges.add((hdr, '', const Color(0xFFFFC24B), false));
    }
    if (_controls.badgeVideoCodec && videoCodec.isNotEmpty) {
      badges.add((videoCodec, '', Colors.white, false));
    }
    if (_controls.badgeAudioCodec && audioCodec.isNotEmpty) {
      badges.add((audioCodec, '', const Color(0xFF4DD0E1), false));
    }
    if (_controls.badgeChannels && channelsLabel.isNotEmpty) {
      badges.add((channelsLabel, '', Colors.white, true));
    }
    if (_controls.badgeSampleRate && sampleRate > 0) {
      badges.add((
        sampleRate % 1000 == 0
            ? '${sampleRate ~/ 1000} kHz'
            : '${(sampleRate / 1000).toStringAsFixed(1)} kHz',
        '',
        Colors.white70,
        false
      ));
    }
    if (_controls.badgeFps && fps >= 1 && fps <= 240) {
      badges.add((
        '${fps % 1 == 0 ? fps.round() : fps.toStringAsFixed(2)} FPS',
        '',
        Colors.white70,
        false
      ));
    }
    if (d.format.isNotEmpty) {
      badges.add((d.format, '', Colors.white70, false));
    }
    if (_controls.badgeBitrate && bitrateBps > 0) {
      badges.add((
        bitrateBps >= 1000000
            ? '${(bitrateBps / 1000000).toStringAsFixed(1)} Mb/s'
            : '${(bitrateBps / 1000).round()} kb/s',
        '',
        Colors.white70,
        false
      ));
    }
    return badges;
  }

  /// 底栏圆形描边小图标（音轨/字幕/D/更多，参考图样式）。
  Widget _circleBarButton(IconData icon, String tooltip,
      VoidCallback? onPressed,
      {bool active = true}) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        customBorder: const CircleBorder(),
        child: SizedBox(
          width: 30,
          height: 32,
          child: Center(
            child: Container(
              width: 24,
              height: 24,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                    color: active ? Colors.white70 : Colors.white38,
                    width: 1.2),
              ),
              child: Icon(icon,
                  size: 14,
                  color: active ? Colors.white : Colors.white38),
            ),
          ),
        ),
      ),
    );
  }

  Widget _mediaBadgeRow(KernelVideoController v) {
    final badges = _mediaBadges(v);
    if (badges.isEmpty && _qualities.length <= 1) {
      return const SizedBox.shrink();
    }
    // 单行横滑，永不折行：竖屏徽标多时旧 Wrap 折三行，
    // 溢出固定高 32 的行压住进度条/时间/锁图标（真机截图）。
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 4, 0),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (final (main, sub, color, speaker) in badges) ...[
              // 注意：不能给 Container 加 alignment——会撑满
              // Wrap 给的最大宽度，徽标变全宽竖排（真机截图）。
              // 徽标统一规格：全部同一高度 28、同一圆角/描边/横向
              // 内边距，最小宽 46；单行/双行（720/HD）都在统一
              // 高度内垂直居中，横竖屏一致。
              Container(
                height: 28,
                constraints: const BoxConstraints(minWidth: 46),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: Colors.black45,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: Colors.white24),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    if (speaker) ...[
                      Icon(Icons.volume_up, size: 13, color: color),
                      const SizedBox(width: 3),
                    ],
                    if (sub.isEmpty)
                      Text(main,
                          style: TextStyle(
                              color: color,
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.5,
                              height: 1))
                    else
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Text(main,
                              style: TextStyle(
                                  color: color,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  height: 1)),
                          Text(sub,
                              style: const TextStyle(
                                  color: Color(0xFF64B5F6),
                                  fontSize: 7,
                                  fontWeight: FontWeight.w700,
                                  height: 1)),
                        ],
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 5),
            ],
          ],
        ),
        ),
      ),
    );
    // 点徽标切换画质（左下文字已去掉，避免与徽标重复）
    if (_qualities.length <= 1) return row;
    return PopupMenuButton<int>(
      padding: EdgeInsets.zero,
      tooltip: '画质',
      onSelected: (i) => _switchQuality(_qualities[i]),
      itemBuilder: (ctx) => [
        for (var i = 0; i < _qualities.length; i++)
          PopupMenuItem(
            value: i,
            child: Text(
                '${_qualities[i].$1 == _qualityLabel ? '✓ ' : ''}${_qualities[i].$1 == '最高画质' ? '${_mediaInfoData(v).height > 0 ? _mediaInfoData(v).height : ''} 最高' : _qualities[i].$1}'),
          ),
      ],
      child: badges.isEmpty
          ? const Padding(
              padding: EdgeInsets.fromLTRB(12, 0, 12, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Icon(Icons.high_quality,
                    color: Colors.white70, size: 20),
              ),
            )
          : row,
    );
  }

  bool get _hasPrev => _hasContext && _epIdx > 0;

  List<DeviceOrientation> get _landscapeOrientations =>
      switch (_controls.landscapeSide) {
        'cameraLeft' => const [DeviceOrientation.landscapeRight],
        'cameraRight' => const [DeviceOrientation.landscapeLeft],
        _ => const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight
          ],
      };

  /// 当前窗口逻辑尺寸（方向判定的唯一依据，不靠缓存的 bool）。
  Size get _viewLogicalSize {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return Size.zero;
    final view = views.first;
    final dpr = view.devicePixelRatio == 0 ? 1.0 : view.devicePixelRatio;
    return Size(view.physicalSize.width / dpr,
        view.physicalSize.height / dpr);
  }

  bool get _viewIsLandscape {
    final s = _viewLogicalSize;
    return s.width > s.height;
  }

  bool get _isTabletView => _viewLogicalSize.shortestSide >= 600;

  /// 自由旋转的方向集合。iPhone 的 Info.plist 不含倒置竖屏，
  /// 旧代码用 DeviceOrientation.values 把 portraitDown 也塞
  /// 进去，iOS 几何更新对不支持的方向处理异常、窗口尺寸
  /// 卡在旧方向整屏拉伸；iPhone 只给竖+双横，平板才四方向。
  List<DeviceOrientation> get _freeOrientations => _isTabletView
      ? DeviceOrientation.values
      : const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ];

  /// 等窗口尺寸真的变到目标方向（旋转动画约 300ms，上限
  /// 700ms 超时放行，不无限等旋转锁等情况）。
  Future<bool> _waitViewOrientation(bool landscape) async {
    for (var i = 0; i < 14; i++) {
      final s = _viewLogicalSize;
      if (s.width > 0 &&
          s.height > 0 &&
          s.width != s.height &&
          (s.width > s.height) == landscape) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return false;
  }

  /// 串行发方向请求：排队执行、相同集合且已在目标方向时
  /// 去重跳过、等尺寸变到位（没变到补发一次）再切系统栏
  /// 模式。防多次来回切换/切集重复请求叠发把 iOS 窗口
  /// 几何更新弄丢、界面按旧尺寸拉伸卡住。
  Future<void> _setOrientations(List<DeviceOrientation> orientations,
      {bool? expectLandscape, SystemUiMode? uiMode, bool force = false}) {
    final key = orientations.map((e) => e.name).join(',');
    final task = _orientationChain.then((_) async {
      if (!force &&
          key == _lastOrientationKey &&
          (expectLandscape == null ||
              _viewIsLandscape == expectLandscape)) {
        if (uiMode != null) {
          await SystemChrome.setEnabledSystemUIMode(uiMode);
        }
        return;
      }
      _lastOrientationKey = key;
      await SystemChrome.setPreferredOrientations(orientations);
      if (expectLandscape != null &&
          !await _waitViewOrientation(expectLandscape)) {
        // 尺寸没跟上：补发一次同样的请求再等一轮
        await SystemChrome.setPreferredOrientations(orientations);
        await _waitViewOrientation(expectLandscape);
      }
      if (uiMode != null) {
        await SystemChrome.setEnabledSystemUIMode(uiMode);
      }
      if (mounted) setState(() => _landscape = _viewIsLandscape);
    });
    _orientationChain = task.then((_) {}, onError: (_) {});
    return task;
  }

  /// 退出播放前恢复方向：先强制竖屏并等窗口尺寸变回竖屏，
  /// 再放开自由旋转（之后用户转手机详情页仍可横屏），最后
  /// 才 pop。旧代码只在 dispose 里设全部方向，pop 动画已
  /// 开始、请求又不强制竖屏，详情页保持横屏尺寸被压扁。
  /// 平板不强制竖屏，只放开四方向。
  Future<void> _restoreOrientationForExit() async {
    if (_isTabletView) {
      await _setOrientations(DeviceOrientation.values,
          uiMode: SystemUiMode.edgeToEdge, force: true);
    } else {
      await _setOrientations(const [DeviceOrientation.portraitUp],
          expectLandscape: false, force: true);
      await _setOrientations(_freeOrientations,
          uiMode: SystemUiMode.edgeToEdge, force: true);
    }
    _orientationRestoredForExit = true;
  }

  /// 按界面偏好方向模式转屏。videoAspect 需视频尺寸，拿不到不动。
  Future<void> _applyOrientationMode(String mode, {Size? videoSize}) async {
    switch (mode) {
      case 'forceLandscape':
        _landscape = true;
        await _setOrientations(_landscapeOrientations,
            expectLandscape: true,
            uiMode: SystemUiMode.immersiveSticky);
      case 'videoAspect':
        final size = videoSize ?? _video?.value.size;
        if (size == null || size.width <= 0 || size.height <= 0) return;
        if (size.width >= size.height) {
          await _applyOrientationMode('forceLandscape');
        } else {
          await _applyOrientationMode('portrait');
        }
      case 'followDevice':
        await _setOrientations(_freeOrientations,
            uiMode: SystemUiMode.edgeToEdge);
        _landscape = _viewIsLandscape;
      case 'portrait':
        _landscape = false;
        await _setOrientations(const [DeviceOrientation.portraitUp],
            expectLandscape: false, uiMode: SystemUiMode.edgeToEdge);
      default: // unchanged
        break;
    }
    if (mounted) setState(() {});
  }

  /// 按视频实际尺寸实时判横/竖：竖屏保持竖屏，横屏才横屏。
  /// 自动横屏开时覆盖 forceLandscape/unchanged 的进入/切换模式；
  /// 用户显式选竖屏/跟随设备、或本集手动转过屏则不抢。
  Future<void> _applyVideoAspect(Size size) async {
    if (size.width <= 0 || size.height <= 0) return;
    _lastVideoSize = size;
    if (!_controls.autoLandscape || _manualOrientation) return;
    if (size.height > size.width) {
      await _applyOrientationMode('portrait');
    } else if (size.width > size.height) {
      await _applyOrientationMode('forceLandscape');
    }
  }

  bool get _osdAnyEnabled =>
      _controls.osdTime ||
      _controls.osdFps ||
      _controls.osdNetSpeed ||
      _controls.osdPlaySpeed ||
      _controls.osdPlayTime ||
      _controls.osdBattery;

  /// 源帧率（master 清单解析）；内核不提供渲染帧率，不冒充实时。
  String get _fpsLabel {
    final info = HlsProxy.streamInfoFor(_url) ?? '';
    final m = RegExp(r'(\d+(?:\.\d+)?)\s?FPS').firstMatch(info);
    return m == null ? '-- FPS' : '${m.group(1)} FPS';
  }

  String _progressRightLabel(Duration pos, Duration dur) =>
      switch (_controls.progressTimeMode) {
        'remaining' => '-${_fmt((dur - pos).inSeconds.clamp(0, 1 << 31))}',
        'currentTotal' => '${_fmt(pos.inSeconds)}/${_fmt(dur.inSeconds)}',
        _ => _fmt(dur.inSeconds),
      };

  /// 当前集已知视频编码：深探测 > 重封装解析 > 清单标注。
  /// 拿不到返回空，不猜。
  String _knownVideoCodec() {
    final probe = _badgeProbeUrl == _url ? _badgeProbe : null;
    if (probe != null && probe.videoCodec.isNotEmpty) {
      return probe.videoCodec;
    }
    final remux = RemuxProxy.badgeInfoFor(_url);
    if (remux != null && remux.videoCodec.isNotEmpty) {
      return remux.videoCodec;
    }
    final info = HlsProxy.streamInfoFor(_url) ?? '';
    if (info.contains('AV1')) return 'AV1';
    return '';
  }

  /// AV1 且系统内核已实证解不了（黑屏无画面/播放报错）时
  /// 自动切 MPV 保进度并小提示。编码未知且原因没提 AV1、
  /// 或播得好好的都不切（能硬解 AV1 的设备不误切软解）；
  /// 用户本页手动选了系统内核则尊重选择、只提示切法。
  /// 返回 true 表示已接管（调用方不要再切候选/报错）。
  bool _maybeSwitchMpvForAv1(
      {required String reason, required Duration pos}) {
    if (_activeKernel != PlayerKernel.system ||
        _av1Switching ||
        _av1TriedUrl == _url ||
        _openDepth > 0 ||
        _candidateSwitching ||
        _pipActive ||
        !mounted) {
      return false;
    }
    final codec = _knownVideoCodec();
    final isAv1 = Av1Decode.shouldSwitchToMpv(
            codec: codec, reason: reason, failureEvidence: true) ||
        // 编码还没探到，但标题/集名/链接明确标 AV1 且已失败
        (codec.isEmpty &&
            Av1Decode.textMentionsAv1(
                '${widget.title} $_episode $_url'));
    if (!isAv1) return false;
    _av1TriedUrl = _url;
    _av1SystemFailedUrls.add(_url);
    if (_manualKernelChoice &&
        _kernelOverride == PlayerKernel.system) {
      _hint('AV1 系统内核无法解码，可在右下「更多」切 MPV 内核');
      Future.delayed(const Duration(seconds: 4), () {
        if (mounted &&
            (_gestureHint?.contains('AV1 系统内核无法解码') ?? false)) {
          _clearHint();
        }
      });
      return false;
    }
    _av1Switching = true;
    _kernelOverride = PlayerKernel.mpv;
    _hintTransient('AV1 系统内核无法解码，切换 MPV…');
    unawaited(_open(_url, _headers,
            seekTo: pos.inSeconds > 2 ? pos : null)
        .whenComplete(() => _av1Switching = false));
    return true;
  }

  /// 播放中手动选内核：保进度同地址重开；只影响本页会话，
  /// 默认内核在设置→播放器设置里改。失败会自动切其他内核。
  Future<void> _switchKernel(PlayerKernel kernel) async {
    if (kernel == _activeKernel && _error == null) return;
    _manualKernelChoice = true;
    _kernelOverride = kernel;
    final pos = _video?.value.position ?? Duration.zero;
    _hintTransient('切换 ${kernel.shortLabel}…');
    await _open(_url, _headers,
        seekTo: pos.inSeconds > 2 ? pos : null);
    _armHideTimer();
  }

  /// 选轨菜单（音轨/字幕轨共用）：勾选当前轨，点选返回 id。
  Future<String?> _pickTrack(
      String title,
      List<({String id, String label})> tracks,
      String? selected,
      IconData icon) {
    return showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(title,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w600)),
                ),
              ),
              for (final t in tracks)
                ListTile(
                  leading: Icon(
                      t.id == selected ? Icons.check_circle : icon),
                  title: Text(t.label),
                  onTap: () => Navigator.pop(ctx, t.id),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  /// 等 MPV 把轨道列表吐出来（起播/切内核后 tracks 异步到）。
  Future<void> _waitTracks(bool subtitle) async {
    for (var i = 0; i < 8 && mounted; i++) {
      final v = _video;
      if (v == null) return;
      final n =
          subtitle ? v.subtitleTracks.length : v.audioTracks.length;
      if (n > 0) return;
      await Future.delayed(const Duration(milliseconds: 200));
    }
  }

  /// 音轨选择：MPV 内核列出全部音轨可切换（多音轨 mkv
  /// 默认轨选错/无声时手动换）；系统/KS 内核点音轨按钮
  /// 直接保进度切 MPV 再列轨，不只弹提示让用户自己找。
  Future<void> _showAudioTracks() async {
    if (_activeKernel != PlayerKernel.mpv) {
      _hintTransient('切换 MPV 选音轨…');
      await _switchKernel(PlayerKernel.mpv);
      if (!mounted) return;
      await _waitTracks(false);
    }
    final v = _video;
    final tracks = v?.audioTracks ?? const [];
    if (v == null || tracks.isEmpty) {
      _hint('未检测到可选音轨');
      Future.delayed(const Duration(seconds: 3), _clearHint);
      return;
    }
    if (tracks.length == 1) {
      _hint('只有一条音轨：${tracks.first.label}');
      Future.delayed(const Duration(seconds: 2), _clearHint);
      return;
    }
    final selected = v.selectedAudioTrackId;
    final picked = await _pickTrack(
        '选择音轨', tracks, selected, Icons.audiotrack_outlined);
    if (picked != null && picked != selected && mounted) {
      await v.setAudioTrackById(picked);
      final label = tracks.firstWhere((t) => t.id == picked).label;
      _hint('已切换音轨：$label');
      Future.delayed(const Duration(seconds: 2), _clearHint);
    }
  }

  /// 字幕轨选择：MPV 内核列出全部内嵌字幕轨可切换/关闭；
  /// 系统/KS 内核点字幕按钮直接保进度切 MPV 再列轨
  /// （系统重封装不带字幕轨，默认轨也选不了）。
  Future<void> _showSubtitleTracks() async {
    if (_activeKernel != PlayerKernel.mpv) {
      _hintTransient('切换 MPV 选字幕轨…');
      await _switchKernel(PlayerKernel.mpv);
      if (!mounted) return;
      await _waitTracks(true);
    }
    final v = _video;
    final tracks = v?.subtitleTracks ?? const [];
    if (v == null || tracks.isEmpty) {
      _hint('未检测到内嵌字幕轨');
      Future.delayed(const Duration(seconds: 3), _clearHint);
      return;
    }
    final selected = v.selectedSubtitleTrackId;
    final options = <({String id, String label})>[
      (id: 'no', label: '关闭字幕'),
      ...tracks,
    ];
    final picked = await _pickTrack(
        '选择字幕轨', options, selected, Icons.subtitles_outlined);
    if (picked != null && picked != selected && mounted) {
      await v.setSubtitleTrackById(picked);
      final label = options.firstWhere((t) => t.id == picked).label;
      _hint(picked == 'no' ? '字幕已关闭' : '已切换字幕轨：$label');
      Future.delayed(const Duration(seconds: 2), _clearHint);
    }
  }

  /// 刷新：同地址同进度重开（卡住/换节点后手动恢复）。
  Future<void> _refreshCurrent() async {
    final pos = _video?.value.position ?? Duration.zero;
    _hint('刷新中…');
    await _open(_url, _headers, seekTo: pos);
    _clearHint();
    _armHideTimer();
  }

  /// 精确命中离线缓存（下载时就是这个在线地址）时优先播
  /// 缓存：同内容不耗流量，源被删/链接过期也不受影响。
  /// 只按标题+集名对上的不抢在线（可能不同线路/画质），
  /// 留给失败兜底。返回 true 表示已改播缓存。
  Future<bool> _openFromCacheIfExact(String url,
      {bool resume = false, bool applySkipIntro = false}) async {
    if (!url.startsWith('http')) return false;
    final entry = await Offline.videoEntryFor(
        title: widget.title, episode: _episode, originUrl: url);
    if (entry == null || entry.originUrl != url || !mounted) {
      return false;
    }
    _historyUrlOverride = url;
    if (entry.sourceName.isNotEmpty) {
      _historySourceName = entry.sourceName;
    }
    await _open(Offline.playableUri(entry), const {},
        resume: resume, applySkipIntro: applySkipIntro);
    if (!mounted) return true;
    if (_error != null) {
      // 缓存文件损坏等播不了：不挡在线，调用方继续试原地址；
      // 标记已试，失败兜底不再重复切同一份坏缓存。
      _cacheFallbackTried = true;
      _error = null;
      return false;
    }
    _hint('已从离线缓存播放');
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted && _gestureHint == '已从离线缓存播放') {
        _clearHint();
      }
    });
    return true;
  }

  /// 在线全失败后的缓存兜底（源被删/地址失效）：按标题+
  /// 集名找缓存改播，历史仍记在线地址。返回 true 已接管。
  Future<bool> _openCacheFallback(String failedUrl,
      {Duration? seekTo,
      bool resume = false,
      bool applySkipIntro = false}) async {
    if (_cacheFallbackTried || failedUrl.startsWith('file://')) {
      return false;
    }
    final entry = await Offline.videoEntryFor(
        title: widget.title, episode: _episode, originUrl: failedUrl);
    if (entry == null || !mounted) return false;
    _cacheFallbackTried = true;
    if (failedUrl.startsWith('http')) {
      _historyUrlOverride = failedUrl;
    }
    if (entry.sourceName.isNotEmpty) {
      _historySourceName = entry.sourceName;
    }
    _hint('在线地址失效，已改播离线缓存');
    await _open(Offline.playableUri(entry), const {},
        seekTo: seekTo, resume: resume, applySkipIntro: applySkipIntro);
    return true;
  }

  /// 打开一个地址播放。[seekTo] 切清晰度时保进度；
  /// [resume] 断点续播；[applySkipIntro] 新集跳片头。
  Future<void> _open(String url, Map<String, String> headers,
      {Duration? seekTo,
      bool resume = false,
      bool applySkipIntro = false,
      bool bypassProxy = false,
      bool schemeTried = false,
      int autoRetry = 0,
      Set<PlayerKernel>? kernelsTried}) async {
    // 切到新的在线地址（下一集/换线）：历史地址覆盖作废；
    // 播缓存（file://）时保留，历史记在线地址不分裂。
    if (url.startsWith('http') &&
        _historyUrlOverride != null &&
        url != _historyUrlOverride) {
      _historyUrlOverride = null;
      _historySourceName = null;
    }
    _openDepth++;
    try {
      await _openInternal(url, headers,
          seekTo: seekTo,
          resume: resume,
          applySkipIntro: applySkipIntro,
          bypassProxy: bypassProxy,
          schemeTried: schemeTried,
          autoRetry: autoRetry,
          kernelsTried: kernelsTried);
    } finally {
      _openDepth--;
    }
  }

  Future<void> _openInternal(String url, Map<String, String> headers,
      {Duration? seekTo,
      bool resume = false,
      bool applySkipIntro = false,
      bool bypassProxy = false,
      bool schemeTried = false,
      int autoRetry = 0,
      Set<PlayerKernel>? kernelsTried}) async {
    if (_castDevice != null && seekTo == null) {
      // 投屏中切集/切线路：新地址直接推电视，本地不播
      // 投屏本地不播，无视频尺寸可判，方向不动
      _openedOnce = true;
      _url = url;
      _headers = headers;
      await _castCurrent(startAt: Duration.zero);
      return;
    }
    // 新地址起播前先撤旧的延迟 PiP 地址，失败时 PiP 按钮不误启旧集
    _pipPlayUrl = null;
    _pipRawUrl = null;
    _pipHeaders = const {};
    _pipIsRemux = false;
    final old = _video;
    var playUrl = url;
    var isRemux = false;
    String? remuxSourceUrl; // prepare 的源地址（查被丢弃音轨用）
    KernelVideoController? controller;
    // 内核：播放中手动选优先；Emby 直链（/stream 直放）
    // iOS 默认 KSPlayer（2026-12-21 用户拍板：成熟内核秒播，
    // AVPlayer 解不了自动落 FFmpeg），未注入构建快速失败
    // 回退 MPV；安卓/Windows 直链优先 MPV。Emby 转码清单
    // （master.m3u8）走设置默认。其余走设置默认。
    final embyDirect = _isEmbyStream(url) &&
        !url.toLowerCase().contains('master.m3u8');
    var kernel = _kernelOverride ??
        (embyDirect
            ? (Platform.isIOS ? PlayerKernel.ksplayer : PlayerKernel.mpv)
            : await PlayerKernelSetting.ensureLoaded());
    // 本会话已实证该地址 AV1 系统内核解不了：直接 MPV，
    // 不再先撞一次黑屏/报错。手动选了内核则尊重选择。
    if (kernel == PlayerKernel.system &&
        _kernelOverride == null &&
        _av1SystemFailedUrls.contains(url)) {
      kernel = PlayerKernel.mpv;
      _kernelOverride = PlayerKernel.mpv;
      if (mounted) _hintTransient('AV1 系统内核无法解码，切换 MPV…');
    }
    _activeKernel = kernel;
    final tried = {...?kernelsTried, kernel};
    final softKernel = kernel != PlayerKernel.system;
    // Emby/Jellyfin 章节/跳过片段与起播并行拉（非该类链接立即返回空）；
    // 切清晰度（seekTo）是同一内容，不重拉。
    final skipInfoFuture = seekTo == null
        ? EmbySkipInfo.fetchSkipInfo(url, headers)
        : null;
    try {
      var stripped = 0.0;
      List<(String, String)> preparedQualities = const [];
      // Emby/Jellyfin 转码清单无前置广告，不走去广告探测
      // （旧版 master+variant 串行探测最长 14 秒，起播卡住主因）
      final isEmbyStream = _isEmbyStream(url);
      // Emby mkv/ts/m2ts 候选带 sorceRemux=<容器> 标记：走
      // 本地重封装免服务器转码冷启动（DV 保留 dvcC/RPU）。
      final remuxExt =
          RegExp(r'sorceRemux=(mkv|ts|m2ts)').firstMatch(url)?.group(1);
      final embyRemux = remuxExt != null && !softKernel;
      if (embyRemux && !bypassProxy) {
        if (mounted) {
          _hint('正在本地重封装 ${remuxExt.toUpperCase()}（免服务器转码）…');
        }
        // 重封装准备限时：服务器 Range 读取太慢就切转码候选，
        // 不在本地解析上干等（后台准备完会进缓存，下次秒开）。
        // sorceRemux 是本地标记，不能带给服务器（未知参数
        // 部分反代/服直接 400 或拖慢 Range 响应）。
        var remuxUrl = url.replaceAllMapped(
            RegExp(r'([?&])sorceRemux=(mkv|ts|m2ts)&?'),
            (m) => m.group(1) == '?' ? '?' : '');
        if (remuxUrl.endsWith('?')) {
          remuxUrl = remuxUrl.substring(0, remuxUrl.length - 1);
        }
        remuxSourceUrl = remuxUrl;
        playUrl = await RemuxProxy.prepare(remuxUrl, headers,
                titleHint: 'video.$remuxExt')
            .timeout(
                Duration(seconds: _fallbacks.isNotEmpty ? 18 : 25),
                onTimeout: () =>
                    throw Exception('本地重封装准备超时，切换服务器转码'));
        isRemux = true;
        if (mounted) _clearHint();
      } else if (isEmbyStream) {
        // Emby 直连服务器，不探测、不走计量代理：探测拉一遍
        // master+variant、代理再拉一遍、AVPlayer 拉第三遍，
        // 同 PlaySessionId 反复请求 master 会让服务器反复
        // 重启转码冷启动，分片永远出不来，表面就是一直
        // 「正在连接服务器」；直放 Range 探测后取消 body
        // 同样可能把云盘/strm 会话掐掉。官方客户端就是
        // 单链路直连，失败由 initialize 报错切下一候选。
        // 网速改走缓冲估算（_sampleNetSpeed 兜底），不为
        // 计量牺牲起播。
        if (mounted) {
          _hintTransient('连接服务器 候选$_candidateIndex/$_candidateTotal'
              '·${_candidateKind(url)}…');
        }
        // 软内核直放 Emby mkv 候选时同样剥掉 sorceRemux
        // 本地标记，不带给服务器。
        playUrl = remuxExt == null
            ? url
            : url
                .replaceAllMapped(RegExp(r'([?&])sorceRemux=(mkv|ts|m2ts)&?'),
                    (m) => m.group(1) == '?' ? '?' : '')
                .replaceAll(RegExp(r'\?$'), '');
        // 不在拉清单前报 Playing：官方客户端都是起播后才报，
        // 转码会话由 master.m3u8 请求本身创建；提前报会话
        // 与随后清单参数不一致时部分服回 400。起播后照常报。
      }
      if (!bypassProxy && !isEmbyStream && !embyRemux) { // file:// 的 mkv/ts 也走重封装（RemuxProxy 支持本地文件）
        if (!softKernel && RemuxProxy.needsRemux(url, _displayTitle)) {
          // iOS AVPlayer 不认 mkv/ts/m2ts 容器：先本地重封装成
          // HLS 再播。prepare 失败抛中文原因走下方候选/报错逻辑，
          // 不回退原地址喂 AVPlayer（必失败且报错难懂）。
          if (mounted) {
            final ext = _mediaExt(url).toUpperCase();
            _hint('正在重封装 ${ext.isEmpty ? 'MKV' : ext}…');
          }
          remuxSourceUrl = url;
          playUrl = await RemuxProxy.prepare(url, headers,
              titleHint: _displayTitle);
          isRemux = true;
          if (mounted) _clearHint();
        } else if (HlsProxy.mightBeHls(url)) {
          // 直播（虎牙放映厅等）：清单实时滚动，prepare 的
          // 2 分钟结果缓存会喂过期清单；且虎牙 CDN https
          // 直连播放器报安全连接失败、http 分片被拒。走本地
          // 透传代理现拉清单/分片（Dart 拉取与探活同栈，
          // 已实证可达），播放器只连 127.0.0.1。
          if (widget.historyKind == 'live') {
            playUrl = await HlsProxy.wrapMeteredHls(url, headers);
            preparedQualities = const [];
            stripped = 0;
          } else {
          // m3u8（含无后缀 HLS，prepare 内探内容）自动经本地
          // 代理去前置广告，失败回退直链；
          // 档位顺带解析好，不再二次拉 master
          final prepared = await HlsProxy.prepare(url, headers);
          playUrl = prepared.url;
          stripped = prepared.strippedSeconds;
          preparedQualities = prepared.qualities;
          }
        } else if (!softKernel &&
            (url.startsWith('http://') || url.startsWith('https://'))) {
          // 非 HLS 直链（mp4/mov/flv 等，含光鸭无 headers 直链）
          // 经本地计量代理转发，左上角网速有实测；代理起不来
          // 就直连，不因计量挡播放。初始化失败时下方 catch 用
          // bypassProxy 直连重试，代理挂了不回归 ikun 类直链。
          try {
            playUrl = await HlsProxy.wrapMetered(url, headers);
          } catch (_) {
            playUrl = url;
          }
        }
      }
      // 无声自动切内核：MKV 音轨是 DTS/TrueHD 等系统内核
      // 解不了的编码时，重封装只能丢音轨无声播（115 等网盘
      // mkv 常见），且不报错、失败自动切换永远不触发。
      // prepare 已解析出编码，起播前查到就直接切 MPV 内核
      // 直放原文件。用户本页手动选了系统内核则尊重选择，
      // 只提示原因和切法；MPV 已试过（失败兜底回系统）也
      // 不再切，避免来回跳。
      if (isRemux && kernel == PlayerKernel.system && mounted) {
        final dropped =
            RemuxProxy.droppedAudioCodecFor(remuxSourceUrl ?? url);
        // 多轨同样切 MPV：重封装只带一条音轨、不带字幕，
        // 字幕轨/其他音轨在系统内核里根本选不了。
        final multiTrack =
            RemuxProxy.multiTrackReasonFor(remuxSourceUrl ?? url);
        if (dropped != null || multiTrack != null) {
          if (_kernelOverride == null &&
              !tried.contains(PlayerKernel.mpv)) {
            _kernelOverride = PlayerKernel.mpv;
            _hintTransient(dropped != null
                ? '音轨 $dropped 无声，切换 MPV…'
                : '多轨，切换 MPV 选轨…');
            await _open(url, headers,
                seekTo: seekTo,
                resume: resume,
                applySkipIntro: applySkipIntro,
                bypassProxy: bypassProxy,
                schemeTried: schemeTried,
                autoRetry: autoRetry,
                kernelsTried: kernelsTried);
            return;
          }
          _hint(dropped != null
              ? '音轨为 $dropped，系统内核无法解码（无声），'
                  '可在右下「更多」切 MPV 内核'
              : '$multiTrack，系统内核选不了轨，'
                  '点音轨/字幕按钮或右下「更多」切 MPV 内核');
          Future.delayed(const Duration(seconds: 4), () {
            if (mounted &&
                ((_gestureHint?.contains('无法解码') ?? false) ||
                    (_gestureHint?.contains('选不了轨') ?? false))) {
              _clearHint();
            }
          });
        }
      }
      // Emby 直链/转码 token 已在 query（api_key/ApiKey），
      // 鉴权头再带上会随 .cas 的 302 转发到云盘 CDN，
      // 部分云盘对陌生 Authorization 直接挂起/403，
      // 探测（Dart http）正常但 MPV 初始化超时就是它。
      // 只留 Cookie（反代可能要）给内核。
      final kernelHeaders = isEmbyStream
          ? <String, String>{
              for (final e in headers.entries)
                if (e.key.toLowerCase() == 'cookie') e.key: e.value,
            }
          : headers;
      controller = KernelVideoController(
        kernel: kernel,
        url: playUrl,
        headers: kernelHeaders,
        isFile: url.startsWith('file://') && !isRemux,
      );
      controller.setSubtitleRenderVisible(!((_extSubCues.isNotEmpty &&
              _extSubEpisode == _episode) ||
          _controls.subtitleTranslate));
      controller.applySubtitleStyle(
        scale: _controls.subtitleScale,
        opacity: _controls.subtitleOpacity,
        position: _controls.subtitlePosition,
      );
      final c = controller;
      // 还有备用候选只等 8 秒就切下一条；最后一条给 15 秒。
      // Emby：直链（.cas/.strm 云盘透传）10 秒起不来就切
      // 转码；转码有备用 12 秒、最后一条 15 秒。旧版转码
      // 一律 25 秒×2 条+换内核重等，总转圈超 1 分钟
      // （2026-12-21 截图）；现在三候选全超时约 10+12+15
      // ≈37 秒封顶，常见直链成功 10 秒内起播。
      final initTimeout = isEmbyStream
          ? Duration(
              seconds: url.contains('master.m3u8')
                  ? 15
                  : 18)
          : _fallbacks.isNotEmpty
              ? const Duration(seconds: 8)
              : const Duration(seconds: 15);
      await c.initialize().timeout(initTimeout,
          onTimeout: () =>
              throw Exception('播放器初始化超时（${initTimeout.inSeconds} 秒），检查网络或换线路重试'));
      // 首帧先上屏，再做续播 seek/播放，不等全部就绪才露面；
      // 旧 controller 立刻释放解码器，避免双路并行抢资源
      old?.removeListener(_onTick);
      old?.dispose();
      if (mounted) {
        setState(() {
          _video = c;
          _url = url;
          _headers = headers;
          _adsStrippedSec = stripped;
          _error = null;
          _autoNextFired = false;
          _pipNextFired = false;
          if (preparedQualities.isNotEmpty) {
            _qualities = preparedQualities;
            // 默认播最高画质（prepare 已选首档 variant）
            if (seekTo == null) _qualityLabel = preparedQualities.first.$1;
          } else if (isEmbyStream && !embyRemux) {
            _qualities = _embyQualityOptions(url);
            if (seekTo == null) _qualityLabel = '最高画质';
          }
        });
      }
      if (_controls.smartFrame && kernel == PlayerKernel.mpv) {
        unawaited(c.setSmartFrame(true));
      }
      // 媒体徽标深探测后台跑，不挡起播；结果回来自动刷新徽标
      unawaited(_loadBadgeProbe(url, headers));
      // 屏幕方向：首开按进入模式，切集/切线路按切换模式
      // （切清晰度/刷新 seekTo 非空不转）。自动横屏关时首开不动，
      // 切换模式仍按用户显式选择执行。
      if (seekTo == null) {
        _manualOrientation = false;
        final mode = !_openedOnce
            ? (_controls.autoLandscape ? _controls.enterOrientation : 'unchanged')
            : _controls.switchOrientation;
        if (_controls.autoLandscape &&
            mode != 'portrait' &&
            mode != 'followDevice') {
          // 自动横屏开：以视频实际横竖为准（竖屏不横）
          unawaited(_applyVideoAspect(c.value.size));
        } else if (mode != 'unchanged') {
          unawaited(
              _applyOrientationMode(mode, videoSize: c.value.size));
        }
        _openedOnce = true;
      } else {
        _lastVideoSize = c.value.size;
      }
      // 切集/切清晰度先撤掉上一集的续播胶囊
      _resumeHintTimer?.cancel();
      _resumeHintSec = null;
      int? pendingResumeSec;
      // 历史进度是保存那次的时间轴：那次去掉了广告、这次没去掉
      // （探测失败/代理回退直连）时，续播和跳片头都要把广告段
      // 加回来，否则落回广告里；反之减掉。胶囊本身不影响
      // prepare 去广告，只是从头播把广告暴露出来。
      var adOffsetSec = 0;
      final duration = c.value.duration.inSeconds;
      if (seekTo != null) {
        await c.seekTo(seekTo);
      } else if (resume) {
        final saved = await Store.historyFor(url) ??
            (_historyUrlOverride == null
                ? null
                : await Store.historyFor(_historyUrlOverride!));
        if (saved != null) {
          if (saved.adsStrippedSec > 0 && stripped <= 0) {
            adOffsetSec = saved.adsStrippedSec;
          } else if (saved.adsStrippedSec == 0 && stripped > 0) {
            adOffsetSec = -stripped.round();
          }
          final target = saved.positionSec + adOffsetSec;
          if (saved.positionSec > 10 &&
              target > 0 &&
              (duration == 0 || target < duration - 15)) {
            // 直接从头播（跳片头照常），开播后进度条附近浮小胶囊
            // 问是否从记忆播放，不挡播放、4 秒自动消失。
            pendingResumeSec = target;
          }
        }
      }
      // 章节/跳过片段不挡起播：后台拉到再填（旧版 await 在
      // play() 之前，服务器慢时白等最多 3 秒）
      if (skipInfoFuture != null) {
        unawaited(skipInfoFuture.then((info) {
          if (!mounted) return;
          _chapters = info.chapters;
          _embySegments = info.segments;
          _learnSkipSegments(info.segments);
          _resetSkipState();
        }));
      }
      if (seekTo == null &&
          applySkipIntro &&
          _skipMode == 'auto' &&
          !_controls.promptSkip) {
        // 自动模式起播直接跳过片头：手动标记 > 章节片头/秒数取大者；
        // 胶囊模式不预跳，进片头区间由胶囊手动跳。
        var startSec = _effectiveIntroEndSec();
        if (startSec > 0) {
          startSec += adOffsetSec > 0 ? adOffsetSec : 0;
          if (duration == 0 || startSec < duration - 5) {
            await c.seekTo(Duration(seconds: startSec));
            _doneSkipKeys.add('intro');
          }
        }
      }
      if (_speed != 1.0) await c.setPlaybackSpeed(_speed);
      await c.setVolume(_volume);
      c.addListener(_onTick);
      await c.play();
      // PiP 接播下一集时主播放器只做解析/起播载体，声音归
      // 小窗原生播放器，主播放器立刻暂停防双路出声。
      if (_pipActive) await c.pause();
      if (!mounted) {
        c.dispose();
        return;
      }
      _resetStallWatchdog(pos: c.value.position);
      _playbackErrorShown = false;
      // PiP 地址先记下（Emby 延迟 setup，非 Emby 下面立刻 setup）
      _pipPlayUrl = playUrl;
      _pipRawUrl = url;
      _pipHeaders = headers;
      _pipIsRemux = isRemux;
      setState(() {
        _video = c;
        _url = url;
        _headers = headers;
        _adsStrippedSec = stripped;
        _error = null;
        _autoNextFired = false;
        _pipNextFired = false;
        _resumeHintSec = pendingResumeSec;
        if (_isCandidateHint(_gestureHint)) _gestureHint = null;
      });
      if (pendingResumeSec != null) {
        _resumeHintTimer?.cancel();
        _resumeHintTimer = Timer(const Duration(seconds: 4), () {
          if (mounted) setState(() => _resumeHintSec = null);
        });
      }
      // 打开视频不在画面中间提示标题（顶栏已有标题）。
      _save();
      if (isEmbyStream) {
        // 向服务器报 Playing：部分服（并发/转码限额）不报会话
        // 会回收转码或判多开。失败不影响播放。
        unawaited(EmbySpider.reportPlayback(url, headers,
            positionSec: c.value.position.inSeconds));
      }
      // 时长复校：起播前拉的弹幕没时长校验，现在时长已知，
      // 大量弹幕落在片尾之后说明匹配错，撤下并提示手动选；
      // 还没拉到则带时长重拉（有缓存，不重复打接口）。
      if (widget.record && duration > 60) {
        if (_danmakuItems.length >= 20) {
          final beyond =
              _danmakuItems.where((i) => i.time > duration + 60).length;
          if (beyond / _danmakuItems.length > 0.25) {
            setState(() => _danmakuItems = const []);
            _danmakuMatched = '';
            _danmakuReason = '弹幕时长与视频不符，已撤下';
            _hint('弹幕与视频不符，点「弹幕」图标手动选择');
            Future.delayed(const Duration(seconds: 3), _clearHint);
          }
        } else if (_danmakuItems.isEmpty && _danmakuCandidates.isEmpty) {
          unawaited(_loadDanmaku());
        }
      }
      if (isEmbyStream || softKernel) {
        // Emby 流不起播即 setup PiP；MPV/KS 内核 PiP 第二播放器
        // 是系统内核，格式可能解不了，不 setup（按钮点时再说）：第二原生播放器会再拉一路
        // 转码/直放，抢带宽甚至顶掉主会话。地址已记下，
        // _startPip/切后台需要时再 setup+start。
      } else {
        // 非 Emby 保持原行为：PiP 原生播放器提前备好（切后台自动
        // PiP 要求进后台前已 init）；异步不挡播放，失败只隐藏按钮。
        unawaited(_setupPip(playUrl, url, headers, isRemux: isRemux));
      }
      if (preparedQualities.isEmpty && !isEmbyStream) _loadQualities(url, headers);
    } catch (e) {
      controller?.dispose();
      if (mounted && (_gestureHint?.startsWith('正在重封装') ?? false)) {
        _clearHint();
      }
      // 网络类偶发错误（断连/重置/超时/网关 5xx 等，手动重试
      // 往往就好）：同地址自动重试再报失败。普通断连最多 2 次，
      // 超时类每次已等 12–25 秒，只重试 1 次防干等太久；
      // 格式/编码/403/404 等重试无用，不在这里浪费时间。
      final retryLimit = _isTimeoutError('$e') ? 1 : 2;
      // Emby 超时不在原地再等一轮：有备用直接切下一候选
      // （直放↔转码）；最后一条超时重试也只是再等一个
      // 冷启动周期，直接报错给诊断，不拖成一直连接中。
      final skipRetryForCandidate =
          _isEmbyStream(url) && _isTimeoutError('$e');
      if (mounted &&
          !skipRetryForCandidate &&
          autoRetry < retryLimit &&
          _isTransientNetworkError('$e')) {
        _hint('网络偶发中断，正在自动重试（${autoRetry + 1}/$retryLimit）…');
        await Future<void>.delayed(
            Duration(milliseconds: 700 * (autoRetry + 1)));
        if (!mounted) return;
        await _open(url, headers,
            seekTo: seekTo,
            resume: resume,
            applySkipIntro: applySkipIntro,
            bypassProxy: bypassProxy,
            schemeTried: schemeTried,
            autoRetry: autoRetry + 1,
            kernelsTried: kernelsTried);
        return;
      }
      // 代理地址初始化失败（多为 iOS ATS 拦 127.0.0.1）：自动用
      // 原始地址直连重试一次，bypassProxy 防循环，🛡 提示随之去掉。
      // 计量代理同理（代理挂了直连，不回归 ikun 类直链）。
      // 重封装除外：原地址是 mkv/ts/m2ts，喂 AVPlayer 必失败，
      // 直接走候选/报错并保留重封装失败原因。
      // autoRetry 计数带过去：代理已重试满的，直连只试这一次，
      // 不再叠加一轮重试把等待翻倍。
      if (!bypassProxy && !isRemux && playUrl != url && mounted) {
        await _open(url, headers,
            seekTo: seekTo,
            resume: resume,
            applySkipIntro: applySkipIntro,
            bypassProxy: true,
            schemeTried: schemeTried,
            autoRetry: autoRetry,
            kernelsTried: kernelsTried);
        return;
      }
      // http↔https 互备：静态库/老源地址常写 http 但源站只开
      // https（或反之），AVPlayer 报 Could not connect to the
      // server。同地址重试满后换另一 scheme 试一次（不叠加
      // 新一轮自动重试，autoRetry 计数带过去）。Emby 候选链
      // 有自己的备用，不在这里换。
      if (!schemeTried &&
          !isRemux &&
          !_isEmbyStream(url) &&
          _fallbacks.isEmpty &&
          (url.startsWith('http://') || url.startsWith('https://')) &&
          _isTransientNetworkError('$e') &&
          mounted) {
        final alt = url.startsWith('http://')
            ? 'https://${url.substring(7)}'
            : 'http://${url.substring(8)}';
        _hint('原地址连不上，正在换${alt.startsWith('https') ? ' https' : ' http'} 重试…');
        await _open(alt, headers,
            seekTo: seekTo,
            resume: resume,
            applySkipIntro: applySkipIntro,
            schemeTried: true,
            autoRetry: autoRetry,
            kernelsTried: kernelsTried);
        return;
      }
      // 内核自动切换：KS→MPV→系统换没试过的同地址重试，
      // 保进度；全试过才走候选/报错。Aether 未注入不进。
      // KS 未注入时 MissingPlugin 快速失败，不干等。
      // 手动选的内核也一样兜底，但不改设置默认。
      // Emby 初始化超时不换内核重等同一地址（直链已是 MPV
      // 优先、转码系统/MPV 都等同一冷启动），直接切下一候选。
      if (mounted &&
          !(_isEmbyStream(url) &&
              _isTimeoutError('$e') &&
              kernel != PlayerKernel.ksplayer)) {
        const order = [PlayerKernel.ksplayer, PlayerKernel.mpv, PlayerKernel.system];
        PlayerKernel? nextKernel;
        for (final k in order) {
          if (k.autoAvailable && !tried.contains(k)) {
            nextKernel = k;
            break;
          }
        }
        if (nextKernel != null) {
          _kernelOverride = nextKernel;
          _hintTransient(
              '${kernel.shortLabel}失败，切换 ${nextKernel.shortLabel}…');
          await _open(url, headers,
              seekTo: seekTo ??
                  ((_video?.value.position.inSeconds ?? 0) > 5
                      ? _video?.value.position
                      : null),
              resume: resume,
              applySkipIntro: applySkipIntro,
              schemeTried: schemeTried,
              kernelsTried: tried);
          return;
        }
      }
      // 备用候选（Emby 直放↔转码）：当前候选失败自动切下一条，
      // 失败原因记入诊断，切换提示带候选序号。
      if (_fallbacks.isNotEmpty && mounted) {
        final next = _takeNextCandidate(url, '$e');
        if (next != null) {
          try {
            await _open(next.url, next.headers,
                seekTo: seekTo,
                resume: resume,
                applySkipIntro: applySkipIntro,
                autoRetry: autoRetry,
                kernelsTried: kernelsTried);
          } finally {
            _clearCandidateHint();
          }
          return;
        }
      }
      // 直播多线路：一条失败自动切下一条（flv 在 iOS AVPlayer
      // 不支持、线路失效都走这里），全失败才报错。
      if (!widget.record &&
          _hasContext &&
          _lineIdx + 1 < widget.lines.length &&
          mounted) {
        _recordCandidateFailure(url, '$e');
        await _switchLine(_lineIdx + 1);
        return;
      }
      // 在线全失败最后兜底：本集有离线缓存就改播缓存
      // （源被删/链接过期时继续观看仍能播），不先报错。
      if (mounted &&
          await _openCacheFallback(url,
              seekTo: seekTo,
              resume: resume,
              applySkipIntro: applySkipIntro)) {
        return;
      }
      if (mounted) {
        _recordCandidateFailure(url, '$e');
        final suggestion = _formatSuggestion(url, '$e');
        final reason = _cleanReason('$e');
        final retried =
            autoRetry > 0 ? '（已自动重试 $autoRetry 次仍失败）' : '';
        var errText = (_candidateTotal > 1 || _isEmbyStream(url))
            ? _buildCandidateError(suggestion: suggestion)
            : suggestion != null
                ? '$reason$retried\n$suggestion'
                : '$reason$retried';
        // Emby 全候选失败后逐条探测服务器实际回什么（状态码/
        // 清单是否正常），附在报错里：401=鉴权、400=会话参数、
        // 清单正常=播放器解不了/ATS，截图即可定位，不再盲猜。
        // 探测在失败之后做，不干扰起播链路。
        if (_isEmbyStream(url) && _allCandidates.isNotEmpty) {
          _hint('正在探测服务器返回状态…');
          final lines = <String>[];
          for (var i = 0; i < _allCandidates.length; i++) {
            final cand = _allCandidates[i];
            final probeUrl = cand.url
                .replaceAll(RegExp(r'[?&]sorceRemux=(mkv|ts|m2ts)'), '');
            final r = await EmbySpider.probePlayUrl(probeUrl, cand.headers)
                .timeout(const Duration(seconds: 9),
                    onTimeout: () => '探测超时');
            lines.add('探测候选${i + 1} ${_candidateKind(cand.url)}：'
                '${r ?? '服务器返回正常（清单/直链可达，播放器侧解不了）'}');
          }
          _clearHint();
          if (!mounted) return;
          errText = '$errText\n${lines.join('\n')}';
        }
        if (mounted) setState(() => _error = errText);
      }
    }
  }


  // ---- 候选链诊断 / 自动切换 ----

  // 服务器返回的 TranscodingUrl/DirectStreamUrl 是小写
  // /videos/{id}/master.m3u8（Emby/Jellyfin 规范），自拼的才是
  // /Videos/。旧版大小写敏感判断让所有服务器转码流误入本地
  // 去广告代理串行探测（master+variant 最长 14 秒），是所有
  // Emby 服都加载长/播不了的共性根源。必须大小写不敏感。
  bool _isEmbyStream(String url) {
    final u = url.toLowerCase();
    return u.contains('/videos/') &&
        (u.contains('master.m3u8') || u.contains('/stream'));
  }

  /// 候选类型标签：master.m3u8 是转码清单，/stream 是直放直链。
  String _candidateKind(String url) =>
      url.contains('master.m3u8') ? '转码' : '直放';

  /// 媒体扩展名（小写无点）：先看 URL 路径，签名直链常无扩展名
  /// 再看标题文件名（如光鸭「xxx.mkv」）。取不到返回空。
  String _mediaExt(String url) {
    final path = Uri.tryParse(url)?.path ?? url.split('?').first;
    final last = path.split('/').last;
    final dot = last.lastIndexOf('.');
    if (dot > 0 && dot < last.length - 1) {
      final ext = last.substring(dot + 1).toLowerCase();
      if (RegExp(r'^[a-z0-9]{2,5}$').hasMatch(ext)) return ext;
    }
    final m = RegExp(
            r'\.(mkv|ts|m2ts|mts|mp4|mov|m4v|avi|flv|wmv|rmvb|rm|webm|asf|mpg|mpeg)\b',
            caseSensitive: false)
        .firstMatch(_displayTitle);
    return m?.group(1)?.toLowerCase() ?? '';
  }

  /// 格式矩阵降级提示：按扩展名给明确原因，不假装支持。
  /// iOS AVPlayer 只认 mp4/mov/m4v/HLS 等容器；mkv/ts/m2ts 已走
  /// 本地重封装，失败时透传重封装原因。Android ExoPlayer 支持
  /// mkv/ts/flv 等，不误报（返回 null 用通用建议）。
  String? _formatSuggestion(String url, String reason) {
    if (!Platform.isIOS) return null;
    final ext = _mediaExt(url);
    switch (ext) {
      case 'flv':
        return widget.record
            ? '建议：FLV 容器 iOS AVPlayer 不支持播放，换 MP4/MKV（H.264/H.265+AAC）线路或转码后再播。'
            : '建议：FLV 直播流在 iOS 上不支持播放（AVPlayer 限制），已试完全部线路；换带 m3u8 线路的直播源可播。';
      case 'avi':
      case 'wmv':
      case 'rmvb':
      case 'rm':
      case 'webm':
      case 'asf':
        return '建议：${ext.toUpperCase()} 容器/编码 iOS AVPlayer 不支持播放，转 MP4/MKV（H.264/H.265+AAC）或换一条线路。';
      case 'mkv':
      case 'ts':
      case 'm2ts':
      case 'mts':
        return reason.contains('重封装')
            ? '建议：${ext.toUpperCase()} 已尝试本地重封装但失败（原因见上），可换线路，或转 MP4（H.264/H.265+AAC）后再播。'
            : '建议：${ext.toUpperCase()} 容器 iOS AVPlayer 不能直接播放，已尝试本地重封装仍失败，可换线路，或转 MP4（H.264/H.265+AAC）后再播。';
      default:
        return null;
    }
  }

  /// 超时类错误：每次已等较久，自动重试只给 1 次。
  bool _isTimeoutError(String reason) {
    final r = reason.toLowerCase();
    return r.contains('timed out') ||
        r.contains('timeout') ||
        r.contains('超时') ||
        r.contains('-1001');
  }

  /// 网络类偶发错误判定：断连/重置/超时/网关 5xx 等手动重试
  /// 往往就好，值得自动重试；403/404/格式编码类重试无用，
  /// 不匹配（直接走换候选/换线路/报错）。
  bool _isTransientNetworkError(String reason) {
    final r = reason.toLowerCase();
    // 转码探测内部已等满预算并多次重试，不再叠加一轮
    if (r.contains('转码探测超时')) return false;
    if (_isTimeoutError(r)) return true;
    const patterns = [
      'network connection was lost',
      'connection was lost',
      'connection lost',
      'connection reset',
      'connection aborted',
      'connection closed',
      'broken pipe',
      'cannot connect',
      'could not connect',
      'connection refused',
      'network is unreachable',
      'not connected to the internet',
      'no internet connection',
      'failed host lookup',
      'cannot find host',
      'name not resolved',
      'socketexception',
      'http 502',
      'http 503',
      'http 504',
      'bad gateway',
      'service unavailable',
      'gateway timeout',
      'temporarily unavailable',
      '-1005', // NSURLErrorNetworkConnectionLost
      '-1009', // NSURLErrorNotConnectedToInternet
      '-1004', // NSURLErrorCannotConnectToHost
      '-1003', // NSURLErrorCannotFindHost
    ];
    return patterns.any(r.contains);
  }

  /// 错误文案中文化：AVPlayer/系统英文报错翻成可读原因，
  /// 自家中文原因原样保留；未知英文剥掉 PlatformException
  /// 包装保留内层文本，不把整串英文甩给用户。
  String _friendlyReason(String reason) {
    var r = reason.trim();
    if (r.startsWith('Exception: ')) r = r.substring(11).trim();
    if (r.isEmpty) return '未知原因';
    final lower = r.toLowerCase();
    // 已是中文且不是系统包装：原样
    if (RegExp(r'[一-鿿]').hasMatch(r) &&
        !lower.contains('platformexception')) {
      return r;
    }
    String? mapped;
    if (lower.contains('network connection was lost') ||
        lower.contains('connection was lost') ||
        lower.contains('-1005')) {
      mapped = '网络连接中断（偶发断连）';
    } else if (lower.contains('not connected to the internet') ||
        lower.contains('no internet') ||
        lower.contains('-1009')) {
      mapped = '网络未连接，请检查 Wi-Fi/移动网络或代理是否开启';
    } else if (_isTimeoutError(r)) {
      mapped = '连接超时（网络太慢或服务器响应太久）';
    } else if (lower.contains('cannot find host') ||
        lower.contains('failed host lookup') ||
        lower.contains('name not resolved') ||
        lower.contains('-1003')) {
      mapped = '域名解析失败（检查网络/DNS 或代理规则是否放行源站）';
    } else if (lower.contains('cannot connect') ||
        lower.contains('could not connect') ||
        lower.contains('connection refused') ||
        lower.contains('network is unreachable') ||
        lower.contains('-1004')) {
      mapped = '无法连接服务器（服务器离线，或代理规则未放行源站域名）';
    } else if (lower.contains('connection reset') ||
        lower.contains('connection aborted') ||
        lower.contains('connection closed') ||
        lower.contains('broken pipe')) {
      mapped = '连接被重置（网络或代理节点不稳定）';
    } else if (lower.contains('unsafe url') ||
        lower.contains('potentially unsafe')) {
      mapped = '播放列表分片被播放器拒绝（已自动改走本地代理，仍失败请换线路）';
    } else if (lower.contains('secure connection') ||
        lower.contains('certificate') ||
        lower.contains('ssl') ||
        lower.contains('tls')) {
      mapped = '安全连接失败（证书异常或被代理拦截）';
    } else if (lower.contains('http 401') || lower.contains('status 401')) {
      mapped = '登录已失效（401），请重新登录该源/服务器';
    } else if (lower.contains('http 403') || lower.contains('status 403')) {
      mapped = '服务器拒绝访问（403，链接可能已过期或需要登录/真人验证）';
    } else if (lower.contains('http 404') || lower.contains('status 404')) {
      mapped = '播放地址不存在（404，链接可能已过期）';
    } else if (lower.contains('http 502') ||
        lower.contains('http 503') ||
        lower.contains('http 504') ||
        lower.contains('bad gateway') ||
        lower.contains('service unavailable') ||
        lower.contains('gateway timeout')) {
      mapped = '服务器暂时不可用（网关错误，稍后重试）';
    } else if (lower.contains('unsupported') ||
        lower.contains('cannot parse') ||
        lower.contains('-11828') ||
        lower.contains('avfoundation')) {
      mapped = '视频格式或编码不受支持，可换线路或转码播放';
    }
    if (mapped != null) return mapped;
    // 未知系统报错：剥 PlatformException(VideoError, …, null, null)
    // 与 Failed to load video 前缀，保留内层原因便于排查。
    var inner = r;
    final m = RegExp(r'PlatformException\([^,]+,\s*(.+?)(?:,\s*null)*\)$')
        .firstMatch(inner);
    if (m != null) inner = m.group(1)!.trim();
    inner = inner
        .replaceFirst(RegExp(r'^Failed to load video:\s*'), '')
        .replaceFirst(RegExp(r'^SocketException:\s*'), '网络请求失败：');
    return inner.isEmpty ? '播放器报错' : inner;
  }

  String _cleanReason(String reason) {
    final r = _friendlyReason(reason);
    return r.length > 200 ? '${r.substring(0, 200)}…' : r;
  }

  /// 切集/切线路/初始时重置候选序号与失败记录。
  void _resetCandidateTracking(int total) {
    _candidateIndex = 1;
    _candidateTotal = total < 1 ? 1 : total;
    _candidateFailures.clear();
    _candidateSwitching = false;
    _playbackErrorShown = false;
    _playbackAutoRetries = 0;
    _lastAutoRetryPos = Duration.zero;
    _resetStallWatchdog();
  }

  void _resetStallWatchdog({Duration pos = Duration.zero}) {
    _lastProgressPos = pos;
    _lastProgressAt = DateTime.now();
  }

  /// 记录当前候选的失败原因（同序号重复失败只留最新一条）。
  void _recordCandidateFailure(String failingUrl, String reason) {
    final prefix = '候选$_candidateIndex ';
    _candidateFailures.removeWhere((f) => f.startsWith(prefix));
    _candidateFailures.add(
        '$prefix${_candidateKind(failingUrl)}：${_cleanReason(reason)}');
  }

  /// 全部候选失败的诊断文案：已试 x/y + 逐条原因 + 一句建议。
  String _buildCandidateError({String? suggestion}) {
    final tried = _candidateFailures.length;
    return '播放失败（已试 $tried/$_candidateTotal 条候选）\n'
        '${_candidateFailures.join('\n')}\n'
        '${suggestion ?? '建议：确认服务器在线、账号有播放权限且网络可达（代理规则放行服务器域名），仍失败可换一集重试，或在服务器端检查转码与云盘文件是否可读。'}';
  }

  bool _isCandidateHint(String? hint) =>
      hint != null &&
      (hint.startsWith('连接服务器') ||
          hint.startsWith('正在连接服务器') ||
          hint.contains('切换候选') ||
          hint.contains('正在自动重试') ||
          hint.startsWith('缓冲太久') ||
          hint.startsWith('播放卡死'));

  void _clearCandidateHint() {
    if (mounted && _isCandidateHint(_gestureHint)) _clearHint();
  }

  /// 取下一条备用候选：记当前失败、序号+1、提示带序号。
  /// 无备用返回 null。[_open] 内部递归切换与 _onTick 共用。
  ({String url, Map<String, String> headers})? _takeNextCandidate(
      String failingUrl, String reason,
      {String hintPrefix = '当前线路播不了'}) {
    if (_fallbacks.isEmpty) return null;
    _recordCandidateFailure(failingUrl, reason);
    final next = _fallbacks.first;
    _fallbacks = _fallbacks.sublist(1);
    _candidateIndex++;
    _bufferingSince = null;
    _resetStallWatchdog();
    if (mounted) {
      _hintTransient('切换候选 $_candidateIndex/$_candidateTotal'
          '（${_candidateKind(next.url)}）…');
    }
    return next;
  }

  /// 播放中失败/卡死时切备用候选（保进度）；防重复触发，
  /// _open 进行中不抢切（旧播放器的 tick 不消费新集候选）。
  bool _switchCandidateAfterPlaybackFailure(
      String reason, Duration pos, String hintPrefix) {
    if (_fallbacks.isEmpty ||
        _candidateSwitching ||
        _openDepth > 0 ||
        _inBackground ||
        _inForegroundGrace ||
        !mounted) {
      // 后台/回前台宽限内不切候选：已在播的流先等它自己
      // 恢复，真失败宽限过后 tick 还会再触发，不会漏判。
      return false;
    }
    final next =
        _takeNextCandidate(_url, reason, hintPrefix: hintPrefix);
    if (next == null) return false;
    _candidateSwitching = true;
    unawaited(_open(next.url, next.headers, seekTo: pos)
        .whenComplete(() {
      _candidateSwitching = false;
      _clearCandidateHint();
    }));
    return true;
  }

  /// 卡死看门狗：已初始化、正在播放、位置约 12 秒不推进
  /// （不只看 isBuffering，直放卡住不报错也切）且有备用则
  /// 切换保进度。暂停/seek/拖进度/PiP 中只重置基线不误切。
  bool _checkStallWatchdog(
      KernelVideoController v, Duration pos, Duration dur) {
    final now = DateTime.now();
    final canWatch = v.value.isInitialized &&
        v.value.isPlaying &&
        !v.value.hasError &&
        _fallbacks.isNotEmpty &&
        !_candidateSwitching &&
        _openDepth == 0 &&
        !_seeking &&
        _seekPreview == null &&
        !_pipActive &&
        !_inBackground &&
        !_inForegroundGrace &&
        _castDevice == null;
    if (!canWatch) {
      _lastProgressPos = pos;
      _lastProgressAt = now;
      return false;
    }
    final lastAt = _lastProgressAt;
    if (lastAt == null ||
        (pos - _lastProgressPos).abs() > const Duration(milliseconds: 300)) {
      _lastProgressPos = pos;
      _lastProgressAt = now;
      return false;
    }
    // 临近片尾位置不动交给自动下一集，不切候选
    if (dur > Duration.zero && dur - pos <= const Duration(seconds: 2)) {
      return false;
    }
    if (now.difference(lastAt) < const Duration(seconds: 12)) return false;
    return _switchCandidateAfterPlaybackFailure(
        '播放卡死（位置 12 秒未推进）', pos, '播放卡死');
  }

  /// 点续播胶囊：seek 到记忆位置（不跳片头），胶囊随即消失。
  void _tapResumeHint() {
    final sec = _resumeHintSec;
    if (sec == null) return;
    _resumeHintTimer?.cancel();
    setState(() => _resumeHintSec = null);
    _seekTo(Duration(seconds: sec));
    _armHideTimer();
  }

  // ---- 片段跳过（章节/手动标记/每剧秒数 + 胶囊）----

  /// 生效模式：本剧自动跳开关优先于全局模式（关=只出胶囊）。
  String get _skipMode {
    final auto = _skipProfile.autoSkip;
    if (auto != null) return auto ? 'auto' : 'capsule';
    return _controls.skipMode;
  }

  int get _effectiveIntroSec => _skipProfile.introSec ?? _skipIntro;
  int get _effectiveOutroSec => _skipProfile.outroSec ?? _skipOutro;

  EmbySkipSegment? _embySegment(String type) {
    for (final seg in _embySegments) {
      if (seg.type == type) return seg;
    }
    return null;
  }

  /// 片头终点（秒）：手动标记优先；否则章节片头终点与片头秒数取大者。
  int _effectiveIntroEndSec() {
    final mark = _skipProfile.introEndSec;
    if (mark != null && mark > 0) return mark;
    final chapterEnd = _embySegment('intro')?.endSec?.round() ?? 0;
    return chapterEnd > _effectiveIntroSec
        ? chapterEnd
        : _effectiveIntroSec;
  }

  /// 是否剧集类内容（可估算片头片尾）：多集上下文或集名像剧集。
  /// 电影/单集不估算，避免误跳。
  bool get _looksEpisodic {
    if (_hasContext &&
        widget.lines[_lineIdx].$2.length > 1) return true;
    return RegExp(r'第\s*\d+\s*[集话回]|S\d+\s*E\d+|EP?\s*\d+',
            caseSensitive: false)
        .hasMatch(_episode);
  }

  /// 同剧学习：本集拿到 Emby/Jellyfin 标记后记下片头终点与
  /// 片尾长度，后续集无标记时按学到的位置出提示。
  void _learnSkipSegments(List<EmbySkipSegment> segments) {
    var changed = false;
    for (final seg in segments) {
      if (seg.type == 'intro' && seg.endSec != null && seg.endSec! > 2) {
        final v = seg.endSec!.round();
        if (_skipProfile.learnedIntroEndSec != v) {
          _skipProfile.learnedIntroEndSec = v;
          changed = true;
        }
      }
      if (seg.type == 'credits' &&
          seg.endSec != null &&
          seg.endSec! > seg.startSec + 2) {
        final v = (seg.endSec! - seg.startSec).round();
        if (_skipProfile.learnedOutroLenSec != v) {
          _skipProfile.learnedOutroLenSec = v;
          changed = true;
        }
      }
    }
    if (changed) {
      unawaited(Store.saveSkipProfile(widget.title, _skipProfile));
    }
  }

  /// 当前时长下的可跳片段：[(key, 标签, 开始秒, 结束秒, 是否估算)]。
  /// 优先级：手动标记 > Emby 章节/片段标记 > 本剧/全局秒数 >
  /// 同剧学到的位置 > 剧集常见时长估算（动漫约 90 秒 OP/ED，
  /// 长剧片头约 75 秒、片尾约 60 秒）。估算片段只出手动提示、
  /// 永不自动跳，估错了不点即可；片尾终点可小于总时长
  /// （片尾后有彩蛋时跳到彩蛋，不切下一集）。
  List<(String, String, double, double, bool)> _skipSegments(double durSec) {
    if (durSec <= 0 || _skipMode == 'off' || !widget.record) return const [];
    final out = <(String, String, double, double, bool)>[];
    final canEstimate =
        _looksEpisodic && durSec >= 480 && durSec <= 4800;
    var introEnd = _effectiveIntroEndSec().toDouble();
    var introEstimated = false;
    if (introEnd <= 0 && _skipProfile.learnedIntroEndSec != null) {
      introEnd = _skipProfile.learnedIntroEndSec!.toDouble();
    }
    if (introEnd <= 0 && canEstimate) {
      introEnd = durSec <= 2100 ? 90 : 75;
      introEstimated = true;
    }
    final introStart = _skipProfile.introEndSec != null
        ? 0.0
        : (_embySegment('intro')?.startSec ?? 0.0);
    if (introEnd > introStart + 2 && introEnd < durSec - 5) {
      out.add(('intro', '跳过片头', introStart, introEnd, introEstimated));
    }
    double? creditsStart = _skipProfile.outroStartSec?.toDouble() ??
        _embySegment('credits')?.startSec;
    var creditsEnd = _embySegment('credits')?.endSec ?? durSec;
    var creditsEstimated = false;
    if (creditsStart == null && _effectiveOutroSec > 0) {
      creditsStart = durSec - _effectiveOutroSec;
      creditsEnd = durSec;
    }
    if (creditsStart == null && _skipProfile.learnedOutroLenSec != null) {
      creditsStart = durSec - _skipProfile.learnedOutroLenSec!;
      creditsEnd = durSec;
    }
    if (creditsStart == null && canEstimate) {
      creditsStart = durSec - (durSec <= 2100 ? 90 : 60);
      creditsEnd = durSec;
      creditsEstimated = true;
    }
    if (creditsStart != null &&
        creditsStart > 10 &&
        creditsEnd > creditsStart + 2 &&
        creditsEnd <= durSec + 1) {
      out.add(
          ('credits', '跳过片尾', creditsStart, creditsEnd, creditsEstimated));
    }
    return out;
  }

  (String, String, double, double, bool)? _activeSkipSegment() {
    final v = _video;
    if (v == null) return null;
    final pos = v.value.position.inMilliseconds / 1000.0;
    final dur = v.value.duration.inSeconds.toDouble();
    for (final seg in _skipSegments(dur)) {
      if (_dismissedSkipKeys.contains(seg.$1)) continue;
      if (pos >= seg.$3 && pos < seg.$4 - 0.5) return seg;
    }
    return null;
  }

  void _resetSkipState() {
    _skipCountdownTimer?.cancel();
    _sleepTimer?.cancel();
    _subTranslateGen++;
    _skipCountdownTimer = null;
    _skipCountdownLeft = null;
    _activeSkipKey = null;
    _skipPromptKey = null;
    _skipPromptShownAt = null;
    _skipPromptExpiredKeys.clear();
    _dismissedSkipKeys.clear();
    _cancelledSkipKeys.clear();
    _doneSkipKeys.clear();
  }

  /// 每帧检查是否进入可跳片段：自动模式起倒计时胶囊（可取消），
  /// 胶囊模式只显示手动按钮。已跳过/已取消的片段本集不再自动跳，
  /// 但手动按钮仍在（拖回去还能再跳）。
  /// 提示是否还在显示窗内：片头只在片段开始后 8 秒内触发、
  /// 片尾在片尾开始触发，触发后显示 6 秒自动消失。
  bool _skipPromptVisible((String, String, double, double, bool) seg) {
    if (_skipPromptExpiredKeys.contains(seg.$1)) return false;
    final shownAt = _skipPromptShownAt;
    if (_skipPromptKey != seg.$1 || shownAt == null) return false;
    return DateTime.now().difference(shownAt) <
        const Duration(seconds: 6);
  }

  (String, String, double, double, bool)? _visibleSkipSegment() {
    final seg = _activeSkipSegment();
    if (seg == null) return null;
    return _skipPromptVisible(seg) ? seg : null;
  }

  void _checkSkipSegment() {
    final seg = _activeSkipSegment();
    final pos = _video?.value.position.inMilliseconds != null
        ? _video!.value.position.inMilliseconds / 1000.0
        : 0.0;
    // 拖回片段之前：清过期标记，重新进入可再提示
    for (final key in _skipPromptExpiredKeys.toList()) {
      final dur = _video?.value.duration.inSeconds.toDouble() ?? 0;
      for (final s2 in _skipSegments(dur)) {
        if (s2.$1 == key && pos < s2.$3 - 1) {
          _skipPromptExpiredKeys.remove(key);
        }
      }
    }
    if (seg == null) {
      if (_activeSkipKey != null) {
        _activeSkipKey = null;
        _skipCountdownTimer?.cancel();
        _skipCountdownLeft = null;
      }
      if (_skipPromptKey != null) {
        _skipPromptKey = null;
        _skipPromptShownAt = null;
      }
      return;
    }
    // 提示触发窗：片头开始后 8 秒内 / 片尾开始后 6 秒内首次
    // 进入才出提示，显示 6 秒过期（_onTick 持续检查，过期后
    // 靠进度刷新重绘撤下）。
    if (_skipPromptKey != seg.$1 &&
        !_skipPromptExpiredKeys.contains(seg.$1)) {
      final triggerWindow = seg.$1 == 'intro' ? 8.0 : 6.0;
      if (pos < seg.$3 + triggerWindow) {
        _skipPromptKey = seg.$1;
        _skipPromptShownAt = DateTime.now();
      } else {
        _skipPromptExpiredKeys.add(seg.$1);
      }
    } else if (_skipPromptKey == seg.$1 && !_skipPromptVisible(seg)) {
      _skipPromptExpiredKeys.add(seg.$1);
      _skipPromptKey = null;
      _skipPromptShownAt = null;
    }
    // 同片段已在倒计时不重起；暂停时进入、之后播放也要能起倒计时
    if (_activeSkipKey == seg.$1 && _skipCountdownTimer != null) return;
    _activeSkipKey = seg.$1;
    _skipCountdownTimer?.cancel();
    _skipCountdownTimer = null;
    _skipCountdownLeft = null;
    final v = _video;
    if (_skipMode != 'auto' ||
        seg.$5 || // 估算片段只手动点跳，永不自动
        _doneSkipKeys.contains(seg.$1) ||
        _cancelledSkipKeys.contains(seg.$1) ||
        v == null ||
        !v.value.isPlaying ||
        _seekPreview != null) {
      return;
    }
    final remainInSeg =
        seg.$4 - v.value.position.inMilliseconds / 1000.0;
    var countdown = _controls.skipCountdownSec;
    if (countdown > remainInSeg - 1) {
      countdown = (remainInSeg - 1).floor();
    }
    if (countdown <= 0) {
      _doSkip(seg);
      return;
    }
    _skipCountdownLeft = countdown;
    _skipCountdownTimer =
        Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted || _activeSkipKey != seg.$1) {
        t.cancel();
        return;
      }
      // 暂停/拖进度时冻结倒计时，不在用户眼皮下跳走
      if (!(_video?.value.isPlaying ?? false) || _seekPreview != null) {
        return;
      }
      final left = (_skipCountdownLeft ?? 1) - 1;
      if (left <= 0) {
        t.cancel();
        _skipCountdownTimer = null;
        _skipCountdownLeft = null;
        final current = _activeSkipSegment();
        if (current != null && current.$1 == seg.$1) _doSkip(current);
      } else {
        setState(() => _skipCountdownLeft = left);
      }
    });
  }

  void _doSkip((String, String, double, double, bool) seg) {
    _skipCountdownTimer?.cancel();
    _skipCountdownTimer = null;
    _skipCountdownLeft = null;
    _activeSkipKey = null;
    _doneSkipKeys.add(seg.$1);
    final dur = _video?.value.duration.inSeconds.toDouble() ?? 0;
    // 片尾跳到片尾（或彩蛋前）：有下一集且终点在片尾才切集
    if (seg.$1 == 'credits' && seg.$4 >= dur - 5 && _hasNext) {
      _activeSkipKey = null;
      _playEpisode(_lineIdx, _epIdx + 1);
      return;
    }
    _seekTo(Duration(milliseconds: (seg.$4 * 1000).round()));
    if (_controls.promptSkip) _hint('${seg.$2} · ${_fmt(seg.$4.round())}');
    Future.delayed(const Duration(milliseconds: 900), _clearHint);
  }


  /// 当前位置所在章节名（拖动预览气泡用），无章节返回空。
  String _chapterNameAt(double sec) {
    var name = '';
    for (final c in _chapters) {
      if (c.startSec <= sec) {
        if (c.name.isNotEmpty) name = c.name;
      } else {
        break;
      }
    }
    return name;
  }

  Future<void> _saveSkipProfile() async {
    await Store.saveSkipProfile(widget.title, _skipProfile);
    if (mounted) setState(() {});
  }

  /// 跳过标记面板：手动标记片头结束/片尾开始（按剧记忆）、
  /// 本剧自动跳开关、本剧片头/片尾秒数、章节列表点跳。
  void _showSkipMarkSheet() {
    final v = _video;
    if (v == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final posSec = _video?.value.position.inSeconds ?? 0;
          final p = _skipProfile;
          void apply(void Function() change) {
            change();
            setSheet(() {});
            unawaited(_saveSkipProfile());
          }

          Widget stepper(String label, int? value, int globalValue,
              ValueChanged<int?> onChanged) {
            return Row(
              children: [
                Expanded(child: Text(label)),
                Text(value == null ? '跟随全局 $globalValue 秒' : '$value 秒',
                    style: const TextStyle(fontSize: 12)),
                IconButton(
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: () =>
                      onChanged(((value ?? globalValue) - 5).clamp(0, 600)),
                ),
                IconButton(
                  icon: const Icon(Icons.add_circle_outline),
                  onPressed: () =>
                      onChanged(((value ?? globalValue) + 5).clamp(0, 600)),
                ),
                if (value != null)
                  TextButton(
                      onPressed: () => onChanged(null),
                      child: const Text('跟随全局')),
              ],
            );
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('跳过标记 · ${widget.title}',
                      style: Theme.of(ctx).textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    '标记与秒数按剧记忆，本剧各集共用。'
                        '打开面板时进度 ${_fmt(posSec)}，标记取点击瞬间进度。',
                    style: const TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonal(
                        onPressed: () => apply(() => p.introEndSec =
                            _video?.value.position.inSeconds ?? posSec),
                        child: Text(p.introEndSec == null
                            ? '标记片头结束（当前）'
                            : '片头结束 ${_fmt(p.introEndSec!)} · 改到当前'),
                      ),
                      FilledButton.tonal(
                        onPressed: () => apply(() => p.outroStartSec =
                            _video?.value.position.inSeconds ?? posSec),
                        child: Text(p.outroStartSec == null
                            ? '标记片尾开始（当前）'
                            : '片尾开始 ${_fmt(p.outroStartSec!)} · 改到当前'),
                      ),
                      if (p.introEndSec != null || p.outroStartSec != null)
                        TextButton(
                          onPressed: () => apply(() {
                            p.introEndSec = null;
                            p.outroStartSec = null;
                          }),
                          child: const Text('清除标记'),
                        ),
                    ],
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('本剧自动跳过'),
                    subtitle: Text(p.autoSkip == null
                        ? '跟随全局模式（${_controls.skipMode == 'auto' ? '自动' : _controls.skipMode == 'capsule' ? '胶囊提示' : '关闭'}）'
                        : p.autoSkip!
                            ? '倒计时胶囊后自动跳，可取消'
                            : '只出胶囊，手动点跳'),
                    value: _skipMode == 'auto',
                    onChanged: (on) => apply(() => p.autoSkip = on),
                  ),
                  stepper('本剧片头秒数', p.introSec, _skipIntro,
                      (val) => apply(() => p.introSec = val)),
                  stepper('本剧片尾秒数', p.outroSec, _skipOutro,
                      (val) => apply(() => p.outroSec = val)),
                  if (_chapters.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    const Text('章节', style: TextStyle(fontSize: 12)),
                    const SizedBox(height: 4),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final c in _chapters)
                            ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Text(_fmt(c.startSec.round())),
                              title: Text(
                                  c.name.isEmpty ? '章节' : c.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis),
                              trailing: c.markerType.isEmpty ||
                                      c.markerType == 'Chapter'
                                  ? null
                                  : Text(c.markerType,
                                      style: const TextStyle(fontSize: 11)),
                              onTap: () {
                                Navigator.pop(ctx);
                                _seekTo(Duration(
                                    milliseconds:
                                        (c.startSec * 1000).round()));
                              },
                            ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 每帧回调：刷新进度条、片尾自动下一集、播完自动下一集。
  void _onTick() {
    final v = _video;
    if (v == null || !mounted) return;
    // py 后台释放判定：播放中（含 PiP）不释放 py 源
    PySpider.playbackActive = v.value.isPlaying || _pipActive;
    _syncPipPlayState(v);
    // 尺寸实时变化（竖屏短剧切横屏正片/旋转元数据晚到）跟随转屏
    final vs = v.value.size;
    if (vs.width > 0 &&
        vs.height > 0 &&
        (vs.width - _lastVideoSize.width).abs() > 2 &&
        (vs.height - _lastVideoSize.height).abs() > 2) {
      final wasPortrait = _lastVideoSize.height > _lastVideoSize.width;
      final isPortrait = vs.height > vs.width;
      _lastVideoSize = vs;
      if (wasPortrait != isPortrait) unawaited(_applyVideoAspect(vs));
    }
    final pos = v.value.position;
    final dur = v.value.duration;
    // 播放中报错：有备用候选自动切换保进度（防重复触发），
    // 无备用才报错并带 errorDescription 与逐条诊断。
    if (v.value.hasError) {
      // 后台/回前台宽限内的报错先不处置：多半是切后台时
      // 纹理/会话被系统回收的瞬时错误，等宽限结束复检，
      // 还在报错才走重试/切候选/报错页。
      if (_inBackground || _inForegroundGrace) return;
      if (_openDepth > 0 || _candidateSwitching || _autoRetrying) return;
      final reason = v.value.errorDescription ?? '播放器报错';
      // AV1 系统内核解不了（编码已知或原因明确）：先切 MPV，
      // 不拿网络重试/切候选浪费一轮。
      if (_maybeSwitchMpvForAv1(reason: reason, pos: pos)) return;
      // 播放中网络类偶发断连：同地址保进度自动重开（断连 2 次、
      // 超时 1 次）再考虑切候选/报错，手动重试能播的不用手动。
      // 位置比上次重试推进 30 秒以上视为已恢复，计数清零；
      // autoRetry 传满值关掉 _open 内部重试，预算只由这里管，
      // 防两层重试叠加成九次重开。
      if (pos - _lastAutoRetryPos > const Duration(seconds: 30)) {
        _playbackAutoRetries = 0;
      }
      final retryLimit = _isTimeoutError(reason) ? 1 : 2;
      if (_castDevice == null &&
          _playbackAutoRetries < retryLimit &&
          _isTransientNetworkError(reason)) {
        _playbackAutoRetries++;
        _lastAutoRetryPos = pos;
        _autoRetrying = true;
        _hint('网络偶发中断，正在自动重试'
            '（$_playbackAutoRetries/$retryLimit）…');
        final retryUrl = _url;
        final retryHeaders = _headers;
        unawaited(() async {
          await Future<void>.delayed(
              Duration(milliseconds: 700 * _playbackAutoRetries));
          if (mounted) {
            await _open(retryUrl, retryHeaders,
                seekTo: pos, autoRetry: 2);
          }
        }()
            .whenComplete(() {
          _autoRetrying = false;
          _clearCandidateHint();
        }));
        return;
      }
      if (_switchCandidateAfterPlaybackFailure(
          reason, pos, '当前线路播放出错')) {
        return;
      }
      if (!_playbackErrorShown) {
        _playbackErrorShown = true;
        _recordCandidateFailure(_url, reason);
        setState(() => _error = _buildCandidateError(
            suggestion: _formatSuggestion(_url, reason)));
      }
      return;
    }
    // 黑屏看门狗：进度在走、时长正常，但视频尺寸为 0
    // （HEVC/10bit 直放解不出画面、只有音频轨）持续 4 秒，
    // 自动切转码候选保进度；无备用只提示一次不假装在播。
    final noPicture = v.value.isInitialized &&
        v.value.isPlaying &&
        !_inBackground &&
        !_inForegroundGrace &&
        dur > Duration.zero &&
        (v.value.size.width <= 0 || v.value.size.height <= 0);
    if (noPicture && _openDepth == 0 && !_candidateSwitching) {
      _blackSince ??= DateTime.now();
      if (DateTime.now().difference(_blackSince!) >=
          const Duration(seconds: 4)) {
        _blackSince = null;
        // AV1 黑屏（只有声音没画面）先切 MPV 同地址保进度，
        // 切候选是换地址、编码问题换地址也解决不了。
        if (_maybeSwitchMpvForAv1(
            reason: '黑屏（进度在走但无画面）', pos: pos)) {
          return;
        }
        if (_switchCandidateAfterPlaybackFailure(
            '黑屏（进度在走但无画面）', pos, '画面未出图')) {
          return;
        }
        if (!_blackHintShown) {
          _blackHintShown = true;
          _hint('画面未出图（编码不兼容），可换线路或转码播放');
        }
      }
    } else {
      _blackSince = null;
    }
    // seek 生效校验：拖动后 12 秒位置仍远离目标且在播放
    // （转码 seek 落点失效/直放不支持 seek），切候选到目标处。
    final seekTarget = _seekTargetCheck;
    if (seekTarget != null && _seekCheckAt != null) {
      if ((pos - seekTarget).abs() <= const Duration(seconds: 3)) {
        _seekTargetCheck = null;
        _seekCheckAt = null;
      } else if (v.value.isPlaying &&
          !_inBackground &&
          !_inForegroundGrace &&
          !v.value.isBuffering &&
          DateTime.now().difference(_seekCheckAt!) >=
              const Duration(seconds: 12)) {
        _seekTargetCheck = null;
        _seekCheckAt = null;
        if (_switchCandidateAfterPlaybackFailure(
            'seek 未生效（位置未到达目标）', seekTarget, '拖动进度无效')) {
          return;
        }
      }
    }
    // 卡死看门狗：位置长时间不推进自动切备用（保进度）
    if (_checkStallWatchdog(v, pos, dur)) return;
    // 片段跳过：进片头/片尾区间出胶囊（自动模式倒计时可取消）。
    // 旧版「片尾秒数到点直接下一集」并入此逻辑（合成片尾片段），
    // 胶囊/关闭模式下不自动切集，只在真正播完时切。
    _checkSkipSegment();
    if (_hasNext && !_autoNextFired && dur > Duration.zero) {
      final remain = dur - pos;
      if (remain <= const Duration(milliseconds: 500)) {
        _autoNextFired = true;
        _playEpisode(_lineIdx, _epIdx + 1);
        return;
      }
    }
    // seek 指示：缓冲结束且位置已到目标附近才撤，避免刚发出
    // seek（isBuffering 还没翻真）指示一闪就没、画面没动像卡死
    if (_seeking &&
        !v.value.isBuffering &&
        (_seekTargetCheck == null ||
            (pos - _seekTargetCheck!).abs() <=
                const Duration(seconds: 5) ||
            (_seekCheckAt != null &&
                DateTime.now().difference(_seekCheckAt!) >
                    const Duration(seconds: 12)))) {
      _seeking = false;
    }
    // 网盘限速提示：持续缓冲超 8 秒提示一次，60 秒内不重复
    if (v.value.isBuffering && v.value.isPlaying) {
      _bufferingSince ??= DateTime.now();
      final since = _bufferingSince!;
      final lastHint = _lastNetLimitHintAt;
      if (_controls.promptNetLimit &&
          DateTime.now().difference(since) > const Duration(seconds: 8) &&
          (lastHint == null ||
              DateTime.now().difference(lastHint) >
                  const Duration(seconds: 60))) {
        _lastNetLimitHintAt = DateTime.now();
        _hint('缓冲较久，可能被限速或网络较慢，可换线路/清晰度试试');
        Future.delayed(const Duration(seconds: 3), _clearHint);
      }
      // 缓冲卡死由 _checkStallWatchdog 按位置不推进约 12 秒
      // 切换备用候选（不只看 isBuffering），这里只做限速提示。
    } else {
      _bufferingSince = null;
    }
    // 进度条刷新：控制栏可见或拖动中才重绘，省电
    if (_showControls ||
        _seekPreview != null ||
        _seeking ||
        _activeSkipKey != null ||
        _skipPromptKey != null) {
      setState(() {});
    }
  }

  /// 备好 PiP 原生播放器（在途去重：起播自动 setup 与
  /// PiP 接播显式 setup 同一地址只跑一次，不双重 initialize）。
  Future<void> _setupPip(
      String playUrl, String rawUrl, Map<String, String> headers,
      {bool isRemux = false}) {
    final flying = _pipSetupFuture;
    if (flying != null && _pipSetupUrl == rawUrl) return flying;
    final future =
        _setupPipInner(playUrl, rawUrl, headers, isRemux: isRemux);
    _pipSetupFuture = future;
    _pipSetupUrl = rawUrl;
    return future.whenComplete(() {
      if (identical(_pipSetupFuture, future)) {
        _pipSetupFuture = null;
        _pipSetupUrl = null;
      }
    });
  }

  /// 备好 PiP 原生播放器：地址经本地代理带 headers（原生播放器
  /// 带不了 Referer 等头），本地文件直接给 file://。
  Future<void> _setupPipInner(
      String playUrl, String rawUrl, Map<String, String> headers,
      {bool isRemux = false}) async {
    if (!_pipEnabled) return;
    if (!Platform.isIOS && !Platform.isAndroid) return;
    if (_pipSourceUrl == rawUrl && _pipReady) return;
    try {
      if (!_pipSupported) {
        _pipSupported = await _pip.isPipSupported();
        if (!_pipSupported) return;
        _pipSub ??= _pip.onPipEvent.listen(_onPipEvent);
      }
      // 无 headers 且主播放器走直连时，原生播放器也直连原地址：
      // 一律喂 127.0.0.1 本地代理，iOS ATS/本地网络限制会让
      // 原生 AVPlayer 拉不到流、PiP 永远起不来（Build #27 实测
      // 退出无 PiP 的主因之一）。只有带 headers 或主播放器已在
      // 走去广告代理时才经代理。
      // 重封装 playlist 直接给 PiP；计量代理地址经
      // wrapForExternalPlayer 改写 meter=0，第二路不计网速。
      final pipUrl = rawUrl.startsWith('file://')
          ? rawUrl
          : isRemux
              ? playUrl
              : (headers.isEmpty && !playUrl.startsWith('http://127.0.0.1:'))
                  ? playUrl
                  : await HlsProxy.wrapForExternalPlayer(playUrl, headers);
      await _pip.initialize(pipUrl);
      // 立刻暂停待命：原生播放器 initialize 可能自动出声，
      // 与主播放器叠成双路声音。真进 PiP 时 _startPip 再 play。
      await _pip.pause();
      // 显式开/关自动 PiP（不靠插件默认值）：iOS 按设置开关，
      // Android 自动 PiP 显示 Activity 界面而非视频，只手动进。
      await _pip.setAutoPipEnabled(Platform.isIOS && _pipEnabled);
      final v = _video;
      final pos = v?.value.position;
      if (pos != null && pos > Duration.zero) await _pip.seekTo(pos);
      // 待命必须暂停：插件并不会静默待命，play 待命会与主
      // 播放器双路出声（实测重复声音主因）。自动 PiP 改由
      // 切后台时 _startPip 先 play 再 start 触发。
      await _pip.pause();
      _lastMainPlaying = v?.value.isPlaying;
      _pipSourceUrl = rawUrl;
      _pipPlayUrl = playUrl;
      _pipRawUrl = rawUrl;
      _pipHeaders = headers;
      _pipIsRemux = isRemux;
      _pipReady = true;
      if (mounted) setState(() {});
    } catch (_) {
      _pipReady = false;
    }
  }

  /// 漂移对齐：原生位置与主播放器差超 3 秒才 seek。
  Future<void> _syncPipDrift(KernelVideoController v) async {
    try {
      final pipPos = await _pip.getPosition();
      if ((pipPos - v.value.position).abs() > const Duration(seconds: 3)) {
        await _pip.seekTo(v.value.position);
      }
    } catch (_) {}
  }

  /// 主播放器播放/暂停切换时同步原生播放器（插件文档的同步模型）。
  void _syncPipPlayState(KernelVideoController v) {
    // 待命期不同步播放态：同步 play 会让原生播放器与主播放器
    // 双路出声。PiP 激活时主播放器已暂停，也无需同步。
    _lastMainPlaying = v.value.isPlaying;
  }

  /// 切后台（上滑回桌面/切 App）时主动进 PiP，不只靠插件的
  /// willResignActive 自动触发——插件自动触发对暂停态/未就绪
  /// 的原生播放器静默失败，Dart 侧在 inactive 时补一脚。
  DateTime? _backgroundedAt; // 进后台时刻，回前台判定是否需重同步

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 点关闭真退出途中生命周期变化不算切后台，绝不误进 PiP
    if (_exiting) return;
    if (state == AppLifecycleState.resumed) {
      final bg = _backgroundedAt;
      _backgroundedAt = null;
      _inBackground = false;
      // 回前台宽限 8 秒：PiP 交接/重同步 seek 期间位置可能
      // 不推进，看门狗基线随 tick 滚动重置，宽限内不判卡死
      // 不切候选；位置恢复推进后基线自然接上。
      _foregroundGraceUntil =
          DateTime.now().add(const Duration(seconds: 8));
      // 宽限结束主动复检一次：错误/停滞状态静止时没有新
      // tick，不复检会一直停在宽限前的状态没人处置。
      _foregroundGraceTimer?.cancel();
      _foregroundGraceTimer =
          Timer(const Duration(milliseconds: 8500), () {
        if (mounted && !_inBackground) _onTick();
      });
      _lastProgressAt = DateTime.now();
      _lastProgressPos = _video?.value.position ?? _lastProgressPos;
      _blackSince = null;
      _bufferingSince = null;
      // seek 校验顺延一个宽限期，别拿后台时长判 seek 失效
      if (_seekCheckAt != null) _seekCheckAt = DateTime.now();
      final v = _video;
      // 非 PiP 路径（PiP 关/没起来，主播放器后台继续出声）：
      // 回前台画面积压旧帧卡 2-3 秒，做一次视频重同步。
      // PiP 路径由 restoreUI 的 seek+play 交接，不重复做。
      if (bg != null &&
          DateTime.now().difference(bg) > const Duration(seconds: 1) &&
          !_pipActive &&
          !_pipStarting &&
          v != null &&
          v.value.isPlaying) {
        unawaited(v.resyncAfterForeground());
      }
      return;
    }
    if (state != AppLifecycleState.inactive &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden) {
      return;
    }
    _backgroundedAt ??= DateTime.now();
    // 后台期间暂停一切看门狗计时：基线冻结在进后台时刻，
    // 回前台由宽限期滚动重置，不把后台时长算成停滞。
    _inBackground = true;
    _blackSince = null;
    _bufferingSince = null;
    final v = _video;
    // Emby 延迟 PiP 未 ready 也能触发：_startPip 会先 setup 再 start
    if (!_pipCanStart ||
        _pipActive ||
        _pipStarting ||
        v == null ||
        !v.value.isPlaying) {
      return;
    }
    unawaited(_startPip());
  }

  /// 窗口尺寸变化（旋转完成/分屏等）：_landscape 以实际
  /// 尺寸为准同步，物理旋转跟随、手动转屏按钮图标都不再
  /// 和真实方向脱节；MediaQuery/LayoutBuilder 本就会重排，
  /// 这里只纠正状态位。
  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    final landscape = _viewIsLandscape;
    if (mounted && landscape != _landscape) {
      setState(() => _landscape = landscape);
    }
  }

  /// 关闭/返回/左滑 = 真退出：停播、关 PiP、回上一页，
  /// 不自动进画中画。只有主动点 PiP 按钮、或切后台（设置
  /// 开启时）才进小窗。pop 前先把方向恢复竖屏并等窗口
  /// 尺寸变到位，详情页不再按横屏尺寸拉伸。
  Future<void> _exitPlayer() async {
    if (_exiting) return;
    _exiting = true;
    _save();
    _stopPipWatch();
    // 先停主播放器，退出动画期间不出声
    try {
      await _video?.pause();
    } catch (_) {}
    // 关自动 PiP 防 pop/生命周期变化误触发；在 PiP 中或
    // PiP 启动中一并停掉小窗。未 setup 过原生播放器则跳过。
    if (_pipSupported || _pipReady || _pipActive || _pipStarting) {
      try {
        await _pip.setAutoPipEnabled(false);
      } catch (_) {}
      if (_pipActive || _pipStarting) {
        try {
          await _pip.stopPiP();
        } catch (_) {}
      }
      try {
        await _pip.pause();
      } catch (_) {}
    }
    _pipActive = false;
    _pipStarting = false;
    if (!mounted) return;
    await _restoreOrientationForExit();
    if (!mounted) return;
    _allowPop = true;
    Navigator.pop(context);
  }

  /// 左边缘（24dp 内）起手右滑返回：播放中手势层与加载中/
  /// 报错页共用。加载中（_video 还没建出来）旧版只有左上角
  /// 返回按钮、没有手势层，PopScope 又拦了系统边缘返回，
  /// 左滑完全没反应。锁定状态不返回，防误触退出。
  bool _edgeBackStart(double dx) {
    _edgeBackDrag = !_locked && _pointers.length <= 1 && dx <= 24;
    _edgeBackDx = 0;
    return _edgeBackDrag;
  }

  void _edgeBackUpdate(DragUpdateDetails d) {
    _edgeBackDx += d.delta.dx;
  }

  void _edgeBackEnd(DragEndDetails d) {
    final vx = d.velocity.pixelsPerSecond.dx;
    _edgeBackDrag = false;
    // 右滑超过 70dp，或快速右甩（>24dp 且 >350dp/s）即返回，
    // 走与返回按钮相同的真退出路径（不进画中画；加载中无视频
    // 直接 pop，后台解析靠 mounted 检查收尾不回填）。
    if (_edgeBackDx > 70 || (_edgeBackDx > 24 && vx > 350)) {
      unawaited(_exitPlayer());
    }
    _edgeBackDx = 0;
  }

  void _edgeBackCancel() {
    _edgeBackDrag = false;
    _edgeBackDx = 0;
  }

  /// 给加载中/报错页套左边缘右滑返回（translucent 不挡
  /// 返回/重试按钮的点按，横滑才接管）。
  Widget _withEdgeBack(Widget child) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (d) => _edgeBackStart(d.localPosition.dx),
      onHorizontalDragUpdate: (d) {
        if (_edgeBackDrag) _edgeBackUpdate(d);
      },
      onHorizontalDragEnd: (d) {
        if (_edgeBackDrag) _edgeBackEnd(d);
      },
      onHorizontalDragCancel: _edgeBackCancel,
      child: child,
    );
  }

  /// PiP 集终看门狗：小窗播放时主播放器暂停，自动下一集
  /// 的位置判定走不到这里。每秒轮询原生播放器位置，
  /// 到集终（或片尾跳过点）触发接播下一集并更新 PiP 地址。
  void _startPipWatch() {
    _pipWatchTimer?.cancel();
    _pipLastPos = _video?.value.position ?? Duration.zero;
    _pipLastAdvanceAt = DateTime.now();
    _pipWatchTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_pipWatchTick());
    });
  }

  void _stopPipWatch() {
    _pipWatchTimer?.cancel();
    _pipWatchTimer = null;
  }

  Future<void> _pipWatchTick() async {
    if (!_pipActive ||
        _pipSwitchingEpisode ||
        _pipNextFired ||
        !_hasNext ||
        !mounted) {
      return;
    }
    final dur = _video?.value.duration ?? Duration.zero;
    if (dur <= Duration.zero) return;
    final Duration pos;
    try {
      pos = await _pip.getPosition();
    } catch (_) {
      return;
    }
    if (!_pipActive || !mounted || _pipNextFired) return;
    final now = DateTime.now();
    if (pos > _pipLastPos + const Duration(milliseconds: 200)) {
      _pipLastPos = pos;
      _pipLastAdvanceAt = now;
    }
    // 插件拿不到小窗播放/暂停态：以位置是否在推进近似判定，
    // 用户在小窗暂停时不抢着接播（冻结集终在下面单独判）。
    final recentlyAdvanced = _pipLastAdvanceAt != null &&
        now.difference(_pipLastAdvanceAt!) <=
            const Duration(seconds: 3);
    // 片尾跳过（自动模式）：与前台口径一致，终点在片尾才切集；
    // 用户取消/已跳过的片段不抢。
    if (_skipMode == 'auto' && recentlyAdvanced) {
      for (final seg in _skipSegments(dur.inSeconds.toDouble())) {
        if (seg.$1 != 'credits') continue;
        if (_cancelledSkipKeys.contains(seg.$1) ||
            _doneSkipKeys.contains(seg.$1) ||
            _dismissedSkipKeys.contains(seg.$1)) {
          continue;
        }
        final posSec = pos.inMilliseconds / 1000.0;
        if (posSec >= seg.$3 && seg.$4 >= dur.inSeconds - 5) {
          _pipNextFired = true;
          unawaited(_playNextInPip());
          return;
        }
      }
    }
    final remain = dur - pos;
    final ended =
        remain <= const Duration(seconds: 1) && recentlyAdvanced;
    // 原生播放器停在最后一帧、位置差几秒不到时长就冻结：
    // 临近集终且位置 4 秒不推进也判集终（暂停在最后 2 秒
    // 内会被接播，与播完自动下一集口径一致）。
    final frozenNearEnd = remain <= const Duration(seconds: 2) &&
        pos > const Duration(seconds: 10) &&
        _pipLastAdvanceAt != null &&
        now.difference(_pipLastAdvanceAt!) >=
            const Duration(seconds: 4);
    if (ended || frozenNearEnd) {
      _pipNextFired = true;
      unawaited(_playNextInPip());
    }
  }

  /// PiP 中接播下一集：走正常切集解析/起播（主播放器暂停
  /// 待命），再把新集地址喂给原生播放器并在小窗继续播。
  Future<void> _playNextInPip() async {
    if (_pipSwitchingEpisode || !_hasNext || !mounted) return;
    _pipSwitchingEpisode = true;
    try {
      await _playEpisode(_lineIdx, _epIdx + 1);
      if (!mounted || !_pipActive) return;
      if (_error != null) {
        // 下一集解析/起播全失败：小窗停在上一集集终，
        // 不反复触发；回前台后播放页有报错可重试。
        return;
      }
      // 更新 PiP 地址到新集（Emby/软内核起播时没 setup，
      // 这里显式 setup；普通源起播已 setup 则去重直接过）。
      if (!_pipReadyForCurrent && _pipRawUrl != null) {
        await _setupPip(_pipPlayUrl ?? _url, _pipRawUrl!, _pipHeaders,
                isRemux: _pipIsRemux)
            .timeout(const Duration(seconds: 8));
      }
      if (!mounted || !_pipActive) return;
      // 对齐到主播放器位置（已含跳片头），小窗继续出声；
      // 主播放器保持暂停，只一路声音。
      final pos = _video?.value.position ?? Duration.zero;
      await _video?.pause();
      await _pip.seekTo(pos);
      await _pip.play();
      _wasPlayingBeforePip = true;
      _pipLastPos = pos;
      _pipLastAdvanceAt = DateTime.now();
    } catch (_) {
      // 接播失败不崩小窗；_pipNextFired 已置位不循环重试。
    } finally {
      _pipSwitchingEpisode = false;
    }
  }

  void _onPipEvent(PipEvent event) {
    final v = _video;
    if (event == PipEvent.willStart) {
      // 关闭途中迟到的 willStart：立刻停小窗，不接管播放
      if (_exiting) {
        _pipActive = false;
        _pipStarting = false;
        unawaited(_pip.stopPiP().catchError((_) {}));
        unawaited(_pip.pause().catchError((_) {}));
        return;
      }
      _pipActive = true;
      PySpider.playbackActive = true;
      _startPipWatch();
      // _startPip 已记录播放态并停主播放器，别被暂停态覆盖
      if (!_pipStarting) {
        _wasPlayingBeforePip = v?.value.isPlaying ?? false;
      }
      _pipStarting = false;
      // 原生播放器接管：先停主播放器再对齐出声，只一路声音
      if (v != null) {
        final pos = v.value.position;
        v.pause();
        unawaited(() async {
          try {
            await _pip.seekTo(pos);
            await _pip.play();
          } catch (_) {}
        }());
      }
    } else if (event == PipEvent.restoreUI || event == PipEvent.didStop) {
      // 真退出关 PiP 触发的 didStop 不恢复主播放器
      if (_exiting) {
        _pipActive = false;
        _pipStarting = false;
        _stopPipWatch();
        return;
      }
      _pipActive = false;
      _pipStarting = false;
      _stopPipWatch();
      unawaited(() async {
        try {
          final pos = await _pip.getPosition();
          // 停小窗与主播放器恢复并行，不串行等平台通道往返；
          // 旧版 getPosition→pause→seek→play 四段串行，
          // 回前台画面要等全部走完才动，卡顿 2-3 秒。
          unawaited(_pip.pause().catchError((_) {}));
          if (v != null && mounted) {
            // 漂移小（刚切出去就回来）不 seek：seek 本身要
            // 重新解关键帧，是画面卡顿来源；直接 play 续上。
            final drift = (pos - v.value.position).abs();
            if (drift > const Duration(seconds: 1)) {
              if (v.kernel == PlayerKernel.mpv) {
                // MPV seek 与 play 命令在内核内按序执行，不等
                // seek 完成回调再 play，声音画面一起起。
                unawaited(v.seekTo(pos).catchError((_) {}));
              } else {
                // 系统内核 seek 异步完成，先 play 会在旧位置
                // 出一小段声，等 seek 落地再 play。
                await v.seekTo(pos);
              }
            }
            if (_wasPlayingBeforePip) await v.play();
          }
        } catch (_) {}
      }());
      _save();
    }
  }

  Future<void> _startPip() async {
    final v = _video;
    if (_exiting ||
        !_pipCanStart ||
        v == null ||
        _pipActive ||
        _pipStarting) {
      return;
    }
    _pipStarting = true;
    _wasPlayingBeforePip = v.value.isPlaying;
    try {
      // Emby 延迟 PiP（或切集后源已变）：需要时才 setup，
      // setup 内部会按主播放器位置/播放态对齐原生播放器。
      if (!_pipReadyForCurrent) {
        await _setupPip(_pipPlayUrl ?? _url, _pipRawUrl!, _pipHeaders,
                isRemux: _pipIsRemux)
            .timeout(const Duration(seconds: 8));
        if (!_pipReadyForCurrent) {
          throw Exception('PiP 原生播放器初始化失败');
        }
      }
      await _pip.seekTo(v.value.position);
      // 先停主播放器再让原生播放器出声，全程只一路声音
      await v.pause();
      await _pip.play(); // 暂停态的原生播放器 iOS 不给进 PiP
      await _pip.startPiP();
      // willStart 到达后清 _pipStarting；迟迟不到（启动被系统
      // 拒绝）也要释放标记，否则之后再也触发不了。
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!_pipActive) _pipStarting = false;
      });
    } catch (e) {
      _pipStarting = false;
      // PiP 没起来：停原生、恢复主播放器，不留双路/无声
      unawaited(_pip.pause().catchError((_) {}));
      if (_wasPlayingBeforePip && mounted) unawaited(v.play());
      if (mounted) _hint('画中画启动失败');
    }
  }

  /// 解析超时：有备用线路 9 秒判死自动试下一线路；只有
  /// 一条线路给 12 秒（切了也没下一条）。不再干等 30 秒+。
  static const _resolveTimeout = Duration(seconds: 9);
  static const _resolveTimeoutSingle = Duration(seconds: 12);

  Future<void> _playEpisode(int lineIdx, int epIdx) async {
    if (!_hasContext || _switching) return;
    final eps = widget.lines[lineIdx].$2;
    if (epIdx < 0 || epIdx >= eps.length) return;
    _save();
    await _resolveAndOpen(lineIdx, epIdx);
  }

  /// 解析并起播：当前线路优先，解析超时/失败（或起播失败）
  /// 自动试其余线路的同集（按集名对齐，找不到按序号钳制）；
  /// 全失败在播放页报错并可重试。fallbackResolver（Emby，
  /// lines 是季不是线路）只试当前季，候选链内部自动切换。
  Future<void> _resolveAndOpen(int lineIdx, int epIdx,
      {bool initial = false}) async {
    if (!_hasContext) return;
    final targetEps = widget.lines[lineIdx].$2;
    if (targetEps.isEmpty) return;
    final targetEpName =
        targetEps[epIdx.clamp(0, targetEps.length - 1)].$1;
    final order = widget.fallbackResolver != null
        ? [lineIdx]
        : [
            lineIdx,
            for (var i = 0; i < widget.lines.length; i++)
              if (i != lineIdx) i,
          ];
    _cacheFallbackTried = false;
    if (mounted) {
      setState(() {
        _switching = true;
        _error = null;
      });
    }
    final failures = <String>[];
    for (var oi = 0; oi < order.length; oi++) {
      final li = order[oi];
      final (line, eps) = widget.lines[li];
      if (eps.isEmpty) continue;
      var ei = eps.indexWhere((e) => e.$1 == targetEpName);
      if (ei < 0) ei = epIdx.clamp(0, eps.length - 1);
      final (epName, rawUrl) = eps[ei];
      if (mounted) {
        _hint(oi == 0
            ? '正在解析「$line」$epName…'
            : '正在试下一线路「$line」…');
      }
      late ({String url, Map<String, String> headers}) main;
      var fallbacks = const <({String url, Map<String, String> headers})>[];
      var resolved = false;
      // 解析遇网络类偶发错误（断连/重置等快速失败）同线路
      // 自动重试 1 次再换线路；解析超时已等满 12–15 秒，
      // 不重试直接换下一线路。
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          if (widget.fallbackResolver != null) {
            // 返回含主地址的全部候选（第一条为主、其余备用），
            // 不再调 resolver 重复拉 PlaybackInfo。
            final cands = await widget
                .fallbackResolver!(line, epName, rawUrl)
                .timeout(const Duration(seconds: 15),
                    onTimeout: () =>
                        throw Exception('解析超时（15 秒），服务器响应太慢'));
            if (cands.isEmpty) throw Exception('服务器没有返回可播放地址');
            main = cands.first;
            fallbacks = cands.skip(1).toList();
          } else {
            final resolveTimeout =
                order.length > 1 ? _resolveTimeout : _resolveTimeoutSingle;
            final r = await widget.resolver!(line, epName, rawUrl).timeout(
                resolveTimeout,
                onTimeout: () => throw Exception(
                    '解析超时（${resolveTimeout.inSeconds} 秒），源站响应太慢'));
            if (r == null) throw Exception('播放页无直链（源可能失效）');
            main = r;
          }
          resolved = true;
        } catch (e) {
          if (attempt == 0 &&
              mounted &&
              !_isTimeoutError('$e') &&
              _isTransientNetworkError('$e')) {
            _hint('网络偶发中断，正在重新解析「$line」…');
            await Future<void>.delayed(
                const Duration(milliseconds: 300));
            if (!mounted) return;
            continue;
          }
          failures.add('「$line」${_cleanReason('$e')}');
          if (!mounted) return;
          if (oi + 1 < order.length) {
            _hint('「$line」解析失败，正在试下一线路…');
          }
        }
        break;
      }
      if (!resolved) continue;
      if (!mounted) return;
      setState(() {
        _lineIdx = li;
        _epIdx = ei;
        _episode = epName;
        _qualities = [];
        _qualityLabel = null;
        if (!initial) {
          _danmakuItems = const [];
          _danmakuCandidates = const [];
          _danmakuMatched = '';
          _danmakuReason = '';
        }
        // 上一集章节/跳过状态先清，免得切换间隙胶囊串集
        _chapters = const [];
        _embySegments = const [];
        _resetSkipState();
      });
      // 切集/切线路重置候选序号与失败记录
      _fallbacks = fallbacks;
      _allCandidates = [main, ...fallbacks];
      _resetCandidateTracking(1 + fallbacks.length);
      if (!initial) unawaited(_loadDanmaku());
      // 解析出的地址精确命中缓存：优先播缓存（同内容省流量）
      final fromCache = await _openFromCacheIfExact(main.url,
          resume: initial && widget.record, applySkipIntro: true);
      if (!fromCache) {
        await _open(main.url, main.headers,
            resume: initial && widget.record, applySkipIntro: true);
      }
      if (!mounted) return;
      if (_error == null) {
        setState(() => _switching = false);
        _prefetchNextEpisode(li, ei);
        if (oi > 0) {
          _hint('已切换到线路「$line」');
          Future.delayed(const Duration(seconds: 2), () {
            if (mounted && _gestureHint == '已切换到线路「$line」') {
              _clearHint();
            }
          });
        } else if (_gestureHint?.startsWith('正在解析') ?? false) {
          _clearHint();
        }
        return;
      }
      // 起播失败：还有其他线路就继续试（Emby 不跨季）
      failures.add('「$line」${_cleanReason(_error!)}');
      if (oi + 1 < order.length) {
        setState(() => _error = null);
        _hint('「$line」播放失败，正在试下一线路…');
        continue;
      }
    }
    if (!mounted) return;
    // 解析全失败（源被删/失效）：本集有缓存就改播缓存，
    // 不把用户晾在报错页。
    final cacheEntry = await Offline.videoEntryFor(
        title: widget.title, episode: targetEpName);
    if (cacheEntry != null && mounted && !_cacheFallbackTried) {
      _cacheFallbackTried = true;
      setState(() {
        _lineIdx = lineIdx;
        _epIdx = epIdx.clamp(0, targetEps.length - 1);
        _episode = targetEpName;
        _switching = false;
        _error = null;
      });
      if (cacheEntry.originUrl.isNotEmpty) {
        _historyUrlOverride = cacheEntry.originUrl;
      }
      if (cacheEntry.sourceName.isNotEmpty) {
        _historySourceName = cacheEntry.sourceName;
      }
      _hint('源已失效，已改播离线缓存');
      await _open(Offline.playableUri(cacheEntry), const {},
          resume: initial && widget.record, applySkipIntro: true);
      if (mounted && _error == null) {
        _prefetchNextEpisode(_lineIdx, _epIdx);
        return;
      }
      if (!mounted) return;
    }
    final summary = failures.isEmpty
        ? '播放地址解析失败'
        : '播放失败（已试 ${failures.length} 条线路，网络类错误已自动重试）'
            '\n${failures.join('\n')}'
            '\n建议：检查网络或代理节点后点重试，或换一集/换线路，'
            '并确认代理规则放行源站域名。';
    if (_video != null && !initial) {
      // 切集/切线全失败：保留当前播放，只快速提示原因
      setState(() {
        _switching = false;
        _error = null;
      });
      _hint(summary.split('\n').first);
      Future.delayed(const Duration(seconds: 4), () {
        if (mounted && _gestureHint == summary.split('\n').first) {
          _clearHint();
        }
      });
      return;
    }
    setState(() {
      _switching = false;
      _error = summary;
    });
    _clearHint();
  }

  /// 播放中后台预解析下一集+预热清单：自动连播/手动下一集
  /// 时解析已完成，只剩播放器初始化。延迟 2 秒等当前集起播
  /// 稳定再跑，不抢首播带宽/JS 队列；失败静默（真切集时
  /// 走原路径重试）。Emby 候选链不预（会起转码会话）。
  void _prefetchNextEpisode(int lineIdx, int epIdx) {
    if (widget.resolver == null || widget.fallbackResolver != null) return;
    if (lineIdx >= widget.lines.length) return;
    final (line, eps) = widget.lines[lineIdx];
    if (epIdx + 1 >= eps.length) return;
    final (epName, rawUrl) = eps[epIdx + 1];
    Future<void>.delayed(const Duration(seconds: 2), () async {
      if (!mounted || _switching) return;
      try {
        final r = await widget.resolver!(line, epName, rawUrl);
        if (r != null && mounted) {
          unawaited(HlsProxy.prepare(r.url, r.headers));
        }
      } catch (_) {}
    });
  }

  /// 切线路：同集序号（超出新线路集数则取最后一集）。
  Future<void> _switchLine(int lineIdx) async {
    if (lineIdx == _lineIdx) return;
    final eps = widget.lines[lineIdx].$2;
    final epIdx = _epIdx.clamp(0, eps.length - 1);
    await _playEpisode(lineIdx, epIdx);
  }

  /// 解析 m3u8 主清单的清晰度档位（EXT-X-STREAM-INF）。
  Future<void> _loadQualities(String url, Map<String, String> headers) async {
    if (!url.toLowerCase().contains('.m3u8')) return;
    try {
      final resp = await http
          .get(Uri.parse(url), headers: headers)
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200 || !mounted || url != _url) return;
      final lines = resp.body.split('\n');
      final result = <(String, String)>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trim();
        if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
        final res = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(line);
        final bw = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
        final height = int.tryParse(res?.group(1) ?? '') ?? 0;
        final bwVal = int.tryParse(bw?.group(1) ?? '') ?? 0;
        final label = height > 0
            ? '${height}p'
            : bwVal > 0
                ? '${(bwVal / 1000000).toStringAsFixed(1)}Mbps'
                : '档位${result.length + 1}';
        // 排序键拼进标签后不可见地比较不方便，单独存映射
        _qualitySortKey[label] = bwVal * 10000 + height;
        // 下一行非注释即子清单地址（相对地址按主清单解析）
        for (var j = i + 1; j < lines.length; j++) {
          final sub = lines[j].trim();
          if (sub.isEmpty || sub.startsWith('#')) continue;
          result.add((label, Uri.parse(url).resolve(sub).toString()));
          break;
        }
      }
      if (result.length > 1 && mounted && url == _url) {
        // 数值降序（旧版字符串排序把 720p 排在 1080p 前）
        result.sort((a, b) => (_qualitySortKey[b.$1] ?? 0)
            .compareTo(_qualitySortKey[a.$1] ?? 0));
        setState(() => _qualities = result);
        // prepare 没选到最高档（如清单拉取失败后直连 master）：
        // 解析出档位后自动切最高档保进度，不长期 ABR 低清。
        if (_qualityLabel == null && result.first.$2 != _url) {
          await _switchQuality(result.first);
        } else {
          _qualityLabel ??= result.first.$1;
        }
      }
    } catch (_) {
      // 解析失败就单档播，不打扰
    }
  }

  /// Emby/Jellyfin 画质档位：最高画质（直放原画或不限码率转码）
  /// + 1080p/720p/480p 转码档。每档换新 PlaySessionId（同会话
  /// 改码率参数服务器回 400）；从当前播放 URL 构造，保留反代
  /// 前缀、MediaSourceId 与 api_key。
  List<(String, String)> _embyQualityOptions(String currentUrl) {
    final uri = Uri.tryParse(currentUrl);
    if (uri == null) return const [];
    final lower = uri.path.toLowerCase();
    final idx = lower.indexOf('/videos/');
    if (idx < 0) return const [];
    final rest = uri.path.substring(idx + '/videos/'.length);
    final itemId = rest.split('/').first;
    if (itemId.isEmpty) return const [];
    final prefix = uri.path.substring(0, idx);
    final q = uri.queryParameters;
    var seq = 0;
    String transcode({int? videoBitrate, int? audioBitrate, int? maxW, int? maxH}) {
      final params = <String, String>{
        if ((q['MediaSourceId'] ?? '').isNotEmpty)
          'MediaSourceId': q['MediaSourceId']!,
        'DeviceId': q['DeviceId'] ?? 'sorce-player',
        'PlaySessionId':
            'sorce-q-${DateTime.now().millisecondsSinceEpoch}-${seq++}',
        'VideoCodec': 'h264',
        'AudioCodec': 'aac',
        'TranscodingMaxAudioChannels': '2',
        'SegmentContainer': 'ts',
        'MinSegments': '1',
        'BreakOnNonKeyFrames': 'true',
        'SubtitleStreamIndex': '-1',
        if (videoBitrate != null) 'VideoBitrate': '$videoBitrate',
        if (audioBitrate != null) 'AudioBitrate': '$audioBitrate',
        if (maxW != null) 'MaxWidth': '$maxW',
        if (maxH != null) 'MaxHeight': '$maxH',
        if ((q['api_key'] ?? '').isNotEmpty) 'api_key': q['api_key']!,
      };
      return uri
          .replace(
              path: '$prefix/videos/$itemId/master.m3u8',
              queryParameters: params)
          .toString();
    }

    final isDirect = !lower.contains('master.m3u8');
    return [
      // 直放即原画最高；转码时最高档不限码率/分辨率
      ('最高画质', isDirect ? currentUrl : transcode()),
      ('1080p', transcode(videoBitrate: 10000000, audioBitrate: 192000, maxW: 1920, maxH: 1080)),
      ('720p', transcode(videoBitrate: 4000000, audioBitrate: 128000, maxW: 1280, maxH: 720)),
      ('480p', transcode(videoBitrate: 1500000, audioBitrate: 96000, maxW: 854, maxH: 480)),
    ];
  }

  Future<void> _switchQuality((String, String) q) async {
    final v = _video;
    if (v == null || q.$1 == _qualityLabel) return;
    final pos = v.value.position;
    final prevUrl = _url;
    final prevLabel = _qualityLabel;
    setState(() => _qualityLabel = q.$1);
    _hint('切换画质 ${q.$1}…');
    // 新档起播失败自动回上一档保进度，不把用户晾在报错页
    _fallbacks = [(url: prevUrl, headers: _headers)];
    _resetCandidateTracking(2);
    await _open(q.$2, _headers, seekTo: pos);
    if (!mounted) return;
    if (_url == prevUrl && prevLabel != null) {
      setState(() => _qualityLabel = prevLabel);
      _hint('画质 ${q.$1} 起播失败，已回 ${prevLabel}');
    } else if (_error == null) {
      _hint('画质 ${q.$1}');
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && _gestureHint == '画质 ${q.$1}') _clearHint();
      });
    }
  }

  Future<void> _downloadCurrent() async {
    if (_downloading || _url.startsWith('file://')) return;
    setState(() => _downloading = true);
    await runOfflineDownload(
      context,
      _displayTitle,
      (onProgress) => Offline.downloadMedia(
        kind: 'video',
        title: widget.title,
        episode: _episode,
        coverUrl: widget.pic,
        url: _url,
        headers: _headers,
        onProgress: onProgress,
      ),
    );
    if (mounted) setState(() => _downloading = false);
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    _hintTimer?.cancel();
    if (_controls.autoHideSec <= 0) return; // 不隐藏
    _hideTimer = Timer(Duration(seconds: _controls.autoHideSec), () {
      if (mounted && (_video?.value.isPlaying ?? false)) {
        setState(() => _showControls = false);
      }
    });
  }

  void _persistZoom() {
    if (!_controls.rememberZoom) return;
    _controls.savedZoomScale = _zoomScale;
    _controls.savedZoomDx = _zoomOffset.dx;
    _controls.savedZoomDy = _zoomOffset.dy;
    unawaited(_controls.save());
  }

  void _resetZoom() {
    setState(() {
      _zoomScale = 1.0;
      _zoomOffset = Offset.zero;
    });
    _persistZoom();
    _hint('画面已重置');
    Future.delayed(const Duration(milliseconds: 600), _clearHint);
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    if (_showControls) _armHideTimer();
  }

  /// 统一 seek：标记缓冲中，位置到位/缓冲结束由 _onTick 清除。
  /// 合并连发 seek：上一次未完成时只记最新目标，完成后再跳，
  /// 不让 AVPlayer/ExoPlayer 排队执行一串过期落点（拖动时
  /// 每个中间位置都 seek 一遍是卡顿主因之一）。
  /// [quiet] 拖动中直接定位用：不闪缓冲指示。
  void _seekTo(Duration target, {bool quiet = false}) {
    final v = _video;
    if (v == null) return;
    _seekTargetCheck = target;
    _seekCheckAt = DateTime.now();
    _resetStallWatchdog(pos: target); // seek 中不误判卡死
    if (!quiet && mounted) setState(() => _seeking = true);
    if (_seekInFlight) {
      _pendingSeek = target;
      return;
    }
    _seekInFlight = true;
    unawaited(() async {
      try {
        await v.seekTo(target).timeout(const Duration(seconds: 10));
      } catch (_) {
        // seek 超时/失败：缓冲与生效校验看门狗接管，不卡死队列
      } finally {
        _seekInFlight = false;
        final pending = _pendingSeek;
        _pendingSeek = null;
        if (pending != null &&
            (pending - target).abs() > const Duration(seconds: 1) &&
            identical(_video, v)) {
          _seekTo(pending, quiet: quiet);
        }
      }
    }());
  }

  /// 拖动预览时节流预取目标分片（HLS 经代理时有效）：松手
  /// seek 落点分片已在下/已缓存，不从零等下载。mp4 直链靠
  /// Range 流式，Emby 转码清单已登记分片同样受益。
  void _prefetchSeekTarget(Duration target) {
    final now = DateTime.now();
    if (_lastSeekPrefetchAt != null &&
        now.difference(_lastSeekPrefetchAt!) <
            const Duration(milliseconds: 400)) {
      return;
    }
    if ((target.inSeconds - _lastSeekPrefetchSec).abs() < 5) return;
    _lastSeekPrefetchAt = now;
    _lastSeekPrefetchSec = target.inSeconds;
    HlsProxy.prefetchAtTime(target.inMilliseconds / 1000.0);
  }

  /// 播放提示文字全关（用户 2026-12-21）：系统失败切换 MPV、
  /// 连接候选、探测、重试等一律不显示，只保留加载圈。
  /// 保留方法签名供各调用点照常调用，内部不做任何显示；
  /// _gestureHint 恒为 null，依赖它内容自清除的检查自动失效。
  void _hint(String text) {}

  void _hintTransient(String text) {}

  void _clearHint() {
    _hintTimer?.cancel();
    _hintTimer = null;
    if (mounted) setState(() => _gestureHint = null);
  }

  String _fmt(int sec) {
    final h = sec ~/ 3600;
    final m = (sec % 3600) ~/ 60;
    final s = sec % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  Future<void> _save() async {
    final video = _video;
    // 续播胶囊还在时不存进度，免得从头播的位置覆盖记忆位置
    if ((!widget.record && !_recordOfflineCache) ||
        video == null ||
        !video.value.isInitialized ||
        _resumeHintSec != null) {
      return;
    }
    // PiP 中主播放器暂停、位置停在进小窗那刻：以小窗位置为准
    var pos = video.value.position.inSeconds;
    if (_pipActive && _pipLastPos.inSeconds > pos) {
      pos = _pipLastPos.inSeconds;
    }
    if (pos < 3 || pos == _lastSavedSec) return;
    _lastSavedSec = pos;
    await Store.upsertHistory(WatchHistory(
      title: widget.title,
      episode: _episode,
      // 播缓存时历史记在线地址：继续观看一条不分裂，
      // 源被删后点它在线失败会自动改播缓存。
      url: _historyUrlOverride ?? _url,
      pic: widget.pic,
      positionSec: pos,
      durationSec: video.value.duration.inSeconds,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      kind: widget.historyKind,
      sourceName: _historySourceName ?? widget.sourceName,
      adsStrippedSec: _adsStrippedSec.round(),
    ));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _clockTimer?.cancel();
    _castTimer?.cancel();
    _danmakuRetryTimer?.cancel();
    _hideTimer?.cancel();
    _skipCountdownTimer?.cancel();
    _verticalHintTimer?.cancel();
    // 独立播放亮度/音量记忆（下次打开沿用）
    _controls.playbackBrightness = _brightness;
    _controls.playbackVolume = _volume;
    unawaited(_controls.save());
    _tapSeekTimer?.cancel();
    _resumeHintTimer?.cancel();
    _foregroundGraceTimer?.cancel();
    _save();
    _stopPipWatch();
    PySpider.playbackActive = false;
    _pipSub?.cancel();
    // 关闭=真退出：页面销毁时原生 PiP 播放器一律释放，
    // 不留小窗继续播（手动 PiP 时页面不销毁，不受影响）。
    if (Platform.isIOS || Platform.isAndroid) {
      unawaited(_pip.dispose().catchError((_) {}));
    }
    if (_isEmbyStream(_url)) {
      // 报 Stopped 并删转码会话，释放服务器转码名额，
      // 否则下一集可能被残留 ffmpeg 占位顶掉。
      unawaited(EmbySpider.reportPlayback(_url, _headers,
          positionSec: _video?.value.position.inSeconds ?? 0,
          stopped: true));
    }
    _video?.removeListener(_onTick);
    _video?.dispose();
    // 正常退出已在 pop 前恢复方向，这里不再叠发（pop 动画/
    // dispose 期间发方向请求正是详情页拉伸卡住的成因之一）；
    // 只有页面被异常移除、没走退出流程时才兜底锁回竖屏。
    if (!_orientationRestoredForExit) {
      SystemChrome.setPreferredOrientations(_isTabletView
          ? DeviceOrientation.values
          : const [DeviceOrientation.portraitUp]);
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  bool _landscape = false;

  /// 手动转屏：目标方向按窗口实际尺寸取反（不靠可能脱节
  /// 的 _landscape），连点在途直接忽略；切回竖屏先强制
  /// 竖屏等尺寸变到位，跟随旋转开时再放开自由旋转——旧
  /// 代码切回时直接设全部方向，界面根本不转回竖屏，用户
  /// 再转手机就和窗口尺寸打架整屏拉伸。
  Future<void> _toggleFullscreen() async {
    if (_orientationToggling) return;
    _orientationToggling = true;
    _manualOrientation = true;
    try {
      final targetLandscape = !_viewIsLandscape;
      _landscape = targetLandscape;
      if (targetLandscape) {
        await _setOrientations(_landscapeOrientations,
            expectLandscape: true,
            uiMode: SystemUiMode.immersiveSticky,
            force: true);
      } else {
        await _setOrientations(const [DeviceOrientation.portraitUp],
            expectLandscape: false,
            uiMode: SystemUiMode.edgeToEdge,
            force: true);
        if (_controls.followRotation) {
          await _setOrientations(_freeOrientations,
              uiMode: SystemUiMode.edgeToEdge, force: true);
        }
      }
    } finally {
      _orientationToggling = false;
    }
    if (mounted) setState(() => _landscape = _viewIsLandscape);
  }

  /// 后台拉当前集弹幕（影视/短剧都走标题+集数匹配）；
  /// 拉到提示条数与匹配名，没拉到不打扰。直播/关闭时跳过。
  Future<void> _loadDanmaku({bool manual = false, bool onlineOnly = false}) async {
    if (!widget.record) return;
    final settings = _danmakuSettings ??= await DanmakuSettings.load();
    // API 清单每次现读：设置里刚添加/切换的 API 立即参与
    // 自动识别，不用重进播放页。
    final fresh = await DanmakuSettings.load();
    settings.apis = fresh.apis;
    settings.customApiEnabled = fresh.customApiEnabled;
    settings.mergeApis = fresh.mergeApis;
    if (!settings.enabled) return;
    if (_danmakuRetryEpisode != _episode) {
      _danmakuRetryEpisode = _episode;
      _danmakuRetries = 0;
      _danmakuRetryTimer?.cancel();
    }
    final seq = ++_danmakuSeq;
    final episode = _episode;
    _danmakuLoading = true;
    _danmakuApiStatuses = [
      for (final a in settings.activeApis)
        DanmakuApiStatus(a.id, a.name, '正在匹配弹幕...'),
    ];
    // 时长已知时带上校验；未知先拉，起播后 _open 完成会再校一遍
    final dur = _video?.value.duration.inSeconds.toDouble() ?? 0;
    // 短视频不自动加载：时长已知且 <10 分钟跳过；时长未知先等
    // 起播后带时长再拉（_open 完成处会补调），手动开不受限。
    if (!manual && settings.skipShortVideo && dur < 600) {
      _danmakuLoading = false;
      return;
    }
    bool stale() => !mounted || seq != _danmakuSeq || episode != _episode;
    void show(List<DanmakuItem> items, String matched) {
      if (stale()) return;
      _danmakuLoading = false;
      _danmakuApiStatuses = [
        DanmakuApiStatus('local', matched, '已匹配 ${items.length} 条'),
      ];
      _danmakuCandidates = const [];
      _danmakuMatched = matched;
      _danmakuReason = '';
      setState(() =>
          _danmakuItems = DanmakuService.transform(items, settings));
      final hint = '弹幕 ${items.length} 条 · $matched';
      _danmakuHintText = hint;
      _hint(hint);
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted && _gestureHint == _danmakuHintText) _clearHint();
      });
    }

    // 1) 本地导入（按标题绑定）优先（面板手动搜索时跳过，走在线源）
    final local = onlineOnly
        ? const <DanmakuItem>[]
        : await DanmakuLocal.forTitle(widget.title, episode: episode);
    if (stale()) return;
    if (local.isNotEmpty) {
      show(local, '本地弹幕');
      return;
    }
    // 2) 同目录同名弹幕文件（本地视频）
    if (!onlineOnly && _url.startsWith('file://')) {
      final beside =
          await DanmakuLocal.besideVideo(Uri.parse(_url).toFilePath());
      if (stale()) return;
      if (beside.isNotEmpty) {
        show(beside, '同目录弹幕文件');
        return;
      }
    }
    // 3) Emby/Jellyfin 弹幕插件（播放直链带条目 id 时）
    final emby = onlineOnly
        ? const <DanmakuItem>[]
        : await DanmakuService.fromEmbyPlugin(_url);
    if (stale()) return;
    if (emby.isNotEmpty) {
      show(emby, 'Emby/Jellyfin 弹幕插件');
      return;
    }
    // 4) 在线 API 按标题+集数匹配
    final result = await DanmakuService.fetch(
        title: widget.title, episode: episode, durationSec: dur);
    if (stale()) return;
    _danmakuLoading = false;
    _danmakuApiStatuses = result.apiStatuses;
    _danmakuCandidates = result.candidates;
    _danmakuMatched = result.matchedTitle;
    _danmakuReason = result.reason;
    if (result.items.isEmpty) {
      // 低置信不自动套：提示可点弹幕图标手动选，不串台
      if (result.needsManual && result.candidates.isNotEmpty) {
        _hint('弹幕匹配不确定，点「弹幕」图标手动选择');
        Future.delayed(const Duration(seconds: 3), _clearHint);
      } else if (_danmakuRetries < 2) {
        // 无结果多半是接口一时无响应：播放中 15 秒后自动
        // 重试识别加载（最多 2 次），不用手动点。
        _danmakuRetries++;
        _danmakuRetryTimer?.cancel();
        _danmakuRetryTimer = Timer(const Duration(seconds: 15), () {
          if (mounted && _danmakuItems.isEmpty && _danmakuOn) {
            unawaited(_loadDanmaku());
          }
        });
      }
      return;
    }
    _danmakuRetryTimer?.cancel();
    setState(() =>
        _danmakuItems = DanmakuService.transform(result.items, settings));
    final hint = '弹幕 ${result.items.length} 条'
        '${result.matchedTitle.isEmpty ? '' : ' · ${result.matchedTitle}'}';
    _danmakuHintText = hint;
    _hint(hint);
    Future.delayed(const Duration(seconds: 3), () {
      if (mounted && _gestureHint == _danmakuHintText) _clearHint();
    });
  }

  /// 手动选候选拉弹幕（记住选择，下次自动用）。
  Future<void> _pickDanmaku(DanmakuCandidate c) async {
    final seq = ++_danmakuSeq;
    final episode = _episode;
    final dur = _video?.value.duration.inSeconds.toDouble() ?? 0;
    final result = await DanmakuService.fetchCandidate(
        title: widget.title, episode: episode,
        candidate: c, durationSec: dur);
    if (!mounted || seq != _danmakuSeq || episode != _episode) return;
    _danmakuMatched = result.matchedTitle;
    _danmakuReason = result.reason;
    _danmakuApiStatuses = [
      for (final st in _danmakuApiStatuses)
        if (!result.apiStatuses.any((n) => n.apiId == st.apiId)) st,
      ...result.apiStatuses,
    ];
    if (result.items.isEmpty) {
      _hint(result.reason.isEmpty ? '该候选暂无弹幕' : result.reason);
      Future.delayed(const Duration(seconds: 3), _clearHint);
      return;
    }
    final settings = _danmakuSettings ??= await DanmakuSettings.load();
    if (!mounted || seq != _danmakuSeq || episode != _episode) return;
    setState(() =>
        _danmakuItems = DanmakuService.transform(result.items, settings));
    _hint('弹幕 ${result.items.length} 条 · ${c.title}');
    Future.delayed(const Duration(seconds: 3), _clearHint);
  }

  void _toggleDanmaku() {
    final settings = _danmakuSettings;
    if (settings == null || !settings.enabled) return;
    setState(() => _danmakuOn = !_danmakuOn);
    _hint(_danmakuOn ? '弹幕开' : '弹幕关');
    Future.delayed(const Duration(milliseconds: 800), _clearHint);
    if (_danmakuOn && _danmakuItems.isEmpty) {
      unawaited(_loadDanmaku(manual: true));
    }
    _armHideTimer();
  }

  /// 弹幕面板（点播放页弹幕图标打开，仿参考图右侧面板）：
  /// 开关/禁用/永久禁用、搜索词、导入、源选择与各源匹配状态、
  /// 延迟/字号/描边/间距/速度/不透明/区域/字体/颜色/筛选。
  /// 改完即时生效并保存；源与搜索词改完立即重新匹配。
  /// 画面表面：尺寸（适应/填满/拉伸）× 比例（原始/16:9/4:3）。
  Widget _videoSurface(KernelVideoController v) {
    final aspect = switch (_controls.videoAspectMode) {
      '16:9' => 16 / 9,
      '4:3' => 4 / 3,
      _ => v.value.aspectRatio == 0 ? 16 / 9 : v.value.aspectRatio,
    };
    final view = RepaintBoundary(key: _shotKey, child: v.buildView());
    return switch (_controls.videoFit) {
      'stretch' => SizedBox.expand(child: view),
      'cover' => SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.cover,
            child: SizedBox(width: aspect * 1000, height: 1000, child: view),
          ),
        ),
      _ => Center(child: AspectRatio(aspectRatio: aspect, child: view)),
    };
  }

  /// 外挂/翻译字幕覆盖层。外挂字幕整表解析后按时间轴显示
  /// （译文预取批量缓存，见 subtitle_translate.dart）；内嵌轨
  /// 开翻译时实时翻当前句（未来句拿不到，无法预取，同句走缓存）。
  Widget? _subtitleOverlay(KernelVideoController v) {
    var original = '';
    var translated = '';
    if (_extSubCues.isNotEmpty && _extSubEpisode == _episode) {
      final pos = v.value.position.inMilliseconds;
      for (final cue in _extSubCues) {
        if (pos >= cue.startMs && pos <= cue.endMs) {
          original = cue.text;
          translated = cue.translated;
          break;
        }
        if (cue.startMs > pos) break;
      }
    } else if (_controls.subtitleTranslate &&
        v.currentSubtitleText.isNotEmpty) {
      original = v.currentSubtitleText;
      translated = _embeddedTranslated[original] ?? '';
      if (translated.isEmpty) _translateEmbedded(original);
    }
    if (original.isEmpty && translated.isEmpty) return null;
    final showTranslated = _controls.subtitleTranslate && translated.isNotEmpty;
    final main = showTranslated ? translated : original;
    final sub = showTranslated && _controls.subtitleBilingual ? original : '';
    final scale = _controls.subtitleScale;
    final opacity = _controls.subtitleOpacity;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.45 * opacity),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(main,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Colors.white.withValues(alpha: opacity),
                  fontSize: 24 * scale,
                  height: 1.3,
                  fontWeight: FontWeight.w600)),
        ),
        if (sub.isNotEmpty) ...[
          const SizedBox(height: 3),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.4 * opacity),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(sub,
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: Colors.white70.withValues(alpha: opacity),
                    fontSize: 17 * scale,
                    height: 1.25)),
          ),
        ],
      ],
    );
  }

  /// 覆盖层（外挂/翻译）接管字幕时关 MPV 内嵌渲染防双行。
  void _syncSubtitleRender() {
    final overlayActive =
        (_extSubCues.isNotEmpty && _extSubEpisode == _episode) ||
            _controls.subtitleTranslate;
    _video?.setSubtitleRenderVisible(!overlayActive);
  }

  void _translateEmbedded(String text) {
    if (!_embeddedTranslating.add(text)) return;
    unawaited(SubtitleTranslate.translateOne(
            text, _controls.subtitleTargetLang)
        .then((out) {
      _embeddedTranslating.remove(text);
      if (out.isNotEmpty && mounted) {
        setState(() => _embeddedTranslated[text] = out);
      }
    }).catchError((_) {
      _embeddedTranslating.remove(text);
    }));
  }

  /// 外挂字幕整表翻译预取：当前位置优先、批量并发、落盘缓存。
  void _startSubtitlePrefetch() {
    if (!_controls.subtitleTranslate || _extSubCues.isEmpty) return;
    final gen = ++_subTranslateGen;
    final cues = _extSubCues;
    final ep = _episode;
    unawaited(SubtitleTranslate.prefetch(
      cues,
      _controls.subtitleTargetLang,
      aroundMs: _video?.value.position.inMilliseconds ?? 0,
      onProgress: (done, total) {
        if (mounted && gen == _subTranslateGen) {
          setState(() => _subTranslateDone = done);
        }
      },
      cancelled: () => gen != _subTranslateGen || ep != _episode,
    ).then((failures) {
      if (mounted && gen == _subTranslateGen) {
        setState(() {});
        if (failures > 0) {
          _hint('字幕翻译有 $failures 批失败（网络/限流），原文照常显示');
          Future.delayed(const Duration(seconds: 3), _clearHint);
        }
      }
    }));
  }

  /// 添加外挂字幕（文件/网址）：能解析的走覆盖层+翻译预取；
  /// 解析不了的（如图形字幕）切 MPV 直接加载，不假装能翻。
  Future<void> _addExternalSubtitle({required bool fromUrl}) async {
    var name = '';
    var content = '';
    var uri = '';
    try {
      if (fromUrl) {
        final ctl = TextEditingController();
        final url = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('从网址添加字幕'),
            content: TextField(
              controller: ctl,
              autofocus: true,
              decoration: const InputDecoration(
                  hintText: 'https://…/subtitle.srt'),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('取消')),
              TextButton(
                  onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
                  child: const Text('添加')),
            ],
          ),
        );
        if (url == null || url.isEmpty || !mounted) return;
        uri = url;
        name = Uri.tryParse(url)?.pathSegments.lastOrNull ?? '网址字幕';
        final r = await http
            .get(Uri.parse(url), headers: {'User-Agent': 'Mozilla/5.0'})
            .timeout(const Duration(seconds: 20));
        if (r.statusCode != 200) {
          _hint('字幕下载失败：HTTP ${r.statusCode}');
          return;
        }
        content = utf8.decode(r.bodyBytes, allowMalformed: true);
      } else {
        final result = await FilePick.pick(
          type: FileType.custom,
          allowedExtensions: const ['srt', 'vtt', 'ass', 'ssa'],
        );
        final f = result?.files.firstOrNull;
        if (f == null || f.path == null) return;
        name = f.name;
        uri = f.path!;
        content = utf8.decode(await File(f.path!).readAsBytes(),
            allowMalformed: true);
      }
    } catch (e) {
      _hint('添加字幕失败：$e');
      Future.delayed(const Duration(seconds: 3), _clearHint);
      return;
    }
    if (!mounted) return;
    final cues = SubtitleTranslate.parse(content);
    if (cues.isEmpty) {
      if (_activeKernel != PlayerKernel.mpv) {
        _hintTransient('切换 MPV 加载字幕…');
        await _switchKernel(PlayerKernel.mpv);
      }
      final ok = await _video?.setExternalSubtitle(uri, title: name) ?? false;
      _hint(ok ? '已加载字幕：$name（无法解析文本，翻译不可用）' : '字幕加载失败');
      Future.delayed(const Duration(seconds: 3), _clearHint);
      return;
    }
    setState(() {
      _extSubCues = cues;
      _extSubName = name;
      _extSubEpisode = _episode;
      _subTranslateDone = 0;
    });
    _hint('已加载外挂字幕：$name（${cues.length} 条）'
        '${_controls.subtitleTranslate ? '，翻译预取中…' : ''}');
    Future.delayed(const Duration(seconds: 3), _clearHint);
    _syncSubtitleRender();
    _startSubtitlePrefetch();
  }

  void _setSleepTimer(int minutes) {
    _sleepTimer?.cancel();
    _sleepMinutes = minutes;
    if (minutes <= 0) return;
    _sleepTimer = Timer(Duration(minutes: minutes), () {
      if (!mounted) return;
      _video?.pause();
      setState(() {
        _sleepMinutes = 0;
        _showControls = true;
      });
      _hint('定时关闭：已暂停播放');
    });
    _hint('$minutes 分钟后自动暂停');
    Future.delayed(const Duration(seconds: 2), _clearHint);
  }

  String get _fitLabel => switch (_controls.videoFit) {
        'cover' => '填满屏幕',
        'stretch' => '拉伸',
        _ => '适应屏幕',
      };

  String get _aspectLabel => switch (_controls.videoAspectMode) {
        '16:9' => '16:9',
        '4:3' => '4:3',
        _ => '原始比例',
      };

  /// 播放设置面板（顶栏原倍速位齿轮进入，倍速已移到底栏）：
  /// 仿参考播放器十图：快捷格 + 片源与画质/字幕/弹幕/画面/
  /// 跳过片头片尾/播放内核/画面信息。能真做的全接线；
  /// 画质增强/SDR转HDR/在线搜字幕/生成字幕/在线找片头片尾
  /// 无着色器/服务未接入，灰字明示，不假装。
  void _showPlaybackSettings() {
    var page = 'main';
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          void refresh() {
            if (mounted) setState(() {});
            setSheet(() {});
          }

          void saveRefresh() {
            unawaited(_controls.save());
            refresh();
          }

          void closeThen(void Function() action) {
            Navigator.pop(ctx);
            action();
          }

          Widget sectionTitle(String t) => Padding(
                padding: const EdgeInsets.fromLTRB(4, 18, 4, 6),
                child: Text(t,
                    style: const TextStyle(
                        color: Colors.white54, fontSize: 13)),
              );

          Widget note(String t) => Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
                child: Text(t,
                    style: const TextStyle(
                        color: Colors.white38, fontSize: 12, height: 1.4)),
              );

          Widget row({
            required String label,
            String value = '',
            IconData? icon,
            bool checked = false,
            bool enabled = true,
            String subtitle = '',
            VoidCallback? onTap,
          }) {
            return ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              leading: icon == null
                  ? null
                  : Icon(icon,
                      color: enabled ? Colors.white70 : Colors.white24,
                      size: 22),
              title: Text(label,
                  style: TextStyle(
                      color: enabled ? Colors.white : Colors.white38,
                      fontSize: 15)),
              subtitle: subtitle.isEmpty
                  ? null
                  : Text(subtitle,
                      style: const TextStyle(
                          color: Colors.white38, fontSize: 12)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (value.isNotEmpty)
                    Text(value,
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 13)),
                  if (checked)
                    const Padding(
                      padding: EdgeInsets.only(left: 6),
                      child: Icon(Icons.check,
                          color: Color(0xFF4DD0E1), size: 20),
                    )
                  else if (onTap != null)
                    const Icon(Icons.chevron_right,
                        color: Colors.white38, size: 20),
                ],
              ),
              onTap: enabled ? onTap : null,
            );
          }

          Widget switchRow(String label, bool value,
              ValueChanged<bool> onChanged,
              {String subtitle = ''}) {
            return SwitchListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              title: Text(label,
                  style: const TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: subtitle.isEmpty
                  ? null
                  : Text(subtitle,
                      style: const TextStyle(
                          color: Colors.white38, fontSize: 12)),
              value: value,
              onChanged: onChanged,
            );
          }

          Widget stepperRow(String label, String value,
              VoidCallback onMinus, VoidCallback onPlus) {
            return ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              title: Text(label,
                  style: const TextStyle(color: Colors.white, fontSize: 15)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                      icon: const Icon(Icons.remove_circle_outline,
                          color: Colors.white70),
                      onPressed: onMinus),
                  Text(value,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 14)),
                  IconButton(
                      icon: const Icon(Icons.add_circle_outline,
                          color: Colors.white70),
                      onPressed: onPlus),
                ],
              ),
            );
          }

          Widget quickTile(IconData icon, String label,
              {bool active = false, required VoidCallback onTap}) {
            return InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(12),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 14),
                decoration: BoxDecoration(
                  color: active
                      ? const Color(0xFF4DD0E1).withValues(alpha: 0.18)
                      : Colors.white.withValues(alpha: 0.07),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon,
                        color:
                            active ? const Color(0xFF4DD0E1) : Colors.white,
                        size: 24),
                    const SizedBox(height: 6),
                    Text(label,
                        style: TextStyle(
                            color: active
                                ? const Color(0xFF4DD0E1)
                                : Colors.white,
                            fontSize: 12)),
                  ],
                ),
              ),
            );
          }

          final titles = {
            'main': '设置',
            'source': '片源与画质',
            'subtitle': '字幕',
            'danmaku': '弹幕',
            'danmakuList': '弹幕列表',
            'picture': '画面',
            'skip': '跳过片头片尾',
            'kernel': '播放内核',
            'info': '画面信息',
            'sleep': '定时关闭',
          };

          List<Widget> mainPage() => [
                GridView.count(
                  crossAxisCount: 3,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 1.55,
                  children: [
                    quickTile(Icons.fit_screen_outlined, _fitLabel,
                        active: _controls.videoFit == 'contain', onTap: () {
                      _controls.videoFit =
                          _controls.videoFit == 'contain' ? 'cover' : 'contain';
                      saveRefresh();
                    }),
                    quickTile(Icons.aspect_ratio_outlined, _aspectLabel,
                        active: _controls.videoAspectMode == 'original',
                        onTap: () {
                      _controls.videoAspectMode =
                          switch (_controls.videoAspectMode) {
                        'original' => '16:9',
                        '16:9' => '4:3',
                        _ => 'original',
                      };
                      saveRefresh();
                    }),
                    quickTile(Icons.timer_outlined,
                        _sleepMinutes > 0 ? '$_sleepMinutes 分钟' : '定时关闭',
                        active: _sleepMinutes > 0,
                        onTap: () => setSheet(() => page = 'sleep')),
                    quickTile(Icons.slow_motion_video_outlined, '智能补帧',
                        active: _controls.smartFrame, onTap: () {
                      _controls.smartFrame = !_controls.smartFrame;
                      unawaited(_controls.save());
                      if (_activeKernel == PlayerKernel.mpv) {
                        unawaited(
                            _video?.setSmartFrame(_controls.smartFrame) ??
                                Future.value(false));
                      } else if (_controls.smartFrame) {
                        _hint('智能补帧仅 MPV 内核生效，切 MPV 后自动开启');
                      }
                      refresh();
                    }),
                    quickTile(Icons.photo_camera_outlined, '截图',
                        onTap: () => closeThen(_screenshot)),
                    quickTile(Icons.info_outline, '视频信息',
                        active: _controls.showVideoInfo, onTap: () {
                      _controls.showVideoInfo = !_controls.showVideoInfo;
                      saveRefresh();
                    }),
                  ],
                ),
                const SizedBox(height: 10),
                row(
                    label: '片源与画质',
                    value: _qualityLabel ?? '',
                    onTap: () => setSheet(() => page = 'source')),
                row(
                    label: '字幕',
                    value: _extSubCues.isNotEmpty
                        ? _extSubName
                        : _controls.subtitleTranslate
                            ? '翻译开'
                            : '关',
                    onTap: () => setSheet(() => page = 'subtitle')),
                row(
                    label: '弹幕',
                    value: _danmakuOn ? '开' : '关',
                    onTap: () => setSheet(() => page = 'danmaku')),
                row(
                    label: '画面',
                    value: _fitLabel,
                    onTap: () => setSheet(() => page = 'picture')),
                row(
                    label: '跳过片头片尾',
                    value: switch (_skipMode) {
                      'auto' => '自动',
                      'capsule' => '胶囊提示',
                      _ => '关',
                    },
                    onTap: () => setSheet(() => page = 'skip')),
                row(
                    label: '播放内核',
                    value: _kernelOverride == null
                        ? '自动'
                        : _activeKernel.label.replaceAll(' 内核', ''),
                    onTap: () => setSheet(() => page = 'kernel')),
                row(
                    label: '画面信息',
                    onTap: () => setSheet(() => page = 'info')),
              ];

          List<Widget> sourcePage() => [
                sectionTitle('换源'),
                if (_hasContext && widget.lines.length > 1)
                  for (var i = 0; i < widget.lines.length; i++)
                    row(
                        label: widget.lines[i].$1,
                        checked: i == _lineIdx,
                        onTap: () => closeThen(() => _switchLine(i)))
                else
                  note('当前只有一条线路，无可换源'),
                sectionTitle('画质'),
                if (_qualities.length > 1)
                  for (final q in _qualities)
                    row(
                        label: q.$1,
                        checked: q.$1 == _qualityLabel,
                        onTap: () => closeThen(() => _switchQuality(q)))
                else
                  note('当前源未提供多档画质${_qualityLabel != null ? '（$_qualityLabel）' : ''}'),
                sectionTitle('其他'),
                row(
                    label: '刷新本集',
                    icon: Icons.refresh,
                    onTap: () => closeThen(_refreshCurrent)),
                if (!_url.startsWith('file://'))
                  row(
                      label: '下载本集到离线缓存',
                      icon: Icons.download_outlined,
                      onTap: () => closeThen(_downloadCurrent)),
              ];

          List<Widget> subtitlePage() => [
                row(
                    label: '内嵌字幕轨',
                    icon: Icons.subtitles_outlined,
                    subtitle: '切 MPV 列轨（系统/KS/Aether 不带字幕轨选择）',
                    onTap: () => closeThen(_showSubtitleTracks)),
                row(
                    label: '音轨',
                    icon: Icons.audiotrack,
                    onTap: () => closeThen(_showAudioTracks)),
                row(
                    label: '添加字幕文件…',
                    icon: Icons.folder_open_outlined,
                    subtitle: 'srt / vtt / ass',
                    onTap: () => closeThen(
                        () => _addExternalSubtitle(fromUrl: false))),
                row(
                    label: '从网址添加字幕…',
                    icon: Icons.link_outlined,
                    onTap: () =>
                        closeThen(() => _addExternalSubtitle(fromUrl: true))),
                if (_extSubCues.isNotEmpty)
                  row(
                      label: '清除外挂字幕',
                      value: '$_extSubName · ${_extSubCues.length} 条',
                      icon: Icons.clear,
                      onTap: () {
                        _subTranslateGen++;
                        setState(() {
                          _extSubCues = const [];
                          _extSubName = '';
                          _subTranslateDone = 0;
                        });
                        _syncSubtitleRender();
                        setSheet(() {});
                      }),
                sectionTitle('字幕翻译（在线，免语言包）'),
                switchRow('字幕翻译', _controls.subtitleTranslate, (v) {
                  _controls.subtitleTranslate = v;
                  unawaited(_controls.save());
                  _syncSubtitleRender();
                  if (v) {
                    _startSubtitlePrefetch();
                  } else {
                    _subTranslateGen++;
                  }
                  refresh();
                },
                    subtitle: _extSubCues.isNotEmpty
                        ? '整表批量预取（当前位置优先）+ 缓存'
                            '${_controls.subtitleTranslate ? ' · 已翻 $_subTranslateDone/${_extSubCues.length}' : ''}'
                        : '内嵌轨实时翻当前句；外挂字幕可整表预取'),
                row(
                    label: '目标语言',
                    value: switch (_controls.subtitleTargetLang) {
                      'zh-TW' => '繁體中文',
                      'en' => 'English',
                      'ja' => '日本語',
                      'ko' => '한국어',
                      _ => '简体中文',
                    },
                    onTap: () {
                      _controls.subtitleTargetLang =
                          switch (_controls.subtitleTargetLang) {
                        'zh-CN' => 'zh-TW',
                        'zh-TW' => 'en',
                        'en' => 'ja',
                        'ja' => 'ko',
                        _ => 'zh-CN',
                      };
                      unawaited(_controls.save());
                      for (final c in _extSubCues) {
                        c.translated = '';
                      }
                      _embeddedTranslated.clear();
                      _subTranslateDone = 0;
                      _startSubtitlePrefetch();
                      refresh();
                    }),
                switchRow('双语显示', _controls.subtitleBilingual, (v) {
                  _controls.subtitleBilingual = v;
                  saveRefresh();
                }, subtitle: '译文下方显示原文'),
                row(
                    label: '清除翻译缓存',
                    icon: Icons.cleaning_services_outlined,
                    onTap: () async {
                      await SubtitleTranslate.clearCache();
                      _hint('翻译缓存已清除');
                    }),
                sectionTitle('字幕样式'),
                stepperRow(
                    '大小',
                    '${(_controls.subtitleScale * 100).round()}%',
                    () {
                      _controls.subtitleScale =
                          (_controls.subtitleScale - 0.1).clamp(0.6, 2.0);
                      _video?.applySubtitleStyle(
                          scale: _controls.subtitleScale);
                      saveRefresh();
                    },
                    () {
                      _controls.subtitleScale =
                          (_controls.subtitleScale + 0.1).clamp(0.6, 2.0);
                      _video?.applySubtitleStyle(
                          scale: _controls.subtitleScale);
                      saveRefresh();
                    }),
                row(
                    label: '位置',
                    value: switch (_controls.subtitlePosition) {
                      'lower' => '中下',
                      'top' => '顶部',
                      _ => '底部',
                    },
                    onTap: () {
                      _controls.subtitlePosition =
                          switch (_controls.subtitlePosition) {
                        'bottom' => 'lower',
                        'lower' => 'top',
                        _ => 'bottom',
                      };
                      _video?.applySubtitleStyle(
                          position: _controls.subtitlePosition);
                      saveRefresh();
                    }),
                stepperRow(
                    '不透明度',
                    '${(_controls.subtitleOpacity * 100).round()}%',
                    () {
                      _controls.subtitleOpacity =
                          (_controls.subtitleOpacity - 0.1).clamp(0.3, 1.0);
                      _video?.applySubtitleStyle(
                          opacity: _controls.subtitleOpacity);
                      saveRefresh();
                    },
                    () {
                      _controls.subtitleOpacity =
                          (_controls.subtitleOpacity + 0.1).clamp(0.3, 1.0);
                      _video?.applySubtitleStyle(
                          opacity: _controls.subtitleOpacity);
                      saveRefresh();
                    }),
                note('在线搜索字幕、生成字幕（语音识别）、副字幕轨暂未接入；'
                    '翻译走在线服务免语言包，需联网（代理环境走代理）。'),
              ];

          List<Widget> danmakuPage() => [
                switchRow('显示弹幕', _danmakuOn, (v) {
                  if (v != _danmakuOn) _toggleDanmaku();
                  refresh();
                }),
                row(
                    label: '弹幕设置…',
                    value: _danmakuItems.isEmpty
                        ? '未匹配'
                        : '${_danmakuItems.length} 条',
                    subtitle: '区域/字号/不透明度/速度/筛选/弹幕源/搜索词',
                    onTap: () => closeThen(_showDanmakuSettings)),
                row(
                    label: '弹幕列表',
                    onTap: () => setSheet(() => page = 'danmakuList')),
              ];

          List<Widget> danmakuListPage() {
            if (_danmakuItems.isEmpty) return [note('暂无弹幕（未匹配或已禁用）')];
            final pos = _video?.value.position.inSeconds.toDouble() ?? 0;
            final sorted = [..._danmakuItems]
              ..sort((a, b) => a.time.compareTo(b.time));
            return [
              note('共 ${sorted.length} 条，点一条跳到该时间'),
              for (final item in sorted.take(300))
                row(
                    label: item.text,
                    value: _fmt(item.time.round()),
                    checked: (item.time - pos).abs() < 3,
                    onTap: () => closeThen(() {
                          _video?.seekTo(
                              Duration(milliseconds: (item.time * 1000).round()));
                        })),
              if (sorted.length > 300) note('仅显示前 300 条'),
            ];
          }

          List<Widget> picturePage() => [
                sectionTitle('画质增强'),
                row(label: '关', checked: true, enabled: false),
                row(label: 'Apple', enabled: false),
                row(label: 'Anime4K', enabled: false),
                row(label: 'Waifu2x', enabled: false),
                note('画质增强需 GPU 着色器（Anime4K/Waifu2x 未打包），暂未接入，不假装生效。'),
                sectionTitle('SDR 转 HDR'),
                row(label: '关', checked: true, enabled: false),
                row(label: '低', enabled: false),
                row(label: '中', enabled: false),
                row(label: '高', enabled: false),
                note('SDR 转 HDR 暂未接入；HDR/杜比视界源本身按原格式呈现（系统/Aether 内核最完整）。'),
                switchRow('智能补帧 (60 帧)', _controls.smartFrame, (v) {
                  _controls.smartFrame = v;
                  unawaited(_controls.save());
                  if (_activeKernel == PlayerKernel.mpv) {
                    unawaited(_video?.setSmartFrame(v) ?? Future.value(false));
                  } else if (v) {
                    _hint('智能补帧仅 MPV 内核生效，切 MPV 后自动开启');
                  }
                  refresh();
                }, subtitle: 'libmpv interpolation，仅 MPV 内核'),
                sectionTitle('画面尺寸'),
                for (final (id, label) in const [
                  ('contain', '适应屏幕'),
                  ('cover', '填满屏幕'),
                  ('stretch', '拉伸'),
                ])
                  row(
                      label: label,
                      checked: _controls.videoFit == id,
                      onTap: () {
                        _controls.videoFit = id;
                        saveRefresh();
                      }),
                sectionTitle('画面比例'),
                for (final (id, label) in const [
                  ('original', '原始比例'),
                  ('16:9', '16:9'),
                  ('4:3', '4:3'),
                ])
                  row(
                      label: label,
                      checked: _controls.videoAspectMode == id,
                      onTap: () {
                        _controls.videoAspectMode = id;
                        saveRefresh();
                      }),
                row(
                    label: '重置缩放',
                    icon: Icons.center_focus_strong_outlined,
                    onTap: () => closeThen(_resetZoom)),
              ];

          List<Widget> skipPage() => [
                row(
                    label: '跳过片头片尾',
                    value: switch (_controls.skipMode) {
                      'auto' => '自动跳过',
                      'capsule' => '胶囊提示',
                      _ => '关',
                    },
                    onTap: () {
                      _controls.skipMode = switch (_controls.skipMode) {
                        'auto' => 'capsule',
                        'capsule' => 'off',
                        _ => 'auto',
                      };
                      saveRefresh();
                    }),
                row(
                    label: '片头 / 片尾秒数',
                    value: '$_effectiveIntroSec 秒 / $_effectiveOutroSec 秒',
                    subtitle: '点开标记页按剧调整、手动标记、看章节',
                    onTap: () => closeThen(_showSkipMarkSheet)),
                row(
                    label: '在线查找片头片尾时间',
                    value: '未接入',
                    enabled: false,
                    subtitle: '现有来源：Emby 章节/MediaSegments、手动标记、每剧秒数'),
              ];

          List<Widget> kernelPage() => [
                row(
                    label: '自动',
                    subtitle: '跟随设置→播放器设置的默认内核，失败自动换内核',
                    checked: _kernelOverride == null,
                    onTap: () async {
                      final def = await PlayerKernelSetting.ensureLoaded();
                      if (!ctx.mounted) return;
                      Navigator.pop(ctx);
                      _kernelOverride = null;
                      if (def != _activeKernel) {
                        await _switchKernel(def);
                        _kernelOverride = null;
                      }
                    }),
                for (final k in PlayerKernel.values)
                  if (k.available)
                    row(
                        label: k == PlayerKernel.system
                            ? 'AVPlayer（系统）'
                            : k.label.replaceAll(' 内核', ''),
                        subtitle: k.desc,
                        checked: _kernelOverride != null && _activeKernel == k,
                        onTap: () => closeThen(() => _switchKernel(k))),
                note('Emby 直链 iOS 默认 KSPlayer，失败自动切 MPV/系统；'
                    'AetherEngine 未注入、需 iOS 17.4+。手动选只影响本页，'
                    '默认内核在设置里改。'),
              ];

          List<Widget> infoPage() => [
                switchRow('显示视频信息', _controls.showVideoInfo, (v) {
                  _controls.showVideoInfo = v;
                  saveRefresh();
                }, subtitle: '进度条左上精简信息 + 右下媒体徽标'),
                switchRow('显示网速', _controls.osdNetSpeed, (v) {
                  _controls.osdNetSpeed = v;
                  if (v) _controls.osdEnabled = true;
                  saveRefresh();
                }),
                switchRow('媒体徽标', _controls.badgeEnabled, (v) {
                  _controls.badgeEnabled = v;
                  saveRefresh();
                }, subtitle: '分辨率/编码/声道等细项在设置→OSD信息显示里自选'),
              ];

          List<Widget> sleepPage() => [
                for (final min in const [0, 15, 30, 45, 60, 90, 120])
                  row(
                      label: min == 0 ? '关' : '$min 分钟后暂停',
                      checked: _sleepMinutes == min,
                      onTap: () {
                        _setSleepTimer(min);
                        refresh();
                      }),
              ];

          final body = switch (page) {
            'source' => sourcePage(),
            'subtitle' => subtitlePage(),
            'danmaku' => danmakuPage(),
            'danmakuList' => danmakuListPage(),
            'picture' => picturePage(),
            'skip' => skipPage(),
            'kernel' => kernelPage(),
            'info' => infoPage(),
            'sleep' => sleepPage(),
            _ => mainPage(),
          };

          return SafeArea(
            top: false,
            child: Container(
              height: MediaQuery.of(ctx).size.height * 0.88,
              decoration: const BoxDecoration(
                color: Color(0xFF1C1C1E),
                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 10, 8, 4),
                    child: Row(
                      children: [
                        if (page != 'main')
                          IconButton(
                            icon: const Icon(Icons.arrow_back_ios_new,
                                color: Colors.white, size: 20),
                            onPressed: () => setSheet(
                                () => page = page == 'danmakuList'
                                    ? 'danmaku'
                                    : 'main'),
                          )
                        else
                          const SizedBox(width: 32),
                        Expanded(
                          child: Text(titles[page] ?? '设置',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 17,
                                  fontWeight: FontWeight.w600)),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close,
                              color: Colors.white70, size: 22),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                      children: body,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _showDanmakuSettings() async {
    final settings = _danmakuSettings;
    if (settings == null) return;
    _hideTimer?.cancel();
    final savedKeyword =
        await DanmakuService.loadKeyword(widget.title, episode: _episode);
    if (!mounted) return;
    final keywordCtl = TextEditingController(
        text: savedKeyword.isNotEmpty
            ? savedKeyword
            : DanmakuService.cleanTitle(widget.title));
    final blockCtl = TextEditingController(text: settings.blockKeywords);
    await showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭弹幕设置',
      barrierColor: Colors.black38,
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (ctx, anim, secondary) => StatefulBuilder(
        builder: (ctx, setSheet) {
          void apply(void Function() change) {
            change();
            setSheet(() {});
            if (mounted) setState(() {});
            unawaited(settings.save());
          }

          Future<void> rematch() async {
            setSheet(() {});
            await _loadDanmaku(manual: true, onlineOnly: true);
            if (ctx.mounted) setSheet(() {});
            if (mounted) setState(() {});
          }

          String statusOf(String apiId) {
            for (final st in _danmakuApiStatuses) {
              if (st.apiId == apiId) return st.status;
            }
            return _danmakuLoading ? '正在匹配弹幕...' : '尚未匹配';
          }

          // 参考图式数值行：名称 值 ↺ [−|＋]
          Widget numRow(String label, String value, VoidCallback onReset,
              VoidCallback onMinus, VoidCallback onPlus) {
            Widget btn(IconData icon, VoidCallback onTap) => InkWell(
                  onTap: onTap,
                  borderRadius: BorderRadius.circular(14),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 6),
                    child: Icon(icon, size: 16, color: Colors.white),
                  ),
                );
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Row(
                children: [
                  Expanded(
                      child: Text(label,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 14))),
                  Text(value,
                      style: const TextStyle(
                          color: Colors.white70, fontSize: 13)),
                  IconButton(
                    icon: const Icon(Icons.refresh,
                        size: 15, color: Colors.white54),
                    visualDensity: VisualDensity.compact,
                    tooltip: '恢复默认',
                    onPressed: onReset,
                  ),
                  Container(
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      btn(Icons.remove, onMinus),
                      Container(
                          width: 1,
                          height: 16,
                          color: Colors.white.withValues(alpha: 0.2)),
                      btn(Icons.add, onPlus),
                    ]),
                  ),
                ],
              ),
            );
          }

          Widget choiceRow(String label, String current, String valueLabel,
              List<(String, String)> options, ValueChanged<String> onPick) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Row(
                children: [
                  Expanded(
                      child: Text(label,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 14))),
                  PopupMenuButton<String>(
                    initialValue: current,
                    onSelected: onPick,
                    itemBuilder: (_) => [
                      for (final o in options)
                        PopupMenuItem(value: o.$1, child: Text(o.$2)),
                    ],
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(valueLabel,
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 13)),
                      const Icon(Icons.chevron_right,
                          size: 16, color: Colors.white54),
                    ]),
                  ),
                ],
              ),
            );
          }

          Widget switchRow(String label, bool value,
              ValueChanged<bool> onChanged) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Expanded(
                      child: Text(label,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 14))),
                  Switch(value: value, onChanged: onChanged),
                ],
              ),
            );
          }

          Widget section(String title, List<Widget> children) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
                  child: Text(title,
                      style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                          fontWeight: FontWeight.w600)),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                        color: Colors.white.withValues(alpha: 0.12)),
                  ),
                  child: Column(children: children),
                ),
              ],
            );
          }

          Widget actionBtn(String label, VoidCallback onTap,
              {bool destructive = false, IconData? icon}) {
            final color = destructive ? Colors.redAccent : Colors.white;
            return Expanded(
              child: Material(
                color: destructive
                    ? Colors.redAccent.withValues(alpha: 0.12)
                    : Colors.white.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: onTap,
                  child: SizedBox(
                    height: 44,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (icon != null) ...[
                          Icon(icon, size: 16, color: color),
                          const SizedBox(width: 6),
                        ],
                        Flexible(
                          child: Text(label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: color, fontSize: 14)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }

          final width = MediaQuery.of(ctx).size.width;
          return Align(
            alignment: Alignment.centerRight,
            child: Material(
              color: const Color(0xFF1C1C1E),
              child: SizedBox(
                width: width > 440 ? 380 : width * 0.94,
                height: double.infinity,
                child: SafeArea(
                  child: Padding(
                    padding: EdgeInsets.only(
                        bottom: MediaQuery.of(ctx).viewInsets.bottom),
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
                      children: [
                        Row(
                          children: [
                            const Expanded(
                              child: Text('弹幕',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 18,
                                      fontWeight: FontWeight.w700)),
                            ),
                            Switch(
                              value: _danmakuOn,
                              onChanged: (v) {
                                if (v != _danmakuOn) _toggleDanmaku();
                                setSheet(() {});
                              },
                            ),
                            IconButton(
                              icon: const Icon(Icons.close,
                                  color: Colors.white70),
                              onPressed: () => Navigator.pop(ctx),
                            ),
                          ],
                        ),
                        section('搜索弹幕', [
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Row(
                              children: [
                                Expanded(
                                  child: ClearableSearchField(
                                    controller: keywordCtl,
                                    style: const TextStyle(
                                        color: Colors.white, fontSize: 14),
                                    decoration: InputDecoration(
                                      hintText: '搜索词，默认按片名匹配',
                                      hintStyle: const TextStyle(
                                          color: Colors.white38),
                                      prefixIcon: const Icon(Icons.search,
                                          size: 18, color: Colors.white54),
                                      filled: true,
                                      fillColor: Colors.white
                                          .withValues(alpha: 0.08),
                                      isDense: true,
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                              horizontal: 12, vertical: 12),
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                        borderSide: BorderSide.none,
                                      ),
                                    ),
                                    textInputAction: TextInputAction.search,
                                    onSubmitted: (_) async {
                                      // 点搜索收键盘（回车与按钮一致）
                                      FocusScope.of(ctx).unfocus();
                                      await DanmakuService.saveKeyword(
                                          widget.title, keywordCtl.text, episode: _episode);
                                      await rematch();
                                    },
                                  ),
                                ),
                                const SizedBox(width: 10),
                                FilledButton(
                                  onPressed: () async {
                                    FocusScope.of(ctx).unfocus();
                                    await DanmakuService.saveKeyword(
                                        widget.title, keywordCtl.text, episode: _episode);
                                    await rematch();
                                  },
                                  style: FilledButton.styleFrom(
                                    minimumSize: const Size(64, 44),
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(12)),
                                  ),
                                  child: const Text('搜索'),
                                ),
                              ],
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              children: [
                                actionBtn('恢复默认词', () async {
                                  keywordCtl.text =
                                      DanmakuService.cleanTitle(widget.title);
                                  await DanmakuService.saveKeyword(
                                      widget.title, '',
                                      episode: _episode);
                                  await rematch();
                                }, icon: Icons.restart_alt),
                                const SizedBox(width: 10),
                                actionBtn('导入弹幕', () async {
                                  try {
                                    final result = await FilePick.pick(
                                      type: FileType.custom,
                                      allowedExtensions: const [
                                        'xml', 'json', 'ass'
                                      ],
                                    );
                                    final f = result?.files.firstOrNull;
                                    if (f == null || f.path == null) return;
                                    final content = utf8.decode(
                                        await File(f.path!).readAsBytes(),
                                        allowMalformed: true);
                                    final n =
                                        await DanmakuLocal.importForTitle(
                                            widget.title, f.name, content,
                                            episode: _episode);
                                    if (n > 0) {
                                      await _loadDanmaku(manual: true);
                                      if (ctx.mounted) setSheet(() {});
                                    } else {
                                      _hint('导入失败：文件里没找到弹幕');
                                      Future.delayed(
                                          const Duration(seconds: 2),
                                          _clearHint);
                                    }
                                  } catch (e) {
                                    _hint('导入弹幕失败：$e');
                                    Future.delayed(
                                        const Duration(seconds: 2),
                                        _clearHint);
                                  }
                                }, icon: Icons.file_upload_outlined),
                              ],
                            ),
                          ),
                          if (_danmakuMatched.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text('当前匹配：$_danmakuMatched',
                                  style: const TextStyle(
                                      color: Colors.white54, fontSize: 12)),
                            )
                          else if (_danmakuReason.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(_danmakuReason,
                                  style: const TextStyle(
                                      color: Colors.white54, fontSize: 12)),
                            ),
                        ]),
                        section('关闭弹幕', [
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Row(
                              children: [
                                actionBtn('禁用弹幕', () {
                                  if (_danmakuOn) _toggleDanmaku();
                                  Navigator.pop(ctx);
                                }, icon: Icons.visibility_off_outlined),
                                const SizedBox(width: 10),
                                actionBtn('永久禁用', () async {
                                  final ok = await showDialog<bool>(
                                    context: ctx,
                                    builder: (dctx) => AlertDialog(
                                      title: const Text('永久禁用弹幕？'),
                                      content: const Text(
                                          '之后所有视频都不显示弹幕，设置里可重新开启。'),
                                      actions: [
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(dctx, false),
                                            child: const Text('取消')),
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(dctx, true),
                                            child: const Text('永久禁用',
                                                style: TextStyle(
                                                    color: Colors.redAccent))),
                                      ],
                                    ),
                                  );
                                  if (ok != true || !ctx.mounted) return;
                                  apply(() {
                                    settings.enabled = false;
                                    _danmakuOn = false;
                                  });
                                  Navigator.pop(ctx);
                                  _hint('已永久禁用弹幕，设置里可重新开启');
                                  Future.delayed(
                                      const Duration(seconds: 2), _clearHint);
                                },
                                    destructive: true,
                                    icon: Icons.block_outlined),
                              ],
                            ),
                          ),
                        ]),
                        section('弹幕源（点选单独使用，开关多选）', [
                          ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: const Text('默认（弹弹play）',
                                style: TextStyle(
                                    color: Colors.white, fontSize: 14)),
                            subtitle: Text(
                                settings.customApiEnabled
                                    ? '未启用'
                                    : statusOf('default'),
                                style: const TextStyle(
                                    color: Colors.white54, fontSize: 12)),
                            trailing: !settings.customApiEnabled
                                ? const Icon(Icons.check,
                                    color: Colors.tealAccent, size: 18)
                                : null,
                            onTap: () async {
                              apply(() => settings.customApiEnabled = false);
                              await rematch();
                            },
                          ),
                          for (var i = 0; i < settings.apis.length; i++)
                            ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                  'API-${i + 1} · ${settings.apis[i].name}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 14)),
                              subtitle: Text(
                                  settings.customApiEnabled &&
                                          settings.apis[i].enabled
                                      ? statusOf(settings.apis[i].id)
                                      : '未启用',
                                  style: const TextStyle(
                                      color: Colors.white54, fontSize: 12)),
                              trailing: Switch(
                                value: settings.customApiEnabled &&
                                    settings.apis[i].enabled,
                                onChanged: (v) async {
                                  final onCount = settings.apis
                                      .where((a) => a.enabled)
                                      .length;
                                  if (!v &&
                                      settings.customApiEnabled &&
                                      onCount <= 1) {
                                    _hint('至少保留一个弹幕源');
                                    Future.delayed(
                                        const Duration(seconds: 2),
                                        _clearHint);
                                    return;
                                  }
                                  apply(() {
                                    settings.customApiEnabled = true;
                                    settings.apis[i].enabled = v;
                                  });
                                  await rematch();
                                },
                              ),
                              onTap: () async {
                                apply(() {
                                  settings.customApiEnabled = true;
                                  for (var j = 0;
                                      j < settings.apis.length;
                                      j++) {
                                    settings.apis[j].enabled = j == i;
                                  }
                                });
                                await rematch();
                              },
                            ),
                          if (settings.apis.isEmpty)
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 8),
                              child: Text('还没添加自定义弹幕源，设置里可添加',
                                  style: TextStyle(
                                      color: Colors.white54, fontSize: 12)),
                            ),
                          if (settings.apis.length > 1)
                            switchRow('合并查询', settings.mergeApis, (v) async {
                              apply(() => settings.mergeApis = v);
                              await rematch();
                            }),
                          for (final st in _danmakuApiStatuses)
                            if (st.apiId == 'local')
                              ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                title: Text(st.apiName,
                                    style: const TextStyle(
                                        color: Colors.white, fontSize: 14)),
                                subtitle: Text(st.status,
                                    style: const TextStyle(
                                        color: Colors.white54, fontSize: 12)),
                              ),
                        ]),
                        if (_danmakuCandidates.isNotEmpty)
                          section('手动选择匹配（选后记住）', [
                            for (final c in _danmakuCandidates)
                              ListTile(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                title: Text(c.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        color: Colors.white, fontSize: 14)),
                                subtitle: Text(
                                    '相似度 ${(c.score * 100).round()}%'
                                    '${c.year != null ? ' · ${c.year}' : ''}'
                                    '${c.episodeCount != null ? ' · ${c.episodeCount}集' : ''}'
                                    '${c.apiName.isEmpty ? '' : ' · ${c.apiName}'}',
                                    style: const TextStyle(
                                        color: Colors.white54, fontSize: 12)),
                                trailing: const Icon(Icons.chevron_right,
                                    color: Colors.white54),
                                onTap: () async {
                                  await _pickDanmaku(c);
                                  if (ctx.mounted) setSheet(() {});
                                },
                              ),
                          ]),
                        section('显示', [
                          numRow(
                              '延迟显示',
                              '${settings.delaySec.round()} s',
                              () => apply(() => settings.delaySec = 0),
                              () => apply(() => settings.delaySec =
                                  (settings.delaySec - 1).clamp(-30, 30).toDouble()),
                              () => apply(() => settings.delaySec =
                                  (settings.delaySec + 1).clamp(-30, 30).toDouble())),
                          numRow(
                              '字体大小',
                              '${settings.fontSize.round()}',
                              () => apply(() => settings.fontSize = 18),
                              () => apply(() => settings.fontSize =
                                  (settings.fontSize - 1).clamp(12, 28).toDouble()),
                              () => apply(() => settings.fontSize =
                                  (settings.fontSize + 1).clamp(12, 28).toDouble())),
                          numRow(
                              '描边大小',
                              settings.strokeWidth.toStringAsFixed(1),
                              () => apply(() => settings.strokeWidth = 2.0),
                              () => apply(() => settings.strokeWidth =
                                  (settings.strokeWidth - 0.5)
                                      .clamp(0, 3)
                                      .toDouble()),
                              () => apply(() => settings.strokeWidth =
                                  (settings.strokeWidth + 0.5)
                                      .clamp(0, 3)
                                      .toDouble())),
                          numRow(
                              '间距大小',
                              '${(settings.spacing * 100).round()}%',
                              () => apply(() => settings.spacing = 0.95),
                              () => apply(() => settings.spacing =
                                  (settings.spacing - 0.1)
                                      .clamp(0.5, 2.0)
                                      .toDouble()),
                              () => apply(() => settings.spacing =
                                  (settings.spacing + 0.1)
                                      .clamp(0.5, 2.0)
                                      .toDouble())),
                          numRow(
                              '弹幕速度',
                              '${(settings.speed * 100).round()}%',
                              () => apply(() => settings.speed = 1.0),
                              () => apply(() => settings.speed =
                                  (settings.speed - 0.1)
                                      .clamp(0.5, 2.0)
                                      .toDouble()),
                              () => apply(() => settings.speed =
                                  (settings.speed + 0.1)
                                      .clamp(0.5, 2.0)
                                      .toDouble())),
                          numRow(
                              '不透明度',
                              '${(settings.opacity * 100).round()}%',
                              () => apply(() => settings.opacity = 0.95),
                              () => apply(() => settings.opacity =
                                  (settings.opacity - 0.05)
                                      .clamp(0.1, 1.0)
                                      .toDouble()),
                              () => apply(() => settings.opacity =
                                  (settings.opacity + 0.05)
                                      .clamp(0.1, 1.0)
                                      .toDouble())),
                          numRow(
                              '显示区域',
                              '${(settings.area * 100).toStringAsFixed(settings.area * 100 % 1 == 0 ? 0 : 1)}%',
                              () => apply(() => settings.area = 0.6),
                              () => apply(() => settings.area =
                                  (settings.area - 0.025)
                                      .clamp(0.25, 1.0)
                                      .toDouble()),
                              () => apply(() => settings.area =
                                  (settings.area + 0.025)
                                      .clamp(0.25, 1.0)
                                      .toDouble())),
                          choiceRow(
                              '弹幕字体',
                              settings.fontFamily,
                              switch (settings.fontFamily) {
                                'monospace' => '等宽',
                                'serif' => '衬线',
                                _ => '默认',
                              },
                              const [
                                ('default', '默认'),
                                ('monospace', '等宽'),
                                ('serif', '衬线'),
                              ],
                              (v) => apply(() => settings.fontFamily = v)),
                          choiceRow(
                              '弹幕颜色',
                              settings.colorMode,
                              switch (settings.colorMode) {
                                'white' => '白色',
                                'yellow' => '黄色',
                                'cyan' => '青色',
                                'green' => '绿色',
                                'pink' => '粉色',
                                _ => '自动',
                              },
                              const [
                                ('auto', '自动'),
                                ('white', '白色'),
                                ('yellow', '黄色'),
                                ('cyan', '青色'),
                                ('green', '绿色'),
                                ('pink', '粉色'),
                              ],
                              (v) => apply(() => settings.colorMode = v)),
                        ]),
                        section('弹幕筛选', [
                          switchRow('浮动弹幕', settings.showScroll,
                              (v) => apply(() => settings.showScroll = v)),
                          switchRow('顶部弹幕', settings.showTop,
                              (v) => apply(() => settings.showTop = v)),
                          switchRow('底部弹幕', settings.showBottom,
                              (v) => apply(() => settings.showBottom = v)),
                          switchRow('防挡人', settings.antiBlock,
                              (v) => apply(() => settings.antiBlock = v)),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: TextField(
                              controller: blockCtl,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 14),
                              decoration: InputDecoration(
                                hintText: '屏蔽词，逗号分隔，如：广告,剧透',
                                hintStyle:
                                    const TextStyle(color: Colors.white38),
                                filled: true,
                                fillColor:
                                    Colors.white.withValues(alpha: 0.08),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 12),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                              onChanged: (v) =>
                                  apply(() => settings.blockKeywords = v),
                            ),
                          ),
                        ]),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
      transitionBuilder: (ctx, anim, secondary, child) => SlideTransition(
        position: Tween<Offset>(
                begin: const Offset(0.25, 0), end: Offset.zero)
            .animate(anim),
        child: FadeTransition(opacity: anim, child: child),
      ),
    );
    keywordCtl.dispose();
    blockCtl.dispose();
    if (mounted) _armHideTimer();
  }


  /// 截图当前画面保存到相册（RepaintBoundary 抓视频纹理）。
  Future<void> _screenshot() async {
    try {
      final boundary = _shotKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (boundary == null) throw Exception('画面未就绪');
      final image = await boundary.toImage(pixelRatio: 2.0);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null || data.lengthInBytes < 1024) {
        throw Exception('截到的画面为空（该播放内核不支持截图）');
      }
      await Gal.putImageBytes(data.buffer.asUint8List(),
          album: 'Sorce');
      _hint('截图已保存到相册');
    } catch (e) {
      _hint('截图失败：$e');
    }
    Future.delayed(const Duration(seconds: 2), _clearHint);
    _armHideTimer();
  }

  double _restoreSpeed() {
    switch (_controls.longPressRestore) {
      case 'one':
        return 1.0;
      case 'default':
        return _speed;
      default:
        return _speedBeforeLongPress;
    }
  }

  void _seekBy(int sec) {
    final v = _video;
    if (v == null) return;
    var t = v.value.position + Duration(seconds: sec);
    if (t < Duration.zero) t = Duration.zero;
    final dur = v.value.duration;
    if (dur > Duration.zero && t > dur) t = dur;
    _seekTo(t);
    if (_controls.promptSeek) {
      _hint('${sec >= 0 ? '+' : ''}$sec 秒 · ${_fmt(t.inSeconds)}');
    }
    Future.delayed(const Duration(milliseconds: 800), _clearHint);
    _armHideTimer();
  }

  /// 按钮在当前上下文是否可用（不可用的不渲染，不留灰按钮占位）：
  /// 下一集/选集要有播放上下文，画中画要开关开且平台支持，
  /// 跳过标记只对点播（直播无片头片尾概念）。
  bool _buttonAvailable(String key) {
    switch (key) {
      case 'next':
        return _hasNext;
      case 'episodes':
        return _hasContext;
      case 'cast':
        return true;
      case 'pip':
        return _pipEnabled && (Platform.isIOS || Platform.isAndroid);
      case 'skipMark':
        return widget.record;
      default:
        return true;
    }
  }

  Widget _customButton(String key, KernelVideoController v) {
    switch (key) {
      case 'next':
        return GlassCircleButton(
          icon: Icons.skip_next,
          size: 38,
          iconSize: 20,
          overlay: true,
          tooltip: '下一集',
          onPressed: _hasNext ? () => _playEpisode(_lineIdx, _epIdx + 1) : null,
        );
      case 'seekBack':
        return GlassCircleButton(
          icon: Icons.replay_10,
          size: 38,
          iconSize: 20,
          overlay: true,
          tooltip: '快退 ${_controls.backSec} 秒',
          onPressed: () => _seekBy(-_controls.backSec),
        );
      case 'seekForward':
        return GlassCircleButton(
          icon: Icons.forward_10,
          size: 38,
          iconSize: 20,
          overlay: true,
          tooltip: '快进 ${_controls.forwardSec} 秒',
          onPressed: () => _seekBy(_controls.forwardSec),
        );
      case 'screenshot':
        // 与投屏/小窗等 IconButton 一致（图标 22），不再用大玻璃圆钮
        return IconButton(
          padding: EdgeInsets.zero,
          constraints: BoxConstraints.tightFor(width: 28, height: 32),
          tooltip: '截图',
          icon: const Icon(Icons.photo_camera_outlined,
              color: Colors.white, size: 22),
          onPressed: _screenshot,
        );
      case 'episodes':
        return TextButton(
          onPressed: _hasContext ? _showEpisodes : null,
          child: const Text('选集', style: TextStyle(color: Colors.white)),
        );
      case 'skipMark':
        return TextButton(
          onPressed: _showSkipMarkSheet,
          child: const Text('跳过标记',
              style: TextStyle(color: Colors.white)),
        );
      case 'cast':
        return IconButton(
          padding: EdgeInsets.zero,
          constraints: BoxConstraints.tightFor(width: 28, height: 32),
          tooltip: _castDevice != null ? '投屏中：${_castDevice!.name}' : '投屏',
          icon: Icon(
              _castDevice != null ? Icons.cast_connected : Icons.cast,
              color: _castDevice != null ? Colors.tealAccent : Colors.white,
              size: 22),
          onPressed: _showCastSheet,
        );
      case 'pip':
        return IconButton(
          padding: EdgeInsets.zero,
          constraints: BoxConstraints.tightFor(width: 28, height: 32),
          tooltip: '画中画',
          icon: const Icon(Icons.picture_in_picture_alt,
              color: Colors.white, size: 22),
          // Emby 延迟 PiP 未 setup 时也可点，_startPip 内先 setup
          onPressed: _pipCanStart &&
                  (_pipReadyForCurrent || _isEmbyStream(_url))
              ? _startPip
              : null,
        );
      case 'fullscreen':
        return IconButton(
          padding: EdgeInsets.zero,
          constraints: BoxConstraints.tightFor(width: 28, height: 32),
          tooltip: _landscape ? '退出全屏' : '转屏/全屏',
          icon: Icon(
              _landscape ? Icons.fullscreen_exit : Icons.fullscreen,
              color: Colors.white,
              size: 22),
          onPressed: _toggleFullscreen,
        );
      default:
        return const SizedBox.shrink();
    }
  }


  // ---- DLNA 投屏 ----
  Future<void> _showCastSheet() async {
    if (_castDevice != null) {
      _showCastControls();
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        var searching = true;
        var devices = <CastDevice>[];
        String? error;
        var started = false;
        return StatefulBuilder(builder: (ctx, setSheet) {
          Future<void> scan() async {
            setSheet(() {
              searching = true;
              error = null;
            });
            try {
              final found = await DlnaCast.discover();
              if (!ctx.mounted) return;
              setSheet(() {
                devices = found;
                searching = false;
              });
            } catch (e) {
              if (!ctx.mounted) return;
              setSheet(() {
                error = '$e';
                searching = false;
              });
            }
          }

          if (!started) {
            started = true;
            WidgetsBinding.instance.addPostFrameCallback((_) => scan());
          }
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(children: [
                    Text('投屏到电视',
                        style: Theme.of(ctx).textTheme.titleMedium),
                    const Spacer(),
                    IconButton(
                      tooltip: '重新搜索',
                      icon: const Icon(Icons.refresh),
                      onPressed: searching ? null : scan,
                    ),
                  ]),
                  const Text(
                    '手机和电视连同一 Wi-Fi。iOS 首次要允许「本地网络」权限。'
                    'AirPlay 请用控制中心镜像；Chromecast 电视一般也支持 DLNA，在下面选它即可。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 12),
                  if (searching)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (error != null) ...[
                    Text(error!, style: const TextStyle(color: Colors.red)),
                    const SizedBox(height: 8),
                    FilledButton(onPressed: scan, child: const Text('重试搜索')),
                  ] else if (devices.isEmpty) ...[
                    const Text('没搜到设备。确认电视已开机、和手机同一 Wi-Fi，'
                        '电视设置里 DLNA/投屏功能已打开，然后重新搜索。'),
                    const SizedBox(height: 8),
                    FilledButton(onPressed: scan, child: const Text('重新搜索')),
                  ] else
                    for (final d in devices)
                      ListTile(
                        leading: const Icon(Icons.tv),
                        title: Text(d.name),
                        subtitle: Text(d.model.isEmpty
                            ? Uri.parse(d.location).host
                            : d.model),
                        onTap: () {
                          Navigator.pop(ctx);
                          unawaited(_startCast(d));
                        },
                      ),
                ],
              ),
            ),
          );
        });
      },
    );
  }

  Future<void> _startCast(CastDevice d) async {
    setState(() {
      _castDevice = d;
      _castBusy = true;
    });
    final pos = _video?.value.position ?? Duration.zero;
    await _video?.pause();
    final ok = await _castCurrent(startAt: pos);
    if (!ok && mounted) {
      // 失败保留设备选择，控制条里可重试/断开
      _showCastControls();
    }
  }

  /// 把当前集推到电视。成功 true；失败弹提示并返回 false。
  Future<bool> _castCurrent({required Duration startAt}) async {
    final d = _castDevice;
    if (d == null) return false;
    setState(() => _castBusy = true);
    try {
      final tvUrl = await CastRelay.urlForTv(_url, _headers);
      await DlnaCast.play(d, tvUrl,
          title: _displayTitle, startAt: startAt);
      _castPlaying = true;
      _castPos = startAt;
      _castTimer?.cancel();
      _castTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        unawaited(_pollCast());
      });
      unawaited(_pollCast());
      try {
        _castVolume = await DlnaCast.volume(d);
      } catch (_) {}
      if (mounted) {
        setState(() => _castBusy = false);
        _hint('已投屏到 ${d.name}');
        Future.delayed(const Duration(seconds: 2), _clearHint);
      }
      return true;
    } catch (e) {
      if (mounted) {
        setState(() => _castBusy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('投屏失败：$e'),
          action: SnackBarAction(
            label: '重试',
            onPressed: () => unawaited(_castCurrent(startAt: startAt)),
          ),
          duration: const Duration(seconds: 8),
        ));
      }
      return false;
    }
  }

  Future<void> _pollCast() async {
    final d = _castDevice;
    if (d == null) return;
    try {
      final p = await DlnaCast.position(d);
      if (!mounted || _castDevice != d) return;
      setState(() {
        _castPos = p.position;
        if (p.duration > Duration.zero) _castDur = p.duration;
        if (p.state == 'PLAYING') _castPlaying = true;
        if (p.state == 'PAUSED_PLAYBACK') _castPlaying = false;
      });
    } catch (_) {
      // 电视关机/断网时轮询失败不刷屏，控制操作时再报错
    }
  }

  Future<void> _castToggle() async {
    final d = _castDevice;
    if (d == null) return;
    try {
      if (_castPlaying) {
        await DlnaCast.pause(d);
        setState(() => _castPlaying = false);
      } else {
        await DlnaCast.resume(d);
        setState(() => _castPlaying = true);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('控制失败：$e')));
      }
    }
  }

  Future<void> _stopCast({bool resumeLocal = true}) async {
    final d = _castDevice;
    _castTimer?.cancel();
    final pos = _castPos;
    setState(() {
      _castDevice = null;
      _castPlaying = false;
    });
    if (d != null) {
      try {
        await DlnaCast.stop(d);
      } catch (_) {}
    }
    if (resumeLocal && mounted && _video != null) {
      if (pos.inSeconds > 3) await _video!.seekTo(pos);
      await _video!.play();
      _hint('已断开投屏，手机继续播放');
      Future.delayed(const Duration(seconds: 2), _clearHint);
    }
  }

  void _showCastControls() {
    final d = _castDevice;
    if (d == null) return;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        // 轮询更新时重建：借 _castTimer 节奏手动刷新
        Timer(const Duration(seconds: 1), () {
          if (ctx.mounted) setSheet(() {});
        });
        final dur = _castDur.inSeconds > 0
            ? _castDur
            : (_video?.value.duration ?? Duration.zero);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  const Icon(Icons.cast_connected),
                  const SizedBox(width: 8),
                  Expanded(
                      child: Text('投屏中 · ${d.name}',
                          style: Theme.of(ctx).textTheme.titleMedium)),
                  if (_castBusy)
                    const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                ]),
                const SizedBox(height: 8),
                Text('$_displayTitle  '
                    '${_fmt(_castPos.inSeconds)} / ${_fmt(dur.inSeconds)}'),
                Slider(
                  value: dur.inSeconds > 0
                      ? (_castPos.inSeconds / dur.inSeconds).clamp(0.0, 1.0)
                      : 0,
                  onChanged: dur.inSeconds > 0
                      ? (x) => setSheet(() => _castPos =
                          Duration(seconds: (x * dur.inSeconds).round()))
                      : null,
                  onChangeEnd: (x) async {
                    final target =
                        Duration(seconds: (x * dur.inSeconds).round());
                    try {
                      await DlnaCast.seek(d, target);
                    } catch (e) {
                      if (ctx.mounted) {
                        ScaffoldMessenger.of(ctx).showSnackBar(
                            SnackBar(content: Text('跳转失败：$e')));
                      }
                    }
                  },
                ),
                if (_castVolume != null)
                  Row(children: [
                    const Icon(Icons.volume_up, size: 20),
                    Expanded(
                      child: Slider(
                        value: _castVolume!.toDouble(),
                        min: 0,
                        max: 100,
                        onChanged: (x) =>
                            setSheet(() => _castVolume = x.round()),
                        onChangeEnd: (x) async {
                          try {
                            await DlnaCast.setVolume(d, x.round());
                          } catch (_) {}
                        },
                      ),
                    ),
                    Text('$_castVolume'),
                  ]),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    IconButton(
                      tooltip: _castPlaying ? '暂停' : '播放',
                      iconSize: 36,
                      icon: Icon(
                          _castPlaying ? Icons.pause : Icons.play_arrow),
                      onPressed: () async {
                        await _castToggle();
                        if (ctx.mounted) setSheet(() {});
                      },
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.refresh),
                      label: const Text('重新投屏'),
                      onPressed: () {
                        Navigator.pop(ctx);
                        unawaited(_castCurrent(startAt: _castPos));
                      },
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.cast),
                      label: const Text('断开'),
                      onPressed: () {
                        Navigator.pop(ctx);
                        unawaited(_stopCast());
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      }),
    );
  }

  /// 选集面板（参考图）：右侧毛玻璃抽屉，每集剧照缩略图 +
  /// S01E01 第x集 + 基本信息，当前集白底高亮描边；多季/多
  /// 线路顶部胶囊切换。点播源无剧照/信息时海报兜底、只显集名。
  void _showEpisodes() {
    if (!_hasContext) return;
    var selLine = _lineIdx.clamp(0, widget.lines.length - 1);
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '选集',
      barrierColor: Colors.black.withValues(alpha: 0.25),
      transitionDuration: const Duration(milliseconds: 260),
      pageBuilder: (ctx, _, __) {
        final size = MediaQuery.sizeOf(ctx);
        final landscape = size.width > size.height;
        final panelW = landscape
            ? (size.width * 0.42).clamp(340.0, 460.0)
            : (size.width * 0.88).clamp(300.0, 420.0);
        return StatefulBuilder(builder: (ctx, setPanel) {
          final eps = widget.lines[selLine].$2;
          final cards = selLine < widget.episodeCards.length
              ? widget.episodeCards[selLine]
              : const <({String image, String title, String info})>[];
          final scrollCtl = ScrollController(
            initialScrollOffset: selLine == _lineIdx
                ? (_epIdx * 84.0 - 160).clamp(0.0, double.infinity)
                : 0,
          );
          return Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                  0, landscape ? 10 : 48, 10, landscape ? 10 : 32),
              child: SizedBox(
                width: panelW,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(26),
                  child: BackdropFilter(
                    filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            Colors.white.withValues(alpha: 0.82),
                            Colors.white.withValues(alpha: 0.62),
                          ],
                        ),
                        borderRadius: BorderRadius.circular(26),
                        border: Border.all(
                            color: Colors.white.withValues(alpha: 0.75),
                            width: 0.8),
                      ),
                      child: Material(
                        color: Colors.transparent,
                        child: Column(
                          children: [
                            if (widget.lines.length > 1)
                              SizedBox(
                                height: 52,
                                child: ListView.separated(
                                  scrollDirection: Axis.horizontal,
                                  padding: const EdgeInsets.fromLTRB(
                                      14, 12, 14, 4),
                                  itemCount: widget.lines.length,
                                  separatorBuilder: (_, __) =>
                                      const SizedBox(width: 8),
                                  itemBuilder: (_, li) {
                                    final sel = li == selLine;
                                    return GestureDetector(
                                      onTap: () =>
                                          setPanel(() => selLine = li),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 14, vertical: 7),
                                        decoration: BoxDecoration(
                                          color: sel
                                              ? const Color(0xFF111114)
                                              : Colors.white
                                                  .withValues(alpha: 0.55),
                                          borderRadius:
                                              BorderRadius.circular(999),
                                          border: Border.all(
                                              color: Colors.white
                                                  .withValues(alpha: 0.8),
                                              width: 0.8),
                                        ),
                                        child: Text(widget.lines[li].$1,
                                            style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: sel
                                                    ? FontWeight.w600
                                                    : FontWeight.normal,
                                                color: sel
                                                    ? Colors.white
                                                    : const Color(
                                                        0xFF1C1C1E))),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            Expanded(
                              child: ListView.builder(
                                controller: scrollCtl,
                                padding: EdgeInsets.fromLTRB(12,
                                    widget.lines.length > 1 ? 6 : 14, 12, 14),
                                itemCount: eps.length,
                                itemBuilder: (_, ei) {
                                  final card =
                                      ei < cards.length ? cards[ei] : null;
                                  final current =
                                      selLine == _lineIdx && ei == _epIdx;
                                  final title = (card?.title.isNotEmpty ??
                                          false)
                                      ? card!.title
                                      : eps[ei].$1;
                                  final info = card?.info ?? '';
                                  final img = (card?.image.isNotEmpty ??
                                          false)
                                      ? card!.image
                                      : widget.pic;
                                  return Padding(
                                    padding:
                                        const EdgeInsets.only(bottom: 8),
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(18),
                                      onTap: () {
                                        Navigator.pop(ctx);
                                        if (!current) {
                                          _playEpisode(selLine, ei);
                                        }
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.all(8),
                                        decoration: BoxDecoration(
                                          color: current
                                              ? Colors.white
                                                  .withValues(alpha: 0.92)
                                              : Colors.white
                                                  .withValues(alpha: 0.34),
                                          borderRadius:
                                              BorderRadius.circular(18),
                                          border: Border.all(
                                            color: current
                                                ? Colors.white
                                                : Colors.white
                                                    .withValues(alpha: 0.45),
                                            width: current ? 1.6 : 0.8,
                                          ),
                                          boxShadow: current
                                              ? [
                                                  BoxShadow(
                                                    color: Colors.black
                                                        .withValues(
                                                            alpha: 0.10),
                                                    blurRadius: 14,
                                                    offset:
                                                        const Offset(0, 4),
                                                  ),
                                                ]
                                              : null,
                                        ),
                                        child: Row(
                                          children: [
                                            ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                              child: SizedBox(
                                                width: 112,
                                                height: 63,
                                                child: img.isEmpty
                                                    ? const ColoredBox(
                                                        color:
                                                            Color(0xFFE4E4EA),
                                                        child: Icon(
                                                            Icons
                                                                .movie_outlined,
                                                            color: Color(
                                                                0xFF8E8E93)),
                                                      )
                                                    : CoverImage(
                                                        url: img,
                                                        fallbackUrl:
                                                            widget.pic,
                                                        width: 112,
                                                        height: 63,
                                                        cacheWidth: 360,
                                                        placeholder:
                                                            const ColoredBox(
                                                          color: Color(
                                                              0xFFE4E4EA),
                                                        ),
                                                      ),
                                              ),
                                            ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                mainAxisSize:
                                                    MainAxisSize.min,
                                                children: [
                                                  Text(title,
                                                      maxLines: 1,
                                                      overflow: TextOverflow
                                                          .ellipsis,
                                                      style: const TextStyle(
                                                          fontSize: 15,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          color: Color(
                                                              0xFF1C1C1E))),
                                                  if (info.isNotEmpty) ...[
                                                    const SizedBox(height: 4),
                                                    Text(info,
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: const TextStyle(
                                                            fontSize: 12.5,
                                                            color: Color(
                                                                0xFF6E6E73))),
                                                  ],
                                                ],
                                              ),
                                            ),
                                            if (current)
                                              const Icon(Icons.equalizer,
                                                  size: 18,
                                                  color: Color(0xFF007AFF)),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        });
      },
      transitionBuilder: (ctx, anim, _, child) => SlideTransition(
        position: Tween<Offset>(
                begin: const Offset(1.05, 0), end: Offset.zero)
            .animate(CurvedAnimation(
                parent: anim, curve: Curves.easeOutCubic)),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = _video;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_exitPlayer());
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: _error != null
            ? _withEdgeBack(Stack(
                children: [
                  Positioned(
                    top: 0,
                    left: 0,
                    child: IconButton(
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      onPressed: () => unawaited(_exitPlayer()),
                    ),
                  ),
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('播放失败',
                              style: TextStyle(
                                  color: Colors.white, fontSize: 18)),
                          const SizedBox(height: 12),
                          Text(_error!,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                  color: Colors.white54, fontSize: 12)),
                          if (_hasContext) ...[
                            const SizedBox(height: 20),
                            FilledButton(
                              onPressed: _switching
                                  ? null
                                  : () => _resolveAndOpen(_lineIdx, _epIdx,
                                      initial: _video == null),
                              child: const Text('重试'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ))
            : v == null
                ? _withEdgeBack(Stack(
                    children: [
                      Positioned(
                        top: 0,
                        left: 0,
                        child: IconButton(
                          icon:
                              const Icon(Icons.arrow_back, color: Colors.white),
                          onPressed: () => unawaited(_exitPlayer()),
                        ),
                      ),
                      // 开播/解析中：菊花转圈 + 网速，无其他文字
                      _loadingOverlay(),
                    ],
                  ))
                : LayoutBuilder(
                    builder: (ctx, constraints) =>
                        _buildPlayer(ctx, v, constraints.maxWidth),
                  ),
      ),
      ),
    );
  }

  Widget _buildPlayer(
      BuildContext context, KernelVideoController v, double width) {
    // OSD「仅横屏」只管时间/电量等项；网速常驻，竖屏也持续显示
    final osdLandscapeOk = !_controls.osdOnlyLandscape ||
        MediaQuery.of(context).orientation == Orientation.landscape;
    final pos = _seekPreview ?? v.value.position;
    final dur = v.value.duration;
    // 跳过胶囊/预览气泡的预计算（Positioned 必须直属 Stack，不能包 Builder）
    final skipSeg =
        (!_locked && _seekPreview == null) ? _visibleSkipSegment() : null;
    final subtitleOverlay = _subtitleOverlay(v);
    final seekTarget = _seekPreview;
    var seekSub = '';
    if (seekTarget != null && dur.inSeconds > 0) {
      final delta = seekTarget.inSeconds - v.value.position.inSeconds;
      final chapter = _chapterNameAt(seekTarget.inSeconds.toDouble());
      var segLabel = '';
      for (final seg in _skipSegments(dur.inSeconds.toDouble())) {
        if (seekTarget.inSeconds >= seg.$3 &&
            seekTarget.inSeconds < seg.$4) {
          segLabel = seg.$1 == 'intro' ? '片头' : '片尾';
        }
      }
      seekSub = [
        if (delta != 0) '${delta > 0 ? '+' : ''}$delta 秒',
        if (segLabel.isNotEmpty) segLabel,
        if (chapter.isNotEmpty) chapter,
      ].join(' · ');
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        // 画面尺寸/比例（播放设置面板→画面）：适应=完整显示，
        // 填满=裁切铺满，拉伸=铺满变形；比例可强制 16:9/4:3
        Positioned.fill(
          child: ClipRect(
            child: Transform.translate(
              offset: _zoomOffset,
              child: Transform.scale(
                scale: _zoomScale,
                child: _videoSurface(v),
              ),
            ),
          ),
        ),
        // 外挂/翻译字幕覆盖层（在弹幕之下、画面之上）
        if (subtitleOverlay != null)
          Positioned(
            left: 24,
            right: 24,
            bottom: switch (_controls.subtitlePosition) {
              'lower' => 130.0,
              'top' => null,
              _ => 84.0,
            },
            top: _controls.subtitlePosition == 'top' ? 56 : null,
            child: IgnorePointer(child: subtitleOverlay),
          ),
        // 只在开播/缓冲未出画面时显示加载圈；已出画面后
        // 播放中缓冲、seek、切集/切内核都不出圈（用户
        // 2026-12-21 强调），更无任何提示文字。
        if (!v.value.isInitialized) _loadingOverlay(),
        // 亮度遮罩（手势模拟，不改系统亮度）
        if (_brightness < 1)
          IgnorePointer(
            child: Container(
                color: Colors.black.withValues(alpha: 1 - _brightness)),
          ),
        // 弹幕层（IgnorePointer，不挡手势；在控制栏之下）
        if (_danmakuSettings != null &&
            _danmakuSettings!.enabled &&
            _danmakuOn &&
            _danmakuItems.isNotEmpty)
          Positioned.fill(
            child: DanmakuOverlay(
              controller: v,
              items: _danmakuItems,
              settings: _danmakuSettings!,
            ),
          ),
        // 手势层（Listener 跟踪双指缩放，GestureDetector 处理其余）
        Listener(
          onPointerDown: (e) {
            _pointers[e.pointer] = e.localPosition;
            if (_pointers.length == 2) {
              final pts = _pointers.values.toList();
              _pinchStartDist = (pts[0] - pts[1]).distance;
              _pinchStartScale = _zoomScale;
              _pinchStartCenter = (pts[0] + pts[1]) / 2;
              _pinchStartOffset = _zoomOffset;
              _twoFingerDownAt = DateTime.now();
              _twoFingerDownCenter = _pinchStartCenter;
              _twoFingerMoved = false;
            }
          },
          onPointerMove: (e) {
            if (!_pointers.containsKey(e.pointer)) return;
            _pointers[e.pointer] = e.localPosition;
            if (_pointers.length == 2) {
              final pts = _pointers.values.toList();
              final center = (pts[0] + pts[1]) / 2;
              if (_twoFingerDownCenter != null &&
                  (center - _twoFingerDownCenter!).distance > 12) {
                _twoFingerMoved = true;
              }
              if (_controls.pinchZoom && _pinchStartDist > 0) {
                final dist = (pts[0] - pts[1]).distance;
                setState(() {
                  _zoomScale =
                      (_pinchStartScale * dist / _pinchStartDist)
                          .clamp(0.5, 4.0);
                  if (_controls.pinchMove) {
                    _zoomOffset =
                        _pinchStartOffset + (center - _pinchStartCenter);
                  }
                });
                _hint('画面 ${_zoomScale.toStringAsFixed(1)}x');
              } else if (_controls.pinchMove) {
                setState(() => _zoomOffset =
                    _pinchStartOffset + (center - _pinchStartCenter));
              }
            }
          },
          onPointerUp: (e) {
            final wasTwo = _pointers.length == 2;
            _pointers.remove(e.pointer);
            if (wasTwo) {
              // 双指单击（短按、没移动）重置画面
              final downAt = _twoFingerDownAt;
              if (_controls.twoFingerTapReset &&
                  !_locked &&
                  !_twoFingerMoved &&
                  downAt != null &&
                  DateTime.now().difference(downAt) <
                      const Duration(milliseconds: 350)) {
                _resetZoom();
              } else {
                _persistZoom();
              }
              _twoFingerDownAt = null;
            }
            if (_pointers.isEmpty) _clearHint();
          },
          onPointerCancel: (e) => _pointers.remove(e.pointer),
          child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => _lastTapPos = d.localPosition,
          onTap: () {
            if (_longPressLocked) {
              // 上滑锁定的倍速：点一下恢复
              _longPressLocked = false;
              v.setPlaybackSpeed(_restoreSpeed());
              _hint('倍速已恢复 ${_speedLabel(_restoreSpeed())}');
              Future.delayed(
                  const Duration(milliseconds: 800), _clearHint);
              return;
            }
            if (_locked) return;
            final side = _lastTapPos.dx < width / 3 ||
                _lastTapPos.dx > width * 2 / 3;
            final action =
                side ? _controls.singleTapSides : _controls.singleTapCenter;
            if (action == 'playPause') {
              v.value.isPlaying ? v.pause() : v.play();
              _hint(v.value.isPlaying ? '播放' : '暂停');
              Future.delayed(
                  const Duration(milliseconds: 600), _clearHint);
            } else if (action == 'toggleControls') {
              _toggleControls();
            }
          },
          onDoubleTapDown: (d) {
            if (_locked && !_controls.lockedAllowGestures) return;
            final x = d.localPosition.dx;
            final side = x < width / 3 || x > width * 2 / 3;
            final action =
                side ? _controls.doubleTapSides : _controls.doubleTapCenter;
            if (action == 'none') return;
            if (_controls.hapticDoubleTap) {
              HapticFeedback.selectionClick();
            }
            if (action == 'speed') {
              // 倍速播放：左半屏用左边倍速、右半屏用右边倍速，再双击恢复
              final target = x < width / 2
                  ? _controls.gestureLeftSpeed
                  : _controls.gestureRightSpeed;
              if ((_speed - target).abs() < 0.01 &&
                  _speedBeforeGestureToggle != null) {
                _speed = _speedBeforeGestureToggle!;
                _speedBeforeGestureToggle = null;
              } else {
                _speedBeforeGestureToggle = _speed;
                _speed = target;
              }
              v.setPlaybackSpeed(_speed);
              _rememberSpeed();
              _hint('倍速 ${_speedLabel(_speed)}');
              Future.delayed(
                  const Duration(milliseconds: 800), _clearHint);
              return;
            }
            if (action == 'playPause') {
              v.value.isPlaying ? v.pause() : v.play();
              _hint(v.value.isPlaying ? '播放' : '暂停');
              Future.delayed(
                  const Duration(milliseconds: 600), _clearHint);
              return;
            }
            // 双击两侧快进/快退（时长按操控设置），连点累积松手 seek 一次
            final step = x < width / 2
                ? -_controls.backSec
                : _controls.forwardSec;
            final base = _tapSeekTarget ?? v.value.position;
            var t = base + Duration(seconds: step);
            if (t < Duration.zero) t = Duration.zero;
            if (dur > Duration.zero && t > dur) t = dur;
            _tapSeekTarget = t;
            if (_controls.promptSeek) {
              _hint('${step >= 0 ? '+' : ''}$step 秒 · '
                  '${_fmt(t.inSeconds)} / ${_fmt(dur.inSeconds)}');
            }
            _tapSeekTimer?.cancel();
            _tapSeekTimer = Timer(const Duration(milliseconds: 300), () {
              final target = _tapSeekTarget;
              _tapSeekTarget = null;
              if (target != null) _seekTo(target);
              _clearHint();
            });
          },
          onHorizontalDragStart: (d) {
            // 左边缘起手右滑 = 返回，与横滑 seek 互斥（见 _edgeBackStart）。
            if (_edgeBackStart(d.localPosition.dx)) return;
            if (!_controls.horizontalSeek) return;
            if (_locked || _pointers.length > 1) return;
            if (_controls.hapticSlideSeek) {
              HapticFeedback.selectionClick();
            }
            if (_longPressSpeed) return; // 长按中左右滑调速走 longPressMove
            _draggingSeek = true;
            _dragStartX = d.localPosition.dx;
            _dragStartPos = v.value.position;
          },
          onHorizontalDragUpdate: (d) {
            if (_edgeBackDrag) {
              _edgeBackUpdate(d);
              return;
            }
            if (!_draggingSeek || dur == Duration.zero) return;
            final span = (dur.inSeconds / 3).clamp(60, 600).toDouble();
            final delta = (d.localPosition.dx - _dragStartX) / width * span;
            var target = _dragStartPos + Duration(seconds: delta.round());
            if (target < Duration.zero) target = Duration.zero;
            if (target > dur) target = dur;
            setState(() => _seekPreview = target);
            _prefetchSeekTarget(target);
          },
          onHorizontalDragEnd: (d) {
            if (_edgeBackDrag) {
              _edgeBackEnd(d);
              return;
            }
            if (_seekPreview != null) _seekTo(_seekPreview!);
            setState(() => _seekPreview = null);
            _draggingSeek = false;
          },
          onHorizontalDragCancel: () {
            _edgeBackCancel();
            if (_seekPreview != null) {
              setState(() => _seekPreview = null);
            }
            _draggingSeek = false;
          },
          onVerticalDragStart: (d) {
            _verticalDragAccum = 0;
            _verticalSwitchFired = false;
          },
          onVerticalDragUpdate: (d) {
            if (_locked || _pointers.length > 1) return;
            final size = MediaQuery.of(context).size;
            if (size.width <= size.height) return; // 横屏才生效
            final x = d.localPosition.dx;
            final centerZone = _controls.verticalCenterSwitchMedia &&
                x >= width / 3 &&
                x <= width * 2 / 3;
            if (centerZone) {
              // 中间垂直滑动切换媒体：上滑下一集、下滑上一集
              _verticalDragAccum += d.delta.dy;
              if (!_verticalSwitchFired &&
                  _verticalDragAccum.abs() > 80) {
                _verticalSwitchFired = true;
                if (_verticalDragAccum < 0 && _hasNext) {
                  _hint('下一集');
                  _playEpisode(_lineIdx, _epIdx + 1);
                } else if (_verticalDragAccum > 0 && _hasPrev) {
                  _hint('上一集');
                  _playEpisode(_lineIdx, _epIdx - 1);
                } else {
                  _hint(_verticalDragAccum < 0 ? '已是最后一集' : '已是第一集');
                  Future.delayed(
                      const Duration(milliseconds: 600), _clearHint);
                }
              }
              return;
            }
            // 左边亮度、右边音量（中间切换开启时按三等分，否则半屏）
            final leftZone = _controls.verticalCenterSwitchMedia
                ? x < width / 3
                : x < width / 2;
            if (leftZone && !_controls.verticalLeftBrightness) return;
            if (!leftZone && !_controls.verticalRightVolume) return;
            final dy = -d.delta.dy / 200;
            _verticalHintTimer?.cancel();
            if (leftZone) {
              // 亮度为画面遮罩模拟（零新依赖，不改系统亮度），
              // 松手存入操控设置，下次播放沿用。
              setState(() {
                _brightness = (_brightness + dy).clamp(0.2, 1.0);
                _verticalHintKind = 'brightness';
              });
            } else {
              setState(() {
                _volume = (_volume + dy).clamp(0.0, 1.0);
                _verticalHintKind = 'volume';
              });
              v.setVolume(_volume);
            }
          },
          onVerticalDragEnd: (_) {
            _controls.playbackBrightness = _brightness;
            _controls.playbackVolume = _volume;
            unawaited(_controls.save());
            _verticalHintTimer =
                Timer(const Duration(milliseconds: 700), () {
              if (mounted) setState(() => _verticalHintKind = null);
            });
          },
          onLongPressStart: (d) {
            if (!_controls.longPressFast) return;
            if (_locked && !_controls.lockedAllowGestures) return;
            if (_controls.hapticLongPress) {
              HapticFeedback.mediumImpact();
            }
            _longPressSpeed = true;
            _longPressLocked = false;
            _speedBeforeLongPress = _speed;
            // 左半屏用左边倍速、右半屏用右边倍速（手势页设置）
            _longPressBaseSpeed = d.localPosition.dx < width / 2
                ? _controls.gestureLeftSpeed
                : _controls.gestureRightSpeed;
            _longPressCurrentSpeed = _longPressBaseSpeed;
            _longPressStart = d.localPosition;
            v.setPlaybackSpeed(_longPressCurrentSpeed);
            if (_controls.promptSeek) {
              _hint('${_speedLabel(_longPressCurrentSpeed)} 快进中'
                  '${_controls.longPressSwipeUpLock ? ' · 上滑锁定' : ''}');
            }
          },
          onLongPressMoveUpdate: (d) {
            if (!_longPressSpeed) return;
            final dx = d.localPosition.dx - _longPressStart.dx;
            final dy = d.localPosition.dy - _longPressStart.dy;
            if (_controls.longPressSwipeUpLock && dy < -60 &&
                !_longPressLocked) {
              _longPressLocked = true;
              if (_controls.promptSeek) {
                _hint('倍速已锁定 ${_speedLabel(_longPressCurrentSpeed)}'
                    ' · 点一下恢复');
              }
              return;
            }
            if (_controls.longPressSlideAdjust) {
              // 左右滑动调速：每 40px 一档
              final steps = (dx / 40).round();
              final s = (_longPressBaseSpeed + steps * 0.5)
                  .clamp(0.5, 8.0);
              if (s != _longPressCurrentSpeed) {
                _longPressCurrentSpeed = s;
                v.setPlaybackSpeed(s);
                if (_controls.promptSeek) {
                  _hint('${_speedLabel(s)} 快进中');
                }
              }
            }
          },
          onLongPressEnd: (_) {
            if (_longPressSpeed && !_longPressLocked) {
              v.setPlaybackSpeed(_restoreSpeed());
              _clearHint();
            }
            _longPressSpeed = false;
          },
          ),
        ),
        // 控制栏
        if (_showControls) ...[
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Colors.black54, Colors.transparent],
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 状态行：左时间+网速，标题居中，右电量
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                    child: Row(
                      children: [
                        // 状态行（参考图）：点一下控制栏出现时同步出现，
                        // 左时间+网速、右电量，不受 OSD 总开关挡
                        // （总开关默认关曾把整行吞掉，用户问为啥没有）。
                        if (_controls.osdTime) ...[
                          Text(_clockLabel,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                          const SizedBox(width: 8),
                        ],
                        if (_controls.osdNetSpeed) ...[
                          Text(_netSpeedLabel,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                          const SizedBox(width: 8),
                        ],
                        // 点击显示控件时左上角信息齐全：帧率/倍速/播放时间
                        // （控制栏隐藏时默认不常驻，见 osdPersistent）
                        if (_controls.osdEnabled && _controls.osdFps) ...[
                          const SizedBox(width: 8),
                          Text(_fpsLabel,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                        ],
                        if (_controls.osdEnabled && _controls.osdPlaySpeed) ...[
                          const SizedBox(width: 8),
                          Text(
                              _speedLabel(_longPressSpeed
                                  ? _longPressCurrentSpeed
                                  : _speed),
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                        ],
                        if (_controls.osdEnabled && _controls.osdPlayTime) ...[
                          const SizedBox(width: 8),
                          Text('${_fmt(pos.inSeconds)}/${_fmt(dur.inSeconds)}',
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                        ],
                        Expanded(
                          // 标题与左侧网速、右侧电量之间留空格，
                          // 长标题省略也不贴边
                          child: Padding(
                            padding:
                                const EdgeInsets.symmetric(horizontal: 12),
                            child: Text(_displayTitle,
                                maxLines: 1,
                                textAlign: TextAlign.center,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 13)),
                          ),
                        ),
                        if (_controls.osdBattery &&
                            _batteryLevel != null) ...[
                          Text('$_batteryLevel%',
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                          const SizedBox(width: 5),
                          // 横向白色电量图标：白框+按电量填充+右凸头
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            Container(
                              width: 24,
                              height: 12,
                              padding: const EdgeInsets.all(1.5),
                              decoration: BoxDecoration(
                                border: Border.all(
                                    color: Colors.white, width: 1),
                                borderRadius: BorderRadius.circular(3.5),
                              ),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: FractionallySizedBox(
                                  widthFactor:
                                      (_batteryLevel! / 100).clamp(0.05, 1.0),
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: _batteryLevel! <= 20
                                          ? Colors.redAccent
                                          : Colors.white,
                                      borderRadius:
                                          BorderRadius.circular(1.5),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Container(
                              width: 2.5,
                              height: 6,
                              margin: const EdgeInsets.only(left: 1),
                              decoration: const BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.horizontal(
                                    right: Radius.circular(1.5)),
                              ),
                            ),
                          ]),
                        ],
                      ],
                    ),
                  ),
                  // 操作行：左关闭/投屏/转屏/刷新，右小窗/截图/设置，
                  // 统一 32 宽紧凑间距（默认 IconButton 48 太散）
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                    children: [
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints:
                            BoxConstraints.tightFor(width: 28, height: 32),
                        tooltip: '关闭',
                        icon: const Icon(Icons.close,
                            color: Colors.white, size: 22),
                        onPressed: () => unawaited(_exitPlayer()),
                      ),
                      if (_controls.buttonVisible('cast'))
                        _customButton('cast', v),
                      if (_controls.buttonVisible('fullscreen'))
                        _customButton('fullscreen', v),
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints:
                            BoxConstraints.tightFor(width: 28, height: 32),
                        tooltip: '刷新',
                        icon: const Icon(Icons.refresh,
                            color: Colors.white, size: 22),
                        onPressed: _refreshCurrent,
                      ),
                      if (_adsStrippedSec > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.shield_outlined,
                                  size: 16, color: Colors.greenAccent),
                              const SizedBox(width: 2),
                              Text('已去广告 ${_adsStrippedSec.round()}s',
                                  style: const TextStyle(
                                      color: Colors.greenAccent,
                                      fontSize: 12)),
                            ],
                          ),
                        ),
                      const Spacer(),
                      if (_controls.buttonVisible('pip') &&
                          _buttonAvailable('pip'))
                        _customButton('pip', v),
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints:
                            BoxConstraints.tightFor(width: 28, height: 32),
                        tooltip: '书签/章节',
                        icon: const Icon(Icons.menu_book_outlined,
                            color: Colors.white, size: 22),
                        onPressed: _showSkipMarkSheet,
                      ),
                      if (_controls.buttonVisible('screenshot'))
                        _customButton('screenshot', v),
                      PopupMenuButton<double>(
                        padding: EdgeInsets.zero,
                        tooltip: '倍速',
                        initialValue: _speed,
                        onSelected: (sp) async {
                          await v.setPlaybackSpeed(sp);
                          if (mounted) setState(() => _speed = sp);
                          _rememberSpeed(sp);
                        },
                        itemBuilder: (ctx) => [
                          for (final sp in _speeds)
                            PopupMenuItem(
                              value: sp,
                              child: Text(
                                  '${sp == _speed ? '✓ ' : ''}${_speedLabel(sp)}'),
                            ),
                        ],
                        child: const SizedBox(
                          width: 28,
                          height: 32,
                          child: Icon(Icons.speed,
                              color: Colors.white, size: 22),
                        ),
                      ),
                    ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Colors.black54, Colors.transparent],
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 自定义按钮里未在截图布局占位的（快进/快退）单独
                  // 一行；「跳过标记」不在播放界面中间显示，
                  // 入口保留在右下「更多」菜单里。
                  if (_controls.buttonOrder.any((k) =>
                      const ['seekBack', 'seekForward'].contains(k) &&
                      _controls.buttonVisible(k) &&
                      _buttonAvailable(k)))
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final key in _controls.buttonOrder)
                            if (const ['seekBack', 'seekForward']
                                    .contains(key) &&
                                _controls.buttonVisible(key) &&
                                _buttonAvailable(key)) ...[
                              const SizedBox(width: 8),
                              _customButton(key, v),
                            ],
                        ],
                      ),
                    ),
                  // 媒体徽标行：右下靠右（1080 FullHD/AVC/AAC/2.0…），
                  // 显示哪些在设置→播放器设置→OSD信息显示→媒体徽标自选
                  // 信息行：左彩色徽标（参考图 HW 信息行位置），
                  // 右音轨/字幕/弹幕/更多圆圈
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 8, 0),
                    child: SizedBox(
                      height: 32,
                      child: Row(
                      children: [
                        Expanded(
                          child: _controls.showVideoInfo
                              ? _mediaBadgeRow(v)
                              : const SizedBox.shrink(),
                        ),
                        _circleBarButton(
                            Icons.graphic_eq, '音轨', _showAudioTracks),
                        const SizedBox(width: 10),
                        _circleBarButton(Icons.subtitles_outlined, '字幕轨',
                            _showSubtitleTracks),
                        const SizedBox(width: 10),
                        if (widget.record &&
                            _danmakuSettings != null &&
                            _danmakuSettings!.enabled)
                          Tooltip(
                            message: '弹幕设置',
                            child: InkWell(
                              onTap: _showDanmakuSettings,
                              onLongPress: _toggleDanmaku,
                              child: SizedBox(
                                width: 30,
                                height: 32,
                                child: Center(
                                  child: Container(
                                width: 24,
                                height: 24,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                      width: 1.2,
                                      color: _danmakuOn
                                          ? Colors.white70
                                          : Colors.white38),
                                ),
                                child: Text('D',
                                    style: TextStyle(
                                        color: _danmakuOn
                                            ? Colors.white
                                            : Colors.white38,
                                        fontSize: 13,
                                        height: 1,
                                        decoration: _danmakuOn
                                            ? null
                                            : TextDecoration.lineThrough,
                                        decorationColor: Colors.white38)),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 10),
                        PopupMenuButton<String>(
                          padding: EdgeInsets.zero,
                          tooltip: '更多',
                          child: SizedBox(
                            width: 30,
                            height: 32,
                            child: Center(
                              child: Container(
                                width: 24,
                                height: 24,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                      color: Colors.white70, width: 1.2),
                                ),
                                child: const Icon(Icons.more_horiz,
                                    color: Colors.white, size: 14),
                              ),
                            ),
                          ),
                          onSelected: (action) {
                            switch (action) {
                              case 'download':
                                _downloadCurrent();
                                break;
                              case 'skipMark':
                                _showSkipMarkSheet();
                                break;
                              case 'settings':
                                _showPlaybackSettings();
                                break;
                              default:
                                if (action.startsWith('quality:')) {
                                  _switchQuality(_qualities[
                                      int.parse(action.substring(8))]);
                                } else if (action.startsWith('kernel:')) {
                                  _switchKernel(PlayerKernel.fromId(
                                      action.substring(7)));
                                }
                            }
                          },
                          itemBuilder: (ctx) => [
                            if (_hasContext && widget.lines.length > 1)
                              for (var i = 0;
                                  i < widget.lines.length;
                                  i++)
                                PopupMenuItem(
                                  value: 'line:$i',
                                  onTap: () => _switchLine(i),
                                  child: Text(
                                      '线路 ${i == _lineIdx ? '✓ ' : ''}${widget.lines[i].$1}'),
                                ),
                            if (_qualities.length > 1)
                              for (var i = 0; i < _qualities.length; i++)
                                PopupMenuItem(
                                  value: 'quality:$i',
                                  child: Text(
                                      '画质 ${_qualities[i].$1 == _qualityLabel ? '✓ ' : ''}${_qualities[i].$1}'),
                                ),
                            if (!_url.startsWith('file://'))
                              const PopupMenuItem(
                                  value: 'download',
                                  child: Text('下载本集到离线缓存')),
                            if (widget.record)
                              const PopupMenuItem(
                                  value: 'skipMark', child: Text('跳过标记')),
                            const PopupMenuItem(
                                value: 'settings', child: Text('播放设置')),
                            const PopupMenuDivider(),
                            for (final k in PlayerKernel.values)
                              if (k.available)
                                PopupMenuItem(
                                  value: 'kernel:${k.id}',
                                  child: Text(
                                      '内核 ${_activeKernel == k ? '✓ ' : ''}${k.label}'),
                                ),
                          ],
                        ),
                      ],
                      ),
                    ),
                  ),
                  // 进度行在控制行上方（参考图）：时间两端，滑杆 28 高
                  Padding(
                    padding: EdgeInsets.zero,
                    child: Row(
                    children: [
                      const SizedBox(width: 16),
                      Text(_fmt(pos.inSeconds),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 13)),
                      Expanded(
                        child: SizedBox(
                          height: 28,
                          child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2,
                            thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 6),
                            overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 12),
                          ),
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              Slider(
                                value: dur.inMilliseconds == 0
                                    ? 0
                                    : (pos.inMilliseconds /
                                            dur.inMilliseconds)
                                        .clamp(0.0, 1.0),
                                onChanged: (value) {
                                  if (_controls.hapticSeekBarDrag) {
                                    final nowH = DateTime.now();
                                    if (_lastSeekBarHaptic == null ||
                                        nowH.difference(
                                                _lastSeekBarHaptic!) >
                                            const Duration(
                                                milliseconds: 120)) {
                                      _lastSeekBarHaptic = nowH;
                                      HapticFeedback.selectionClick();
                                    }
                                  }
                                  final target = Duration(
                                      milliseconds:
                                          (value * dur.inMilliseconds)
                                              .round());
                                  setState(() => _seekPreview = target);
                                  _prefetchSeekTarget(target);
                                  if (_controls.seekBarDirect) {
                                    // 拖动中直接定位：500ms 节流 +
                                    // _seekTo 合并，只跳最新落点
                                    final now = DateTime.now();
                                    if (_lastDirectSeek == null ||
                                        now.difference(_lastDirectSeek!) >
                                            const Duration(
                                                milliseconds: 500)) {
                                      _lastDirectSeek = now;
                                      _seekTo(target, quiet: true);
                                    }
                                  }
                                },
                                onChangeEnd: (value) {
                                  _seekTo(Duration(
                                      milliseconds:
                                          (value * dur.inMilliseconds)
                                              .round()));
                                  setState(() => _seekPreview = null);
                                  _armHideTimer();
                                },
                              ),
                              // 缓存条：已缓冲段浅色显示在进度条上
                              if (dur.inMilliseconds > 0 &&
                                  v.value.buffered.isNotEmpty)
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: LayoutBuilder(
                                      builder: (ctx, c) => Stack(
                                        children: [
                                          for (final r in v.value.buffered)
                                            if (r.end > pos)
                                              Positioned(
                                                left: 24 +
                                                    (c.maxWidth - 48) *
                                                        ((r.start > pos
                                                                    ? r.start
                                                                    : pos)
                                                                .inMilliseconds /
                                                            dur.inMilliseconds),
                                                width: (c.maxWidth - 48) *
                                                    ((r.end.inMilliseconds -
                                                            (r.start > pos
                                                                    ? r.start
                                                                    : pos)
                                                                .inMilliseconds) /
                                                        dur.inMilliseconds),
                                                top: c.maxHeight / 2 - 1,
                                                child: Container(
                                                  height: 2,
                                                  color: Colors.white54,
                                                ),
                                              ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              if (_chapters.length > 1 &&
                                  dur.inSeconds > 0)
                                Positioned.fill(
                                  child: IgnorePointer(
                                    child: LayoutBuilder(
                                      builder: (ctx, c) => Stack(
                                        children: [
                                          for (final ch in _chapters)
                                            if (ch.startSec > 0 &&
                                                ch.startSec < dur.inSeconds)
                                              Positioned(
                                                left: 24 +
                                                    (c.maxWidth - 48) *
                                                        ch.startSec /
                                                        dur.inSeconds -
                                                    1.5,
                                                top: c.maxHeight / 2 - 1.5,
                                                child: Container(
                                                  width: 3,
                                                  height: 3,
                                                  decoration:
                                                      const BoxDecoration(
                                                    color: Colors.white70,
                                                    shape: BoxShape.circle,
                                                  ),
                                                ),
                                              ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          ),
                        ),
                      ),
                      Text(_progressRightLabel(pos, dur),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 13)),
                      const SizedBox(width: 16),
                    ],
                    ),
                  ),
                  // 底部控制行：左锁 | 中间上集/播放暂停/下集 | 右选集列表
                  Row(
                    children: [
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints: BoxConstraints.tightFor(width: 32, height: 32),
                        tooltip: '锁定',
                        icon:
                            const Icon(Icons.lock_open, color: Colors.white),
                        onPressed: () => setState(() {
                          _locked = true;
                          _showControls = false;
                        }),
                      ),
                      const Spacer(),
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints: BoxConstraints.tightFor(width: 32, height: 32),
                        tooltip: '上一集',
                        icon: Icon(Icons.skip_previous,
                            color:
                                _hasPrev ? Colors.white : Colors.white38,
                            size: 30),
                        onPressed: _hasPrev
                            ? () => _playEpisode(_lineIdx, _epIdx - 1)
                            : null,
                      ),
                      GestureDetector(
                        onLongPress: _controls.longPressPlayPauseExit
                            ? () => unawaited(_exitPlayer())
                            : null,
                        child: IconButton(
                        padding: EdgeInsets.zero,
                        constraints: BoxConstraints.tightFor(width: 36, height: 36),
                        tooltip: v.value.isPlaying ? '暂停' : '播放',
                        icon: Icon(
                            v.value.isPlaying
                                ? Icons.pause
                                : Icons.play_arrow,
                            color: Colors.white,
                            size: 32),
                        onPressed: () {
                          v.value.isPlaying ? v.pause() : v.play();
                          _armHideTimer();
                        },
                        ),
                      ),
                      if (_controls.buttonVisible('next'))
                        IconButton(
                          padding: EdgeInsets.zero,
                          constraints: BoxConstraints.tightFor(width: 32, height: 32),
                          tooltip: '下一集',
                          icon: Icon(Icons.skip_next,
                              color:
                                  _hasNext ? Colors.white : Colors.white38,
                              size: 30),
                          onPressed: _hasNext
                              ? () => _playEpisode(_lineIdx, _epIdx + 1)
                              : null,
                        ),
                      const Spacer(),
                      if (_controls.buttonVisible('episodes') &&
                          _buttonAvailable('episodes'))
                        IconButton(
                          padding: EdgeInsets.zero,
                          constraints: BoxConstraints.tightFor(width: 32, height: 32),
                          tooltip: '选集',
                          icon: const Icon(Icons.format_list_bulleted,
                              color: Colors.white),
                          onPressed: _showEpisodes,
                        )
                      else
                        const SizedBox(width: 48),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
        // OSD 常驻小字：控制栏隐藏（含锁定）时左上角显示，
        // 项/背景/字号/仅横屏按 OSD 设置；CPU 内核不提供，不显示。
        if (!_showControls &&
            _controls.osdEnabled &&
            _controls.osdPersistent &&
            _osdAnyEnabled &&
            (osdLandscapeOk || _controls.osdNetSpeed))
          Positioned(
            left: 12,
            top: 40,
            child: IgnorePointer(
              child: Container(
                padding: _controls.osdTextBackground
                    ? const EdgeInsets.symmetric(horizontal: 8, vertical: 4)
                    : EdgeInsets.zero,
                decoration: _controls.osdTextBackground
                    ? BoxDecoration(
                        color: Colors.black45,
                        borderRadius: BorderRadius.circular(6),
                      )
                    : null,
                child: Text(
                  [
                    if (osdLandscapeOk && _controls.osdTime) _clockLabel,
                    if (osdLandscapeOk && _controls.osdFps) _fpsLabel,
                    if (osdLandscapeOk && _controls.osdPlaySpeed)
                      _speedLabel(_longPressSpeed
                          ? _longPressCurrentSpeed
                          : _speed),
                    if (osdLandscapeOk && _controls.osdPlayTime)
                      '${_fmt(pos.inSeconds)}/${_fmt(dur.inSeconds)}',
                    if (osdLandscapeOk &&
                        _controls.osdBattery &&
                        _batteryLevel != null)
                      '$_batteryLevel%',
                  ].join('  '),
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: switch (_controls.osdTextSize) {
                      'small' => 11.0,
                      'large' => 16.0,
                      _ => 13.0,
                    },
                    shadows: _controls.osdTextBackground
                        ? null
                        : const [
                            Shadow(color: Colors.black, blurRadius: 4)
                          ],
                  ),
                ),
              ),
            ),
          ),
        // 锁定后只留解锁按钮
        if (_locked)
          Positioned(
            left: 16,
            top: 0,
            bottom: 0,
            child: Center(
              child: GlassCircleButton(
                icon: Icons.lock,
                size: 44,
                iconSize: 22,
                overlay: true,
                tooltip: '解锁',
                onPressed: () => setState(() {
                  _locked = false;
                  _showControls = true;
                }),
              ),
            ),
          ),
        // 跳过提示（参考图）：右下角小灰胶囊黑字，只显示
        // 6 秒；自动模式带倒计时秒数，点按立即跳。
        if (skipSeg != null && _controls.promptSkip)
          Positioned(
            right: 20,
            bottom: _showControls ? 92 : 28,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _doSkip(skipSeg),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _skipCountdownLeft != null
                      ? '${skipSeg.$2} $_skipCountdownLeft'
                      : skipSeg.$2,
                  style: const TextStyle(
                      color: Colors.black87, fontSize: 13),
                ),
              ),
            ),
          ),
        // 拖动进度预览气泡：时间 + 与当前位置差 + 章节名/片段名。
        // HLS 无关键帧缩略图（video_player 不提供抽帧），不拿封面冒充画面。
        if (seekTarget != null && dur.inSeconds > 0)
          Positioned(
            left: ((seekTarget.inMilliseconds / dur.inMilliseconds)
                        .clamp(0.0, 1.0) *
                    width -
                70)
                .clamp(8.0, width > 156 ? width - 148.0 : 8.0),
            bottom: 96,
            width: 140,
            child: IgnorePointer(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: Colors.white.withValues(alpha: 0.25)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '${_fmt(seekTarget.inSeconds)} / ${_fmt(dur.inSeconds)}',
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600),
                    ),
                    if (seekSub.isNotEmpty)
                      Text(seekSub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 11.5)),
                  ],
                ),
              ),
            ),
          ),
        // 亮度/音量侧边指示条（左亮度右音量，与手势半屏一致）
        if (_verticalHintKind != null)
          Positioned(
            left: _verticalHintKind == 'brightness' ? 28 : null,
            right: _verticalHintKind == 'volume' ? 28 : null,
            top: 0,
            bottom: 0,
            child: Center(
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 8, vertical: 10),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _verticalHintKind == 'brightness'
                            ? Icons.brightness_6
                            : (_volume == 0
                                ? Icons.volume_off
                                : Icons.volume_up),
                        size: 18,
                        color: Colors.white,
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: 4,
                        height: 110,
                        child: Stack(
                          alignment: Alignment.bottomCenter,
                          children: [
                            Container(
                              decoration: BoxDecoration(
                                color: Colors.white24,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                            FractionallySizedBox(
                              heightFactor: (_verticalHintKind ==
                                          'brightness'
                                      ? (_brightness - 0.2) / 0.8
                                      : _volume)
                                  .clamp(0.0, 1.0),
                              child: Container(
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${((_verticalHintKind == 'brightness' ? _brightness : _volume) * 100).round()}%',
                        style: const TextStyle(
                            color: Colors.white, fontSize: 11),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
