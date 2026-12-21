import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'hd_image.dart';
import 'hls_proxy.dart';
import 'store.dart';

/// 离线缓存：视频（直链/HLS）/ 音乐 / 漫画章节 / 小说章节。
/// 元数据存 Store JSON list（key 'offline_entries'），
/// 文件存 app 文档目录 offline/<id>/。
class OfflineEntry {
  final String id;
  final String title;
  final String kind; // video / music / comic / novel
  final String cover; // 本地封面路径（可空）
  final String episode;
  final String sourceName;

  /// 下载时的原始在线地址（视频/音乐）：源被删/链接失效后，
  /// 继续观看靠它对上缓存、播放页靠它判定优先播缓存。
  /// 旧数据为空，按标题+集名匹配兜底。
  final String originUrl;

  /// 下载时的封面在线地址（继续观看条目补图用，可空）。
  final String coverUrl;
  final String localPath; // 文件或目录（漫画/小说为目录）
  final int createdAtMs;
  final int sizeBytes;
  // 漫画图片像素尺寸（单图=该图，章节=最小一张；0=未知，旧数据）。
  final int imageWidth;
  final int imageHeight;
  // 漫画单张离线合并条目：已离线的原章节张号（1 起，升序）。
  // 空 = 整章（或非漫画）；非空 = 只离线了这几张，同章自动合并成一条。
  final List<int> pages;

  const OfflineEntry({
    required this.id,
    required this.title,
    required this.kind,
    this.cover = '',
    this.episode = '',
    this.sourceName = '',
    this.originUrl = '',
    this.coverUrl = '',
    required this.localPath,
    required this.createdAtMs,
    required this.sizeBytes,
    this.imageWidth = 0,
    this.imageHeight = 0,
    this.pages = const [],
  });

  /// 张号压缩展示：第3、5-7、10张；无张号返回空串。
  static String pagesLabelFor(List<int> pages) {
    if (pages.isEmpty) return '';
    final sorted = [...pages]..sort();
    final parts = <String>[];
    var start = sorted.first;
    var prev = sorted.first;
    void flush() =>
        parts.add(start == prev ? '$start' : '$start-$prev');
    for (final n in sorted.skip(1)) {
      if (n == prev + 1) {
        prev = n;
      } else {
        flush();
        start = prev = n;
      }
    }
    flush();
    return '第${parts.join('、')}张';
  }

  String get pagesLabel => pagesLabelFor(pages);

  /// 列表展示名：整章只章节名，单张合并条目带张号。
  String get displayEpisode =>
      pages.isEmpty ? episode : '$episode · $pagesLabel';

  OfflineEntry copyWith({int? imageWidth, int? imageHeight}) => OfflineEntry(
        id: id,
        title: title,
        kind: kind,
        cover: cover,
        episode: episode,
        sourceName: sourceName,
        originUrl: originUrl,
        coverUrl: coverUrl,
        localPath: localPath,
        createdAtMs: createdAtMs,
        sizeBytes: sizeBytes,
        imageWidth: imageWidth ?? this.imageWidth,
        imageHeight: imageHeight ?? this.imageHeight,
        pages: pages,
      );

  String get kindLabel => switch (kind) {
        'video' => '视频',
        'music' => '音乐',
        'comic' => '漫画',
        'novel' => '小说',
        _ => kind,
      };

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'kind': kind,
        'cover': cover,
        'episode': episode,
        'sourceName': sourceName,
        'originUrl': originUrl,
        'coverUrl': coverUrl,
        'localPath': localPath,
        'createdAtMs': createdAtMs,
        'sizeBytes': sizeBytes,
        'imageWidth': imageWidth,
        'imageHeight': imageHeight,
        'pages': pages,
      };

  factory OfflineEntry.fromJson(Map<String, dynamic> j) => OfflineEntry(
        id: '${j['id'] ?? ''}',
        title: '${j['title'] ?? ''}',
        kind: '${j['kind'] ?? ''}',
        cover: '${j['cover'] ?? ''}',
        episode: '${j['episode'] ?? ''}',
        sourceName: '${j['sourceName'] ?? ''}',
        originUrl: '${j['originUrl'] ?? ''}',
        coverUrl: '${j['coverUrl'] ?? ''}',
        localPath: '${j['localPath'] ?? ''}',
        createdAtMs: (j['createdAtMs'] as num?)?.toInt() ?? 0,
        sizeBytes: (j['sizeBytes'] as num?)?.toInt() ?? 0,
        imageWidth: (j['imageWidth'] as num?)?.toInt() ?? 0,
        imageHeight: (j['imageHeight'] as num?)?.toInt() ?? 0,
        pages: ((j['pages'] as List?) ?? [])
            .map((e) => (e as num).toInt())
            .where((e) => e > 0)
            .toList()
          ..sort(),
      );
}

