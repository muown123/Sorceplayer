import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Colors, TextStyle;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:video_player/video_player.dart';

import 'player_kernel.dart';

/// 三内核统一控制器：对外暴露与 VideoPlayerController 相同的
/// value（VideoPlayerValue）与 play/pause/seekTo/setVolume/
/// setPlaybackSpeed/initialize/dispose，播放页逻辑不用分叉。
/// - system：video_player（AVPlayer/ExoPlayer/Windows 系统框架）
/// - mpv：media_kit（libmpv）全格式软解
/// - ksplayer/aether：iOS 原生 KSPlayer / AetherEngine
///   （MethodChannel+UiKitView，原生侧见 KSPlayer注入说明.md
///   / AetherEngine注入说明.md；未注入的构建 initialize 直接
///   抛中文错误，播放页据此自动切下一内核）
class KernelVideoController extends ChangeNotifier {
  KernelVideoController({
    required this.kernel,
    required this.url,
    this.headers = const {},
    this.isFile = false,
  });

  final PlayerKernel kernel;
  final String url;
  final Map<String, String> headers;
  final bool isFile;

  VideoPlayerValue _value = const VideoPlayerValue.uninitialized();
  VideoPlayerValue get value => _value;

  VideoPlayerController? _system;
  mk.Player? _mpv;
  mkv.VideoController? _mpvVideo;
  MethodChannel? _ksChannel;

  /// MPV 字幕样式（播放设置面板字幕页真接线；其他内核忽略）。
  double subtitleScale = 1.0;
  double subtitleOpacity = 1.0;
  String subtitlePosition = 'bottom'; // bottom/lower/top

  /// MPV 内嵌字幕是否渲染：外挂/翻译覆盖层接管时关掉防双行，
  /// 字幕文本流（currentSubtitleText）不受影响。
  bool subtitleRenderVisible = true;

  void setSubtitleRenderVisible(bool visible) {
    if (subtitleRenderVisible == visible) return;
    subtitleRenderVisible = visible;
    if (!_disposed) notifyListeners();
  }

  /// MPV 当前内嵌字幕文本（字幕翻译实时翻当前句用）。
  String currentSubtitleText = '';

  void applySubtitleStyle({
    double? scale,
    double? opacity,
    String? position,
  }) {
    if (scale != null) subtitleScale = scale;
    if (opacity != null) subtitleOpacity = opacity;
    if (position != null) subtitlePosition = position;
    if (!_disposed) notifyListeners();
  }

  /// 外挂字幕（文件路径或 http 地址）：MPV SubtitleTrack.uri。
  /// 非 MPV 返回 false，调用方先切 MPV。
  Future<bool> setExternalSubtitle(String uri, {String? title}) async {
    final player = _mpv;
    if (player == null) return false;
    await player.setSubtitleTrack(
        mk.SubtitleTrack.uri(uri, title: title ?? '外挂字幕'));
    return true;
  }

  /// 智能补帧：libmpv interpolation + display-resample。
  /// 非 MPV 返回 false（系统/KS/Aether 无此开关，不假装）。
  Future<bool> setSmartFrame(bool on) async {
    final platform = _mpv?.platform;
    if (platform is! mk.NativePlayer) return false;
    await platform.setProperty('video-sync', on ? 'display-resample' : 'audio');
    await platform.setProperty('interpolation', on ? 'yes' : 'no');
    if (on) await platform.setProperty('tscale', 'oversample');
    return true;
  }
  final List<StreamSubscription<dynamic>> _subs = [];
  bool _disposed = false;
  static int _ksSeq = 0;
  late final int _ksId = ++_ksSeq;

  void _set(VideoPlayerValue v) {
    if (_disposed) return;
    _value = v;
    notifyListeners();
  }

  void _patch({
    Duration? duration,
    Duration? position,
    bool? isPlaying,
    bool? isBuffering,
    bool? isInitialized,
    Size? size,
    double? playbackSpeed,
    String? errorDescription,
    List<DurationRange>? buffered,
  }) {
    _set(_value.copyWith(
      duration: duration,
      position: position,
      isPlaying: isPlaying,
      isBuffering: isBuffering,
      isInitialized: isInitialized,
      size: size,
      playbackSpeed: playbackSpeed,
      errorDescription: errorDescription,
      buffered: buffered,
    ));
  }

