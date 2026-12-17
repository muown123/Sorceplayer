import 'dart:async';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../models/models.dart';
import '../services/store.dart';

/// 播放页：m3u8 / mp4 直链播放（AVPlayer / ExoPlayer / Windows 插件）。
/// record=true 时记观看历史并断点续播；直播传 record=false，不记历史。
class PlayerPage extends StatefulWidget {
  final String title;
  final String episode;
  final String url;
  final String pic;
  final Map<String, String> headers;
  final bool record;
  const PlayerPage({
    super.key,
    required this.title,
    this.episode = '',
    required this.url,
    this.pic = '',
    this.headers = const {},
    this.record = true,
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  VideoPlayerController? _video;
  ChewieController? _chewie;
  String? _error;
  Timer? _saveTimer;
  int _lastSavedSec = -1;

  /// 倍速档位（含 Fujii 要的 3/6/8 倍；iOS AVPlayer 高倍速可能被系统限速，
  /// 代码层照常设置，实际速度以系统为准）。
  static const List<double> _speeds = [0.5, 1.0, 1.25, 1.5, 2.0, 3.0, 6.0, 8.0];
  double _speed = 1.0;

  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toInt()}x' : '${s}x';

  Future<void> _setSpeed(double s) async {
    final video = _video;
    if (video == null) return;
    await video.setPlaybackSpeed(s);
    if (mounted) setState(() => _speed = s);
  }

  /// Chewie 菜单里改的倍速也同步到顶栏显示。
  void _onVideoChanged() {
    final s = _video?.value.playbackSpeed;
    if (s != null && s != _speed && mounted) setState(() => _speed = s);
  }

  String get _displayTitle => widget.episode.isEmpty
      ? widget.title
      : '${widget.title} ${widget.episode}';

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final controller = VideoPlayerController.networkUrl(
        Uri.parse(widget.url),
        httpHeaders: widget.headers,
      );
      await controller.initialize();

      // 断点续播：上次位置在 10 秒后、且离结尾还有 15 秒以上才跳。
      var resumedAt = 0;
      if (widget.record) {
        final saved = await Store.historyFor(widget.url);
        final duration = controller.value.duration.inSeconds;
        if (saved != null &&
            saved.positionSec > 10 &&
            (duration == 0 || saved.positionSec < duration - 15)) {
          resumedAt = saved.positionSec;
          await controller.seekTo(Duration(seconds: resumedAt));
        }
      }
      controller.addListener(_onVideoChanged);
      if (!mounted) return;
      setState(() {
        _video = controller;
        _chewie = ChewieController(
          videoPlayerController: controller,
          autoPlay: true,
          allowFullScreen: true,
          allowMuting: true,
          // Chewie 自带倍速菜单用同一组档位（含 3/6/8 倍）。
          playbackSpeeds: _speeds,
        );
      });
      if (widget.record) {
        // 每 5 秒存一次进度，退出时再存一次；强杀最多丢 5 秒。
        _saveTimer =
            Timer.periodic(const Duration(seconds: 5), (_) => _save());
        _save();
        if (resumedAt > 0 && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('已从 ${_fmt(resumedAt)} 继续播放')),
          );
        }
      }
    } catch (e) {
      if (mounted) setState(() => _error = '播放失败：$e');
    }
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
    if (!widget.record || video == null || !video.value.isInitialized) return;
    final pos = video.value.position.inSeconds;
    if (pos < 3 || pos == _lastSavedSec) return;
    _lastSavedSec = pos;
    await Store.upsertHistory(WatchHistory(
      title: widget.title,
      episode: widget.episode,
      url: widget.url,
      pic: widget.pic,
      positionSec: pos,
      durationSec: video.value.duration.inSeconds,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _video?.removeListener(_onVideoChanged);
    _save();
    _chewie?.dispose();
    _video?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_displayTitle),
        actions: [
          // 顶栏倍速按钮：显示当前档位，点开选档，当前档高亮打勾。
          PopupMenuButton<double>(
            tooltip: '倍速',
            enabled: _video != null,
            onSelected: _setSpeed,
            itemBuilder: (context) => [
              for (final s in _speeds)
                PopupMenuItem<double>(
                  value: s,
                  child: Row(
                    children: [
                      Icon(
                        s == _speed ? Icons.check : null,
                        size: 18,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _speedLabel(s),
                        style: s == _speed
                            ? TextStyle(
                                fontWeight: FontWeight.bold,
                                color:
                                    Theme.of(context).colorScheme.primary,
                              )
                            : null,
                      ),
                    ],
                  ),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                child: Text(
                  _speedLabel(_speed),
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ),
          ),
        ],
      ),
      body: Center(
        child: _error != null
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Text(_error!, textAlign: TextAlign.center),
              )
            : _chewie == null
                ? const CircularProgressIndicator()
                : AspectRatio(
                    aspectRatio: _video!.value.aspectRatio == 0
                        ? 16 / 9
                        : _video!.value.aspectRatio,
                    child: Chewie(controller: _chewie!),
                  ),
      ),
    );
  }
}
