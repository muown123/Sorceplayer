import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;
import 'package:path_provider/path_provider.dart';

/// 视频帧封面兜底：有些源库的 vod_pic 是假地址（瑟瑟.db 实测
/// 76714 条里约 95% 是 aliyun.cctv05.com/i/a<随机数字>.jpg，
/// 全部 404），封面图下载必失败。这类条目改从播放直链截一帧
/// 当封面：libmpv 静音打开、截帧落盘、30 天复用。
///
/// 2026-12-22 三轮（build 54 真机：绝大多数仍不出、慢、
/// 黑帧被当封面缓存）。本地样本实测（ffmpeg 同链路截帧）：
/// 6 秒处帧亮度均值 11–24（黑场带片头字幕）或 248（白场），
/// 45 秒处全部正常（105–168）。旧实现固定截 6 秒且只验
/// 字节数 >1024，黑帧直接缓存 30 天——这是主因。改动：
/// - 首截点改约 45 秒 / 时长 18%（避片头），截到黑场/白场/
///   纯色帧判废，同一播放器会话内跳下一时间点（38%/60%/
///   82%）重试，最多 3 个时间点，不重新打开直链。
/// - 亮度判定：帧缩到 48×48 算亮度均值/标准差/暗像素占比。
///   均值 <32 判黑场（片头字幕让标准差很高，不能只看方差）、
///   均值 >235 且标准差 <35 判白场、标准差 <4 判纯色。
/// - 旧缓存黑帧失效：新缓存目录 video_cover_cache（旧
///   cover_cache 与图片封面共用、1500 张上限会互删）；命中
///   旧缓存先验亮度，好图迁移复用，黑图删掉重截。
/// - 速度：并发 3→4、截帧宽 480→360、mpv 属性并行设置、
///   软解跳环路滤波/快速模式、demuxer 缓存收小、暂停打开
///   只解目标帧不预缓冲整段；cdn2020 死主机只截 t33 镜像，
///   不再失败后重试原死主机白等一轮；单候选全程 14 秒封顶，
///   失败快速放弃不堵队列。
/// - 队列可见优先：等待者带「当前是否在屏」回调，放行时
///   先挑在屏的（FIFO），预建的离屏格子（cacheExtent）
///   排后面；滚动后新进屏的格子自动插队到离屏队列前面。
/// - 状态可视：queued/grabbing/failed 经 [revision] 通知
///   占位格显示「排队中/截帧中」，失败留 ⓘ 诊断+重试。
///
/// 同一地址只截一次（inflight 合并）；网络失败负缓存
/// 5 分钟、全黑场负缓存 30 分钟（避免反复堵队列），
/// 排队取消不记负缓存。缓存上限 3000 张，超限删最旧。
enum ThumbStatus { queued, grabbing, failed }

