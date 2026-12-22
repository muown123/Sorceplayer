import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 液态胶囊组：选中指示胶囊像 iOS 液态玻璃那样滑到目标——
/// 移动方向的前缘先到、后缘随后，中间拉伸形变，到位轻微回弹；
/// 按下时胶囊微缩。底栏、分类胶囊、搜索范围、设置分段等
/// 所有「一排胶囊选一个」共用这一套动效。
///
/// [itemBuilder] 拿到 highlight（0..1，指示胶囊覆盖该项的比例），
/// 文字/图标颜色按它插值，滑动过程中颜色跟着胶囊走。
/// [itemBackgroundBuilder] 是指示胶囊下层的底（成排胶囊各自的
/// 未选中底色）；不需要时不传。指示胶囊颜色 [indicatorColor]
/// 不传时用主题 primaryContainer。
class LiquidCapsuleGroup extends StatefulWidget {
  final int itemCount;
  final int selectedIndex;
  final ValueChanged<int> onTap;
  final Widget Function(BuildContext context, int index, double highlight)
      itemBuilder;
  final Widget Function(BuildContext context, int index)?
      itemBackgroundBuilder;
  final ValueChanged<int>? onLongPress;

  /// 等宽分段（底栏/设置分段）：每项 Expanded 平分。
  final bool equalWidth;

  /// 横向可滚（分类胶囊）：选中项自动滚进可视区。
  final bool scrollable;

  final Color? indicatorColor;
  final Color? indicatorBorderColor;
  final double radius;
  final double spacing;
  final EdgeInsetsGeometry padding;

  /// 轨道底（分段选择的外框底色），不传则无轨道。
  final BoxDecoration? trackDecoration;

  const LiquidCapsuleGroup({
    super.key,
    required this.itemCount,
    required this.selectedIndex,
    required this.onTap,
    required this.itemBuilder,
    this.itemBackgroundBuilder,
    this.onLongPress,
    this.equalWidth = false,
    this.scrollable = false,
    this.indicatorColor,
    this.indicatorBorderColor,
    this.radius = 999,
    this.spacing = 0,
    this.padding = EdgeInsets.zero,
    this.trackDecoration,
  });

  @override
  State<LiquidCapsuleGroup> createState() => _LiquidCapsuleGroupState();
}

