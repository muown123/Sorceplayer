import 'dart:ui';

import 'package:flutter/material.dart';

/// 毛玻璃按钮组件：BackdropFilter 小面积 blur + 半透明渐变底 +
/// 细亮边 + 柔影，替代实心硬按钮。深浅色各一套配色；
/// [overlay] 为 true 时按压在视频画面上的样式（白图标、深色玻璃），
/// 不随主题变。blur 只用在单个小按钮上，列表里成排的胶囊
/// 请走主题 ChipTheme 的半透明样式，不要逐个 blur。

class _GlassColors {
  final List<Color> gradient;
  final Color border;
  final Color foreground;
  final Color shadow;
  const _GlassColors(
      this.gradient, this.border, this.foreground, this.shadow);
}

_GlassColors _glassColors(BuildContext context,
    {required bool overlay, bool selected = false}) {
  final cs = Theme.of(context).colorScheme;
  if (overlay) {
    return _GlassColors(
      [
        Colors.white.withValues(alpha: 0.34),
        Colors.white.withValues(alpha: 0.16),
      ],
      Colors.white.withValues(alpha: 0.40),
      Colors.white,
      Colors.black.withValues(alpha: 0.28),
    );
  }
  if (cs.brightness == Brightness.dark) {
    return _GlassColors(
      selected
          ? [
              cs.primary.withValues(alpha: 0.42),
              cs.primary.withValues(alpha: 0.26),
            ]
          : [
              Colors.white.withValues(alpha: 0.20),
              Colors.white.withValues(alpha: 0.10),
            ],
      Colors.white.withValues(alpha: selected ? 0.50 : 0.34),
      Colors.white,
      Colors.black.withValues(alpha: 0.35),
    );
  }
  return _GlassColors(
    selected
        ? [
            cs.primaryContainer.withValues(alpha: 0.85),
            cs.primaryContainer.withValues(alpha: 0.60),
          ]
        : [
            Colors.white.withValues(alpha: 0.78),
            Colors.white.withValues(alpha: 0.52),
          ],
    Colors.white.withValues(alpha: 0.95),
    selected ? cs.onPrimaryContainer : cs.onSurface,
    cs.primary.withValues(alpha: 0.16),
  );
}

