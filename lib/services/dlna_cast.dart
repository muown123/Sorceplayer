import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'hls_proxy.dart';

/// DLNA 投屏（纯 Dart，零新依赖）：SSDP 发现电视/盒子，
/// SOAP AVTransport 推流与控制，RenderingControl 调音量。
///
/// 平台说明：
/// - DLNA：iOS/Android/Windows 都能用（同一 Wi-Fi）。iOS 首次会弹
///   「本地网络」权限，必须允许，否则搜不到设备。
/// - AirPlay：video_player 的 AVPlayer 本身支持外部播放，但 Flutter
///   层没有 AVRoutePickerView 选设备入口；要原生选单需加平台插件，
///   未验证的插件会拖挂整包，本批不加。iPhone 可从控制中心镜像，
///   或用 DLNA 投到支持的电视（多数智能电视/盒子都支持）。
/// - Chromecast：需 Google Cast SDK 原生接入，纯 Dart 做不了；
///   带 Chromecast 的 Android TV 一般同时支持 DLNA，可走 DLNA。
///
/// 带 headers 的流（Referer/Cookie 防盗链）：电视直连原地址会被
/// 403，这里起一个局域网中继（随机 token 路径，只在投屏时开），
/// 电视连手机中继，中继带 headers 拉源站转发；HLS 清单里的
/// 分片/密钥/子清单地址一并改写走中继。本地文件同样经中继。
/// 中继只在同一局域网可达，token 防同网段别人乱连。
class CastDevice {
  final String name;
  final String location; // 设备描述 XML 地址
  final String avTransportUrl;
  final String? renderingUrl;
  final String model;
  const CastDevice({
    required this.name,
    required this.location,
    required this.avTransportUrl,
    this.renderingUrl,
    this.model = '',
  });
}

class CastException implements Exception {
  final String message;
  CastException(this.message);
  @override
  String toString() => message;
}

String _xmlEscape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

String? _tag(String xml, String name) {
  final m = RegExp('<$name[^>]*>([\\s\\S]*?)</$name>', caseSensitive: false)
      .firstMatch(xml);
  return m?.group(1)?.trim();
}

class DlnaCast {
  static final _client = http.Client();

