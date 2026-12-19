import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import 'media_sources.dart' hide MediaItem;

/// 全局音乐播放服务（单例）：播放器不绑页面，返回列表音乐不停。
/// 播放页只是视图；列表页旋转悬浮按钮读这里的状态。
/// 停止（stop）才释放播放器并清队列，悬浮按钮随之隐藏。
class MusicPlayerService extends ChangeNotifier {
  MusicPlayerService._();
  static final MusicPlayerService instance = MusicPlayerService._();

  MediaPlugin? plugin;
  List<Map<String, dynamic>> tracks = [];
  int index = 0;
  VideoPlayerController? player;
  bool loading = false;
  String? error;
  String quality = '320k';
  List<({int sec, String text})> lyrics = [];
  bool lyricsLoading = false;
  String _lyricsKey = '';

  /// 代次：切歌/停止后旧的异步解析结果直接丢弃，防串歌。
  int _gen = 0;

  // ---- 后台播放（退桌面/锁屏不停）----
  // iOS：audio_session 设 playback 类别 + Info.plist UIBackgroundModes
  // audio（workflow 已注入）；Android：audio_service 前台服务保活。
  // 锁屏/通知栏控制走 audio_service 的 handler 回调到本服务。
  _MusicAudioHandler? _handler;
  bool _bgInitTried = false;
  bool _resumeAfterInterruption = false;
  DateTime _lastSync = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _ensureBackground() async {
    if (_bgInitTried) return;
    _bgInitTried = true;
    if (!(Platform.isAndroid || Platform.isIOS || Platform.isMacOS)) return;
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      session.interruptionEventStream.listen((e) {
        if (e.begin) {
          _resumeAfterInterruption = isPlaying;
          if (isPlaying) pause();
        } else if (_resumeAfterInterruption &&
            e.type == AudioInterruptionType.pause) {
          _resumeAfterInterruption = false;
          toggle();
        }
      });
      session.becomingNoisyEventStream.listen((_) {
        if (isPlaying) pause();
      });
      _handler = await AudioService.init(
        builder: () => _MusicAudioHandler(this),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.muown.muown_player.audio',
          androidNotificationChannelName: '音乐播放',
          androidStopForegroundOnPause: true,
        ),
      );
    } catch (_) {
      // 后台服务初始化失败不挡前台播放（退桌面可能被系统暂停）。
      _handler = null;
    }
  }

  /// 把当前曲目/状态同步给锁屏与通知栏。tick 时节流 1 秒，
  /// 状态变化（切歌/暂停/停止）强制同步。
  void _syncBackground({bool force = false}) {
    final h = _handler;
    if (h == null) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastSync).inMilliseconds < 1000) return;
    _lastSync = now;
    h.sync();
  }

  bool get hasQueue => plugin != null && tracks.isNotEmpty;
  bool get isPlaying => player?.value.isPlaying ?? false;
  Map<String, dynamic>? get track =>
      hasQueue && index < tracks.length ? tracks[index] : null;
  bool get hasPrev => index > 0;
  bool get hasNext => index < tracks.length - 1;

  /// 悬浮按钮只在音乐（非有声书章节）队列时出现。
  bool get showFab => hasQueue && !(plugin?.audio ?? false);

  /// 当前队列是否就是这组参数（从悬浮按钮回播放页、或点正在播的歌，
  /// 不重新解析/重播）。
  bool isSameQueue(
      MediaPlugin p, List<Map<String, dynamic>> t, int i) {
    if (!hasQueue || player == null) return false;
    if (plugin!.manifestUrl != p.manifestUrl || index != i) return false;
    if (tracks.length != t.length || i >= t.length) return false;
    final a = tracks[i], b = t[i];
    return '${a['id'] ?? ''}' == '${b['id'] ?? ''}' &&
        '${a['title'] ?? ''}' == '${b['title'] ?? ''}';
  }

  Future<void> playQueue(
      MediaPlugin p, List<Map<String, dynamic>> t, int i) async {
    plugin = p;
    tracks = t;
    index = i;
    await _ensureBackground();
    await _playCurrent();
  }

  Future<void> _playCurrent() async {
    final p = plugin;
    final t = track;
    if (p == null || t == null) return;
    final gen = ++_gen;
    loading = true;
    error = null;
    // 同一首歌切音质重播不丢已加载歌词；换歌才清。
    final key = '${p.manifestUrl}|${t['id'] ?? ''}|${t['title'] ?? ''}';
    if (key != _lyricsKey) {
      lyrics = [];
      lyricsLoading = false;
    }
    notifyListeners();
    try {
      final media = IdjMedia(p);
      final r = await media.playTrack(t, quality);
      if (gen != _gen) return;
      final old = player;
      final next = VideoPlayerController.networkUrl(Uri.parse(r.url),
          httpHeaders: r.headers);
      player = next;
      await next.initialize();
      if (gen != _gen) {
        await next.dispose();
        return;
      }
      next.addListener(_onTick);
      await old?.dispose();
      await next.play();
      _syncBackground(force: true);
      // 歌词后台加载，不串行堵播放/loading；到货后 notify 刷新歌词页。
      if (key != _lyricsKey) unawaited(_loadLyrics(media, t, gen, key));
    } catch (e) {
      if (gen == _gen) {
        error = '播放失败：${_friendlyError(e)}';
      }
    }
    if (gen == _gen) {
      loading = false;
      notifyListeners();
    }
  }

  /// 错误文案：脱敏（去掉 URL 查询串里的 key/token）+ 中文原因。
  static String _friendlyError(Object e) {
    var s = '$e';
    s = s.replaceAll(RegExp(r'(https?://[^\s?]+)\?[^\s]*'), r'$1');
    s = s.replaceAll(
        RegExp(r'\b(key|token|api_key|apikey|sign|signature)=[^&\s]*',
            caseSensitive: false),
        r'$1=***');
    s = s.replaceFirst(RegExp(r'^Exception:\s*'), '');
    if (s.contains('Connection closed') || s.contains('连接被关闭')) {
      return '音源后端连接被关闭（后端可能已失效，或当前代理节点'
          '被后端拒绝；可换个源，或让该后端地址走直连后重试）';
    }
    return '$s\n音乐源后端不稳定，可换个源或音质重试';
  }

  void _onTick() {
    final p = player;
    if (p == null) return;
    if (p.value.isCompleted && hasNext) {
      index++;
      _playCurrent();
      return;
    }
    _syncBackground();
    notifyListeners();
  }

  Future<void> toggle() async {
    final p = player;
    if (p == null) {
      await _playCurrent();
      return;
    }
    if (p.value.isPlaying) {
      await p.pause();
    } else {
      await p.play();
    }
    _syncBackground(force: true);
    notifyListeners();
  }

  Future<void> pause() async {
    await player?.pause();
    _syncBackground(force: true);
    notifyListeners();
  }

  Future<void> seek(Duration d) async {
    await player?.seekTo(d);
    _syncBackground(force: true);
    notifyListeners();
  }

  Future<void> next() async {
    if (!hasNext) return;
    index++;
    await _playCurrent();
  }

  Future<void> prev() async {
    if (!hasPrev) return;
    index--;
    await _playCurrent();
  }

  Future<void> setQuality(String q) async {
    quality = q;
    await _playCurrent();
  }

  /// 停止：释放播放器、清队列，悬浮按钮隐藏。
  Future<void> stop() async {
    _gen++;
    final p = player;
    player = null;
    plugin = null;
    tracks = [];
    index = 0;
    loading = false;
    error = null;
    lyrics = [];
    lyricsLoading = false;
    _lyricsKey = '';
    _syncBackground(force: true);
    notifyListeners();
    await p?.dispose();
  }

  Future<void> _loadLyrics(
      IdjMedia media, Map<String, dynamic> t, int gen, String key) async {
    lyricsLoading = true;
    notifyListeners();
    try {
      final ly = await media.lyrics(t);
      if (gen != _gen) return;
      final parsed = _parseLrc(ly.lrc);
      // 翻译歌词作兜底：原文为空时至少显示译文。
      lyrics = parsed.isNotEmpty ? parsed : _parseLrc(ly.tlyric);
      _lyricsKey = key;
    } catch (_) {
      if (gen == _gen) lyrics = [];
    }
    if (gen == _gen) {
      lyricsLoading = false;
      notifyListeners();
    }
  }

  List<({int sec, String text})> _parseLrc(String lrc) {
    final out = <({int sec, String text})>[];
    // 一行可带多个时间戳：[00:11.23][01:02.00]歌词；也认 [00:11:23]。
    final re = RegExp(r'\[(\d+):(\d{1,2})(?:[.:]\d+)?\]');
    final plain = <String>[];
    for (final raw in lrc.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final stamps = re.allMatches(line).toList();
      if (stamps.isEmpty) {
        // 跳过 [ti:]/[ar:]/[offset:] 等元信息行，其余留作纯文本兜底。
        if (!RegExp(r'^\[[a-zA-Z#]+:').hasMatch(line)) plain.add(line);
        continue;
      }
      final text = line.replaceAll(re, '').trim();
      if (text.isEmpty) continue;
      for (final m in stamps) {
        out.add((
          sec: int.parse(m.group(1)!) * 60 + int.parse(m.group(2)!),
          text: text
        ));
      }
    }
    if (out.isEmpty) {
      // 无时间戳纯文本歌词也要能显示（sec=-1 表示不参与高亮判定）。
      return [for (final t in plain) (sec: -1, text: t)];
    }
    out.sort((a, b) => a.sec.compareTo(b.sec));
    return out;
  }
}