Widget _glassSurface(
  BuildContext context, {
  required Widget child,
  required BorderRadius radius,
  bool overlay = false,
  bool selected = false,
  VoidCallback? onTap,
}) {
  final colors = _glassColors(context, overlay: overlay, selected: selected);
  return DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: radius,
      boxShadow: [
        BoxShadow(
          color: colors.shadow,
          blurRadius: 18,
          spreadRadius: -2,
          offset: const Offset(0, 6),
        ),
      ],
    ),
    child: ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Material(
          color: Colors.transparent,
          child: Ink(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: colors.gradient,
              ),
              borderRadius: radius,
              border: Border.all(color: colors.border, width: 0.8),
            ),
            child: InkWell(
              borderRadius: radius,
              onTap: onTap,
              splashColor: Colors.white.withValues(alpha: 0.18),
              highlightColor: Colors.white.withValues(alpha: 0.08),
              child: IconTheme(
                data: IconThemeData(color: colors.foreground),
                child: DefaultTextStyle(
                  style: TextStyle(color: colors.foreground),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// 毛玻璃圆形按钮（播放/暂停/上一首/下一首等）。
class GlassCircleButton extends StatelessWidget {
  final IconData icon;
  final double size;
  final double iconSize;
  final VoidCallback? onPressed;
  final String? tooltip;

  /// 压在视频画面上时为 true（白图标深色玻璃，不随主题）。
  final bool overlay;

  const GlassCircleButton({
    super.key,
    required this.icon,
    this.size = 56,
    this.iconSize = 28,
    required this.onPressed,
    this.tooltip,
    this.overlay = false,
  });

  @override
  Widget build(BuildContext context) {
    final colors = _glassColors(context, overlay: overlay);
    final button = Opacity(
      opacity: onPressed == null ? 0.4 : 1,
      child: _glassSurface(
        context,
        radius: BorderRadius.circular(size / 2),
        overlay: overlay,
        onTap: onPressed,
        child: SizedBox(
          width: size,
          height: size,
          child: Icon(icon, size: iconSize, color: colors.foreground),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip!, child: button);
  }
}

/// 毛玻璃胶囊按钮（音质档位、歌词/封面切换等少量并排的按钮）。
class GlassPillButton extends StatelessWidget {
  final String label;
  final IconData? icon;
  final bool selected;
  final VoidCallback? onPressed;

  const GlassPillButton({
    super.key,
    required this.label,
    this.icon,
    this.selected = false,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colors = _glassColors(context, overlay: false, selected: selected);
    return Opacity(
      opacity: onPressed == null ? 0.4 : 1,
      child: _glassSurface(
        context,
        radius: BorderRadius.circular(999),
        selected: selected,
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                Icon(Icons.check, size: 16, color: colors.foreground),
                const SizedBox(width: 4),
              ] else if (icon != null) ...[
                Icon(icon, size: 16, color: colors.foreground),
                const SizedBox(width: 4),
              ],
              Text(label,
                  style: TextStyle(
                      fontSize: 14,
                      color: colors.foreground,
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.normal)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 毛玻璃小胶囊浮层（续播提示等），整块可点。
class GlassCapsule extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;

  /// 压在视频画面上时为 true。
  final bool overlay;

  const GlassCapsule({
    super.key,
    required this.child,
    this.onTap,
    this.overlay = true,
  });

  @override
  Widget build(BuildContext context) {
    return _glassSurface(
      context,
      radius: BorderRadius.circular(999),
      overlay: overlay,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        child: child,
      ),
    );
  }
}

/// 固定毛玻璃顶栏：压在沉浸头图/滚动内容之上，滚动时不随内容滚走。
/// 调用方用 Positioned(top:0,left:0,right:0) 固定；内部按
/// MediaQuery 顶部安全区留白（已被外层 SafeArea 消费时为 0，
/// 只留 4 的紧凑间距，让按钮尽量居上）。
class StickyGlassTopBar extends StatelessWidget {
  final Widget child;

  /// 是否再加状态栏安全区。tab 页外层已让出状态栏高度，
  /// 再加会把顶栏推到头图中段（截图问题），故 tab 页传 false，
  /// 只留 4 的小间距紧贴状态栏下方；push 的详情页传 true。
  final bool includeTopInset;
  const StickyGlassTopBar(
      {super.key, required this.child, this.includeTopInset = true});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final topInset =
        includeTopInset ? MediaQuery.paddingOf(context).top : 0.0;
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: Container(
          padding: EdgeInsets.fromLTRB(16, topInset + 4, 16, 8),
          decoration: BoxDecoration(
            color: cs.surface.withValues(
                alpha: cs.brightness == Brightness.dark ? 0.38 : 0.40),
            border: Border(
              bottom: BorderSide(
                  color: cs.brightness == Brightness.dark
                      ? Colors.white.withValues(alpha: 0.14)
                      : Colors.white.withValues(alpha: 0.7),
                  width: 0.6),
            ),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// 通用毛玻璃容器（搜索框、底栏、顶部胶囊等大面积单块）：
/// 真模糊 + 半透明渐变 + 发丝高光边 + 柔影。成排小胶囊
/// 不要逐个用（性能），走主题 ChipTheme 半透明样式。
class GlassSurface extends StatelessWidget {
  final Widget child;
  final BorderRadius radius;
  final VoidCallback? onTap;
  final bool overlay;
  final bool selected;
  const GlassSurface({
    super.key,
    required this.child,
    this.radius = const BorderRadius.all(Radius.circular(999)),
    this.onTap,
    this.overlay = false,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) => _glassSurface(
        context,
        radius: radius,
        overlay: overlay,
        selected: selected,
        onTap: onTap,
        child: child,
      );
}

/// 搜索框内清除 ×：参考图式实心圆（浅色黑圆白 ×、
/// 深色白圆黑 ×），小而明确，不占大面积。
class GlassClearButton extends StatelessWidget {
  final VoidCallback onPressed;
  final double size;
  const GlassClearButton(
      {super.key, required this.onPressed, this.size = 24});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return IconButton(
      tooltip: '清空',
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
      onPressed: onPressed,
      icon: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: dark ? Colors.white : const Color(0xFF111114),
        ),
        child: Icon(Icons.close,
            size: size * 0.62,
            color: dark ? const Color(0xFF111114) : Colors.white),
      ),
    );
  }
}

/// 成排胶囊（历史词/分类）用的半透明底色+发丝边，
/// 不上 blur 保性能，视觉与真玻璃同族。
BoxDecoration glassChipDecoration(BuildContext context,
    {bool selected = false}) {
  final cs = Theme.of(context).colorScheme;
  final dark = cs.brightness == Brightness.dark;
  return BoxDecoration(
    color: selected
        ? cs.primaryContainer.withValues(alpha: dark ? 0.55 : 0.85)
        : dark
            ? Colors.white.withValues(alpha: 0.12)
            : const Color(0xFFE9E9EE).withValues(alpha: 0.92),
    borderRadius: BorderRadius.circular(999),
    border: Border.all(
      color: dark
          ? Colors.white.withValues(alpha: 0.16)
          : Colors.white.withValues(alpha: 0.9),
      width: 0.7,
    ),
  );
}