class _LiquidCapsuleGroupState extends State<LiquidCapsuleGroup>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
  );
  final _stackKey = GlobalKey();
  List<GlobalKey> _itemKeys = [];
  List<Rect?> _rects = [];
  Rect? _from;
  Rect? _to;
  int? _pressed;
  final _scrollCtrl = ScrollController();

  @override
  void initState() {
    super.initState();
    _syncKeys();
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure(snap: true));
  }

  @override
  void didUpdateWidget(LiquidCapsuleGroup old) {
    super.didUpdateWidget(old);
    if (old.itemCount != widget.itemCount) {
      _syncKeys();
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _measure(snap: true));
    } else if (old.selectedIndex != widget.selectedIndex) {
      // 先量一遍（字重变化可能改宽度），再从当前插值位置滑过去。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _measure();
        _slideTo(widget.selectedIndex);
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _syncKeys() {
    _itemKeys = List.generate(widget.itemCount, (_) => GlobalKey());
    _rects = List.filled(widget.itemCount, null);
  }

  void _measure({bool snap = false}) {
    if (!mounted) return;
    final stackBox =
        _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (stackBox == null || !stackBox.hasSize) return;
    final origin = stackBox.localToGlobal(Offset.zero);
    var changed = false;
    for (var i = 0; i < _itemKeys.length; i++) {
      final box =
          _itemKeys[i].currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final rect = box.localToGlobal(Offset.zero) - origin & box.size;
      if (_rects[i] != rect) {
        _rects[i] = rect;
        changed = true;
      }
    }
    if (snap || !_ctrl.isAnimating) {
      final sel = widget.selectedIndex;
      if (sel >= 0 && sel < _rects.length && _rects[sel] != null) {
        _from = _rects[sel];
        _to = _rects[sel];
        _ctrl.value = 1;
      }
    }
    if (changed && mounted) setState(() {});
  }

  void _slideTo(int index) {
    if (!mounted || index < 0 || index >= _rects.length) return;
    final target = _rects[index];
    if (target == null) return;
    _from = _currentRect() ?? target;
    _to = target;
    _ctrl.forward(from: 0);
    if (widget.scrollable && _scrollCtrl.hasClients) {
      final view = _scrollCtrl.position.viewportDimension;
      final offset = _scrollCtrl.offset;
      final pad = widget.padding.resolve(TextDirection.ltr);
      final left = target.left - pad.left;
      final right = target.right - pad.left;
      double? dest;
      if (left < offset + 12) {
        dest = math.max(0, left - 12);
      } else if (right > offset + view - 12) {
        dest = right - view + 12;
      }
      if (dest != null) {
        _scrollCtrl.animateTo(dest,
            duration: const Duration(milliseconds: 380),
            curve: Curves.easeOutCubic);
      }
    }
  }

  /// 当前插值矩形：前缘先到、后缘随后，中间拉伸；
  /// 高度中途轻微压扁（液态感），到位恢复。
  Rect? _currentRect() {
    final from = _from;
    final to = _to;
    if (from == null || to == null) return null;
    final t = _ctrl.value;
    if (t >= 1) return to;
    final movingRight = to.center.dx >= from.center.dx;
    double edge(double a, double b, bool leading) {
      final interval = leading
          ? const Interval(0, 0.62, curve: Curves.easeOutCubic)
          : const Interval(0.22, 1, curve: Curves.easeOutBack);
      return a + (b - a) * interval.transform(t);
    }

    final left = edge(from.left, to.left, !movingRight);
    final right = edge(from.right, to.right, movingRight);
    final top = from.top + (to.top - from.top) * Curves.easeOutCubic.transform(t);
    final height =
        from.height + (to.height - from.height) * Curves.easeOutCubic.transform(t);
    final squash = 1 - 0.07 * math.sin(math.pi * t);
    final h = height * squash;
    return Rect.fromLTRB(left, top + (height - h) / 2, right,
        top + (height - h) / 2 + h);
  }

  double _highlight(int i, Rect? indicator) {
    if (indicator == null) return i == widget.selectedIndex ? 1 : 0;
    final rect = i < _rects.length ? _rects[i] : null;
    if (rect == null || rect.width <= 0) {
      return i == widget.selectedIndex ? 1 : 0;
    }
    final overlap =
        math.min(rect.right, indicator.right) - math.max(rect.left, indicator.left);
    return (overlap / rect.width).clamp(0, 1).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final indicatorColor = widget.indicatorColor ??
        cs.primaryContainer
            .withValues(alpha: cs.brightness == Brightness.dark ? 0.55 : 0.9);
    Widget item(int i, double highlight) {
      final content = widget.itemBuilder(context, i, highlight);
      return GestureDetector(
        key: _itemKeys[i],
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onTap(i),
        onLongPress: widget.onLongPress == null
            ? null
            : () => widget.onLongPress!(i),
        onTapDown: (_) => setState(() => _pressed = i),
        onTapUp: (_) => setState(() => _pressed = null),
        onTapCancel: () => setState(() => _pressed = null),
        child: AnimatedScale(
          scale: _pressed == i ? 0.94 : 1,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
          child: content,
        ),
      );
    }

    final group = AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        final indicator = _currentRect();
        return Stack(
          key: _stackKey,
          clipBehavior: Clip.none,
          children: [
            // 下层：各胶囊未选中底色（成排胶囊用），按实测位置铺，
            // builder 只需返回填满的装饰（如 DecoratedBox）。
            if (widget.itemBackgroundBuilder != null)
              for (var i = 0; i < widget.itemCount; i++)
                if (i < _rects.length && _rects[i] != null)
                  Positioned.fromRect(
                    rect: _rects[i]!,
                    child: widget.itemBackgroundBuilder!(context, i),
                  ),
            // 指示胶囊：滑到选中项，拉伸形变。
            if (indicator != null)
              Positioned.fromRect(
                rect: indicator,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: indicatorColor,
                    borderRadius: BorderRadius.circular(widget.radius),
                    border: widget.indicatorBorderColor == null
                        ? null
                        : Border.all(
                            color: widget.indicatorBorderColor!, width: 0.8),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                ),
              ),
            // 上层：内容（文字/图标），颜色按覆盖度插值。
            Row(
              mainAxisSize:
                  widget.equalWidth ? MainAxisSize.max : MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.itemCount; i++) ...[
                  if (i > 0) SizedBox(width: widget.spacing),
                  if (widget.equalWidth)
                    Expanded(child: item(i, _highlight(i, indicator)))
                  else
                    item(i, _highlight(i, indicator)),
                ],
              ],
            ),
          ],
        );
      },
    );

    Widget result = Padding(padding: widget.padding, child: group);
    if (widget.trackDecoration != null) {
      result = DecoratedBox(decoration: widget.trackDecoration!, child: result);
    }
    if (widget.scrollable) {
      result = SingleChildScrollView(
        controller: _scrollCtrl,
        scrollDirection: Axis.horizontal,
        child: result,
      );
    }
    return result;
  }
}

