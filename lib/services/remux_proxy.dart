import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'hls_proxy.dart';

/// 本地重封装代理：iOS AVPlayer 播不了 mkv/ts/m2ts，这里解析源文件，
/// 经 127.0.0.1 HttpServer 输出 HLS 给 AVPlayer。
///
/// - MKV：纯 Dart 解析 EBML（SeekHead/Info/Tracks/Cues/Cluster），
///   H264/H265 + AAC/AC3/EAC3 重封装为 fMP4 HLS（init + ~6 秒一段，
///   段界落在关键帧）。不转码，只换容器，所以 CPU 开销很小。
///   视频编码不兼容（VP9/AV1/MPEG2 等）直接抛错说明；
///   音频不兼容（DTS/TrueHD/Opus 等）本身降级为无声视频，
///   但会记下被丢弃的音轨编码（droppedAudioCodecFor），
///   播放页据此在起播前自动切 MPV 内核，避免静默无声。
/// - TS（188 包）：不改数据，playlist 用 EXT-X-BYTERANGE 切块，
///   /raw 端点按 Range 转发。注意：TS 里的 HEVC AVPlayer 可能不播
///   （Apple 对 TS 只保证 H264），这里不假装能播，交给播放器报错。
/// - M2TS（192 包）：/raw 端点读块剥掉 4 字节时间戳头输出 188 TS，
///   playlist 同样是虚拟字节流上的 BYTERANGE。
///
/// 远程源用 Range 分块读（512KB 块缓存），不支持 Range 的源站明确报错。
/// 本地 file:// 直接读文件。下载字节经 HlsProxy.recordExternalBytes 计量
/// （本地文件不计）。
class RemuxProxy {
  static HttpServer? _server;
  static int _port = 0;
  static int _counter = 0;

  /// sessionId -> session（插入序，超上限淘汰最旧）。
  static final _sessions = <String, _Session>{};

  /// 源 url -> sessionId，同一 url 重复 prepare 复用。
  static final _byUrl = <String, String>{};
  static final _preparing = <String, Future<String>>{};
  static const _maxSessions = 4;

  /// 是否需要重封装：仅 iOS，且扩展名 mkv/ts/m2ts。
  /// 扩展名先从 url 路径取，取不到再从 [titleHint]（文件名）取，
  /// 如「电影.mkv」或「电影.mkv 第1集」。
  static bool needsRemux(String url, String titleHint) {
    if (!Platform.isIOS) return false;
    final ext = _urlExtension(url) ?? _hintExtension(titleHint);
    return ext == 'mkv' || ext == 'ts' || ext == 'm2ts';
  }

  /// 解析源并启动/复用本地 server，返回 playlist 地址
  /// （http://127.0.0.1:port/remux/<session>/index.m3u8）。
  /// 失败抛 Exception，message 为中文可读原因。
  static Future<String> prepare(String url, Map<String, String> headers,
      {String titleHint = ''}) async {
    await _ensureStarted();
    final cachedId = _byUrl[url];
    if (cachedId != null && _sessions.containsKey(cachedId)) {
      return _playlistUrl(cachedId);
    }
    final inflight = _preparing[url];
    if (inflight != null) return inflight;
    final future = _prepareInner(url, headers, titleHint);
    _preparing[url] = future;
    try {
      return await future;
    } finally {
      _preparing.remove(url);
    }
  }

  static String _playlistUrl(String sessionId) =>
      'http://127.0.0.1:$_port/remux/$sessionId/index.m3u8';

  /// [url] 对应 MKV 会话因编码不兼容被丢弃的音轨编码
  /// （如 DTS/TrueHD，115 等网盘 mkv 常见）；有可用音轨、
  /// 文件本身无音轨或非 MKV 会话返回 null。播放页在
  /// prepare 后、起播前查：非空说明系统内核播出来没声音，
  /// 应自动切 MPV 内核直放原文件。
  static String? droppedAudioCodecFor(String url) {
    final id = _byUrl[url];
    if (id == null) return null;
    return _sessions[id]?.mkv?.droppedAudioCodec;
  }

  /// [url] 对应 MKV 含字幕轨或多条音轨时的说明（如
  /// 「含 3 条字幕轨、2 条音轨」）；单音轨无字幕、非 MKV
  /// 会话返回 null。重封装只带一条音轨且不带字幕，播放页
  /// 据此在起播前自动切 MPV 内核直放原文件，音轨/字幕轨
  /// 都能列出切换，不再静默丢轨。
  static String? multiTrackReasonFor(String url) {
    final id = _byUrl[url];
    if (id == null) return null;
    final info = _sessions[id]?.mkv;
    if (info == null) return null;
    final parts = [
      if (info.subtitleTrackCount > 0)
        '${info.subtitleTrackCount} 条字幕轨',
      if (info.audioTrackCount > 1) '${info.audioTrackCount} 条音轨',
    ];
    return parts.isEmpty ? null : '含 ${parts.join('、')}';
  }

  /// [url] 对应 MKV 会话的媒体徽标信息（分辨率/视频编码/
  /// 音频编码/声道），播放页右下四徽标用；非 MKV 会话
  /// 返回 null。音频取实际选中轨，没有选中轨（被丢弃）
  /// 取默认轨的真实编码/声道，不编造。
  static ({int width, int height, String videoCodec, String audioCodec, int channels})?
      badgeInfoFor(String url) {
    final id = _byUrl[url];
    if (id == null) return null;
    final info = _sessions[id]?.mkv;
    if (info == null) return null;
    final v = info.video;
    return (
      width: v.displayWidth > 0 ? v.displayWidth : v.width,
      height: v.displayHeight > 0 ? v.displayHeight : v.height,
      videoCodec: info.dvProfile > 0
          ? '杜比视界'
          : v.codec == 'V_MPEG4/ISO/AVC'
              ? 'H264'
              : v.codec == 'V_MPEGH/ISO/HEVC'
                  ? 'HEVC'
                  : _friendlyVideoCodec(v.codec),
      audioCodec: info.badgeAudioCodec,
      channels: info.badgeChannels,
    );
  }

  static Future<String> _prepareInner(
      String url, Map<String, String> headers, String titleHint) async {
    _Reader? reader;
    try {
      reader = await _openReader(url, headers);
      final ext = _urlExtension(url) ?? _hintExtension(titleHint);
      final _Session session;
      final magic = await reader.readSmall(0, math.min(4, reader.length));
      final isEbml = magic.length >= 4 &&
          magic[0] == 0x1A &&
          magic[1] == 0x45 &&
          magic[2] == 0xDF &&
          magic[3] == 0xA3;
      if (isEbml || ext == 'mkv') {
        session = await _buildMkvSession(url, reader);
      } else if (ext == 'ts' || ext == 'm2ts') {
        session = await _buildTsSession(url, reader);
      } else {
        // 扩展名不明：嗅探文件头。
        final head = await reader.readSmall(0, math.min(8, reader.length));
        if (head.isNotEmpty && (head[0] == 0x47 ||
            (head.length > 4 && head[4] == 0x47))) {
          session = await _buildTsSession(url, reader);
        } else {
          throw Exception('不支持的文件格式（仅支持 MKV/TS/M2TS 重封装）');
        }
      }
      session.id = 's${++_counter}';
      _sessions[session.id] = session;
      _byUrl[url] = session.id;
      while (_sessions.length > _maxSessions) {
        final oldestId = _sessions.keys.first;
        final oldest = _sessions.remove(oldestId);
        _byUrl.removeWhere((_, v) => v == oldestId);
        oldest?.reader.close();
        _log('淘汰旧会话 $oldestId');
      }
      _log('会话 ${session.id} 就绪：$url');
      return _playlistUrl(session.id);
    } catch (e) {
      reader?.close();
      if (e is Exception) rethrow;
      throw Exception('重封装失败：$e');
    }
  }

  static Future<void> _ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = _server!.port;
    _server!.listen(_handle);
    _log('本地重封装代理已启动，端口 $_port');
  }

  static Future<void> _handle(HttpRequest req) async {
    try {
      final parts = req.uri.pathSegments;
      if (parts.length != 3 || parts[0] != 'remux') {
        await _sendText(req, 404, 'not found');
        return;
      }
      final session = _sessions[parts[1]];
      if (session == null) {
        await _sendText(req, 404, 'session expired');
        return;
      }
      final file = parts[2];
      if (file == 'index.m3u8' || file == 'media.m3u8') {
        final text = file == 'media.m3u8' && session.mediaPlaylist.isNotEmpty
            ? session.mediaPlaylist
            : session.playlist;
        await _sendBytes(req, Uint8List.fromList(utf8.encode(text)),
            'application/vnd.apple.mpegurl');
      } else if (file == 'init.mp4') {
        final init = session.initBytes;
        if (init == null) {
          await _sendText(req, 404, 'no init');
        } else {
          await _sendBytes(req, init, 'video/mp4');
        }
      } else if (file == 'raw.ts') {
        await _sendRawTs(req, session);
      } else {
        final m = RegExp(r'^seg(\d+)\.m4s$').firstMatch(file);
        if (m == null) {
          await _sendText(req, 404, 'not found');
          return;
        }
        final index = int.parse(m.group(1)!);
        if (index < 0 || index >= session.segs.length) {
          await _sendText(req, 404, 'segment out of range');
          return;
        }
        final bytes = await _segmentBytes(session, index);
        await _sendBytes(req, bytes, 'video/iso.segment');
      }
    } catch (e) {
      _log('请求处理失败 ${req.uri}: $e');
      try {
        await _sendText(req, 502, 'remux error: $e');
      } catch (_) {
        // 连接已断，忽略。
      }
    }
  }

  /// 内存字节响应，支持 Range（AVPlayer 对 init/段可能带 Range）。
  static Future<void> _sendBytes(
      HttpRequest req, Uint8List bytes, String contentType) async {
    final resp = req.response;
    resp.headers.set(HttpHeaders.contentTypeHeader, contentType);
    resp.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    resp.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    var start = 0;
    var end = bytes.length - 1;
    final range = _parseRange(req.headers.value(HttpHeaders.rangeHeader),
        bytes.length);
    if (range != null) {
      start = range.$1;
      end = range.$2;
      resp.statusCode = HttpStatus.partialContent;
      resp.headers.set(HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${bytes.length}');
    }
    final slice = Uint8List.sublistView(bytes, start, end + 1);
    resp.contentLength = slice.length;
    if (req.method != 'HEAD') resp.add(slice);
    await resp.close();
  }

  static Future<void> _sendText(
      HttpRequest req, int status, String text) async {
    final resp = req.response;
    resp.statusCode = status;
    resp.headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
    final bytes = utf8.encode(text);
    resp.contentLength = bytes.length;
    if (req.method != 'HEAD') resp.add(bytes);
    await resp.close();
  }

  /// 解析 Range 头，返回 (start, endInclusive)，无 Range 返回 null，
  /// 范围非法返回 null（全量返回，段不大，AVPlayer 可接受）。
  static (int, int)? _parseRange(String? header, int total) {
    if (header == null || total <= 0) return null;
    final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(header.trim());
    if (m == null) return null;
    final a = m.group(1)!;
    final b = m.group(2)!;
    if (a.isEmpty && b.isEmpty) return null;
    int start;
    int end;
    if (a.isEmpty) {
      final suffix = int.parse(b);
      if (suffix <= 0) return null;
      start = math.max(0, total - suffix);
      end = total - 1;
    } else {
      start = int.parse(a);
      end = b.isEmpty ? total - 1 : math.min(int.parse(b), total - 1);
    }
    if (start > end || start >= total) return null;
    return (start, end);
  }

  /// TS/M2TS 的 /raw 端点：虚拟 188 字节流上的 Range 读取。
  /// ts 直接转发源字节；m2ts 剥 4 字节头。流式写出，不整段进内存。
  static Future<void> _sendRawTs(HttpRequest req, _Session session) async {
    final total = session.virtualTsBytes;
    if (total <= 0) {
      await _sendText(req, 404, 'not a ts session');
      return;
    }
    final range =
        _parseRange(req.headers.value(HttpHeaders.rangeHeader), total);
    final start = range?.$1 ?? 0;
    final end = range?.$2 ?? (total - 1);
    final resp = req.response;
    resp.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
    resp.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    resp.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    if (range != null) {
      resp.statusCode = HttpStatus.partialContent;
      resp.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
    }
    resp.contentLength = end - start + 1;
    if (req.method == 'HEAD') {
      await resp.close();
      return;
    }
    final reader = session.reader;
    if (session.packetSize == 188) {
      var pos = start;
      while (pos <= end) {
        final len = math.min(1024 * 1024, end - pos + 1);
        final chunk = await reader.read(pos, len);
        if (chunk.isEmpty) break;
        resp.add(chunk);
        pos += chunk.length;
      }
    } else {
      // m2ts：虚拟偏移 -> 包序号 + 包内偏移，逐批读源包剥头。
      var vpos = start;
      while (vpos <= end) {
        final packetIndex = vpos ~/ 188;
        final intra = vpos % 188;
        final packetsWanted =
            math.min(4096, (end - vpos + intra) ~/ 188 + 1);
        final src = await reader.read(
            packetIndex * 192, packetsWanted * 192);
        final packetsRead = src.length ~/ 192;
        if (packetsRead == 0) break;
        final out = BytesBuilder(copy: false);
        for (var i = 0; i < packetsRead; i++) {
          out.add(Uint8List.sublistView(
              src, i * 192 + 4, i * 192 + 192));
        }
        var bytes = out.toBytes();
        if (intra > 0) bytes = Uint8List.sublistView(bytes, intra);
        final remain = end - vpos + 1;
        if (bytes.length > remain) {
          bytes = Uint8List.sublistView(bytes, 0, remain);
        }
        resp.add(bytes);
        vpos += bytes.length;
      }
    }
    await resp.close();
  }
}

