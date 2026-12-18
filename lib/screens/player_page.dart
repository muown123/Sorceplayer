import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:native_picture_in_picture/native_picture_in_picture.dart';
import 'package:native_picture_in_picture/pip_event.dart';
import 'package:video_player/video_player.dart';

import '../models/models.dart';
import '../services/hls_proxy.dart';
import '../services/offline.dart';
import '../services/store.dart';
import '../widgets/glass.dart';

/// 一集地址解析器：详情页注入，爬虫源经 spider.play，直链原样返回。
typedef EpisodeResolver = Future<({String url, Map<String, String> headers})?>
    Function(String line, String epName, String rawUrl);

/// 播放页：m3u8 / mp4 直链播放（AVPlayer / ExoPlayer / Windows 插件）。
///
/// 手势：横滑调进度（松手跳转）、左半屏竖滑调亮度（遮罩模拟，
/// 不改系统亮度）、右半屏竖滑调音量、双击左右快退/快进 10 秒、
/// 双击中间暂停/播放、单击显隐控制栏、长按 2 倍速（松手恢复）。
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

  // 跳片头/片尾（设置页可改，秒）
  int _skipIntro = 0;
  int _skipOutro = 0;
  bool _autoNextFired = false;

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
    ]);
    _skipIntro = vals[0] as int;
    _skipOutro = vals[1] as int;
    _speed = vals[2] as double;
    _pipEnabled = vals[3] as bool;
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
      if (seekTo == null && applySkipIntro) {
        final startSec = _skipIntro + (adOffsetSec > 0 ? adOffsetSec : 0);
        if (startSec > 0) await c.seekTo(Duration(seconds: startSec));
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

  /// 每帧回调：刷新进度条、片尾自动下一集、播完自动下一集。
  void _onTick() {
    final v = _video;
    if (v == null || !mounted) return;
    _syncPipPlayState(v);
    final pos = v.value.position;
    final dur = v.value.duration;
    if (_hasNext && !_autoNextFired && dur > Duration.zero) {
      final remain = dur - pos;
      if ((_skipOutro > 0 && remain.inSeconds <= _skipOutro) ||
          remain <= const Duration(milliseconds: 500)) {
        _autoNextFired = true;
        _playEpisode(_lineIdx, _epIdx + 1);
        return;
      }
    }
    if (_seeking && !v.value.isBuffering) _seeking = false;
    // 进度条刷新：控制栏可见或拖动中才重绘，省电
    if (_showControls || _seekPreview != null || _seeking) setState(() {});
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
    });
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
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    if (mounted) setState(() {});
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
    return Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: AspectRatio(
            aspectRatio:
                v.value.aspectRatio == 0 ? 16 / 9 : v.value.aspectRatio,
            child: VideoPlayer(v),
          ),
        ),
        // 亮度遮罩（手势模拟，不改系统亮度）
        if (_brightness < 1)
          IgnorePointer(
            child: Container(
                color: Colors.black.withValues(alpha: 1 - _brightness)),
          ),
        // 手势层
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _toggleControls,
          onDoubleTapDown: (d) {
            final x = d.localPosition.dx;
            if (x < width / 3 || x > width * 2 / 3) {
              // 连点累积、停手 300ms 后只 seek 一次，避免连续 seek 堆积卡顿
              final base = _tapSeekTarget ?? v.value.position;
              var t = base +
                  Duration(seconds: x < width / 3 ? -10 : 10);
              if (t < Duration.zero) t = Duration.zero;
              if (dur > Duration.zero && t > dur) t = dur;
              _tapSeekTarget = t;
              _hint('${_fmt(t.inSeconds)} / ${_fmt(dur.inSeconds)}');
              _tapSeekTimer?.cancel();
              _tapSeekTimer = Timer(const Duration(milliseconds: 300), () {
                final target = _tapSeekTarget;
                _tapSeekTarget = null;
                if (target != null) _seekTo(target);
                _clearHint();
              });
            } else {
              v.value.isPlaying ? v.pause() : v.play();
              _hint(v.value.isPlaying ? '播放' : '暂停');
            }
            Future.delayed(const Duration(milliseconds: 600), _clearHint);
          },
          onHorizontalDragStart: (d) {
            _draggingSeek = true;
            _dragStartX = d.localPosition.dx;
            _dragStartPos = v.value.position;
          },
          onHorizontalDragUpdate: (d) {
            if (!_draggingSeek || dur == Duration.zero) return;
            // 全屏宽滑动 = 总时长 1/3，最少 60 秒
            final span = (dur.inSeconds / 3).clamp(60, 600).toDouble();
            final delta = (d.localPosition.dx - _dragStartX) / width * span;
            var target = _dragStartPos + Duration(seconds: delta.round());
            if (target < Duration.zero) target = Duration.zero;
            if (target > dur) target = dur;
            setState(() => _seekPreview = target);
            _hint('${_fmt(target.inSeconds)} / ${_fmt(dur.inSeconds)}');
          },
          onHorizontalDragEnd: (_) {
            if (_seekPreview != null) _seekTo(_seekPreview!);
            setState(() => _seekPreview = null);
            _draggingSeek = false;
            _clearHint();
          },
          onVerticalDragUpdate: (d) {
            final dy = -d.delta.dy / 200; // 上滑增大
            if (d.localPosition.dx < width / 2) {
              setState(() =>
                  _brightness = (_brightness + dy).clamp(0.2, 1.0));
              _hint('亮度 ${(_brightness * 100).round()}%');
            } else {
              setState(() => _volume = (_volume + dy).clamp(0.0, 1.0));
              v.setVolume(_volume);
              _hint('音量 ${(_volume * 100).round()}%');
            }
          },
          onVerticalDragEnd: (_) => _clearHint(),
          onLongPressStart: (_) {
            _longPressSpeed = true;
            v.setPlaybackSpeed(2.0);
            _hint('2 倍速');
          },
          onLongPressEnd: (_) {
            if (_longPressSpeed) v.setPlaybackSpeed(_speed);
            _longPressSpeed = false;
            _clearHint();
          },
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
                    child: Slider(
                      value: dur.inMilliseconds == 0
                          ? 0
                          : (pos.inMilliseconds / dur.inMilliseconds)
                              .clamp(0.0, 1.0),
                      onChanged: (value) {
                        // 拖动中只更新预览+时间气泡，松手才真正 seek
                        final target = Duration(
                            milliseconds:
                                (value * dur.inMilliseconds).round());
                        setState(() => _seekPreview = target);
                        _hint(
                            '${_fmt(target.inSeconds)} / ${_fmt(dur.inSeconds)}');
                      },
                      onChangeEnd: (value) {
                        _seekTo(Duration(
                            milliseconds:
                                (value * dur.inMilliseconds).round()));
                        setState(() => _seekPreview = null);
                        _clearHint();
                        _armHideTimer();
                      },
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
                      if (_hasNext) ...[
                        const SizedBox(width: 8),
                        GlassCircleButton(
                          icon: Icons.skip_next,
                          size: 38,
                          iconSize: 20,
                          overlay: true,
                          tooltip: '下一集',
                          onPressed: () =>
                              _playEpisode(_lineIdx, _epIdx + 1),
                        ),
                      ],
                      const SizedBox(width: 10),
                      Text(
                        '${_fmt(pos.inSeconds)} / ${_fmt(dur.inSeconds)}',
                        style: const TextStyle(color: Colors.white),
                      ),
                      const Spacer(),
                      if (_hasContext)
                        TextButton(
                          onPressed: _showEpisodes,
                          child: const Text('选集',
                              style: TextStyle(color: Colors.white)),
                        ),
                      if (_pipEnabled && _pipSupported && _pipReady)
                        IconButton(
                          tooltip: '画中画',
                          icon: const Icon(Icons.picture_in_picture_alt,
                              color: Colors.white),
                          onPressed: _startPip,
                        ),
                      IconButton(
                        tooltip: _landscape ? '退出全屏' : '全屏',
                        icon: Icon(
                            _landscape
                                ? Icons.fullscreen_exit
                                : Icons.fullscreen,
                            color: Colors.white),
                        onPressed: _toggleFullscreen,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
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
      ],
    );
  }
}
