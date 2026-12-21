import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:path_provider/path_provider.dart';

/// 视频帧封面兜底：有些源库的 vod_pic 是假地址（瑟瑟.db 实测
/// 76714 条里约 95% 是 aliyun.cctv05.com/i/a<随机数字>.jpg，
/// 抽测 1~6 位数字与 8 位以上全部 404，只有 a100xxxx 约
/// 1819 条真图），封面图下载必失败。这类条目改从播放直链
/// 截一帧当封面：libmpv 静音打开、跳到约 15 秒、screenshot
/// 落盘 cover_cache/，30 天复用。
///
/// 并发封顶 3 路：网格几十格同时截帧会把网络与解码打满，
/// 其余排队；同一地址只截一次（inflight 合并）；失败负
/// 缓存 10 分钟，滚动回收不再反复试死链。
class VideoCover {
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) '
      'Version/17.0 Mobile/15E148 Safari/604.1';

  static final _inflight = <String, Future<File?>>{};
  static final _failedUntil = <String, DateTime>{};
  static int _active = 0;
  static final _waiters = <Completer<void>>[];

  static Future<void> _acquire() async {
    if (_active < 3) {
      _active++;
      return;
    }
    final c = Completer<void>();
    _waiters.add(c);
    await c.future;
  }

  static void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
    } else if (_active > 0) {
      _active--;
    }
  }

  /// 已知假封面图（瑟瑟.db vod_pic 实测约 95% 为
  /// aliyun.cctv05.com/i/a<数字>.jpg 且 404）：这类图不下载，
  /// 直接截帧，省一轮 404 等待与网络队列。
  static bool isKnownFakePic(String url) =>
      RegExp(r'^https?://aliyun\.cctv05\.com/i/a\d+\.jpg(\?|$)',
              caseSensitive: false)
          .hasMatch(url.trim());

  /// 只认单条直链（m3u8/mp4 等媒体后缀）；集名$url 格式、
  /// 解析页、磁力不截（截了也只是等超时）。
  static bool isDirectMedia(String url) {
    final u = url.trim();
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      return false;
    }
    if (u.contains(r'$') || u.contains('#')) return false;
    return RegExp(r'\.(m3u8|mp4|mkv|mov|webm|flv|ts|m4v)(\?|$)',
            caseSensitive: false)
        .hasMatch(u);
  }

  /// 截帧封面文件；失败返回 null（调用方保留占位图）。
  static Future<File?> thumb(String rawUrl) {
    final url = rawUrl.trim();
    if (!isDirectMedia(url)) return Future<File?>.value(null);
    final failUntil = _failedUntil[url];
    if (failUntil != null && DateTime.now().isBefore(failUntil)) {
      return Future<File?>.value(null);
    }
    final running = _inflight[url];
    if (running != null) return running;
    final fut = _run(url);
    _inflight[url] = fut;
    return fut;
  }

  static Future<File?> _run(String url) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final cacheDir = Directory('${dir.path}/cover_cache');
      final key = sha256.convert(utf8.encode('vthumb:$url')).toString();
      final file = File('${cacheDir.path}/$key.img');
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          DateTime.now().difference(stat.modified) <
              const Duration(days: 30)) {
        return file;
      }
      await _acquire();
      try {
        // cdn2020 死主机镜像（同 sqlite_spider.play 实测）：
        // 先截 t33 镜像，失败再试原地址。
        final candidates = <String>[];
        final uri = Uri.tryParse(url);
        if (uri != null &&
            RegExp(r'^t\d+\.cdn2020\.com$').hasMatch(uri.host) &&
            uri.host != 't33.cdn2020.com') {
          candidates.add(uri.replace(host: 't33.cdn2020.com').toString());
        }
        candidates.add(url);
        for (final cand in candidates) {
          final bytes = await _grab(cand);
          if (bytes != null && bytes.length > 1024) {
            await cacheDir.create(recursive: true);
            await file.writeAsBytes(bytes, flush: false);
            _failedUntil.remove(url);
            return file;
          }
        }
      } finally {
        _release();
      }
      _failedUntil[url] =
          DateTime.now().add(const Duration(minutes: 5));
      return null;
    } catch (_) {
      _failedUntil[url] =
          DateTime.now().add(const Duration(minutes: 5));
      return null;
    } finally {
      _inflight.remove(url);
    }
  }

  /// 静音打开直链、跳约 15 秒（避片头黑屏/广告帧）、截一帧。
  /// 全程 25 秒封顶，超时放弃不堵队列。
  static Future<List<int>?> _grab(String url) async {
    mk.Player? player;
    final subs = <StreamSubscription<dynamic>>[];
    try {
      player = mk.Player(
        configuration: const mk.PlayerConfiguration(
          title: 'SorceCover',
          bufferSize: 16 * 1024 * 1024,
        ),
      );
      final p = player;
      // 必须挂 VideoController 建视频输出：只建 Player 时 mpv
      // vo=null，screenshot 无帧可截、恒返回 null——这正是
      // 真机封面一直不显示的根因（播放页截图走 RepaintBoundary，
      // mpv screenshot 从未被真机验证过）。
      // ignore: unused_local_variable
      final video = mkv.VideoController(p);
      final platform = p.platform;
      if (platform is mk.NativePlayer) {
        // 软解：硬解（VideoToolbox 非 copy）帧在 GPU 里，
        // screenshot 拿不到像素/黑图；截一帧软解足够。
        await platform.setProperty('hwdec', 'no');
        await platform.setProperty('cache', 'yes');
        await platform.setProperty('aid', 'no');
        // 缩到 480 宽再截：解码与落盘都轻，网格封面够用。
        await platform.setProperty('vf', 'scale=480:-2');
        await platform.setProperty('demuxer-max-bytes', '16777216');
      }
      await p.setVolume(0);
      final ready = Completer<void>();
      subs.add(p.stream.duration.listen((d) {
        if (d > Duration.zero && !ready.isCompleted) ready.complete();
      }));
      subs.add(p.stream.error.listen((e) {
        if (e.isNotEmpty && !ready.isCompleted) {
          ready.completeError(Exception(e));
        }
      }));
      await p
          .open(
            mk.Media(url, httpHeaders: const {'User-Agent': _ua}),
            play: true,
          )
          .timeout(const Duration(seconds: 12));
      await ready.future.timeout(const Duration(seconds: 12));
      final duration = p.state.duration;
      var target = const Duration(seconds: 15);
      if (duration > Duration.zero && duration <= const Duration(seconds: 60)) {
        target = Duration(
            milliseconds: (duration.inMilliseconds * 0.25).round());
      }
      if (target > Duration.zero) {
        await p.seek(target).timeout(const Duration(seconds: 8));
      }
      // 等缓冲结束且位置接近目标再截；最长等 8 秒，
      // 截不到理想帧也先试截当前帧，不空等。
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (DateTime.now().isBefore(deadline)) {
        if (!p.state.buffering &&
            p.state.position >= target - const Duration(seconds: 3)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      // 不暂停：暂停后 vo 可能不再出帧，播放中直接截。
      for (var i = 0; i < 3; i++) {
        final shot = await p
            .screenshot(format: 'image/jpeg')
            .timeout(const Duration(seconds: 5));
        if (shot != null &&
            shot.length > 1024 &&
            ((shot[0] == 0xFF && shot[1] == 0xD8) ||
                (shot[0] == 0x89 && shot[1] == 0x50))) {
          return shot;
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      for (final s in subs) {
        unawaited(s.cancel());
      }
      if (player != null) unawaited(player.dispose());
    }
  }
}
