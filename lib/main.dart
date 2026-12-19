import 'package:flutter/material.dart';

import 'screens/shell_page.dart';
import 'services/app_settings.dart';
import 'services/deep_link.dart';
import 'services/plugin_guard.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 封面内存缓存上限：默认 100MB/1000 张对海报网格偏大，
  // 解码峰值易触发系统回收导致回滚重下；收紧后配合
  // CoverImage 磁盘缓存，命中率不降、内存更稳。
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 << 20;
  PaintingBinding.instance.imageCache.maximumSize = 400;
  await AppSettings.load();
  runApp(const SorceApp());
  // sorce:// 专用链接：冷启动链接等首帧 Navigator 就绪再处理
  WidgetsBinding.instance.addPostFrameCallback((_) => DeepLink.init());
}

class SorceApp extends StatelessWidget {
  const SorceApp({super.key});

  ThemeData _theme(Brightness brightness) {
    final scheme = ColorScheme.fromSeed(
      seedColor: Colors.teal,
      brightness: brightness,
    );
    final dark = brightness == Brightness.dark;
    // 按钮统一毛玻璃感：半透明底 + 细亮边 + 无硬阴影。
    // 成排出现的胶囊/按钮只用半透明（不逐个 blur，保性能），
    // 真 blur 只在播放圆钮等小面积组件（widgets/glass.dart）。
    final glassSide = BorderSide(
      color: dark
          ? Colors.white.withValues(alpha: 0.20)
          : Colors.white.withValues(alpha: 0.85),
      width: 0.8,
    );
    final pillShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(999),
      side: glassSide,
    );
    return ThemeData(
        brightness: brightness,
        colorScheme: scheme,
        useMaterial3: true,
        chipTheme: ChipThemeData(
          backgroundColor: dark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.white.withValues(alpha: 0.55),
          selectedColor: scheme.primaryContainer.withValues(alpha: 0.80),
          checkmarkColor: scheme.onPrimaryContainer,
          side: glassSide,
          shape: const StadiumBorder(),
          elevation: 0,
          pressElevation: 0,
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.disabled)) {
                return scheme.onSurface.withValues(alpha: 0.10);
              }
              return scheme.primary.withValues(alpha: 0.82);
            }),
            foregroundColor: WidgetStateProperty.all(scheme.onPrimary),
            elevation: WidgetStateProperty.all(0),
            shadowColor: WidgetStateProperty.all(Colors.transparent),
            shape: WidgetStateProperty.all(pillShape),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.all(
              dark
                  ? Colors.white.withValues(alpha: 0.08)
                  : Colors.white.withValues(alpha: 0.50),
            ),
            side: WidgetStateProperty.all(BorderSide(
              color: scheme.outline.withValues(alpha: 0.45),
              width: 0.8,
            )),
            elevation: WidgetStateProperty.all(0),
            shape: WidgetStateProperty.all(
                RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999))),
          ),
        ),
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
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: AppSettings.themeMode,
      builder: (ctx, mode, _) => MaterialApp(
        // 服务层弹窗（新域名允许/真人验证）靠它拿 Navigator
        navigatorKey: PluginGuard.navigatorKey,
        title: 'Sorce',
        debugShowCheckedModeBanner: false,
        theme: _theme(Brightness.light),
        darkTheme: _theme(Brightness.dark),
        themeMode: mode,
        // iPad/大字体：字号缩放钳制，避免网格标题溢出
        builder: (ctx, child) {
          final mq = MediaQuery.of(ctx);
          return MediaQuery(
            data: mq.copyWith(
              textScaler: mq.textScaler.clamp(
                  minScaleFactor: 0.9, maxScaleFactor: 1.3),
            ),
            // 隐藏保活真人验证 WebView（静默通道）：验证一次后
            // 同根域名后续请求走它同源 fetch，不再反复弹窗。
            child: Stack(
              children: [
                child ?? const SizedBox.shrink(),
                PluginGuard.hiddenWebViews(),
              ],
            ),
          );
        },
        home: const ShellPage(),
      ),
    );
  }
}
