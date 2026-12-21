import 'package:flutter/material.dart';

/// 左滑露出「删除」按钮的行包装（2026-12-21）：
/// 向左滑行卡，右侧露出红色删除钮，点它才走 [onDelete]
/// （调用方在里面弹二次确认，取消不删、行自动收回）。
/// 只认横向拖动，不抢纵向滚动；长按菜单、行内开关/三点
/// 照常。露出状态下点行身任意处先收回，不触发行点击。
class SwipeDelete extends StatefulWidget {
  final Widget child;

  /// 点删除钮后调用；应自行弹二次确认，确认才真删。
  final Future<void> Function() onDelete;
  final double borderRadius;
  final EdgeInsets margin;

  const SwipeDelete({
    super.key,
    required this.child,
    required this.onDelete,
    this.borderRadius = 20,
    this.margin = EdgeInsets.zero,
  });

  @override
  State<SwipeDelete> createState() => _SwipeDeleteState();
}

class _SwipeDeleteState extends State<SwipeDelete> {
  static const _revealWidth = 88.0;
  double _offset = 0;
  bool _dragging = false;
  bool _deleting = false;

  bool get _open => _offset <= -_revealWidth / 2;

  void _close() {
    if (_offset != 0 && mounted) setState(() => _offset = 0);
  }

  Future<void> _tapDelete() async {
    if (_deleting) return;
    _deleting = true;
    _close();
    try {
      await widget.onDelete();
    } finally {
      _deleting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: widget.margin,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(widget.borderRadius),
        child: Stack(
          children: [
            // 删除钮：行卡左移后从右侧露出。
            Positioned.fill(
              child: Align(
                alignment: Alignment.centerRight,
                child: SizedBox(
                  width: _revealWidth,
                  height: double.infinity,
                  child: Material(
                    color: cs.error,
                    child: InkWell(
                      onTap: _tapDelete,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.delete_outline,
                              color: cs.onError, size: 22),
                          const SizedBox(height: 2),
                          Text('删除',
                              style: TextStyle(
                                  color: cs.onError,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            AnimatedContainer(
              duration: _dragging
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              transform: Matrix4.translationValues(_offset, 0, 0),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (_) =>
                    setState(() => _dragging = true),
                onHorizontalDragUpdate: (d) {
                  setState(() {
                    _offset =
                        (_offset + d.delta.dx).clamp(-_revealWidth, 0.0);
                  });
                },
                onHorizontalDragEnd: (d) {
                  final v = d.primaryVelocity ?? 0;
                  setState(() {
                    _dragging = false;
                    _offset = (v < -300 || (v <= 300 && _open))
                        ? -_revealWidth
                        : 0;
                  });
                },
                onHorizontalDragCancel: () => setState(() {
                  _dragging = false;
                  _offset = _open ? -_revealWidth : 0;
                }),
                child: Stack(
                  children: [
                    widget.child,
                    // 露出删除钮时盖住行身：点任意处先收回，
                    // 不误触进源/开关。
                    if (_open && !_dragging)
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _close,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
