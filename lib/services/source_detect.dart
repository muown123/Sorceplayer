import 'dart:convert';

import 'encrypted_source.dart';
import 'media_sources.dart';
import 'podcast_store.dart';
import 'rss_spider.dart';

/// 全格式源识别（点播源「导入文件」/ 粘贴链接共用）。
/// 识别得出但引擎未接入的格式也返回明确 format，UI 提示「引擎待接入」，
/// 不静默失败。
class DetectedSource {
  /// tvbox / m3u / py / drpy / hg / webox / idj-sub / idj-plugin /
  /// venera / venera-repo / legado / lx / musicfree / musicfree-sub /
  /// rex / rexenc / fwenc / weboxenc / sjsenc /
  /// rss / podcast / opml / alist / angellive / sqlite / ctts / cat / unknown
  final String format;

  /// 归属：video（点播）/ live / music / comic / novel / audiobook
  final String target;

  /// 加密证据（文件头 REXENC/FWENC2/WBXJS1、.webox.enc 或 .sjs），
  /// 非加密为空。提示按实际证据写，不猜。
  final String evidence;

  const DetectedSource(this.format, this.target, {this.evidence = ''});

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
        'podcast' => '播客',
        'opml' => 'OPML 订阅',
        'alist' => 'AList 网盘',
        'angellive' => 'AngelLive 直播源',
        'sqlite' => 'SQLite 本地源库',
        'ctts' => '听书插件',
        'cat' => '猫源',
        'rex' => 'Rex JS 模块',
        'rexenc' => 'Rex 加密模块',
        'fwenc' => 'Forward 加密模块',
        'weboxenc' => 'WeBox 加密源',
        'sjsenc' => '专属加密源（.sjs）',
        'html' => 'HTML 网页',
        'webhome' => 'WebHome 首页',
        _ => '未知格式',
      };


  /// 确凿加密（文件头 REXENC/FWENC/WBXJS1、.webox.enc 或
  /// .sjs 专属加密后缀）：提示与种类对应（见 EncryptedSource）。
  bool get isEncrypted =>
      format == 'rexenc' ||
      format == 'fwenc' ||
      format == 'weboxenc' ||
      format == 'sjsenc';

  /// 与种类对应的准确提示（非加密返回空串）。
  String get encryptedMessage => switch (format) {
        'rexenc' =>
          EncryptedSource.messageForKind('rex', evidence: evidence),
        'fwenc' =>
          EncryptedSource.messageForKind('forward', evidence: evidence),
        'weboxenc' =>
          EncryptedSource.messageForKind('webox', evidence: evidence),
        'sjsenc' =>
          EncryptedSource.messageForKind('sjs', evidence: evidence),
        _ => '',
      };

  /// 引擎是否已接入（false 时 UI 明确提示待接入）。
  bool get engineReady => switch (format) {
        'cat' || 'rexenc' || 'fwenc' || 'weboxenc' || 'sjsenc' => false,
        'unknown' => false,
        _ => true,
      };
}

class SourceDetect {
  /// iDuanju 订阅/单插件归属：含 video/shortdrama 进点播
  /// （混合订阅里的音乐/漫画/小说插件在点播源列表里点开
  /// 自动转对应媒体页）；纯音乐/漫画/小说/听书订阅进对应
  /// 媒体页展开，不再误判 video 后报「没有 video 插件」。
  static String _idjTarget(Map<String, dynamic> m) {
    final types = <String>[];
    if (m['plugins'] is List) {
      for (final e in (m['plugins'] as List).whereType<Map>()) {
        types.add('${e['type'] ?? ''}'.trim().toLowerCase());
      }
    } else if (m['manifest'] is Map) {
      types.add('${(m['manifest'] as Map)['type'] ?? ''}'.trim().toLowerCase());
    }
    if (types.any((t) => t == 'video' || t == 'shortdrama')) return 'video';
    for (final t in types) {
      if (const {'music', 'comic', 'novel', 'audiobook'}.contains(t)) return t;
    }
    return 'video';
  }

