import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'media_sources.dart';

/// 漫画缓存设置 + 已读/书签状态（D 组新增）。
///
/// 离线下载本体在 offline.dart（B 组在改，本组只读复用
/// Offline.downloadComicChapter(s) / downloadedComicIds），
/// 这里只放：预缓存下一章开关、仅 WiFi 缓存开关、
/// 网络粗判、每本书的已读章节/书签/读到哪一页。

class ComicCacheSettings {
  /// 预缓存下一章：阅读时后台把下一章下到离线。默认关。
  bool precacheNext;

  /// 仅 WiFi 缓存：开着时非 WiFi 不启动缓存类下载
  /// （手动缓存接下来 N 章 / 预缓存下一章都受它管；
  /// 用户在下载弹窗里明确点的整章下载不受限，那是明示操作）。
  bool wifiOnly;

  ComicCacheSettings({this.precacheNext = false, this.wifiOnly = false});

  static const _prefix = 'comic_cache_';

  static Future<ComicCacheSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    return ComicCacheSettings(
      precacheNext: prefs.getBool('${_prefix}precacheNext') ?? false,
      wifiOnly: prefs.getBool('${_prefix}wifiOnly') ?? false,
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('${_prefix}precacheNext', precacheNext);
    await prefs.setBool('${_prefix}wifiOnly', wifiOnly);
  }
}

/// 网络类型粗判。
///
/// 项目里没有 connectivity_plus 包（pubspec 无此依赖，
/// 本组不许改 pubspec），只能用 dart:io NetworkInterface
/// 按接口名粗判：
/// - WiFi/有线：en0（iOS WiFi；macOS 亦然）、wlan*（Android）、
///   eth* / en1+（有线）；
/// - 蜂窝：pdp_ip*（iOS）、rmnet*/ccmni*（Android）。
/// 判读规则：有 WiFi/有线接口 → 当 WiFi；只有蜂窝接口 →
/// 非 WiFi；都识别不了（桌面/模拟器/特殊 ROM）→ 当 WiFi
/// 放行，避免误拦。注意这是粗判：iOS 开飞行模式只关蜂窝时
/// en0 仍在（判 WiFi 正确）；Android WiFi+蜂窝双开时两类
/// 接口都在，按 WiFi 算（系统默认路由通常走 WiFi）。
/// VPN 的 utun/tun 接口忽略。
class ComicNet {
  static Future<bool> isProbablyWifi() async {
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
      var hasWifi = false;
      var hasCellular = false;
      for (final iface in ifaces) {
        if (iface.addresses.isEmpty) continue;
        final name = iface.name.toLowerCase();
        if (name.startsWith('utun') ||
            name.startsWith('tun') ||
            name.startsWith('ppp') ||
            name.startsWith('awdl') ||
            name.startsWith('llw')) {
          continue;
        }
        if (name == 'en0' ||
            name.startsWith('wlan') ||
            name.startsWith('eth') ||
            name.startsWith('wi-fi') ||
            name.startsWith('wifi') ||
            RegExp(r'^en\d+$').hasMatch(name)) {
          hasWifi = true;
        } else if (name.startsWith('pdp_ip') ||
            name.startsWith('rmnet') ||
            name.startsWith('ccmni') ||
            name.contains('cellular')) {
          hasCellular = true;
        }
      }
      if (hasWifi) return true;
      if (hasCellular) return false;
      return true; // 识别不了不误拦
    } catch (_) {
      return true;
    }
  }

  /// 仅 WiFi 开关下的放行判断：返回 null=可缓存，
  /// 否则是给用户看的拦截原因。
  static Future<String?> cacheBlockReason(
      ComicCacheSettings settings) async {
    if (!settings.wifiOnly) return null;
    if (await isProbablyWifi()) return null;
    return '已开「仅 WiFi 缓存」，当前像是移动网络，先不缓存；'
        '连上 WiFi 再试，或在缓存设置里关掉这个开关';
  }
}

/// 一本书的阅读状态：已读章节 / 书签章节 / 读到哪。
class ComicBookState {
  final Set<String> readChapterIds;
  final Set<String> bookmarkChapterIds;
  String lastChapterId;
  int lastPage; // 0 起，-1=未知
  int lastTotalPages;
  int updatedAtMs;

