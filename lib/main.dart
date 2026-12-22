import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart' show MediaKit;

import 'screens/shell_page.dart';
import 'services/ad_block.dart';
import 'services/app_settings.dart';
import 'services/deep_link.dart';
import 'services/local_files.dart';
import 'services/plugin_guard.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized(); // MPV 内核（libmpv）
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
    final dark = brightness == Brightness.dark;
    // 参考 Rex 的原生 iOS 观感：中性灰阶打底（不再让 teal 种子
    // 把所有表面染绿发脏），强调色只出现在选中/开关/链接上；
    // 深色纯黑底 + #1C1C1E 分组卡，浅色 #F2F2F7 底 + 白卡。
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF0E7C86),
      brightness: brightness,
    ).copyWith(
      primary: dark ? const Color(0xFF5EEAD4) : const Color(0xFF0E7C86),
      onPrimary: dark ? const Color(0xFF04211D) : Colors.white,
      primaryContainer:
          dark ? const Color(0xFF134E4A) : const Color(0xFFCCFBF1),
      onPrimaryContainer:
          dark ? const Color(0xFF99F6E4) : const Color(0xFF042F2E),
      surface: dark ? Colors.black : Colors.white,
      onSurface: dark ? Colors.white : const Color(0xFF111114),
      onSurfaceVariant:
          dark ? const Color(0xFF98989F) : const Color(0xFF6E6E73),
      surfaceContainerLowest: dark ? Colors.black : Colors.white,
      surfaceContainerLow:
          dark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7),
      surfaceContainer:
          dark ? const Color(0xFF242426) : const Color(0xFFE9E9EE),
      surfaceContainerHigh:
          dark ? const Color(0xFF2C2C2E) : const Color(0xFFDEDEE4),
      surfaceContainerHighest:
          dark ? const Color(0xFF3A3A3C) : const Color(0xFFD1D1D8),
      outline: dark ? const Color(0xFF636366) : const Color(0xFFB9B9C0),
      outlineVariant:
          dark ? const Color(0xFF48484A) : const Color(0xFFE3E3E8),
    );
    // 按钮统一毛玻璃感：半透明底 + 细亮边 + 无硬阴影。
    // 成排出现的胶囊/按钮只用半透明（不逐个 blur，保性能），
    // 真 blur 只在播放圆钮等小面积组件（widgets/glass.dart）。
    final glassSide = BorderSide(
      color: dark
          ? Colors.white.withValues(alpha: 0.38)
          : Colors.white.withValues(alpha: 0.85),
      width: 1.0,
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
          // 历史词胶囊参考图：浅色淡灰实心感、深色半透明白，
          // 发丝高光边；成排出现不上 blur。
          backgroundColor: dark
              ? Colors.white.withValues(alpha: 0.12)
              : const Color(0xFFE9E9EE).withValues(alpha: 0.92),
          selectedColor: scheme.primaryContainer.withValues(alpha: 0.85),
          checkmarkColor: scheme.onPrimaryContainer,
          side: BorderSide(
            color: dark
                ? Colors.white.withValues(alpha: 0.16)
                : Colors.white.withValues(alpha: 0.9),
            width: 0.7,
          ),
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
              color: scheme.outline.withValues(alpha: dark ? 0.9 : 0.45),
              width: 1.0,
            )),
            elevation: WidgetStateProperty.all(0),
            shape: WidgetStateProperty.all(
                RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999))),
          ),
        ),
        // Rex 式底色：深色纯黑、浅色系统灰，分组卡浮在上面。
        scaffoldBackgroundColor:
            dark ? Colors.black : const Color(0xFFF2F2F7),
        // 原生感：去掉 Material 水波纹，按压只靠高亮/缩放反馈。
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
        dividerTheme: DividerThemeData(
          color: scheme.outlineVariant,
          thickness: 0.8,
          space: 1,
        ),
        iconTheme: IconThemeData(color: scheme.onSurface, size: 22),
        // 字阶：大标题收紧字距、正文行高放宽，层级靠字重不靠颜色。
        textTheme: TextTheme(
          displaySmall: TextStyle(
              fontSize: 32,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.6,
              color: scheme.onSurface),
          headlineSmall: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.4,
              color: scheme.onSurface),
          titleLarge: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.4,
              color: scheme.onSurface),
          titleMedium: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.2,
              color: scheme.onSurface),
          titleSmall: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface),
          bodyLarge: TextStyle(
              fontSize: 16, height: 1.35, color: scheme.onSurface),
          bodyMedium: TextStyle(
              fontSize: 15, height: 1.35, color: scheme.onSurface),
          bodySmall: TextStyle(
              fontSize: 13, height: 1.3, color: scheme.onSurfaceVariant),
          labelLarge: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface),
          labelMedium: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant),
          labelSmall: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.4,
              color: scheme.onSurfaceVariant),
        ),
        // 分组卡：大圆角 + 发丝边、无投影（Rex 设置/列表同款）。
        cardTheme: CardThemeData(
          color: dark
              ? const Color(0xFF1C1C1E)
              : Colors.white,
          elevation: 0,
          shadowColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: scheme.outlineVariant, width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
        ),
        listTileTheme: ListTileThemeData(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          minVerticalPadding: 10,
          horizontalTitleGap: 12,
          titleTextStyle: TextStyle(
              fontSize: 16, color: scheme.onSurface),
          subtitleTextStyle: TextStyle(
              fontSize: 13, height: 1.3, color: scheme.onSurfaceVariant),
          iconColor: scheme.onSurfaceVariant,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14)),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          // 半透明玻璃底（真模糊只给搜索页大搜索框单块，
          // 普通表单框靠半透明+发丝边同族质感）。
          fillColor: dark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.white.withValues(alpha: 0.72),
          hintStyle: TextStyle(color: scheme.onSurfaceVariant),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(18),
            borderSide: BorderSide.none,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(18),
            borderSide: BorderSide(
              color: dark
                  ? Colors.white.withValues(alpha: 0.16)
                  : Colors.white.withValues(alpha: 0.95),
              width: 0.8,
            ),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(18),
            borderSide: BorderSide(color: scheme.primary, width: 1.4),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: scheme.surfaceContainerLow,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
              side: BorderSide(color: scheme.outlineVariant, width: 0.8)),
          titleTextStyle: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface),
          contentTextStyle: TextStyle(
              fontSize: 15, height: 1.4, color: scheme.onSurfaceVariant),
        ),
        bottomSheetTheme: BottomSheetThemeData(
          backgroundColor: scheme.surfaceContainerLow,
          surfaceTintColor: Colors.transparent,
          showDragHandle: true,
          dragHandleColor: scheme.outline,
          shape: RoundedRectangleBorder(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            side: BorderSide(color: scheme.outlineVariant, width: 0.8),
          ),
        ),
        popupMenuTheme: PopupMenuThemeData(
          color: scheme.surfaceContainer,
          surfaceTintColor: Colors.transparent,
          elevation: 8,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: scheme.outlineVariant, width: 0.8)),
          textStyle: TextStyle(fontSize: 15, color: scheme.onSurface),
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: dark
              ? const Color(0xFF2C2C2E)
              : const Color(0xFF1C1C1E),
          contentTextStyle:
              const TextStyle(fontSize: 14, color: Colors.white),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: scheme.outlineVariant, width: 0.8)),
          elevation: 6,
        ),
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.all(Colors.white),
          trackColor: WidgetStateProperty.resolveWith((states) =>
              states.contains(WidgetState.selected)
                  ? const Color(0xFF34C759)
                  : scheme.surfaceContainerHighest),
          trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
        ),
        sliderTheme: SliderThemeData(
          activeTrackColor: scheme.primary,
          inactiveTrackColor: scheme.surfaceContainerHighest,
          thumbColor: Colors.white,
          overlayColor: scheme.primary.withValues(alpha: 0.12),
          trackHeight: 4,
        ),
        progressIndicatorTheme: ProgressIndicatorThemeData(
          color: scheme.primary,
          linearTrackColor: scheme.surfaceContainerHighest,
          circularTrackColor: scheme.surfaceContainerHighest,
        ),
        segmentedButtonTheme: SegmentedButtonThemeData(
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.selected)
                    ? scheme.primaryContainer
                    : scheme.surfaceContainer),
            foregroundColor: WidgetStateProperty.all(scheme.onSurface),
            side: WidgetStateProperty.all(
                BorderSide(color: scheme.outlineVariant, width: 0.9)),
            shape: WidgetStateProperty.all(RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12))),
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: ButtonStyle(
            foregroundColor: WidgetStateProperty.all(scheme.primary),
            textStyle: WidgetStateProperty.all(
                const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            shape: WidgetStateProperty.all(RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12))),
          ),
        ),
        expansionTileTheme: ExpansionTileThemeData(
          iconColor: scheme.onSurfaceVariant,
          collapsedIconColor: scheme.onSurfaceVariant,
          textColor: scheme.onSurface,
          collapsedTextColor: scheme.onSurface,
          shape: const Border(),
          collapsedShape: const Border(),
        ),
        // 顶栏半透明玻璃感（blur 只用在底栏小面积，顶栏不上）。
        appBarTheme: AppBarTheme(
          backgroundColor: brightness == Brightness.dark
              ? Colors.black.withValues(alpha: 0.72)
              : Colors.white.withValues(alpha: 0.78),
          foregroundColor:
              brightness == Brightness.dark ? Colors.white : null,
          elevation: 0,
          scrolledUnderElevation: 0,
          // Rex/iOS 式左对齐标题，不再居中。
          centerTitle: false,
          toolbarHeight: 48,
          titleSpacing: 16,
          titleTextStyle: TextStyle(
            fontSize: 17,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
            color: scheme.onSurface,
          ),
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
        // 外壳感知页面返回，恢复底栏显示
        navigatorObservers: [shellRouteObserver],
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
                // 全局点空白收键盘：粘贴 Cookie 等输入页点空白处
                // 键盘不回收。translucent 让子级手势（按钮/播放器
                // 点按/列表滚动）优先胜出，只有没被子级消费的
                // 点按才落到这里收键盘，不影响页内交互。
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () =>
                      FocusManager.instance.primaryFocus?.unfocus(),
                  child: child ?? const SizedBox.shrink(),
                ),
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
