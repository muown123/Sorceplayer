import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'cover_proxy.dart';
import 'ctts_spider.dart';
import 'idj_spider.dart';
import 'legado_spider.dart';
import 'lx_spider.dart';
import 'musicfree_spider.dart';
import 'podcast_store.dart';
import 'rss_spider.dart';
import 'venera_spider.dart';
import 'store.dart';
import 'tvbox.dart';
import 'local_files.dart';

/// 音乐 / 漫画 / 小说源：添加（链接或文件）、格式识别、展开与调用。
///
/// 本版引擎：iDuanju 三类插件（订阅按 type 分流、单插件文件/链接）
/// + Venera 漫画源（单个 .js 与仓库 JSON）。
/// Legado 小说 / LX 音乐格式可导入识别并保存，
/// 引擎后续版本接入，界面会明确提示。
enum MediaKind { music, comic, novel, audiobook }

extension MediaKindX on MediaKind {
  String get label => switch (this) {
        MediaKind.music => '音乐',
        MediaKind.comic => '漫画',
        MediaKind.novel => '小说',
        MediaKind.audiobook => '听书',
      };
  // iDuanju manifest.type 同名；听书复用 novel 类型插件（TTS/有声）。
  String get typeName => this == MediaKind.audiobook ? 'novel' : name;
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

  /// 内容更新时间（毫秒）：重新导入覆盖时记，0=从未更新。
  final int updatedAtMs;

  /// 导入时解析到的版本号（解析不到为空，旧数据无此字段）。
  final String version;

  /// 所属分组名（空 = 未分组，旧数据无此字段）。
  final String group;

  /// 用户备注（空 = 无备注，旧数据无此字段），显示在副标题。
  final String remark;

  /// 名字是用户手填/改的：覆盖更新时不被自动名覆盖。
  final bool userNamed;

  /// 置顶（旧数据无此字段默认 false）。
  final bool pinned;

  /// 启用（旧数据无此字段默认 true）；禁用不展开、不进浏览页。
  final bool enabled;

  const MediaSourceEntry({
    required this.kind,
    required this.name,
    required this.origin,
    required this.format,
    required this.addedAtMs,
    this.updatedAtMs = 0,
    this.version = '',
    this.group = '',
    this.remark = '',
    this.userNamed = false,
    this.pinned = false,
    this.enabled = true,
  });

  MediaSourceEntry copyWith(
          {MediaKind? kind,
          String? name,
          String? origin,
          String? version,
          String? format,
          String? group,
          String? remark,
          bool? userNamed,
          bool? pinned,
          bool? enabled,
          int? addedAtMs,
          int? updatedAtMs}) =>
      MediaSourceEntry(
        kind: kind ?? this.kind,
        name: name ?? this.name,
        origin: origin ?? this.origin,
        format: format ?? this.format,
        addedAtMs: addedAtMs ?? this.addedAtMs,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
        version: version ?? this.version,
        group: group ?? this.group,
        remark: remark ?? this.remark,
        userNamed: userNamed ?? this.userNamed,
        pinned: pinned ?? this.pinned,
        enabled: enabled ?? this.enabled,
      );

  bool get isFile => LocalFiles.isLocalRef(origin);

