import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// 本地存储：订阅列表、直播源列表。
class Store {
  static const _subsKey = 'subscriptions';
  static const _livesKey = 'live_sources';
  static const _historyKey = 'watch_history';
  static const _historyCap = 100;

  static Future<List<Subscription>> loadSubscriptions() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_subsKey) ?? [];
    return raw
        .map((s) => Subscription.fromJson(jsonDecode(s) as Map<String, dynamic>))
        .toList();
  }

  static Future<void> saveSubscriptions(List<Subscription> subs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _subsKey, subs.map((s) => jsonEncode(s.toJson())).toList());
  }

  /// 直播源：[(名称, 链接)]，链接可为 M3U 或 TXT。
  static Future<List<Subscription>> loadLiveSources() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_livesKey) ?? [];
    return raw
        .map((s) => Subscription.fromJson(jsonDecode(s) as Map<String, dynamic>))
        .toList();
  }

  static Future<void> saveLiveSources(List<Subscription> lives) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _livesKey, lives.map((s) => jsonEncode(s.toJson())).toList());
  }

  /// 观看历史：最新在前，最多保留 100 条。
  static Future<List<WatchHistory>> loadHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_historyKey) ?? [];
    final list = <WatchHistory>[];
    for (final item in raw) {
      try {
        list.add(WatchHistory.fromJson(
            jsonDecode(item) as Map<String, dynamic>));
      } catch (_) {
        // 坏数据直接跳过，不让一条坏记录拖垮整个历史。
      }
    }
    list.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return list;
  }

  static Future<void> _saveHistory(List<WatchHistory> list) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _historyKey, list.map((h) => jsonEncode(h.toJson())).toList());
  }

  /// 写入/更新一条历史（同 url 覆盖旧的），并置顶。
  static Future<void> upsertHistory(WatchHistory entry) async {
    final list = await loadHistory();
    list.removeWhere((h) => h.url == entry.url);
    list.insert(0, entry);
    await _saveHistory(list.take(_historyCap).toList());
  }

  static Future<WatchHistory?> historyFor(String url) async {
    for (final h in await loadHistory()) {
      if (h.url == url) return h;
    }
    return null;
  }

  static Future<void> removeHistory(String url) async {
    final list = await loadHistory();
    list.removeWhere((h) => h.url == url);
    await _saveHistory(list);
  }

  static Future<void> clearHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_historyKey);
  }
}
