import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

/// 播放页：m3u8 / mp4 直链播放（AVPlayer / ExoPlayer / Windows 插件）。
class PlayerPage extends StatefulWidget {
  final String title;
  final String url;
  final Map<String, String> headers;
  const PlayerPage({
    super.key,
    required this.title,
    required this.url,
    this.headers = const {},
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  VideoPlayerController? _video;
  ChewieController? _chewie;
  String? _error;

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
      if (!mounted) return;
      setState(() {
        _video = controller;
        _chewie = ChewieController(
          videoPlayerController: controller,
          autoPlay: true,
          allowFullScreen: true,
          allowMuting: true,
        );
      });
    } catch (e) {
      if (mounted) setState(() => _error = '播放失败：$e');
    }
  }

  @override
  void dispose() {
    _chewie?.dispose();
    _video?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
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