/// 分段选择（设置主题/搜索范围等）：等宽 + 轨道底，
/// 指示胶囊液态滑动，替代 SegmentedButton。
class LiquidSegmented<T> extends StatelessWidget {
  final List<T> values;
  final List<String> labels;
  final List<IconData?>? icons;
  final T selected;
  final ValueChanged<T> onChanged;
  const LiquidSegmented({
    super.key,
    required this.values,
    required this.labels,
    this.icons,
    required this.selected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    return LiquidCapsuleGroup(
      itemCount: values.length,
      selectedIndex: values.indexOf(selected),
      equalWidth: true,
      padding: const EdgeInsets.all(4),
      trackDecoration: BoxDecoration(
        color: dark
            ? Colors.white.withValues(alpha: 0.10)
            : const Color(0xFFE9E9EE).withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: dark
              ? Colors.white.withValues(alpha: 0.16)
              : Colors.white.withValues(alpha: 0.9),
          width: 0.7,
        ),
      ),
      onTap: (i) => onChanged(values[i]),
      itemBuilder: (ctx, i, highlight) {
        final color =
            Color.lerp(cs.onSurface, cs.onPrimaryContainer, highlight);
        final icon = icons != null && i < icons!.length ? icons![i] : null;
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 9),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: color),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(labels[i],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: highlight > 0.5
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: color)),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 横滑分类胶囊行（最新/分类、集数范围、筛选等）：
/// 未选中玻璃底 + 指示胶囊液态滑动。
class LiquidChipRow extends StatelessWidget {
  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onTap;
  final ValueChanged<int>? onLongPress;
  final EdgeInsetsGeometry padding;
  final double spacing;

  /// 已在横滑容器/Row 里时关掉自带滚动，避免无界宽度。
  final bool scrollable;
  const LiquidChipRow({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onTap,
    this.onLongPress,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    this.spacing = 8,
    this.scrollable = true,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    return LiquidCapsuleGroup(
      itemCount: labels.length,
      selectedIndex: selectedIndex,
      scrollable: scrollable,
      spacing: spacing,
      padding: padding,
      onTap: onTap,
      onLongPress: onLongPress,
      itemBackgroundBuilder: (ctx, i) => DecoratedBox(
        decoration: BoxDecoration(
          color: dark
              ? Colors.white.withValues(alpha: 0.12)
              : const Color(0xFFE9E9EE).withValues(alpha: 0.92),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: dark
                ? Colors.white.withValues(alpha: 0.16)
                : Colors.white.withValues(alpha: 0.9),
            width: 0.7,
          ),
        ),
      ),
      itemBuilder: (ctx, i, highlight) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Text(labels[i],
            style: TextStyle(
                fontSize: 14,
                fontWeight:
                    highlight > 0.5 ? FontWeight.w700 : FontWeight.w500,
                color: Color.lerp(
                    cs.onSurface, cs.onPrimaryContainer, highlight))),
      ),
    );
  }
}