  /// 仓库/订阅/源包类条目：点进去先展示源列表，点单个源才进浏览。
  bool get isRepo => const {
        'venera-repo',
        'legado',
        'idj-sub',
        'musicfree-sub',
        'ctts',
        // OPML 展开成多个播客节目（音乐>播客列表）
        'opml',
      }.contains(format);
  String get key => '${kind.name}|$origin';

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'name': name,
        'origin': origin,
        'format': format,
        'addedAtMs': addedAtMs,
        'updatedAtMs': updatedAtMs,
        'version': version,
        'group': group,
        'remark': remark,
        'userNamed': userNamed,
        'pinned': pinned,
        'enabled': enabled,
      };

  factory MediaSourceEntry.fromJson(Map<String, dynamic> j) =>
      MediaSourceEntry(
        kind: MediaKind.values.firstWhere((k) => k.name == j['kind'],
            orElse: () => MediaKind.comic),
        name: '${j['name'] ?? ''}',
        origin: '${j['origin'] ?? ''}',
        format: '${j['format'] ?? ''}',
        addedAtMs: (j['addedAtMs'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
        version: '${j['version'] ?? ''}',
        group: '${j['group'] ?? ''}',
        remark: '${j['remark'] ?? ''}',
        userNamed: j['userNamed'] == true,
        pinned: j['pinned'] == true,
        enabled: j['enabled'] != false,
      );
}

/// 展开后的一个可运行插件（iDuanju / Venera）。
class MediaPlugin {
  final String name;

  /// iDuanju: manifest 链接或本地插件的 'local:<标识>'；
  /// Venera: 'venera:<.js 链接或 file:// 路径>'。
  final String manifestUrl;
  final String type;
  final bool adult;

  /// idj / venera / musicfree / legado（旧数据无此字段，默认 idj）。
  final String format;

  /// Legado 有声书源（bookSourceType=1）：章节是音频，走播放器不进阅读页。
  final bool audio;

  /// 仓库列表展示用（Venera 仓库 index.json 的 version/description）。
  final String version;
  final String description;

  const MediaPlugin({
    required this.name,
    required this.manifestUrl,
    required this.type,
    this.adult = false,
    this.format = 'idj',
    this.audio = false,
    this.version = '',
    this.description = '',
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'manifestUrl': manifestUrl,
        'type': type,
        'format': format,
        'audio': audio,
        'version': version,
        'description': description,
      };

  factory MediaPlugin.fromJson(Map<String, dynamic> j) => MediaPlugin(
        name: '${j['name'] ?? ''}',
        manifestUrl: '${j['manifestUrl'] ?? ''}',
        type: '${j['type'] ?? ''}',
        format: '${j['format'] ?? 'idj'}',
        audio: j['audio'] == true,
        version: '${j['version'] ?? ''}',
        description: '${j['description'] ?? ''}',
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
  static final _client = http.Client();
  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  static bool _cttsMigrated = false;

  /// 存量迁移：旧版听书插件（ctts）被硬存到 novel 名下，
  /// 导致点听书落到小说页。首次读 novel/audiobook 时把 ctts
  /// 条目搬到 audiobook 存储，小说页不再混入听书源。
  static Future<void> _migrateCtts() async {
    if (_cttsMigrated) return;
    _cttsMigrated = true;
    try {
      final novelRaw = await Store.loadJsonList(MediaKind.novel.storeKey);
      final novel = novelRaw.map(MediaSourceEntry.fromJson).toList();
      final moving = novel.where((e) => e.format == 'ctts').toList();
      if (moving.isEmpty) return;
      final audioRaw =
          await Store.loadJsonList(MediaKind.audiobook.storeKey);
      final audio = audioRaw.map(MediaSourceEntry.fromJson).toList();
      for (final e in moving) {
        if (!audio.any((x) => x.origin == e.origin)) {
          audio.add(e.copyWith(kind: MediaKind.audiobook));
        }
      }
      await save(MediaKind.audiobook, audio);
      await save(MediaKind.novel,
          novel.where((e) => e.format != 'ctts').toList());
    } catch (_) {}
  }

  static Future<List<MediaSourceEntry>> load(MediaKind kind) async {
    if (kind == MediaKind.novel || kind == MediaKind.audiobook) {
      await _migrateCtts();
    }
    var list = (await Store.loadJsonList(kind.storeKey))
        .map(MediaSourceEntry.fromJson)
        .map((e) => e.copyWith(
            kind: kind, origin: LocalFiles.storedRef(e.origin)))
        .toList();
    // 存量无添加时间：按首次见到补记，不编造历史。
    if (list.any((e) => e.addedAtMs <= 0)) {
      final now = DateTime.now().millisecondsSinceEpoch;
      list = [
        for (final e in list)
          e.addedAtMs > 0 ? e : e.copyWith(addedAtMs: now)
      ];
      await save(kind, list);
    }
    // 保持保存顺序（上移/下移的手动排序），不再按添加时间重排。
    return list;
  }

  static Future<void> save(
      MediaKind kind, List<MediaSourceEntry> list) async {
    // 与存量按 origin 合并添加/更新时间，覆盖导入的新对象
    // 与界面旧快照都不会把已记的时间冲掉。
    final stored = <String, MediaSourceEntry>{};
    for (final j in await Store.loadJsonList(kind.storeKey)) {
      final e = MediaSourceEntry.fromJson(j);
      stored[LocalFiles.storedRef(e.origin)] = e;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    await Store.saveJsonList(
        kind.storeKey,
        list.map((e) {
          final origin = LocalFiles.storedRef(e.origin);
          final old = stored[origin];
          return e
              .copyWith(
                origin: origin,
                addedAtMs: e.addedAtMs > 0
                    ? e.addedAtMs
                    : (old != null && old.addedAtMs > 0
                        ? old.addedAtMs
                        : now),
                updatedAtMs: e.updatedAtMs > (old?.updatedAtMs ?? 0)
                    ? e.updatedAtMs
                    : (old?.updatedAtMs ?? 0),
              )
              .toJson();
        }).toList());
  }

  /// 拉取链接或读取本地文件原文。
  static Future<String> fetchText(String origin) async {
    if (LocalFiles.isLocalRef(origin)) {
      return LocalFiles.readText(origin);
    }
    // 源代码拉取不走 HTTP/CDN 缓存：覆盖更新后必须拿到新版代码
    // （FoamGirl v1.1.0 中转版曾因缓存旧代码覆盖后仍 403）。
    final uri = Uri.parse(TvBox.normalizeUrl(origin));
    final fresh = uri.replace(queryParameters: {
      ...uri.queryParameters,
      '_sorce_t': '${DateTime.now().millisecondsSinceEpoch}',
    });
    final resp = await _client.get(fresh, headers: {
      'User-Agent': _ua,
      'Cache-Control': 'no-cache',
      'Pragma': 'no-cache',
    }).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  /// 展开结果缓存（仓库源列表秒显，重复进入不重拉 index）。
  static final _expandCache = <String, (List<MediaPlugin>, int)>{};
  static const _expandTtlMs = 10 * 60 * 1000;

  static void invalidateCaches() {
    _expandCache.clear();
    _expandInflight.clear();
    VeneraSpider.clearCodeCache();
    MusicFreeSpider.clearCodeCache();
    LxSpider.clearCodeCache();
    IdjSpider.clearCodeCache();
    LegadoSpider.clearCache();
  }

  /// 压缩 Legado 源解码：base64 + zlib/gzip（ctmh.txt 这类 .txt
  /// 链接/文件）。解出且是 Legado JSON 时返回原文，否则 null。
  static String? tryDecodeCompressedLegado(String text) {
    final t = text.trim().replaceAll(RegExp(r'\s+'), '');
    if (t.length < 40 || t.startsWith('{') || t.startsWith('[')) return null;
    if (!RegExp(r'^[A-Za-z0-9+/=_-]+$').hasMatch(t)) return null;
    List<int> bytes;
    try {
      var b64 = t.replaceAll('-', '+').replaceAll('_', '/');
      while (b64.length % 4 != 0) {
        b64 += '=';
      }
      bytes = base64Decode(b64);
    } catch (_) {
      return null;
    }
    for (final codec in [zlib, gzip]) {
      try {
        final decoded = utf8.decode(codec.decode(bytes));
        final data = jsonDecode(decoded.trim());
        final first = data is List && data.isNotEmpty
            ? data.first
            : data is Map
                ? data
                : null;
        if (first is Map && first['bookSourceName'] != null) return decoded;
      } catch (_) {}
    }
    return null;
  }

  /// 原文若是压缩 Legado 则解码，否则原样返回（展开/识别共用）。
  static String maybeDecodeLegado(String text) =>
      tryDecodeCompressedLegado(text) ?? text;

  /// 单个 Legado 源的归属分类：bookSourceType 数字（0文本/1音频/
  /// 2图片漫画）或旧版字符串（漫画/小说/听书/音频）。
  static MediaKind legadoSourceKind(Map src) {
    final t = src['bookSourceType'];
    if (t is num) {
      return switch (t.toInt()) {
        1 => MediaKind.audiobook,
        2 => MediaKind.comic,
        _ => MediaKind.novel,
      };
    }
    final s = '$t';
    if (s.contains('漫画') || s.contains('图片')) return MediaKind.comic;
    if (s.contains('听书') || s.contains('音频') || s.contains('有声')) {
      return MediaKind.audiobook;
    }
    return MediaKind.novel;
  }

  /// 一份 Legado 文件整体归属：按源数量最多的类型（混合包取多数）。
  static MediaKind legadoKindOf(String text) {
    try {
      final data = jsonDecode(maybeDecodeLegado(text).trim());
      final list = data is List
          ? data.whereType<Map>().toList()
          : data is Map
              ? [data]
              : <Map>[];
      final counts = <MediaKind, int>{};
      for (final src in list) {
        final k = legadoSourceKind(src);
        counts[k] = (counts[k] ?? 0) + 1;
      }
      if (counts.isEmpty) return MediaKind.novel;
      return counts.entries.reduce((a, b) => b.value > a.value ? b : a).key;
    } catch (_) {
      return MediaKind.novel;
    }
  }

  /// 内容特征识别格式（文件与链接共用，内容优先于扩展名）。
  static String detectFormat(String text) {
    if (tryDecodeCompressedLegado(text) != null) return 'legado';
    final t = text.trim();
    if (t.startsWith('gz_')) return 'lx';
    // OPML 订阅包（展开时播客/文章分流）；播客 RSS 单源。
    // 文章 RSS 不在此认（仍走点播 RSS 订阅，不进音乐）。
    if (PodcastStore.looksLikeOpml(t) &&
        PodcastStore.parseOpml(t).isNotEmpty) {
      return 'opml';
    }
    if ((t.startsWith('<?xml') || t.startsWith('<rss') || t.startsWith('<feed')) &&
        (t.contains('<rss') || t.contains('<feed') || t.contains('<channel')) &&
        RssSpider.looksLikePodcast(t)) {
      return 'podcast';
    }
    try {
      final data = jsonDecode(t);
      if (data is Map) {
        if (data['plugins'] is List) {
          final plugins = (data['plugins'] as List).whereType<Map>().toList();
          final first = plugins.isEmpty ? null : plugins.first;
          // iDuanju 插件带 manifest/type；MusicFree 订阅只有 name/url
          if (first != null &&
              first['manifest'] == null &&
              first['url'] != null) {
            return 'musicfree-sub';
          }
          return 'idj-sub';
        }
        if (data['manifest'] is Map && (data['files'] is Map || data['files'] is List)) {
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
    if (t.contains('getSongInfo') ||
        (t.contains('getConfig') && t.contains(r'$fetch')) ||
        (t.contains('getMediaSource') && t.contains('exports'))) {
      return 'musicfree';
    }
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
        'musicfree' => 'MusicFree 音乐源',
        'musicfree-sub' => 'MusicFree 订阅',
        'ctts' => '听书插件',
        'cat' => '猫源',
        'lx' => 'LX Music 源',
        'rss' => 'RSS 订阅',
        'podcast' => '播客',
        'opml' => 'OPML 订阅',
        'alist' => 'AList 网盘',
        'angellive' => 'AngelLive 直播源',
        _ => '未知格式',
      };

  /// 引擎是否已接入（未接入的格式可导入保存，界面明确提示）。
  static bool engineReady(String format) =>
      format == 'idj-sub' ||
      format == 'idj-plugin' ||
      format == 'venera' ||
      format == 'venera-repo' ||
      format == 'musicfree' ||
      format == 'musicfree-sub' ||
      format == 'legado' ||
      format == 'lx' ||
      format == 'ctts' ||
      format == 'podcast' ||
      format == 'opml';

  /// 自动备注名：订阅 name / 插件 manifest name / 书源名 / 文件名。
  static String suggestName(String origin, String text, String format) {
    try {
      final data = jsonDecode(maybeDecodeLegado(text).trim());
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
        if (bn.isNotEmpty) {
          // 多源包不用第一个源名冒充整包
          if (data.length > 1) {
            return '${legadoKindOf(text).label}书源包（${data.length}个）';
          }
          return bn;
        }
      }
    } catch (_) {}
    if (format == 'webhome' || format == 'html') {
      // 网页/WebHome 用 <title> 命名（如「宝宝巴士」），
      // 不用域名/文件名冒充。
      final title = RegExp(r'<title[^>]*>([^<]+)</title>', caseSensitive: false)
          .firstMatch(text)
          ?.group(1)
          ?.trim();
      if (title != null && title.isNotEmpty) return title;
    }
    if (format == 'podcast' || format == 'rss') {
      final title = RssSpider.parseFeed(text, baseUrl: origin).title;
      if (title.isNotEmpty) return title;
    }
    if (format == 'opml') {
      final title = PodcastStore.opmlTitle(text);
      if (title.isNotEmpty) return title;
      final count = PodcastStore.parseOpml(text).length;
      if (count > 0) return 'OPML 订阅（$count 个）';
    }
    final m = RegExp(r"@name\s+(.+)").firstMatch(text);
    if (m != null) return m.group(1)!.trim();
    final seg = Uri.tryParse(origin)
            ?.pathSegments
            .where((s) => s.isNotEmpty)
            .toList() ??
        [];
    if (seg.isNotEmpty) {
      final f = TvBox.safeDecode(seg.last)
          .replaceAll(RegExp(r'\.(json|js|idjplugin)$'), '');
      if (f.isNotEmpty) return f;
    }
    return Uri.tryParse(origin)?.host ?? origin;
  }

  /// 重新识别一条源的格式并回写保存（存量迁移/手动重试共用）。
  /// 识别结果与现 format 相同或仍未知时返回原条目。
  static Future<MediaSourceEntry> redetect(MediaSourceEntry entry) async {
    invalidateCaches();
    final text = await fetchText(entry.origin);
    final detected = detectFormat(text);
    if (detected == entry.format || detected == 'unknown') return entry;
    final fixed = entry.copyWith(format: detected);
    await _persistFormat(fixed);
    return fixed;
  }

  static Future<void> _persistFormat(MediaSourceEntry fixed) async {
    try {
      final list = await load(fixed.kind);
      final i = list.indexWhere((e) => e.origin == fixed.origin);
      if (i < 0) return;
      list[i] = list[i].copyWith(format: fixed.format);
      await save(fixed.kind, list);
    } catch (_) {}
  }

  /// 把一条源展开成可运行插件列表（按 kind 过滤 iDuanju type）。
  /// 存量迁移：旧版本误识别的 format（如 MusicFree 订阅被存成
  /// iDuanju 订阅）展开为空/报错时，用已拉到的原文重新识别，
  /// 修正 format 并回写保存后重试一次；链接源与本地文件源都覆盖。
  static final _expandInflight =
      <String, Future<List<MediaPlugin>>>{};

  static Future<List<MediaPlugin>> expand(MediaSourceEntry entry) {
    final cacheKey = '${entry.kind.name}|${entry.format}|${entry.origin}';
    final hit = _expandCache[cacheKey];
    if (hit != null &&
        DateTime.now().millisecondsSinceEpoch - hit.$2 < _expandTtlMs) {
      return Future.value(hit.$1);
    }
    // 在途去重：优先展开与后台展开、重复进入共用一次拉取。
    return _expandInflight.putIfAbsent(cacheKey, () async {
      try {
        final plugins = await _expandUncached(entry);
        _expandCache[cacheKey] =
            (plugins, DateTime.now().millisecondsSinceEpoch);
        return plugins;
      } finally {
        _expandInflight.remove(cacheKey);
      }
    });
  }

  static Future<List<MediaPlugin>> _expandUncached(
      MediaSourceEntry entry) async {
    if (entry.format == 'ctts') {
      // origin 是解压目录相对路径 imported/<包名>/，
      // 拼当前 Documents（旧绝对路径在此迁移）
      final dir = await LocalFiles.resolvePath(entry.origin);
      if (!await Directory(dir).exists()) {
        throw LocalFileMissingException(
            LocalFiles.missingMessage(entry.origin));
      }
      final list = await CttsSpider(dir: dir).invokeRaw('list', {});
      final plugins = <MediaPlugin>[];
      for (final item in ((list as List?) ?? []).whereType<Map>()) {
        plugins.add(MediaPlugin(
          name: '${item['name'] ?? '听书源'}',
          manifestUrl: 'ctts:$dir#${item['id']}',
          type: 'audiobook',
          format: 'ctts',
          audio: true,
        ));
      }
      if (plugins.isEmpty) throw Exception('听书插件里没有注册任何源');
      return plugins;
    }
    if (entry.format == 'podcast' &&
        await PodcastStore.isClosed(entry.origin)) {
      // 节目已关闭：展开不拉 feed，只给插件壳，单集走快照。
      final snap = await PodcastStore.loadSnapshot(entry.origin);
      return [
        _podcastPlugin(
          name: (snap?.title.isNotEmpty ?? false) ? snap!.title : entry.name,
          feedUrl: entry.origin,
          kind: entry.kind,
          description: '已关闭 · 不刷新',
        )
      ];
    }
    final String text;
    try {
      text = maybeDecodeLegado(await fetchText(entry.origin));
    } catch (e) {
      // 播客 feed 拉取失败但有已有单集快照：仍可进节目听旧集。
      if (entry.format == 'podcast') {
        final snap = await PodcastStore.loadSnapshot(entry.origin);
        if (snap != null && snap.episodes.isNotEmpty) {
          return [
            _podcastPlugin(
              name: snap.title.isEmpty ? entry.name : snap.title,
              feedUrl: entry.origin,
              kind: entry.kind,
              description: '刷新失败 · 显示已有单集',
            )
          ];
        }
      }
      rethrow;
    }
    try {
      return await _expandAs(entry, text);
    } catch (e) {
      final detected = detectFormat(text);
      if (detected == entry.format || detected == 'unknown') rethrow;
      final fixed = entry.copyWith(format: detected);
      final plugins = await _expandAs(fixed, text);
      await _persistFormat(fixed);
      return plugins;
    }
  }

  /// 播客节目插件：新导入在音乐（type=music），存量听书
  /// 条目保持 audiobook 不迁移、不丢进度。
  static MediaPlugin _podcastPlugin({
    required String name,
    required String feedUrl,
    required MediaKind kind,
    String description = '',
  }) =>
      MediaPlugin(
        name: name.isEmpty ? '播客节目' : name,
        manifestUrl: feedUrl,
        type: kind == MediaKind.music ? 'music' : 'audiobook',
        format: 'podcast',
        audio: true,
        description: description,
      );

  /// 拉一个 feed 原文（OPML 分类用；不加缓存破坏参数，
  /// 签名 feed 链接不被改写）。失败抛异常由调用方兜底。
  static Future<String> _fetchFeedText(String url) async {
    final resp = await _client.get(Uri.parse(TvBox.normalizeUrl(url)),
        headers: {
          'User-Agent': _ua,
          'Accept':
              'application/rss+xml, application/atom+xml, application/xml, text/xml, */*',
        }).timeout(const Duration(seconds: 12));
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  /// OPML 展开分流：播客 RSS -> 音乐>播客节目插件；
  /// 文章订阅 -> 写回 RSS 订阅（点播订阅，type 11 打开）。
  /// 分类顺序：缓存 > OPML 明确标注（type/文件夹）>
  /// 拉 feed 看音频 enclosure/iTunes。拉取失败不缓存、
  /// 本次不分流，下次展开重试分类。
  /// 已关闭节目不拉 feed（分类缓存/标注足够时直接成插件）。
  static Future<List<MediaPlugin>> _expandOpml(
      MediaSourceEntry entry, String text) async {
    final feeds = PodcastStore.parseOpml(text);
    if (feeds.isEmpty) throw Exception('OPML 里没有订阅（缺 xmlUrl）');
    final closed = await PodcastStore.loadClosed();
    final kindCache = await PodcastStore.loadKindCache();
    var cacheDirty = false;

    // 并发分类（4 路），结果按 OPML 原顺序组装。
    final kinds = List<PodcastFeedKind?>.filled(feeds.length, null);
    final fetchFailed = List<bool>.filled(feeds.length, false);
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < feeds.length) {
        final i = cursor++;
        final feed = feeds[i];
        final cached = kindCache[feed.xmlUrl];
        if (cached != null && cached.kind.isNotEmpty) {
          kinds[i] = cached;
          continue;
        }
        if (feed.hintedPodcast) {
          kinds[i] =
              PodcastFeedKind(kind: 'podcast', title: feed.title);
          kindCache[feed.xmlUrl] = kinds[i]!;
          cacheDirty = true;
          continue;
        }
        if (closed.contains(feed.xmlUrl)) {
          // 已关闭且无分类缓存：不为分类去拉 feed，
          // 按播客保留在列表（关闭集合本就来自播客列表）。
          kinds[i] =
              PodcastFeedKind(kind: 'podcast', title: feed.title);
          continue;
        }
        try {
          final feedText = await _fetchFeedText(feed.xmlUrl);
          final parsed =
              RssSpider.parseFeed(feedText, baseUrl: feed.xmlUrl);
          final isPodcast = RssSpider.looksLikePodcast(feedText) &&
              parsed.entries.any((e) => e.mediaUrl.isNotEmpty);
          kinds[i] = PodcastFeedKind(
            kind: isPodcast ? 'podcast' : 'article',
            title: parsed.title,
            cover: parsed.image,
          );
          kindCache[feed.xmlUrl] = kinds[i]!;
          cacheDirty = true;
          if (isPodcast) {
            // 顺手存已有单集快照，之后关闭节目也能听旧集。
            await PodcastStore.saveSnapshot(
              feed.xmlUrl,
              PodcastSnapshot(
                title: parsed.title.isEmpty ? feed.title : parsed.title,
                cover: parsed.image,
                episodes: [
                  for (final e in parsed.entries)
                    if (e.mediaUrl.isNotEmpty) PodcastEpisode.fromRss(e),
                ],
              ),
            );
          }
        } catch (_) {
          fetchFailed[i] = true;
          kinds[i] = PodcastFeedKind(kind: 'article', title: feed.title);
        }
      }
    }

    await Future.wait([
      for (var w = 0; w < 4 && w < feeds.length; w++) worker(),
    ]);
    if (cacheDirty) await PodcastStore.saveKindCache(kindCache);

    final plugins = <MediaPlugin>[];
    final articles = <OpmlFeed>[];
    final articleTitles = <String, String>{};
    for (var i = 0; i < feeds.length; i++) {
      final feed = feeds[i];
      final kind = kinds[i]!;
      if (kind.isPodcast) {
        final isClosed = closed.contains(feed.xmlUrl);
        plugins.add(_podcastPlugin(
          name: kind.title.isNotEmpty ? kind.title : feed.title,
          feedUrl: feed.xmlUrl,
          kind: MediaKind.music,
          description: isClosed
              ? '已关闭 · 不刷新'
              : (feed.folder.isEmpty ? '播客' : '播客 · ${feed.folder}'),
        ));
      } else if (!fetchFailed[i]) {
        articles.add(feed);
        articleTitles[feed.xmlUrl] = kind.title;
      }
      // 拉取失败的 feed 本次既不进播客也不写 RSS，
      // 下次展开重试，避免误分流后重复/丢失。
    }
    if (articles.isNotEmpty) {
      await _importArticleFeeds(articles, articleTitles);
    }
    if (plugins.isEmpty) {
      throw Exception(articles.isEmpty
          ? 'OPML 里的订阅暂时都拉取失败，稍后刷新重试'
          : 'OPML 里没有播客，${articles.length} 个文章订阅已导入 RSS');
    }
    return plugins;
  }

  /// 文章订阅写回 RSS 订阅列表（只写首次：已导入集合 +
  /// 现有订阅去重；用户删掉后不被 OPML 展开塞回）。
  static Future<void> _importArticleFeeds(
      List<OpmlFeed> articles, Map<String, String> titles) async {
    final imported = await PodcastStore.loadImportedArticles();
    final subs = await Store.loadSubscriptions();
    final existing = subs.map((s) => s.url.trim()).toSet();
    var changed = false;
    for (final feed in articles) {
      if (imported.contains(feed.xmlUrl)) continue;
      imported.add(feed.xmlUrl);
      if (existing.contains(feed.xmlUrl)) continue;
      final group = feed.folder.isEmpty ? 'RSS' : feed.folder;
      await Store.addGroup(group);
      final title = (titles[feed.xmlUrl] ?? '').isNotEmpty
          ? titles[feed.xmlUrl]!
          : feed.title;
      subs.add(Subscription(
        name: title.isEmpty ? feed.xmlUrl : title,
        url: feed.xmlUrl,
        group: group,
      ));
      existing.add(feed.xmlUrl);
      changed = true;
    }
    await PodcastStore.saveImportedArticles(imported);
    if (changed) await Store.saveSubscriptions(subs);
  }

  static Future<List<MediaPlugin>> _expandAs(
      MediaSourceEntry entry, String text) async {
    if (entry.format == 'venera') {
      if (!text.contains('extends ComicSource')) {
        throw Exception('不是 Venera 漫画源（缺少 extends ComicSource）');
      }
      final id = 'venera:${entry.origin}';
      VeneraSpider.seedCode(id, text);
      return [
        MediaPlugin(
          name: entry.name,
          manifestUrl: id,
          type: 'comic',
          format: 'venera',
          version: TvBox.parseVersion(text) ?? entry.version,
        )
      ];
    }
    if (entry.format == 'musicfree') {
      final id = 'musicfree:${entry.origin}';
      MusicFreeSpider.seedCode(id, text);
      return [
        MediaPlugin(
          name: entry.name,
          manifestUrl: id,
          type: 'music',
          format: 'musicfree',
          version: TvBox.parseVersion(text) ?? entry.version,
        )
      ];
    }
    if (entry.format == 'lx') {
      final id = 'lx:${entry.origin}';
      LxSpider.seedCode(id, text);
      return [
        MediaPlugin(
          name: entry.name,
          manifestUrl: id,
          type: 'music',
          format: 'lx',
          version: TvBox.parseVersion(text) ?? entry.version,
        )
      ];
    }
    if (entry.format == 'opml') {
      return _expandOpml(entry, text);
    }
    if (entry.format == 'podcast') {
      final feed = RssSpider.parseFeed(text, baseUrl: entry.origin);
      if (feed.entries.isEmpty) throw Exception('播客里没有节目');
      await PodcastStore.saveSnapshot(
        entry.origin,
        PodcastSnapshot(
          title: feed.title.isEmpty ? entry.name : feed.title,
          cover: feed.image,
          episodes: [
            for (final e in feed.entries)
              if (e.mediaUrl.isNotEmpty) PodcastEpisode.fromRss(e),
          ],
        ),
      );
      return [
        _podcastPlugin(
          name: feed.title.isEmpty ? entry.name : feed.title,
          feedUrl: entry.origin,
          kind: entry.kind,
          description: '播客 · ${feed.entries.length} 期',
        )
      ];
    }
    final data = jsonDecode(text.trim());
    if (entry.format == 'musicfree-sub' && data is Map) {
      final plugins = <MediaPlugin>[];
      for (final item in ((data['plugins'] as List?) ?? []).whereType<Map>()) {
        final urlRaw = '${item['url'] ?? ''}';
        if (urlRaw.isEmpty) continue;
        // 订阅里插件地址可能是相对路径，按订阅链接解析
        final url = TvBox.resolveRelative(entry.origin, urlRaw);
        plugins.add(MediaPlugin(
          name: '${item['name'] ?? url}',
          manifestUrl: 'musicfree:$url',
          type: 'music',
          format: 'musicfree',
          version: '${item['version'] ?? ''}',
        ));
      }
      if (plugins.isEmpty) throw Exception('订阅里没有音乐源');
      return plugins;
    }
    if (entry.format == 'venera-repo' && data is List) {
      final plugins = <MediaPlugin>[];
      for (final item in data.whereType<Map>()) {
        final fileName = '${item['fileName'] ?? ''}';
        if (fileName.isEmpty) continue;
        // fileName 相对仓库链接解析（子目录 sources/... 同样适用）；
        // fileName 本身是绝对/协议相对链接时 resolve 原样保留。
        // 源代码懒加载：点进单个源浏览时才拉（VeneraSpider 自带缓存），
        // 仓库列表秒显，不再预拉全部源代码堵展开。
        final jsUrl = TvBox.resolveRelative(entry.origin, fileName);
        plugins.add(MediaPlugin(
          name: '${item['name'] ?? fileName}',
          manifestUrl: 'venera:$jsUrl',
          type: 'comic',
          format: 'venera',
          version: '${item['version'] ?? ''}',
          description: '${item['description'] ?? ''}',
        ));
      }
      if (plugins.isEmpty) throw Exception('仓库里没有漫画源');
      return plugins;
    }
    if (entry.format == 'legado') {
      final sources = <Map<String, dynamic>>[];
      if (data is Map) {
        sources.add(data.cast<String, dynamic>());
      } else if (data is List) {
        for (final e in data.whereType<Map>()) {
          sources.add(e.cast<String, dynamic>());
        }
      }
      // 按条目分类过滤：漫画包只展开漫画源、小说包只展开文本源等；
      // 存量误路由（分类下没有对应类型）时展开全部并按各自类型标记。
      final matched = [
        for (var i = 0; i < sources.length; i++)
          if (sources[i]['bookSourceName'] != null &&
              legadoSourceKind(sources[i]) == entry.kind)
            i
      ];
      final indexes = matched.isNotEmpty
          ? matched
          : [
              for (var i = 0; i < sources.length; i++)
                if (sources[i]['bookSourceName'] != null) i
            ];
      final plugins = <MediaPlugin>[];
      for (final i in indexes) {
        final src = sources[i];
        final kind = legadoSourceKind(src);
        final id = 'legado:${entry.origin}#$i';
        LegadoSpider.seedSource(id, src);
        plugins.add(MediaPlugin(
          name: '${src['bookSourceName']}',
          manifestUrl: id,
          type: kind.name,
          format: 'legado',
          audio: kind == MediaKind.audiobook,
          version: '${src['bookSourceVersion'] ?? ''}',
          description: '${src['bookSourceComment'] ?? ''}',
        ));
      }
      if (plugins.isEmpty) throw Exception('书源文件里没有可用书源');
      return plugins;
    }
    if (entry.format == 'idj-sub' && data is Map) {
      final plugins = <MediaPlugin>[];
      for (final p in ((data['plugins'] as List?) ?? []).whereType<Map>()) {
        if ('${p['type'] ?? ''}' != entry.kind.typeName) continue;
        final manifestRaw =
            '${p['manifest'] ?? p['url'] ?? p['downloadUrl'] ?? ''}';
        if (manifestRaw.isEmpty) continue;
        // manifest 常是相对订阅链接的路径（packages/xx.idjplugin），
        // 必须按订阅 URL 解析，否则点开报 No host in URI。
        final manifest = TvBox.resolveRelative(entry.origin, manifestRaw);
        plugins.add(MediaPlugin(
          name: '${p['name'] ?? '插件'}',
          manifestUrl: manifest,
          type: entry.kind.typeName,
          adult: p['adult'] == true,
          version: '${p['version'] ?? ''}',
          description: '${p['author'] ?? p['description'] ?? ''}',
        ));
      }
      if (plugins.isEmpty) {
        throw Exception('订阅里没有${entry.kind.label}插件');
      }
      return plugins;
    }
    if (entry.format == 'idj-plugin' && data is Map) {
      final manifest = (data['manifest'] ?? {}) as Map;
      final type = '${manifest['type'] ?? entry.kind.typeName}';
      final code = IdjSpider.entryCodeFromPackage(data) ?? '';
      if (code.isEmpty) {
        throw Exception(
            '插件缺少入口文件（包内文件：${IdjSpider.packageFileNames(data)}）');
      }
      final key = 'local:${entry.origin}';
      IdjSpider.seedLocalCode(key, code, type,
          manifest: manifest.cast<String, dynamic>());
      return [
        MediaPlugin(
          name: '${manifest['name'] ?? entry.name}',
          manifestUrl: key,
          type: type,
          adult: manifest['adult'] == true,
          version: '${manifest['version'] ?? ''}',
        )
      ];
    }
    throw Exception(
        '${formatLabel(entry.format)}引擎下一版接入，源已保存');
  }
}

/// 媒体插件调用封装：iDuanju 三类与 Venera 漫画共用同一接口形状，
/// 按 plugin.format 分发到对应 spider，media_pages 无需区分。
class IdjMedia {
  final MediaPlugin plugin;
  late final IdjSpider _spider =
      IdjSpider(name: plugin.name, manifestUrl: plugin.manifestUrl);
  late final VeneraSpider _venera =
      VeneraSpider(id: plugin.manifestUrl, name: plugin.name);
  late final MusicFreeSpider _musicFree =
      MusicFreeSpider(id: plugin.manifestUrl, name: plugin.name);
  late final LxSpider _lx =
      LxSpider(id: plugin.manifestUrl, name: plugin.name);
  late final LegadoSpider _legado =
      LegadoSpider(LegadoSpider.cached(plugin.manifestUrl) ?? {});

  bool get _isMusicFree => plugin.format == 'musicfree';

  bool get _isLx => plugin.format == 'lx';

  Future<dynamic> _invokeMusic(String method, Map<String, dynamic> args) =>
      _isPodcast
          ? _invokePodcast(method, args)
          : _isLx
              ? _lx.invokeRaw(method, args)
              : _isMusicFree
                  ? _musicFree.invokeRaw(method, args)
                  : _spider.invokeRaw(method, args);

  IdjMedia(this.plugin);

  /// 首页/详情/章节图结果缓存（5 分钟）+ 在途去重：重复进入秒显，
  /// 预取与点开共用同一请求。下拉刷新走 clearResultCache。
  static final _resultCache = <String, (dynamic, int)>{};
  static final _inflight = <String, Future<dynamic>>{};
  static const _resultTtlMs = 5 * 60 * 1000;

  static void clearResultCache() {
    _resultCache.clear();
    _inflight.clear();
    _failureCache.clear();
  }

  /// 章节被拦（会员/登录/限流）失败短缓存：详情预览已测出 429，
  /// 点开始阅读/进阅读器不再重新加载半天，90 秒内直接提示；
  /// 点重试走 force 绕过。只缓存被拦类，网络抖动不缓存。
  static final _failureCache = <String, (String, int)>{};
  static const _failureTtlMs = 90 * 1000;

  static String cleanError(Object e) =>
      '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');

  /// 是否会员/登录/付费/限流被拦（429 多为源站把会员章也回 429）。
  static bool isBlockedError(String msg) =>
      RegExp(r'\b(401|403|429)\b').hasMatch(msg) ||
      msg.contains('会员') ||
      msg.contains('VIP') ||
      msg.contains('vip') ||
      msg.contains('付费') ||
      msg.contains('需要登录') ||
      msg.contains('请先登录') ||
      msg.contains('无权限') ||
      msg.contains('限流');

  /// 被拦错误的人话提示：保留源自己的说法（如「该章可能需要会员」），
  /// 裸 429/401/403 补上可能原因，不让用户干等后只看到英文/状态码。
  static String friendlyChapterError(String raw) {
    final msg = cleanError(raw);
    if (msg.contains('会员') || msg.contains('付费')) {
      return '$msg，不用再等了，换一章或换个源';
    }
    if (msg.contains('429')) {
      return '源站返回 429（请求被限流，该章也可能需要会员/登录），'
          '不用再等了，稍后再试或换个源';
    }
    if (msg.contains('401') || msg.contains('403') ||
        msg.contains('需要登录') || msg.contains('请先登录') ||
        msg.contains('无权限')) {
      return '该章可能需要登录/会员（源站拒绝访问），换一章或换个源';
    }
    return msg;
  }

  Future<dynamic> _cached(String method, Map<String, dynamic> args) {
    final key =
        '${plugin.manifestUrl}|$method|${args.values.join(',')}';
    final hit = _resultCache[key];
    if (hit != null &&
        DateTime.now().millisecondsSinceEpoch - hit.$2 < _resultTtlMs) {
      return Future.value(hit.$1);
    }
    return _inflight.putIfAbsent(key, () async {
      try {
        final r = await _invoke(method, args);
        _resultCache[key] = (r, DateTime.now().millisecondsSinceEpoch);
        return r;
      } finally {
        _inflight.remove(key);
      }
    });
  }

  /// 后台预取详情（列表加载完预取前几本，点开秒显）。
  void prefetchDetail(String id) {
    unawaited(_cached('detail', {'id': id}).catchError((_) => null));
  }

  /// 后台预取章节图片列表。
  void prefetchPages(String id, String chapterId) {
    unawaited(pages(id, chapterId).catchError(
        (_) => <({String url, Map<String, String> headers})>[]));
  }

  bool get _isVenera => plugin.format == 'venera';

  bool get _isLegado => plugin.format == 'legado';

  bool get _isCtts => plugin.format == 'ctts';

  bool get _isPodcast => plugin.format == 'podcast';

  Future<dynamic> _invokeCtts(String method, Map<String, dynamic> args) {
    final rest = plugin.manifestUrl.substring(5); // ctts:<dir>#<sourceId>
    final hash = rest.lastIndexOf('#');
    final dir = hash >= 0 ? rest.substring(0, hash) : rest;
    final sourceId = hash >= 0 ? rest.substring(hash + 1) : '';
    final mapped = Map<String, dynamic>.from(args);
    if (method == 'category') mapped['categoryId'] = args['id'];
    return CttsSpider(dir: dir)
        .invokeRaw(method, {...mapped, 'sourceId': sourceId});
  }

  /// 有声书源：章节内容是音频地址。
  bool get isAudio => plugin.audio;

  /// 有声书章节音频地址（Legado type=1）。
  Future<({String url, Map<String, String> headers})> audioUrl(
      String bookId, String chapterId) async {
    if (_isCtts) {
      final r = await _invokeCtts('audio', {'id': chapterId});
      if (r is! Map || '${r['url'] ?? ''}'.isEmpty) {
        throw Exception('未解析到音频地址');
      }
      final headers = <String, String>{};
      ((r['headers'] as Map?) ?? {}).forEach((k, v) => headers['$k'] = '$v');
      return (url: '${r['url']}', headers: headers);
    }
    final r =
        await _invoke('content', {'bookId': bookId, 'chapterId': chapterId});
    if (r is! Map) throw Exception('音频地址获取失败');
    var url = '${r['audioUrl'] ?? ''}';
    if (url.isEmpty) {
      // 兜底：个别源把音频链接放 paragraphs 里
      for (final p in ((r['paragraphs'] as List?) ?? [])) {
        final t = (p is Map ? '${p['text'] ?? ''}' : '$p').trim();
        if (t.startsWith('http')) {
          url = t;
          break;
        }
      }
    }
    if (url.isEmpty) throw Exception('未解析到音频地址（规则未命中）');
    final headers = <String, String>{};
    ((r['headers'] as Map?) ?? {}).forEach((k, v) => headers['$k'] = '$v');
    return (url: url, headers: headers);
  }

  /// 播客节目数据：关闭时只读快照（不拉 feed、不进新单集）；
  /// 开启时拉 feed 并更新快照，拉取失败回退已有快照。
  Future<({String title, String cover, bool closed, List<PodcastEpisode> episodes})>
      _podcastData() async {
    final url = plugin.manifestUrl;
    if (await PodcastStore.isClosed(url)) {
      final snap = await PodcastStore.loadSnapshot(url);
      return (
        title: (snap?.title.isNotEmpty ?? false) ? snap!.title : plugin.name,
        cover: snap?.cover ?? '',
        closed: true,
        episodes: snap?.episodes ?? const <PodcastEpisode>[],
      );
    }
    try {
      final text = await MediaSources.fetchText(url);
      final feed = RssSpider.parseFeed(text, baseUrl: url);
      final episodes = [
        for (final e in feed.entries)
          if (e.mediaUrl.isNotEmpty) PodcastEpisode.fromRss(e),
      ];
      final title = feed.title.isEmpty ? plugin.name : feed.title;
      final cover = feed.image.isNotEmpty
          ? feed.image
          : (episodes.isEmpty ? '' : episodes.first.image);
      await PodcastStore.saveSnapshot(
        url,
        PodcastSnapshot(title: title, cover: cover, episodes: episodes),
      );
      return (title: title, cover: cover, closed: false, episodes: episodes);
    } catch (e) {
      final snap = await PodcastStore.loadSnapshot(url);
      if (snap != null && snap.episodes.isNotEmpty) {
        return (
          title: snap.title.isEmpty ? plugin.name : snap.title,
          cover: snap.cover,
          closed: false,
          episodes: snap.episodes,
        );
      }
      rethrow;
    }
  }

  Map<String, dynamic> _podcastTrack(
          String showTitle, String showCover, PodcastEpisode e) =>
      {
        'id': e.mediaUrl,
        'bookId': plugin.manifestUrl,
        'title': e.title.isEmpty ? '（无标题单集）' : e.title,
        'artist': showTitle,
        'album': e.dateLabel,
        'cover': e.image.isNotEmpty ? e.image : showCover,
        'duration': 0,
      };

  Future<dynamic> _invokePodcast(
      String method, Map<String, dynamic> args) async {
    // 播放/歌词不需拉 feed（单集地址即媒体直链，关闭也能播旧集）
    if (method == 'content') {
      return {'audioUrl': '${args['chapterId'] ?? ''}'};
    }
    if (method == 'play') {
      return {'url': '${args['id'] ?? ''}', 'headers': <String, String>{}};
    }
    if (method == 'lyrics') return {'lrc': '', 'tlyric': ''};
    final data = await _podcastData();
    Map<String, dynamic> item() => {
          'id': plugin.manifestUrl,
          'title': data.title,
          'cover': data.cover,
          'remarks': data.closed
              ? '已关闭 · ${data.episodes.length} 期已有单集'
              : '${data.episodes.length} 期',
        };
    List<Map<String, dynamic>> tracks() => [
          for (final e in data.episodes)
            _podcastTrack(data.title, data.cover, e),
        ];
    return switch (method) {
      'home' => {
          'categories': [
            {'id': 'all', 'name': '全部'}
          ],
          'items': [item()]
        },
      'category' => {
          'items': [item()]
        },
      // 音乐页搜索走 musicSearch（items=单集 track）；
      // 浏览页搜索按节目名过滤（items=节目）。
      'search' => plugin.type == 'music'
          ? {
              'items': [
                for (final t in tracks())
                  if ('${t['title']}'
                      .toLowerCase()
                      .contains('${args['keyword'] ?? ''}'.toLowerCase()))
                    t,
              ]
            }
          : {
              'items': [
                if (data.title
                    .toLowerCase()
                    .contains('${args['keyword'] ?? ''}'.toLowerCase()))
                  item()
              ]
            },
      // 音乐页默认列表（榜单位）= 本节目单集；关闭且无快照时明说。
      'charts' => data.episodes.isEmpty
          ? throw Exception(data.closed
              ? '节目已关闭且暂无已保存单集，重新开启后可刷新'
              : '播客里没有可播放单集')
          : {
              'charts': [
                {'name': data.title, 'tracks': tracks()}
              ]
            },
      'detail' => {
          'title': data.title,
          'cover': data.cover,
          'desc': data.closed
              ? '节目已关闭：不刷新、不进新单集，以下为已有单集。'
              : (data.episodes.isEmpty ? '' : data.episodes.first.summary),
          'chapters': [
            for (final e in data.episodes)
              {'id': e.mediaUrl, 'name': e.title}
          ],
        },
      _ => throw Exception('播客不支持 $method'),
    };
  }

  Future<dynamic> _invoke(String method, Map<String, dynamic> args) =>
      _isPodcast
          ? _invokePodcast(method, args)
          : _isCtts
          ? _invokeCtts(method, args)
          : _isLegado
              ? _legado.invokeRaw(method, args)
              : _isVenera
                  ? _venera.invokeRaw(method, args)
                  : _spider.invokeRaw(method, args);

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

  /// 检测探针（2026-12-22 媒体子源列表检测）：绕结果缓存直跑
  /// 首页（音乐跑榜单），有内容才算可用；空列表判失效写明。
  /// 超时/探针模式由调用方封顶（单站 15 秒）。
  Future<({bool ok, String msg})> probe() async {
    final isMusic = plugin.type == 'music' ||
        plugin.format == 'musicfree' ||
        plugin.format == 'lx' ||
        plugin.format == 'podcast';
    if (isMusic) {
      final charts = await this.charts();
      final tracks =
          charts.fold<int>(0, (s, c) => s + c.tracks.length);
      if (tracks == 0) return (ok: false, msg: '失效 · 榜单为空');
      return (ok: true, msg: '可用 · 榜单 $tracks 首');
    }
    final r = await _invoke('home', {});
    final items = _items(r);
    final cats = (((r as Map?)?['categories'] as List?) ?? []).length;
    if (items.isEmpty && cats == 0) {
      return (ok: false, msg: '失效 · 首页无内容');
    }
    if (items.isEmpty) {
      // 只有分类没列表：点开可能有内容，标需确认不误判失效。
      return (ok: false, msg: '需确认 · 只有分类，首页列表为空');
    }
    return (ok: true, msg: '可用 · 首页 ${items.length} 条');
  }

  Future<(List<({String id, String name})>, List<MediaItem>)> home() async {
    final r = await _cached('home', {});
    final cats = (((r as Map?)?['categories'] as List?) ?? [])
        .whereType<Map>()
        .map((c) => (id: '${c['id']}', name: '${c['name']}'))
        .toList();
    return (cats, _items(r));
  }

  // 分类/搜索同样走 5 分钟缓存+在途去重：切分类来回、重复搜索秒显，
  // 不再每次完整重跑插件+网络。下拉刷新 clearResultCache 清掉。
  Future<List<MediaItem>> category(String id, int page) async {
    final r = await _cached(
        'category', {'id': id, 'page': page, 'filters': {}});
    return _items(r);
  }

  Future<List<MediaItem>> search(String keyword, int page) async {
    final r = await _cached('search', {'keyword': keyword, 'page': page});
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
    final r = await _cached('detail', {'id': id});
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
      String id, String chapterId, {bool force = false}) async {
    final failKey = '${plugin.manifestUrl}|pages|$id,$chapterId';
    if (!force) {
      final fail = _failureCache[failKey];
      if (fail != null &&
          DateTime.now().millisecondsSinceEpoch - fail.$2 <
              _failureTtlMs) {
        throw Exception(fail.$1);
      }
    }
    final dynamic r;
    try {
      // 总封顶 15 秒：内层请求不取消，迟到成功仍回写缓存，
      // 点重试多半直接命中，不用从零再等一轮。
      r = await _cached('pages', {'id': id, 'chapterId': chapterId})
          .timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw Exception('章节加载超时（15 秒），源站响应太慢，点重试再试或换个源');
    } catch (e) {
      final msg = cleanError(e);
      if (isBlockedError(msg)) {
        final friendly = friendlyChapterError(msg);
        _failureCache[failKey] =
            (friendly, DateTime.now().millisecondsSinceEpoch);
        throw Exception(friendly);
      }
      rethrow;
    }
    _failureCache.remove(failKey);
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
        // 源给大图字段时优先原图，不拿缩略图下载。
        var url = '';
        for (final k in const [
          'original', 'originalUrl', 'large', 'largeUrl', 'full', 'fullUrl',
          'hd', 'hdUrl', 'src', 'url', 'image'
        ]) {
          final v = '${img[k] ?? ''}'.trim();
          if (v.startsWith('http')) {
            url = v;
            break;
          }
        }
        if (url.isEmpty) url = '${img['url'] ?? ''}';
        if (url.isNotEmpty && img['transform'] == true && _isVenera) {
          await CoverProxy.ensureStarted();
          url = CoverProxy.wrapVeneraImage(
              url, plugin.manifestUrl, id, chapterId, h);
        }
        if (url.isNotEmpty) images.add((url: url, headers: h));
      }
    }
    if (images.isEmpty) throw Exception('这一话没有图片');
    return images;
  }

  /// 小说章节正文：段落列表（个别源返回图片版正文，images 非空）。
  Future<({String title, List<String> paragraphs, List<String> images})>
      content(String bookId, String chapterId) async {
    final r =
        await _invoke('content', {'bookId': bookId, 'chapterId': chapterId});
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
    final r = await _invokeMusic(
        'search', {'keyword': keyword, 'page': page});
    return (((r as Map?)?['items'] as List?) ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<List<({String name, List<Map<String, dynamic>> tracks})>>
      charts() async {
    final r = await _invokeMusic('charts', {});
    // 榜单字段两形态：{charts:[...]} 与缝合版音乐插件的
    // {items:[{name,tracks}]}，都认，不让榜单空白。
    final rawCharts = ((r as Map?)?['charts'] as List?) ??
        ((r as Map?)?['items'] as List?) ??
        [];
    return rawCharts
        .whereType<Map>()
        .map((c) => (
              name: '${c['name'] ?? c['title'] ?? '榜单'}',
              tracks: (((c['tracks'] as List?) ?? []))
                  .whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList(),
            ))
        .toList();
  }

  Future<({String url, Map<String, String> headers, String quality})>
      playTrack(Map<String, dynamic> track, String quality) async {
    if (isAudio) {
      // 有声书复用音乐播放页：track.id 是章节地址，bookId 在 track 里
      final a = await audioUrl('${track['bookId'] ?? ''}', '${track['id']}');
      return (url: a.url, headers: a.headers, quality: quality);
    }
    final r = await _invokeMusic('play', {...track, 'quality': quality});
    if (r is! Map) throw Exception('取播放地址失败');
    final url = '${r['url'] ?? ''}';
    if (url.isEmpty) throw Exception('未获取到播放地址，换个源或音质试试');
    final headers = <String, String>{};
    ((r['headers'] as Map?) ?? {}).forEach((k, v) => headers['$k'] = '$v');
    return (url: url, headers: headers, quality: '${r['quality'] ?? quality}');
  }

  Future<({String lrc, String tlyric})> lyrics(
      Map<String, dynamic> track) async {
    if (isAudio || _isLegado) return (lrc: '', tlyric: '');
    try {
      final r = await _invokeMusic('lyrics', {...track});
      if (r is String && r.trim().isNotEmpty) return (lrc: r, tlyric: '');
      if (r is Map) {
        final lrc = '${r['lrc'] ?? r['rawLrc'] ?? r['lyric'] ?? r['lyrics'] ?? ''}';
        return (
          lrc: lrc == 'null' ? '' : lrc,
          tlyric: '${r['tlyric'] ?? r['translation'] ?? ''}'
        );
      }
    } catch (_) {}
    return (lrc: '', tlyric: '');
  }
}