void _log(String msg) => print('[RemuxProxy] $msg');

String? _urlExtension(String url) {
  var s = url;
  final q = s.indexOf('?');
  if (q >= 0) s = s.substring(0, q);
  final h = s.indexOf('#');
  if (h >= 0) s = s.substring(0, h);
  final slash = s.lastIndexOf('/');
  final name = slash >= 0 ? s.substring(slash + 1) : s;
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return null;
  final ext = name.substring(dot + 1).toLowerCase();
  if (ext.length > 10 || !RegExp(r'^[a-z0-9]+$').hasMatch(ext)) return null;
  return ext;
}

String? _hintExtension(String hint) {
  final m = RegExp(r'\.(mkv|m2ts|ts)(?![A-Za-z0-9])', caseSensitive: false)
      .firstMatch(hint);
  return m?.group(1)?.toLowerCase();
}

/// 一个重封装会话（一个源文件）。
class _Session {
  String id = '';
  final String url;
  final _Reader reader;
  String playlist = '';
  String mediaPlaylist = ''; // DV 时 playlist 是 master，这里存 media
  Uint8List? initBytes;

  /// MKV 分段表；TS 会话为空。
  List<_SegInfo> segs = const [];
  _MkvInfo? mkv;

  /// TS/M2TS 包大小 188/192；MKV 为 0。
  int packetSize = 0;

  /// TS 虚拟 188 字节流总长（m2ts 剥头后）。
  int virtualTsBytes = 0;

  final _segCache = <int, Uint8List>{};
  int _segCacheBytes = 0;
  final _segInflight = <int, Future<Uint8List>>{};

  _Session(this.url, this.reader);

  Uint8List get playlistBytes => Uint8List.fromList(utf8.encode(playlist));
}

class _SegInfo {
  final double startSec;
  final double endSec;
  final int byteStart;
  final int byteEnd;
  const _SegInfo(this.startSec, this.endSec, this.byteStart, this.byteEnd);
  double get duration => endSec - startSec;
}

// ---------------------------------------------------------------------------
// 源文件读取：本地文件 / 远程 Range 分块缓存
// ---------------------------------------------------------------------------

abstract class _Reader {
  int get length;

  /// 读 [offset, offset+len)，越界自动截断到文件尾。
  Future<Uint8List> read(int offset, int len);

  /// 小读（元素头等）：远程走精确 Range，不污染块缓存。
  Future<Uint8List> readSmall(int offset, int len) => read(offset, len);

  void close() {}
}

Future<_Reader> _openReader(String url, Map<String, String> headers) async {
  final lower = url.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) {
    return _RemoteReader.open(url, headers);
  }
  String path;
  if (lower.startsWith('file://')) {
    try {
      path = Uri.parse(url).toFilePath();
    } catch (_) {
      path = Uri.decodeComponent(url.substring(7));
    }
  } else if (url.startsWith('/')) {
    path = url;
  } else {
    throw Exception('不支持的源地址（仅 http/https/file）：$url');
  }
  final file = File(path);
  if (!await file.exists()) {
    throw Exception('本地文件不存在：$path');
  }
  return _LocalReader(file, await file.length());
}

class _Mutex {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await fn());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

class _LocalReader extends _Reader {
  final File _file;
  @override
  final int length;
  RandomAccessFile? _raf;
  final _mutex = _Mutex();

  _LocalReader(this._file, this.length);

  @override
  Future<Uint8List> read(int offset, int len) {
    if (offset >= length || len <= 0) return Future.value(Uint8List(0));
    final want = math.min(len, length - offset);
    // RandomAccessFile 的 setPosition+read 非并发安全，串行化。
    return _mutex.run(() async {
      _raf ??= await _file.open();
      await _raf!.setPosition(offset);
      return _raf!.read(want);
    });
  }

  @override
  void close() {
    final raf = _raf;
    _raf = null;
    raf?.close().ignore();
  }
}

class _RemoteReader extends _Reader {
  final String url;
  final Map<String, String> headers;
  @override
  final int length;

  static final _client = http.Client();
  static const _blockSize = 512 * 1024;
  static const _maxBlocks = 8;

  /// 块缓存（插入序 LRU）+ 在途请求去重，并发段请求互不串扰。
  final _blocks = <int, Uint8List>{};
  final _inflight = <int, Future<Uint8List>>{};

  _RemoteReader(this.url, this.headers, this.length);

  static Map<String, String> _cleanHeaders(Map<String, String> headers) {
    final out = <String, String>{};
    headers.forEach((k, v) {
      final lk = k.toLowerCase();
      if (lk == 'range' || lk == 'accept-encoding' || lk == 'host' ||
          lk == 'content-length') {
        return;
      }
      out[k] = v;
    });
    out['Accept-Encoding'] = 'identity';
    return out;
  }

  /// 先 Range 0-0 探总长并确认源站支持 Range。
  static Future<_RemoteReader> open(
      String url, Map<String, String> headers) async {
    final clean = _cleanHeaders(headers);
    final req = http.Request('GET', Uri.parse(url));
    req.headers.addAll(clean);
    req.headers['Range'] = 'bytes=0-0';
    http.StreamedResponse resp;
    try {
      resp = await _client.send(req).timeout(const Duration(seconds: 30));
    } catch (e) {
      throw Exception('连接源站失败：$e');
    }
    if (resp.statusCode == 200) {
      await _cancelStream(resp);
      throw Exception('源站不支持 Range 请求，无法重封装播放');
    }
    if (resp.statusCode != 206 && resp.statusCode != 416) {
      await _cancelStream(resp);
      throw Exception('源站返回 HTTP ${resp.statusCode}，无法读取文件');
    }
    var total = _parseContentRangeTotal(
        resp.headers['content-range']);
    // 读掉这 1 字节并计量。
    await for (final chunk in resp.stream) {
      HlsProxy.recordExternalBytes(chunk.length);
    }
    if (total == null) {
      // Content-Range 没给总长：退回 HEAD 拿 Content-Length。
      try {
        final head = await _client
            .head(Uri.parse(url), headers: clean)
            .timeout(const Duration(seconds: 30));
        total = int.tryParse(head.headers['content-length'] ?? '');
      } catch (_) {
        total = null;
      }
    }
    if (total == null || total <= 0) {
      throw Exception('无法确定源文件大小，无法重封装播放');
    }
    return _RemoteReader(url, clean, total);
  }

  static int? _parseContentRangeTotal(String? value) {
    if (value == null) return null;
    final m = RegExp(r'/(\d+)\s*$').firstMatch(value);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  static Future<void> _cancelStream(http.StreamedResponse resp) async {
    final sub = resp.stream.listen((_) {});
    await sub.cancel();
  }

  /// 精确 Range 读取 [start, endInclusive]，逐块计量下载字节。
  Future<Uint8List> _fetchRange(int start, int endInclusive) async {
    final req = http.Request('GET', Uri.parse(url));
    req.headers.addAll(headers);
    req.headers['Range'] = 'bytes=$start-$endInclusive';
    http.StreamedResponse resp;
    try {
      resp = await _client.send(req).timeout(const Duration(seconds: 30));
    } catch (e) {
      throw Exception('读取源文件失败：$e');
    }
    if (resp.statusCode == 200) {
      await _cancelStream(resp);
      throw Exception('源站不支持 Range 请求，无法重封装播放');
    }
    if (resp.statusCode != 206) {
      await _cancelStream(resp);
      throw Exception('源站返回 HTTP ${resp.statusCode}，无法读取文件');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk
        in resp.stream.timeout(const Duration(seconds: 60))) {
      HlsProxy.recordExternalBytes(chunk.length);
      builder.add(chunk);
    }
    final bytes = builder.toBytes();
    final want = endInclusive - start + 1;
    if (bytes.length < want) {
      throw Exception('源站返回数据不完整（期望 $want 字节，实际 ${bytes.length}）');
    }
    return bytes.length == want
        ? bytes
        : Uint8List.sublistView(bytes, 0, want);
  }

  Future<Uint8List> _block(int index) {
    final cached = _blocks.remove(index);
    if (cached != null) {
      _blocks[index] = cached; // LRU 刷新
      return Future.value(cached);
    }
    final inflight = _inflight[index];
    if (inflight != null) return inflight;
    final start = index * _blockSize;
    final end = math.min(start + _blockSize, length) - 1;
    final future = _fetchRange(start, end).then((bytes) {
      _blocks[index] = bytes;
      while (_blocks.length > _maxBlocks) {
        _blocks.remove(_blocks.keys.first);
      }
      return bytes;
    }).whenComplete(() => _inflight.remove(index));
    _inflight[index] = future;
    return future;
  }

  @override
  Future<Uint8List> read(int offset, int len) async {
    if (offset >= length || len <= 0) return Uint8List(0);
    final end = math.min(offset + len, length);
    final builder = BytesBuilder(copy: false);
    var pos = offset;
    while (pos < end) {
      final index = pos ~/ _blockSize;
      final block = await _block(index);
      final within = pos - index * _blockSize;
      final take = math.min(block.length - within, end - pos);
      builder.add(Uint8List.sublistView(block, within, within + take));
      pos += take;
    }
    return builder.toBytes();
  }

  @override
  Future<Uint8List> readSmall(int offset, int len) async {
    // 走 512KB 块缓存：旧版每次小读都发一次精确 Range，
    // MKV 头部解析要读几十个元素头，Emby 云盘服单请求
    // 0.3-1 秒，prepare 必然超 10 秒被判重封装超时。
    // 块缓存后头部区域只拉 1-2 块，后续小读全命中。
    return read(offset, len);
  }
}

// ---------------------------------------------------------------------------
// EBML 基础解析
// ---------------------------------------------------------------------------

// Matroska 元素 ID（保留 vint 标记位）。
const _idSegment = 0x18538067;
const _idSeekHead = 0x114D9B74;
const _idSeek = 0x4DBB;
const _idSeekId = 0x53AB;
const _idSeekPosition = 0x53AC;
const _idInfo = 0x1549A966;
const _idTimestampScale = 0x2AD7B1;
const _idDuration = 0x4489;
const _idTracks = 0x1654AE6B;
const _idTrackEntry = 0xAE;
const _idCluster = 0x1F43B675;
const _idTimestamp = 0xE7;
const _idSimpleBlock = 0xA3;
const _idBlockGroup = 0xA0;
const _idBlock = 0xA1;
const _idReferenceBlock = 0xFB;
const _idCues = 0x1C53BB6B;
const _idCuePoint = 0xBB;
const _idCueTime = 0xB3;
const _idCueTrackPositions = 0xB7;
const _idCueTrack = 0xF7;
const _idCueClusterPosition = 0xF1;

class _EbmlHeader {
  final int id;