  Future<void> initialize() async {
    switch (kernel) {
      case PlayerKernel.system:
        _system = isFile
            ? VideoPlayerController.file(File(Uri.parse(url).toFilePath()))
            : VideoPlayerController.networkUrl(Uri.parse(url),
                httpHeaders: headers);
        _system!.addListener(_syncSystem);
        await _system!.initialize();
        _syncSystem();
      case PlayerKernel.mpv:
        await _initMpv();
      case PlayerKernel.ksplayer:
      case PlayerKernel.aether:
        await _initNative();
    }
  }

  void _syncSystem() {
    final c = _system;
    if (c != null) _set(c.value);
  }

  Future<void> _initMpv() async {
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(
        title: 'Sorce',
        // 缓冲与起播：弱网先出画，demuxer 缓存上限防内存涨
        bufferSize: 128 * 1024 * 1024,
      ),
    );
    _mpv = player;
    _mpvVideo = mkv.VideoController(player);
    final platform = player.platform;
    if (platform is mk.NativePlayer) {
      // 能硬解就硬解（VideoToolbox/MediaCodec），解不了自动软解
      await platform.setProperty('hwdec', 'auto-safe');
      await platform.setProperty('cache', 'yes');
      await platform.setProperty('demuxer-max-bytes', '134217728');
      // .cas 云盘冷启动：不等缓存填满才出帧/报时长，
      // paused 打开时 cache-pause-initial 会让 duration
      // 一直不来、初始化干等到超时（2026-12-21 Emby 截图）。
      await platform.setProperty('cache-pause-initial', 'no');
      // cache-secs 20：PiP 期间主播放器暂停、demuxer 继续
      // 预读，回前台 seek 到小窗位置尽量命中本地缓存，
      // 不重新拉流等关键帧（画面卡 2-3 秒的主因之一）。
      // 内存仍受 demuxer-max-bytes 64MB 封顶。
      // 暂停续缓存：cache-secs 拉大，暂停时 demuxer 继续
      // 预读到内存上限（128MB 封顶，14Mbps 约 70 秒量级），
      // 不再只缓存 20 秒就停。
      await platform.setProperty('cache-secs', '300');
      await platform.setProperty('demuxer-readahead-secs', '30');
      await platform.setProperty('demuxer-max-back-bytes', '33554432');
      await platform.setProperty('network-timeout', '20');
      // HLS 清单内分片放行：本地代理分片/特殊协议分片被
      // ffmpeg 白名单拒绝时报 unsafe URL（虎牙放映厅）。
      await platform.setProperty('demuxer-lavf-o',
          'protocol_whitelist=[file,http,https,tcp,tls,crypto,data],allowed_extensions=ALL');
    }
    final ready = Completer<void>();
    void maybeReady() {
      // 就绪不只认 duration/playing：paused 打开 + 云盘
      // moov 在尾部时 duration 很晚才来，但轨道/尺寸已
      // 解析出就说明链路通了，先上屏让播放器自己缓冲。
      final st = player.state;
      final hasVideoTrack =
          st.tracks.video.any((t) => t.id != 'auto' && t.id != 'no');
      if (!ready.isCompleted &&
          (_value.duration > Duration.zero ||
              _value.isPlaying ||
              hasVideoTrack ||
              ((st.width ?? 0) > 0 && (st.height ?? 0) > 0))) {
        ready.complete();
      }
    }

