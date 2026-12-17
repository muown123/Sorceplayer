import 'package:flutter/material.dart';

import 'store.dart';

/// 全局设置状态：主题模式可监听，改完立即生效；默认倍速播放页读取。
class AppSettings {
  static final ValueNotifier<ThemeMode> themeMode =
      ValueNotifier(ThemeMode.dark);

  static ThemeMode _parse(String s) => switch (s) {
        'light' => ThemeMode.light,
        'system' => ThemeMode.system,
        _ => ThemeMode.dark,
      };

  static Future<void> load() async {
    themeMode.value = _parse(await Store.loadThemeMode());
  }

  static Future<void> setThemeMode(ThemeMode mode) async {
    themeMode.value = mode;
    await Store.saveThemeMode(mode.name);
  }
}