  /// 元素数据长度，-1 表示 unknown size。
  final int size;
  final int headerLen;
  const _EbmlHeader(this.id, this.size, this.headerLen);
}

/// 在 buf[pos..end) 解析元素头。数据不足/非法抛 FormatException。
_EbmlHeader _parseEbmlHeader(Uint8List buf, int pos, int end) {
  if (pos >= end) throw const FormatException('ebml eof');
  final idLen = _vintLength(buf[pos], 4);
  if (pos + idLen > end) throw const FormatException('ebml id truncated');
  var id = 0;
  for (var i = 0; i < idLen; i++) {
    id = (id << 8) | buf[pos + i];
  }
  final sizePos = pos + idLen;
  if (sizePos >= end) throw const FormatException('ebml size truncated');
  final sizeLen = _vintLength(buf[sizePos], 8);
  if (sizePos + sizeLen > end) {
    throw const FormatException('ebml size truncated');
  }
  var size = 0;
  for (var i = 0; i < sizeLen; i++) {
    size = (size << 8) | buf[sizePos + i];
  }
  size &= (1 << (7 * sizeLen)) - 1;
  if (size == (1 << (7 * sizeLen)) - 1) size = -1; // unknown size
  return _EbmlHeader(id, size, idLen + sizeLen);
}

int _vintLength(int firstByte, int maxLen) {
  if (firstByte == 0) throw const FormatException('ebml vint zero');
  var mask = 0x80;
  var len = 1;
  while ((firstByte & mask) == 0) {
    mask >>= 1;
    len++;
    if (len > maxLen) throw const FormatException('ebml vint too long');
  }
  return len;
}

/// 从 reader 指定偏移读元素头（小读，不下载元素体）。
Future<_EbmlHeader> _readHeaderAt(_Reader reader, int offset, int limit) async {
  final want = math.min(16, limit - offset);
  if (want <= 0) throw const FormatException('ebml eof');
  final buf = await reader.readSmall(offset, want);
  return _parseEbmlHeader(buf, 0, buf.length);
}

int _bufUint(Uint8List buf, int start, int len) {
  var v = 0;
  for (var i = 0; i < len; i++) {
    v = (v << 8) | buf[start + i];
  }
  return v;
}

int _bufInt(Uint8List buf, int start, int len) {
  if (len == 0) return 0;
  var v = _bufUint(buf, start, len);
  if ((buf[start] & 0x80) != 0) v -= 1 << (8 * len);
  return v;
}

double _bufFloat(Uint8List buf, int start, int len) {
  final bd = ByteData.sublistView(buf, start, start + len);
  if (len == 4) return bd.getFloat32(0);
  if (len == 8) return bd.getFloat64(0);
  return 0;
}

String _bufString(Uint8List buf, int start, int len) {
  var end = start + len;
  while (end > start && buf[end - 1] == 0) {
    end--;
  }
  return utf8.decode(Uint8List.sublistView(buf, start, end),
      allowMalformed: true);
}

/// 遍历内存 buffer 中的子元素，回调 (id, bodyStart, size)。
/// size 为 -1（unknown）时回调后停止。
void _eachChild(Uint8List buf, int start, int end,
    void Function(int id, int bodyStart, int size) fn) {
  var pos = start;
  while (pos < end) {
    _EbmlHeader hdr;
    try {
      hdr = _parseEbmlHeader(buf, pos, end);
    } catch (_) {
      return;
    }
    final body = pos + hdr.headerLen;
    if (hdr.size >= 0 && body + hdr.size > end) return; // 截断的元素忽略
    fn(hdr.id, body, hdr.size);
    if (hdr.size < 0) return;
    pos = body + hdr.size;
  }
}

class _MkvTrack {
  int number = 0;
  int type = 0; // 1 视频 2 音频 17 字幕
  String codec = '';
  Uint8List codecPrivate = Uint8List(0);
  int width = 0;
  int height = 0;
  int displayWidth = 0;
  int displayHeight = 0;
  double sampleRate = 0;
  int channels = 0;
  int defaultDurationNs = 0;
  bool flagDefault = false;
  bool flagEnabled = true;
  String language = 'und';
  int codecDelayNs = 0;
  bool compressed = false;
  Uint8List? dvConfig; // BlockAdditionMapping 里的 dvcC 记录
  int colourTransfer = 0; // Colour/TransferCharacteristics：16=PQ 18=HLG
}

class _Cue {
  /// CueTime 原始值（TimestampScale 单位），用时再换算，
  /// 避免 Cues 在 Info 之前解析时 tickSec 还不对。
  final int timeTicks;
  final List<({int track, int clusterPos})> positions;
  const _Cue(this.timeTicks, this.positions);
}

class _MkvInfo {
  double tickSec = 0.001; // TimestampScale / 1e9
  double? durationSec;
  int segStart = 0;
  int segEnd = 0;
  late _MkvTrack video;
  _MkvTrack? audio;

  /// 有音轨但全部与 AVPlayer 不兼容（或压缩/缺采样率）被
  /// 丢弃时的编码友好名；audio 非空或文件无音轨时为 null。
  String? droppedAudioCodec;

  /// 启用的音轨/字幕轨条数：重封装只带一条音轨、不带
  /// 字幕，多轨文件播放页切 MPV 内核列轨切换。
  int audioTrackCount = 0;
  int subtitleTrackCount = 0;

