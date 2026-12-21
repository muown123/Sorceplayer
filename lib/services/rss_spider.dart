import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'source_config.dart';
import 'spider.dart';

/// RSS 2.0 / Atom 订阅源（播客、视频 RSS、新闻源通用）。
///
/// 无 xml 包依赖，正则解析：channel/feed 的 title，
/// item/entry 的 title/link/guid/pubDate|updated/
/// description|summary|content:encoded、enclosure(url,type)、
/// media:content/media:thumbnail、itunes:image、正文里的 img。
/// CDATA 与 HTML 实体（命名/十进制/十六进制）都解码。
///
/// 构造 url 为订阅链接；xmlText 非空时直接解析它、不拉取
/// （文件导入用）。条目一次拉取后缓存，home/category/search/
/// detail 共用。源配置（键=url）的 Cookie/Worker 中转/调试
/// 日志与其它源一致地生效。
///
/// 首页：分类 [全部] + 条目列表（封面=条目图，remarks=日期）；
/// 分类同首页列表（page>1 返回空，RSS 无分页）；
/// 详情：content=正文去标签，enclosure/media 是音视频时
/// 一条「播放」线路（集 id=媒体直链），无媒体时不给播放线路、
/// remarks 与正文末尾带原文链接；搜索按标题/摘要过滤；
/// 播放直接返回集 id 本身（媒体直链）。
/// 未真机验证，按 RSS 2.0/Atom 常见字段写，解析函数
/// [RssSpider.parseFeed] 为纯函数可离线自检。
class RssSpider implements Spider {
  @override
  final String name;

  /// 订阅链接；文件导入时可为空（配合 [xmlText]）。
  final String url;

  /// 导入文件自带的 XML 全文；非空时不发请求。
  final String? xmlText;

  RssSpider({required this.name, this.url = '', this.xmlText});

  List<RssEntry>? _cache;

  Future<SourceConfig> _config() =>
      url.isEmpty ? Future.value(const SourceConfig()) : SourceConfigs.load(url);

  Future<List<RssEntry>> _entries() async {
    if (_cache != null) return _cache!;
    String text;
    final inline = xmlText;
    if (inline != null && inline.trim().isNotEmpty) {
      text = inline;
    } else {
      if (url.isEmpty) throw Exception('RSS 源没有订阅链接也没有文件内容');
      final cfg = await _config();
      final resp = await http.get(Uri.parse(cfg.relay(url)), headers: {
        'User-Agent':
            'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
                'AppleWebKit/605.1.15',
        'Accept':
            'application/rss+xml, application/atom+xml, application/xml, text/xml, */*',
        if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
      }).timeout(const Duration(seconds: 25));
      if (cfg.debug) {
        SourceDebugLog.add(url, 'GET RSS -> HTTP ${resp.statusCode}');
      }
      if (resp.statusCode != 200) {
        throw Exception('RSS 拉取失败 HTTP ${resp.statusCode}');
      }
      text = utf8.decode(resp.bodyBytes, allowMalformed: true);
    }
    final feed = parseFeed(text, baseUrl: url);
    return _cache = feed.entries;
  }

  Vod _toVod(RssEntry e) => Vod(
        id: e.id,
        name: e.title.isEmpty ? '（无标题）' : e.title,
        pic: e.image,
        remarks: e.dateLabel,
        content: e.summaryText.isEmpty ? null : e.summaryText,
      );