class VideoCover {
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) '
      'Version/17.0 Mobile/15E148 Safari/604.1';

  static const _concurrency = 4;
  static const _maxCacheFiles = 3000;

  static final _inflight = <String, _Job>{};
  static final _failedUntil = <String, DateTime>{};
  static final _lastError = <String, String>{};
  static final _status = <String, ThumbStatus>{};
  static int _active = 0;
  static int _writesSincePrune = 0;
  static final _waiters = <_Waiter>[];

  /// 状态变化通知（占位格刷新「排队中/截帧中」用）。
  static final revision = ValueNotifier<int>(0);

  static ThumbStatus? statusOf(String rawUrl) => _status[rawUrl.trim()];

  static void _setStatus(String url, ThumbStatus? s) {
    if (s == null) {
      _status.remove(url);
    } else {
      _status[url] = s;
    }
    revision.value++;
  }

  /// 最近一次截帧失败原因（诊断显示用）；成功/未试过为空。
  static String lastErrorOf(String rawUrl) =>
      _lastError[rawUrl.trim()] ?? '';

  static Future<bool> _acquire(_Job job) async {
    if (_active < _concurrency) {
      _active++;
      return true;
    }
    final w = _Waiter(job);
    _waiters.add(w);
    return w.completer.future;
  }

  static void _release() {
    // 清掉已离屏的等待者（唤醒退出，不占槽）。
    for (final w in List.of(_waiters)) {
      if (w.job.allCancelled()) {
        _waiters.remove(w);
        w.completer.complete(false);
      }
    }
    if (_waiters.isEmpty) {
      if (_active > 0) _active--;
      return;
    }
    // 可见优先：在屏等待者里取最早的；全离屏取最早的
    // （预取下一屏，截完落盘回来即有图）。
    var idx = _waiters.indexWhere((w) => w.job.anyOnScreen());
    if (idx < 0) idx = 0;
    _waiters.removeAt(idx).completer.complete(true);
    // 槽位直接转交，_active 不变。
  }

  /// 手动重试：清掉负缓存与失败记录，立即重新截帧。
  static void clearFailure(String rawUrl) {
    _failedUntil.remove(rawUrl.trim());
    _lastError.remove(rawUrl.trim());
    _setStatus(rawUrl.trim(), null);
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
  /// [isCancelled] 返回 true 表示调用方已离屏销毁：排队中的
  /// 请求直接作废让位；[isOnScreen] 表示当前在视口内，排队
  /// 放行时优先（预建的离屏格子排后面）。已在截的不中断
  /// （结果落盘缓存，回来即有图）。
  static Future<File?> thumb(String rawUrl,
      {bool Function()? isCancelled, bool Function()? isOnScreen}) {
    final url = rawUrl.trim();
    if (!isDirectMedia(url)) {
      _lastError[url] = '播放地址不是媒体直链，未截帧';
      _setStatus(url, ThumbStatus.failed);
      return Future<File?>.value(null);
    }
    final failUntil = _failedUntil[url];
    if (failUntil != null && DateTime.now().isBefore(failUntil)) {
      _setStatus(url, ThumbStatus.failed);
      return Future<File?>.value(null);
    }
    final running = _inflight[url];
    if (running != null) {
      running.addListener(isCancelled, isOnScreen);
      return running.future;
    }
    final job = _Job(isCancelled, isOnScreen);
    _inflight[url] = job;
    _setStatus(url, ThumbStatus.queued);
    job.future = _run(url, job);
    return job.future;
  }

  static Future<File?> _run(String url, _Job job) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final cacheDir = Directory('${dir.path}/video_cover_cache');
      final key = sha256.convert(utf8.encode('vthumb:$url')).toString();
      final file = File('${cacheDir.path}/$key.img');
      // 新缓存命中直接用（写入前已验亮度）。
      if (await _freshFile(file)) {
        _lastError.remove(url);
        _setStatus(url, null);
        return file;
      }
      // 旧缓存（cover_cache 与图片封面共用）：验亮度，好图
      // 迁移到新目录复用，黑帧删掉重截（build 54 及以前
      // 缓存的黑封面靠这步失效）。
      final legacy = File('${dir.path}/cover_cache/$key.img');
      if (await _freshFile(legacy)) {
        final bytes = await legacy.readAsBytes();
        if (await _frameScore(bytes) != null) {
          await cacheDir.create(recursive: true);
          await file.writeAsBytes(bytes, flush: false);
          unawaited(legacy.delete().catchError((_) => legacy));
          _lastError.remove(url);
          _setStatus(url, null);
          return file;
        }
        unawaited(legacy.delete().catchError((_) => legacy));
      }
      final acquired = await _acquire(job);
      if (!acquired) {
        // 排队时已离屏销毁：不记负缓存，下次进屏重新排。
        _lastError[url] = '排队时已离屏，取消截帧';
        _setStatus(url, null);
        return null;
      }
      _setStatus(url, ThumbStatus.grabbing);
      try {
        // cdn2020 死主机镜像（实测 t26/t27/t30 等主机已死、
        // t33 镜像同路径 200，瑟瑟.db 约 88% 是这类）：只截
        // t33 镜像。旧实现失败后还重试原死主机，等于每张
        // 白等一轮完整超时，是慢的主因之一。
        final candidates = <String>[];
        final uri = Uri.tryParse(url);
        if (uri != null &&
            RegExp(r'^t\d+\.cdn2020\.com$').hasMatch(uri.host) &&
            uri.host != 't33.cdn2020.com') {
          candidates.add(uri.replace(host: 't33.cdn2020.com').toString());
          // build57 深查：只截镜像时镜像在用户网络被拦=全灭，
          // 镜像失败后回退原主机（播放 play() 本就是这个顺序）。
          candidates.add(url);
        } else {
          candidates.add(url);
        }
        final errors = <String>[];
        var allBlack = false;
        for (final cand in candidates) {
          final (bytes, err, black) = await _grab(cand, cacheDir);
          if (bytes != null) {
            await cacheDir.create(recursive: true);
            await file.writeAsBytes(bytes, flush: false);
            _failedUntil.remove(url);
            _lastError.remove(url);
            _setStatus(url, null);
            if (++_writesSincePrune >= 50) {
              _writesSincePrune = 0;
              unawaited(_prune(cacheDir));
            }
            return file;
          }
          allBlack = allBlack || black;
          errors.add('${Uri.tryParse(cand)?.host ?? cand}：$err');
        }
        _lastError[url] = errors.join('；');
        // 全时间点黑场：30 分钟内不再堵队列重试（手动重试
        // 可清）；网络类失败 5 分钟。
        _failedUntil[url] = DateTime.now()
            .add(Duration(minutes: allBlack ? 30 : 5));
        _setStatus(url, ThumbStatus.failed);
      } finally {
        _release();
      }
      return null;
    } catch (e) {
      _lastError[url] = '截帧异常：$e';
      _failedUntil[url] =
          DateTime.now().add(const Duration(minutes: 5));
      _setStatus(url, ThumbStatus.failed);
      return null;
    } finally {
      _inflight.remove(url);
    }
  }

  static Future<bool> _freshFile(File f) async {
    try {
      final stat = await f.stat();
      return stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          DateTime.now().difference(stat.modified) <
              const Duration(days: 30);
    } catch (_) {
      return false;
    }
  }

  static Future<void> _prune(Directory dir) async {
    try {
      final files =
          await dir.list().where((e) => e is File).cast<File>().toList();
      if (files.length <= _maxCacheFiles) return;
      final stats = <(File, DateTime)>[];
      for (final f in files) {
        stats.add((f, (await f.stat()).modified));
      }
      stats.sort((a, b) => a.$2.compareTo(b.$2));
      for (final (f, _) in stats.take(stats.length - _maxCacheFiles)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 帧可用性评分：可用返回分数（越高越好），黑场/白场/纯色/
  /// 解码失败返回 null。缩到 48×48 算亮度，成本可忽略。
  /// 阈值来自本地样本实测：片头黑帧均值 11–24、白帧 248，
  /// 正常帧 87–168。
  static Future<double?> _frameScore(List<int> bytes) async {
    if (!_isJpegOrPng(bytes) || bytes.length <= 1024) return null;
    try {
      final codec = await ui.instantiateImageCodec(
          Uint8List.fromList(bytes),
          targetWidth: 48,
          targetHeight: 48);
      final frame = await codec.getNextFrame();
      final data =
          await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      frame.image.dispose();
      codec.dispose();
      if (data == null) return null;
      final px = data.buffer.asUint8List();
      var sum = 0.0;
      var dark = 0;
      final n = px.length ~/ 4;
      if (n == 0) return null;
      final lumas = Float64List(n);
      for (var i = 0; i < n; i++) {
        final l = 0.299 * px[i * 4] +
            0.587 * px[i * 4 + 1] +
            0.114 * px[i * 4 + 2];
        lumas[i] = l;
        sum += l;
        if (l < 16) dark++;
      }
      final mean = sum / n;
      var varSum = 0.0;
      for (final l in lumas) {
        varSum += (l - mean) * (l - mean);
      }
      final std = math.sqrt(varSum / n);
      final darkRatio = dark / n;
      if (mean < 32 || darkRatio > 0.92) return null; // 黑场
      if (mean > 235 && std < 35) return null; // 白场/片头白底
      if (std < 4) return null; // 纯色帧
      return mean + std;
    } catch (_) {
      return null;
    }
  }

  /// 截帧时间点梯度：首截避片头（约 45 秒或时长 18%），
  /// 黑场往后跳。短视频按比例，长视频首截封顶 3 分钟
  /// （HLS seek 只下目标段，不必跳太深）。
  static List<Duration> _targets(Duration duration) {
    if (duration <= Duration.zero) {
      return const [
        Duration(seconds: 45),
        Duration(seconds: 120),
        Duration(seconds: 300),
      ];
    }
    final total = duration.inSeconds;
    Duration at(double frac, int minSec, int maxSec) {
      var s = (total * frac).round();
      if (s < minSec) s = minSec;
      if (s > maxSec) s = maxSec;
      if (s >= total) s = total > 2 ? total - 2 : total;
      return Duration(seconds: s);
    }

    final list = <Duration>[
      at(0.18, 20, 180),
      at(0.38, 40, 600),
      at(0.60, 60, 1200),
    ];
    // 去重（短视频三点可能重合）。
    final seen = <int>{};
    return list.where((d) => seen.add(d.inSeconds)).toList();
  }

  /// 静音打开直链、多时间点截帧。返回 (图片字节, 失败原因,
  /// 是否全黑场)；全程 14 秒封顶不堵队列。
  static Future<(List<int>?, String, bool)> _grab(
      String url, Directory cacheDir) async {
    mk.Player? player;
    final subs = <StreamSubscription<dynamic>>[];
    var stage = '初始化';
    final deadline = DateTime.now().add(const Duration(seconds: 18));
    bool timeLeft() => DateTime.now().isBefore(deadline);
    try {
      player = mk.Player(
        configuration: const mk.PlayerConfiguration(
          title: 'SorceCover',
          bufferSize: 8 * 1024 * 1024,
        ),
      );
      final p = player;
      // 挂 VideoController 建视频输出（不挂时 mpv vo=null）。
      // 纹理从不渲染，截帧走 screenshot-to-file 的 video
      // 标志截解码帧，不依赖 vo。
      // ignore: unused_local_variable
      final video = mkv.VideoController(p);
      final platform = p.platform;
      if (platform is mk.NativePlayer) {
        stage = '设置 mpv 属性';
        Future<void> set(String k, String v) async {
          try {
            await platform
                .setProperty(k, v)
                .timeout(const Duration(seconds: 2));
          } catch (_) {}
        }

        // 并行设置（旧实现 7 项串行，每项都等初始化握手）。
        await Future.wait([
          set('hwdec', 'no'), // 软解：硬解帧在 GPU 里截不到像素
          set('aid', 'no'),
          set('mute', 'yes'),
          set('volume', '0'),
          set('cache', 'yes'),
          // 缩到 360 宽再截：三列网格约 118dp，够用且轻。
          set('vf', 'scale=360:-2'),
          // 软解加速：跳环路滤波+快速模式，封面帧不在乎细节。
          set('vd-lavc-skiploopfilter', 'all'),
          set('vd-lavc-fast', 'yes'),
          set('vd-lavc-threads', '2'),
          // 只下目标段附近，不预缓冲整段。
          set('demuxer-max-bytes', '8388608'),
          set('demuxer-readahead-secs', '2'),
          set('network-timeout', '6'),
          set('screenshot-format', 'jpg'),
          set('screenshot-jpeg-quality', '78'),
        ]);
      }
      stage = '打开直链';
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
      // build57 深查（build56 真机全灭）：暂停打开+seek 后
      // mpv 不解码出帧，旧补救只 play 600ms 就截，HLS 分片
      // 还在缓冲必然截空，三个时间点全空。改静音直接播放，
      // seek 后轮询截帧等帧真正出来。
      await p
          .open(
            mk.Media(url, httpHeaders: const {'User-Agent': _ua}),
            play: true,
          )
          .timeout(const Duration(seconds: 8));
      stage = '等时长';
      await ready.future.timeout(const Duration(seconds: 8),
          onTimeout: () {});
      if (streamError != null && p.state.duration <= Duration.zero) {
        return (null, '播放器报错：$streamError', false);
      }
      final duration = p.state.duration;
      var sawFrame = false;
      var sawBlack = false;
      var shotError = '';
      for (final target in _targets(duration)) {
        if (!timeLeft()) break;
        stage = '跳到 ${target.inSeconds} 秒截帧';
        try {
          await p.seek(target).timeout(const Duration(seconds: 3));
        } catch (_) {}
        try {
          await p.play().timeout(const Duration(seconds: 2));
        } catch (_) {}
        // 轮询截帧最长 5 秒：等分片缓冲+解码出帧，
        // 截到帧先验亮度，黑场才跳下一时间点。
        final waitEnd =
            DateTime.now().add(const Duration(seconds: 5));
        var gotBlack = false;
        while (DateTime.now().isBefore(waitEnd) && timeLeft()) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          final (bytes, err) = await _shot(p, platform, cacheDir);
          if (err.isNotEmpty) shotError = err;
          if (bytes == null) continue;
          sawFrame = true;
          if (await _frameScore(bytes) != null) {
            return (bytes, '', false);
          }
          gotBlack = true;
          break;
        }
        if (gotBlack) sawBlack = true;
      }
      if (sawBlack) {
        return (
          null,
          '三个时间点都是黑场/白场（时长 ${duration.inSeconds}s），未缓存黑封面',
          true
        );
      }
      return (
        null,
        '已打开（时长 ${duration.inSeconds}s，位置 '
            '${p.state.position.inSeconds}s，缓冲=${p.state.buffering}，'
            '宽=${p.state.width}）但截不到帧'
            '${streamError != null ? '，播放器报错：$streamError' : ''}'
            '${shotError.isNotEmpty ? '，截帧报错：$shotError' : ''}'
            '${sawFrame ? '' : '，无帧输出'}',
        false
      );
    } catch (e) {
      return (null, '$stage 失败：$e', false);
    } finally {
      for (final s in subs) {
        unawaited(s.cancel());
      }
      if (player != null) unawaited(player.dispose());
    }
  }

  /// 截一帧：主路 screenshot-to-file video（解码帧），
  /// 副路 player.screenshot（vo 帧，个别平台兜底）。
  static Future<(List<int>?, String)> _shot(
      mk.Player p, Object? platform, Directory cacheDir) async {
    var lastErr = '';
    if (platform is mk.NativePlayer) {
      File? shotFile;
      try {
        await cacheDir.create(recursive: true);
        shotFile = File(
            '${cacheDir.path}/.grab_${DateTime.now().microsecondsSinceEpoch}.jpg');
        await platform
            .command(['screenshot-to-file', shotFile.path, 'video'])
            .timeout(const Duration(seconds: 3));
        for (var t = 0; t < 5; t++) {
          final st = await shotFile.stat();
          if (st.type == FileSystemEntityType.file && st.size > 1024) {
            final bytes = await shotFile.readAsBytes();
            unawaited(shotFile.delete().catchError((_) => shotFile!));
            if (_isJpegOrPng(bytes)) return (bytes, '');
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      } catch (e) {
        lastErr = 'screenshot-to-file：$e';
      }
      if (shotFile != null) {
        unawaited(shotFile.delete().catchError((_) => shotFile!));
      }
    }
    try {
      final shot = await p
          .screenshot(format: 'image/jpeg')
          .timeout(const Duration(seconds: 2));
      if (shot != null && shot.length > 1024 && _isJpegOrPng(shot)) {
        return (shot, '');
      }
      if (lastErr.isEmpty) {
        lastErr = 'screenshot 返回 ${shot?.length ?? 0} 字节';
      }
    } catch (e) {
      lastErr = '$lastErr；screenshot：$e';
    }
    return (null, lastErr);
  }

  static bool _isJpegOrPng(List<int> b) =>
      b.length > 2 &&
      ((b[0] == 0xFF && b[1] == 0xD8) || (b[0] == 0x89 && b[1] == 0x50));
}

class _Waiter {
  _Waiter(this.job);
  final _Job job;
  final completer = Completer<bool>();
}

class _Job {
  _Job(bool Function()? cancelled, bool Function()? onScreen) {
    addListener(cancelled, onScreen);
  }
  final _cancelled = <bool Function()>[];
  final _onScreen = <bool Function()>[];
  late Future<File?> future;

  void addListener(
      bool Function()? cancelled, bool Function()? onScreen) {
    if (cancelled != null) _cancelled.add(cancelled);
    if (onScreen != null) _onScreen.add(onScreen);
  }

  /// 全部等待者都离屏销毁才算取消；没人传回调时不取消。
  bool allCancelled() =>
      _cancelled.isNotEmpty && _cancelled.every((f) => f());

  /// 任一等待者当前在视口内（排队放行优先）。
  bool anyOnScreen() => _onScreen.any((f) {
        try {
          return f();
        } catch (_) {
          return false;
        }
      });
}