  /// 媒体徽标用音频编码/声道：选中轨优先，无选中轨取默认轨。
  String badgeAudioCodec = '';
  int badgeChannels = 0;
  bool isHevc = false;
  Uint8List videoConfig = Uint8List(0); // avcC / hvcC 原样
  int nalLengthSize = 4;
  double baseSec = 0; // 第一段起始时间，PTS 归一化基准
  double gSec = 0; // B 帧重排延迟，整体时间轴偏移
  double frameDurSec = 1 / 25;
  Uint8List? audioConfigBox; // esds / dac3 / dec3 完整 box
  // 杜比视界：profile 5/8 单层 AVPlayer 原生支持，保留 dvcC+RPU；
  // profile 7 双层（蓝光原盘 FEL/MEL）AVPlayer 不支持，剥 EL/RPU
  // 只播 HDR10 基础层。dvConfig 非空才在 init 里写 dvcC。
  int dvProfile = 0;
  int dvLevel = 0;
  int dvCompat = -1;
  Uint8List? dvConfig;
  bool stripRpu = false;
  bool get keepDolbyVision => dvConfig != null && (dvProfile == 5 || dvProfile == 8);
}

/// 解析 MKV 并建会话（playlist + init + 分段表），预生成第 0 段。
Future<_Session> _buildMkvSession(String url, _Reader reader) async {
  if (reader.length < 16) throw Exception('文件太小，不是有效的 MKV');
  final magic = await reader.readSmall(0, 4);
  if (magic.length < 4 ||
      magic[0] != 0x1A ||
      magic[1] != 0x45 ||
      magic[2] != 0xDF ||
      magic[3] != 0xA3) {
    throw Exception('不是有效的 MKV 文件（缺少 EBML 头）');
  }
  final info = _MkvInfo();
  // 找 Segment。
  var pos = 0;
  var foundSegment = false;
  while (pos < reader.length) {
    final hdr = await _readHeaderAt(reader, pos, reader.length);
    final body = pos + hdr.headerLen;
    if (hdr.id == _idSegment) {
      info.segStart = body;
      info.segEnd = hdr.size < 0
          ? reader.length
          : math.min(reader.length, body + hdr.size);
      foundSegment = true;
      break;
    }
    if (hdr.size < 0) break;
    pos = body + hdr.size;
  }
  if (!foundSegment) throw Exception('MKV 中未找到 Segment');

  double? durationRaw;
  final seekMap = <int, int>{};
  var tracks = <_MkvTrack>[];
  var cues = <_Cue>[];
  var infoParsed = false;
  final clusters = <({int offset, int size})>[];
  int? firstCluster;
  var seenSeekHead = false;

  Future<Uint8List> readElementBody(int body, int size, int cap) async {
    if (size > cap) throw Exception('MKV 元数据元素过大（$size 字节）');
    return reader.read(body, size);
  }

  void parseSeekHead(Uint8List buf) {
    _eachChild(buf, 0, buf.length, (id, body, size) {
      if (id != _idSeek || size < 0) return;
      int? seekId;
      int? seekPos;
      _eachChild(buf, body, body + size, (cid, cbody, csize) {
        if (csize < 0) return;
        if (cid == _idSeekId) seekId = _bufUint(buf, cbody, csize);
        if (cid == _idSeekPosition) seekPos = _bufUint(buf, cbody, csize);
      });
      if (seekId != null && seekPos != null) {
        seekMap[seekId!] = info.segStart + seekPos!;
      }
    });
  }

  void parseInfo(Uint8List buf) {
    _eachChild(buf, 0, buf.length, (id, body, size) {
      if (size < 0) return;
      if (id == _idTimestampScale) {
        final scale = _bufUint(buf, body, size);
        if (scale > 0) info.tickSec = scale / 1e9;
      } else if (id == _idDuration) {
        // Duration 以 TimestampScale 为单位；Info 里 scale 可能在其后，
        // 先存原始值，解析完统一换算（见下方 durationRaw）。
        durationRaw = _bufFloat(buf, body, size);
      }
    });
    infoParsed = true;
  }

  // 遍历 Segment 子元素：跳过 Cluster 体（只读头），
  // 已见 SeekHead 时到第一个 Cluster 就停，后面靠 SeekHead 跳转。
  pos = info.segStart;
  var guard = 0;
  while (pos < info.segEnd && guard++ < 100000) {
    _EbmlHeader hdr;
    try {
      hdr = await _readHeaderAt(reader, pos, info.segEnd);
    } catch (_) {
      break;
    }
    final body = pos + hdr.headerLen;
    if (hdr.id == _idCluster) {
      firstCluster ??= pos;
      if (seenSeekHead) break;
      if (hdr.size < 0) {
        final end = await _scanUnknownClusterEnd(reader, body, info.segEnd);
        clusters.add((offset: pos, size: end - pos));
        pos = end;
      } else {
        clusters.add((offset: pos, size: hdr.headerLen + hdr.size));
        pos = body + hdr.size;
      }
      continue;
    }
    if (hdr.size < 0) break; // unknown size 非 Cluster 无法跳过
    if (hdr.id == _idSeekHead) {
      parseSeekHead(await readElementBody(body, hdr.size, 4 * 1024 * 1024));
      seenSeekHead = true;
    } else if (hdr.id == _idInfo) {
      parseInfo(await readElementBody(body, hdr.size, 4 * 1024 * 1024));
    } else if (hdr.id == _idTracks) {
      tracks = _parseTracks(
          await readElementBody(body, hdr.size, 16 * 1024 * 1024));
    } else if (hdr.id == _idCues) {
      cues = _parseCues(
          await readElementBody(body, hdr.size, 64 * 1024 * 1024));
    }
    pos = body + hdr.size;
  }

  // SeekHead 跳转补齐缺失的 Info/Tracks/Cues。
  Future<void> seekParse(int elementId, bool missing,
      void Function(Uint8List) parse, int cap) async {
    if (!missing) return;
    final target = seekMap[elementId];
    if (target == null || target >= info.segEnd) return;
    try {
      final hdr = await _readHeaderAt(reader, target, info.segEnd);
      if (hdr.id != elementId || hdr.size < 0) return;
      parse(await readElementBody(target + hdr.headerLen, hdr.size, cap));
    } catch (e) {
      _log('SeekHead 跳转解析失败 element=$elementId: $e');
    }
  }

  await seekParse(_idInfo, !infoParsed, parseInfo, 4 * 1024 * 1024);
  await seekParse(_idTracks, tracks.isEmpty,
      (buf) => tracks = _parseTracks(buf), 16 * 1024 * 1024);
  await seekParse(_idCues, cues.isEmpty,
      (buf) => cues = _parseCues(buf), 64 * 1024 * 1024);
  firstCluster ??= seekMap[_idCluster];
  if (durationRaw != null && durationRaw! > 0) {
    info.durationSec = durationRaw! * info.tickSec;
  }

  if (tracks.isEmpty) throw Exception('MKV 中未找到轨道信息');
  _selectTracks(info, tracks);

  // 分段边界：优先 Cues，无 Cues 扫描 Cluster 头建索引。
  var segs = _segmentsFromCues(info, cues);
  if (segs == null) {
    segs = await _segmentsFromClusters(
        reader, info, seenSeekHead ? const [] : clusters, firstCluster);
  }
  if (segs.isEmpty) throw Exception('MKV 中未找到可播放的数据段');
  info.baseSec = segs.first.startSec;
  if (info.video.defaultDurationNs > 0) {
    info.frameDurSec = info.video.defaultDurationNs / 1e9;
  }

  final session = _Session(url, reader)
    ..segs = segs
    ..mkv = info;

  // 预解析第 0 段：验证有视频帧、算 B 帧重排偏移、取首个音频帧建 dac3/dec3。
  final first = await _collectSamples(reader, info, segs.first);
  if (first.$1.isEmpty) {
    throw Exception('MKV 第一段未找到视频帧，文件可能已损坏');
  }
  if (info.video.defaultDurationNs <= 0) {
    info.frameDurSec = _estimateFrameDur(first.$1) ?? info.frameDurSec;
  }
  info.gSec = _reorderShiftTicks(first.$1, info.baseSec) / 90000;
  // 无 dvcC 但码流带 RPU（NAL 62）且只有一条 HEVC 轨：
  // 流媒体单层 DV 常见形态，按 Profile 8 合成 dvcC 保留 DV；
  // 兼容层按 Colour transfer 推（PQ=8.1 / HLG=8.4 / 其余 8.2）。
  if (info.isHevc && info.dvProfile == 0 && _hasRpu(first.$1)) {
    info.dvProfile = 8;
    info.dvCompat = switch (info.video.colourTransfer) {
      16 => 1,
      18 => 4,
      _ => 2,
    };
    final fps = info.frameDurSec > 0 ? 1 / info.frameDurSec : 24;
    info.dvLevel = info.video.height >= 2000
        ? (fps <= 24 ? 6 : fps <= 30 ? 7 : fps <= 48 ? 8 : 9)
        : 5;
    info.dvConfig = Uint8List.fromList([
      1, 0,
      (8 << 1) | (info.dvLevel >> 5),
      ((info.dvLevel & 31) << 3) | (1 << 2) | 1, // rpu=1 el=0 bl=1
      info.dvCompat << 4,
    ]);
    _log('码流带杜比视界 RPU 无 dvcC，合成 Profile 8.${info.dvCompat} 配置');
  }
  await _finalizeAudioConfig(reader, info, segs, first.$2);
  session.initBytes = _buildInit(info, segs.last.endSec - info.baseSec);
  session.mediaPlaylist = _mkvPlaylist(segs);
  session.playlist = info.keepDolbyVision
      ? _mkvMasterPlaylist(info, reader.length,
          segs.last.endSec - info.baseSec)
      : session.mediaPlaylist;
  // 预生成第 0 段进缓存，首播少一次解析。
  final seg0 = _buildMediaSegment(info, 1, first.$1, first.$2);
  session._segCache[0] = seg0;
  session._segCacheBytes = seg0.length;
  _log('MKV 就绪：${info.keepDolbyVision ? '杜比视界 Profile ${info.dvProfile} ' : ''}'
      '${info.isHevc ? 'HEVC' : 'H264'} '
      '${info.video.width}x${info.video.height}，'
      '音频 ${info.audio?.codec ?? '无'}，${segs.length} 段，'
      '时长约 ${(segs.last.endSec - info.baseSec).toStringAsFixed(1)} 秒');
  return session;
}

List<_MkvTrack> _parseTracks(Uint8List buf) {
  final tracks = <_MkvTrack>[];
  _eachChild(buf, 0, buf.length, (id, body, size) {
    if (id != _idTrackEntry || size < 0) return;
    final t = _MkvTrack();
    _eachChild(buf, body, body + size, (cid, cbody, csize) {
      if (csize < 0) return;
      switch (cid) {
        case 0xD7:
          t.number = _bufUint(buf, cbody, csize);
        case 0x83:
          t.type = _bufUint(buf, cbody, csize);
        case 0x88:
          t.flagDefault = _bufUint(buf, cbody, csize) != 0;
        case 0xB9:
          t.flagEnabled = _bufUint(buf, cbody, csize) != 0;
        case 0x86:
          t.codec = _bufString(buf, cbody, csize);
        case 0x63A2:
          t.codecPrivate =
              Uint8List.fromList(Uint8List.sublistView(buf, cbody, cbody + csize));
        case 0x23E383:
          t.defaultDurationNs = _bufUint(buf, cbody, csize);
        case 0x22B59C:
          t.language = _bufString(buf, cbody, csize);
        case 0x56AA:
          t.codecDelayNs = _bufUint(buf, cbody, csize);
        case 0x41E4: // BlockAdditionMapping（杜比视界 dvcC 在这里）
          String? addName;
          Uint8List? addExtra;
          _eachChild(buf, cbody, cbody + csize, (aid, abody, asize) {
            if (asize < 0) return;
            if (aid == 0x41A4) {
              addName = _bufString(buf, abody, asize);
            } else if (aid == 0x41ED) {
              addExtra = Uint8List.fromList(
                  Uint8List.sublistView(buf, abody, abody + asize));
            }
          });
          if (addExtra != null &&
              addExtra!.length >= 5 &&
              (addName == null ||
                  addName!.toLowerCase().contains('dvc') ||
                  addName!.toLowerCase().contains('dovi') ||
                  addName!.toLowerCase().contains('dolby'))) {
            t.dvConfig = addExtra;
          }
        case 0xE0: // Video
          _eachChild(buf, cbody, cbody + csize, (vid, vbody, vsize) {
            if (vsize < 0) return;
            if (vid == 0xB0) t.width = _bufUint(buf, vbody, vsize);
            if (vid == 0xBA) t.height = _bufUint(buf, vbody, vsize);
            if (vid == 0x54B0) t.displayWidth = _bufUint(buf, vbody, vsize);
            if (vid == 0x54BA) t.displayHeight = _bufUint(buf, vbody, vsize);
            if (vid == 0x55B0) {
              // Colour
              _eachChild(buf, vbody, vbody + vsize, (cid2, cbody2, csize2) {
                if (csize2 >= 0 && cid2 == 0x55BA) {
                  t.colourTransfer = _bufUint(buf, cbody2, csize2);
                }
              });
            }
          });
        case 0xE1: // Audio
          _eachChild(buf, cbody, cbody + csize, (aid, abody, asize) {
            if (asize < 0) return;
            if (aid == 0xB5) t.sampleRate = _bufFloat(buf, abody, asize);
            if (aid == 0x9F) t.channels = _bufUint(buf, abody, asize);
          });
        case 0x6D80: // ContentEncodings
          _eachChild(buf, cbody, cbody + csize, (eid, ebody, esize) {
            if (eid != 0x6240 || esize < 0) return;
            _eachChild(buf, ebody, ebody + esize, (fid, fbody, fsize) {
              // ContentEncodingType 0 = 压缩（zlib 等），不支持。
              if (fid == 0x4254 && fsize >= 0 &&
                  _bufUint(buf, fbody, fsize) == 0) {
                t.compressed = true;
              }
            });
          });
      }
    });
    tracks.add(t);
  });
  return tracks;
}

List<_Cue> _parseCues(Uint8List buf) {
  final cues = <_Cue>[];
  _eachChild(buf, 0, buf.length, (id, body, size) {
    if (id != _idCuePoint || size < 0) return;
    int? cueTime;
    final positions = <({int track, int clusterPos})>[];
    _eachChild(buf, body, body + size, (cid, cbody, csize) {
      if (csize < 0) return;
      if (cid == _idCueTime) {
        cueTime = _bufUint(buf, cbody, csize);
      } else if (cid == _idCueTrackPositions) {
        int? track;
        int? clusterPos;
        _eachChild(buf, cbody, cbody + csize, (did, dbody, dsize) {
          if (dsize < 0) return;
          if (did == _idCueTrack) track = _bufUint(buf, dbody, dsize);
          if (did == _idCueClusterPosition) {
            clusterPos = _bufUint(buf, dbody, dsize);
          }
        });
        if (clusterPos != null) {
          positions.add((track: track ?? -1, clusterPos: clusterPos!));
        }
      }
    });
    if (cueTime != null && positions.isNotEmpty) {
      cues.add(_Cue(cueTime!, positions));
    }
  });
  return cues;
}

String _friendlyVideoCodec(String codec) {
  if (codec.startsWith('V_VP9')) return 'VP9';
  if (codec.startsWith('V_AV1')) return 'AV1';
  if (codec.startsWith('V_MPEG2')) return 'MPEG-2';
  if (codec.startsWith('V_MPEG4')) return 'MPEG-4';
  if (codec.startsWith('V_MPEG1')) return 'MPEG-1';
  if (codec.startsWith('V_VC1') || codec.contains('WVC1')) return 'VC-1';
  if (codec.startsWith('V_THEORA')) return 'Theora';
  if (codec.startsWith('V_REAL')) return 'RealVideo';
  if (codec.startsWith('V_PRORES')) return 'ProRes';
  return codec;
}

String _friendlyAudioCodec(String codec) {
  if (codec.startsWith('A_DTS')) return 'DTS';
  if (codec.startsWith('A_TRUEHD')) return 'TrueHD';
  if (codec.startsWith('A_FLAC')) return 'FLAC';
  if (codec.startsWith('A_OPUS')) return 'Opus';
  if (codec.startsWith('A_VORBIS')) return 'Vorbis';
  if (codec.startsWith('A_PCM')) return 'PCM';
  if (codec.startsWith('A_MP3') || codec == 'A_MPEG/L3') return 'MP3';
  if (codec.startsWith('A_AAC')) return 'AAC';
  if (codec.startsWith('A_AC3')) return 'AC3';
  if (codec.startsWith('A_EAC3')) return 'EAC3';
  return codec.startsWith('A_') ? codec.substring(2) : codec;
}

/// 选视频轨（必须 H264/H265）与兼容音频轨（AAC/AC3/EAC3，可无）。
void _selectTracks(_MkvInfo info, List<_MkvTrack> tracks) {
  final videos = tracks.where((t) => t.type == 1).toList();
  if (videos.isEmpty) throw Exception('MKV 中没有视频轨');
  final compatible = videos
      .where((t) =>
          t.codec == 'V_MPEG4/ISO/AVC' || t.codec == 'V_MPEGH/ISO/HEVC')
      .toList();
  if (compatible.isEmpty) {
    final shown =
        videos.firstWhere((t) => t.flagDefault, orElse: () => videos.first);
    throw Exception(
        'MKV 视频编码为 ${_friendlyVideoCodec(shown.codec)}，iOS 无法硬解，无法播放');
  }
  // 双层杜比视界（P7）有 BL+EL 两条 HEVC 轨：选分辨率大的
  // 基础层，EL 轨不选（AVPlayer 不支持双层，EL 丢弃）。
  final hevcTracks =
      compatible.where((t) => t.codec == 'V_MPEGH/ISO/HEVC').toList();
  final video = hevcTracks.length > 1
      ? hevcTracks.reduce((a, b) =>
          (a.width * a.height) >= (b.width * b.height) ? a : b)
      : compatible.firstWhere((t) => t.flagDefault,
          orElse: () => compatible.first);
  if (video.compressed) {
    throw Exception('MKV 视频轨使用了内容压缩（zlib），暂不支持播放');
  }
  info.video = video;
  info.isHevc = video.codec == 'V_MPEGH/ISO/HEVC';
  if (video.width <= 0) video.width = video.displayWidth;
  if (video.height <= 0) video.height = video.displayHeight;
  if (video.width <= 0 || video.height <= 0) {
    // tkhd 占位尺寸，真实分辨率由 SPS 决定。
    video.width = 1280;
    video.height = 720;
  }
  final priv = video.codecPrivate;
  if (!info.isHevc) {
    if (priv.length >= 4 &&
        priv[0] == 0 &&
        priv[1] == 0 &&
        (priv[2] == 1 || (priv[2] == 0 && priv[3] == 1))) {
      info.videoConfig = _avcCFromAnnexB(priv);
    } else if (priv.length >= 7 && priv[0] == 1) {
      info.videoConfig = priv;
    } else {
      throw Exception('MKV 缺少 AVC 解码配置（avcC），无法播放');
    }
    info.nalLengthSize = (info.videoConfig[4] & 3) + 1;
  } else {
    if (priv.length >= 23 && priv[0] == 1) {
      info.videoConfig = priv;
    } else {
      throw Exception('MKV 缺少 HEVC 解码配置（hvcC），无法播放');
    }
    info.nalLengthSize =
        info.videoConfig.length > 25 ? (info.videoConfig[25] & 3) + 1 : 4;
  }

  // 杜比视界配置：dvcC 记录解析 profile/level/兼容层
  final dvCfg = video.dvConfig ??
      tracks
          .where((t) => t.type == 1 && t.dvConfig != null)
          .map((t) => t.dvConfig)
          .firstOrNull;
  if (info.isHevc && dvCfg != null && dvCfg.length >= 5) {
    info.dvProfile = dvCfg[2] >> 1;
    info.dvLevel = ((dvCfg[2] & 1) << 5) | (dvCfg[3] >> 3);
    info.dvCompat = dvCfg[4] >> 4;
    if (info.dvProfile == 5 || info.dvProfile == 8) {
      info.dvConfig = dvCfg;
    } else {
      // P7 双层等 AVPlayer 不支持：剥 RPU/EL，按 HDR10 基础层播
      info.stripRpu = true;
      _log('杜比视界 Profile ${info.dvProfile} 双层 iOS 不支持，'
          '按 HDR10 基础层播放（杜比视界不保留）');
    }
  }

  final audios =
      tracks.where((t) => t.type == 2 && t.flagEnabled).toList();
  // 兼容轨按默认轨优先排序，逐条试：默认轨压缩/缺采样率时
  // 退到下一条兼容轨，不因一条坏轨整片无声（如默认 DTS +
  // 备用 AAC 的双音轨文件，选 AAC 照常有声）。
  final compatAudio = audios
      .where((t) =>
          t.codec == 'A_AAC' || t.codec == 'A_AC3' || t.codec == 'A_EAC3')
      .toList()
    ..sort((a, b) =>
        (b.flagDefault ? 1 : 0).compareTo(a.flagDefault ? 1 : 0));
  for (final audio in compatAudio) {
    if (audio.compressed) {
      _log('音频轨 ${audio.codec} 使用了内容压缩，跳过该轨');
      continue;
    }
    if (audio.sampleRate <= 0) {
      _log('音频轨 ${audio.codec} 缺少采样率，跳过该轨');
      continue;
    }
    if (audio.channels <= 0) audio.channels = 2;
    info.audio = audio;
    break;
  }
  if (info.audio == null && audios.isNotEmpty) {
    // DTS/TrueHD/Opus/Vorbis/FLAC 等 AVPlayer 不支持：重封装
    // 只能无声输出。记下编码，播放页起播前自动切 MPV 内核
    // 直放原文件（libmpv 全解），不再静默无声。
    final shown =
        audios.firstWhere((t) => t.flagDefault, orElse: () => audios.first);
    info.droppedAudioCodec = _friendlyAudioCodec(shown.codec);
    _log('音轨编码 ${shown.codec} 与 iOS 不兼容，重封装无声，'
        '待播放页切 MPV 内核');
  }
  // 字幕轨/多音轨：重封装不带（只输出一条音轨、无字幕），
  // 记下条数，播放页起播前自动切 MPV 内核直放原文件，
  // 在 MPV 里列出全部音轨/字幕轨切换。
  final badgeAudio = info.audio ??
      (audios.isEmpty
          ? null
          : audios.firstWhere((t) => t.flagDefault,
              orElse: () => audios.first));
  if (badgeAudio != null) {
    info.badgeAudioCodec = _friendlyAudioCodec(badgeAudio.codec);
    info.badgeChannels = badgeAudio.channels;
  }
  info.audioTrackCount = audios.length;
  info.subtitleTrackCount =
      tracks.where((t) => t.type == 17 && t.flagEnabled).length;
  if (info.subtitleTrackCount > 0 || info.audioTrackCount > 1) {
    _log('多轨文件：音轨 ${info.audioTrackCount} 条、'
        '字幕轨 ${info.subtitleTrackCount} 条，待播放页切 MPV 内核');
  }
}

/// 用 Cues 建分段表；Cues 不可用返回 null（走 Cluster 扫描）。
List<_SegInfo>? _segmentsFromCues(_MkvInfo info, List<_Cue> cues) {
  if (cues.isEmpty) return null;
  final points = <({double time, int offset})>[];
  for (final cue in cues) {
    final chosen = cue.positions.firstWhere(
        (p) => p.track == info.video.number,
        orElse: () => cue.positions.first);
    final offset = info.segStart + chosen.clusterPos;
    if (offset < info.segStart || offset >= info.segEnd) continue;
    points.add((time: cue.timeTicks * info.tickSec, offset: offset));
  }
  if (points.isEmpty) return null;
  points.sort((a, b) => a.time.compareTo(b.time));
  final bounds = <({double time, int offset})>[];
  for (final p in points) {
    if (bounds.isEmpty) {
      bounds.add(p);
    } else if (p.time - bounds.last.time >= 6.0 && p.offset > bounds.last.offset) {
      bounds.add(p);
    }
  }
  final duration = info.durationSec;
  // 只有一个 cue 且片长很长：Cues 不可信，改走 Cluster 扫描。
  if (bounds.length == 1 && duration != null && duration - bounds.first.time > 20) {
    return null;
  }
  return _boundsToSegs(info, bounds);
}

List<_SegInfo> _boundsToSegs(
    _MkvInfo info, List<({double time, int offset})> bounds) {
  final segs = <_SegInfo>[];
  for (var i = 0; i < bounds.length; i++) {
    final start = bounds[i].time;
    double end;
    if (i + 1 < bounds.length) {
      end = bounds[i + 1].time;
    } else if (info.durationSec != null && info.durationSec! > start) {
      end = info.durationSec!;
    } else {
      end = start + (segs.isNotEmpty ? segs.last.duration : 6.0);
    }
    final byteEnd =
        i + 1 < bounds.length ? bounds[i + 1].offset : info.segEnd;
    if (byteEnd <= bounds[i].offset) continue;
    segs.add(_SegInfo(start, end, bounds[i].offset, byteEnd));
  }
  return segs;
}

/// 无 Cues：扫描 Cluster 头（小读，只读头不下载体）建索引。
Future<List<_SegInfo>> _segmentsFromClusters(_Reader reader, _MkvInfo info,
    List<({int offset, int size})> known, int? firstCluster) async {
  var clusters = known;
  if (clusters.length < 2) {
    // 之前因 SeekHead 提前停了扫描，从第一个 Cluster 继续走完。
    clusters = [];
    var pos = firstCluster ?? info.segStart;
    var guard = 0;
    while (pos < info.segEnd && guard++ < 30000) {
      _EbmlHeader hdr;
      try {
        hdr = await _readHeaderAt(reader, pos, info.segEnd);
      } catch (_) {
        break;
      }
      final body = pos + hdr.headerLen;
      if (hdr.id == _idCluster) {
        if (hdr.size < 0) {
          final end = await _scanUnknownClusterEnd(reader, body, info.segEnd);
          clusters.add((offset: pos, size: end - pos));
          pos = end;
        } else {
          clusters.add((offset: pos, size: hdr.headerLen + hdr.size));
          pos = body + hdr.size;
        }
        if (clusters.length >= 20000) break;
        continue;
      }
      if (hdr.size < 0) break;
      pos = body + hdr.size;
    }
  }
  if (clusters.isEmpty) throw Exception('MKV 中未找到 Cluster 数据');
  // 读每个 Cluster 的 Timestamp（一次小读 64 字节，头+首子元素通常够）。
  final timed = <({double time, int offset})>[];
  double? prevTime;
  for (final cluster in clusters) {
    double? ts;
    try {
      final head = await reader.readSmall(
          cluster.offset, math.min(64, info.segEnd - cluster.offset));
      final hdr = _parseEbmlHeader(head, 0, head.length);
      var p = hdr.headerLen;
      for (var i = 0; i < 8 && p < head.length; i++) {
        final child = _parseEbmlHeader(head, p, head.length);
        final cbody = p + child.headerLen;
        if (child.id == _idTimestamp && child.size >= 0 &&
            cbody + child.size <= head.length) {
          ts = _bufUint(head, cbody, child.size) * info.tickSec;
          break;
        }
        if (child.id == _idSimpleBlock || child.id == _idBlockGroup) break;
        if (child.size < 0) break;
        p = cbody + child.size;
      }
    } catch (_) {
      ts = null;
    }
    if (ts == null || (prevTime != null && ts < prevTime)) {
      // 时间戳缺失/乱序：按字节比例或上一段 +5 秒估算。
      if (info.durationSec != null && info.segEnd > info.segStart) {
        ts = info.durationSec! *
            (cluster.offset - info.segStart) /
            (info.segEnd - info.segStart);
      } else {
        ts = (prevTime ?? 0) + 5.0;
      }
      if (prevTime != null && ts < prevTime) ts = prevTime;
    }
    prevTime = ts;
    timed.add((time: ts, offset: cluster.offset));
  }
  final bounds = <({double time, int offset})>[];
  for (final c in timed) {
    if (bounds.isEmpty ||
        (c.time - bounds.last.time >= 6.0 && c.offset > bounds.last.offset)) {
      bounds.add(c);
    }
  }
  return _boundsToSegs(info, bounds);
}

/// unknown size Cluster：逐个跳子元素头，找到下一个 Segment 级元素为止。
Future<int> _scanUnknownClusterEnd(
    _Reader reader, int bodyStart, int limit) async {
  var pos = bodyStart;
  var guard = 0;
  while (pos < limit && guard++ < 200000) {
    _EbmlHeader hdr;
    try {
      hdr = await _readHeaderAt(reader, pos, limit);
    } catch (_) {
      return limit;
    }
    if (hdr.id == _idCluster ||
        hdr.id == _idCues ||
        hdr.id == _idInfo ||
        hdr.id == _idTracks ||
        hdr.id == _idSeekHead) {
      return pos;
    }
    if (hdr.size < 0) return limit;
    pos += hdr.headerLen + hdr.size;
  }
  return limit;
}

String _mkvPlaylist(List<_SegInfo> segs) {
  final target =
      segs.map((s) => s.duration).reduce(math.max).ceil();
  final b = StringBuffer()
    ..writeln('#EXTM3U')
    ..writeln('#EXT-X-VERSION:7')
    ..writeln('#EXT-X-TARGETDURATION:$target')
    ..writeln('#EXT-X-MEDIA-SEQUENCE:0')
    ..writeln('#EXT-X-PLAYLIST-TYPE:VOD')
    ..writeln('#EXT-X-INDEPENDENT-SEGMENTS')
    ..writeln('#EXT-X-MAP:URI="init.mp4"');
  for (var i = 0; i < segs.length; i++) {
    b.writeln('#EXTINF:${segs[i].duration.toStringAsFixed(3)},');
    b.writeln('seg$i.m4s');
  }
  b.writeln('#EXT-X-ENDLIST');
  return b.toString();
}

/// 杜比视界 master 清单：AVPlayer 靠 CODECS=dvh1.pp.ll +
/// VIDEO-RANGE 信令点亮 DV，只给 media 清单可能按 SDR 播。
String _mkvMasterPlaylist(_MkvInfo info, int fileBytes, double durSec) {
  final pp = info.dvProfile.toString().padLeft(2, '0');
  final ll = info.dvLevel.toString().padLeft(2, '0');
  final audioCodec = switch (info.audio?.codec) {
    'A_AAC' => 'mp4a.40.2',
    'A_AC3' => 'ac-3',
    'A_EAC3' => 'ec-3',
    _ => '',
  };
  final range = switch (info.dvCompat) {
    4 => 'HLG',
    2 => 'SDR',
    _ => 'PQ',
  };
  final bw = durSec > 0 ? (fileBytes * 8 / durSec).round() : 20000000;
  final fps = info.frameDurSec > 0 ? 1 / info.frameDurSec : 24;
  return '#EXTM3U\n'
      '#EXT-X-VERSION:7\n'
      '#EXT-X-INDEPENDENT-SEGMENTS\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=$bw,'
      'CODECS="dvh1.$pp.$ll${audioCodec.isEmpty ? '' : ',$audioCodec'}",'
      'RESOLUTION=${info.video.width}x${info.video.height},'
      'FRAME-RATE=${fps.toStringAsFixed(3)},VIDEO-RANGE=$range\n'
      'media.m3u8\n';
}

/// 首段 sample 里是否有杜比视界 RPU（HEVC NAL type 62）。
bool _hasRpu(List<_Sample> samples) {
  for (final sample in samples.take(30)) {
    final d = sample.data;
    var pos = 0;
    while (pos + 4 < d.length) {
      final len = (d[pos] << 24) | (d[pos + 1] << 16) | (d[pos + 2] << 8) | d[pos + 3];
      if (len <= 0 || pos + 4 + len > d.length) break;
      if (((d[pos + 4] >> 1) & 0x3F) == 62) return true;
      pos += 4 + len;
    }
  }
  return false;
}

/// 剥杜比视界 RPU（NAL 62）与增强层（layer_id!=0）NAL，
/// P7 双层降 HDR10 基础层时用，其余 NAL 原样保留。
Uint8List _stripDvNals(Uint8List data) {
  final out = BytesBuilder(copy: false);
  var pos = 0;
  while (pos + 4 <= data.length) {
    final len =
        (data[pos] << 24) | (data[pos + 1] << 16) | (data[pos + 2] << 8) | data[pos + 3];
    if (len <= 0 || pos + 4 + len > data.length) return data;
    final nalType = (data[pos + 4] >> 1) & 0x3F;
    final layerId = len >= 2 ? ((data[pos + 4] & 1) << 5) | (data[pos + 5] >> 3) : 0;
    if (nalType != 62 && layerId == 0) {
      out.add(Uint8List.sublistView(data, pos, pos + 4 + len));
    }
    pos += 4 + len;
  }
  return out.length == 0 ? data : out.toBytes();
}

// ---------------------------------------------------------------------------
// MKV 段内 sample 收集
// ---------------------------------------------------------------------------

class _Sample {
  final double ptsSec;
  final bool keyframe;
  final Uint8List data;
  const _Sample(this.ptsSec, this.keyframe, this.data);
}

/// 读段字节范围并解析其中全部 Cluster 的 Block，
/// 返回 (视频 samples, 音频 samples)，均为解码序。
/// 不做 PTS 窗口过滤：字节范围本身就是解码序划分，每帧只出现一次，
/// 边界 B 帧/音频不会丢也不会重复，时间轴靠 tfdt 绝对对齐。
Future<(List<_Sample>, List<_Sample>)> _collectSamples(
    _Reader reader, _MkvInfo info, _SegInfo seg) async {
  final len = seg.byteEnd - seg.byteStart;
  if (len > 512 * 1024 * 1024) {
    throw Exception('单个分段过大（${len ~/ (1024 * 1024)}MB），无法重封装');
  }
  final buf = await reader.read(seg.byteStart, len);
  final video = <_Sample>[];
  final audio = <_Sample>[];
  var clusterTsSec = seg.startSec;
  var pos = 0;
  while (pos < buf.length) {
    _EbmlHeader hdr;
    try {
      hdr = _parseEbmlHeader(buf, pos, buf.length);
    } catch (_) {
      break;
    }
    final body = pos + hdr.headerLen;
    if (hdr.id == _idCluster) {
      pos = body; // 进入 Cluster，子元素平铺遍历
      continue;
    }
    if (hdr.size < 0) break;
    final end = math.min(body + hdr.size, buf.length);
    if (hdr.id == _idTimestamp) {
      clusterTsSec = _bufUint(buf, body, hdr.size) * info.tickSec;
    } else if (hdr.id == _idSimpleBlock) {
      _parseBlock(buf, body, end, clusterTsSec, info, video, audio,
          keyframeFromFlag: true);
    } else if (hdr.id == _idBlockGroup) {
      int? blockStart;
      int? blockEnd;
      var hasReference = false;
      _eachChild(buf, body, end, (cid, cbody, csize) {
        if (csize < 0) return;
        if (cid == _idBlock) {
          blockStart = cbody;
          blockEnd = math.min(cbody + csize, buf.length);
        } else if (cid == _idReferenceBlock) {
          hasReference = true;
        }
      });
      if (blockStart != null) {
        _parseBlock(buf, blockStart!, blockEnd!, clusterTsSec, info, video,
            audio,
            keyframeFromFlag: false, blockGroupKey: !hasReference);
      }
    }
    // 其他元素（Cues/SeekHead/Void 等）按 size 跳过。
    if (body + hdr.size > buf.length) break;
    pos = body + hdr.size;
    if (video.length + audio.length > 400000) break;
  }
  return (video, audio);
}

/// 解析一个 Block（含 lace 解包），把选中轨的帧追加到列表。
void _parseBlock(Uint8List buf, int start, int end, double clusterTsSec,
    _MkvInfo info, List<_Sample> video, List<_Sample> audio,
    {required bool keyframeFromFlag, bool blockGroupKey = false}) {
  var pos = start;
  if (pos >= end) return;
  final trackLen = _vintLength(buf[pos], 8);
  if (pos + trackLen + 3 > end) return;
  final trackNumber =
      _bufUint(buf, pos, trackLen) & ((1 << (7 * trackLen)) - 1);
  pos += trackLen;
  final relTicks = _bufInt(buf, pos, 2);
  pos += 2;
  final flags = buf[pos];
  pos += 1;
  final keyframe = keyframeFromFlag ? (flags & 0x80) != 0 : blockGroupKey;
  final lacing = (flags >> 1) & 3;

  final isVideo = trackNumber == info.video.number;
  final isAudio = info.audio != null && trackNumber == info.audio!.number;
  if (!isVideo && !isAudio) return;

  final frames = <Uint8List>[];
  if (lacing == 0) {
    frames.add(Uint8List.sublistView(buf, pos, end));
  } else {
    if (pos >= end) return;
    final count = buf[pos] + 1;
    pos += 1;
    final sizes = <int>[];
    try {
      if (lacing == 1) {
        // Xiph lacing
        for (var i = 0; i < count - 1; i++) {
          var sz = 0;
          while (pos < end) {
            final v = buf[pos++];
            sz += v;
            if (v < 255) break;
          }
          sizes.add(sz);
        }
      } else if (lacing == 3) {
        // EBML lacing：首帧 unsigned vint，其余 signed vint 差分。
        final first = _readSizeVint(buf, pos, end);
        sizes.add(first.$1);
        pos = first.$2;
        var prev = first.$1;
        for (var i = 0; i < count - 2; i++) {
          final raw = _readSizeVint(buf, pos, end);
          final vintLen = raw.$2 - pos;
          final delta = raw.$1 - ((1 << (7 * vintLen - 1)) - 1);
          pos = raw.$2;
          prev += delta;
          sizes.add(prev);
        }
      } else {
        // Fixed lacing
        final each = (end - pos) ~/ count;
        for (var i = 0; i < count - 1; i++) {
          sizes.add(each);
        }
      }
    } catch (_) {
      return;
    }
    var used = 0;
    for (final sz in sizes) {
      used += sz;
    }
    sizes.add(end - pos - used);
    for (final sz in sizes) {
      if (sz < 0 || pos + sz > end) return;
      frames.add(Uint8List.sublistView(buf, pos, pos + sz));
      pos += sz;
    }
  }

  var pts = clusterTsSec + relTicks * info.tickSec;
  if (isAudio && info.audio!.codecDelayNs > 0) {
    pts -= info.audio!.codecDelayNs / 1e9;
  }
  final frameDur = isVideo
      ? info.frameDurSec
      : _audioFrameSamples(info.audio!) / info.audio!.sampleRate;
  for (var i = 0; i < frames.length; i++) {
    var data = frames[i];
    if (isVideo && info.nalLengthSize != 4) {
      data = _convertNalLength(data, info.nalLengthSize);
    }
    if (isVideo && info.stripRpu) {
      data = _stripDvNals(data);
    }
    final sample = _Sample(pts + i * frameDur, keyframe, data);
    if (isVideo) {
      video.add(sample);
    } else {
      audio.add(sample);
    }
  }
}

/// 读 size vint（去标记位），返回 (值, 新偏移)。
(int, int) _readSizeVint(Uint8List buf, int pos, int end) {
  if (pos >= end) throw const FormatException('vint eof');
  final len = _vintLength(buf[pos], 8);
  if (pos + len > end) throw const FormatException('vint truncated');
  final value = _bufUint(buf, pos, len) & ((1 << (7 * len)) - 1);
  return (value, pos + len);
}

/// NAL 长度前缀转 4 字节（avcC/hvcC 里 lengthSize 不是 4 的少见情况）。
Uint8List _convertNalLength(Uint8List data, int lengthSize) {
  final out = BytesBuilder(copy: false);
  var pos = 0;
  while (pos + lengthSize <= data.length) {
    final nalLen = _bufUint(data, pos, lengthSize);
    pos += lengthSize;
    if (nalLen < 0 || pos + nalLen > data.length) {
      return data; // 结构异常，原样返回
    }
    out.add(_u32(nalLen));
    out.add(Uint8List.sublistView(data, pos, pos + nalLen));
    pos += nalLen;
  }
  return out.toBytes();
}

int _audioFrameSamples(_MkvTrack audio) =>
    audio.codec == 'A_AAC' ? 1024 : 1536;

double? _estimateFrameDur(List<_Sample> video) {
  if (video.length < 3) return null;
  final pts = video.map((s) => s.ptsSec).toList()..sort();
  final diffs = <double>[];
  for (var i = 1; i < pts.length; i++) {
    final d = pts[i] - pts[i - 1];
    if (d > 0.001 && d < 1) diffs.add(d);
  }
  if (diffs.isEmpty) return null;
  diffs.sort();
  return diffs[diffs.length ~/ 2];
}

/// B 帧重排偏移（90000 timescale 的 tick）：DTS 按 PTS 排序赋值时
/// 需要整体平移多少才能让 composition offset 全部 >= 0。
int _reorderShiftTicks(List<_Sample> video, double baseSec) {
  final ptsTicks =
      video.map((s) => ((s.ptsSec - baseSec) * 90000).round()).toList();
  final sorted = List<int>.from(ptsTicks)..sort();
  var shift = 0;
  for (var i = 0; i < ptsTicks.length; i++) {
    shift = math.max(shift, sorted[i] - ptsTicks[i]);
  }
  return shift;
}

/// 段生成（带缓存 + 在途去重，AVPlayer 重复/并发请求不重复解析）。
Future<Uint8List> _segmentBytes(_Session session, int index) {
  final cached = session._segCache.remove(index);
  if (cached != null) {
    session._segCache[index] = cached;
    return Future.value(cached);
  }
  final inflight = session._segInflight[index];
  if (inflight != null) return inflight;
  final future = () async {
    final info = session.mkv!;
    final samples =
        await _collectSamples(session.reader, info, session.segs[index]);
    if (samples.$1.isEmpty) {
      throw Exception('第 ${index + 1} 段未找到视频帧');
    }
    final bytes =
        _buildMediaSegment(info, index + 1, samples.$1, samples.$2);
    session._segCache[index] = bytes;
    session._segCacheBytes += bytes.length;
    while (session._segCache.length > 6 ||
        session._segCacheBytes > 64 * 1024 * 1024) {
      final oldest = session._segCache.keys.first;
      if (oldest == index) break;
      session._segCacheBytes -= session._segCache.remove(oldest)!.length;
    }
    return bytes;
  }().whenComplete(() => session._segInflight.remove(index));
  session._segInflight[index] = future;
  return future;
}

// ---------------------------------------------------------------------------
// fMP4 box 构建
// ---------------------------------------------------------------------------

Uint8List _u16(int v) =>
    Uint8List(2)..buffer.asByteData().setUint16(0, v & 0xFFFF);
Uint8List _u32(int v) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, v & 0xFFFFFFFF);
Uint8List _u64(int v) =>
    Uint8List(8)..buffer.asByteData().setUint64(0, v);