  @override
  Future<void> init(String? ext) async {}

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final entries = await _entries();
    return (
      [const Category(id: 'all', name: '全部')],
      [for (final e in entries) _toVod(e)],
    );
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    if (page > 1) return [];
    return [for (final e in await _entries()) _toVod(e)];
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final kw = keyword.trim().toLowerCase();
    if (kw.isEmpty) return category('all', 1);
    return [
      for (final e in await _entries())
        if (e.title.toLowerCase().contains(kw) ||
            e.summaryText.toLowerCase().contains(kw))
          _toVod(e),
    ];
  }

  @override
  Future<Vod?> detail(String id) async {
    final entries = await _entries();
    RssEntry? hit;
    for (final e in entries) {
      if (e.id == id) {
        hit = e;
        break;
      }
    }
    // id 是序号时兜底按下标取（guid 变化/重复时）
    if (hit == null) {
      final i = int.tryParse(id);
      if (i != null && i >= 0 && i < entries.length) hit = entries[i];
    }
    if (hit == null) return null;
    final e = hit;
    final hasMedia = e.mediaUrl.isNotEmpty;
    var content = e.bodyText;
    if (!hasMedia && e.link.isNotEmpty) {
      content = content.isEmpty ? '原文：${e.link}' : '$content\n\n原文：${e.link}';
    }
    return Vod(
      id: e.id,
      name: e.title.isEmpty ? '（无标题）' : e.title,
      pic: e.image,
      remarks: [
        if (e.dateLabel.isNotEmpty) e.dateLabel,
        if (!hasMedia && e.link.isNotEmpty) '原文 ${e.link}',
      ].join(' · '),
      content: content.isEmpty ? null : content,
      playFrom: hasMedia ? '播放' : null,
      // 媒体直链含 $/# 会被 playUrl 分隔符切碎时整串编码，
      // play() 见 http%3A 开头再解码
      playUrl: hasMedia ? '播放\$${_epId(e.mediaUrl)}' : null,
      backdrops: e.image.isEmpty ? const [] : [e.image],
    );
  }

  static String _epId(String mediaUrl) =>
      (mediaUrl.contains(r'$') || mediaUrl.contains('#'))
          ? Uri.encodeComponent(mediaUrl)
          : mediaUrl;

  /// 播放：集 id 本身就是媒体直链，原样返回。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    var media = id;
    if (media.startsWith('http%3A') || media.startsWith('http%3a')) {
      try {
        media = Uri.decodeComponent(media);
      } catch (_) {}
    }
    final cfg = await _config();
    return (
      url: media,
      parse: false,
      headers: {
        if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
      },
    );
  }

  // ---- 纯解析（无 IO，可离线自检）----

  static const _mediaExts = {
    'mp4', 'm4v', 'mov', 'mkv', 'webm', 'm3u8', 'ts', 'flv',
    'mp3', 'm4a', 'aac', 'ogg', 'opus', 'wav', 'flac',
  };

  /// 内容是否像播客 feed：iTunes 命名空间，或条目带音频
  /// enclosure / media:content。OPML 分流与源识别共用同一
  /// 判定（文章 RSS 带图片 enclosure 不算播客）。
  static bool looksLikePodcast(String xml) {
    final lower = xml.toLowerCase();
    if (lower.contains('itunes:') ||
        lower.contains('xmlns:itunes') ||
        lower.contains('itunes.com/dtds/podcast') ||
        lower.contains('podcast:')) {
      return true;
    }
    if (RegExp(r"""<enclosure[^>]+type\s*=\s*["']audio/""",
            caseSensitive: false)
        .hasMatch(xml)) {
      return true;
    }
    if (RegExp(
            r"""<link[^>]+rel\s*=\s*["']enclosure["'][^>]*type\s*=\s*["']audio/""",
            caseSensitive: false)
        .hasMatch(xml)) {
      return true;
    }
    if (RegExp(r"""<media:content[^>]+type\s*=\s*["']audio/""",
            caseSensitive: false)
        .hasMatch(xml)) {
      return true;
    }
    // enclosure 无 type 时按音频扩展名兜底
    return RegExp(
            r"""<enclosure[^>]+url\s*=\s*["'][^"']+\.(mp3|m4a|aac|ogg|opus|wav|flac)(\?[^"']*)?["']""",
            caseSensitive: false)
        .hasMatch(xml);
  }

  /// 解析 RSS 2.0 / Atom 全文。baseUrl 用于补全相对链接。
  /// image 为频道封面（itunes:image / image>url / Atom logo）。
  static ({String title, String image, List<RssEntry> entries}) parseFeed(
      String xml,
      {String baseUrl = ''}) {
    final text = xml.replaceAll('\r\n', '\n');
    final itemRe = RegExp(r'<item[\s>][\s\S]*?</item>', caseSensitive: false);
    final entryRe =
        RegExp(r'<entry[\s>][\s\S]*?</entry>', caseSensitive: false);
    var blocks = itemRe.allMatches(text).map((m) => m[0]!).toList();
    final isAtom = blocks.isEmpty;
    if (isAtom) {
      blocks = entryRe.allMatches(text).map((m) => m[0]!).toList();
    }

    // channel/feed 标题：第一个 item/entry 之前的 <title>
    final headEnd = text.indexOf(isAtom ? '<entry' : '<item');
    final head = headEnd > 0 ? text.substring(0, headEnd) : text;
    final channelTitle = _cleanText(_tag(head, ['title']));
    // 频道封面：itunes:image href > image>url > Atom logo/icon
    var channelImage = _attrsOf(head, 'itunes:image')?['href'] ?? '';
    if (channelImage.isEmpty) {
      final imgBlock = _tag(head, ['image']);
      channelImage = _cleanText(_tag(imgBlock, ['url']));
    }
    if (channelImage.isEmpty) {
      channelImage = _cleanText(_tag(head, ['logo', 'icon']));
    }
    channelImage = _resolve(channelImage, baseUrl);

    final entries = <RssEntry>[];
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      final title = _cleanText(_tag(b, ['title']));
      final guid = _cleanText(_tag(b, ['guid', 'id']));
      final link = _resolve(_linkOf(b, isAtom), baseUrl);
      final dateRaw = _cleanText(
          _tag(b, ['pubDate', 'published', 'updated', 'dc:date', 'date']));
      final contentHtml = _tag(b, ['content:encoded', 'content']);
      final descHtml = _tag(b, ['description', 'summary']);
      final bodyHtml = contentHtml.trim().isNotEmpty ? contentHtml : descHtml;

      // 媒体：enclosure 优先，其次 media:content
      var mediaUrl = '';
      var mediaType = '';
      final enc = _attrsOf(b, 'enclosure');
      if (enc != null && _isMedia(enc['url'] ?? '', enc['type'] ?? '')) {
        mediaUrl = enc['url'] ?? '';
        mediaType = enc['type'] ?? '';
      }
      if (mediaUrl.isEmpty) {
        for (final attrs in _allAttrsOf(b, 'media:content')) {
          final u = attrs['url'] ?? '';
          final t = attrs['type'] ?? '';
          final medium = attrs['medium'] ?? '';
          if (_isMedia(u, t) || medium == 'video' || medium == 'audio') {
            mediaUrl = u;
            mediaType = t;
            break;
          }
        }
      }
      // Atom 的 <link rel="enclosure" href type>
      if (mediaUrl.isEmpty && isAtom) {
        for (final attrs in _allAttrsOf(b, 'link')) {
          if (attrs['rel'] == 'enclosure' &&
              _isMedia(attrs['href'] ?? '', attrs['type'] ?? '')) {
            mediaUrl = attrs['href'] ?? '';
            mediaType = attrs['type'] ?? '';
            break;
          }
        }
      }

      // 封面：media:thumbnail > itunes:image > media:content(图)
      // > 正文 img > enclosure(图)
      var image = _attrsOf(b, 'media:thumbnail')?['url'] ?? '';
      if (image.isEmpty) image = _attrsOf(b, 'itunes:image')?['href'] ?? '';
      if (image.isEmpty) {
        for (final attrs in _allAttrsOf(b, 'media:content')) {
          final t = attrs['type'] ?? '';
          if (t.startsWith('image/') || attrs['medium'] == 'image') {
            image = attrs['url'] ?? '';
            break;
          }
        }
      }
      if (image.isEmpty) {
        // 正文与摘要都找；description 常是实体转义过的 HTML，先解一层
        final hay = _decodeEntities('$bodyHtml\n$descHtml');
        final img = RegExp(r'''<img[^>]+src\s*=\s*["']([^"']+)["']''',
                caseSensitive: false)
            .firstMatch(hay);
        if (img != null) image = _decodeEntities(img[1]!);
      }
      if (image.isEmpty && enc != null) {
        final t = enc['type'] ?? '';
        if (t.startsWith('image/')) image = enc['url'] ?? '';
      }

      entries.add(RssEntry(
        // guid 作 id（收藏/历史跨刷新稳定），无 guid 用序号
        id: guid.isNotEmpty ? guid : '$i',
        title: title,
        link: link,
        dateLabel: _dateLabel(dateRaw),
        summaryText: _stripHtml(descHtml),
        bodyText: _stripHtml(bodyHtml),
        mediaUrl: _resolve(mediaUrl, baseUrl),
        mediaType: mediaType,
        image: _resolve(image, baseUrl),
      ));
    }
    return (title: channelTitle, image: channelImage, entries: entries);
  }

  static bool _isMedia(String url, String type) {
    if (url.isEmpty) return false;
    final t = type.toLowerCase();
    if (t.startsWith('video/') || t.startsWith('audio/')) return true;
    if (t.startsWith('image/')) return false;
    final path = url.split('?').first.split('#').first;
    final i = path.lastIndexOf('.');
    if (i < 0) return false;
    return _mediaExts.contains(path.substring(i + 1).toLowerCase());
  }

  static String _resolve(String url, String baseUrl) {
    final u = url.trim();
    if (u.isEmpty) return '';
    if (u.startsWith('//')) return 'https:$u';
    if (u.startsWith('http://') || u.startsWith('https://')) return u;
    if (baseUrl.startsWith('http')) {
      try {
        return Uri.parse(baseUrl).resolve(u).toString();
      } catch (_) {}
    }
    return u;
  }

  /// 取第一个命中的标签内文（CDATA 原样返回，实体后统一解码）。
  static String _tag(String block, List<String> names) {
    for (final n in names) {
      final re = RegExp('<${RegExp.escape(n)}(?:\\s[^>]*)?>([\\s\\S]*?)</${RegExp.escape(n)}>',
          caseSensitive: false);
      final m = re.firstMatch(block);
      if (m != null) return _unwrapCdata(m[1]!);
    }
    return '';
  }

  /// link：RSS 是标签内文；Atom 是 href 属性，优先 rel=alternate
  /// 或无 rel，跳过 self/enclosure。
  static String _linkOf(String block, bool isAtom) {
    if (!isAtom) {
      final t = _cleanText(_tag(block, ['link']));
      if (t.isNotEmpty) return t;
    }
    String? fallback;
    for (final attrs in _allAttrsOf(block, 'link')) {
      final href = attrs['href'] ?? '';
      if (href.isEmpty) continue;
      final rel = attrs['rel'] ?? '';
      if (rel == 'alternate' || rel.isEmpty) return href;
      if (rel != 'self' && rel != 'enclosure') fallback ??= href;
    }
    return fallback ?? '';
  }

  static Map<String, String>? _attrsOf(String block, String tag) {
    final all = _allAttrsOf(block, tag);
    return all.isEmpty ? null : all.first;
  }

  static List<Map<String, String>> _allAttrsOf(String block, String tag) {
    final tagRe =
        RegExp('<${RegExp.escape(tag)}(?:\\s([^>]*?))?/?>', caseSensitive: false);
    final attrRe = RegExp(r'''([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''');
    final out = <Map<String, String>>[];
    for (final m in tagRe.allMatches(block)) {
      final attrs = <String, String>{};
      for (final a in attrRe.allMatches(m[1] ?? '')) {
        attrs[a[1]!.toLowerCase()] =
            _decodeEntities(a[2] ?? a[3] ?? '');
      }
      out.add(attrs);
    }
    return out;
  }

  static String _unwrapCdata(String s) {
    var t = s.trim();
    final m = RegExp(r'^<!\[CDATA\[([\s\S]*)\]\]>$').firstMatch(t);
    if (m != null) t = m[1]!.trim();
    return t;
  }

  /// 标签内文 -> 纯文本（去内嵌标签、解实体、压空白）。
  static String _cleanText(String s) =>
      _decodeEntities(s.replaceAll(RegExp(r'<[^>]+>'), ' '))
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();

  /// HTML 正文 -> 纯文本，段落/换行保留。
  static String _stripHtml(String html) {
    if (html.trim().isEmpty) return '';
    var t = html
        .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(
            RegExp(r'</(p|div|li|h[1-6]|blockquote|tr)>', caseSensitive: false),
            '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '');
    t = _decodeEntities(t);
    return t
        .split('\n')
        .map((l) => l.replaceAll(RegExp(r'[ \t]+'), ' ').trim())
        .join('\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  static String _decodeEntities(String s) {
    if (!s.contains('&')) return s;
    var t = s
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
          final cp = int.tryParse(m[1]!, radix: 16);
          return cp == null ? m[0]! : String.fromCharCode(cp);
        })
        .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
          final cp = int.tryParse(m[1]!);
          return cp == null ? m[0]! : String.fromCharCode(cp);
        });
    const named = {
      '&amp;': '&',
      '&lt;': '<',
      '&gt;': '>',
      '&quot;': '"',
      '&apos;': "'",
      '&#39;': "'",
      '&nbsp;': ' ',
      '&hellip;': '…',
      '&mdash;': '—',
      '&ndash;': '–',
      '&ldquo;': '“',
      '&rdquo;': '”',
      '&lsquo;': '‘',
      '&rsquo;': '’',
    };
    named.forEach((k, v) => t = t.replaceAll(k, v));
    return t;
  }

  /// 日期 -> yyyy-MM-dd（认 ISO 与 RFC822；认不出原样截断返回）。
  static String _dateLabel(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    final iso = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
    if (iso != null) return '${iso[1]}-${iso[2]}-${iso[3]}';
    final rfc = RegExp(r'(\d{1,2})\s+([A-Za-z]{3})[a-z]*\s+(\d{4})')
        .firstMatch(s);
    if (rfc != null) {
      const months = {
        'jan': '01', 'feb': '02', 'mar': '03', 'apr': '04',
        'may': '05', 'jun': '06', 'jul': '07', 'aug': '08',
        'sep': '09', 'oct': '10', 'nov': '11', 'dec': '12',
      };
      final mm = months[rfc[2]!.toLowerCase()];
      if (mm != null) {
        return '${rfc[3]}-$mm-${rfc[1]!.padLeft(2, '0')}';
      }
    }
    return s.length > 25 ? s.substring(0, 25) : s;
  }
}

/// RSS/Atom 一条条目（解析结果，字段已清洗/补全）。
class RssEntry {
  final String id;
  final String title;
  final String link;

  /// yyyy-MM-dd 形式的日期标签（解析不出时为原文截断）。
  final String dateLabel;
  final String summaryText;
  final String bodyText;

  /// enclosure/media 里的音视频直链；无媒体为空。
  final String mediaUrl;
  final String mediaType;
  final String image;

  const RssEntry({
    required this.id,
    required this.title,
    required this.link,
    required this.dateLabel,
    required this.summaryText,
    required this.bodyText,
    required this.mediaUrl,
    required this.mediaType,
    required this.image,
  });
}
