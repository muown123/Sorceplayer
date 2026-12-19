import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';

import 'screens/shell_page.dart';
import 'services/ad_block.dart';
import 'services/app_settings.dart';
import 'services/deep_link.dart';
import 'services/local_files.dart';
import 'services/plugin_guard.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 封面内存缓存上限：默认 100MB/1000 张对海报网格偏大，
  // 解码峰值易触发系统回收导致回滚重下；收紧后配合
  // CoverImage 磁盘缓存，命中率不降、内存更稳。
  PaintingBinding.instance.imageCache.maximumSizeBytes = 96 << 20;
  PaintingBinding.instance.imageCache.maximumSize = 500;
  await LocalFiles.init();
  await AppSettings.load();
  await AdBlock.load(); // 广告屏蔽开关（默认开）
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
        // iPhone 式左滑返回：全平台统一 Cupertino 转场，
        // 左边缘起滑返回上一页（跟手、可中途取消）。
        // 只认边缘起滑，不抢横滑列表/轮播的手势；
        // 播放器/阅读器页在 _SwipeBackTransitionsBuilder 里排除。
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: {
            TargetPlatform.android: _SwipeBackTransitionsBuilder(),
            TargetPlatform.iOS: _SwipeBackTransitionsBuilder(),
            TargetPlatform.macOS: _SwipeBackTransitionsBuilder(),
            TargetPlatform.windows: _SwipeBackTransitionsBuilder(),
            TargetPlatform.linux: _SwipeBackTransitionsBuilder(),
            TargetPlatform.fuchsia: _SwipeBackTransitionsBuilder(),
          },
        ),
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

/// 全局左滑返回转场。
///
/// 普通页走 Cupertino 转场：左边缘（约 20dp）起滑跟手返回，
/// 松手按速度/位置决定返回或弹回，和 iPhone 原生一致；
/// 非边缘起滑不触发，横滑列表、轮播、分类条不受影响。
///
/// 播放器/漫画阅读器/图片查看/小说阅读页整屏都是自己的手势
/// （拖进度、亮度音量、翻页、缩放），边缘返回容易误触退出，
/// 这几页只做右滑入场动画，不挂返回手势，返回走页内按钮。
/// 按 child 的类型名判断：这些页在各处都是直接 push 的，
/// child 即页面本身。
class _SwipeBackTransitionsBuilder extends PageTransitionsBuilder {
  const _SwipeBackTransitionsBuilder();

  static const _noGesturePages = {
    'PlayerPage',
    'ComicReaderPage',
    'ComicImageViewerPage',
    'NovelReaderPage',
  };

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (_noGesturePages.contains(child.runtimeType.toString())) {
      return SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        )),
        child: child,
      );
    }
    return const CupertinoPageTransitionsBuilder().buildTransitions(
      route,
      context,
      animation,
      secondaryAnimation,
      child,
    );
  }
}