Uint8List _i32(int v) =>
    Uint8List(4)..buffer.asByteData().setInt32(0, v);

Uint8List _box(String type, List<Uint8List> parts) {
  var payloadLen = 0;
  for (final p in parts) {
    payloadLen += p.length;
  }
  final out = BytesBuilder(copy: false)
    ..add(_u32(8 + payloadLen))
    ..add(Uint8List.fromList(type.codeUnits));
  for (final p in parts) {
    out.add(p);
  }
  return out.toBytes();
}

Uint8List _fullBox(String type, int version, int flags, List<Uint8List> parts) {
  return _box(type, [
    Uint8List.fromList(
        [version, (flags >> 16) & 0xFF, (flags >> 8) & 0xFF, flags & 0xFF]),
    ...parts,
  ]);
}

final _matrix = () {
  final b = BytesBuilder(copy: false);
  for (final v in [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000]) {
    b.add(_u32(v));
  }
  return b.toBytes();
}();

int _langPack(String lang) {
  final l = lang.length == 3 ? lang.toLowerCase() : 'und';
  var v = 0;
  for (final c in l.codeUnits) {
    v = (v << 5) | (c - 0x60);
  }
  return v & 0x7FFF;
}

Uint8List _buildInit(_MkvInfo info, double durationSec) {
  final ftyp = _box('ftyp', [
    Uint8List.fromList('isom'.codeUnits),
    _u32(0x200),
    Uint8List.fromList(
        ('isomiso6${info.isHevc ? 'hvc1' : 'avc1'}mp41'
                '${info.keepDolbyVision ? 'dby1' : ''}')
            .codeUnits),
  ]);
  final mvhd = _fullBox('mvhd', 0, 0, [
    _u32(0), _u32(0), _u32(1000), _u32((durationSec * 1000).round()),
    _u32(0x10000), // rate 1.0
    _u16(0x100), _u16(0), // volume 1.0 + reserved
    Uint8List(8),
    _matrix,
    Uint8List(24),
    _u32(info.audio == null ? 2 : 3),
  ]);

  Uint8List trak(int trackId, int timescale, String handler, String name,
      Uint8List mediaHeader, Uint8List sampleEntry,
      {int width = 0, int height = 0, int volume = 0}) {
    final tkhd = _fullBox('tkhd', 0, 3, [
      _u32(0), _u32(0), _u32(trackId), _u32(0),
      _u32((durationSec * 1000).round()),
      Uint8List(8),
      _u16(0), _u16(0), _u16(volume), _u16(0),
      _matrix,
      _u32(width << 16), _u32(height << 16),
    ]);
    final mdhd = _fullBox('mdhd', 0, 0, [
      _u32(0), _u32(0), _u32(timescale),
      _u32((durationSec * timescale).round()),
      _u16(_langPack(trackId == 2 ? info.audio!.language : 'und')),
      _u16(0),
    ]);
    final hdlr = _fullBox('hdlr', 0, 0, [
      _u32(0),
      Uint8List.fromList(handler.codeUnits),
      Uint8List(12),
      Uint8List.fromList(name.codeUnits),
      Uint8List(1),
    ]);
    final dinf = _box('dinf', [
      _fullBox('dref', 0, 0, [
        _u32(1),
        _fullBox('url ', 0, 1, const []),
      ]),
    ]);
    final stbl = _box('stbl', [
      _fullBox('stsd', 0, 0, [_u32(1), sampleEntry]),
      _fullBox('stts', 0, 0, [_u32(0)]),
      _fullBox('stsc', 0, 0, [_u32(0)]),
      _fullBox('stsz', 0, 0, [_u32(0), _u32(0)]),
      _fullBox('stco', 0, 0, [_u32(0)]),
    ]);
    final minf = _box('minf', [mediaHeader, dinf, stbl]);
    final mdia = _box('mdia', [mdhd, hdlr, minf]);
    return _box('trak', [tkhd, mdia]);
  }

  // Profile 5 无 HDR10 兼容层必须 dvh1；Profile 8 用 hvc1+dvcC，
  // 非 DV 设备还能按 HDR10/HLG/SDR 基础层播。
  final videoEntryType = !info.isHevc
      ? 'avc1'
      : (info.keepDolbyVision && info.dvProfile == 5 ? 'dvh1' : 'hvc1');
  final videoEntry = _box(videoEntryType, [
    Uint8List(6), _u16(1), // reserved + data_reference_index
    Uint8List(16),
    _u16(info.video.width), _u16(info.video.height),
    _u32(0x480000), _u32(0x480000), // 72 dpi
    _u32(0), _u16(1), // reserved + frame_count
    Uint8List(32), // compressorname
    _u16(0x18), _u16(0xFFFF), // depth + pre_defined
    _box(info.isHevc ? 'hvcC' : 'avcC', [info.videoConfig]),
    if (info.keepDolbyVision) _box('dvcC', [info.dvConfig!]),
    if (info.keepDolbyVision && info.dvProfile == 8)
      _box('colr', [
        Uint8List.fromList('nclx'.codeUnits),
        _u16(info.dvCompat == 2 ? 1 : 9),
        _u16(switch (info.dvCompat) { 4 => 18, 2 => 13, _ => 16 }),
        _u16(info.dvCompat == 2 ? 1 : 9),
        Uint8List.fromList([0]),
      ]),
  ]);
  final vmhd = _fullBox('vmhd', 0, 1, [_u16(0), _u16(0), _u16(0), _u16(0)]);
  final traks = <Uint8List>[
    trak(1, 90000, 'vide', 'VideoHandler', vmhd, videoEntry,
        width: info.video.width, height: info.video.height),
  ];
  final trexes = <Uint8List>[
    _fullBox('trex', 0, 0, [_u32(1), _u32(1), _u32(0), _u32(0), _u32(0)]),
  ];
  if (info.audio != null) {
    final audio = info.audio!;
    final rate = audio.sampleRate.round();
    final entryType = audio.codec == 'A_AAC'
        ? 'mp4a'
        : (audio.codec == 'A_AC3' ? 'ac-3' : 'ec-3');
    final audioEntry = _box(entryType, [
      Uint8List(6), _u16(1),
      Uint8List(8),
      _u16(audio.channels), _u16(16),
      _u16(0), _u16(0),
      // 16.16 定点采样率装不下 >65535，mdhd timescale 才是准的。
      _u32(math.min(rate, 65535) << 16),
      info.audioConfigBox!,
    ]);
    final smhd = _fullBox('smhd', 0, 0, [_u16(0), _u16(0)]);
    traks.add(trak(2, rate, 'soun', 'SoundHandler', smhd, audioEntry,
        volume: 0x100));
    trexes.add(
        _fullBox('trex', 0, 0, [_u32(2), _u32(1), _u32(0), _u32(0), _u32(0)]));
  }
  final moov = _box('moov', [mvhd, ...traks, _box('mvex', trexes)]);
  return Uint8List.fromList([...ftyp, ...moov]);
}

