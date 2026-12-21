import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 数据备份/恢复 + 缓存分项清理（参考 Rex「数据与资源」：
/// 备份恢复、缓存分项 图片/视频/字幕弹幕/模块/接口）。
///
/// 备份只走白名单键：订阅/收藏/历史/设置四段。
/// 敏感项永不导出、导入时也拒收（防手工改备份文件塞回来）：
/// source_configs（Cookie/账号/密码/token）、TMDB Key、
/// 弹幕 API Key、插件人机验证 Cookie、JS 插件本地存储。
/// 订阅链接本身可能带 ticket，备份文件仍应按私密文件保管，
/// 页面上明示。
class BackupService {
  static const formatTag = 'sorce-backup';
  static const formatVersion = 1;

  static const sectionSubscriptions = 'subscriptions';
  static const sectionFavorites = 'favorites';
  static const sectionHistory = 'history';
  static const sectionSettings = 'settings';

  static const sections = [
    sectionSubscriptions,
    sectionFavorites,
    sectionHistory,
    sectionSettings,
  ];

  static String sectionLabel(String s) => switch (s) {
        sectionSubscriptions => '订阅与源',
        sectionFavorites => '收藏与待看',
        sectionHistory => '观看/阅读历史',
        sectionSettings => '设置',
        _ => s,
      };

  static String sectionDesc(String s) => switch (s) {
        sectionSubscriptions => '点播/直播/音乐/漫画/小说/听书源、分组、站点置顶备注',
        sectionFavorites => '影片与媒体收藏、待看清单、追剧集数基线',
        sectionHistory => '断点续播、搜索历史、阅读/听书进度、播放链接历史',
        sectionSettings => '主题/倍速/跳片头片尾/画中画/播放器操控/TMDB 与弹幕开关（不含 Key）',
        _ => '',
      };

  /// 每段的 SharedPreferences 白名单键（精确匹配）。
  static const _sectionKeys = <String, List<String>>{
    sectionSubscriptions: [
      'subscriptions',
      'live_sources',
      'media_sources_music',
      'media_sources_comic',
      'media_sources_novel',
      'media_sources_audiobook',
      'source_groups',
      'site_prefs',
      'deleted_sites',
      'local_source_embedded_v1',
      'icon_libraries_v1',
    ],
    sectionFavorites: [
      'favorites',
      'media_favorites',
      'watchlist',
      'follow_episode_counts',
    ],
    sectionHistory: [
      'watch_history',
      'search_history',
      'media_read_progress',
      'audiobook_progress',
      'play_link_history',
    ],
    sectionSettings: [
      'setting_theme_mode',
      'setting_default_speed',
      'setting_skip_intro_sec',
      'setting_skip_outro_sec',
      'setting_pip_enabled',
      'setting_player_kernel',
      'setting_bottom_bar_v1',
      'my_modules_v1',
      'my_calendar_v1',
      'my_playlists_v1',
      'search_scope_custom',
      'search_scope_sites',
      'setting_incognito',
      'setting_tts_rate',
      'player_controls_v1',
      'plugin_auto_update',
      'plugin_allowed_domains',
    ],
  };

  /// 设置段的白名单前缀（TMDB/弹幕的开关与域名类设置），
  /// Key 与缓存类键在 [_isSensitiveOrCache] 里剔除。
  static const _settingsPrefixes = ['tmdb_', 'danmaku_'];

  /// 永不进备份的键：敏感凭据与纯缓存。
  static bool _isSensitiveOrCache(String key) =>
      key == 'source_configs' ||
      key == 'tmdb_api_key' ||
      key == 'danmaku_apiKey' ||
      key == 'danmaku_apis_v1' ||
      key == 'plugin_verify_cookies' ||
      key == 'danmaku_search_records' ||
      key.startsWith('danmaku_keyword_') ||
      key.startsWith('danmaku_manual_') ||
      key.startsWith('tmdb_cache_') ||
      key.startsWith('cloud_') ||
      key.startsWith('guangya_') ||
      key.startsWith('js_bridge_storage:');

  static bool _keyAllowed(String section, String key) {
    if (_isSensitiveOrCache(key)) return false;
    if ((_sectionKeys[section] ?? const []).contains(key)) return true;
    if (section == sectionSettings) {
      return _settingsPrefixes.any(key.startsWith);
    }
    return false;
  }

