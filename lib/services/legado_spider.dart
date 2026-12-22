import 'dart:convert';

import 'package:charset/charset.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;

import 'plugin_guard.dart';

/// Legado（阅读）小说书源引擎（纯 Dart，规则子集）。
///
/// 支持：Default/JSOUP 规则（class./id./tag./.类/#id、@链、索引、
/// !排除、&&/||/%% 组合）、@css:、JSONPath（$. / @json:）、
/// ##正则##替换、{{规则}} 模板、@@ 前缀、URL 模板
/// {{key}}/{{page}}、<,分页> 语法、,{JSON选项}（method/body/
/// headers/charset，gbk/gb2312 编解码走 package:charset）。
/// 不支持：XPath、@js/<js>、AllInOne 正则切块——命中明确抛错。
class LegadoSpider {
  final Map<String, dynamic> source;
  LegadoSpider(Map<String, dynamic> raw) : source = _normalize(raw);

  /// 旧版阅读/MyBookshelf 扁平字段（ruleSearchUrl/ruleFindUrl/
  /// ruleBookContent 等，ctmh 漫画包即此格式）归一化为新版嵌套规则；
  /// 新版格式原样返回。@js/<js> 尾巴与 @Header:{...} 后缀剥掉
  /// （JS 规则不支持，剥掉后至少主规则能跑；Referer 默认带源站）。
  static Map<String, dynamic> _normalize(Map<String, dynamic> raw) {
    final flat = raw['ruleSearchUrl'] != null ||
        raw['ruleFindUrl'] != null ||
        raw['ruleBookContent'] != null;
    if (!flat) return raw;
    final src = Map<String, dynamic>.from(raw);
    String r(String key) => _cleanRule('${raw[key] ?? ''}');
    String tpl(String key) => r(key)
        .replaceAll('searchKey', '{{key}}')
        .replaceAll('searchPage', '{{page}}');
    src['searchUrl'] = tpl('ruleSearchUrl');
    src['exploreUrl'] = tpl('ruleFindUrl');
    final search = {
      'bookList': r('ruleSearchList'),
      'name': r('ruleSearchName'),
      'author': r('ruleSearchAuthor'),
      'kind': r('ruleSearchKind'),
      'lastChapter': r('ruleSearchLastChapter'),
      'coverUrl': r('ruleSearchCoverUrl'),
      'bookUrl': r('ruleSearchNoteUrl'),
    };
    src['ruleSearch'] = search;
    src['ruleExplore'] = search;
    src['ruleBookInfo'] = {
      'name': r('ruleBookName'),
      'author': r('ruleBookAuthor'),
      'kind': r('ruleBookKind'),
      'lastChapter': r('ruleBookLastChapter'),
      'intro': r('ruleIntroduce'),
      'coverUrl': r('ruleCoverUrl'),
      'tocUrl': '',
    };
    src['ruleToc'] = {
      'chapterList': r('ruleChapterList'),
      'chapterName': r('ruleChapterName').isEmpty ? 'text' : r('ruleChapterName'),
      'chapterUrl':
          r('ruleContentUrl').isEmpty ? 'href' : r('ruleContentUrl'),
      'nextTocUrl': r('ruleChapterUrlNext'),
    };
    src['ruleContent'] = {
      'content': r('ruleBookContent'),
      'nextContentUrl': r('ruleContentUrlNext'),
      'replaceRegex': '',
    };
    final ua = '${raw['httpUserAgent'] ?? ''}'.trim();
    if (ua.isNotEmpty && raw['header'] == null) {
      src['header'] = {'User-Agent': ua};
    }
    return src;
  }

  static String _cleanRule(String rule) {
    var out = rule.trim();
    // <js>...</js> 整段去掉
    out = out.replaceAll(RegExp(r'<js>[\s\S]*?</js>'), '').trim();
    // 行尾 @js: 之后是 JS 代码，截掉
    final jsIdx = out.indexOf('@js:');
    if (jsIdx >= 0) out = out.substring(0, jsIdx).trim();
    // @Header:{...} 后缀（可带引号/嵌套一层）
    out = out.replaceAll(RegExp(r'@Header:\{[^}]*\}'), '').trim();
    // 尾部悬空组合符
    out = out.replaceAll(RegExp(r'(\|\||&&|%%|\|)\s*$'), '').trim();
    return out;
  }

  static final Map<String, Map<String, dynamic>> _cache = {};
  static void seedSource(String id, Map<String, dynamic> source) =>
      _cache[id] = source;
  static Map<String, dynamic>? cached(String id) => _cache[id];
  static void clearCache() => _cache.clear();

  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  String get _base => '${source['bookSourceUrl'] ?? ''}';

  /// 有声书源（bookSourceType=1/听书/音频）：正文规则提取的是音频地址。
  bool get isAudio {
    final t = source['bookSourceType'];
    if (t is num) return t.toInt() == 1;
    final s = '$t';
    return s.contains('听书') || s.contains('音频') || s.contains('有声');
  }

  /// 漫画源（bookSourceType=2/漫画/图片）：正文规则提取图片列表。
  bool get isComic {
    final t = source['bookSourceType'];
    if (t is num) return t.toInt() == 2;
    final s = '$t';
    return s.contains('漫画') || s.contains('图片');
  }

