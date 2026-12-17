import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'idj_spider.dart';
import 'store.dart';
import 'tvbox.dart';

/// 音乐 / 漫画 / 小说源：添加（链接或文件）、格式识别、展开与调用。
///
/// 本版引擎：iDuanju 三类插件（订阅按 type 分流、单插件文件/链接）。
/// Venera 漫画 / Legado 小说 / LX 音乐格式可导入识别并保存，
/// 引擎按 LX → Venera → Legado 顺序后续版本接入，界面会明确提示。
enum MediaKind { music, comic, novel }

extension MediaKindX on MediaKind {
  String get label => switch (this) {
        MediaKind.music => '音乐',
        MediaKind.comic => '漫画',
        MediaKind.novel => '小说',
      };
  String get typeName => name; // iDuanju manifest.type 同名
  String get storeKey => 'media_sources_$name';
}

class MediaSourceEntry {
  final MediaKind kind;
  final String name;

  /// http(s) 链接或 file:// 本地路径。
  final String origin;

  /// idj-sub / idj-plugin / venera / venera-repo / legado / lx
  final String format;
  final int addedAtMs;

  const MediaSourceEntry({
    required this.kind,
    required this.name,
    required this.origin,
    required this.format,
    required this.addedAtMs,
  });

  bool get isFile => origin.startsWith('file://');
  String get key => '${kind.name}|$origin';

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'name': name,
        'origin': origin,
        'format': format,
        'addedAtMs': addedAtMs,
      };

  factory MediaSourceEntry.fromJson(Map<String, dynamic> j) =>
      MediaSourceEntry(
        kind: MediaKind.values.firstWhere((k) => k.name == j['kind'],
            orElse: () => MediaKind.comic),
        name: '${j['name'] ?? ''}',
        origin: '${j['origin'] ?? ''}',
        format: '${j['format'] ?? ''}',
        addedAtMs: (j['addedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// 展开后的一个可运行插件（iDuanju）。
class MediaPlugin {
  final String name;

  /// manifest 链接，或本地插件的 'local:<标识>'。
  final String manifestUrl;
  final String type;
  final bool adult;

  const MediaPlugin({
    required this.name,
    required this.manifestUrl,
    required this.type,
    this.adult = false,
  });

  Map<String, dynamic> toJson() =>
      {'name': name, 'manifestUrl': manifestUrl, 'type': type};

  factory MediaPlugin.fromJson(Map<String, dynamic> j) => MediaPlugin(
        name: '${j['name'] ?? ''}',
        manifestUrl: '${j['manifestUrl'] ?? ''}',
        type: '${j['type'] ?? ''}',
      );
}

class MediaItem {
  final String id;
  final String title;
  final String cover;
  final String remarks;
  final String author;
  const MediaItem({
    required this.id,
    required this.title,
    this.cover = '',
    this.remarks = '',
    this.author = '',
  });
}

class MediaChapter {
  final String id;
  final String name;
  const MediaChapter({required this.id, required this.name});
}

class MediaSources {
  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  static Future<List<MediaSourceEntry>> load(MediaKind kind) async {
    final list = (await Store.loadJsonList(kind.storeKey))
        .map(MediaSourceEntry.fromJson)
        .toList();
    list.sort((a, b) => a.addedAtMs.compareTo(b.addedAtMs));
    return list;
  }

  static Future<void> save(
      MediaKind kind, List<MediaSourceEntry> list) async {
    await Store.saveJsonList(
        kind.storeKey, list.map((e) => e.toJson()).toList());
  }

  /// 拉取链接或读取本地文件原文。
  static Future<String> fetchText(String origin) async {
    if (origin.startsWith('file://')) {
      return File(Uri.parse(origin).toFilePath()).readAsString();
    }
    final resp = await http
        .get(Uri.parse(TvBox.normalizeUrl(origin)),
            headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 25));
    if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  /// 内容特征识别格式（文件与链接共用，内容优先于扩展名）。
  static String detectFormat(String text) {
    final t = text.trim();
    if (t.startsWith('gz_')) return 'lx';
    try {
      final data = jsonDecode(t);
      if (data is Map) {
        if (data['plugins'] is List) return 'idj-sub';
        if (data['manifest'] is Map && data['files'] is Map) {
          return 'idj-plugin';
        }
        if (data['bookSourceName'] != null &&
            data['bookSourceUrl'] != null) {
          return 'legado';
        }
      }
      if (data is List && data.isNotEmpty) {
        final maps = data.whereType<Map>().toList();
        final first = maps.isEmpty ? null : maps.first;
        if (first != null) {
          if (first['bookSourceName'] != null) return 'legado';
          if (first['fileName'] != null && first['key'] != null) {
            return 'venera-repo';
          }
        }
      }
    } catch (_) {}
    if (t.contains('extends ComicSource')) return 'venera';
    if (t.contains('globalThis.lx') ||
        (t.contains('EVENT_NAMES') && t.contains('musicUrl'))) {
      return 'lx';
    }
    return 'unknown';
  }

  static String formatLabel(String format) => switch (format) {
        'idj-sub' => 'iDuanju 订阅',
        'idj-plugin' => 'iDuanju 插件',
        'venera' => 'Venera 漫画源',
        'venera-repo' => 'Venera 仓库',
        'legado' => 'Legado 书源',
        'lx' => 'LX 音源',
        _ => '未知格式',
      };

  /// 引擎是否已接入（未接入的格式可导入保存，界面明确提示）。
  static bool engineReady(String format) =>
      format == 'idj-sub' || format == 'idj-plugin';

  /// 自动备注名：订阅 name / 插件 manifest name / 书源名 / 文件名。
  static String suggestName(String origin, String text, String format) {
    try {
      final data = jsonDecode(text.trim());
      if (data is Map) {
        final n = '${data['name'] ?? ''}'.trim();
        if (n.isNotEmpty) return n;
        if (data['manifest'] is Map) {
          final mn = '${(data['manifest'] as Map)['name'] ?? ''}'.trim();
          if (mn.isNotEmpty) return mn;
        }
        final bn = '${data['bookSourceName'] ?? ''}'.trim();
        if (bn.isNotEmpty) return bn;
      }
      if (data is List && data.isNotEmpty && data.first is Map) {
        final bn = '${(data.first as Map)['bookSourceName'] ?? ''}'.trim();
        if (bn.isNotEmpty) return bn;
      }
    } catch (_) {}
    final m = RegExp(r"@name\s+(.+)").firstMatch(text);
    if (m != null) return m.group(1)!.trim();
    final seg = Uri.tryParse(origin)
            ?.pathSegments
            .where((s) => s.isNotEmpty)
            .toList() ??
        [];
    if (seg.isNotEmpty) {
      final f = Uri.decodeComponent(seg.last)
          .replaceAll(RegExp(r'\.(json|js|idjplugin)$'), '');
      if (f.isNotEmpty) return f;
    }
    return Uri.tryParse(origin)?.host ?? origin;
  }

  /// 把一条源展开成可运行插件列表（按 kind 过滤 iDuanju type）。
  static Future<List<MediaPlugin>> expand(MediaSourceEntry entry) async {
    final text = await fetchText(entry.origin);
    final data = jsonDecode(text.trim());
    if (entry.format == 'idj-sub' && data is Map) {
      final plugins = <MediaPlugin>[];
      for (final p in ((data['plugins'] as List?) ?? []).whereType<Map>()) {
        if ('${p['type'] ?? ''}' != entry.kind.typeName) continue;
        final manifest = '${p['manifest'] ?? ''}';
        if (manifest.isEmpty) continue;
        plugins.add(MediaPlugin(
          name: '${p['name'] ?? '插件'}',
          manifestUrl: manifest,
          type: entry.kind.typeName,
          adult: p['adult'] == true,
        ));
      }
      if (plugins.isEmpty) {
        throw Exception('订阅里没有${entry.kind.label}插件');
      }
      return plugins;
    }
    if (entry.format == 'idj-plugin' && data is Map) {
      final manifest = (data['manifest'] ?? {}) as Map;
      final files = (data['files'] ?? {}) as Map;
      final type = '${manifest['type'] ?? entry.kind.typeName}';
      final code = '${files[manifest['entry'] ?? 'main.js'] ?? files['main.js'] ?? ''}';
      if (code.isEmpty) throw Exception('插件缺少代码');
      final key = 'local:${entry.origin}';
      IdjSpider.seedLocalCode(key, code, type);
      return [
        MediaPlugin(
          name: '${manifest['name'] ?? entry.name}',
          manifestUrl: key,
          type: type,
          adult: manifest['adult'] == true,
        )
      ];
    }
    throw Exception(
        '${formatLabel(entry.format)}引擎下一版接入，源已保存');
  }
}

/// iDuanju 媒体插件调用封装（漫画/小说/音乐共用同一运行时）。
class IdjMedia {
  final MediaPlugin plugin;
  late final IdjSpider _spider =
      IdjSpider(name: plugin.name, manifestUrl: plugin.manifestUrl);

  IdjMedia(this.plugin);

  MediaItem _item(Map j) => MediaItem(
        id: '${j['id'] ?? ''}',
        title: '${j['title'] ?? j['name'] ?? ''}',
        cover: '${j['cover'] ?? ''}',
        remarks: '${j['remarks'] ?? ''}',
        author: '${j['author'] ?? ''}',
      );

  List<MediaItem> _items(dynamic r) =>
      (((r as Map?)?['items'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => _item(Map<String, dynamic>.from(e)))
          .where((i) => i.id.isNotEmpty && i.title.isNotEmpty)
          .toList();

  Future<(List<({String id, String name})>, List<MediaItem>)> home() async {
    final r = await _spider.invokeRaw('home', {});
    final cats = (((r as Map?)?['categories'] as List?) ?? [])
        .whereType<Map>()
        .map((c) => (id: '${c['id']}', name: '${c['name']}'))
        .toList();
    return (cats, _items(r));
  }

  Future<List<MediaItem>> category(String id, int page) async {
    final r = await _spider
        .invokeRaw('category', {'id': id, 'page': page, 'filters': {}});
    return _items(r);
  }

  Future<List<MediaItem>> search(String keyword, int page) async {
    final r = await _spider
        .invokeRaw('search', {'keyword': keyword, 'page': page});
    return _items(r);
  }

  Future<
      ({
        String title,
        String cover,
        String desc,
        String author,
        List<MediaChapter> chapters
      })> detail(String id) async {
    final r = await _spider.invokeRaw('detail', {'id': id});
    if (r is! Map) throw Exception('详情加载失败');
    final chapters = (((r['chapters'] as List?) ?? []))
        .whereType<Map>()
        .map((c) => MediaChapter(
            id: '${c['id']}', name: '${c['name'] ?? c['title'] ?? ''}'))
        .toList();
    return (
      title: '${r['title'] ?? ''}',
      cover: '${r['cover'] ?? ''}',
      desc: '${r['desc'] ?? r['description'] ?? ''}',
      author: '${r['author'] ?? ''}',
      chapters: chapters,
    );
  }

  /// 漫画章节图片：[(url, headers)]，headers 防盗链透传。
  Future<List<({String url, Map<String, String> headers})>> pages(
      String id, String chapterId) async {
    final r =
        await _spider.invokeRaw('pages', {'id': id, 'chapterId': chapterId});
    if (r is! Map) throw Exception('图片加载失败');
    final baseHeaders = <String, String>{};
    ((r['headers'] as Map?) ?? {})
        .forEach((k, v) => baseHeaders['$k'] = '$v');
    final images = <({String url, Map<String, String> headers})>[];
    for (final img in ((r['images'] as List?) ?? [])) {
      if (img is String) {
        images.add((url: img, headers: baseHeaders));
      } else if (img is Map) {
        final h = Map<String, String>.from(baseHeaders);
        ((img['headers'] as Map?) ?? {}).forEach((k, v) => h['$k'] = '$v');
        final url = '${img['url'] ?? ''}';
        if (url.isNotEmpty) images.add((url: url, headers: h));
      }
    }
    if (images.isEmpty) throw Exception('这一话没有图片');
    return images;
  }

  /// 小说章节正文：段落列表（个别源返回图片版正文，images 非空）。
  Future<({String title, List<String> paragraphs, List<String> images})>
      content(String bookId, String chapterId) async {
    final r = await _spider
        .invokeRaw('content', {'bookId': bookId, 'chapterId': chapterId});
    if (r is! Map) throw Exception('正文加载失败');
    final paragraphs = (((r['paragraphs'] as List?) ?? []))
        .map((p) => p is Map ? '${p['text'] ?? ''}' : '$p')
        .where((t) => t.trim().isNotEmpty)
        .toList();
    final images = (((r['images'] as List?) ?? []))
        .map((i) => i is Map ? '${i['url'] ?? ''}' : '$i')
        .where((u) => u.isNotEmpty)
        .toList();
    return (
      title: '${r['title'] ?? ''}',
      paragraphs: paragraphs,
      images: images
    );
  }

  // ---- 音乐 ----
  Future<List<Map<String, dynamic>>> musicSearch(
      String keyword, int page) async {
    final r = await _spider
        .invokeRaw('search', {'keyword': keyword, 'page': page});
    return (((r as Map?)?['items'] as List?) ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<List<({String name, List<Map<String, dynamic>> tracks})>>
      charts() async {
    final r = await _spider.invokeRaw('charts', {});
    return (((r as Map?)?['charts'] as List?) ?? [])
        .whereType<Map>()
        .map((c) => (
              name: '${c['name'] ?? '榜单'}',
              tracks: (((c['tracks'] as List?) ?? []))
                  .whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList(),
            ))
        .toList();
  }

  Future<({String url, Map<String, String> headers, String quality})>
      playTrack(Map<String, dynamic> track, String quality) async {
    final r = await _spider
        .invokeRaw('play', {...track, 'quality': quality});
    if (r is! Map) throw Exception('取播放地址失败');
    final url = '${r['url'] ?? ''}';
    if (url.isEmpty) throw Exception('未获取到播放地址，换个源或音质试试');
    final headers = <String, String>{};
    ((r['headers'] as Map?) ?? {}).forEach((k, v) => headers['$k'] = '$v');
    return (url: url, headers: headers, quality: '${r['quality'] ?? quality}');
  }

  Future<({String lrc, String tlyric})> lyrics(
      Map<String, dynamic> track) async {
    try {
      final r = await _spider.invokeRaw('lyrics', {...track});
      if (r is Map) {
        return (lrc: '${r['lrc'] ?? ''}', tlyric: '${r['tlyric'] ?? ''}');
      }
    } catch (_) {}
    return (lrc: '', tlyric: '');
  }
}