/// 生成一个 media segment：styp + moof + mdat。
/// 视频 timescale 90000，DTS 用「PTS 排序赋值」估计，cto >= 0；
/// 音频 timescale = 采样率，DTS = PTS。tfdt 与绝对时间轴对齐。
Uint8List _buildMediaSegment(_MkvInfo info, int sequence,
    List<_Sample> video, List<_Sample> audio) {
  final gTicks = (info.gSec * 90000).round();
  final ptsTicks =
      video.map((s) => ((s.ptsSec - info.baseSec) * 90000).round()).toList();
  final sorted = List<int>.from(ptsTicks)..sort();
  for (var i = 1; i < sorted.length; i++) {
    if (sorted[i] <= sorted[i - 1]) sorted[i] = sorted[i - 1] + 1;
  }
  var shift = 0;
  for (var i = 0; i < ptsTicks.length; i++) {
    shift = math.max(shift, sorted[i] - ptsTicks[i]);
  }
  var localG = gTicks;
  final dts = sorted.map((s) => s - shift + localG).toList();
  if (dts.first < 0) {
    // 病理情况（重排大于预估）：整体时间轴后移，cto 不变。
    final delta = -dts.first;
    for (var i = 0; i < dts.length; i++) {
      dts[i] += delta;
    }
    localG += delta;
  }
  final frameDurTicks = math.max(1, (info.frameDurSec * 90000).round());
  final videoEntries = <({int dur, int size, int flags, int cto})>[];
  for (var i = 0; i < video.length; i++) {
    final dur = i + 1 < video.length ? dts[i + 1] - dts[i] : frameDurTicks;
    videoEntries.add((
      dur: math.max(1, dur),
      size: video[i].data.length,
      flags: video[i].keyframe ? 0x02000000 : 0x01010000,
      cto: ptsTicks[i] + localG - dts[i],
    ));
  }

  // 音频：丢掉时间轴起点之前的帧（音频比视频早开始的零头）。
  var audioSamples = audio;
  int? audioTfdt;
  final audioEntries = <({int dur, int size, int flags, int cto})>[];
  if (info.audio != null && audio.isNotEmpty) {
    final rate = info.audio!.sampleRate.round();
    audioSamples = audio
        .where((s) => s.ptsSec - info.baseSec + info.gSec >= -0.001)
        .toList();
    if (audioSamples.isNotEmpty) {
      audioTfdt = math.max(
          0,
          ((audioSamples.first.ptsSec - info.baseSec + info.gSec) * rate)
              .round());
      for (final s in audioSamples) {
        var dur = _audioFrameSamples(info.audio!);
        if (info.audio!.codec == 'A_EAC3') {
          dur = _eac3FrameSamples(s.data) ?? dur;
        }
        audioEntries.add(
            (dur: dur, size: s.data.length, flags: 0x02000000, cto: 0));
      }
    }
  }

  Uint8List traf(int trackId, int tfdt,
      List<({int dur, int size, int flags, int cto})> entries) {
    final trunParts = <Uint8List>[_u32(entries.length), _i32(0)];
    for (final e in entries) {
      trunParts.add(_u32(e.dur));
      trunParts.add(_u32(e.size));
      trunParts.add(_u32(e.flags));
      trunParts.add(_u32(e.cto));
    }
    return _box('traf', [
      // tfhd flag 0x020000 = default-base-is-moof
      _fullBox('tfhd', 0, 0x020000, [_u32(trackId)]),
      _fullBox('tfdt', 1, 0, [_u64(tfdt)]),
      // trun flags: data-offset + duration + size + flags + cto
      _fullBox('trun', 0, 0x000F01, trunParts),
    ]);
  }

  final trafData = <({Uint8List traf, List<_Sample> samples})>[
    (traf: traf(1, dts.first, videoEntries), samples: video),
    if (audioTfdt != null)
      (traf: traf(2, audioTfdt!, audioEntries), samples: audioSamples),
  ];
  final mfhd = _fullBox('mfhd', 0, 0, [_u32(sequence)]);
  var moofLen = 8 + mfhd.length;
  for (final td in trafData) {
    moofLen += td.traf.length;
  }
  // data-offset 以 moof 起点为基准（default-base-is-moof），不含 styp。
  var offset = moofLen + 8; // + mdat 头
  final trafBytes = <Uint8List>[];
  for (final td in trafData) {
    final bytes = Uint8List.fromList(td.traf);
    // traf 内 data-offset 字段位置：traf头8 + tfhd16 + tfdt20 + trun头8
    // + ver/flags4 + count4 = 60。
    bytes.buffer.asByteData().setInt32(60, offset);
    trafBytes.add(bytes);
    for (final s in td.samples) {
      offset += s.data.length;
    }
  }
  final styp = _box('styp', [
    Uint8List.fromList('msdh'.codeUnits),
    _u32(0),
    Uint8List.fromList('msdhmsix'.codeUnits),
  ]);
  final moof = _box('moof', [mfhd, ...trafBytes]);
  final mdatBuilder = BytesBuilder(copy: false);
  var mdatPayload = 0;
  for (final td in trafData) {
    for (final s in td.samples) {
      mdatBuilder.add(s.data);
      mdatPayload += s.data.length;
    }
  }
  final mdat = Uint8List.fromList([
    ..._u32(8 + mdatPayload),
    ...'mdat'.codeUnits,
    ...mdatBuilder.toBytes(),
  ]);
  return Uint8List.fromList([...styp, ...moof, ...mdat]);
}