    _subs.addAll([
      player.stream.position.listen((p) {
        _patch(position: p);
        maybeReady();
      }),
      player.stream.duration.listen((d) {
        _patch(duration: d, isInitialized: d > Duration.zero);
        maybeReady();
      }),
      player.stream.playing.listen((p) {
        _patch(isPlaying: p);
        maybeReady();
      }),
      player.stream.buffering.listen((b) => _patch(isBuffering: b)),
      player.stream.buffer.listen((b) => _patch(
          buffered: [DurationRange(Duration.zero, b)])),
      player.stream.width.listen((_) {
        _syncMpvSize(player);
        maybeReady();
      }),
      player.stream.height.listen((_) {
        _syncMpvSize(player);
        maybeReady();
      }),
      player.stream.error.listen((e) {
        if (e.isEmpty) return;
        _patch(errorDescription: e);
        if (!ready.isCompleted) ready.completeError(Exception(e));
      }),
      // 音轨列表/当前轨变化通知 UI（音轨按钮菜单刷新勾选）
      player.stream.tracks.listen((_) {
        maybeReady();
        if (!_disposed) notifyListeners();
      }),
      player.stream.subtitle.listen((lines) {
        final text = lines.join('\n').trim();
        if (text != currentSubtitleText) {
          currentSubtitleText = text;
          if (!_disposed) notifyListeners();
        }
      }),
      player.stream.track.listen((_) {
        if (!_disposed) notifyListeners();
      }),
      player.stream.completed.listen((done) {
        if (done) {
          _patch(
              isPlaying: false,
              position: _value.duration,
              isBuffering: false);
        }
      }),
    ]);
    await player.open(
      mk.Media(url,
          httpHeaders: {
            if (!headers.keys
                .any((k) => k.toLowerCase() == 'user-agent'))
              'User-Agent':
                  'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
            ...headers,
          }),
      play: false,
    );
    // 直播无时长：等到 playing 也算就绪（maybeReady 已处理）
    await ready.future;
    _patch(isInitialized: true);
  }

  void _syncMpvSize(mk.Player player) {
    final w = player.state.width ?? 0;
    final h = player.state.height ?? 0;
    if (w > 0 && h > 0) _patch(size: Size(w.toDouble(), h.toDouble()));
  }

  Future<void> _initNative() async {
    final isAether = kernel == PlayerKernel.aether;
    final name = isAether ? 'AetherEngine' : 'KSPlayer';
    if (!Platform.isIOS) {
      throw Exception('$name 内核仅支持 iOS');
    }
    final channel =
        MethodChannel('sorce/${isAether ? 'aether' : 'ksplayer'}/$_ksId');
    _ksChannel = channel;
    final ready = Completer<void>();
    channel.setMethodCallHandler((call) async {
      if (call.method != 'state') return;
      final m = Map<String, dynamic>.from(call.arguments as Map);
      final err = m['error'] as String?;
      _patch(
        duration: Duration(milliseconds: (m['durationMs'] as num?)?.toInt() ?? 0),
        position: Duration(milliseconds: (m['positionMs'] as num?)?.toInt() ?? 0),
        isPlaying: m['isPlaying'] as bool? ?? false,
        isBuffering: m['isBuffering'] as bool? ?? false,
        isInitialized: m['isInitialized'] as bool? ?? false,
        size: Size(
          (m['width'] as num?)?.toDouble() ?? 0,
          (m['height'] as num?)?.toDouble() ?? 0,
        ),
        errorDescription: err,
      );
      if (err != null && err.isNotEmpty && !ready.isCompleted) {
        ready.completeError(Exception(err));
      } else if ((_value.isInitialized || _value.isPlaying) &&
          !ready.isCompleted) {
        ready.complete();
      }
    });
    try {
      await channel.invokeMethod<void>('open', {
        'url': url,
        'headers': headers,
        'isFile': isFile,
      });
    } on MissingPluginException {
      throw Exception('$name 内核未注入本构建（需按 '
          '${isAether ? 'AetherEngine' : 'KSPlayer'}注入说明.md '
          '在 CI 注入原生侧），已自动切换其他内核');
    }
    await ready.future;
  }

  Future<void> play() async {
    switch (kernel) {
      case PlayerKernel.system:
        await _system?.play();
      case PlayerKernel.mpv:
        await _mpv?.play();
      case PlayerKernel.aether:
      case PlayerKernel.ksplayer:
        await _ksChannel?.invokeMethod<void>('play');
    }
  }

  Future<void> pause() async {
    switch (kernel) {
      case PlayerKernel.system:
        await _system?.pause();
      case PlayerKernel.mpv:
        await _mpv?.pause();
      case PlayerKernel.aether:
      case PlayerKernel.ksplayer:
        await _ksChannel?.invokeMethod<void>('pause');
    }
  }

  Future<void> seekTo(Duration position) async {
    // 乐观更新位置：手势/进度条不等内核回吐
    _patch(position: position);
    switch (kernel) {
      case PlayerKernel.system:
        await _system?.seekTo(position);
      case PlayerKernel.mpv:
        await _mpv?.seek(position);
      case PlayerKernel.aether:
      case PlayerKernel.ksplayer:
        await _ksChannel
            ?.invokeMethod<void>('seek', {'positionMs': position.inMilliseconds});
    }
  }

  /// 回前台视频重同步：后台期间渲染停、音频继续走，
  /// 回前台后视频队列里积压旧帧/纹理重建，画面快进式
  /// 卡顿 2-3 秒才跟上声音。对当前音频位置做一次精确
  /// seek 冲掉旧视频队列、按音频时钟重新出帧；位置就在
  /// demuxer 缓存内（刚播过），不重新拉流。缓冲中不做，
  /// 免得雪上加霜。
  Future<void> resyncAfterForeground() async {
    if (_disposed || !_value.isPlaying || _value.isBuffering) return;
    try {
      switch (kernel) {
        case PlayerKernel.mpv:
          final player = _mpv;
          final platform = player?.platform;
          if (player == null || platform is! mk.NativePlayer) return;
          final pos = player.state.position;
          if (pos <= Duration.zero) return;
          await platform.command(
              ['seek', '${pos.inMilliseconds / 1000}', 'absolute+exact']);
        case PlayerKernel.system:
          final c = _system;
          if (c == null) return;
          await c.seekTo(c.value.position);
        case PlayerKernel.aether:
        case PlayerKernel.ksplayer:
          await _ksChannel?.invokeMethod<void>(
              'seek', {'positionMs': _value.position.inMilliseconds});
      }
    } catch (_) {}
  }

  Future<void> setVolume(double volume) async {
    final v = volume.clamp(0.0, 1.0);
    switch (kernel) {
      case PlayerKernel.system:
        await _system?.setVolume(v);
      case PlayerKernel.mpv:
        await _mpv?.setVolume(v * 100);
      case PlayerKernel.aether:
      case PlayerKernel.ksplayer:
        await _ksChannel?.invokeMethod<void>('setVolume', {'volume': v});
    }
  }

  Future<void> setPlaybackSpeed(double speed) async {
    _patch(playbackSpeed: speed);
    switch (kernel) {
      case PlayerKernel.system:
        await _system?.setPlaybackSpeed(speed);
      case PlayerKernel.mpv:
        await _mpv?.setRate(speed);
      case PlayerKernel.aether:
      case PlayerKernel.ksplayer:
        await _ksChannel?.invokeMethod<void>('setRate', {'rate': speed});
    }
  }

  /// 可选音轨（仅 MPV 内核有；系统/KS 返回空）。
  /// 多音轨 mkv（国语/粤语/评论轨）靠这里切换，
  /// 默认轨无声/选错轨时用户可手动换。
  List<({String id, String label})> get audioTracks {
    final player = _mpv;
    if (kernel != PlayerKernel.mpv || player == null) return const [];
    final tracks = player.state.tracks.audio
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    return [
      for (var i = 0; i < tracks.length; i++)
        (
          id: tracks[i].id,
          label: () {
            final parts = [
              if ((tracks[i].title ?? '').isNotEmpty) tracks[i].title!,
              if ((tracks[i].language ?? '').isNotEmpty)
                tracks[i].language!,
            ].join(' · ');
            return parts.isEmpty ? '音轨 ${i + 1}' : parts;
          }(),
        ),
    ];
  }

  String? get selectedAudioTrackId =>
      kernel == PlayerKernel.mpv ? _mpv?.state.track.audio.id : null;

  Future<void> setAudioTrackById(String id) async {
    final player = _mpv;
    if (kernel != PlayerKernel.mpv || player == null) return;
    for (final t in player.state.tracks.audio) {
      if (t.id == id) {
        await player.setAudioTrack(t);
        if (!_disposed) notifyListeners();
        return;
      }
    }
  }

  /// 可选字幕轨（仅 MPV 内核有；系统/KS 返回空）。
  /// mkv 内嵌字幕（中/英/特效轨）靠这里切换；关闭字幕
  /// 用 id='no'（setSubtitleTrackById 同样认）。
  List<({String id, String label})> get subtitleTracks {
    final player = _mpv;
    if (kernel != PlayerKernel.mpv || player == null) return const [];
    final tracks = player.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    return [
      for (var i = 0; i < tracks.length; i++)
        (
          id: tracks[i].id,
          label: () {
            final parts = [
              if ((tracks[i].title ?? '').isNotEmpty) tracks[i].title!,
              if ((tracks[i].language ?? '').isNotEmpty)
                tracks[i].language!,
            ].join(' · ');
            return parts.isEmpty ? '字幕轨 ${i + 1}' : parts;
          }(),
        ),
    ];
  }

  String? get selectedSubtitleTrackId =>
      kernel == PlayerKernel.mpv ? _mpv?.state.track.subtitle.id : null;

  Future<void> setSubtitleTrackById(String id) async {
    final player = _mpv;
    if (kernel != PlayerKernel.mpv || player == null) return;
    for (final t in player.state.tracks.subtitle) {
      if (t.id == id) {
        await player.setSubtitleTrack(t);
        if (!_disposed) notifyListeners();
        return;
      }
    }
    // 列表里没有伪轨时兜底构造（关闭字幕 id='no'）
    if (id == 'no') {
      await player.setSubtitleTrack(mk.SubtitleTrack.no());
      if (!_disposed) notifyListeners();
    }
  }

  /// 画面 widget：系统纹理 / mpv 纹理 / KS·Aether UiKitView。
  Widget buildView() {
    switch (kernel) {
      case PlayerKernel.system:
        final c = _system;
        return c == null ? const SizedBox.shrink() : VideoPlayer(c);
      case PlayerKernel.mpv:
        final c = _mpvVideo;
        return c == null
            ? const SizedBox.shrink()
            : mkv.Video(
                controller: c,
                controls: mkv.NoVideoControls,
                subtitleViewConfiguration: mkv.SubtitleViewConfiguration(
                  visible: subtitleRenderVisible,
                  // 基数 24 在真机显小（截图字幕近乎看不清），
                  // 提到 32 并加粗+描影；已存 subtitleScale 不受影响。
                  style: TextStyle(
                    height: 1.35,
                    fontSize: 32.0 * subtitleScale,
                    fontWeight: FontWeight.w600,
                    color: Colors.white.withValues(alpha: subtitleOpacity),
                    backgroundColor:
                        Colors.black.withValues(alpha: 0.45 * subtitleOpacity),
                    shadows: const [
                      Shadow(color: Colors.black, blurRadius: 4),
                    ],
                  ),
                  textAlign: TextAlign.center,
                  padding: EdgeInsets.fromLTRB(
                      24,
                      subtitlePosition == 'top' ? 24 : 0,
                      24,
                      switch (subtitlePosition) {
                        'lower' => 130.0,
                        'top' => 320,
                        _ => 84.0,
                      }),
                ),
              );
      case PlayerKernel.aether:
      case PlayerKernel.ksplayer:
        return UiKitView(
          viewType: kernel == PlayerKernel.aether
              ? 'sorce/aether_view'
              : 'sorce/ksplayer_view',
          creationParams: {'id': _ksId},
          creationParamsCodec: const StandardMessageCodec(),
        );
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    for (final s in _subs) {
      await s.cancel();
    }
    _system?.removeListener(_syncSystem);
    await _system?.dispose();
    await _mpv?.dispose();
    try {
      await _ksChannel?.invokeMethod<void>('dispose');
    } catch (_) {}
    _ksChannel?.setMethodCallHandler(null);
    super.dispose();
  }
}