typedef OfflineProgress = void Function(double? fraction, String label);

class DownloadCancelled implements Exception {
  @override
  String toString() => '已取消下载';
}

/// 下载控制：暂停/继续/取消。下载循环在检查点等待。
class DownloadControl {
  bool paused = false;
  bool cancelled = false;
  Future<void> checkpoint() async {
    while (paused && !cancelled) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (cancelled) throw DownloadCancelled();
  }
}

class Offline {
  static const _key = 'offline_entries';
  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  static String makeId(String kind, String title, String episode, String salt) =>
      md5.convert(utf8.encode('$kind|$title|$episode|$salt')).toString();

  static Future<List<OfflineEntry>> _loadRaw() async {
    final list = (await Store.loadJsonList(_key))
        .map(OfflineEntry.fromJson)
        .toList();
    list.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    return list;
  }

  /// 列表内存缓存：播放页每集解析都要查缓存命中，
  /// 不能每集全量读盘+漫画合并。增删条目时失效。
  static List<OfflineEntry>? _loadCache;

  /// 读取离线列表，并把旧版「章节 · 第N张」单张条目
  /// 自动合并成同章一条（保留原张号）；整章已下载的单张直接吸收。
  static Future<List<OfflineEntry>> load() async {
    final cached = _loadCache;
    if (cached != null) return List.of(cached);
    final list = await _mergeLegacyComicImages(await _loadRaw());
    list.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    _loadCache = List.of(list);
    return list;
  }

  static ({String chapter, int page})? _legacySingle(OfflineEntry e) {
    if (e.kind != 'comic' || e.pages.isNotEmpty) return null;
    final m = RegExp(r'^(.*) · 第(\d+)张$').firstMatch(e.episode);
    if (m == null) return null;
    final page = int.tryParse(m.group(2)!) ?? 0;
    if (page < 1) return null;
    return (chapter: m.group(1)!, page: page);
  }

  static Future<List<OfflineEntry>> _mergeLegacyComicImages(
      List<OfflineEntry> list) async {
    final groups =
        <String, List<({OfflineEntry entry, String chapter, int page, File file})>>{};
    for (final e in list) {
      final single = _legacySingle(e);
      if (single == null) continue;
      final images = await comicImages(e);
      // 旧单张条目目录里只有 1 张图；多图的是真章节名带「第N张」，不动。
      if (images.length != 1) continue;
      groups
          .putIfAbsent('${e.title}|${single.chapter}|${e.sourceName}',
              () => [])
          .add((entry: e, chapter: single.chapter, page: single.page, file: images.first));
    }
    // 整章与同章单张合并条目并存（旧版本/中断残留）：整章吸收单张条目。
    final wholeKeys = {
      for (final e in list)
        if (e.kind == 'comic' && e.pages.isEmpty)
          '${e.title}|${e.episode}|${e.sourceName}'
    };
    final absorbed = [
      for (final e in list)
        if (e.kind == 'comic' &&
            e.pages.isNotEmpty &&
            wholeKeys.contains('${e.title}|${e.episode}|${e.sourceName}'))
          e
    ];
    if (absorbed.isNotEmpty) {
      for (final e in absorbed) {
        final d = Directory(e.localPath);
        if (await d.exists()) await d.delete(recursive: true);
      }
      list = [
        for (final e in list)
          if (!absorbed.contains(e)) e
      ];
      await Store.saveJsonList(_key, list.map((e) => e.toJson()).toList());
    }
    if (groups.isEmpty) return list;

    final removeIds = <String>{};
    final replacements = <String, OfflineEntry>{};
    for (final group in groups.values) {
      final first = group.first.entry;
      final chapter = group.first.chapter;
      try {
        // 整章已离线：单张已被整章包含，吸收删除，不再重复占一条。
        final wholeId = comicId(first.title, chapter, first.sourceName);
        if (list.any((e) => e.id == wholeId)) {
          for (final g in group) {
            removeIds.add(g.entry.id);
            final d = Directory(g.entry.localPath);
            if (await d.exists()) await d.delete(recursive: true);
          }
          continue;
        }
        final pagesId = comicPagesId(first.title, chapter, first.sourceName);
        OfflineEntry? existing;
        for (final e in list) {
          if (e.id == pagesId) existing = e;
        }
        final dir = await _entryDir(pagesId, reuse: true);
        final pages = <int>{...?existing?.pages};
        var cover = existing?.cover ?? '';
        if (cover.isNotEmpty && !await File(cover).exists()) cover = '';
        var created = existing?.createdAtMs ?? 0;
        var minW = existing?.imageWidth ?? 0;
        var minH = existing?.imageHeight ?? 0;
        group.sort((a, b) => a.page.compareTo(b.page));
        // 先全部拷贝成功，再删旧条目目录，失败可下次重试合并。
        for (final g in group) {
          created =
              created > g.entry.createdAtMs ? created : g.entry.createdAtMs;
          if (g.entry.imageWidth > 0 &&
              (minW == 0 ||
                  g.entry.imageWidth * g.entry.imageHeight < minW * minH)) {
            minW = g.entry.imageWidth;
            minH = g.entry.imageHeight;
          }
          if (cover.isEmpty &&
              g.entry.cover.isNotEmpty &&
              await File(g.entry.cover).exists()) {
            cover = '${dir.path}/cover.jpg';
            await File(g.entry.cover).copy(cover);
          }
          if (pages.contains(g.page)) continue; // 同张重复，保留已有
          final stem = 'img${(g.page - 1).toString().padLeft(4, '0')}';
          final ext = _extOf(g.file.path, 'jpg');
          await g.file.copy('${dir.path}/$stem.$ext');
          pages.add(g.page);
        }
        for (final g in group) {
          removeIds.add(g.entry.id);
          final d = Directory(g.entry.localPath);
          if (await d.exists()) await d.delete(recursive: true);
        }
        replacements[pagesId] = OfflineEntry(
          id: pagesId,
          title: first.title,
          kind: 'comic',
          cover: cover,
          episode: chapter,
          sourceName: first.sourceName,
          localPath: dir.path,
          createdAtMs: created,
          sizeBytes: await _dirSize(dir),
          imageWidth: minW,
          imageHeight: minH,
          pages: pages.toList()..sort(),
        );
      } catch (_) {
        // 合并失败保留旧单张条目，下次读取再试，不挡离线页打开。
        continue;
      }
    }
    if (removeIds.isEmpty && replacements.isEmpty) return list;
    final merged = [
      for (final e in list)
        if (!removeIds.contains(e.id) && !replacements.containsKey(e.id)) e,
      ...replacements.values,
    ];
    await Store.saveJsonList(_key, merged.map((e) => e.toJson()).toList());
    return merged;
  }

