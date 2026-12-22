import 'package:flutter/material.dart';

/// 来源弹窗输入框统一样式（2026-12-22）：独立描边框 + 填充底，
/// 深浅主题都看得清，不再是黏连的下划线。label 浮在框边上。
InputDecoration sourceFieldDecoration(
  BuildContext context, {
  required String label,
  String? hint,
  Widget? suffixIcon,
}) {
  final cs = Theme.of(context).colorScheme;
  OutlineInputBorder border(Color color, double width) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: color, width: width),
      );
  return InputDecoration(
    labelText: label,
    hintText: hint,
    suffixIcon: suffixIcon,
    filled: true,
    fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.45),
    contentPadding:
        const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
    border: border(cs.outline, 1.2),
    enabledBorder: border(cs.outline, 1.2),
    focusedBorder: border(cs.primary, 2),
  );
}

/// 改名/备注对话框（订阅、直播源、媒体源、订阅内站点共用）。
/// 名称不能为空；备注可空（清空即删除备注）。取消返回 null。
Future<({String name, String remark})?> showNameRemarkDialog(
  BuildContext context, {
  required String name,
  String remark = '',
  String title = '改名 / 备注',
}) async {
  final nameCtl = TextEditingController(text: name);
  final remarkCtl = TextEditingController(text: remark);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: nameCtl,
            autofocus: true,
            decoration: sourceFieldDecoration(ctx, label: '名称'),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: remarkCtl,
            decoration:
                sourceFieldDecoration(ctx, label: '备注（可空，显示在副标题）'),
          ),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消')),
        FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存')),
      ],
    ),
  );
  if (ok != true) return null;
  final n = nameCtl.text.trim();
  if (n.isEmpty) return null;
  return (name: n, remark: remarkCtl.text.trim());
}

/// 副标题拼备注：有备注时拼在后面（base 为空时只显示备注）。
String withRemark(String base, String remark) {
  final r = remark.trim();
  if (r.isEmpty) return base;
  return base.isEmpty ? r : '$base · $r';
}