  /// 某段当前条数（列表型键数条目，标量键数 1），给页面展示。
  static Future<Map<String, int>> sectionCounts() async {
    final prefs = await SharedPreferences.getInstance();
    final out = <String, int>{};
    for (final s in sections) {
      var n = 0;
      for (final k in _keysOf(prefs, s)) {
        final v = prefs.get(k);
        n += v is List ? v.length : 1;
      }
      out[s] = n;
    }
    return out;
  }

  static List<String> _keysOf(SharedPreferences prefs, String section) {
    final keys = <String>{...?_sectionKeys[section]};
    if (section == sectionSettings) {
      keys.addAll(prefs.getKeys().where(
          (k) => _settingsPrefixes.any(k.startsWith)));
    }
    return keys.where((k) => _keyAllowed(section, k)).toList()..sort();
  }

  /// 导出选中段为备份 Map（可直接 jsonEncode）。
  static Future<Map<String, dynamic>> exportData(
      Set<String> selected) async {
    final prefs = await SharedPreferences.getInstance();
    final data = <String, dynamic>{};
    for (final s in sections.where(selected.contains)) {
      final sec = <String, dynamic>{};
      for (final k in _keysOf(prefs, s)) {
        final v = prefs.get(k);
        if (v == null) continue;
        // SharedPreferences 只有 String/bool/int/double/List<String>，
        // 全部可 JSON 化；int 与 double 靠 JSON 数字形态区分。
        sec[k] = v is List ? List<String>.from(v.cast<String>()) : v;
      }
      data[s] = sec;
    }
    return {
      'app': formatTag,
      'version': formatVersion,
      'exportedAtMs': DateTime.now().millisecondsSinceEpoch,
      'sections': data,
      // 明示未导出的敏感项，收到文件的人也看得懂缺什么。
      'excludedSensitive': [
        '源配置里的 Cookie/账号/密码/token（source_configs）',
        'TMDB API Key',
        '弹幕 API Key',
        '插件人机验证 Cookie 与 JS 插件本地存储',
      ],
    };
  }

  static String encode(Map<String, dynamic> data) =>
      const JsonEncoder.withIndent('  ').convert(data);

  /// 解析并校验备份文本；不是 Sorce 备份时抛带原因的异常。
  static Map<String, dynamic> decode(String text) {
    final Object? raw;
    try {
      raw = jsonDecode(text);
    } catch (e) {
      throw Exception('文件不是合法 JSON（$e）');
    }
    if (raw is! Map) throw Exception('备份格式不对：顶层不是对象');
    final map = raw.cast<String, dynamic>();
    if (map['app'] != formatTag) {
      throw Exception('这不是 Sorce 备份文件（缺少 app=$formatTag 标记）');
    }
    final v = (map['version'] as num?)?.toInt() ?? 0;
    if (v > formatVersion) {
      throw Exception('备份版本 v$v 比当前支持的 v$formatVersion 新，请先更新 Sorce');
    }
    if (map['sections'] is! Map) throw Exception('备份格式不对：缺少 sections');
    return map;
  }

  /// 备份文件里每段的条数（导入前预览用）。
  static Map<String, int> previewCounts(Map<String, dynamic> backup) {
    final secs = (backup['sections'] as Map).cast<String, dynamic>();
    final out = <String, int>{};
    for (final s in sections) {
      final sec = secs[s];
      if (sec is! Map) continue;
      var n = 0;
      for (final e in sec.entries) {
        if (!_keyAllowed(s, '${e.key}')) continue;
        n += e.value is List ? (e.value as List).length : 1;
      }
      out[s] = n;
    }
    return out;
  }

