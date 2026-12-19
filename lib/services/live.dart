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
      final idx = line.indexOf(',http');
      if (idx <= 0) continue;
      final name = line.substring(0, idx).trim();
      // 一行多线路用 # 分隔
      for (final u in line.substring(idx + 1).split('#')) {
        final url = u.trim();
        if (url.startsWith('http')) {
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
      } else if (line.startsWith('http')) {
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
}
