import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:path_provider/path_provider.dart';

/// 视频帧封面兜底：有些源库的 vod_pic 是假地址（瑟瑟.db 实测
/// 76714 条里约 95% 是 aliyun.cctv05.com/i/a<随机数字>.jpg，
/// 全部 404），封面图下载必失败。这类条目改从播放直链截一帧
/// 当封面：libmpv 静音打开、跳到约 6 秒、截帧落盘
/// cover_cache/，30 天复用。
///
/// 2026-12-21 二轮（build 52 真机封面仍全不显示）：
/// - 旧截帧走 player.screenshot()：它截的是 vo 渲染帧，而
///   列表里 VideoController 从未挂到 Video 组件上、纹理从未
///   被 Flutter 拉取渲染，vo 帧不存在，screenshot 恒空/挂起。
///   改走 mpv 命令 screenshot-to-file <file> video：截解码后
///   的视频帧（滤镜链输出），不依赖 vo 是否渲染。旧路保留
///   作第二尝试。
/// - 所有 setProperty 加超时：media_kit 的 setProperty/
///   screenshot 都等 VideoController 初始化，未挂组件时若
///   初始化不完成会无限挂起，3 个并发槽被占死、全站封面
///   永远排队。单候选全程硬上限约 15 秒。
/// - 队列可取消：格子滚动回收/离页后排队请求作废，不再
///   堵住当前可见项（旧实现 60 格全排队、每格最长约
///   1 分钟，可见封面要等几分钟）。
/// - seek 15 秒改 6 秒、等待收紧：首屏出图优先，避片头
///   黑屏靠截帧失败/过小重试，不再为理想帧空等。
/// - 失败原因留档 lastError，封面占位右下角 ⓘ 可看，
///   下一轮不用盲修。
///
/// 并发封顶 3 路；同一地址只截一次（inflight 合并，任一
/// 等待者还在屏上就不取消）；真失败负缓存 5 分钟，排队
/// 取消不记负缓存。
class VideoCover {
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) '
      'Version/17.0 Mobile/15E148 Safari/604.1';

  static final _inflight = <String, _Job>{};
  static final _failedUntil = <String, DateTime>{};
  static final _lastError = <String, String>{};
  static int _active = 0;
  static final _waiters = <_Waiter>[];

  /// 最近一次截帧失败原因（诊断显示用）；成功/未试过为空。
  static String lastErrorOf(String rawUrl) =>
      _lastError[rawUrl.trim()] ?? '';

  static Future<bool> _acquire(bool Function() cancelled) async {
    if (_active < 3) {
      _active++;
      return true;
    }
    final w = _Waiter(cancelled);
    _waiters.add(w);
    return w.completer.future;
  }

  static void _release() {
    while (_waiters.isNotEmpty) {
      final w = _waiters.removeAt(0);
      if (w.cancelled()) {
        // 已离屏：不占槽，直接唤醒让它退出，继续找下一个。
        w.completer.complete(false);
        continue;
      }
      // 槽位直接转交，_active 不变。
      w.completer.complete(true);
      return;
    }
    if (_active > 0) _active--;
  }

  /// 手动重试：清掉负缓存与失败记录，立即重新截帧。
  static void clearFailure(String rawUrl) {
    _failedUntil.remove(rawUrl.trim());
    _lastError.remove(rawUrl.trim());
  }

  /// 已知假封面图（瑟瑟.db vod_pic 实测约 95% 为
  /// aliyun.cctv05.com/i/a<数字>.jpg 且 404）：这类图不下载，
  /// 直接截帧，省一轮 404 等待与网络队列。
  static bool isKnownFakePic(String url) {
    final u = url.trim();
    // via.placeholder.com 是占位图服务（瑟瑟.db 余下约 1320
    // 条）：下载能成功但只是灰框，必须同样跳过直接截帧，
    // 否则这批永远显示灰框、不走兜底。
    if (RegExp(r'^https?://via\.placeholder\.com/', caseSensitive: false)
        .hasMatch(u)) {
      return true;
    }
    return RegExp(r'^https?://aliyun\.cctv05\.com/i/a\d+\.jpg(\?|$)',
            caseSensitive: false)
        .hasMatch(u);
  }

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
  /// [isCancelled] 返回 true 表示调用方已离屏：排队中的
  /// 请求直接作废让位给可见项；已在截的不中断（结果落盘
  /// 缓存，回来即有图）。
  static Future<File?> thumb(String rawUrl,
      {bool Function()? isCancelled}) {
    final url = rawUrl.trim();
    if (!isDirectMedia(url)) {
      _lastError[url] = '播放地址不是媒体直链，未截帧';
      return Future<File?>.value(null);
    }
    final failUntil = _failedUntil[url];
    if (failUntil != null && DateTime.now().isBefore(failUntil)) {
      return Future<File?>.value(null);
    }
    final running = _inflight[url];
    if (running != null) {
      if (isCancelled != null) running.listeners.add(isCancelled);
      return running.future;
    }
    final job = _Job(isCancelled);
    _inflight[url] = job;
    job.future = _run(url, job);
    return job.future;
  }

  static Future<File?> _run(String url, _Job job) async {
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
        _lastError.remove(url);
        return file;
      }
      final acquired = await _acquire(job.allCancelled);
      if (!acquired) {
        // 排队时已离屏：不记负缓存，下次进屏重新排。
        _lastError[url] = '排队时已离屏，取消截帧';
        return null;
      }
      try {
        // cdn2020 死主机镜像（同 sqlite_spider.play 实测：
        // t26 等主机已死、t33 镜像同路径 200）：先截 t33
        // 镜像，失败再试原地址。
        final candidates = <String>[];
        final uri = Uri.tryParse(url);
        if (uri != null &&
            RegExp(r'^t\d+\.cdn2020\.com$').hasMatch(uri.host) &&
            uri.host != 't33.cdn2020.com') {
          candidates.add(uri.replace(host: 't33.cdn2020.com').toString());
        }
        candidates.add(url);
        final errors = <String>[];
        for (final cand in candidates) {
          final (bytes, err) = await _grab(cand, cacheDir);
          if (bytes != null && bytes.length > 1024) {
            await cacheDir.create(recursive: true);
            await file.writeAsBytes(bytes, flush: false);
            _failedUntil.remove(url);
            _lastError.remove(url);
            return file;
          }
          errors.add('${Uri.tryParse(cand)?.host ?? cand}：$err');
        }
        _lastError[url] = errors.join('；');
      } finally {
        _release();
      }
      _failedUntil[url] =
          DateTime.now().add(const Duration(minutes: 5));
      return null;
    } catch (e) {
      _lastError[url] = '截帧异常：$e';
      _failedUntil[url] =
          DateTime.now().add(const Duration(minutes: 5));
      return null;
    } finally {
      _inflight.remove(url);
    }
  }

  /// 静音打开直链、跳约 6 秒、截一帧。返回 (图片字节, 失败
  /// 原因)；全程每步带超时，单候选约 15 秒封顶不堵队列。
  static Future<(List<int>?, String)> _grab(
      String url, Directory cacheDir) async {
    mk.Player? player;
    final subs = <StreamSubscription<dynamic>>[];
    var stage = '初始化';
    try {
      player = mk.Player(
        configuration: const mk.PlayerConfiguration(
          title: 'SorceCover',
          bufferSize: 16 * 1024 * 1024,
        ),
      );
      final p = player;
      // 挂 VideoController 建视频输出（不挂时 mpv vo=null）。
      // 注意：它从不进组件树、纹理不渲染，所以截帧不能靠
      // vo 帧（player.screenshot），主路走 screenshot-to-file
      // 的 video 标志截解码帧，见类注释。
      // ignore: unused_local_variable
      final video = mkv.VideoController(p);
      final platform = p.platform;
      if (platform is mk.NativePlayer) {
        stage = '设置 mpv 属性';
        // 软解：硬解帧在 GPU 里，截帧拿不到像素/黑图。
        // 每项 3 秒超时：setProperty 等 VideoController
        // 初始化，未挂组件时若不完成不能无限挂起占槽。
        Future<void> set(String k, String v) async {
          try {
            await platform
                .setProperty(k, v)
                .timeout(const Duration(seconds: 3));
          } catch (_) {}
        }

        await set('hwdec', 'no');
        await set('cache', 'yes');
        await set('aid', 'no');
        // 缩到 480 宽再截：解码与落盘都轻，网格封面够用。
        await set('vf', 'scale=480:-2');
        await set('demuxer-max-bytes', '16777216');
        await set('screenshot-format', 'jpg');
        await set('screenshot-jpeg-quality', '82');
      }
      stage = '打开直链';
      try {
        await p.setVolume(0).timeout(const Duration(seconds: 3));
      } catch (_) {}
      final ready = Completer<void>();
      String? streamError;
      subs.add(p.stream.duration.listen((d) {
        if (d > Duration.zero && !ready.isCompleted) ready.complete();
      }));
      subs.add(p.stream.width.listen((w) {
        if ((w ?? 0) > 0 && !ready.isCompleted) ready.complete();
      }));
      subs.add(p.stream.error.listen((e) {
        if (e.isNotEmpty) {
          streamError = e;
          if (!ready.isCompleted) ready.complete();
        }
      }));
      await p
          .open(
            mk.Media(url, httpHeaders: const {'User-Agent': _ua}),
            play: true,
          )
          .timeout(const Duration(seconds: 8));
      stage = '等首帧/时长';
      await ready.future.timeout(const Duration(seconds: 8),
          onTimeout: () {});
      if (streamError != null && p.state.duration <= Duration.zero) {
        return (null, '播放器报错：$streamError');
      }
      final duration = p.state.duration;
      var target = const Duration(seconds: 6);
      if (duration > Duration.zero && duration <= const Duration(seconds: 40)) {
        target = Duration(
            milliseconds: (duration.inMilliseconds * 0.25).round());
      }
      if (target > Duration.zero) {
        stage = '跳到截帧位置';
        try {
          await p.seek(target).timeout(const Duration(seconds: 4));
        } catch (_) {}
        // 等位置接近目标/缓冲结束，最长 4 秒；等不到也试截
        // 当前帧，不空等。
        final deadline = DateTime.now().add(const Duration(seconds: 4));
        while (DateTime.now().isBefore(deadline)) {
          if (!p.state.buffering &&
              p.state.position >= target - const Duration(seconds: 2)) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      stage = '截帧';
      // 不暂停：暂停后解码可能停出帧，播放中直接截。
      for (var i = 0; i < 2; i++) {
        // 主路：screenshot-to-file video 标志截解码帧，
        // 不依赖 vo 渲染（列表纹理从未渲染，见类注释）。
        if (platform is mk.NativePlayer) {
          try {
            await cacheDir.create(recursive: true);
            final shotFile = File(
                '${cacheDir.path}/.grab_${DateTime.now().microsecondsSinceEpoch}.jpg');
            await platform
                .command(
                    ['screenshot-to-file', shotFile.path, 'video'])
                .timeout(const Duration(seconds: 4));
            // 命令返回与文件落盘可能差一拍，短等确认。
            for (var t = 0; t < 5; t++) {
              final st = await shotFile.stat();
              if (st.type == FileSystemEntityType.file &&
                  st.size > 1024) {
                final bytes = await shotFile.readAsBytes();
                unawaited(shotFile.delete().catchError((_) => shotFile));
                if (_isJpegOrPng(bytes)) return (bytes, '');
                break;
              }
              await Future<void>.delayed(
                  const Duration(milliseconds: 150));
            }
            unawaited(shotFile.delete().catchError((_) => shotFile));
          } catch (_) {}
        }
        // 副路：player.screenshot()（vo 帧；纹理未渲染时
        // 多半为空，留作个别平台/已渲染场景的兜底）。
        try {
          final shot = await p
              .screenshot(format: 'image/jpeg')
              .timeout(const Duration(seconds: 3));
          if (shot != null && shot.length > 1024 && _isJpegOrPng(shot)) {
            return (shot, '');
          }
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      return (
        null,
        '已打开（时长 ${duration.inSeconds}s）但截不到帧'
            '${streamError != null ? '，播放器报错：$streamError' : ''}'
      );
    } catch (e) {
      return (null, '$stage 失败：$e');
    } finally {
      for (final s in subs) {
        unawaited(s.cancel());
      }
      if (player != null) unawaited(player.dispose());
    }
  }

  static bool _isJpegOrPng(List<int> b) =>
      b.length > 2 &&
      ((b[0] == 0xFF && b[1] == 0xD8) || (b[0] == 0x89 && b[1] == 0x50));
}

class _Waiter {
  _Waiter(this.cancelled);
  final bool Function() cancelled;
  final completer = Completer<bool>();
}

class _Job {
  _Job(bool Function()? first) {
    if (first != null) listeners.add(first);
  }
  final listeners = <bool Function()>[];
  late Future<File?> future;

  /// 全部等待者都离屏才算取消；没人传回调时不取消。
  bool allCancelled() =>
      listeners.isNotEmpty && listeners.every((f) => f());
}
