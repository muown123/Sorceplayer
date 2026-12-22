import 'package:flutter/material.dart';

import 'glass.dart';

/// 带 × 清除键的搜索框（2026-12-22 用户要求：搜索框内
/// 增加 × 删除键）。框里有内容时右侧显示 ×，点按清空、
/// 回调 onChanged('') 恢复列表，并保持焦点可继续输入。
/// 用法与 TextField 一致，decoration 原样传入，× 自动
/// 注入 suffixIcon；不传 controller 时内部自管。
class ClearableSearchField extends StatefulWidget {
  final TextEditingController? controller;
  final InputDecoration? decoration;
  final TextStyle? style;
  final bool autofocus;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  const ClearableSearchField({
    super.key,
    this.controller,
    this.decoration,
    this.style,
    this.autofocus = false,
    this.textInputAction,
    this.onChanged,
    this.onSubmitted,
  });

  @override
  State<ClearableSearchField> createState() => _ClearableSearchFieldState();
}

class _ClearableSearchFieldState extends State<ClearableSearchField> {
  TextEditingController? _own;
  final _focus = FocusNode();

  TextEditingController get _ctl =>
      widget.controller ?? (_own ??= TextEditingController());

  @override
  void dispose() {
    _own?.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _clear() {
    _ctl.clear();
    widget.onChanged?.call('');
    // 清空后保持焦点，键盘不收、可直接重新输入。
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _ctl,
      builder: (context, value, _) {
        final deco = widget.decoration ?? const InputDecoration();
        return TextField(
          controller: _ctl,
          focusNode: _focus,
          style: widget.style,
          autofocus: widget.autofocus,
          textInputAction: widget.textInputAction,
          decoration: deco.copyWith(
            suffixIcon: value.text.isEmpty
                ? deco.suffixIcon
                : GlassClearButton(onPressed: _clear),
          ),
          onChanged: widget.onChanged,
          onSubmitted: widget.onSubmitted,
        );
      },
    );
  }
}
