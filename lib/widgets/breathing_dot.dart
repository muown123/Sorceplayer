import 'package:flutter/material.dart';

/// 状态呼吸灯（Emby 服务器卡与网盘卡共用同一组件/参数）：
/// 明暗+光晕+大小同步周期呼吸，实体圆圈 5↔10dp 胀缩
/// （最大值 10，2026-12-21 反馈最大时偏大后收到 10），
/// 周期 1100ms。外层固定 14dp 占位，防缩放顶动布局；
/// RepaintBoundary 隔离，呼吸不连带列表重绘。
/// animate=false 时静态停在中间大小（未登录灰点/页面不可见）。
class BreathingDot extends StatefulWidget {
  final Color color;
  final bool animate;
  final String? semanticsLabel;
  const BreathingDot({
    super.key,
    required this.color,
    this.animate = true,
    this.semanticsLabel,
  });

  /// 已登录/连接成功绿、登录失效/连接失败红（全 app 统一）。
  static const okColor = Color(0xFF2ECC71);
  static const badColor = Color(0xFFE5484D);

  @override
  State<BreathingDot> createState() => _BreathingDotState();
}

class _BreathingDotState extends State<BreathingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void initState() {
    super.initState();
    if (widget.animate) _c.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(BreathingDot old) {
    super.didUpdateWidget(old);
    if (widget.animate && !_c.isAnimating) {
      _c.repeat(reverse: true);
    } else if (!widget.animate && _c.isAnimating) {
      _c.stop();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color;
    return Semantics(
      label: widget.semanticsLabel,
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: _c,
          builder: (_, __) {
            // 静态（未登录/不可见）停在中间大小，不靠变淡冒充。
            final t =
                widget.animate ? Curves.easeInOut.transform(_c.value) : 0.5;
            final d = 5.0 + 5.0 * t;
            return SizedBox(
              width: 14,
              height: 14,
              child: Center(
                child: Container(
                  width: d,
                  height: d,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    // 实体保持接近不透明，胀缩一眼可见；
                    // 明暗只做辅助。
                    color: color.withValues(alpha: 0.8 + 0.2 * t),
                    boxShadow: [
                      BoxShadow(
                        color: color.withValues(alpha: 0.2 + 0.5 * t),
                        blurRadius: 3 + 4.5 * t,
                        spreadRadius: 0.5 + 1.5 * t,
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