  static Future<bool> exists(String id) async =>
      (await load()).any((e) => e.id == id);

  static Future<void> _add(OfflineEntry entry) async {
    _loadCache = null;
    final list = await _loadRaw()
      ..removeWhere((e) => e.id == entry.id)
      ..insert(0, entry);
    await Store.saveJsonList(_key, list.map((e) => e.toJson()).toList());
  }

  static Future<void> delete(OfflineEntry entry) async {
    _loadCache = null;
    final dir = Directory(
        '${(await _root()).path}/${entry.id}');
    if (await dir.exists()) await dir.delete(recursive: true);
    final list = await _loadRaw()
      ..removeWhere((e) => e.id == entry.id);
    await Store.saveJsonList(_key, list.map((e) => e.toJson()).toList());
  }

  static Future<Directory> _root() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/offline');
    await dir.create(recursive: true);
    return dir;
  }

  static Future<Directory> _entryDir(String id,
      {bool reuse = false}) async {
    final dir = Directory('${(await _root()).path}/$id');
    if (!reuse && await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    return dir;
  }

  static String comicId(String title, String episode, String sourceName) =>
      makeId('comic', title, episode, sourceName);

  /// 同章单张合并条目 id（与整章 id 区分，免得误标整章已下载）。
  static String comicPagesId(
          String title, String episode, String sourceName) =>
      makeId('comic', title, episode, '$sourceName|pages');

  /// 某部漫画已下载章节的 entry id 集合（章节标记/跳过重复下载）。
  static Future<Set<String>> downloadedComicIds(
      String title, String sourceName) async {
    final list = await load();
    return {
      for (final e in list)
        if (e.kind == 'comic' &&
            e.pages.isEmpty &&
            e.title == title &&
            e.sourceName == sourceName)
          e.id
    };
  }

  static Future<OfflineEntry?> comicEntry(
      String title, String episode, String sourceName) async {
    final id = comicId(title, episode, sourceName);
    for (final e in await load()) {
      if (e.id == id) return e;
    }
    return null;
  }

  static Future<int> _dirSize(Directory dir) async {
    var total = 0;
    await for (final f in dir.list(recursive: true)) {
      if (f is File) total += await f.length();
    }
    return total;
  }

  static String fmtSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  static Map<String, String> _withUa(Map<String, String> headers) =>
      {'User-Agent': _ua, ...headers};

  /// 流式下载单文件，带进度。
  static Future<void> _downloadFile(String url, Map<String, String> headers,
      File dest, OfflineProgress? onProgress, String label,
      {DownloadControl? control}) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(_withUa(headers));
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw Exception('下载失败 HTTP ${resp.statusCode}');
      }
      final total = resp.contentLength ?? 0;
      var received = 0;
      final sink = dest.openWrite();
      await for (final chunk in resp.stream) {
        await control?.checkpoint();
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(
            total > 0 ? received / total : null,
            '$label ${fmtSize(received)}${total > 0 ? ' / ${fmtSize(total)}' : ''}');
      }
      await sink.close();
      if (received == 0) throw Exception('下载内容为空');
    } finally {
      client.close();
    }
  }

  static Future<String> _saveCover(
      Directory dir, String coverUrl, Map<String, String> headers) async {
    if (coverUrl.isEmpty || coverUrl.startsWith('file://')) return '';
    try {
      // 封面也下高清原图（推导去尺寸参数，失败回退原 URL）。
      final hd = await HdImage.fetchOriginal(coverUrl, _withUa(headers),
          compareOriginal: false);
      final f = File('${dir.path}/cover.jpg');
      await f.writeAsBytes(hd.bytes, flush: true);
      return f.path;
    } catch (_) {
      return '';
    }
  }

  static String _extOf(String url, String fallback) {
    final path = Uri.tryParse(url)?.path ?? '';
    final m = RegExp(r'\.([A-Za-z0-9]{2,5})$').firstMatch(path);
    return m == null ? fallback : m.group(1)!.toLowerCase();
  }

  /// 视频/音乐：直链文件或 HLS（自动选最高码率、去前置广告）。
  static Future<OfflineEntry> downloadMedia({
    required String kind, // video / music
    required String title,
    String episode = '',
    String coverUrl = '',
    String sourceName = '',
    required String url,
    Map<String, String> headers = const {},
    OfflineProgress? onProgress,
  }) async {
    final id = makeId(kind, title, episode, url);
    if (await exists(id)) throw Exception('已在离线缓存中，不重复下载');
    final dir = await _entryDir(id);
    try {
      final cover = await _saveCover(dir, coverUrl, headers);
      final String localPath;
      if (await HlsProxy.probeIsHls(url, headers)) {
        localPath = await _downloadHls(url, headers, dir, onProgress);
      } else {
        final ext = _extOf(url, kind == 'music' ? 'mp3' : 'mp4');
        final dest = File('${dir.path}/media.$ext');
        await _downloadFile(url, headers, dest, onProgress, '下载中');
        localPath = dest.path;
      }
      final entry = OfflineEntry(
        id: id,
        title: title,
        kind: kind,
        cover: cover,
        episode: episode,
        sourceName: sourceName,
        originUrl: url,
        coverUrl: coverUrl,
        localPath: localPath,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
        sizeBytes: await _dirSize(dir),
      );
      await _add(entry);
      // 视频缓存后保一条继续观看：之后源被删、在线地址失效，
      // 继续观看里仍有这集且能从缓存播（播放页判定）。
      if (kind == 'video') await ensureContinueWatching(entry);
      return entry;
    } catch (e) {
      if (await dir.exists()) await dir.delete(recursive: true);
      rethrow;
    }
  }

  /// 按标题+集名（或原始地址精确对上）找可播的视频缓存。
  /// 文件已丢失的条目不算，免得播放页切过去播空气。
  /// [originUrl] 精确命中优先，其次标题+集名。
  static Future<OfflineEntry?> videoEntryFor({
    required String title,
    String episode = '',
    String originUrl = '',
  }) async {
    OfflineEntry? byName;
    for (final e in await load()) {
      if (e.kind != 'video') continue;
      if (!await File(e.localPath).exists()) continue;
      if (originUrl.isNotEmpty && e.originUrl == originUrl) return e;
      if (byName == null &&
          e.title == title &&
          e.episode == episode) {
        byName = e;
      }
    }
    return byName;
  }

  /// 缓存条目的本地播放地址（file://，HLS 为本地 playlist）。
  static String playableUri(OfflineEntry entry) =>
      Uri.file(entry.localPath).toString();

  /// 保继续观看条目：已有同集历史（原始地址或标题+集名对上）
  /// 就保留其进度/封面/源名只刷新时间；没有就新建一条指向
  /// 原始地址（无原始地址指向本地文件）。历史本身不依赖源
  /// 是否还存在，源被删后条目仍在，点开由播放页改播缓存。
  static Future<void> ensureContinueWatching(OfflineEntry entry) async {
    if (entry.kind != 'video') return;
    try {
      WatchHistory? existing;
      for (final h in await Store.loadHistory()) {
        if (h.kind == 'live') continue;
        if ((entry.originUrl.isNotEmpty && h.url == entry.originUrl) ||
            (h.title == entry.title && h.episode == entry.episode)) {
          existing = h;
          break;
        }
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      await Store.upsertHistory(WatchHistory(
        title: entry.title,
        episode: entry.episode,
        url: existing?.url ??
            (entry.originUrl.isNotEmpty
                ? entry.originUrl
                : playableUri(entry)),
        pic: (existing?.pic.isNotEmpty ?? false)
            ? existing!.pic
            : entry.coverUrl,
        positionSec: existing?.positionSec ?? 0,
        durationSec: existing?.durationSec ?? 0,
        updatedAtMs: now,
        kind: 'video',
        sourceName: (existing?.sourceName.isNotEmpty ?? false)
            ? existing!.sourceName
            : entry.sourceName,
        adsStrippedSec: existing?.adsStrippedSec ?? -1,
      ));
    } catch (_) {
      // 历史写入失败不影响缓存本身已下载成功。
    }
  }

  /// HLS：master 选最高码率 → 去前置广告 → 下全部 segment/密钥/MAP
  /// → 生成本地 playlist（相对文件名）。返回本地 playlist 路径。
  static Future<String> _downloadHls(String url, Map<String, String> headers,
      Directory dir, OfflineProgress? onProgress) async {
    var playlistUrl = url;
    var text = await _fetchText(playlistUrl, headers);
    // master → 最高码率 variant（最多跳两层）
    for (var hop = 0; hop < 2 && text.contains('#EXT-X-STREAM-INF'); hop++) {
      final variant = _topVariantUrl(text, playlistUrl);
      if (variant == null) break;
      playlistUrl = variant;
      text = await _fetchText(playlistUrl, headers);
    }
    if (!text.contains('#EXTM3U')) throw Exception('不是有效的 m3u8');
    // 去前置广告（与在线播放同一算法）
    final stripped = stripPreRollAds(text, playlistUrl);
    final lines = stripped.text.split('\n');

    // 收集要下载的资源：segment 行 + KEY/MAP 的 URI
    final resources = <String, String>{}; // 绝对URL -> 本地文件名
    String localName(String absUrl, String prefix) {
      if (resources.containsKey(absUrl)) return resources[absUrl]!;
      final ext = _extOf(absUrl, prefix == 'seg' ? 'ts' : 'bin');
      final name =
          '$prefix${resources.length.toString().padLeft(5, '0')}.$ext';
      resources[absUrl] = name;
      return name;
    }

    final outLines = <String>[];
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-KEY') || line.startsWith('#EXT-X-MAP')) {
        outLines.add(line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
          final abs = Uri.parse(playlistUrl).resolve(m.group(1)!).toString();
          return 'URI="${localName(abs, line.startsWith('#EXT-X-KEY') ? 'key' : 'map')}"';
        }));
        continue;
      }
      if (line.startsWith('#')) {
        outLines.add(line);
        continue;
      }
      final abs = Uri.parse(playlistUrl).resolve(line).toString();
      outLines.add(localName(abs, 'seg'));
    }
    if (resources.isEmpty) throw Exception('playlist 里没有分片');

    var done = 0;
    for (final e in resources.entries) {
      await _downloadFile(e.key, headers, File('${dir.path}/${e.value}'),
          null, '');
      done++;
      onProgress?.call(done / resources.length, '下载分片 $done/${resources.length}');
    }
    final playlistFile = File('${dir.path}/index.m3u8');
    await playlistFile.writeAsString(outLines.join('\n'), flush: true);
    return playlistFile.path;
  }

  static String? _topVariantUrl(String master, String baseUrl) {
    final lines = master.split('\n');
    var bestBw = -1;
    String? best;
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
      final bw = int.tryParse(
              RegExp(r'BANDWIDTH=(\d+)').firstMatch(lines[i])?.group(1) ??
                  '') ??
          0;
      for (var j = i + 1; j < lines.length; j++) {
        final sub = lines[j].trim();
        if (sub.isEmpty || sub.startsWith('#')) continue;
        if (bw >= bestBw) {
          bestBw = bw;
          best = Uri.parse(baseUrl).resolve(sub).toString();
        }
        break;
      }
    }
    return best;
  }

  static Future<String> _fetchText(
      String url, Map<String, String> headers) async {
    final resp = await http
        .get(Uri.parse(url), headers: _withUa(headers))
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('拉取 playlist 失败 HTTP ${resp.statusCode}');
    }
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  /// 漫画章节：图片 4 并发下载，单图失败重试 3 次；
  /// 已存在的图片跳过（暂停/取消后重下可续）。
  static Future<OfflineEntry> downloadComicChapter({
    required String title,
    required String episode,
    String coverUrl = '',
    String sourceName = '',
    required List<({String url, Map<String, String> headers})> images,
    OfflineProgress? onProgress,
    DownloadControl? control,
  }) async {
    final id = comicId(title, episode, sourceName);
    if (await exists(id)) throw Exception('已在离线缓存中，不重复下载');
    if (images.isEmpty) throw Exception('这一话没有图片');
    final dir = await _entryDir(id, reuse: true);
    // 不删目录：取消/失败保留已下图片，下次续下。
    final cover = await _saveCover(dir, coverUrl, images.first.headers);
    var done = 0;
    var next = 0;
    Object? firstError;
    // 校验像素：记录最小一张尺寸，完成后提示/存条目。
    var minW = 0;
    var minH = 0;
    void noteDims(int w, int h) {
      if (w <= 0 || h <= 0) return;
      if (minW == 0 || w * h < minW * minH) {
        minW = w;
        minH = h;
      }
    }
    Future<void> worker() async {
      while (true) {
        await control?.checkpoint();
        final i = next++;
        if (i >= images.length) return;
        final stem = 'img${i.toString().padLeft(4, '0')}';
        // 已下过（任意扩展名）跳过，续下不重下。
        var have = false;
        await for (final f in dir.list()) {
          if (f is File &&
              f.uri.pathSegments.last.startsWith('$stem.') &&
              await f.length() > 0) {
            have = true;
            // 续下跳过的图也校验尺寸（只读文件头）。
            try {
              final raf = await f.open();
              final head = await raf.read(65536);
              await raf.close();
              final d = HdImage.dimensions(head);
              noteDims(d.width, d.height);
            } catch (_) {}
            break;
          }
        }
        if (!have) {
          Object? err;
          for (var attempt = 0; attempt < 3; attempt++) {
            try {
              await control?.checkpoint();
              // 高清原图：推导去缩略图参数，校验尺寸，不压缩。
              final hd = await HdImage.fetchOriginal(
                  images[i].url, images[i].headers,
                  // 单图下载与原 URL 比大小取最大；章节批量推导合格省流量。
                  compareOriginal: images.length == 1);
              noteDims(hd.width, hd.height);
              final ext =
                  HdImage.extOfBytes(hd.bytes, _extOf(images[i].url, 'jpg'));
              await File('${dir.path}/$stem.$ext')
                  .writeAsBytes(hd.bytes, flush: true);
              err = null;
              break;
            } on DownloadCancelled {
              rethrow;
            } catch (e) {
              err = e;
              await Future<void>.delayed(
                  Duration(milliseconds: 600 * (attempt + 1)));
            }
          }
          if (err != null) {
            firstError ??= err;
            continue;
          }
        }
        done++;
        onProgress?.call(done / images.length,
            '下载图片 $done/${images.length}'
            '${minW > 0 ? ' · ${minW}×$minH' : ''}');
      }
    }

    await Future.wait([for (var w = 0; w < 4; w++) worker()]);
    if (done < images.length) {
      throw Exception('有 ${images.length - done} 张图片下载失败'
          '${firstError == null ? '' : '：$firstError'}（重下可续）');
    }
    final entry = OfflineEntry(
      id: id,
      title: title,
      kind: 'comic',
      cover: cover,
      episode: episode,
      sourceName: sourceName,
      localPath: dir.path,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      sizeBytes: await _dirSize(dir),
      imageWidth: minW,
      imageHeight: minH,
    );
    await _add(entry);
    // 整章下完后，同章单张合并条目已被整章包含，自动吸收删除。
    final pagesId = comicPagesId(title, episode, sourceName);
    for (final e in await _loadRaw()) {
      if (e.id == pagesId) await delete(e);
    }
    return entry;
  }

  /// 单张漫画图片下载到离线（长按单图）：同章单张自动合并成一条，
  /// 按原张号存 img<张号-1>，条目 pages 记录已离线哪几张；
  /// 不会误标整章已下载。本地 file:// 直接拷贝。
  /// 返回条目的 imageWidth/Height 为本次这张的尺寸（供提示），
  /// 落盘条目存的是已合并图片中的最小尺寸。
  static Future<OfflineEntry> downloadComicImage({
    required String title,
    required String episode,
    required int pageIndex,
    String coverUrl = '',
    String sourceName = '',
    required ({String url, Map<String, String> headers}) image,
  }) async {
    final page = pageIndex + 1;
    // 先迁移旧版单张条目，再判重/合并。
    final list = await load();
    if (list.any((e) => e.id == comicId(title, episode, sourceName))) {
      throw Exception('本章已整章离线，第$page张已在离线缓存中');
    }
    final id = comicPagesId(title, episode, sourceName);
    OfflineEntry? existing;
    for (final e in list) {
      if (e.id == id) existing = e;
    }
    if (existing != null && existing.pages.contains(page)) {
      throw Exception(
          '第$page张已在离线缓存中（本章已离线${existing.pagesLabel}）');
    }
    final dir = await _entryDir(id, reuse: true);
    final stem = 'img${pageIndex.toString().padLeft(4, '0')}';
    final int width;
    final int height;
    if (image.url.startsWith('file://')) {
      final src = File(Uri.parse(image.url).toFilePath());
      if (!await src.exists()) throw Exception('本地图片不存在');
      final dest = File('${dir.path}/$stem.${_extOf(src.path, 'jpg')}');
      if (src.path != dest.path) await src.copy(dest.path);
      var dims = (width: 0, height: 0);
      try {
        final raf = await src.open();
        dims = HdImage.dimensions(await raf.read(65536));
        await raf.close();
      } catch (_) {}
      width = dims.width;
      height = dims.height;
    } else {
      // 高清原图：推导去缩略图参数并与原图比大小取最大，不压缩。
      final hd = await HdImage.fetchOriginal(image.url, image.headers,
          compareOriginal: true);
      final ext = HdImage.extOfBytes(hd.bytes, _extOf(image.url, 'jpg'));
      await File('${dir.path}/$stem.$ext')
          .writeAsBytes(hd.bytes, flush: true);
      width = hd.width;
      height = hd.height;
    }
    var cover = existing?.cover ?? '';
    if (cover.isEmpty || !await File(cover).exists()) {
      cover = await _saveCover(dir, coverUrl, image.headers);
    }
    var minW = existing?.imageWidth ?? 0;
    var minH = existing?.imageHeight ?? 0;
    if (width > 0 && (minW == 0 || width * height < minW * minH)) {
      minW = width;
      minH = height;
    }
    final entry = OfflineEntry(
      id: id,
      title: title,
      kind: 'comic',
      cover: cover,
      episode: episode,
      sourceName: sourceName,
      localPath: dir.path,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      sizeBytes: await _dirSize(dir),
      imageWidth: minW,
      imageHeight: minH,
      pages: [...?existing?.pages, page]..sort(),
    );
    await _add(entry);
    return entry.copyWith(imageWidth: width, imageHeight: height);
  }

  /// 批量下载漫画章节：逐章进行（章内 4 并发），已下载跳过，
  /// 单章失败记录后继续下一章。返回 (完成, 跳过, 失败章节名)。
  static Future<({int done, int skipped, List<String> failed})>
      downloadComicChapters({
    required String title,
    String coverUrl = '',
    String sourceName = '',
    required List<
            ({
              String name,
              Future<List<({String url, Map<String, String> headers})>>
                  Function() fetchImages
            })>
        chapters,
    OfflineProgress? onProgress,
    DownloadControl? control,
  }) async {
    var done = 0;
    var skipped = 0;
    final failed = <String>[];
    for (var i = 0; i < chapters.length; i++) {
      await control?.checkpoint();
      final ch = chapters[i];
      if (await exists(comicId(title, ch.name, sourceName))) {
        skipped++;
        onProgress?.call((i + 1) / chapters.length,
            '第 ${i + 1}/${chapters.length} 章「${ch.name}」已下载，跳过');
        continue;
      }
      try {
        onProgress?.call(i / chapters.length,
            '第 ${i + 1}/${chapters.length} 章「${ch.name}」获取图片…');
        final images = await ch.fetchImages();
        await downloadComicChapter(
          title: title,
          episode: ch.name,
          coverUrl: coverUrl,
          sourceName: sourceName,
          images: images,
          control: control,
          onProgress: (f, label) => onProgress?.call(
              (i + (f ?? 0)) / chapters.length,
              '第 ${i + 1}/${chapters.length} 章「${ch.name}」$label'),
        );
        done++;
      } on DownloadCancelled {
        rethrow;
      } catch (_) {
        failed.add(ch.name);
      }
    }
    return (done: done, skipped: skipped, failed: failed);
  }

  /// 小说章节：段落（+图片版正文图片）存 JSON。
  static Future<OfflineEntry> downloadNovelChapter({
    required String title,
    required String episode,
    String coverUrl = '',
    String sourceName = '',
    required List<String> paragraphs,
    List<String> images = const [],
    OfflineProgress? onProgress,
  }) async {
    final id = makeId('novel', title, episode, sourceName);
    if (await exists(id)) throw Exception('已在离线缓存中，不重复下载');
    final dir = await _entryDir(id);
    try {
      final cover = await _saveCover(dir, coverUrl, const {});
      final localImages = <String>[];
      for (var i = 0; i < images.length; i++) {
        final hd = await HdImage.fetchOriginal(images[i], const {},
            compareOriginal: false);
        final ext = HdImage.extOfBytes(hd.bytes, _extOf(images[i], 'jpg'));
        final name = 'img${i.toString().padLeft(4, '0')}.$ext';
        await File('${dir.path}/$name').writeAsBytes(hd.bytes, flush: true);
        localImages.add(name);
        onProgress?.call(
            (i + 1) / images.length, '下载图片 ${i + 1}/${images.length}');
      }
      await File('${dir.path}/content.json').writeAsString(
        jsonEncode({'paragraphs': paragraphs, 'images': localImages}),
        flush: true,
      );
      final entry = OfflineEntry(
        id: id,
        title: title,
        kind: 'novel',
        cover: cover,
        episode: episode,
        sourceName: sourceName,
        localPath: dir.path,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
        sizeBytes: await _dirSize(dir),
      );
      await _add(entry);
      return entry;
    } catch (e) {
      if (await dir.exists()) await dir.delete(recursive: true);
      rethrow;
    }
  }

  /// 漫画离线图片文件（按原张号 img<张号-1> 数值排序，排除封面）。
  static Future<List<File>> comicImages(OfflineEntry entry) async {
    final dir = Directory(entry.localPath);
    if (!await dir.exists()) return [];
    final files = await dir
        .list()
        .where((f) =>
            f is File && f.uri.pathSegments.last.startsWith('img'))
        .cast<File>()
        .toList();
    int numOf(File f) =>
        int.tryParse(RegExp(r'img(\d+)')
                .firstMatch(f.uri.pathSegments.last)
                ?.group(1) ??
            '') ??
        0;
    files.sort((a, b) {
      final c = numOf(a).compareTo(numOf(b));
      return c != 0 ? c : a.path.compareTo(b.path);
    });
    return files;
  }

  /// 小说离线正文。
  static Future<({List<String> paragraphs, List<File> images})> novelContent(
      OfflineEntry entry) async {
    final f = File('${entry.localPath}/content.json');
    final data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
    return (
      paragraphs: ((data['paragraphs'] as List?) ?? [])
          .map((e) => '$e')
          .toList(),
      images: ((data['images'] as List?) ?? [])
          .map((e) => File('${entry.localPath}/$e'))
          .toList(),
    );
  }
}