/// 锁屏/通知栏控制 handler：命令转发给 MusicPlayerService，
/// 状态由服务的 _syncBackground 推过来。
class _MusicAudioHandler extends BaseAudioHandler {
  _MusicAudioHandler(this._svc);
  final MusicPlayerService _svc;

  void sync() {
    final t = _svc.track;
    if (t == null) {
      mediaItem.add(null);
      playbackState.add(PlaybackState(
        processingState: AudioProcessingState.idle,
        playing: false,
      ));
      return;
    }
    final cover = '${t['cover'] ?? ''}';
    final durSec = (t['duration'] as num?)?.toInt() ?? 0;
    mediaItem.add(MediaItem(
      id: '${t['id'] ?? _svc.index}',
      title: '${t['title'] ?? '未知歌曲'}',
      artist: '${t['artist'] ?? ''}',
      album: '${t['album'] ?? ''}',
      artUri: cover.startsWith('http') ? Uri.tryParse(cover) : null,
      duration: durSec > 0 ? Duration(seconds: durSec) : null,
    ));
    final v = _svc.player?.value;
    final playing = v?.isPlaying ?? false;
    playbackState.add(PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.stop,
        MediaControl.skipToNext,
      ],
      systemActions: const {MediaAction.seek},
      androidCompactActionIndices: const [0, 1, 3],
      processingState: _svc.loading
          ? AudioProcessingState.loading
          : AudioProcessingState.ready,
      playing: playing,
      updatePosition: v?.position ?? Duration.zero,
      bufferedPosition:
          (v != null && v.buffered.isNotEmpty) ? v.buffered.last.end : Duration.zero,
      speed: v?.playbackSpeed ?? 1.0,
      queueIndex: _svc.index,
    ));
  }

  @override
  Future<void> play() async {
    if (!_svc.isPlaying) await _svc.toggle();
  }

  @override
  Future<void> pause() => _svc.pause();

  @override
  Future<void> stop() async {
    await _svc.stop();
    await super.stop();
  }

  @override
  Future<void> skipToNext() => _svc.next();

  @override
  Future<void> skipToPrevious() => _svc.prev();

  @override
  Future<void> seek(Duration position) => _svc.seek(position);
}
