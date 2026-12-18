import 'package:flutter/material.dart';

import 'screens/shell_page.dart';
import 'services/app_settings.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 封面内存缓存上限：默认 100MB/1000 张对海报网格偏大，
  // 解码峰值易触发系统回收导致回滚重下；收紧后配合
  // CoverImage 磁盘缓存，命中率不降、内存更稳。
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 << 20;
  PaintingBinding.instance.imageCache.maximumSize = 400;
  await AppSettings.load();
  runApp(const SorceApp());
}

class SorceApp extends StatelessWidget {
  const SorceApp({super.key});

  ThemeData _theme(Brightness brightness) => ThemeData(
        brightness: brightness,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: brightness,
        ),
        useMaterial3: true,
        // 仿映匣黑底：深色模式纯黑背景、透明顶栏。
        scaffoldBackgroundColor:
            brightness == Brightness.dark ? Colors.black : null,
        // 顶栏半透明玻璃感（blur 只用在底栏小面积，顶栏不上）。
        appBarTheme: AppBarTheme(
          backgroundColor: brightness == Brightness.dark
              ? Colors.black.withValues(alpha: 0.72)
              : Colors.white.withValues(alpha: 0.78),
          foregroundColor:
              brightness == Brightness.dark ? Colors.white : null,
          elevation: 0,
          scrolledUnderElevation: 0,
          centerTitle: true,
        ),
      );

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: AppSettings.themeMode,
      builder: (ctx, mode, _) => MaterialApp(
        title: 'Sorce',
        debugShowCheckedModeBanner: false,
        theme: _theme(Brightness.light),
        darkTheme: _theme(Brightness.dark),
        themeMode: mode,
        home: const ShellPage(),
      ),
    );
  }
}
