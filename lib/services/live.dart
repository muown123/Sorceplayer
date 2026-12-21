import 'dart:convert';
import 'dart:io';

import '../models/models.dart';
import 'angellive_spider.dart';
import 'local_files.dart';

/// 直播源解析：M3U 与 TVBox txt（频道名,url，#genre# 分组行）。
/// 同名频道合并为多线路（urls 顺序即线路顺序）。
class LiveParser {
  static Future<List<LiveChannel>> fetch(String origin) async {
    String text;
    if (LocalFiles.isLocalRef(origin)) {
      text = await LocalFiles.readText(origin);
    } else if (origin.startsWith('http')) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final req = await client.getUrl(Uri.parse(origin));
        req.headers.set('User-Agent',
            'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15');
        final resp = await req.close().timeout(const Duration(seconds: 20));
        text = await resp.transform(utf8.decoder).join();
      } finally {
        client.close(force: true);
      }
    } else {
      // 本地文件路径（文件导入存的绝对路径）
      text = await File(origin).readAsString();
    }
    final channels = parse(text);
    if (channels.isNotEmpty) return channels;
    // 不是 M3U/TXT：AngelLive/LiveParse 插件或 JSON 房间列表
    return AngelLiveSpider.channelsFromText(origin, text);
  }

  static List<LiveChannel> parse(String text) {
    final t = text.trim();
    if (t.startsWith('#EXTM3U') || t.contains('#EXTINF')) return _parseM3u(t);
    return _parseTxt(t);
  }

  static List<LiveChannel> _merge(
      List<({String group, String name, String url})> rows) {
    final order = <String>[];
    final byKey = <String, ({String group, String name, List<String> urls})>{};
    for (final r in rows) {
      final key = '${r.group}\u0000${r.name}';
      final e = byKey.putIfAbsent(key, () {
        order.add(key);
        return (group: r.group, name: r.name, urls: <String>[]);
      });
      if (!e.urls.contains(r.url)) e.urls.add(r.url);
    }
    return [
      for (final k in order)
        LiveChannel(
            group: byKey[k]!.group, name: byKey[k]!.name, urls: byKey[k]!.urls)
    ];
  }

  static List<LiveChannel> _parseTxt(String t) {
    final rows = <({String group, String name, String url})>[];
    var group = '直播';
    for (final raw in t.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      // 分组行：分组名,#genre#
      if (line.toLowerCase().endsWith('#genre#')) {
        group = line.substring(0, line.length - 7).replaceAll(',', '').trim();
        if (group.isEmpty) group = '直播';
        continue;
      }
      // 频道名可含逗号：以 ,http / ,video:// / ,rtmp 等地址标记定位分隔。
      var idx = -1;
      for (final mark in [',video://', ',http://', ',https://', ',rtmp://', ',rtsp://']) {
        final i = line.toLowerCase().indexOf(mark);
        if (i > 0 && (idx < 0 || i < idx)) idx = i;
      }
      if (idx <= 0) continue;
      final name = line.substring(0, idx).trim();
      // 一行多线路用 # 分隔（video://网页地址需嗅探，保留前缀标记）
      for (final u in line.substring(idx + 1).split('#')) {
        final url = u.trim();
        if (url.startsWith('http') || url.startsWith('video://') ||
            url.startsWith('rtmp://') || url.startsWith('rtsp://')) {
          rows.add((group: group, name: name, url: url));
        }
      }
    }
    return _merge(rows);
  }

  static List<LiveChannel> _parseM3u(String t) {
    final rows = <({String group, String name, String url})>[];
    var group = '直播';
    var name = '';
    for (final raw in t.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('#EXTINF')) {
        final g = RegExp(r'group-title="([^"]*)"').firstMatch(line);
        if (g != null && g.group(1)!.isNotEmpty) group = g.group(1)!;
        final comma = line.lastIndexOf(',');
        name = comma >= 0 ? line.substring(comma + 1).trim() : '';
      } else if (line.startsWith('http') || line.startsWith('video://') ||
          line.startsWith('rtmp://') || line.startsWith('rtsp://')) {
        rows.add((
          group: group,
          name: name.isEmpty ? '频道${rows.length + 1}' : name,
          url: line
        ));
        name = '';
      }
    }
    return _merge(rows);
  }

  /// 播放解析：video://<网页> 需嗅探（如虎牙房间页），其余直链原样。
  /// 虎牙：拉房间页取 sHlsUrl+sStreamName+sHlsAntiCode 拼 HLS。
  /// 2026-12-21 实测放映厅房间 11602077：移动 UA 的 anti-code
  /// （ctype=tars_mobile）tx 清单 403、hs 清单 200 但分片 404，
  /// 只探清单会选到播不了的 hs；桌面 UA 的 anti-code
  /// （ctype=huya_live）tx 清单+分片均 200。故桌面 UA 优先，
  /// 且每个 CDN 必须清单与分片都探活通过才采用。通用网页正则
  /// 兜底 m3u8/mp4/flv。失败抛中文原因，不假装。
  static Future<({String url, Map<String, String> headers})> resolvePlay(
      String raw) async {
    if (!raw.startsWith('video://')) {
      return (url: raw, headers: const <String, String>{});
    }
    final page = raw.substring('video://'.length).trim();
    const ua =
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15';
    const desktopUa =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0 Safari/537.36';
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    String unesc(String v) => v
        .replaceAll(r'\u002F', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll(r'\/', '/')
        .replaceAll('&amp;', '&');
    Future<String?> fetchHtml(String agent) async {
      try {
        final req = await client.getUrl(Uri.parse(page));
        req.headers.set('User-Agent', agent);
        req.headers.set('Referer', page);
        final resp = await req.close().timeout(const Duration(seconds: 18));
        if (resp.statusCode != 200) {
          await resp.drain<void>();
          return null;
        }
        return await resp.transform(utf8.decoder).join();
      } catch (_) {
        return null;
      }
    }

    // 探活：清单 200 且清单内最后一个分片可取（Range 首字节）才算可用。
    Future<bool> probeHls(String url, String agent) async {
      try {
        final r = await client.getUrl(Uri.parse(url));
        r.headers.set('User-Agent', agent);
        r.headers.set('Referer', page);
        final pr = await r.close().timeout(const Duration(seconds: 8));
        if (pr.statusCode != 200) {
          await pr.drain<void>();
          return false;
        }
        final playlist = await pr.transform(utf8.decoder).join();
        final segs = playlist
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty && !l.startsWith('#'))
            .toList();
        if (segs.isEmpty) return false;
        final seg = segs.last;
        final segUrl = seg.startsWith('http')
            ? seg
            : '${url.substring(0, url.lastIndexOf('/'))}/$seg';
        final sr = await client.getUrl(Uri.parse(segUrl));
        sr.headers.set('User-Agent', agent);
        sr.headers.set('Referer', page);
        sr.headers.set('Range', 'bytes=0-1023');
        final sp = await sr.close().timeout(const Duration(seconds: 8));
        await sp.drain<void>();
        return sp.statusCode == 200 || sp.statusCode == 206;
      } catch (_) {
        return false;
      }
    }

    try {
      String? html;
      for (final agent in [desktopUa, ua]) {
        html = await fetchHtml(agent);
        if (html == null) continue;
        // 虎牙结构化字段优先（多 CDN 逐个探活）
        final stream = RegExp(r'"sStreamName":"([^"]+)"').firstMatch(html);
        if (stream != null) {
          for (final m in RegExp(
                  r'"sHlsUrl":"([^"]*)","sHlsUrlSuffix":"([^"]*)","sHlsAntiCode":"([^"]*)"')
              .allMatches(html)) {
            final base = unesc(m.group(1)!);
            if (base.isEmpty) continue;
            final anti = unesc(m.group(3)!);
            var url =
                '$base/${stream.group(1)}.${m.group(2)}${anti.isEmpty ? '' : '?$anti'}';
            // http 清单 AVPlayer 报 unsafe URL，虎牙 CDN 支持 https 直接升。
            if (url.startsWith('http://')) {
              url = 'https://${url.substring(7)}';
            }
            if (await probeHls(url, agent)) {
              return (
                url: url,
                headers: {'User-Agent': agent, 'Referer': page}
              );
            }
          }
        }
        // 本 UA 拿到结构化字段但全 CDN 不可用时换下一 UA 再试；
        // 无结构化字段（非虎牙页）直接走通用嗅探，不重复拉页。
        if (stream == null) break;
      }
      html ??= '';
      // 通用嗅探：页面内直链（m3u8 优先，其次 mp4/flv）
      final text = unesc(html);
      for (final ext in ['m3u8', 'mp4', 'flv']) {
        final m = RegExp('https?://[^"\'<>\\s]+\\.$ext(?:\\?[^"\'<>\\s]*)?')
            .firstMatch(text);
        if (m != null) {
          return (url: m.group(0)!, headers: {'User-Agent': ua, 'Referer': page});
        }
      }
      throw Exception('网页嗅探未找到播放地址（房间可能未开播）：$page');
    } finally {
      client.close(force: true);
    }
  }
}
