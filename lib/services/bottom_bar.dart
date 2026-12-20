import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 自定义底栏：五栏（首页/点播源/资源库/搜索/更多）的显示、隐藏与排序。
///
/// 规矩：
/// - 「更多」是设置入口，锁定显示、不可隐藏，免得藏掉后进不了设置改回来。
/// - 至少保留两栏显示，防止只剩一栏没法切换。
/// - 配置存 SharedPreferences，改动即时生效（[notifier] 通知 shell 重绘），
///   重启保留；键名进备份白名单（backup.dart 设置段）。
class BottomBarConfig {
  /// 全部五栏的当前顺序（id 列表，含隐藏的）。
  final List<String> order;

  /// 被隐藏的 id 集合（不含 more，more 永远显示）。
  final Set<String> hidden;

  const BottomBarConfig({required this.order, required this.hidden});

  static const defaultOrder = ['home', 'sources', 'library', 'search', 'more'];
  static const lockedId = 'more';
  static const minVisible = 2;

  static const labels = {
    'home': '首页',
    'sources': '点播源',
    'library': '资源库',
    'search': '搜索',
    'more': '更多',
  };

  static const _fallback =
      BottomBarConfig(order: defaultOrder, hidden: <String>{});

  /// 当前实际显示的栏（按顺序、去掉隐藏）。
  List<String> get visible =>
      order.where((id) => !hidden.contains(id)).toList();

  bool isVisible(String id) => !hidden.contains(id);

  /// 能否隐藏 [id]：more 锁定；显示数已到下限时不能再藏。
  bool canHide(String id) =>
      id != lockedId && visible.length > minVisible;

  BottomBarConfig copyWith({List<String>? order, Set<String>? hidden}) =>
      BottomBarConfig(
        order: order ?? this.order,
        hidden: hidden ?? this.hidden,
      );

  Map<String, dynamic> toJson() => {
        'order': order,
        'hidden': hidden.toList(),
      };

  /// 解析存档：容错——未知 id 丢弃、缺失 id 按默认顺序补到末尾、
  /// more 强制显示、显示不足两栏时按顺序补回。
  factory BottomBarConfig.fromJson(Object? raw) {
    if (raw is! Map) return _fallback;
    final seen = <String>{};
    final order = <String>[];
    final rawOrder = raw['order'];
    if (rawOrder is List) {
      for (final e in rawOrder) {
        final id = '$e';
        if (defaultOrder.contains(id) && seen.add(id)) order.add(id);
      }
    }
    for (final id in defaultOrder) {
      if (seen.add(id)) order.add(id);
    }
    final hidden = <String>{};
    final rawHidden = raw['hidden'];
    if (rawHidden is List) {
      for (final e in rawHidden) {
        final id = '$e';
        if (defaultOrder.contains(id) && id != lockedId) hidden.add(id);
      }
    }
    // 显示不足下限：按当前顺序从前往后补回（more 本来就显示）。
    var visibleCount = order.where((id) => !hidden.contains(id)).length;
    for (final id in order) {
      if (visibleCount >= minVisible) break;
      if (hidden.remove(id)) visibleCount++;
    }
    return BottomBarConfig(order: order, hidden: hidden);
  }
}

class BottomBarSettings {
  static const _key = 'setting_bottom_bar_v1';

  /// 当前配置；shell 监听它，设置页改动后底栏即时刷新。
  static final ValueNotifier<BottomBarConfig> notifier =
      ValueNotifier(BottomBarConfig._fallback);

  static bool _loaded = false;

  static Future<BottomBarConfig> load() async {
    if (_loaded) return notifier.value;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        notifier.value = BottomBarConfig.fromJson(jsonDecode(raw));
      }
    } catch (_) {
      // 存档损坏就用默认五栏，不挡启动。
    }
    return notifier.value;
  }

  static Future<void> save(BottomBarConfig config) async {
    // 保存前再过一遍容错，保证落盘的永远是合法配置。
    final clean = BottomBarConfig.fromJson(config.toJson());
    notifier.value = clean;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(clean.toJson()));
  }

  static Future<void> reset() => save(BottomBarConfig._fallback);
}