  Map<String, String> get _sourceHeaders {
    final headers = <String, String>{
      'User-Agent': _ua,
      if (_base.isNotEmpty) 'Referer': _base,
    };
    final raw = source['header'];
    Map? extra;
    if (raw is Map) {
      extra = raw;
    } else if (raw is String && raw.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) extra = decoded;
      } catch (_) {}
    }
    extra?.forEach((k, v) => headers['$k'] = '$v');
    return headers;
  }
  Map<String, dynamic> _rule(String key) =>
      (source[key] as Map?)?.cast<String, dynamic>() ?? {};

  Future<dynamic> invokeRaw(String method, Map<String, dynamic> args) async {
    switch (method) {
      case 'home':
        return _home();
      case 'category':
        return _category('${args['id'] ?? ''}', (args['page'] as num?)?.toInt() ?? 1);
      case 'search':
        return _search(
            '${args['keyword'] ?? ''}', (args['page'] as num?)?.toInt() ?? 1);
      case 'detail':
        return _detail('${args['id'] ?? ''}');
      case 'content':
        return _content('${args['chapterId'] ?? ''}');
      case 'pages':
        return _pages('${args['chapterId'] ?? ''}');
      default:
        throw Exception('Legado 不支持的方法 $method');
    }
  }

  // ---------- 分类 / 首页 ----------
  List<({String id, String name})> _categories() {
    final raw = '${source['exploreUrl'] ?? ''}'.trim();
    if (raw.isEmpty) return [];
    final cats = <({String id, String name})>[];
    try {
      final data = jsonDecode(raw);
      if (data is List) {
        for (final e in data.whereType<Map>()) {
          final title = '${e['title'] ?? ''}';
          final url = '${e['url'] ?? ''}';
          if (title.isNotEmpty && url.isNotEmpty) {
            cats.add((id: url, name: title));
          }
        }
        return cats;
      }
    } catch (_) {}
    for (final line in raw.split(RegExp(r'[\n\r]+'))) {
      final parts = line.split('::');
      if (parts.length >= 2 && parts[0].trim().isNotEmpty) {
        cats.add((id: parts.sublist(1).join('::').trim(), name: parts[0].trim()));
      }
    }
    return cats;
  }

  Future<Map<String, dynamic>> _home() async {
    final cats = _categories();
    if (cats.isEmpty) {
      return {
        'categories': <Map<String, String>>[],
        'items': <Map<String, dynamic>>[],
      };
    }
    final items = await _listFromUrl(cats.first.id, 1, explore: true);
    return {
      'categories': [
        for (final c in cats) {'id': c.id, 'name': c.name}
      ],
      'items': items,
    };
  }

  Future<Map<String, dynamic>> _category(String id, int page) async {
    return {'items': await _listFromUrl(id, page, explore: true)};
  }

  Future<Map<String, dynamic>> _search(String keyword, int page) async {
    final tpl = '${source['searchUrl'] ?? ''}';
    if (tpl.isEmpty) throw Exception('该书源没有搜索地址');
    final page_ = await _fetchTemplate(tpl, key: keyword, page: page);
    return {'items': _parseList(page_, _rule('ruleSearch'))};
  }

  Future<List<Map<String, dynamic>>> _listFromUrl(String tpl, int page,
      {bool explore = false}) async {
    final page_ = await _fetchTemplate(tpl, page: page);
    var rule = explore ? _rule('ruleExplore') : _rule('ruleSearch');
    if (rule.isEmpty || '${rule['bookList'] ?? ''}'.isEmpty) {
      rule = _rule('ruleSearch');
    }
    return _parseList(page_, rule);
  }

  List<Map<String, dynamic>> _parseList(
      _Page page, Map<String, dynamic> rule) {
    final listRule = '${rule['bookList'] ?? ''}';
    if (listRule.isEmpty) return [];
    final elements = _RuleEngine.getElementsDynamic(page.root, listRule);
    final items = <Map<String, dynamic>>[];
    for (final el in elements) {
      String field(String key) {
        final r = '${rule[key] ?? ''}';
        if (r.isEmpty) return '';
        return _RuleEngine.getString(el, r, page.url).trim();
      }

      final name = field('name');
      var bookUrl = field('bookUrl').split('\n').first.trim();
      if (name.isEmpty || bookUrl.isEmpty) continue;
      bookUrl = _abs(page.url, bookUrl);
      items.add({
        'id': bookUrl,
        'title': name,
        'cover': _abs(page.url, field('coverUrl').split('\n').first.trim()),
        'author': field('author'),
        'remarks': field('lastChapter').isNotEmpty
            ? field('lastChapter')
            : field('kind'),
      });
    }
    return items;
  }

  // ---------- 详情 / 目录 ----------
  Future<Map<String, dynamic>> _detail(String bookUrl) async {
    final page = await _fetchTemplate(bookUrl);
    final info = _rule('ruleBookInfo');
    String field(String key) {
      final r = '${info[key] ?? ''}';
      if (r.isEmpty) return '';
      return _RuleEngine.getString(page.root, r, page.url).trim();
    }

    final toc = _rule('ruleToc');
    var tocPage = page;
    final tocUrl = field('tocUrl').split('\n').first.trim();
    if (tocUrl.isNotEmpty) {
      tocPage = await _fetchTemplate(_abs(page.url, tocUrl));
    }
    final chapters = <Map<String, String>>[];
    final seen = <String>{};
    var current = tocPage;
    for (var i = 0; i < 20; i++) {
      final listRule = '${toc['chapterList'] ?? ''}';
      if (listRule.isEmpty) break;
      for (final el in _RuleEngine.getElementsDynamic(current.root, listRule)) {
        final nameRule = '${toc['chapterName'] ?? 'text'}';
        final urlRule = '${toc['chapterUrl'] ?? 'href'}';
        // 旧版规则 chapterList 选中的是章节容器（一组 a），
        // 展开容器内每个链接为一章。
        if (el is dom.Element && urlRule.startsWith('a@')) {
          final anchors = el.querySelectorAll('a[href]');
          if (anchors.length > 1) {
            for (final a in anchors) {
              final name = a.text.replaceAll(RegExp(r'\s+'), ' ').trim();
              final href = a.attributes['href'] ?? '';
              if (name.isEmpty || href.isEmpty) continue;
              final url = _abs(current.url, href);
              if (seen.add(url)) chapters.add({'id': url, 'name': name});
            }
            continue;
          }
        }
        final name = _RuleEngine.getString(el, nameRule, current.url).trim();
        var url = _RuleEngine.getString(el, urlRule, current.url)
            .split('\n')
            .first
            .trim();
        if (name.isEmpty || url.isEmpty) continue;
        url = _abs(current.url, url);
        if (seen.add(url)) chapters.add({'id': url, 'name': name});
      }
      final nextRule = '${toc['nextTocUrl'] ?? ''}';
      if (nextRule.isEmpty) break;
      final next = _RuleEngine.getString(current.root, nextRule, current.url)
          .split('\n')
          .first
          .trim();
      if (next.isEmpty) break;
      final nextAbs = _abs(current.url, next);
      if (nextAbs == current.url) break;
      current = await _fetchTemplate(nextAbs);
    }
    return {
      'title': field('name'),
      'cover': _abs(page.url, field('coverUrl').split('\n').first.trim()),
      'desc': field('intro'),
      'author': field('author'),
      'chapters': chapters,
    };
  }

  // ---------- 正文 / 有声书音频 ----------
  static final _audioExtRe =
      RegExp(r'\.(mp3|m4a|aac|wav|ogg|flac|m3u8)(\?|#|$)', caseSensitive: false);

  Future<Map<String, dynamic>> _content(String chapterUrl) async {
    if (isAudio) return _audioContent(chapterUrl);
    final rule = _rule('ruleContent');
    final contentRule = '${rule['content'] ?? ''}';
    if (contentRule.isEmpty) throw Exception('该书源没有正文规则');
    final paragraphs = <String>[];
    final images = <String>[];
    final visited = <String>{};
    var url = chapterUrl;
    for (var i = 0; i < 10; i++) {
      if (!visited.add(url)) break;
      final page = await _fetchTemplate(url);
      var html = _RuleEngine.getString(page.root, contentRule, page.url);
      final replace = '${rule['replaceRegex'] ?? ''}';
      if (replace.isNotEmpty) html = _RuleEngine.applyReplace(html, replace);
      for (final m
          in RegExp(r'''<img[^>]+src=["']([^"']+)["']''').allMatches(html)) {
        images.add(_abs(page.url, m.group(1)!));
      }
      paragraphs.addAll(_htmlToParagraphs(html));
      final nextRule = '${rule['nextContentUrl'] ?? ''}';
      if (nextRule.isEmpty) break;
      final next = _RuleEngine.getString(page.root, nextRule, page.url)
          .split('\n')
          .first
          .trim();
      if (next.isEmpty) break;
      url = _abs(page.url, next);
    }
    if (paragraphs.isEmpty && images.isEmpty) {
      throw Exception('正文为空（规则未命中）');
    }
    return {
      'title': '',
      'paragraphs': [
        for (var i = 0; i < paragraphs.length; i++)
          {'index': i, 'text': paragraphs[i]}
      ],
      'images': [
        for (final u in images) {'url': u}
      ],
    };
  }

  /// 漫画章节图片：ruleBookContent 提取图片地址列表，
  /// nextContentUrl 简单规则时跟随分页（@js 分页已在归一化剥掉）。
  Future<Map<String, dynamic>> _pages(String chapterUrl) async {
    final rule = _rule('ruleContent');
    final contentRule = '${rule['content'] ?? ''}';
    if (contentRule.isEmpty) throw Exception('该漫画源没有图片规则');
    final images = <String>[];
    final seen = <String>{};
    final visited = <String>{};
    var url = chapterUrl;
    for (var i = 0; i < 20; i++) {
      if (!visited.add(url)) break;
      final page = await _fetchTemplate(url);
      var values = _RuleEngine.getStringList(page.root, contentRule, page.url);
      // 规则结果可能是整段 HTML：从中抽 img src
      if (values.length == 1 && values.first.contains('<img')) {
        values = [
          for (final m in RegExp(r"""<(?:img|amp-img)[^>]+(?:data-src|src)=["']([^"']+)["']""")
              .allMatches(values.first))
            m.group(1)!
        ];
      }
      for (final v in values) {
        for (final part in v.split(RegExp(r'[\n,;]'))) {
          final u = part.trim();
          if (u.isEmpty || u.contains(' ')) continue;
          final abs = _abs(page.url, u);
          if (abs.startsWith('http') && seen.add(abs)) images.add(abs);
        }
      }
      final nextRule = '${rule['nextContentUrl'] ?? ''}';
      if (nextRule.isEmpty) break;
      String next;
      try {
        next = _RuleEngine.getString(page.root, nextRule, page.url)
            .split('\n')
            .first
            .trim();
      } catch (_) {
        break;
      }
      if (next.isEmpty) break;
      final nextAbs = _abs(page.url, next);
      if (nextAbs == url) break;
      url = nextAbs;
    }
    if (images.isEmpty) {
      // 规则未命中兜底：整页抽 amp-img/img 的 src/data-src
      // （包子漫画已从 data-src 改 src，旧规则抽不到）。
      try {
        final page = await _fetchTemplate(chapterUrl);
        for (final m in RegExp(
                r'''<(?:amp-img|img)[^>]+(?:data-src|src)=["']([^"']+)["']''')
            .allMatches(_pageHtml(page))) {
          final abs = _abs(page.url, m.group(1)!);
          if (abs.startsWith('http') && seen.add(abs)) images.add(abs);
        }
      } catch (_) {}
    }
    if (images.isEmpty) throw Exception('这一话没有图片（规则未命中）');
    return {
      'images': [
        for (final u in images) {'url': u}
      ],
      'headers': _sourceHeaders,
    };
  }

  /// 有声书：按 Legado 语义，content 规则结果若是 http 链接即音频地址；
  /// 结果是页面 HTML 时从中提取音频链接（audio/source 标签、直链后缀）。
  Future<Map<String, dynamic>> _audioContent(String chapterUrl) async {
    Map<String, dynamic> done(String url) => {
          'title': '',
          'paragraphs': <Map<String, dynamic>>[],
          'images': <Map<String, dynamic>>[],
          'audioUrl': url,
          'headers': _sourceHeaders,
        };
    // 章节地址本身就是音频直链
    if (_audioExtRe.hasMatch(chapterUrl)) return done(chapterUrl);
    final rule = _rule('ruleContent');
    final contentRule = '${rule['content'] ?? ''}';
    final page = await _fetchTemplate(chapterUrl);
    var result = '';
    if (contentRule.isNotEmpty) {
      result = _RuleEngine.getString(page.root, contentRule, page.url).trim();
      final replace = '${rule['replaceRegex'] ?? ''}';
      if (replace.isNotEmpty) {
        result = _RuleEngine.applyReplace(result, replace).trim();
      }
    }
    // 规则结果直接是链接（可多行，取第一行）
    final firstLine = result.split('\n').first.trim();
    if (firstLine.startsWith('http') && !firstLine.contains(' ')) {
      return done(_abs(page.url, firstLine));
    }
    // 结果是 HTML 或规则未命中：在结果与整页里找音频链接
    final haystacks = [result, _pageHtml(page)];
    final patterns = [
      RegExp(r'''<(?:audio|source)[^>]+src=["']([^"']+)["']''',
          caseSensitive: false),
      RegExp(r'''["'](https?://[^"'\s]+\.(?:mp3|m4a|aac|wav|ogg|flac|m3u8)(?:\?[^"'\s]*)?)["']''',
          caseSensitive: false),
      RegExp(r'''(https?://[^\s"'<>]+\.(?:mp3|m4a|aac|wav|ogg|flac|m3u8)(?:\?[^\s"'<>]*)?)''',
          caseSensitive: false),
    ];
    for (final hay in haystacks) {
      if (hay.isEmpty) continue;
      for (final re in patterns) {
        final m = re.firstMatch(hay);
        if (m != null) return done(_abs(page.url, _unescape(m.group(1)!)));
      }
    }
    throw Exception('未解析到音频地址（正文规则未命中音频链接）');
  }

  String _pageHtml(_Page page) {
    final root = page.root;
    if (root is dom.Document) return root.outerHtml;
    try {
      return jsonEncode(root);
    } catch (_) {
      return '';
    }
  }

  List<String> _htmlToParagraphs(String html) {
    var t = html
        .replaceAll(RegExp(r'<script[\s\S]*?</script>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(
            RegExp(r'</(p|div|li|h[1-6]|tr)>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '');
    t = _unescape(t);
    return t
        .split('\n')
        .map((s) => s.replaceAll(RegExp(r'[\s　]+'), ' ').trim())
        .where((s) => s.isNotEmpty)
        .toList();
  }

  String _unescape(String s) => s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAllMapped(RegExp(r'&#(\d+);'),
          (m) => String.fromCharCode(int.parse(m.group(1)!)));

  String _abs(String base, String url) {
    if (url.isEmpty) return '';
    try {
      return Uri.parse(base).resolve(url).toString();
    } catch (_) {
      return url;
    }
  }

  // ---------- 请求 / URL 模板 ----------
  Future<_Page> _fetchTemplate(String tpl,
      {String key = '', int page = 1}) async {
    var urlTpl = tpl.trim();
    var options = <String, dynamic>{};
    final optMatch = RegExp(r',\s*\{').firstMatch(urlTpl);
    if (optMatch != null) {
      final optText = urlTpl.substring(optMatch.start + 1).trim();
      try {
        final decoded = jsonDecode(optText);
        if (decoded is Map) {
          options = decoded.cast<String, dynamic>();
          urlTpl = urlTpl.substring(0, optMatch.start).trim();
        }
      } catch (_) {}
    }
    final charset = '${options['charset'] ?? ''}'.toLowerCase();
    String fill(String s, {bool encodeKey = false}) {
      var out = s.replaceAllMapped(
          RegExp(r'<([^<>]*),([^<>]*)>'),
          (m) => page <= 1 ? m.group(1)! : m.group(2)!);
      out = out.replaceAll('{{page}}', '$page');
      out = out.replaceAll('{{key}}',
          encodeKey ? _percentEncode(key, charset) : key);
      if (out.contains('{{')) {
        throw Exception('该书源 URL 模板含 JS 表达式，暂不支持');
      }
      return out;
    }

    final url = _abs(_base, fill(urlTpl, encodeKey: true));
    final method = '${options['method'] ?? 'GET'}'.toUpperCase();
    final headers = _sourceHeaders;
    if (options['headers'] is Map) {
      (options['headers'] as Map)
          .forEach((k, v) => headers['$k'] = '$v');
    }
    final body = method == 'POST'
        ? fill('${options['body'] ?? ''}', encodeKey: true)
        : '';
    if (method == 'POST') {
      headers.putIfAbsent(
          'Content-Type', () => 'application/x-www-form-urlencoded');
    }
    Future<http.Response> send() async {
      final uri = Uri.parse(url);
      final saved = await PluginGuard.cookieFor(uri.host);
      final h = Map<String, String>.from(headers);
      if (saved.isNotEmpty) {
        final existing = h.entries
            .where((e) => e.key.toLowerCase() == 'cookie')
            .map((e) => e.value)
            .firstOrNull;
        h.removeWhere((k, _) => k.toLowerCase() == 'cookie');
        h['Cookie'] = PluginGuard.mergeCookie(existing ?? '', saved);
      }
      return method == 'POST'
          ? http
              .post(uri, headers: h, body: _encodeBytes(body, charset))
              .timeout(const Duration(seconds: 15))
          : http.get(uri, headers: h).timeout(const Duration(seconds: 15));
    }

    var resp = await send();
    // 真人验证：403/验证码/Cloudflare 特征时弹 WebView，拿到
    // cookie 后重试一次，而不是直接报错空白。
    if (PluginGuard.isChallenge(
        status: resp.statusCode,
        headers: resp.headers,
        bodyText: utf8.decode(resp.bodyBytes, allowMalformed: true))) {
      final solved = await PluginGuard.solveChallenge(
        ctx: PluginGuardContext(
            key: '${source['bookSourceUrl'] ?? url}',
            name: '${source['bookSourceName'] ?? '书源'}'),
        url: url,
        method: method,
        headers: headers,
        body: body,
      );
      if (solved?.fetched != null &&
          !PluginGuard.isChallenge(
              status: solved!.fetched!.status,
              headers: solved.fetched!.headers,
              bodyText: utf8.decode(solved.fetched!.bytes,
                  allowMalformed: true))) {
        final f = solved.fetched!;
        resp = http.Response.bytes(f.bytes, f.status, headers: f.headers);
      } else if (solved != null && solved.cookie.isNotEmpty) {
        resp = await send();
      }
    }
    if (resp.statusCode >= 400) {
      throw Exception('HTTP ${resp.statusCode} $url');
    }
    final text = _decodeBytes(resp.bodyBytes, charset, resp.headers);
    final finalUrl = resp.request?.url.toString() ?? url;
    dynamic root;
    final trimmed = text.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        root = jsonDecode(text);
      } catch (_) {
        root = html_parser.parse(text);
      }
    } else {
      root = html_parser.parse(text);
    }
    return _Page(root, finalUrl);
  }

  List<int> _encodeBytes(String s, String charset) {
    if (charset.contains('gb')) return gbk.encode(s);
    return utf8.encode(s);
  }

  String _decodeBytes(
      List<int> bytes, String charset, Map<String, String> headers) {
    var cs = charset;
    if (cs.isEmpty) {
      final ct = headers['content-type'] ?? '';
      final m = RegExp(r'charset=([\w-]+)').firstMatch(ct);
      if (m != null) cs = m.group(1)!.toLowerCase();
    }
    if (cs.isEmpty) {
      final head = latin1.decode(bytes.take(2048).toList(),
          allowInvalid: true);
      final m = RegExp(r'charset=["' "'" r']?([\w-]+)').firstMatch(head);
      if (m != null) cs = m.group(1)!.toLowerCase();
    }
    if (cs.contains('gb')) {
      try {
        return gbk.decode(bytes);
      } catch (_) {}
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  String _percentEncode(String s, String charset) {
    final bytes = _encodeBytes(s, charset);
    final sb = StringBuffer();
    for (final b in bytes) {
      final ch = String.fromCharCode(b);
      if (RegExp(r'[A-Za-z0-9\-_.~]').hasMatch(ch)) {
        sb.write(ch);
      } else {
        sb.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return sb.toString();
  }
}

class _Page {
  final dynamic root; // dom.Document 或 JSON 值
  final String url;
  _Page(this.root, this.url);
}

/// 规则引擎：ctx 为 dom.Element / dom.Document / JSON 值。
class _RuleEngine {
  static String getString(dynamic ctx, String rule, String baseUrl) {
    final list = getStringList(ctx, rule, baseUrl);
    return list.join('\n');
  }

  static List<String> getStringList(dynamic ctx, String rule, String baseUrl,
      [int depth = 0]) {
    if (depth > 50) throw Exception('书源规则递归过深（>50），已中止: $rule');
    var r = rule.trim();
    if (r.isEmpty) return [];
    // {{规则}} 模板（含字面文本混合）
    if (r.contains('{{') && r.contains('}}')) {
      final out = r.replaceAllMapped(RegExp(r'\{\{([\s\S]*?)\}\}'), (m) {
        var inner = m.group(1)!.trim();
        if (inner.startsWith('@@')) inner = inner.substring(2);
        if (inner == 'key' || inner == 'page') return m.group(0)!;
        return getStringList(ctx, inner, baseUrl, depth + 1).join('\n');
      });
      return [out];
    }
    // 组合 && || %%
    final combo = _splitCombo(r);
    if (combo != null) {
      final (op, parts) = combo;
      final lists = [for (final p in parts) getStringList(ctx, p, baseUrl, depth + 1)];
      switch (op) {
        case '||':
        case '|':
          for (final l in lists) {
            if (l.any((s) => s.trim().isNotEmpty)) return l;
          }
          return [];
        case '%%':
          final out = <String>[];
          final maxLen =
              lists.fold(0, (a, l) => l.length > a ? l.length : a);
          for (var i = 0; i < maxLen; i++) {
            for (final l in lists) {
              if (i < l.length) out.add(l[i]);
            }
          }
          return out;
        default: // &&
          return [for (final l in lists) ...l];
      }
    }
    // ## 正则替换后缀
    final hashIdx = r.indexOf('##');
    String? replacePart;
    if (hashIdx >= 0) {
      replacePart = r.substring(hashIdx + 2);
      r = r.substring(0, hashIdx);
    }
    var values = _evalSingle(ctx, r);
    if (replacePart != null) {
      values = [for (final v in values) applyReplace(v, replacePart)];
    }
    return values;
  }

  /// ##pattern##replacement 或 replaceRegex 字段（同格式或裸正则删除）。
  static String applyReplace(String value, String replacePart) {
    var part = replacePart;
    if (part.startsWith('##')) part = part.substring(2);
    final seg = part.split('##');
    final pattern = seg[0];
    final replacement = seg.length > 1 ? seg[1] : '';
    if (pattern.isEmpty) return value;
    try {
      return value.replaceAllMapped(RegExp(pattern), (m) {
        var out = replacement;
        for (var i = 1; i <= m.groupCount; i++) {
          out = out.replaceAll('\$$i', m.group(i) ?? '');
        }
        return out;
      });
    } catch (_) {
      return value;
    }
  }

  static (String, List<String>)? _splitCombo(String r) {
    for (final op in ['&&', '||', '%%', '|']) {
      if (!r.contains(op)) continue;
      final parts = <String>[];
      var depth = 0;
      var start = 0;
      for (var i = 0; i < r.length; i++) {
        final c = r[i];
        if (c == '[') depth++;
        if (c == ']') depth--;
        if (depth == 0 && r.startsWith(op, i)) {
          parts.add(r.substring(start, i));
          i += op.length - 1;
          start = i + 1;
        }
      }
      if (parts.isNotEmpty) {
        parts.add(r.substring(start));
        return (op, parts.map((p) => p.trim()).toList());
      }
    }
    return null;
  }

  static List<String> _evalSingle(dynamic ctx, String r) {
    var rule = r.trim();
    if (rule.startsWith('@@')) rule = rule.substring(2);
    if (rule.startsWith('@js:') ||
        rule.contains('<js>') ||
        rule.toLowerCase().startsWith('@xpath:') ||
        rule.startsWith('//')) {
      throw Exception('该书源规则暂不支持（XPath/JS）: $r');
    }
    if (rule.toLowerCase().startsWith('@json:')) {
      return _jsonPath(ctx, rule.substring(6).trim())
          .map((v) => '$v')
          .toList();
    }
    if (rule.startsWith(r'$.') || rule == r'$') {
      return _jsonPath(ctx, rule).map((v) => '$v').toList();
    }
    if (rule.toLowerCase().startsWith('@css:')) {
      return _evalCss(ctx, rule.substring(5).trim());
    }
    if (ctx is! dom.Element && ctx is! dom.Document) {
      // JSON 上下文里 Default 规则按 JSONPath 解释（字段名链）
      return _jsonPath(ctx, '\$.${rule.replaceAll('@', '.')}')
          .map((v) => '$v')
          .toList();
    }
    final segments = rule.split('@').map((s) => s.trim()).toList();
    var elements = <dom.Element>[_asElement(ctx)];
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final isLast = i == segments.length - 1;
      if (isLast && _isExtractor(seg)) {
        return [for (final el in elements) _extract(el, seg)];
      }
      elements = _select(elements, seg);
      if (elements.isEmpty) return [];
    }
    // 无提取段：取文本
    return [for (final el in elements) _text(el)];
  }

  static List<dom.Element> getElements(dynamic ctx, String rule,
      [int depth = 0]) {
    if (depth > 50) throw Exception('书源规则递归过深（>50），已中止: $rule');
    var r = rule.trim();
    if (r.startsWith('@@')) r = r.substring(2);
    if (r.startsWith('@js:') ||
        r.contains('<js>') ||
        r.toLowerCase().startsWith('@xpath:') ||
        r.startsWith('//') ||
        r.startsWith(':')) {
      throw Exception('该书源规则暂不支持（XPath/JS/AllInOne）: $rule');
    }
    final combo = _splitCombo(r);
    if (combo != null) {
      final (op, parts) = combo;
      final lists = [for (final p in parts) getElements(ctx, p, depth + 1)];
      if (op == '||' || op == '|') {
        for (final l in lists) {
          if (l.isNotEmpty) return l;
        }
        return [];
      }
      if (op == '%%') {
        final out = <dom.Element>[];
        final maxLen = lists.fold(0, (a, l) => l.length > a ? l.length : a);
        for (var i = 0; i < maxLen; i++) {
          for (final l in lists) {
            if (i < l.length) out.add(l[i]);
          }
        }
        return out;
      }
      return [for (final l in lists) ...l];
    }
    if (r.toLowerCase().startsWith('@css:')) {
      final root = _asElement(ctx);
      try {
        return root.querySelectorAll(r.substring(5).trim());
      } catch (_) {
        return [];
      }
    }
    if (ctx is! dom.Element && ctx is! dom.Document) return [];
    var elements = <dom.Element>[_asElement(ctx)];
    for (final seg in r.split('@').map((s) => s.trim())) {
      elements = _select(elements, seg);
      if (elements.isEmpty) break;
    }
    return elements;
  }

  /// 列表元素（HTML 元素或 JSON 值）：API 类源的 bookList/
  /// chapterList 是 JSONPath（$.data.list / data.chapters /
  /// -$.data.chapters.*.*.*，'-' 前缀表示倒序）。
  static List<dynamic> getElementsDynamic(dynamic ctx, String rule) {
    var r = rule.trim();
    var reverse = false;
    if (r.startsWith('-')) {
      reverse = true;
      r = r.substring(1).trim();
    }
    final isJsonRule = ctx is! dom.Element && ctx is! dom.Document ||
        r.startsWith(r'$') ||
        r.startsWith('*.') ||
        r.toLowerCase().startsWith('@json:');
    List<dynamic> out;
    if (isJsonRule) {
      final combo = _splitCombo(r);
      if (combo != null && (combo.$1 == '||' || combo.$1 == '|')) {
        out = [];
        for (final part in combo.$2) {
          out = getElementsDynamic(ctx, part);
          if (out.isNotEmpty) break;
        }
      } else {
        var path = r;
        if (path.toLowerCase().startsWith('@json:')) {
          path = path.substring(6).trim();
        }
        out = _jsonPath(ctx, path);
        // 结果是单个列表时摊平（$.data.list 指向数组）
        if (out.length == 1 && out.first is List) {
          out = List<dynamic>.from(out.first as List);
        }
      }
    } else {
      out = getElements(ctx, r);
    }
    return reverse ? out.reversed.toList() : out;
  }

  static dom.Element _asElement(dynamic ctx) {
    if (ctx is dom.Document) return ctx.documentElement ?? ctx.body!;
    return ctx as dom.Element;
  }

  static bool _isExtractor(String seg) {
    const known = {'text', 'textnodes', 'html', 'owntext', 'all'};
    if (known.contains(seg.toLowerCase())) return true;
    // 属性名：纯字母/连字符且不是已知选择器前缀
    if (RegExp(r'^[A-Za-z][A-Za-z0-9-]*$').hasMatch(seg)) {
      // 常见属性或 data-*；标签名在末段按属性取不到会返回空，
      // 但 chapterUrl=href、chapterName=text 这类裸提取靠它。
      const attrs = {
        'href', 'src', 'title', 'alt', 'value', 'content', 'data-src',
        'data-original', 'poster', 'id', 'class', 'name', 'rel'
      };
      return attrs.contains(seg.toLowerCase()) || seg.contains('-');
    }
    return false;
  }

  static String _extract(dom.Element el, String seg) {
    switch (seg.toLowerCase()) {
      case 'text':
      case 'all':
        return _text(el);
      case 'owntext':
        return el.nodes
            .where((n) => n.nodeType == dom.Node.TEXT_NODE)
            .map((n) => n.text ?? '')
            .join(' ')
            .trim();
      case 'textnodes':
        return el.nodes
            .where((n) => n.nodeType == dom.Node.TEXT_NODE)
            .map((n) => (n.text ?? '').trim())
            .where((s) => s.isNotEmpty)
            .join('\n');
      case 'html':
        return el.innerHtml;
      default:
        return el.attributes[seg] ?? '';
    }
  }

  static String _text(dom.Element el) =>
      el.text.replaceAll(RegExp(r'\s+'), ' ').trim();

  /// 单段选择：class.x / id.x / tag.a / .x / #x / 标签名 / children，
  /// 可带索引 .0 .-1 [0:3] 与 !排除。
  static List<dom.Element> _select(List<dom.Element> parents, String segRaw) {
    var seg = segRaw.trim();
    if (seg.isEmpty) return parents;
    // !排除：tag.li!0!2 或 class.x![0:2]
    final exclude = <int>{};
    final bangParts = seg.split('!');
    if (bangParts.length > 1) {
      seg = bangParts[0];
      for (final p in bangParts.sublist(1)) {
        final range = RegExp(r'\[?(-?\d+):(-?\d*)\]?').firstMatch(p);
        if (range != null && p.contains(':')) {
          final a = int.parse(range.group(1)!);
          final b = range.group(2)!.isEmpty
              ? a + 1
              : int.parse(range.group(2)!);
          for (var i = a; i < b; i++) {
            exclude.add(i);
          }
        } else {
          final v = int.tryParse(p.replaceAll(RegExp(r'[\[\]]'), ''));
          if (v != null) exclude.add(v);
        }
      }
    }
    // 索引后缀 [a:b] / [n]
    int? idxStart;
    int? idxEnd;
    var singleIdx = false;
    final bracket = RegExp(r'\[(-?\d*)(?::(-?\d*))?\]$').firstMatch(seg);
    if (bracket != null) {
      seg = seg.substring(0, bracket.start);
      if (bracket.group(2) != null || seg.isEmpty) {
        idxStart =
            bracket.group(1)!.isEmpty ? 0 : int.parse(bracket.group(1)!);
        idxEnd = bracket.group(2) == null || bracket.group(2)!.isEmpty
            ? null
            : int.parse(bracket.group(2)!);
      } else {
        idxStart = int.parse(bracket.group(1)!);
        singleIdx = true;
      }
    }
    // .数字 索引后缀（p.-1 / class.foo.0），但 class.foo 本身不算
    if (idxStart == null) {
      final dotIdx = RegExp(r'\.(-?\d+)$').firstMatch(seg);
      if (dotIdx != null) {
        final head = seg.substring(0, dotIdx.start);
        // head 须是选择器（tag/class.x/id.x/.x/#x），纯数字段不处理
        if (head.isNotEmpty) {
          seg = head;
          idxStart = int.parse(dotIdx.group(1)!);
          singleIdx = true;
        }
      }
    }

    String? css;
    final lower = seg.toLowerCase();
    if (lower == 'children') {
      css = null;
    } else if (lower.startsWith('class.')) {
      css = '.${seg.substring(6).split('.').join('.')}';
    } else if (lower.startsWith('id.')) {
      css = '#${seg.substring(3)}';
    } else if (lower.startsWith('tag.')) {
      css = seg.substring(4);
    } else if (seg.startsWith('.') || seg.startsWith('#')) {
      css = seg;
    } else {
      css = seg; // 标签名或复合 CSS
    }

    final out = <dom.Element>[];
    for (final parent in parents) {
      List<dom.Element> found;
      if (css == null) {
        found = parent.children;
      } else {
        try {
          found = parent.querySelectorAll(css);
        } catch (_) {
          found = [];
        }
        if (found.isEmpty && _matches(parent, css)) found = [parent];
      }
      out.addAll(_applyIndex(found, idxStart, idxEnd, singleIdx, exclude));
    }
    return out;
  }

  static bool _matches(dom.Element el, String css) {
    // package:html 的 Element 没有 matches()，用父级 querySelectorAll 比对
    try {
      final parent = el.parent;
      if (parent == null) return false;
      return parent.querySelectorAll(css).contains(el);
    } catch (_) {
      return false;
    }
  }

  static List<dom.Element> _applyIndex(List<dom.Element> list, int? start,
      int? end, bool single, Set<int> exclude) {
    var result = list;
    if (start != null) {
      final n = list.length;
      int norm(int i) => i < 0 ? n + i : i;
      if (single) {
        final i = norm(start);
        result = (i >= 0 && i < n) ? [list[i]] : [];
      } else {
        final a = norm(start).clamp(0, n);
        final b = end == null ? n : norm(end).clamp(0, n);
        result = a < b ? list.sublist(a, b) : [];
      }
    }
    if (exclude.isNotEmpty) {
      final n = list.length;
      final ex = exclude.map((i) => i < 0 ? n + i : i).toSet();
      result = [
        for (var i = 0; i < result.length; i++)
          if (!ex.contains(list.indexOf(result[i]))) result[i]
      ];
    }
    return result;
  }

  static List<String> _evalCss(dynamic ctx, String rule) {
    // @css:选择器[@提取段]
    var selector = rule;
    String? extractor;
    final lastAt = rule.lastIndexOf('@');
    if (lastAt > 0) {
      final tail = rule.substring(lastAt + 1).trim();
      final head = rule.substring(0, lastAt);
      if (_isExtractor(tail) &&
          '['.allMatches(head).length == ']'.allMatches(head).length) {
        selector = head.trim();
        extractor = tail;
      }
    }
    final root = _asElement(ctx);
    List<dom.Element> found;
    try {
      found = root.querySelectorAll(selector);
    } catch (_) {
      return [];
    }
    if (found.isEmpty && _matches(root, selector)) found = [root];
    return [
      for (final el in found)
        extractor == null ? _text(el) : _extract(el, extractor)
    ];
  }

  /// JSONPath 子集：$.a.b[0] / $..a / $.a[*].b / $['a']
  static List<dynamic> _jsonPath(dynamic ctx, String path) {
    var p = path.trim();
    if (p == r'$') return [ctx];
    if (p.startsWith('*.')) p = '\$${p.substring(1)}';
    if (!p.startsWith(r'$')) p = '\$.$p';
    var current = <dynamic>[ctx];
    var i = 1;
    while (i < p.length) {
      if (p.startsWith('..', i)) {
        i += 2;
        final m = RegExp(r'[A-Za-z0-9_]+').matchAsPrefix(p, i);
        if (m == null) break;
        final key = m.group(0)!;
        i = m.end;
        final next = <dynamic>[];
        void walk(dynamic v) {
          if (v is Map) {
            if (v.containsKey(key)) next.add(v[key]);
            v.values.forEach(walk);
          } else if (v is List) {
            v.forEach(walk);
          }
        }

        current.forEach(walk);
        current = next;
      } else if (p[i] == '.') {
        i++;
        if (i < p.length && p[i] == '*') {
          i++;
          current = [
            for (final v in current)
              if (v is Map) ...v.values else if (v is List) ...v
          ];
          continue;
        }
        final m = RegExp(r'[A-Za-z0-9_]+').matchAsPrefix(p, i);
        if (m == null) break;
        final key = m.group(0)!;
        i = m.end;
        current = [
          for (final v in current)
            if (v is Map && v.containsKey(key)) v[key]
        ];
      } else if (p[i] == '[') {
        final close = p.indexOf(']', i);
        if (close < 0) break;
        final inside = p.substring(i + 1, close).trim();
        i = close + 1;
        if (inside == '*') {
          current = [
            for (final v in current)
              if (v is List) ...v else if (v is Map) ...v.values
          ];
        } else if (inside.startsWith("'") || inside.startsWith('"')) {
          final key = inside.substring(1, inside.length - 1);
          current = [
            for (final v in current)
              if (v is Map && v.containsKey(key)) v[key]
          ];
        } else {
          final idx = int.tryParse(inside);
          if (idx == null) break;
          current = [
            for (final v in current)
              if (v is List && idx >= 0 && idx < v.length) v[idx]
          ];
        }
      } else {
        break;
      }
      if (current.isEmpty) break;
    }
    return current;
  }
}