/// 确定音频配置 box（esds/dac3/dec3）。AC3/EAC3 需要首个音频帧解析；
/// 解析失败则降级无声，绝不输出坏的 dac3/dec3。
Future<void> _finalizeAudioConfig(_Reader reader, _MkvInfo info,
    List<_SegInfo> segs, List<_Sample> firstSegAudio) async {
  final audio = info.audio;
  if (audio == null) return;
  try {
    if (audio.codec == 'A_AAC') {
      final asc = audio.codecPrivate.length >= 2
          ? audio.codecPrivate
          : _buildAsc(audio);
      info.audioConfigBox = _buildEsds(asc);
      return;
    }
    var frame = firstSegAudio.isNotEmpty ? firstSegAudio.first.data : null;
    if (frame == null) {
      for (var i = 1; i < math.min(3, segs.length) && frame == null; i++) {
        final samples = await _collectSamples(reader, info, segs[i]);
        if (samples.$2.isNotEmpty) frame = samples.$2.first.data;
      }
    }
    if (frame == null) {
      throw Exception('未找到音频帧');
    }
    info.audioConfigBox = audio.codec == 'A_AC3'
        ? _buildDac3(frame)
        : _buildDec3(frame, audio.sampleRate.round());
  } catch (e) {
    _log('音频配置生成失败（${audio.codec}），输出无声视频：$e');
    info.audio = null;
    info.audioConfigBox = null;
  }
}

