import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'rss_spider.dart';

/// 播客本地状态：OPML 解析、节目关闭集合、feed 分类缓存、
/// 已有单集快照。全部只存本机 SharedPreferences。
///
/// 关闭语义：节目 feed 地址进关闭集合后，展开/详情/单集
/// 列表都不再拉取该 feed（不刷新、不进新单集），只显示
/// 关闭前保存的快照单集；播放进度在别处（音乐/听书进度）
/// 不受影响。重新开启后恢复拉取并更新快照。

/// OPML 里一条订阅（outline 带 xmlUrl）。
class OpmlFeed {
  final String title;
  final String xmlUrl;
  final String htmlUrl;

  /// 所在文件夹（父 outline 的 text/title），无文件夹为空。
  final String folder;

  /// outline 的 type 属性（rss / podcast / link 等，可空）。
  final String type;
  const OpmlFeed({
    required this.title,
    required this.xmlUrl,
    this.htmlUrl = '',
    this.folder = '',
    this.type = '',
  });

  /// OPML 自带信息是否明确指向播客（type/文件夹写明）。
  bool get hintedPodcast {
    final t = type.toLowerCase();
    if (t.contains('podcast') || t.contains('audio')) return true;
    final f = folder.toLowerCase();
    return f.contains('播客') || f.contains('podcast');
  }

  /// OPML 自带信息是否明确指向文章订阅（文件夹写明）。
  bool get hintedArticle {
    final f = folder.toLowerCase();
    return f.contains('文章') ||
        f.contains('新闻') ||
        f.contains('博客') ||
        f.contains('blog') ||
        f.contains('news');
  }
}

/// 快照里的一集（关闭后保留展示/播放所需字段）。
class PodcastEpisode {
  final String id;
  final String title;
  final String mediaUrl;
  final String image;
  final String dateLabel;
  final String summary;
  const PodcastEpisode({
    required this.id,
    required this.title,
    required this.mediaUrl,
    this.image = '',
    this.dateLabel = '',
    this.summary = '',
  });

  factory PodcastEpisode.fromRss(RssEntry e) => PodcastEpisode(
        id: e.id,
        title: e.title,
        mediaUrl: e.mediaUrl,
        image: e.image,
        dateLabel: e.dateLabel,
        summary: e.summaryText.length > 200
            ? e.summaryText.substring(0, 200)
            : e.summaryText,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'mediaUrl': mediaUrl,
        'image': image,
        'dateLabel': dateLabel,
        'summary': summary,
      };

  factory PodcastEpisode.fromJson(Map<String, dynamic> j) => PodcastEpisode(
        id: '${j['id'] ?? ''}',
        title: '${j['title'] ?? ''}',
        mediaUrl: '${j['mediaUrl'] ?? ''}',
        image: '${j['image'] ?? ''}',
        dateLabel: '${j['dateLabel'] ?? ''}',
        summary: '${j['summary'] ?? ''}',
      );
}

/// 一个节目的已有单集快照（最近一次成功拉取时保存）。
class PodcastSnapshot {
  final String title;
  final String cover;
  final int updatedAtMs;
  final List<PodcastEpisode> episodes;
  const PodcastSnapshot({
    required this.title,
    this.cover = '',
    this.updatedAtMs = 0,
    this.episodes = const [],
  });
}

/// feed 分类缓存条目：kind = podcast / article。
class PodcastFeedKind {
  final String kind;
  final String title;
  final String cover;
  const PodcastFeedKind({required this.kind, this.title = '', this.cover = ''});
  bool get isPodcast => kind == 'podcast';
}

class PodcastStore {
  static const _closedKey = 'podcast_closed_v1';
  static const _kindCacheKey = 'podcast_feed_kind_v1';
  static const _articlesKey = 'podcast_opml_articles_v1';
  static const _snapshotsKey = 'podcast_snapshots_v1';

  /// 快照单集上限（防 SharedPreferences 膨胀；最新在前）。
  static const snapshotEpisodeCap = 200;

  static String normUrl(String url) => url.trim();

  // ---- OPML 解析（纯函数，无 IO）----

  static bool looksLikeOpml(String text) {
    final t = text.trim().toLowerCase();
    return t.contains('<opml') && t.contains('<outline');
  }

  /// OPML 标题（head/title），没有返回空。
  static String opmlTitle(String text) {
    final headEnd = text.toLowerCase().indexOf('<body');
    final head = headEnd > 0 ? text.substring(0, headEnd) : text;
    final m = RegExp(r'<title[^>]*>([\s\S]*?)</title>', caseSensitive: false)
        .firstMatch(head);
    if (m == null) return '';
    return _decodeEntities(m[1]!.replaceAll(RegExp(r'<[^>]+>'), ''))
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  /// 解析 OPML 全部带 xmlUrl 的 outline（文件夹嵌套跟踪）。
  /// 同一 xmlUrl 去重保留第一条。
  static List<OpmlFeed> parseOpml(String text) {
    final feeds = <OpmlFeed>[];
    final seen = <String>{};
    final folderStack = <String>[];
    // 逐个 outline 标签扫描：自闭合不入栈，成对标签入栈记文件夹。
    final tagRe = RegExp(r'<outline\b([^>]*?)(/?)>|</outline\s*>',
        caseSensitive: false);
    for (final m in tagRe.allMatches(text)) {
      final raw = m[0]!;
      if (raw.startsWith('</')) {
        if (folderStack.isNotEmpty) folderStack.removeLast();
        continue;
      }
      final attrs = _attrs(m[1] ?? '');
      final selfClosing = m[2] == '/';
      final xmlUrl = (attrs['xmlurl'] ?? '').trim();
      final title =
          (attrs['title'] ?? attrs['text'] ?? '').trim();
      if (xmlUrl.isNotEmpty) {
        if (seen.add(xmlUrl)) {
          feeds.add(OpmlFeed(
            title: title,
            xmlUrl: xmlUrl,
            htmlUrl: (attrs['htmlurl'] ?? '').trim(),
            folder: folderStack.isEmpty ? '' : folderStack.last,
            type: (attrs['type'] ?? '').trim(),
          ));
        }
        // 带 xmlUrl 的 outline 一般自闭合；成对出现时其子级
        // 不算文件夹，入栈空串保持 </outline> 对齐。
        if (!selfClosing) folderStack.add('');
      } else if (!selfClosing) {
        folderStack.add(title);
      }
    }
    return feeds;
  }

  static Map<String, String> _attrs(String raw) {
    final attrRe = RegExp(r'''([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''');
    final out = <String, String>{};
    for (final a in attrRe.allMatches(raw)) {
      out[a[1]!.toLowerCase()] = _decodeEntities(a[2] ?? a[3] ?? '');
    }
    return out;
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
    };
    named.forEach((k, v) => t = t.replaceAll(k, v));
    return t;
  }

