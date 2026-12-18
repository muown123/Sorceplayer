import '../models/models.dart';
import 'media_sources.dart';
import 'store.dart';

/// 统一收藏：影片走旧存储 `favorites`（Favorite，站点快照），
/// 音乐/漫画/小说/听书/直播走 `media_favorites`（JSON 条目，
/// 存插件快照/条目 id/频道 url，点开能直达详情或播放）。
/// 旧数据兼容：影片无 kind 归 video；「我喜欢的歌曲」即 kind=music。
class FavEntry {
  /// video / music / comic / novel / audiobook / live
  final String kind;
  final String key;
  final String title;
  final String cover;
  final String subtitle;
  final int addedAtMs;

  /// kind=video 时的影片收藏；其余为 media_favorites 原始条目。
  final Favorite? video;
  final Map<String, dynamic>? media;

  const FavEntry({
    required this.kind,
    required this.key,
    required this.title,
    this.cover = '',
    this.subtitle = '',
    this.addedAtMs = 0,
    this.video,
    this.media,
  });

  static const kinds = ['video', 'music', 'comic', 'novel', 'audiobook', 'live'];

  static String labelOf(String kind) => switch (kind) {
        'video' => '影片',
        'music' => '音乐',
        'comic' => '漫画',
        'novel' => '小说',
        'audiobook' => '听书',
        'live' => '直播',
        _ => kind,
      };
}

class Favorites {
  static const mediaKey = 'media_favorites';

  static Future<List<Map<String, dynamic>>> loadMedia() =>
      Store.loadJsonList(mediaKey);

  /// 全部收藏（最新在前），影片与媒体合并。
  static Future<List<FavEntry>> loadAll() async {
    final out = <FavEntry>[];
    for (final f in await Store.loadFavorites()) {
      out.add(FavEntry(
        kind: 'video',
        key: f.key,
        title: f.name,
        cover: f.pic,
        subtitle: f.remarks.isNotEmpty ? f.remarks : f.site.name,
        addedAtMs: f.addedAtMs,
        video: f,
      ));
    }
    for (final e in await loadMedia()) {
      var kind = '${e['kind'] ?? ''}';
      if (!FavEntry.kinds.contains(kind)) {
        // 旧条目无 kind：按插件 type 推断，推不出归小说（书架旧数据）。
        final type = e['plugin'] is Map ? '${(e['plugin'] as Map)['type'] ?? ''}' : '';
        kind = FavEntry.kinds.contains(type) ? type : 'novel';
      }
      out.add(FavEntry(
        kind: kind,
        key: '${e['key'] ?? ''}',
        title: '${e['title'] ?? ''}',
        cover: '${e['cover'] ?? ''}',
        subtitle: '${e['subtitle'] ?? e['artist'] ?? e['pluginName'] ?? e['group'] ?? ''}',
        addedAtMs: (e['addedAtMs'] as num?)?.toInt() ?? 0,
        media: e,
      ));
    }
    out.sort((a, b) => b.addedAtMs.compareTo(a.addedAtMs));
    return out;
  }

  static Future<bool> isMediaFav(String key) async =>
      (await loadMedia()).any((e) => e['key'] == key);

  /// 切换一条媒体收藏（音乐/漫画/小说/听书/直播），返回切换后是否已收藏。
  static Future<bool> toggleMedia(Map<String, dynamic> entry) async {
    final list = await loadMedia();
    final i = list.indexWhere((e) => e['key'] == entry['key']);
    if (i >= 0) {
      list.removeAt(i);
      await Store.saveJsonList(mediaKey, list);
      return false;
    }
    list.insert(0, entry);
    await Store.saveJsonList(mediaKey, list);
    return true;
  }

  static Future<void> remove(FavEntry entry) async {
    if (entry.kind == 'video') {
      await Store.removeFavorite(entry.key);
      return;
    }
    final list = await loadMedia()
      ..removeWhere((e) => e['key'] == entry.key);
    await Store.saveJsonList(mediaKey, list);
  }

  // ---- 各类型条目构造（存够信息，收藏页点开直达）----

  static String musicKey(MediaPlugin plugin, Map<String, dynamic> track) {
    final id = '${track['id'] ?? ''}';
    final ident = id.isNotEmpty
        ? id
        : '${track['title'] ?? ''}|${track['artist'] ?? ''}';
    return 'music|${plugin.manifestUrl}|$ident';
  }

  static Map<String, dynamic> musicEntry(
      MediaPlugin plugin, Map<String, dynamic> track) {
    // track 只留可 JSON 化的标量，播放时原样喂回 playTrack。
    final clean = <String, dynamic>{
      for (final e in track.entries)
        if (e.value is String || e.value is num || e.value is bool)
          e.key: e.value,
    };
    return {
      'key': musicKey(plugin, track),
      'kind': 'music',
      'itemId': '${track['id'] ?? ''}',
      'title': '${track['title'] ?? '未知歌曲'}',
      'cover': '${track['cover'] ?? ''}',
      'artist': '${track['artist'] ?? ''}',
      'subtitle': '${track['artist'] ?? ''}',
      'pluginName': plugin.name,
      'plugin': plugin.toJson(),
      'track': clean,
      'addedAtMs': DateTime.now().millisecondsSinceEpoch,
    };
  }

  static String liveKey(String url) => 'live|$url';

  static Map<String, dynamic> liveEntry({
    required String name,
    required String url,
    required String group,
    required String sourceName,
    required String sourceUrl,
  }) =>
      {
        'key': liveKey(url),
        'kind': 'live',
        'itemId': url,
        'title': name,
        'cover': '',
        'url': url,
        'group': group,
        'subtitle': group.isNotEmpty ? group : sourceName,
        'sourceName': sourceName,
        'sourceUrl': sourceUrl,
        'addedAtMs': DateTime.now().millisecondsSinceEpoch,
      };
}