/// AAC AudioSpecificConfig 缺失时按采样率/声道构造（AAC LC）。
Uint8List _buildAsc(_MkvTrack audio) {
  const rates = [
    96000, 88200, 64000, 48000, 44100, 32000,
    24000, 22050, 16000, 12000, 11025, 8000, 7350
  ];
  var index = 4; // 48000
  var bestDiff = 1 << 62;
  for (var i = 0; i < rates.length; i++) {
    final diff = (rates[i] - audio.sampleRate).abs().round();
    if (diff < bestDiff) {
      bestDiff = diff;
      index = i;
    }
  }
  final channels = math.min(audio.channels, 7);
  final value = (2 << 11) | (index << 7) | (channels << 3);
  return Uint8List.fromList([(value >> 8) & 0xFF, value & 0xFF]);
}

Uint8List _descriptor(int tag, Uint8List payload) {
  // 4 字节长度编码（0x80 填充），与 ffmpeg 输出一致，AVPlayer 认。
  final len = payload.length;
  final lenBytes = len < 128
      ? [0x80, 0x80, 0x80, len]
      : [0x80, 0x80, 0x80 | (len >> 7), len & 0x7F];
  return Uint8List.fromList([tag, ...lenBytes, ...payload]);
}

Uint8List _buildEsds(Uint8List asc) {
  final decoderConfig = _descriptor(
      0x04,
      Uint8List.fromList([
        0x40, // objectTypeIndication: AAC
        0x15, // streamType: audio
        0, 0, 0, // bufferSizeDB
        ..._u32(0), // maxBitrate
        ..._u32(0), // avgBitrate
        ..._descriptor(0x05, asc),
      ]));
  final es = _descriptor(
      0x03,
      Uint8List.fromList([
        ..._u16(2), // ES_ID
        0, // flags
        ...decoderConfig,
        ..._descriptor(0x06, Uint8List.fromList([0x02])),
      ]));
  return _fullBox('esds', 0, 0, [es]);
}

int _bits(Uint8List data, int pos, int count) {
  var v = 0;
  for (var i = 0; i < count; i++) {
    final p = pos + i;
    v = (v << 1) | ((data[p >> 3] >> (7 - (p & 7))) & 1);
  }
  return v;
}

/// AC3 dac3：从同步帧头解析 fscod/bsid/bsmod/acmod/lfeon/bit_rate_code。
Uint8List _buildDac3(Uint8List frame) {
  if (frame.length < 8 || frame[0] != 0x0B || frame[1] != 0x77) {
    throw Exception('AC3 帧头无效');
  }
  final fscod = frame[4] >> 6;
  final frmsizecod = frame[4] & 0x3F;
  final bsid = frame[5] >> 3;
  final bsmod = frame[5] & 7;
  final acmod = frame[6] >> 5;
  var p = 6 * 8 + 3; // acmod 之后
  if ((acmod & 1) != 0 && acmod != 1) p += 2; // cmixlev
  if ((acmod & 4) != 0) p += 2; // surmixlev
  if (acmod == 2) p += 2; // dsurmod
  final lfeon = _bits(frame, p, 1);
  final bits = (fscod << 22) |
      (bsid << 17) |
      (bsmod << 14) |
      (acmod << 11) |
      (lfeon << 10) |
      ((frmsizecod >> 1) << 5);
  return _box('dac3',
      [Uint8List.fromList([(bits >> 16) & 0xFF, (bits >> 8) & 0xFF, bits & 0xFF])]);
}

/// EAC3 每帧 sample 数（numblkscod 决定），解析失败返回 null。
int? _eac3FrameSamples(Uint8List frame) {
  if (frame.length < 6 || frame[0] != 0x0B || frame[1] != 0x77) return null;
  final fscod = _bits(frame, 32, 2);
  if (fscod == 3) return 1536; // 降低采样率模式固定 6 block
  const blocks = [1, 2, 3, 6];
  return blocks[_bits(frame, 34, 2)] * 256;
}

/// EAC3 dec3：单独立子流。data_rate 单位 kbps，
/// num_ind_sub 存的是「子流数 - 1」（与 ffmpeg 输出逐字节核对过）。
Uint8List _buildDec3(Uint8List frame, int sampleRate) {
  if (frame.length < 8 || frame[0] != 0x0B || frame[1] != 0x77) {
    throw Exception('EAC3 帧头无效');
  }
  final frameBytes = (_bits(frame, 21, 11) + 1) * 2;
  final fscod = _bits(frame, 32, 2);
  final acmod = _bits(frame, 36, 3);
  final lfeon = _bits(frame, 39, 1);
  final bsid = _bits(frame, 40, 5);
  final samples = _eac3FrameSamples(frame);
  if (samples == null || sampleRate <= 0) throw Exception('EAC3 帧头无效');
  final kbps = (frameBytes * 8 * sampleRate / samples / 1000).round();
  if (kbps <= 0 || kbps >= 8192) throw Exception('EAC3 码率异常');
  final bits = (kbps << 27) | // data_rate 13 bit
      (0 << 24) | // num_ind_sub = 1 个子流存 0
      (fscod << 22) |
      (bsid << 17) |
      (acmod << 9) |
      (lfeon << 8);
  // asvc/bsmod/reserved/num_dep_sub 均为 0。
  final bytes = Uint8List(5);
  var v = bits;
  for (var i = 4; i >= 0; i--) {
    bytes[i] = v & 0xFF;
    v >>= 8;
  }
  return _box('dec3', [bytes]);
}

/// codecPrivate 是 Annex-B SPS/PPS 时构造 avcC（少见但存在）。
Uint8List _avcCFromAnnexB(Uint8List data) {
  final spsList = <Uint8List>[];
  final ppsList = <Uint8List>[];
  var pos = 0;
  while (pos < data.length) {
    // 找 start code
    var start = -1;
    var codeLen = 0;
    for (var i = pos; i + 3 <= data.length; i++) {
      if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
        start = i;
        codeLen = 3;
        break;
      }
      if (i + 4 <= data.length &&
          data[i] == 0 &&
          data[i + 1] == 0 &&
          data[i + 2] == 0 &&
          data[i + 3] == 1) {
        start = i;
        codeLen = 4;
        break;
      }
    }
    if (start < 0) break;
    final nalStart = start + codeLen;
    var nalEnd = data.length;
    for (var i = nalStart; i + 3 <= data.length; i++) {
      if (data[i] == 0 && data[i + 1] == 0 &&
          (data[i + 2] == 1 ||
              (i + 4 <= data.length && data[i + 2] == 0 && data[i + 3] == 1))) {
        nalEnd = i;
        break;
      }
    }
    if (nalEnd > nalStart) {
      final nal = Uint8List.sublistView(data, nalStart, nalEnd);
      final type = nal[0] & 0x1F;
      if (type == 7) spsList.add(Uint8List.fromList(nal));
      if (type == 8) ppsList.add(Uint8List.fromList(nal));
    }
    pos = nalEnd;
  }
  if (spsList.isEmpty || ppsList.isEmpty || spsList.first.length < 4) {
    throw Exception('MKV 缺少 AVC 解码配置（avcC），无法播放');
  }
  final sps = spsList.first;
  final out = BytesBuilder(copy: false)
    ..add(Uint8List.fromList([1, sps[1], sps[2], sps[3], 0xFF]))
    ..add(Uint8List.fromList([0xE0 | spsList.length]));
  for (final s in spsList) {
    out.add(_u16(s.length));
    out.add(s);
  }
  out.add(Uint8List.fromList([ppsList.length]));
  for (final p in ppsList) {
    out.add(_u16(p.length));
    out.add(p);
  }
  return out.toBytes();
}

// ---------------------------------------------------------------------------
// TS / M2TS：PCR 定时长，BYTERANGE 切块，/raw 转发（m2ts 剥头）
// ---------------------------------------------------------------------------

Future<_Session> _buildTsSession(String url, _Reader reader) async {
  if (reader.length < 192 * 10) {
    throw Exception('文件太小，不是有效的 TS/M2TS');
  }
  final head = await reader.readSmall(0, 192 * 4);
  final isTs = head.length > 376 &&
      head[0] == 0x47 &&
      head[188] == 0x47 &&
      head[376] == 0x47;
  final isM2ts = head.length > 388 &&
      head[4] == 0x47 &&
      head[196] == 0x47 &&
      head[388] == 0x47;
  final int packetSize;
  if (isTs) {
    packetSize = 188;
  } else if (isM2ts) {
    packetSize = 192;
  } else {
    throw Exception('不是有效的 TS/M2TS 文件（同步字节不匹配）');
  }
  final totalPackets = reader.length ~/ packetSize;
  final virtualBytes = totalPackets * 188;

  // 首尾各扫 2MB 找 PCR 定时长。
  final scanLen = math.min(reader.length, 2 * 1024 * 1024);
  final headChunk = await reader.read(0, scanLen);
  final firstPcr = _findPcr(headChunk, packetSize, first: true);
  final tailStart =
      ((reader.length - scanLen) ~/ packetSize) * packetSize;
  final tailChunk = await reader.read(tailStart, reader.length - tailStart);
  final lastPcr = _findPcr(tailChunk, packetSize, first: false);
  if (firstPcr == null || lastPcr == null) {
    throw Exception('TS 中未找到 PCR，无法确定时长，无法重封装播放');
  }
  var duration = lastPcr - firstPcr;
  if (duration < 0) duration += (1 << 33) / 90000; // PCR 33 位回绕
  if (duration <= 0 || duration > 48 * 3600) {
    throw Exception('TS 时长异常（${duration.toStringAsFixed(1)} 秒），无法播放');
  }

  // ~4MB 一块（对齐包），EXTINF 按字节比例分摊 PCR 时长。
  const chunkPackets = (4 * 1024 * 1024) ~/ 188;
  final chunkBytes = chunkPackets * 188;
  final segCount = (virtualBytes + chunkBytes - 1) ~/ chunkBytes;
  final target = (duration * chunkBytes / virtualBytes).ceil();
  final b = StringBuffer()
    ..writeln('#EXTM3U')
    ..writeln('#EXT-X-VERSION:7')
    ..writeln('#EXT-X-TARGETDURATION:${math.max(1, target)}')
    ..writeln('#EXT-X-MEDIA-SEQUENCE:0')
    ..writeln('#EXT-X-PLAYLIST-TYPE:VOD');
  for (var i = 0; i < segCount; i++) {
    final offset = i * chunkBytes;
    final len = math.min(chunkBytes, virtualBytes - offset);
    final extinf = duration * len / virtualBytes;
    b.writeln('#EXTINF:${extinf.toStringAsFixed(3)},');
    b.writeln('#EXT-X-BYTERANGE:$len@$offset');
    b.writeln('raw.ts');
  }
  b.writeln('#EXT-X-ENDLIST');

  final session = _Session(url, reader)
    ..playlist = b.toString()
    ..packetSize = packetSize
    ..virtualTsBytes = virtualBytes;
  _log('${packetSize == 188 ? 'TS' : 'M2TS'} 就绪：时长约 '
      '${duration.toStringAsFixed(1)} 秒，$segCount 块');
  return session;
}

/// 在包对齐的 buffer 里找第一个/最后一个 PCR（秒，90000 时钟）。
double? _findPcr(Uint8List buf, int packetSize, {required bool first}) {
  final headerSkip = packetSize - 188;
  double? found;
  for (var off = 0; off + packetSize <= buf.length; off += packetSize) {
    final p = off + headerSkip;
    if (buf[p] != 0x47) continue;
    final adaptationControl = (buf[p + 3] >> 4) & 3;
    if (adaptationControl != 2 && adaptationControl != 3) continue;
    final adaptationLen = buf[p + 4];
    if (adaptationLen < 7) continue;
    if ((buf[p + 5] & 0x10) == 0) continue; // PCR_flag
    final base = (buf[p + 6] << 25) |
        (buf[p + 7] << 17) |
        (buf[p + 8] << 9) |
        (buf[p + 9] << 1) |
        (buf[p + 10] >> 7);
    found = base / 90000;
    if (first) return found;
  }
  return found;
}