  // ---- 关闭集合 ----

  static Future<Set<String>> loadClosed() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_closedKey) ?? const <String>[])
        .map(normUrl)
        .where((e) => e.isNotEmpty)
        .toSet();
  }

  static Future<bool> isClosed(String feedUrl) async =>
      (await loadClosed()).contains(normUrl(feedUrl));

  static Future<void> setClosed(String feedUrl, bool closed) async {
    final url = normUrl(feedUrl);
    if (url.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final set = await loadClosed();
    if (closed) {
      set.add(url);
    } else {
      set.remove(url);
    }
    await prefs.setStringList(_closedKey, set.toList()..sort());
  }

  // ---- feed 分类缓存（OPML 分流结果，避免每次展开重拉全部）----

  static Future<Map<String, PodcastFeedKind>> loadKindCache() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kindCacheKey) ?? '';
    if (raw.isEmpty) return {};
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return {};
      return {
        for (final e in data.entries)
          if (e.value is Map)
            '${e.key}': PodcastFeedKind(
              kind: '${(e.value as Map)['kind'] ?? ''}',
              title: '${(e.value as Map)['title'] ?? ''}',
              cover: '${(e.value as Map)['cover'] ?? ''}',
            ),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveKindCache(
      Map<String, PodcastFeedKind> cache) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kindCacheKey,
      jsonEncode({
        for (final e in cache.entries)
          e.key: {'kind': e.value.kind, 'title': e.value.title, 'cover': e.value.cover},
      }),
    );
  }

  // ---- OPML 文章订阅已导入集合 ----
  // 文章 feed 首次分流时写进 RSS 订阅；记下已导入地址，
  // 用户之后删掉该 RSS 订阅也不会被 OPML 展开重新塞回。

  static Future<Set<String>> loadImportedArticles() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_articlesKey) ?? const <String>[])
        .map(normUrl)
        .where((e) => e.isNotEmpty)
        .toSet();
  }

  static Future<void> saveImportedArticles(Set<String> urls) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_articlesKey, urls.toList()..sort());
  }

  // ---- 已有单集快照 ----

  static Future<PodcastSnapshot?> loadSnapshot(String feedUrl) async {
    final all = await _loadSnapshots();
    return all[normUrl(feedUrl)];
  }

  /// 快照写入串行队列：OPML 并发分类多节目同时存快照时，
  /// 读-改-写整表不互相覆盖。
  static Future<void> _snapshotWrite = Future<void>.value();

  static Future<void> saveSnapshot(
      String feedUrl, PodcastSnapshot snapshot) {
    final task =
        _snapshotWrite.then((_) => _saveSnapshotNow(feedUrl, snapshot));
    _snapshotWrite = task.catchError((_) {});
    return task;
  }

  static Future<void> _saveSnapshotNow(
      String feedUrl, PodcastSnapshot snapshot) async {
    final url = normUrl(feedUrl);
    if (url.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final all = await _loadSnapshots();
    all[url] = PodcastSnapshot(
      title: snapshot.title,
      cover: snapshot.cover,
      updatedAtMs: snapshot.updatedAtMs == 0
          ? DateTime.now().millisecondsSinceEpoch
          : snapshot.updatedAtMs,
      episodes: snapshot.episodes.take(snapshotEpisodeCap).toList(),
    );
    await prefs.setString(
      _snapshotsKey,
      jsonEncode({
        for (final e in all.entries)
          e.key: {
            'title': e.value.title,
            'cover': e.value.cover,
            'updatedAtMs': e.value.updatedAtMs,
            'episodes': [for (final ep in e.value.episodes) ep.toJson()],
          },
      }),
    );
  }

  static Future<Map<String, PodcastSnapshot>> _loadSnapshots() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_snapshotsKey) ?? '';
    if (raw.isEmpty) return {};
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return {};
      final out = <String, PodcastSnapshot>{};
      for (final e in data.entries) {
        final v = e.value;
        if (v is! Map) continue;
        out['${e.key}'] = PodcastSnapshot(
          title: '${v['title'] ?? ''}',
          cover: '${v['cover'] ?? ''}',
          updatedAtMs: (v['updatedAtMs'] as num?)?.toInt() ?? 0,
          episodes: [
            for (final ep in ((v['episodes'] as List?) ?? const []))
              if (ep is Map)
                PodcastEpisode.fromJson(ep.cast<String, dynamic>()),
          ],
        );
      }
      return out;
    } catch (_) {
      return {};
    }
  }
}
