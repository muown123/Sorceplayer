import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:native_picture_in_picture/native_picture_in_picture.dart';
import 'package:native_picture_in_picture/pip_event.dart';
import 'package:video_player/video_player.dart';

import '../models/models.dart';
import '../services/hls_proxy.dart';
import '../services/offline.dart';
import '../services/player_controls.dart';
import '../services/danmaku.dart';
import '../services/emby_spider.dart';
import '../services/store.dart';
import '../widgets/danmaku_overlay.dart';
import '../widgets/glass.dart';

/// 一集地址解析器：详情页注入，爬虫源经 spider.play，直链原样返回。
typedef EpisodeResolver = Future<({String url, Map<String, String> headers})?>
    Function(String line, String epName, String rawUrl);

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

  /// 播放上下文：全部线路与选集 [(线路名, [(集名, 原始地址), ...]), ...]
  final List<(String, List<(String, String)>)> lines;
  final int lineIndex;
  final int episodeIndex;
  final EpisodeResolver? resolver;

  const PlayerPage({
    super.key,
    required this.title,
    this.episode = '',
    required this.url,
    this.pic = '',
    this.headers = const {},
    this.record = true,
    this.lines = const [],
    this.lineIndex = 0,
    this.episodeIndex = 0,
    this.resolver,
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage>
    with WidgetsBindingObserver {
  VideoPlayerController? _video;
  String? _error;
  Timer? _saveTimer;
  Timer? _hideTimer;
  int _lastSavedSec = -1;

  // 当前集状态（切集/切线路/切清晰度时更新）
  late String _episode;
  late String _url;
  late Map<String, String> _headers;
  late int _lineIdx;
  late int _epIdx;
  bool _switching = false;

  // 控制栏与手势
  bool _showControls = true;
  String? _gestureHint;
  double _brightness = 1.0; // 0.2~1.0，遮罩模拟
  double _volume = 1.0;
  Duration? _seekPreview;
  double _dragStartX = 0;
  Duration _dragStartPos = Duration.zero;
  bool _draggingSeek = false;
  bool _longPressSpeed = false;
  PlayerControls _controls = PlayerControls();
  bool _locked = false; // 锁定：隐藏控制栏，只留解锁按钮
  double _zoomScale = 1.0; // 双指缩放画面
  final Map<int, Offset> _pointers = {};
  double _pinchStartDist = 0;
  double _pinchStartScale = 1.0;
  double _speedBeforeLongPress = 1.0;
  double _longPressCurrentSpeed = 3.0;
  bool _longPressLocked = false; // 上滑锁定倍速，松手保持
  Offset _longPressStart = Offset.zero;
  DateTime? _lastDirectSeek;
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
  bool? _lastMainPlaying; // 主播放器播放态变化时同步原生播放器
  String? _pipSourceUrl; // 已喂给原生播放器的原始地址，去重防重复 init

  bool get _hasContext => widget.lines.isNotEmpty && widget.resolver != null;
  bool get _hasNext =>
      _hasContext && _epIdx + 1 < widget.lines[_lineIdx].$2.length;
  String get _displayTitle =>
      _episode.isEmpty ? widget.title : '${widget.title} $_episode';
  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toInt()}x' : '${s}x';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _episode = widget.episode;
    _url = widget.url;
    _headers = widget.headers;
    _lineIdx = widget.lineIndex;
    _epIdx = widget.episodeIndex;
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
    if (!_controls.followRotation) {
      // 不跟随旋转：锁竖屏，转屏按钮手动切横屏
      unawaited(SystemChrome.setPreferredOrientations(
          [DeviceOrientation.portraitUp]));
    }
    // 弹幕后台拉，与起播并行，不挡首帧；直播跳过
    unawaited(_loadDanmaku());
    await _open(_url, _headers, resume: widget.record, applySkipIntro: true);
    if (widget.record) {
      _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        _save();
        // PiP 原生播放器与主播放器同步播放（插件负责静默待命、
        // 进 PiP 才出声）；只在漂移超 3 秒时 seek 对齐，
        // 每 5 秒硬 seek 会让原生播放器反复缓冲、自动 PiP 起不来。
        final v = _video;
        if (_pipEnabled && _pipReady && !_pipActive && v != null) {
          unawaited(_syncPipDrift(v));
        }
      });
    }
    _armHideTimer();
  }

  /// 打开一个地址播放。[seekTo] 切清晰度时保进度；
  /// [resume] 断点续播；[applySkipIntro] 新集跳片头。
  Future<void> _open(String url, Map<String, String> headers,
      {Duration? seekTo,
      bool resume = false,
      bool applySkipIntro = false,
      bool bypassProxy = false}) async {
    final old = _video;
    var playUrl = url;
    VideoPlayerController? controller;
    // Emby/Jellyfin 章节/跳过片段与起播并行拉（非该类链接立即返回空）；
    // 切清晰度（seekTo）是同一内容，不重拉。
    final skipInfoFuture = seekTo == null
        ? EmbySkipInfo.fetchSkipInfo(url, headers)
        : null;
    try {
      var stripped = 0.0;
      List<(String, String)> preparedQualities = const [];
      if (!url.startsWith('file://') && !bypassProxy) {
        // m3u8 自动经本地代理去前置广告，失败回退直链；
        // 档位顺带解析好，不再二次拉 master
        final prepared = await HlsProxy.prepare(url, headers);
        playUrl = prepared.url;
        stripped = prepared.strippedSeconds;
        preparedQualities = prepared.qualities;
      }
      controller = url.startsWith('file://')
          ? VideoPlayerController.file(File(Uri.parse(url).toFilePath()))
          : VideoPlayerController.networkUrl(
              Uri.parse(playUrl),
              httpHeaders: headers,
            );
      final c = controller;
      await c.initialize().timeout(const Duration(seconds: 30),
          onTimeout: () =>
              throw Exception('播放器初始化超时（30 秒），检查网络或换线路重试'));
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
          if (preparedQualities.isNotEmpty) _qualities = preparedQualities;
        });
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
        final saved = await Store.historyFor(url);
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
      if (skipInfoFuture != null) {
        final info = await skipInfoFuture;
        _chapters = info.chapters;
        _embySegments = info.segments;
        _resetSkipState();
      }
      if (seekTo == null && applySkipIntro && _skipMode == 'auto') {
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
      if (!mounted) {
        c.dispose();
        return;
      }
      setState(() {
        _video = c;
        _url = url;
        _headers = headers;
        _adsStrippedSec = stripped;
        _error = null;
        _autoNextFired = false;
        _resumeHintSec = pendingResumeSec;
      });
      if (pendingResumeSec != null) {
        _resumeHintTimer?.cancel();
        _resumeHintTimer = Timer(const Duration(seconds: 4), () {
          if (mounted) setState(() => _resumeHintSec = null);
        });
      }
      _save();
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
            _hint('弹幕与视频不符，长按「弹幕」手动选择');
            Future.delayed(const Duration(seconds: 3), _clearHint);
          }
        } else if (_danmakuItems.isEmpty && _danmakuCandidates.isEmpty) {
          unawaited(_loadDanmaku());
        }
      }
      // PiP 原生播放器提前备好（切后台自动 PiP 要求进后台前已 init）；
      // 异步不挡播放，失败只隐藏按钮不打扰。
      unawaited(_setupPip(playUrl, url, headers));
      if (preparedQualities.isEmpty) _loadQualities(url, headers);
    } catch (e) {
      controller?.dispose();
      // 代理地址初始化失败（多为 iOS ATS 拦 127.0.0.1）：自动用
      // 原始地址直连重试一次，bypassProxy 防循环，🛡 提示随之去掉。
      if (!bypassProxy && playUrl != url && mounted) {
        await _open(url, headers,
            seekTo: seekTo,
            resume: resume,
            applySkipIntro: applySkipIntro,
            bypassProxy: true);
        return;
      }
      // 直播多线路：一条失败自动切下一条（flv 在 iOS AVPlayer
      // 不支持、线路失效都走这里），全失败才报错。
      if (!widget.record &&
          _hasContext &&
          _lineIdx + 1 < widget.lines.length &&
          mounted) {
        await _switchLine(_lineIdx + 1);
        return;
      }
      if (mounted) {
        setState(() => _error = url.toLowerCase().contains('.flv')
            ? 'FLV 直播流在 iOS 上不支持播放（AVPlayer 限制），已试完全部线路；'
                '换带 m3u8 线路的直播源可播。\n$e'
            : '$e');
      }
    }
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

  /// 当前时长下的可跳片段：[(key, 标签, 开始秒, 结束秒)]。
  /// 片尾终点可小于总时长（片尾后有彩蛋时跳到彩蛋，不切下一集）。
  List<(String, String, double, double)> _skipSegments(double durSec) {
    if (durSec <= 0 || _skipMode == 'off' || !widget.record) return const [];
    final out = <(String, String, double, double)>[];
    final introEnd = _effectiveIntroEndSec().toDouble();
    final introStart = _skipProfile.introEndSec != null
        ? 0.0
        : (_embySegment('intro')?.startSec ?? 0.0);
    if (introEnd > introStart + 2 && introEnd < durSec - 5) {
      out.add(('intro', '跳过片头', introStart, introEnd));
    }
    double? creditsStart = _skipProfile.outroStartSec?.toDouble() ??
        _embySegment('credits')?.startSec;
    var creditsEnd = _embySegment('credits')?.endSec ?? durSec;
    if (creditsStart == null && _effectiveOutroSec > 0) {
      creditsStart = durSec - _effectiveOutroSec;
      creditsEnd = durSec;
    }
    if (creditsStart != null &&
        creditsStart > 10 &&
        creditsEnd > creditsStart + 2 &&
        creditsEnd <= durSec + 1) {
      out.add(('credits', '跳过片尾', creditsStart, creditsEnd));
    }
    return out;
  }

  (String, String, double, double)? _activeSkipSegment() {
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
    _skipCountdownTimer = null;
    _skipCountdownLeft = null;
    _activeSkipKey = null;
    _dismissedSkipKeys.clear();
    _cancelledSkipKeys.clear();
    _doneSkipKeys.clear();
  }

  /// 每帧检查是否进入可跳片段：自动模式起倒计时胶囊（可取消），
  /// 胶囊模式只显示手动按钮。已跳过/已取消的片段本集不再自动跳，
  /// 但手动按钮仍在（拖回去还能再跳）。
  void _checkSkipSegment() {
    final seg = _activeSkipSegment();
    if (seg == null) {
      if (_activeSkipKey != null) {
        _activeSkipKey = null;
        _skipCountdownTimer?.cancel();
        _skipCountdownLeft = null;
      }
      return;
    }
    // 同片段已在倒计时不重起；暂停时进入、之后播放也要能起倒计时
    if (_activeSkipKey == seg.$1 && _skipCountdownTimer != null) return;
    _activeSkipKey = seg.$1;
    _skipCountdownTimer?.cancel();
    _skipCountdownTimer = null;
    _skipCountdownLeft = null;
    final v = _video;
    if (_skipMode != 'auto' ||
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

  void _doSkip((String, String, double, double) seg) {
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
    _hint('${seg.$2} · ${_fmt(seg.$4.round())}');
    Future.delayed(const Duration(milliseconds: 900), _clearHint);
  }

  void _cancelAutoSkip(String key) {
    _cancelledSkipKeys.add(key);
    _skipCountdownTimer?.cancel();
    setState(() => _skipCountdownLeft = null);
  }

  void _dismissSkip(String key) {
    _dismissedSkipKeys.add(key);
    _skipCountdownTimer?.cancel();
    setState(() {
      _skipCountdownLeft = null;
      if (_activeSkipKey == key) _activeSkipKey = null;
    });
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
    _syncPipPlayState(v);
    final pos = v.value.position;
    final dur = v.value.duration;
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
    if (_seeking && !v.value.isBuffering) _seeking = false;
    // 进度条刷新：控制栏可见或拖动中才重绘，省电
    if (_showControls ||
        _seekPreview != null ||
        _seeking ||
        _activeSkipKey != null) {
      setState(() {});
    }
  }

  /// 备好 PiP 原生播放器：地址经本地代理带 headers（原生播放器
  /// 带不了 Referer 等头），本地文件直接给 file://。
  Future<void> _setupPip(
      String playUrl, String rawUrl, Map<String, String> headers) async {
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
      final pipUrl = rawUrl.startsWith('file://')
          ? rawUrl
          : (headers.isEmpty && !playUrl.startsWith('http://127.0.0.1:'))
              ? playUrl
              : await HlsProxy.wrapForExternalPlayer(playUrl, headers);
      await _pip.initialize(pipUrl);
      // 显式开/关自动 PiP（不靠插件默认值）：iOS 按设置开关，
      // Android 自动 PiP 显示 Activity 界面而非视频，只手动进。
      await _pip.setAutoPipEnabled(Platform.isIOS && _pipEnabled);
      final v = _video;
      final pos = v?.value.position;
      if (pos != null && pos > Duration.zero) await _pip.seekTo(pos);
      // 原生播放器必须跟主播放器一样处于播放态，iOS 自动 PiP
      // （canStartPictureInPictureAutomaticallyFromInline /
      // willResignActive 触发）对暂停的播放器不生效——之前
      // initialize 后立刻 pause() 是退出无 PiP 的另一主因。
      // 插件负责待命静默、进 PiP 才出声，不会双路出声。
      if (v != null && v.value.isPlaying) {
        await _pip.play();
      } else {
        await _pip.pause();
      }
      _lastMainPlaying = v?.value.isPlaying;
      _pipSourceUrl = rawUrl;
      _pipReady = true;
      if (mounted) setState(() {});
    } catch (_) {
      _pipReady = false;
    }
  }

  /// 漂移对齐：原生位置与主播放器差超 3 秒才 seek。
  Future<void> _syncPipDrift(VideoPlayerController v) async {
    try {
      final pipPos = await _pip.getPosition();
      if ((pipPos - v.value.position).abs() > const Duration(seconds: 3)) {
        await _pip.seekTo(v.value.position);
      }
    } catch (_) {}
  }

  /// 主播放器播放/暂停切换时同步原生播放器（插件文档的同步模型）。
  void _syncPipPlayState(VideoPlayerController v) {
    if (!_pipEnabled || !_pipReady || _pipActive || _pipStarting) return;
    final playing = v.value.isPlaying;
    if (_lastMainPlaying == playing) return;
    _lastMainPlaying = playing;
    unawaited(() async {
      try {
        await _pip.seekTo(v.value.position);
        if (playing) {
          await _pip.play();
        } else {
          await _pip.pause();
        }
      } catch (_) {}
    }());
  }

  /// 切后台（上滑回桌面/切 App）时主动进 PiP，不只靠插件的
  /// willResignActive 自动触发——插件自动触发对暂停态/未就绪
  /// 的原生播放器静默失败，Dart 侧在 inactive 时补一脚。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.inactive &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden) {
      return;
    }
    final v = _video;
    if (!_pipEnabled ||
        !_pipReady ||
        _pipActive ||
        _pipStarting ||
        v == null ||
        !v.value.isPlaying) {
      return;
    }
    unawaited(_startPip());
  }

  /// 返回退出：正在播且 PiP 就绪时先进 PiP 再退出页面，
  /// 小窗继续播；否则正常返回。开关关/暂停/未就绪不拦截。
  Future<void> _exitWithPip() async {
    final v = _video;
    final canPip = _pipEnabled &&
        _pipReady &&
        !_pipActive &&
        v != null &&
        v.value.isPlaying;
    if (canPip) {
      await _startPip();
      // 等 PiP 窗口起来再退页面，立刻 pop 会取消 PiP 启动
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    if (!mounted) return;
    _allowPop = true;
    Navigator.pop(context);
  }

  void _onPipEvent(PipEvent event) {
    final v = _video;
    if (event == PipEvent.willStart) {
      _pipActive = true;
      _pipStarting = false;
      _wasPlayingBeforePip = v?.value.isPlaying ?? false;
      // 原生播放器接管：先对齐位置再暂停主播放器，避免双路出声
      if (v != null) {
        unawaited(() async {
          try {
            await _pip.seekTo(v.value.position);
            await _pip.play();
          } catch (_) {}
        }());
        v.pause();
      }
    } else if (event == PipEvent.restoreUI || event == PipEvent.didStop) {
      _pipActive = false;
      _pipStarting = false;
      unawaited(() async {
        try {
          final pos = await _pip.getPosition();
          await _pip.pause();
          if (v != null && mounted) {
            await v.seekTo(pos);
            if (_wasPlayingBeforePip) await v.play();
          }
        } catch (_) {}
      }());
      _save();
    }
  }

  Future<void> _startPip() async {
    final v = _video;
    if (!_pipEnabled || v == null || !_pipReady || _pipActive || _pipStarting) {
      return;
    }
    _pipStarting = true;
    _wasPlayingBeforePip = v.value.isPlaying;
    try {
      await _pip.seekTo(v.value.position);
      await _pip.play(); // 暂停态的原生播放器 iOS 不给进 PiP
      await _pip.startPiP();
      // willStart 到达后清 _pipStarting；迟迟不到（启动被系统
      // 拒绝）也要释放标记，否则之后再也触发不了。
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!_pipActive) _pipStarting = false;
      });
    } catch (e) {
      _pipStarting = false;
      if (mounted) _hint('画中画启动失败');
    }
  }

  Future<void> _playEpisode(int lineIdx, int epIdx) async {
    if (!_hasContext || _switching) return;
    final (line, eps) = widget.lines[lineIdx];
    if (epIdx < 0 || epIdx >= eps.length) return;
    final (epName, rawUrl) = eps[epIdx];
    setState(() => _switching = true);
    _save();
    final r = await widget.resolver!(line, epName, rawUrl);
    if (!mounted) return;
    setState(() => _switching = false);
    if (r == null) return; // resolver 已 toast 原因
    setState(() {
      _lineIdx = lineIdx;
      _epIdx = epIdx;
      _episode = epName;
      _qualities = [];
      _qualityLabel = null;
      _danmakuItems = const [];
      _danmakuCandidates = const [];
      _danmakuMatched = '';
      _danmakuReason = '';
      // 上一集章节/跳过状态先清，免得切换间隙胶囊串集
      _chapters = const [];
      _embySegments = const [];
      _resetSkipState();
    });
    unawaited(_loadDanmaku());
    await _open(r.url, r.headers, applySkipIntro: true);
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
        final label = res != null
            ? '${res.group(1)}p'
            : bw != null
                ? '${(int.parse(bw.group(1)!) / 1000000).toStringAsFixed(1)}Mbps'
                : '档位${result.length + 1}';
        // 下一行非注释即子清单地址（相对地址按主清单解析）
        for (var j = i + 1; j < lines.length; j++) {
          final sub = lines[j].trim();
          if (sub.isEmpty || sub.startsWith('#')) continue;
          result.add((label, Uri.parse(url).resolve(sub).toString()));
          break;
        }
      }
      if (result.length > 1 && mounted && url == _url) {
        result.sort((a, b) => b.$1.compareTo(a.$1));
        setState(() => _qualities = result);
      }
    } catch (_) {
      // 解析失败就单档播，不打扰
    }
  }

  Future<void> _switchQuality((String, String) q) async {
    final v = _video;
    if (v == null || q.$2 == _url) return;
    final pos = v.value.position;
    setState(() => _qualityLabel = q.$1);
    await _open(q.$2, _headers, seekTo: pos);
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
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && (_video?.value.isPlaying ?? false)) {
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _showControls = !_showControls);
    if (_showControls) _armHideTimer();
  }

  /// 统一 seek：标记缓冲中，位置到位/缓冲结束由 _onTick 清除。
  void _seekTo(Duration target) {
    final v = _video;
    if (v == null) return;
    setState(() => _seeking = true);
    v.seekTo(target);
  }

  void _hint(String text) {
    setState(() => _gestureHint = text);
  }

  void _clearHint() {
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
    if (!widget.record ||
        video == null ||
        !video.value.isInitialized ||
        _resumeHintSec != null) {
      return;
    }
    final pos = video.value.position.inSeconds;
    if (pos < 3 || pos == _lastSavedSec) return;
    _lastSavedSec = pos;
    await Store.upsertHistory(WatchHistory(
      title: widget.title,
      episode: _episode,
      url: _url,
      pic: widget.pic,
      positionSec: pos,
      durationSec: video.value.duration.inSeconds,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      adsStrippedSec: _adsStrippedSec.round(),
    ));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _saveTimer?.cancel();
    _hideTimer?.cancel();
    _skipCountdownTimer?.cancel();
    _verticalHintTimer?.cancel();
    // 独立播放亮度/音量记忆（下次打开沿用）
    _controls.playbackBrightness = _brightness;
    _controls.playbackVolume = _volume;
    unawaited(_controls.save());
    _tapSeekTimer?.cancel();
    _resumeHintTimer?.cancel();
    _save();
    _pipSub?.cancel();
    // 退出进 PiP 时页面已销毁但小窗还要继续播，不能 dispose
    // 原生播放器；用户关小窗后由系统回收，下次进播放页重新 init。
    if ((Platform.isIOS || Platform.isAndroid) &&
        !_pipActive &&
        !_pipStarting) {
      unawaited(_pip.dispose().catchError((_) {}));
    }
    _video?.removeListener(_onTick);
    _video?.dispose();
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  bool _landscape = false;
  Future<void> _toggleFullscreen() async {
    _landscape = !_landscape;
    if (_landscape) {
      await SystemChrome.setPreferredOrientations(
          [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations(_controls.followRotation
          ? DeviceOrientation.values
          : [DeviceOrientation.portraitUp]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (mounted) setState(() {});
  }

  /// 后台拉当前集弹幕（影视/短剧都走标题+集数匹配）；
  /// 拉到提示条数与匹配名，没拉到不打扰。直播/关闭时跳过。
  Future<void> _loadDanmaku({bool manual = false}) async {
    if (!widget.record) return;
    final settings = _danmakuSettings ??= await DanmakuSettings.load();
    if (!settings.enabled) return;
    final seq = ++_danmakuSeq;
    final episode = _episode;
    // 时长已知时带上校验；未知先拉，起播后 _open 完成会再校一遍
    final dur = _video?.value.duration.inSeconds.toDouble() ?? 0;
    // 短视频不自动加载：时长已知且 <10 分钟跳过；时长未知先等
    // 起播后带时长再拉（_open 完成处会补调），手动开不受限。
    if (!manual && settings.skipShortVideo && dur < 600) return;
    bool stale() => !mounted || seq != _danmakuSeq || episode != _episode;
    void show(List<DanmakuItem> items, String matched) {
      if (stale()) return;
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

    // 1) 本地导入（按标题绑定）优先
    final local = await DanmakuLocal.forTitle(widget.title);
    if (stale()) return;
    if (local.isNotEmpty) {
      show(local, '本地弹幕');
      return;
    }
    // 2) 同目录同名弹幕文件（本地视频）
    if (_url.startsWith('file://')) {
      final beside =
          await DanmakuLocal.besideVideo(Uri.parse(_url).toFilePath());
      if (stale()) return;
      if (beside.isNotEmpty) {
        show(beside, '同目录弹幕文件');
        return;
      }
    }
    // 3) Emby/Jellyfin 弹幕插件（播放直链带条目 id 时）
    final emby = await DanmakuService.fromEmbyPlugin(_url);
    if (stale()) return;
    if (emby.isNotEmpty) {
      show(emby, 'Emby/Jellyfin 弹幕插件');
      return;
    }
    // 4) 在线 API 按标题+集数匹配
    final result = await DanmakuService.fetch(
        title: widget.title, episode: episode, durationSec: dur);
    if (stale()) return;
    _danmakuCandidates = result.candidates;
    _danmakuMatched = result.matchedTitle;
    _danmakuReason = result.reason;
    if (result.items.isEmpty) {
      // 低置信不自动套：提示可长按弹幕手动选，不串台
      if (result.needsManual && result.candidates.isNotEmpty) {
        _hint('弹幕匹配不确定，长按「弹幕」手动选择');
        Future.delayed(const Duration(seconds: 3), _clearHint);
      }
      return;
    }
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

  /// 弹幕设置底部面板：改完即时生效并保存。
  void _showDanmakuSettings() {
    final settings = _danmakuSettings;
    if (settings == null) return;
    final blockCtl = TextEditingController(text: settings.blockKeywords);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          void apply(void Function() change) {
            change();
            setSheet(() {});
            if (mounted) setState(() {});
            unawaited(settings.save());
          }

          Widget slider(String label, double value, double min, double max,
              String valueText, ValueChanged<double> onChanged) {
            return Row(
              children: [
                SizedBox(width: 72, child: Text(label)),
                Expanded(
                  child: Slider(
                    value: value.clamp(min, max),
                    min: min,
                    max: max,
                    onChanged: (v) => apply(() => onChanged(v)),
                  ),
                ),
                SizedBox(
                    width: 48,
                    child: Text(valueText, textAlign: TextAlign.right)),
              ],
            );
          }

          return SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                left: 16,
                right: 16,
                top: 16,
                bottom: 16 + MediaQuery.of(ctx).viewInsets.bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('弹幕设置',
                      style: Theme.of(ctx).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  slider('透明度', settings.opacity, 0.1, 1.0,
                      '${(settings.opacity * 100).round()}%',
                      (v) => settings.opacity = v),
                  slider('字号', settings.fontSize, 12, 28,
                      settings.fontSize.round().toString(),
                      (v) => settings.fontSize = v),
                  slider('速度', settings.speed, 0.5, 2.0,
                      '${settings.speed.toStringAsFixed(1)}x',
                      (v) => settings.speed = v),
                  slider('显示区域', settings.area, 0.25, 1.0,
                      '${(settings.area * 100).round()}%',
                      (v) => settings.area = v),
                  Row(
                    children: [
                      const Text('滚动'),
                      Switch(
                        value: settings.showScroll,
                        onChanged: (v) =>
                            apply(() => settings.showScroll = v),
                      ),
                      const Text('顶部'),
                      Switch(
                        value: settings.showTop,
                        onChanged: (v) => apply(() => settings.showTop = v),
                      ),
                      const Text('底部'),
                      Switch(
                        value: settings.showBottom,
                        onChanged: (v) =>
                            apply(() => settings.showBottom = v),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      const Text('防挡人'),
                      Switch(
                        value: settings.antiBlock,
                        onChanged: (v) =>
                            apply(() => settings.antiBlock = v),
                      ),
                      const Expanded(
                        child: Text('中间区域降透明、优先顶部显示',
                            style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                  if (_danmakuMatched.isNotEmpty)
                    Text('当前匹配：$_danmakuMatched',
                        style: const TextStyle(fontSize: 12)),
                  if (_danmakuReason.isNotEmpty &&
                      _danmakuMatched.isEmpty)
                    Text(_danmakuReason,
                        style: const TextStyle(fontSize: 12)),
                  if (_danmakuCandidates.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    const Text('手动选择匹配（选后记住）',
                        style: TextStyle(fontSize: 12)),
                    for (final c in _danmakuCandidates)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(c.title, maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            '相似度 ${(c.score * 100).round()}%'
                            '${c.year != null ? ' · ${c.year}' : ''}'
                            '${c.episodeCount != null ? ' · ${c.episodeCount}集' : ''}'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () {
                          Navigator.pop(ctx);
                          unawaited(_pickDanmaku(c));
                        },
                      ),
                  ],
                  TextField(
                    controller: blockCtl,
                    decoration: const InputDecoration(
                      labelText: '屏蔽词（逗号分隔）',
                      hintText: '如：广告,剧透',
                    ),
                    onChanged: (v) => apply(() => settings.blockKeywords = v),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(blockCtl.dispose);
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
    _hint('${sec >= 0 ? '+' : ''}$sec 秒 · ${_fmt(t.inSeconds)}');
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
      case 'pip':
        return _pipEnabled && (Platform.isIOS || Platform.isAndroid);
      case 'skipMark':
        return widget.record;
      default:
        return true;
    }
  }

  Widget _customButton(String key, VideoPlayerController v) {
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
        return GlassCircleButton(
          icon: Icons.photo_camera_outlined,
          size: 38,
          iconSize: 20,
          overlay: true,
          tooltip: '截图',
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
      case 'pip':
        return IconButton(
          tooltip: '画中画',
          icon: const Icon(Icons.picture_in_picture_alt, color: Colors.white),
          onPressed: (_pipEnabled && _pipSupported && _pipReady)
              ? _startPip
              : null,
        );
      case 'fullscreen':
        return IconButton(
          tooltip: _landscape ? '退出全屏' : '转屏/全屏',
          icon: Icon(
              _landscape ? Icons.fullscreen_exit : Icons.fullscreen,
              color: Colors.white),
          onPressed: _toggleFullscreen,
        );
      default:
        return const SizedBox.shrink();
    }
  }

  void _showEpisodes() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.9,
        builder: (ctx, scrollCtl) => ListView(
          controller: scrollCtl,
          padding: const EdgeInsets.all(16),
          children: [
            Text('选集', style: Theme.of(ctx).textTheme.titleMedium),
            for (var li = 0; li < widget.lines.length; li++) ...[
              const SizedBox(height: 12),
              Text(widget.lines[li].$1,
                  style: Theme.of(ctx).textTheme.titleSmall),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var ei = 0; ei < widget.lines[li].$2.length; ei++)
                    ChoiceChip(
                      label: Text(widget.lines[li].$2[ei].$1),
                      selected: li == _lineIdx && ei == _epIdx,
                      onSelected: (_) {
                        Navigator.pop(ctx);
                        _playEpisode(li, ei);
                      },
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = _video;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_exitWithPip());
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: _error != null
            ? Stack(
                children: [
                  Positioned(
                    top: 0,
                    left: 0,
                    child: IconButton(
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      onPressed: () => Navigator.pop(context),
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
                        ],
                      ),
                    ),
                  ),
                ],
              )
            : v == null
                ? Stack(
                    children: [
                      Positioned(
                        top: 0,
                        left: 0,
                        child: IconButton(
                          icon:
                              const Icon(Icons.arrow_back, color: Colors.white),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ),
                      const Center(child: CircularProgressIndicator()),
                    ],
                  )
                : LayoutBuilder(
                    builder: (ctx, constraints) =>
                        _buildPlayer(ctx, v, constraints.maxWidth),
                  ),
      ),
      ),
    );
  }

  Widget _buildPlayer(
      BuildContext context, VideoPlayerController v, double width) {
    final pos = _seekPreview ?? v.value.position;
    final dur = v.value.duration;
    // 跳过胶囊/预览气泡的预计算（Positioned 必须直属 Stack，不能包 Builder）
    final skipSeg =
        (!_locked && _seekPreview == null) ? _activeSkipSegment() : null;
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
        Center(
          child: Transform.scale(
            scale: _zoomScale,
            child: RepaintBoundary(
              key: _shotKey,
              child: AspectRatio(
                aspectRatio:
                    v.value.aspectRatio == 0 ? 16 / 9 : v.value.aspectRatio,
                child: VideoPlayer(v),
              ),
            ),
          ),
        ),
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
            }
          },
          onPointerMove: (e) {
            if (!_pointers.containsKey(e.pointer)) return;
            _pointers[e.pointer] = e.localPosition;
            if (_controls.pinchZoom && _pointers.length == 2 &&
                _pinchStartDist > 0) {
              final pts = _pointers.values.toList();
              final dist = (pts[0] - pts[1]).distance;
              setState(() => _zoomScale =
                  (_pinchStartScale * dist / _pinchStartDist)
                      .clamp(0.5, 4.0));
              _hint('画面 ${_zoomScale.toStringAsFixed(1)}x');
            }
          },
          onPointerUp: (e) {
            _pointers.remove(e.pointer);
            if (_pointers.isEmpty) _clearHint();
          },
          onPointerCancel: (e) => _pointers.remove(e.pointer),
          child: GestureDetector(
          behavior: HitTestBehavior.opaque,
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
            _toggleControls();
          },
          onDoubleTapDown: (d) {
            if (_locked && !_controls.lockedAllowGestures) return;
            final x = d.localPosition.dx;
            final side = x < width / 3 || x > width * 2 / 3;
            final action =
                side ? _controls.doubleTapSides : _controls.doubleTapCenter;
            if (action == 'none') return;
            if (action == 'playPause' || !side) {
              v.value.isPlaying ? v.pause() : v.play();
              _hint(v.value.isPlaying ? '播放' : '暂停');
              Future.delayed(
                  const Duration(milliseconds: 600), _clearHint);
              return;
            }
            // 双击两侧快进/快退（时长按操控设置），连点累积松手 seek 一次
            final step = x < width / 3
                ? -_controls.backSec
                : _controls.forwardSec;
            final base = _tapSeekTarget ?? v.value.position;
            var t = base + Duration(seconds: step);
            if (t < Duration.zero) t = Duration.zero;
            if (dur > Duration.zero && t > dur) t = dur;
            _tapSeekTarget = t;
            _hint('${step >= 0 ? '+' : ''}$step 秒 · '
                '${_fmt(t.inSeconds)} / ${_fmt(dur.inSeconds)}');
            _tapSeekTimer?.cancel();
            _tapSeekTimer = Timer(const Duration(milliseconds: 300), () {
              final target = _tapSeekTarget;
              _tapSeekTarget = null;
              if (target != null) _seekTo(target);
              _clearHint();
            });
          },
          onHorizontalDragStart: (d) {
            if (_locked || _pointers.length > 1) return;
            if (_longPressSpeed) return; // 长按中左右滑调速走 longPressMove
            _draggingSeek = true;
            _dragStartX = d.localPosition.dx;
            _dragStartPos = v.value.position;
          },
          onHorizontalDragUpdate: (d) {
            if (!_draggingSeek || dur == Duration.zero) return;
            final span = (dur.inSeconds / 3).clamp(60, 600).toDouble();
            final delta = (d.localPosition.dx - _dragStartX) / width * span;
            var target = _dragStartPos + Duration(seconds: delta.round());
            if (target < Duration.zero) target = Duration.zero;
            if (target > dur) target = dur;
            setState(() => _seekPreview = target);
          },
          onHorizontalDragEnd: (_) {
            if (_seekPreview != null) _seekTo(_seekPreview!);
            setState(() => _seekPreview = null);
            _draggingSeek = false;
          },
          onVerticalDragUpdate: (d) {
            if (_locked || _pointers.length > 1) return;
            // 全屏（横屏）上下滑动才调音量亮度
            if (!_controls.verticalVolumeBrightness) return;
            final size = MediaQuery.of(context).size;
            if (size.width <= size.height) return;
            final dy = -d.delta.dy / 200;
            _verticalHintTimer?.cancel();
            if (d.localPosition.dx < width / 2) {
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
            _longPressSpeed = true;
            _longPressLocked = false;
            _speedBeforeLongPress = _speed;
            _longPressCurrentSpeed = _controls.longPressSpeed;
            _longPressStart = d.localPosition;
            v.setPlaybackSpeed(_longPressCurrentSpeed);
            _hint('${_speedLabel(_longPressCurrentSpeed)} 快进中'
                '${_controls.longPressSwipeUpLock ? ' · 上滑锁定' : ''}');
          },
          onLongPressMoveUpdate: (d) {
            if (!_longPressSpeed) return;
            final dx = d.localPosition.dx - _longPressStart.dx;
            final dy = d.localPosition.dy - _longPressStart.dy;
            if (_controls.longPressSwipeUpLock && dy < -60 &&
                !_longPressLocked) {
              _longPressLocked = true;
              _hint('倍速已锁定 ${_speedLabel(_longPressCurrentSpeed)}'
                  ' · 点一下恢复');
              return;
            }
            if (_controls.longPressSlideAdjust) {
              // 左右滑动调速：每 40px 一档
              final steps = (dx / 40).round();
              final s = (_controls.longPressSpeed + steps * 0.5)
                  .clamp(0.5, 8.0);
              if (s != _longPressCurrentSpeed) {
                _longPressCurrentSpeed = s;
                v.setPlaybackSpeed(s);
                _hint('${_speedLabel(s)} 快进中');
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
        // 手势提示
        if (_gestureHint != null)
          Center(
            child: IgnorePointer(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(_gestureHint!,
                    style: const TextStyle(color: Colors.white, fontSize: 16)),
              ),
            ),
          ),
        if (_switching)
          const Center(child: CircularProgressIndicator()),
        // seek/缓冲指示：转圈+文案，明确在加载而非卡死
        if (!_switching && (_seeking || v.value.isBuffering))
          Center(
            child: IgnorePointer(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white)),
                    SizedBox(width: 10),
                    Text('缓冲中…',
                        style: TextStyle(color: Colors.white, fontSize: 14)),
                  ],
                ),
              ),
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
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                    onPressed: () => Navigator.pop(context),
                  ),
                  Expanded(
                    child: Text(_displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white)),
                  ),
                  if (_hasContext && widget.lines.length > 1)
                    PopupMenuButton<int>(
                      tooltip: '线路',
                      initialValue: _lineIdx,
                      onSelected: _switchLine,
                      itemBuilder: (ctx) => [
                        for (var i = 0; i < widget.lines.length; i++)
                          PopupMenuItem(
                            value: i,
                            child: Text(
                                '${i == _lineIdx ? '✓ ' : ''}${widget.lines[i].$1}'),
                          ),
                      ],
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8),
                        child: Text('线路',
                            style: TextStyle(color: Colors.white)),
                      ),
                    ),
                  if (_qualities.length > 1)
                    PopupMenuButton<(String, String)>(
                      tooltip: '清晰度',
                      onSelected: _switchQuality,
                      itemBuilder: (ctx) => [
                        for (final q in _qualities)
                          PopupMenuItem(
                            value: q,
                            child: Text(
                                '${q.$1 == _qualityLabel ? '✓ ' : ''}${q.$1}'),
                          ),
                      ],
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Text(_qualityLabel ?? '清晰度',
                            style: const TextStyle(color: Colors.white)),
                      ),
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
                          Text('已去除前置广告 ${_adsStrippedSec.round()}s',
                              style: const TextStyle(
                                  color: Colors.greenAccent, fontSize: 12)),
                        ],
                      ),
                    ),
                  if (!_url.startsWith('file://'))
                    IconButton(
                      tooltip: '下载本集到离线缓存',
                      icon: _downloading
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Colors.white))
                          : const Icon(Icons.download, color: Colors.white),
                      onPressed: _downloading ? null : _downloadCurrent,
                    ),
                  if (widget.record &&
                      _danmakuSettings != null &&
                      _danmakuSettings!.enabled)
                    Tooltip(
                      message: '弹幕开关（长按设置）',
                      child: InkWell(
                        onTap: _toggleDanmaku,
                        onLongPress: _showDanmakuSettings,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 8),
                          child: Text(
                            '弹幕',
                            style: TextStyle(
                              color: _danmakuOn
                                  ? Colors.white
                                  : Colors.white38,
                              fontSize: 13,
                              decoration: _danmakuOn
                                  ? null
                                  : TextDecoration.lineThrough,
                              decorationColor: Colors.white38,
                            ),
                          ),
                        ),
                      ),
                    ),
                  PopupMenuButton<double>(
                    tooltip: '倍速',
                    initialValue: _speed,
                    onSelected: (s) async {
                      await v.setPlaybackSpeed(s);
                      if (mounted) setState(() => _speed = s);
                    },
                    itemBuilder: (ctx) => [
                      for (final s in _speeds)
                        PopupMenuItem(
                          value: s,
                          child: Text(
                              '${s == _speed ? '✓ ' : ''}${_speedLabel(s)}'),
                        ),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(_speedLabel(_speed),
                          style: const TextStyle(color: Colors.white)),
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
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      thumbShape:
                          const RoundSliderThumbShape(enabledThumbRadius: 6),
                    ),
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Slider(
                          value: dur.inMilliseconds == 0
                          ? 0
                          : (pos.inMilliseconds / dur.inMilliseconds)
                              .clamp(0.0, 1.0),
                      onChanged: (value) {
                        final target = Duration(
                            milliseconds:
                                (value * dur.inMilliseconds).round());
                        setState(() => _seekPreview = target);
                        if (_controls.seekBarDirect) {
                          // 直接定位：拖动中节流 seek，进度随手指移动
                          final now = DateTime.now();
                          if (_lastDirectSeek == null ||
                              now.difference(_lastDirectSeek!) >
                                  const Duration(milliseconds: 250)) {
                            _lastDirectSeek = now;
                            v.seekTo(target);
                          }
                        }
                      },
                      onChangeEnd: (value) {
                        _seekTo(Duration(
                            milliseconds:
                                (value * dur.inMilliseconds).round()));
                        setState(() => _seekPreview = null);
                        _armHideTimer();
                      },
                        ),
                        // 章节刻度点（Emby/Jellyfin 章节起点）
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
                                            decoration: const BoxDecoration(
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
                  Row(
                    children: [
                      const SizedBox(width: 8),
                      GlassCircleButton(
                        icon: v.value.isPlaying
                            ? Icons.pause
                            : Icons.play_arrow,
                        size: 44,
                        iconSize: 24,
                        overlay: true,
                        tooltip: v.value.isPlaying ? '暂停' : '播放',
                        onPressed: () {
                          v.value.isPlaying ? v.pause() : v.play();
                          _armHideTimer();
                        },
                      ),
                      // 自定义按钮（操控页排序/显隐，顺序即渲染顺序）；
                      // 竖屏按钮多时横滑，不挤爆时间与锁定按钮
                      Expanded(
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              for (final key in _controls.buttonOrder)
                                if (_controls.buttonVisible(key) &&
                                    _buttonAvailable(key)) ...[
                                  const SizedBox(width: 8),
                                  _customButton(key, v),
                                ],
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '${_fmt(pos.inSeconds)} / ${_fmt(dur.inSeconds)}',
                        style: const TextStyle(color: Colors.white),
                      ),
                      IconButton(
                        tooltip: '锁定',
                        icon: const Icon(Icons.lock_open, color: Colors.white),
                        onPressed: () => setState(() {
                          _locked = true;
                          _showControls = false;
                        }),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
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
        // 续播小胶囊：进度条上方左侧，不随控制栏显隐，4 秒自动消失
        if (_resumeHintSec != null)
          Positioned(
            left: 16,
            bottom: 92,
            child: GlassCapsule(
              onTap: _tapResumeHint,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.history, size: 15, color: Colors.white),
                  const SizedBox(width: 5),
                  Text(
                    '上次看到 ${_fmt(_resumeHintSec!)} · 继续播放',
                    style:
                        const TextStyle(color: Colors.white, fontSize: 12.5),
                  ),
                ],
              ),
            ),
          ),
        // 跳过胶囊：进片头/片尾区间出现（右侧，避开左侧续播胶囊）；
        // 自动模式带倒计时，可取消自动（保留手动按钮）或点×本集不再提示
        if (skipSeg != null)
          Positioned(
              right: 16,
              bottom: 92,
              child: GlassCapsule(
                onTap: () => _doSkip(skipSeg),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.fast_forward,
                        size: 15, color: Colors.white),
                    const SizedBox(width: 5),
                    Text(
                      _skipCountdownLeft != null
                          ? '${skipSeg.$2} · $_skipCountdownLeft 秒后自动'
                          : skipSeg.$2,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 12.5),
                    ),
                    if (_skipCountdownLeft != null) ...[
                      const SizedBox(width: 8),
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _cancelAutoSkip(skipSeg.$1),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                              horizontal: 4, vertical: 2),
                          child: Text('取消自动',
                              style: TextStyle(
                                  color: Colors.white70, fontSize: 12)),
                        ),
                      ),
                    ],
                    const SizedBox(width: 4),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _dismissSkip(skipSeg.$1),
                      child: const Padding(
                        padding: EdgeInsets.all(2),
                        child: Icon(Icons.close,
                            size: 15, color: Colors.white70),
                      ),
                    ),
                  ],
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
