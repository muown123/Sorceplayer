import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 自定义底栏：六栏（首页/点播源/资源库/搜索/我的/更多，「我的」默认隐藏）的显示、隐藏、排序，
/// 以及进入 App 时默认打开哪一栏。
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

  /// 进入 App 时默认打开的栏 id（必须是显示中的栏，见 fromJson 容错）。
  final String defaultTab;

  const BottomBarConfig(
      {required this.order, required this.hidden, this.defaultTab = 'home'});

  static const defaultOrder = ['home', 'sources', 'library', 'search', 'mine', 'more'];
  static const lockedId = 'more';
  static const minVisible = 2;

  static const labels = {
    'home': '首页',
    'sources': '点播源',
    'library': '资源库',
    'search': '搜索',
    'mine': '我的',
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

  BottomBarConfig copyWith(
          {List<String>? order, Set<String>? hidden, String? defaultTab}) =>
      BottomBarConfig(
        order: order ?? this.order,
        hidden: hidden ?? this.hidden,
        defaultTab: defaultTab ?? this.defaultTab,
      );

  Map<String, dynamic> toJson() => {
        'order': order,
        'hidden': hidden.toList(),
        'defaultTab': defaultTab,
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
    final hadMine = seen.contains('mine');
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
    // 「我的」是后加的栏：旧存档里没有它时默认隐藏，
    // 用户在自定义底栏里打开才出现，不擅自多一栏。
    if (!hadMine) hidden.add('mine');
    // 显示不足下限：按当前顺序从前往后补回（more 本来就显示）。
    var visibleCount = order.where((id) => !hidden.contains(id)).length;
    for (final id in order) {
      if (visibleCount >= minVisible) break;
      if (hidden.remove(id)) visibleCount++;
    }
    // 默认启动页：存档缺失/未知/已被隐藏时，落到第一个显示的栏，
    // 不让 App 开在一个底栏里没有入口的页面。
    var defaultTab = '${raw['defaultTab'] ?? ''}';
    if (!defaultOrder.contains(defaultTab) || hidden.contains(defaultTab)) {
      defaultTab = order.firstWhere((id) => !hidden.contains(id));
    }
    return BottomBarConfig(
        order: order, hidden: hidden, defaultTab: defaultTab);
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
