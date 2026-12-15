import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// 本地存储：订阅列表、直播源列表。
class Store {
  static const _subsKey = 'subscriptions';
  static const _livesKey = 'live_sources';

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
}