  ComicBookState({
    Set<String>? readChapterIds,
    Set<String>? bookmarkChapterIds,
    this.lastChapterId = '',
    this.lastPage = -1,
    this.lastTotalPages = 0,
    this.updatedAtMs = 0,
  })  : readChapterIds = readChapterIds ?? {},
        bookmarkChapterIds = bookmarkChapterIds ?? {};

  Map<String, dynamic> toJson() => {
        'read': readChapterIds.toList(),
        'bm': bookmarkChapterIds.toList(),
        'lastChapterId': lastChapterId,
        'lastPage': lastPage,
        'lastTotalPages': lastTotalPages,
        'updatedAtMs': updatedAtMs,
      };

  factory ComicBookState.fromJson(Map j) => ComicBookState(
        readChapterIds: {
          for (final e in (j['read'] as List? ?? [])) '$e'
        },
        bookmarkChapterIds: {
          for (final e in (j['bm'] as List? ?? [])) '$e'
        },
        lastChapterId: '${j['lastChapterId'] ?? ''}',
        lastPage: (j['lastPage'] as num?)?.toInt() ?? -1,
        lastTotalPages: (j['lastTotalPages'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// 已读/书签持久化。bookKey 与详情页 _key 同格式：
/// 'comic|<manifestUrl>|<itemId>'。
class ComicReadState {
  static const _key = 'comic_read_state_v1';
  static const _cap = 200; // 最多记 200 本，超了丢最久没读的

  static Future<Map<String, ComicBookState>> _loadAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return {};
      final decoded = jsonDecode(raw) as Map;
      return {
        for (final e in decoded.entries)
          '${e.key}': ComicBookState.fromJson(e.value as Map),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveAll(Map<String, ComicBookState> all) async {
    if (all.length > _cap) {
      final sorted = all.entries.toList()
        ..sort((a, b) =>
            b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
      all = Map.fromEntries(sorted.take(_cap));
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _key,
          jsonEncode(
              {for (final e in all.entries) e.key: e.value.toJson()}));
    } catch (_) {}
  }

  static Future<ComicBookState> load(String bookKey) async =>
      (await _loadAll())[bookKey] ?? ComicBookState();

  static Future<void> _mutate(
      String bookKey, void Function(ComicBookState) fn) async {
    final all = await _loadAll();
    final state = all.putIfAbsent(bookKey, ComicBookState.new);
    fn(state);
    state.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    await _saveAll(all);
  }

  static Future<void> markRead(String bookKey, String chapterId) =>
      _mutate(bookKey, (s) => s.readChapterIds.add(chapterId));

  /// 返回切换后是否已书签。
  static Future<bool> toggleBookmark(
      String bookKey, String chapterId) async {
    var now = false;
    await _mutate(bookKey, (s) {
      if (s.bookmarkChapterIds.contains(chapterId)) {
        s.bookmarkChapterIds.remove(chapterId);
      } else {
        s.bookmarkChapterIds.add(chapterId);
        now = true;
      }
    });
    return now;
  }

  static Future<void> savePosition(
    String bookKey, {
    required String chapterId,
    required int page,
    required int totalPages,
  }) =>
      _mutate(bookKey, (s) {
        s.lastChapterId = chapterId;
        s.lastPage = page;
        s.lastTotalPages = totalPages;
      });
}

/// 「缓存接下来未读 N 章」选章：从 [fromIndex]（含）往后，
/// 跳过已读、已缓存的，取前 [count] 章的下标。
/// 章节顺序即源给的顺序（通常正序）；源若倒序给出，
/// 「接下来」就是列表里往后的方向，与阅读器下一话一致。
List<int> pickNextUnreadChapters({
  required List<MediaChapter> chapters,
  required int fromIndex,
  required int count,
  required Set<String> readChapterIds,
  required bool Function(int index) isCached,
}) {
  final out = <int>[];
  for (var i = fromIndex.clamp(0, chapters.length);
      i < chapters.length && out.length < count;
      i++) {
    if (readChapterIds.contains(chapters[i].id)) continue;
    if (isCached(i)) continue;
    out.add(i);
  }
  return out;
}