  static DetectedSource detect(String text, {String fileName = ''}) {
    final t = text.trim();
    final lowerName = fileName.toLowerCase();
    // SQLite 文件头（.db 导入，文本解码后仍保留头串）
    if (t.startsWith('SQLite format 3') ||
        lowerName.endsWith('.db') ||
        lowerName.endsWith('.sqlite') ||
        lowerName.endsWith('.sqlite3')) {
      return const DetectedSource('sqlite', 'video');
    }

    // HTML 网页（本地 .html / 网页链接）：浏览+提取媒体，不是源协议。
    // FongMi WebHome 首页（WEBHOME_CONFIG/fongmiBridge 标记）单独
    // 识别：它靠 fm SDK 桥工作（搜索/播放/历史/缓存），当普通
    // 网页打开只会进「浏览器预览」降级，内容不对。
    if (lowerName.endsWith('.html') ||
        lowerName.endsWith('.htm') ||
        t.toLowerCase().startsWith('<!doctype html') ||
        t.toLowerCase().startsWith('<html')) {
      if (t.contains('WEBHOME_CONFIG') || t.contains('fongmiBridge')) {
        return const DetectedSource('webhome', 'video');
      }
      return const DetectedSource('html', 'video');
    }

    // 加密源：只认文件头 REXENC/FWENC/WBXJS1 与 .webox.enc /
    // .sjs 扩展名（内容明文除外）；文件名带 enc 不算加密
    // 证据，明文 enc.js 走下面正常识别打开。
    final encKind = EncryptedSource.kindOf(t, name: fileName);
    if (encKind != null) {
      return DetectedSource(
          switch (encKind) {
            'rex' => 'rexenc',
            'forward' => 'fwenc',
            'sjs' => 'sjsenc',
            _ => 'weboxenc',
          },
          'video',
          evidence: EncryptedSource.evidenceOf(t, name: fileName));
    }

    // OPML 订阅包：进音乐，展开时分流——播客 RSS 进
    // 音乐>播客，文章订阅写回 RSS 订阅（见 MediaSources）。
    if (PodcastStore.looksLikeOpml(t) || lowerName.endsWith('.opml')) {
      if (PodcastStore.parseOpml(t).isNotEmpty) {
        return const DetectedSource('opml', 'music');
      }
    }

    // 媒体格式先走既有识别（venera/legado/lx/musicfree/idj）
    final media = MediaSources.detectFormat(t);
    if (media != 'unknown' && media != 'idj-sub' && media != 'idj-plugin') {
      final target = switch (media) {
        'venera' || 'venera-repo' => 'comic',
        // Legado 按 bookSourceType 路由：漫画/小说/听书
        'legado' => MediaSources.legadoKindOf(t).name,
        // 播客/OPML 进音乐（播客区），不再进听书
        'podcast' || 'opml' => 'music',
        _ => 'music',
      };
      return DetectedSource(media, target);
    }

    // M3U 直播
    if (t.startsWith('#EXTM3U') || lowerName.endsWith('.m3u')) {
      return const DetectedSource('m3u', 'live');
    }

    // RSS / Atom；播客（iTunes 命名空间/音频 enclosure）
    // 进音乐>播客，文章订阅仍是 RSS（点播订阅）。
    if ((t.startsWith('<?xml') || t.startsWith('<rss') || t.startsWith('<feed')) &&
        (t.contains('<rss') || t.contains('<feed') || t.contains('<channel'))) {
      return RssSpider.looksLikePodcast(t)
          ? const DetectedSource('podcast', 'music')
          : const DetectedSource('rss', 'video');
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
        return DetectedSource('idj-sub', _idjTarget(m));
      }
      if (m['manifest'] is Map && (m['files'] is Map || m['files'] is List)) {
        return DetectedSource('idj-plugin', _idjTarget(m));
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
        return DetectedSource('legado', MediaSources.legadoKindOf(t).name);
      }
    }
    if (j is List && j.isNotEmpty && j.first is Map) {
      final first = (j.first as Map).cast<String, dynamic>();
      if (first['bookSourceName'] != null) {
        return DetectedSource('legado', MediaSources.legadoKindOf(t).name);
      }
      if ('${first['type'] ?? ''}'.toLowerCase() == 'alist' ||
          first['server'] is String || first['address'] is String) {
        return const DetectedSource('alist', 'video');
      }
      if ('${first['type'] ?? ''}'.toLowerCase().contains('angellive') ||
          (first['platform'] != null && first['url'] != null)) {
        return const DetectedSource('angellive', 'live');
      }
      if (first['api'] != null || first['name'] != null) {
        return const DetectedSource('tvbox', 'video');
      }
    }

    // Rex / Forward JS 模块明文（WidgetMetadata）；加密版已在
    // 上面按文件头判掉，文件名带 enc 的明文照常识别。
    if (t.contains('WidgetMetadata')) {
      return const DetectedSource('rex', 'video');
    }

    // 代码类
    if ((t.contains('getRoomList') || t.contains('getPlayQualites') ||
            t.contains('getPlayQualities')) &&
        (t.contains('qualitys') || t.contains('roomId'))) {
      return const DetectedSource('angellive', 'live');
    }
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
    // TVBox 直播 txt（频道名,url 每行，#genre# 分组）：文件和链接都认，
    // 不依赖 .txt 后缀（链接常无后缀/带参数）。
    {
      final lines = t.split('\n').where((l) => l.trim().isNotEmpty).take(10);
      final hits = lines
          .where((l) => l.contains(',http') || l.contains(',video://') || l.contains('#genre#'))
          .length;
      if (hits >= 2) return const DetectedSource('m3u', 'live');
    }
    if (media == 'idj-sub' || media == 'idj-plugin') {
      return DetectedSource(media, 'video');
    }
    return const DetectedSource('unknown', 'video');
  }
}