  /// SSDP 发现：组播 M-SEARCH，多发几遍防丢包，收集 LOCATION 后
  /// 拉设备描述解析 AVTransport 控制地址。搜不到返回空列表。
  static Future<List<CastDevice>> discover(
      {Duration timeout = const Duration(seconds: 4)}) async {
    RawDatagramSocket? socket;
    final locations = <String>{};
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      final sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = socket!.receive();
        if (dg == null) return;
        final text = utf8.decode(dg.data, allowMalformed: true);
        for (final line in text.split('\r\n')) {
          if (line.toLowerCase().startsWith('location:')) {
            final loc = line.substring(9).trim();
            if (loc.startsWith('http')) locations.add(loc);
          }
        }
      });
      final targets = [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        'urn:schemas-upnp-org:service:AVTransport:1',
      ];
      final dest = InternetAddress('239.255.255.250');
      for (var round = 0; round < 3; round++) {
        for (final st in targets) {
          final msg = 'M-SEARCH * HTTP/1.1\r\n'
              'HOST: 239.255.255.250:1900\r\n'
              'MAN: "ssdp:discover"\r\n'
              'MX: 2\r\n'
              'ST: $st\r\n'
              'USER-AGENT: Sorce/1.0 UPnP/1.0\r\n\r\n';
          try {
            socket.send(utf8.encode(msg), dest, 1900);
          } catch (_) {}
        }
        await Future.delayed(const Duration(milliseconds: 700));
      }
      await Future.delayed(timeout - const Duration(milliseconds: 2100));
      await sub.cancel();
    } catch (e) {
      throw CastException('搜索设备失败：$e（检查 Wi-Fi 与本地网络权限）');
    } finally {
      socket?.close();
    }
    final devices = <CastDevice>[];
    await Future.wait(locations.map((loc) async {
      final d = await _describe(loc);
      if (d != null && !devices.any((x) => x.location == d.location)) {
        devices.add(d);
      }
    }));
    devices.sort((a, b) => a.name.compareTo(b.name));
    return devices;
  }

  static Future<CastDevice?> _describe(String location) async {
    try {
      final resp = await _client
          .get(Uri.parse(location))
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode != 200) return null;
      final xml = utf8.decode(resp.bodyBytes, allowMalformed: true);
      if (!xml.contains('AVTransport')) return null;
      final base = _tag(xml, 'URLBase') ?? location;
      String? controlOf(String service) {
        for (final m
            in RegExp(r'<service>([\s\S]*?)</service>', caseSensitive: false)
                .allMatches(xml)) {
          final block = m.group(1)!;
          if (!block.contains(service)) continue;
          final ctrl = _tag(block, 'controlURL');
          if (ctrl == null || ctrl.isEmpty) return null;
          return Uri.parse(base).resolve(ctrl).toString();
        }
        return null;
      }

      final av = controlOf('AVTransport');
      if (av == null) return null;
      return CastDevice(
        name: _tag(xml, 'friendlyName') ?? Uri.parse(location).host,
        location: location,
        avTransportUrl: av,
        renderingUrl: controlOf('RenderingControl'),
        model: _tag(xml, 'modelName') ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<String> _soap(CastDevice d, String service, String action,
      Map<String, String> args) async {
    final url = service == 'AVTransport' ? d.avTransportUrl : d.renderingUrl;
    if (url == null) throw CastException('该设备不支持 $service 控制');
    final body = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="urn:schemas-upnp-org:service:$service:1">'
        '${args.entries.map((e) => '<${e.key}>${_xmlEscape(e.value)}</${e.key}>').join()}'
        '</u:$action></s:Body></s:Envelope>';
    http.Response resp;
    try {
      resp = await _client
          .post(Uri.parse(url), headers: {
            'Content-Type': 'text/xml; charset="utf-8"',
            'SOAPACTION': '"urn:schemas-upnp-org:service:$service:1#$action"',
          }, body: body)
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      throw CastException('电视无响应（超时），确认同一 Wi-Fi 后重试');
    } catch (e) {
      throw CastException('连接电视失败：$e');
    }
    final text = utf8.decode(resp.bodyBytes, allowMalformed: true);
    if (resp.statusCode != 200) {
      final code = _tag(text, 'errorCode');
      final desc = _tag(text, 'errorDescription');
      throw CastException(
          '电视拒绝了请求${code != null ? '（错误 $code${desc != null ? ' $desc' : ''}）' : '（HTTP ${resp.statusCode}）'}'
          '，多半是不支持该格式（DLNA 对 m3u8/mkv 支持差，mp4 最稳）');
    }
    return text;
  }

  static String mimeOf(String url) {
    final p = url.toLowerCase().split('?').first;
    if (p.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
    if (p.endsWith('.mkv')) return 'video/x-matroska';
    if (p.endsWith('.webm')) return 'video/webm';
    if (p.endsWith('.mov')) return 'video/quicktime';
    if (p.endsWith('.flv')) return 'video/x-flv';
    if (p.endsWith('.ts')) return 'video/mp2t';
    if (p.endsWith('.mp3')) return 'audio/mpeg';
    if (p.endsWith('.m4a') || p.endsWith('.aac')) return 'audio/mp4';
    return 'video/mp4';
  }

  /// 推流到电视并开始播放；[startAt] 非零时播起来后跳到该进度。
  static Future<void> play(CastDevice d, String url,
      {String title = '', Duration startAt = Duration.zero}) async {
    final mime = mimeOf(url);
    final didl = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
        'xmlns:dc="http://purl.org/dc/elements/1.1/" '
        'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        '<item id="sorce-1" parentID="0" restricted="1">'
        '<dc:title>${_xmlEscape(title.isEmpty ? 'Sorce' : title)}</dc:title>'
        '<upnp:class>object.item.videoItem</upnp:class>'
        '<res protocolInfo="http-get:*:$mime:*">${_xmlEscape(url)}</res>'
        '</item></DIDL-Lite>';
    await _soap(d, 'AVTransport', 'SetAVTransportURI', {
      'InstanceID': '0',
      'CurrentURI': url,
      'CurrentURIMetaData': didl,
    });
    await _soap(d, 'AVTransport', 'Play', {'InstanceID': '0', 'Speed': '1'});
    if (startAt.inSeconds > 3) {
      // 电视刚起播时 Seek 容易被拒，等一下再跳，失败不算投屏失败
      await Future.delayed(const Duration(milliseconds: 1200));
      try {
        await seek(d, startAt);
      } catch (_) {}
    }
  }

  static Future<void> pause(CastDevice d) =>
      _soap(d, 'AVTransport', 'Pause', {'InstanceID': '0'});

  static Future<void> resume(CastDevice d) =>
      _soap(d, 'AVTransport', 'Play', {'InstanceID': '0', 'Speed': '1'});

  static Future<void> stop(CastDevice d) =>
      _soap(d, 'AVTransport', 'Stop', {'InstanceID': '0'});

  static String _hms(Duration t) {
    final h = t.inHours, m = t.inMinutes % 60, s = t.inSeconds % 60;
    return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static Duration _parseHms(String? s) {
    if (s == null) return Duration.zero;
    final p = s.split(':').map((e) => int.tryParse(e.split('.').first) ?? 0).toList();
    if (p.length != 3) return Duration.zero;
    return Duration(hours: p[0], minutes: p[1], seconds: p[2]);
  }

  static Future<void> seek(CastDevice d, Duration target) =>
      _soap(d, 'AVTransport', 'Seek', {
        'InstanceID': '0',
        'Unit': 'REL_TIME',
        'Target': _hms(target),
      });

  /// 电视当前进度/总时长/状态（PLAYING/PAUSED_PLAYBACK/STOPPED...）。
  static Future<({Duration position, Duration duration, String state})>
      position(CastDevice d) async {
    final info = await _soap(
        d, 'AVTransport', 'GetPositionInfo', {'InstanceID': '0'});
    var state = '';
    try {
      final t = await _soap(
          d, 'AVTransport', 'GetTransportInfo', {'InstanceID': '0'});
      state = _tag(t, 'CurrentTransportState') ?? '';
    } catch (_) {}
    return (
      position: _parseHms(_tag(info, 'RelTime')),
      duration: _parseHms(_tag(info, 'TrackDuration')),
      state: state,
    );
  }

  static Future<int?> volume(CastDevice d) async {
    if (d.renderingUrl == null) return null;
    final r = await _soap(d, 'RenderingControl', 'GetVolume',
        {'InstanceID': '0', 'Channel': 'Master'});
    return int.tryParse(_tag(r, 'CurrentVolume') ?? '');
  }

  static Future<void> setVolume(CastDevice d, int v) =>
      _soap(d, 'RenderingControl', 'SetVolume', {
        'InstanceID': '0',
        'Channel': 'Master',
        'DesiredVolume': '${v.clamp(0, 100)}',
      });
}

/// 局域网中继：带 headers 的流 / 本地文件经手机转发给电视。
/// 只在投屏时启动，随机 token 路径；HLS 清单内地址改写走中继。
class CastRelay {
  static HttpServer? _server;
  static String _token = '';
  static final _client = http.Client();

  static Future<String> _lanIp() async {
    final ifs = await NetworkInterface.list(
        type: InternetAddressType.IPv4, includeLoopback: false);
    String? fallback;
    for (final ni in ifs) {
      for (final addr in ni.addresses) {
        final ip = addr.address;
        final priv = ip.startsWith('192.168.') ||
            ip.startsWith('10.') ||
            RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip);
        if (!priv) continue;
        final n = ni.name.toLowerCase();
        if (n.contains('en0') || n.contains('wlan') || n.contains('wi-fi') ||
            n.contains('wifi')) {
          return ip;
        }
        fallback ??= ip;
      }
    }
    if (fallback != null) return fallback;
    throw CastException('没找到局域网地址，确认手机连着 Wi-Fi（不能只用移动数据投屏）');
  }

  static Future<void> _ensure() async {
    if (_server != null) return;
    _token =
        List.generate(16, (_) => Random.secure().nextInt(16).toRadixString(16))
            .join();
    _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server!.listen(_handle);
  }

  static String _wrap(String base, String url, Map<String, String> headers) {
    final q = Uri(queryParameters: {
      'u': url,
      if (headers.isNotEmpty)
        'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
    }).query;
    return '$base/stream?$q';
  }

  /// 返回电视可直接拉的地址。无 headers 的远程直链原样返回
  /// （电视直连源站最快）；带 headers / 本地文件走中继。
  static Future<String> urlForTv(
      String url, Map<String, String> headers) async {
    final isFile = url.startsWith('file://') || url.startsWith('/');
    // HLS 即使无 headers 也走中继：直连电视时清单里的前置/
    // 中插广告段没人删，投屏广告照播。
    if (!isFile &&
        headers.isEmpty &&
        !await HlsProxy.probeIsHls(url, headers)) {
      return url;
    }
    await _ensure();
    final ip = await _lanIp();
    final base = 'http://$ip:${_server!.port}/cast/$_token';
    if (isFile) {
      final path =
          url.startsWith('file://') ? Uri.parse(url).toFilePath() : url;
      final q = Uri(queryParameters: {'f': path}).query;
      // 保留扩展名帮电视识别格式
      final ext = path.contains('.') ? path.split('.').last : 'mp4';
      return '$base/file.$ext?$q';
    }
    // HLS 也走中继：清单改写去广告后分片带 headers 拉
    if (await HlsProxy.probeIsHls(url, headers)) {
      final q = Uri(queryParameters: {
        'u': url,
        if (headers.isNotEmpty)
          'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
      }).query;
      return '$base/hls.m3u8?$q';
    }
    final ext = url.split('?').first.contains('.')
        ? url.split('?').first.split('.').last
        : 'mp4';
    return '${_wrap(base, url, headers).replaceFirst('/stream?', '/stream.$ext?')}';
  }

  static Map<String, String> _headersOf(HttpRequest req) {
    final h = req.uri.queryParameters['h'];
    if (h == null || h.isEmpty) return {};
    try {
      return (jsonDecode(utf8.decode(base64Url.decode(h))) as Map)
          .map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {
      return {};
    }
  }

  static Future<void> _handle(HttpRequest req) async {
    try {
      if (!req.uri.path.startsWith('/cast/$_token/')) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      final kind = req.uri.pathSegments.last;
      if (kind.startsWith('file')) {
        await _serveFile(req, req.uri.queryParameters['f'] ?? '');
      } else if (kind.startsWith('hls')) {
        await _serveHls(req);
      } else {
        await _serveStream(req);
      }
    } catch (_) {
      try {
        req.response.statusCode = 502;
        await req.response.close();
      } catch (_) {}
    }
  }

  static Future<void> _serveFile(HttpRequest req, String path) async {
    final file = File(path);
    if (!await file.exists()) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    final len = await file.length();
    req.response.headers.set('accept-ranges', 'bytes');
    req.response.headers.contentType =
        ContentType.parse(DlnaCast.mimeOf(path));
    var start = 0, end = len - 1;
    final range = req.headers.value('range');
    final m = range == null
        ? null
        : RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
    if (m != null && (m.group(1)!.isNotEmpty || m.group(2)!.isNotEmpty)) {
      if (m.group(1)!.isEmpty) {
        start = max(0, len - int.parse(m.group(2)!));
      } else {
        start = int.parse(m.group(1)!);
        if (m.group(2)!.isNotEmpty) end = min(len - 1, int.parse(m.group(2)!));
      }
      req.response.statusCode = 206;
      req.response.headers.set('content-range', 'bytes $start-$end/$len');
    }
    req.response.headers.contentLength = end - start + 1;
    if (req.method != 'HEAD') {
      await req.response.addStream(file.openRead(start, end + 1));
    }
    await req.response.close();
  }

  static Future<void> _serveStream(HttpRequest req) async {
    final u = req.uri.queryParameters['u'] ?? '';
    final headers = _headersOf(req);
    final range = req.headers.value('range');
    if (range != null) headers['Range'] = range;
    final request = http.Request(req.method == 'HEAD' ? 'HEAD' : 'GET',
        Uri.parse(u))
      ..headers.addAll(headers);
    final resp = await _client.send(request);
    req.response.statusCode = resp.statusCode;
    for (final name in [
      'content-type',
      'content-length',
      'content-range',
      'accept-ranges',
    ]) {
      final v = resp.headers[name];
      if (v != null) req.response.headers.set(name, v);
    }
    if (req.method != 'HEAD') {
      await req.response.addStream(resp.stream);
    }
    await req.response.close();
  }

  static Future<void> _serveHls(HttpRequest req) async {
    final u = req.uri.queryParameters['u'] ?? '';
    final headers = _headersOf(req);
    final resp = await _client
        .get(Uri.parse(u), headers: HlsProxy.withBrowserUa(headers))
        .timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      req.response.statusCode = 502;
      await req.response.close();
      return;
    }
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    final ip = await _lanIp();
    final base = 'http://$ip:${_server!.port}/cast/$_token';
    String wrap(String abs) => HlsProxy.mightBeHls(abs)
        ? '$base/hls.m3u8?${Uri(queryParameters: {
              'u': abs,
              if (headers.isNotEmpty)
                'h': base64UrlEncode(utf8.encode(jsonEncode(headers))),
            }).query}'
        : _wrap(base, abs, headers);
    // 去前置广告 + variant 改写走中继；分片/密钥行再逐行改写
    final stripped = stripPreRollAds(body, u, variantWrapper: wrap);
    final out = stripped.text.split('\n').map((line) {
      final t = line.trim();
      if (t.isEmpty) return line;
      if (t.startsWith('#')) {
        return line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
          final abs = Uri.parse(u).resolve(m.group(1)!).toString();
          return 'URI="${wrap(abs)}"';
        });
      }
      if (t.startsWith('http://$ip:')) return line; // variant 已改写
      final abs = Uri.parse(u).resolve(t).toString();
      return wrap(abs);
    }).join('\n');
    req.response.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl');
    req.response.write(out);
    await req.response.close();
  }
}
