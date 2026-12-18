import 'package:flutter/material.dart';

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
            decoration: const InputDecoration(labelText: '名称'),
          ),
          TextField(
            controller: remarkCtl,
            decoration:
                const InputDecoration(labelText: '备注（可空，显示在副标题）'),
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
