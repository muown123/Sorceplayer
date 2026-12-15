import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';

/// M3U / TXT 直播源解析。
class LiveParser {
  static Future<List<LiveChannel>> fetch(String url) async {
    final resp = await http
        .get(Uri.parse(url), headers: {'User-Agent': 'MuownPlayer/0.1'})
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
    final text = utf8.decode(resp.bodyBytes, allowMalformed: true);
    return text.contains('#EXTM3U') || text.contains('#EXTINF')
        ? parseM3u(text)
        : parseTxt(text);
  }

  static List<LiveChannel> parseM3u(String text) {
    final channels = <LiveChannel>[];
    var group = '默认分组';
    var name = '';
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('#EXTINF')) {
        final g = RegExp(r'group-title="([^"]*)"').firstMatch(line);
        if (g != null && g.group(1)!.isNotEmpty) group = g.group(1)!;
        final comma = line.lastIndexOf(',');
        name = comma >= 0 ? line.substring(comma + 1).trim() : '未命名频道';
      } else if (line.isNotEmpty && !line.startsWith('#')) {
        channels.add(LiveChannel(
            group: group, name: name.isEmpty ? '未命名频道' : name, url: line));
        name = '';
      }
    }
    return channels;
  }

  /// TXT 格式：分组名,#genre#  然后 频道名,地址
  static List<LiveChannel> parseTxt(String text) {
    final channels = <LiveChannel>[];
    var group = '默认分组';
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.endsWith(',#genre#')) {
        group = line.substring(0, line.length - 8).trim();
        continue;
      }
      final idx = line.indexOf(',');
      if (idx <= 0) continue;
      final name = line.substring(0, idx).trim();
      final url = line.substring(idx + 1).trim().split('#').first.trim();
      if (url.startsWith('http')) {
        channels.add(LiveChannel(group: group, name: name, url: url));
      }
    }
    return channels;
  }
}