/// 带进度对话框执行下载，完成/失败 SnackBar 提示。
Future<void> runOfflineDownload(
  BuildContext context,
  String title,
  Future<OfflineEntry> Function(OfflineProgress onProgress) task,
) async {
  final progress = ValueNotifier<({double? fraction, String label})>(
      (fraction: null, label: '准备下载…'));
  var dialogOpen = true;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: Text('下载「$title」',
          maxLines: 1, overflow: TextOverflow.ellipsis),
      content: ValueListenableBuilder<({double? fraction, String label})>(
        valueListenable: progress,
        builder: (ctx, v, _) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(value: v.fraction),
            const SizedBox(height: 12),
            Text(v.label),
          ],
        ),
      ),
    ),
  ).then((_) => dialogOpen = false);
  try {
    final entry = await task(
        (fraction, label) => progress.value = (fraction: fraction, label: label));
    if (context.mounted && dialogOpen) Navigator.pop(context);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              '已下载到离线缓存（${Offline.fmtSize(entry.sizeBytes)}）')));
    }
  } catch (e) {
    if (context.mounted && dialogOpen) Navigator.pop(context);
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('下载失败：$e')));
    }
  }
}

/// 漫画批量下载对话框：进度 + 暂停/继续 + 取消，结束汇总提示。
Future<void> runComicDownload(
  BuildContext context,
  String title,
  Future<({int done, int skipped, List<String> failed})> Function(
          OfflineProgress onProgress, DownloadControl control)
      task,
) async {
  final control = DownloadControl();
  final progress = ValueNotifier<({double? fraction, String label})>(
      (fraction: null, label: '准备下载…'));
  final paused = ValueNotifier(false);
  var dialogOpen = true;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: Text('下载「$title」',
          maxLines: 1, overflow: TextOverflow.ellipsis),
      content: ValueListenableBuilder<({double? fraction, String label})>(
        valueListenable: progress,
        builder: (ctx, v, _) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(value: v.fraction),
            const SizedBox(height: 12),
            Text(v.label),
            if (v.fraction != null) ...[
              const SizedBox(height: 4),
              Text('${(v.fraction! * 100).toStringAsFixed(0)}%',
                  style: TextStyle(
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            control.cancelled = true;
            control.paused = false;
          },
          child: const Text('取消下载'),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: paused,
          builder: (ctx, p, _) => FilledButton(
            onPressed: () {
              control.paused = !p;
              paused.value = !p;
            },
            child: Text(p ? '继续' : '暂停'),
          ),
        ),
      ],
    ),
  ).then((_) => dialogOpen = false);
  String msg;
  try {
    final r = await task(
        (fraction, label) =>
            progress.value = (fraction: fraction, label: label),
        control);
    msg = '下载完成：${r.done} 章'
        '${r.skipped > 0 ? '，跳过已下载 ${r.skipped} 章' : ''}'
        '${r.failed.isEmpty ? '' : '，失败 ${r.failed.length} 章（${r.failed.take(3).join('、')}）可重下续传'}';
  } on DownloadCancelled {
    msg = '已取消下载，已下的图片保留，重下可续';
  } catch (e) {
    msg = '下载失败：$e';
  }
  if (context.mounted && dialogOpen) Navigator.pop(context);
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }
}