  /// 导入备份。overwrite=false 合并（默认）：列表按业务键去重，
  /// 本地已有条目保留、备份里的新条目补进来；同键冲突时
  /// 观看历史取更新的一条，其余本地优先（不覆盖手改的名字/备注）。
  /// overwrite=true 整段替换。设置段标量两种模式都直接写入。
  /// 返回每段实际写入/新增条数。
  static Future<Map<String, int>> importData(
    Map<String, dynamic> backup, {
    required Set<String> selected,
    bool overwrite = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final secs = (backup['sections'] as Map).cast<String, dynamic>();
    final result = <String, int>{};
    for (final s in sections.where(selected.contains)) {
      final sec = secs[s];
      if (sec is! Map) continue;
      var written = 0;
      for (final e in sec.entries) {
        final key = '${e.key}';
        if (!_keyAllowed(s, key)) continue; // 敏感/未知键一律拒收
        written += await _importKey(prefs, key, e.value,
            overwrite: overwrite);
      }
      result[s] = written;
    }
    return result;
  }

  static Future<int> _importKey(
      SharedPreferences prefs, String key, Object? value,
      {required bool overwrite}) async {
    // 标量设置：直接写，类型按备份里的 JSON 类型还原。
    if (value is bool) {
      await prefs.setBool(key, value);
      return 1;
    }
    if (value is int) {
      await prefs.setInt(key, value);
      return 1;
    }
    if (value is double) {
      await prefs.setDouble(key, value);
      return 1;
    }
    if (value is String) {
      // site_prefs / follow_episode_counts 是 JSON map 字符串：
      // 合并模式按键并集（备份值覆盖同键，本地独有键保留）。
      if (!overwrite &&
          (key == 'site_prefs' ||
              key == 'local_source_embedded_v1' ||
              key == 'follow_episode_counts' ||
              key == 'plugin_allowed_domains')) {
        final merged = _mergeJsonMap(prefs.getString(key), value);
        if (merged != null) {
          await prefs.setString(key, merged);
          return 1;
        }
      }
      await prefs.setString(key, value);
      return 1;
    }
    if (value is List) {
      final incoming = value.map((e) => '$e').toList();
      if (overwrite) {
        await prefs.setStringList(key, incoming);
        return incoming.length;
      }
      final local = prefs.getStringList(key) ?? const <String>[];
      final merged = _mergeStringList(key, local, incoming);
      await prefs.setStringList(key, merged);
      return merged.length - local.length;
    }
    return 0;
  }

  static String? _mergeJsonMap(String? localRaw, String incomingRaw) {
    try {
      final local = localRaw == null || localRaw.isEmpty
          ? <String, dynamic>{}
          : (jsonDecode(localRaw) as Map).cast<String, dynamic>();
      final incoming =
          (jsonDecode(incomingRaw) as Map).cast<String, dynamic>();
      return jsonEncode({...local, ...incoming});
    } catch (_) {
      return null;
    }
  }

  /// 列表合并：本地顺序在前，备份里本地没有的条目按原序追加。
  /// 观看历史同 url 取 updatedAtMs 更新的一条（原位替换）。
  static List<String> _mergeStringList(
      String key, List<String> local, List<String> incoming) {
    final out = List<String>.of(local);
    final indexByDedup = <String, int>{
      for (var i = 0; i < out.length; i++) _dedupKey(key, out[i]): i,
    };
    for (final item in incoming) {
      final dk = _dedupKey(key, item);
      final at = indexByDedup[dk];
      if (at == null) {
        indexByDedup[dk] = out.length;
        out.add(item);
      } else if (key == 'watch_history' &&
          _historyMs(item) > _historyMs(out[at])) {
        out[at] = item;
      }
    }
    // 观看历史保持最新在前（与 Store.loadHistory 的排序口径一致）。
    if (key == 'watch_history') {
      out.sort((a, b) => _historyMs(b).compareTo(_historyMs(a)));
    }
    return out;
  }

  static int _historyMs(String raw) {
    try {
      final j = jsonDecode(raw) as Map;
      return (j['updatedAtMs'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 列表条目的去重业务键；解析不了就用整串（完全相同才算重复）。
  static String _dedupKey(String key, String raw) {
    if (key == 'search_history') return raw;
    try {
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      switch (key) {
        case 'subscriptions':
        case 'live_sources':
        case 'play_link_history':
          return '${j['url'] ?? raw}';
        case 'media_sources_music':
        case 'media_sources_comic':
        case 'media_sources_novel':
        case 'media_sources_audiobook':
          return '${j['origin'] ?? raw}';
        case 'source_groups':
          return '${j['name'] ?? raw}';
        case 'favorites':
        case 'watchlist':
          final site = (j['site'] as Map?)?.cast<String, dynamic>();
          return '${site?['key'] ?? ''}|${site?['api'] ?? ''}|${j['vodId'] ?? ''}';
        default:
          // media_favorites / 阅读与听书进度都带 key 字段。
          final k = '${j['key'] ?? ''}';
          return k.isNotEmpty ? k : raw;
      }
    } catch (_) {
      return raw;
    }
  }
}

/// 缓存分项：图片 / 视频离线 / 字幕弹幕 / 模块代码 / 接口与临时。
/// 只清缓存类目录与缓存键，不碰订阅/收藏/历史/导入的源文件
/// （imported/、imported_files/、media_sources/ 是用户数据）。
/// 例外明示：视频离线清的是已下载内容本身，字幕弹幕含用户
/// 导入的本地弹幕文件，页面确认文案里写清。
class CacheCategory {
  final String id;
  final String label;
  final String desc;
  final int bytes;
  final int files;
  const CacheCategory({
    required this.id,
    required this.label,
    required this.desc,
    this.bytes = 0,
    this.files = 0,
  });

  String get sizeLabel {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}

class CacheService {
  static const image = 'image';
  static const offline = 'offline';
  static const danmaku = 'danmaku';
  static const module = 'module';
  static const api = 'api';

  static const _meta = <String, (String, String)>{
    image: ('图片缓存', '封面与漫画页图片，下次打开重新下载'),
    offline: ('视频离线', '离线下载的视频/漫画内容，清理后需重新下载'),
    danmaku: ('字幕与弹幕', '本地导入的弹幕文件与弹幕匹配记录'),
    module: ('模块代码', 'Venera 等模块代码缓存，下次打开重新拉取'),
    api: ('接口与临时缓存', '订阅站点列表/TMDB 查询缓存与临时文件'),
  };

  static Future<List<Directory>> _dirsOf(String id) async {
    final docs = await getApplicationDocumentsDirectory();
    switch (id) {
      case image:
        return [
          Directory('${docs.path}/cover_cache'),
          Directory('${docs.path}/comic_cache'),
        ];
      case offline:
        return [Directory('${docs.path}/offline')];
      case danmaku:
        return [Directory('${docs.path}/danmaku_local')];
      case module:
        final support = await getApplicationSupportDirectory();
        return [Directory('${support.path}/venera_code_cache')];
      case api:
        final tmp = await getTemporaryDirectory();
        return [Directory('${docs.path}/sub_cache'), tmp];
      default:
        return const [];
    }
  }

  /// 该分项占用的 prefs 缓存键（大小按字符串长度估算）。
  static Future<List<String>> _prefKeysOf(
      String id, SharedPreferences prefs) async {
    switch (id) {
      case offline:
        return const ['offline_entries'];
      case danmaku:
        return const ['danmaku_search_records'];
      case api:
        return [
          'sub_site_counts',
          ...prefs.getKeys().where((k) => k.startsWith('tmdb_cache_')),
        ];
      default:
        return const [];
    }
  }

  static Future<(int, int)> _measureDir(Directory dir) async {
    var bytes = 0, files = 0;
    try {
      if (!await dir.exists()) return (0, 0);
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) {
          files++;
          try {
            bytes += await e.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return (bytes, files);
  }

  /// 五项大小一次测完（目录递归统计，离线大时稍慢，页面给加载态）。
  static Future<List<CacheCategory>> measureAll() async {
    final prefs = await SharedPreferences.getInstance();
    final out = <CacheCategory>[];
    for (final id in _meta.keys) {
      var bytes = 0, files = 0;
      for (final dir in await _dirsOf(id)) {
        final (b, f) = await _measureDir(dir);
        bytes += b;
        files += f;
      }
      for (final k in await _prefKeysOf(id, prefs)) {
        final v = prefs.get(k);
        if (v is String) bytes += v.length;
        if (v is List) {
          bytes += v.fold<int>(0, (a, e) => a + '$e'.length);
          files += v.length;
        }
      }
      final (label, desc) = _meta[id]!;
      out.add(CacheCategory(
          id: id, label: label, desc: desc, bytes: bytes, files: files));
    }
    return out;
  }

  /// 清理一项，返回释放字节数（估算）。目录删内容不删目录本身
  /// （临时目录尤其不能删）；离线同时清条目表，避免幽灵条目。
  static Future<int> clear(String id) async {
    final prefs = await SharedPreferences.getInstance();
    var freed = 0;
    for (final dir in await _dirsOf(id)) {
      try {
        if (!await dir.exists()) continue;
        await for (final e in dir.list(followLinks: false)) {
          try {
            if (e is File) freed += await e.length();
            if (e is Directory) {
              final (b, _) = await _measureDir(e);
              freed += b;
            }
            await e.delete(recursive: true);
          } catch (_) {}
        }
      } catch (_) {}
    }
    for (final k in await _prefKeysOf(id, prefs)) {
      final v = prefs.get(k);
      if (v is String) freed += v.length;
      if (v is List) freed += v.fold<int>(0, (a, e) => a + '$e'.length);
      await prefs.remove(k);
    }
    if (id == image) {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    }
    return freed;
  }
}
