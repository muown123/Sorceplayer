import 'package:flutter/material.dart';

/// 长标题：默认最多 [maxLines] 行省略号，点击展开全标题，再点收起。
/// 短标题（不超行）不显示展开箭头、不可点，排版与普通 Text 一致。
class ExpandableTitle extends StatefulWidget {
  final String text;
  final TextStyle? style;
  final TextAlign textAlign;
  final int maxLines;

  /// 简介模式：箭头换成文本下方右对齐的「展开全文 / 收起」，
  /// 点正文任意处同样展开/收起（漫画/小说详情简介留 6 行用）。
  final bool showExpandLabel;
  const ExpandableTitle(
    this.text, {
    super.key,
    this.style,
    this.textAlign = TextAlign.start,
    this.maxLines = 2,
    this.showExpandLabel = false,
  });

  @override
  State<ExpandableTitle> createState() => _ExpandableTitleState();
}

class _ExpandableTitleState extends State<ExpandableTitle> {
  bool _expanded = false;

  @override
  void didUpdateWidget(ExpandableTitle old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) _expanded = false;
  }

  bool _overflows(double maxWidth, TextStyle style) {
    if (!maxWidth.isFinite || maxWidth <= 0) return false;
    final painter = TextPainter(
      text: TextSpan(text: widget.text, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: widget.maxLines,
    )..layout(maxWidth: maxWidth);
    return painter.didExceedMaxLines;
  }

  @override
  Widget build(BuildContext context) {
    final style = widget.style ?? DefaultTextStyle.of(context).style;
    return LayoutBuilder(
      builder: (context, constraints) {
        // 箭头占宽，测量时预留，避免展开箭头把末行挤溢出；
        // 简介模式的展开提示在下方，不占正文宽度。
        final reserve = widget.showExpandLabel ? 0.0 : 22.0;
        final over =
            _expanded || _overflows(constraints.maxWidth - reserve, style);
        final text = Text(
          widget.text,
          textAlign: widget.textAlign,
          maxLines: _expanded ? null : widget.maxLines,
          overflow:
              _expanded ? TextOverflow.visible : TextOverflow.ellipsis,
          style: style,
        );
        if (!over) return text;
        if (widget.showExpandLabel) {
          final accent = Theme.of(context).colorScheme.primary;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _expanded = !_expanded),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                text,
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerRight,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_expanded ? '收起' : '展开全文',
                          style: TextStyle(color: accent, fontSize: 13)),
                      Icon(
                        _expanded
                            ? Icons.keyboard_arrow_up
                            : Icons.keyboard_arrow_down,
                        size: 18,
                        color: accent,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }
        final centered = widget.textAlign == TextAlign.center;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _expanded = !_expanded),
          child: Row(
            mainAxisSize: centered ? MainAxisSize.min : MainAxisSize.max,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(child: text),
              Padding(
                padding: const EdgeInsets.only(left: 2, top: 4),
                child: Icon(
                  _expanded
                      ? Icons.keyboard_arrow_up
                      : Icons.keyboard_arrow_down,
                  size: 20,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
