import 'dart:convert';

import 'media_sources.dart';

/// 全格式源识别（点播源「导入文件」/ 粘贴链接共用）。
/// 识别得出但引擎未接入的格式也返回明确 format，UI 提示「引擎待接入」，
/// 不静默失败。
class DetectedSource {
  /// tvbox / m3u / py / drpy / hg / webox / idj-sub / idj-plugin /
  /// venera / venera-repo / legado / lx / musicfree / musicfree-sub /
  /// rss / alist / angellive / ctts / cat / unknown
  final String format;

  /// 归属：video（点播）/ live / music / comic / novel / audiobook
  final String target;

  const DetectedSource(this.format, this.target);

  String get label => switch (format) {
        'tvbox' => 'TVBox 订阅',
        'm3u' => 'M3U 直播',
        'py' => 'py 爬虫源',
        'drpy' => 'drpy JS 源',
        'hg' => 'HGhubX 插件',
        'webox' => 'WeBox 源',
        'idj-sub' => 'iDuanju 订阅',
        'idj-plugin' => 'iDuanju 插件',
        'venera' => 'Venera 漫画源',
        'venera-repo' => 'Venera 仓库',
        'legado' => 'Legado 书源',
        'lx' => 'LX Music 源',
        'musicfree' => 'MusicFree 音乐源',
        'musicfree-sub' => 'MusicFree 订阅',
        'rss' => 'RSS 订阅',
        'alist' => 'AList 网盘',
        'angellive' => 'AngelLive 直播源',
        'ctts' => '听书插件',
        'cat' => '猫源',
        _ => '未知格式',
      };

  /// 引擎是否已接入（false 时 UI 明确提示待接入）。
  bool get engineReady => switch (format) {
        'lx' || 'rss' || 'alist' || 'angellive' || 'cat' => false,
        'unknown' => false,
        _ => true,
      };
}

class SourceDetect {
  static DetectedSource detect(String text, {String fileName = ''}) {
    final t = text.trim();
    final lowerName = fileName.toLowerCase();

    // 媒体格式先走既有识别（venera/legado/lx/musicfree/idj）
    final media = MediaSources.detectFormat(t);
    if (media != 'unknown' && media != 'idj-sub' && media != 'idj-plugin') {
      final target = switch (media) {
        'venera' || 'venera-repo' => 'comic',
        'legado' => 'novel',
        _ => 'music',
      };
      return DetectedSource(media, target);
    }

    // M3U 直播
    if (t.startsWith('#EXTM3U') || lowerName.endsWith('.m3u')) {
      return const DetectedSource('m3u', 'live');
    }

    // RSS / Atom
    if ((t.startsWith('<?xml') || t.startsWith('<rss') || t.startsWith('<feed')) &&
        (t.contains('<rss') || t.contains('<feed') || t.contains('<channel'))) {
      return const DetectedSource('rss', 'video');
    }

    // JSON 类
    dynamic j;
    try {
      j = jsonDecode(t);
    } catch (_) {}
    if (j is Map) {
      final m = j.cast<String, dynamic>();
      if (m['plugins'] is List &&
          (m['plugins'] as List).any((e) => e is Map && e['manifest'] != null)) {
        return const DetectedSource('idj-sub', 'video');
      }
      if (m['manifest'] is Map && m['files'] is Map) {
        return const DetectedSource('idj-plugin', 'video');
      }
      if (m['manifest'] is Map && m['code'] is String) {
        return const DetectedSource('hg', 'video');
      }
      if (m['scripts'] is List && m['name'] != null) {
        return const DetectedSource('ctts', 'audiobook');
      }
      // AList：{name, server/address, ...} 或 alist 字段
      if (m.containsKey('alist') ||
          ('${m['type'] ?? ''}'.toLowerCase() == 'alist') ||
          (m['server'] is String && m['username'] != null)) {
        return const DetectedSource('alist', 'video');
      }
      // AngelLive：{name, url, ...} 直播平台源 / angellive 标记
      if ('${m['type'] ?? ''}'.toLowerCase().contains('angellive') ||
          m.containsKey('angellive')) {
        return const DetectedSource('angellive', 'live');
      }
      if (m['sites'] is List || m['urls'] is List || m['lives'] is List) {
        return const DetectedSource('tvbox', 'video');
      }
      if (m['bookSourceName'] != null) {
        return const DetectedSource('legado', 'novel');
      }
    }
    if (j is List && j.isNotEmpty && j.first is Map) {
      final first = (j.first as Map).cast<String, dynamic>();
      if (first['bookSourceName'] != null) {
        return const DetectedSource('legado', 'novel');
      }
      if (first['api'] != null || first['name'] != null) {
        return const DetectedSource('tvbox', 'video');
      }
    }

    // 代码类
    if (t.contains('registerSource') && t.contains('bookDetail')) {
      return const DetectedSource('ctts', 'audiobook');
    }
    if (t.contains('catServerFactory')) {
      return const DetectedSource('cat', 'video');
    }
    if (t.contains('WeBox.define')) {
      return const DetectedSource('webox', 'video');
    }
    if (t.contains('class Spider') || t.contains('def homeContent') ||
        lowerName.endsWith('.py')) {
      return const DetectedSource('py', 'video');
    }
    if (t.contains('var rule') || t.contains('drpy') ||
        (lowerName.endsWith('.js') && t.contains('host:'))) {
      return const DetectedSource('drpy', 'video');
    }
    if (lowerName.endsWith('.txt') && t.contains(',')) {
      // TVBox 直播 txt（频道名,url 每行）
      final lines = t.split('\n').take(5);
      if (lines.any((l) => l.contains(',http'))) {
        return const DetectedSource('m3u', 'live');
      }
    }
    if (media == 'idj-sub' || media == 'idj-plugin') {
      return DetectedSource(media, 'video');
    }
    return const DetectedSource('unknown', 'video');
  }
}
