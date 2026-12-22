import 'dart:convert';

/// 批量粘贴文本里的一条链接（可带名称）。
class ExtractedLink {
  final String url;
  final String name;
  const ExtractedLink(this.url, [this.name = '']);
}

/// 批量链接提取结果：去重后的链接 + 输入内重复条数。
class LinkExtractResult {
  final List<ExtractedLink> links;
  final int duplicateCount;
  const LinkExtractResult(this.links, this.duplicateCount);
}

/// 从任意粘贴文本里提取全部源链接，支持：
/// - 换行 / 空格 / 逗号 / 分号 / 竖线分隔（中英文标点都算）
/// - JSON 数组（字符串数组、[{name,url}]、嵌套 urls/subscriptions/list）
/// - 名称+链接混合文本（「名字 https://…」「名字：https://…」
///   「名字|https://…」「[名字](https://…)」多行）
/// - 一段分享文字里夹多个链接
///
/// 只提取 http(s) 链接；同一链接重复出现只留第一条，
/// 重复条数计入 [LinkExtractResult.duplicateCount] 供汇总提示。
class LinkExtract {
  LinkExtract._();

  static LinkExtractResult extract(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const LinkExtractResult([], 0);
    final found = <ExtractedLink>[];
    // JSON 形态优先按结构解析（数组/嵌套订阅清单），
    // 避免把单个订阅 JSON 内部的站点 api 全抽出来。
    if (text.startsWith('[') || text.startsWith('{')) {
      try {
        final decoded = jsonDecode(text);
        if (_fromJson(decoded, found)) return _dedupe(found);
      } catch (_) {
        // 不是完整 JSON（截断/混排）走文本提取
      }
    }
    _fromText(text, found);
    return _dedupe(found);
  }

  static LinkExtractResult _dedupe(List<ExtractedLink> found) {
    final seen = <String>{};
    final links = <ExtractedLink>[];
    var dup = 0;
    for (final l in found) {
      final key = l.url.trim().toLowerCase();
      if (key.isEmpty) continue;
      if (!seen.add(key)) {
        dup++;
        continue;
      }
      links.add(l);
    }
    return LinkExtractResult(links, dup);
  }

  /// JSON 结构提取。返回 true 表示已按结构处理（哪怕 0 条，
  /// 也不再文本乱抽）；false 表示不是链接清单形态，交回文本提取。
  static bool _fromJson(dynamic node, List<ExtractedLink> out,
      {bool nested = false}) {
    if (node is String) {
      final urls = _urlsIn(node);
      for (final u in urls) {
        out.add(ExtractedLink(u));
      }
      return urls.isNotEmpty;
    }
    if (node is List) {
      var any = false;
      for (final item in node) {
        if (_fromJson(item, out, nested: true)) any = true;
      }
      return any;
    }
    if (node is Map) {
      final map = node.map((k, v) => MapEntry('$k'.toLowerCase(), v));
      // 单个订阅本体（TVBox sites/lives、iDuanju plugins）不是
      // 链接清单：不抽内部 api，交回文本提取只会抽到 0/外层链接。
      if (!nested &&
          (map.containsKey('sites') ||
              map.containsKey('lives') ||
              map.containsKey('plugins'))) {
        return false;
      }
      final urlValue = map['url'] ?? map['link'] ?? map['href'] ?? map['api'];
      if (urlValue is String && _urlsIn(urlValue).isNotEmpty) {
        final name = '${map['name'] ?? map['title'] ?? ''}'.trim();
        for (final u in _urlsIn(urlValue)) {
          out.add(ExtractedLink(u, name));
        }
        return true;
      }
      var any = false;
      for (final key in const [
        'urls',
        'links',
        'subscriptions',
        'sources',
        'list',
        'items',
        'data',
      ]) {
        final v = map[key];
        if (v != null && _fromJson(v, out, nested: true)) any = true;
      }
      return any;
    }
    return false;
  }

  static final _urlRe =
      RegExp(r'''https?://[^\s<>"'，。；、）】」』]+''', caseSensitive: false);

  static List<String> _urlsIn(String text) => [
        for (final m in _urlRe.allMatches(text)) ..._expand(m.group(0)!),
      ];

  /// 无空格逗号/分号连写（a链接,b链接）正则会吞成一条，拆开。
  static List<String> _expand(String raw) {
    final parts = raw.split(RegExp(r'[,;](?=https?://)', caseSensitive: false));
    return parts.map(_cleanUrl).where((u) => u.isNotEmpty).toList();
  }

  /// 截掉链接尾部粘连的标点；括号配平时保留（如维基式链接）。
  static String _cleanUrl(String raw) {
    var u = raw.trim();
    // 逗号/分号后紧跟下一个链接时是分隔符不是链接的一部分
    for (final sep in const [',http://', ',https://', ';http://', ';https://']) {
      final i = u.toLowerCase().indexOf(sep);
      if (i > 0) u = u.substring(0, i);
    }
    while (u.isNotEmpty) {
      final last = u[u.length - 1];
      if ('.,;:!?|'.contains(last)) {
        u = u.substring(0, u.length - 1);
        continue;
      }
      if (last == ')' &&
          ')'.allMatches(u).length > '('.allMatches(u).length) {
        u = u.substring(0, u.length - 1);
        continue;
      }
      if (last == ']' &&
          ']'.allMatches(u).length > '['.allMatches(u).length) {
        u = u.substring(0, u.length - 1);
        continue;
      }
      break;
    }
    return u;
  }

  static void _fromText(String text, List<ExtractedLink> out) {
    final matches = _urlRe.allMatches(text).toList();
    var prevEnd = 0;
    for (final m in matches) {
      final urls = _expand(m.group(0)!);
      // 名称取本链接与上一链接之间、最后一行的文字
      final between = text.substring(prevEnd, m.start);
      prevEnd = m.end;
      final name = _cleanName(between);
      for (var i = 0; i < urls.length; i++) {
        out.add(ExtractedLink(urls[i], i == 0 ? name : ''));
      }
    }
  }

  /// 清洗链接前的名称文字：取最后一行，去编号/标点/引号，
  /// 太长或像说明文字的不当名称（自动取源名更准）。
  static String _cleanName(String between) {
    var s = between.split('\n').last.trim();
    // markdown [名字](链接
    final md = RegExp(r'\[([^\]]{1,40})\]\($').firstMatch(s);
    if (md != null) return md.group(1)!.trim();
    s = s.replaceAll(RegExp(r'^[\s\-*•·>]+'), '');
    s = s.replaceAll(RegExp(r'^\d+\s*[.、)）:：]\s*'), '');
    s = s.replaceAll(RegExp(r'[\s:：|｜,，;；\-—=]+$'), '');
    s = s.replaceAll(RegExp(r'''^["'“”‘’【\[]+|["'“”‘’】\]]+$'''), '').trim();
    if (s.isEmpty || s.length > 40) return '';
    // 含链接残片/JSON 符号/句子标点的不是名称（分享文字不当源名，
    // 否则会盖掉自动取的真源名）
    if (s.contains('http') ||
        s.contains('{') ||
        s.contains('}') ||
        s.contains('，') ||
        s.contains('。')) {
      return '';
    }
    if (const {'分享', '推荐', '链接', '订阅', '订阅链接', '源链接', '地址'}
        .contains(s)) {
      return '';
    }
    return s;
  }
}
