import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/store.dart';

/// 分组选择器（仿映匣添加源时的分组行）：未分组 / 已有分组 / 新建分组。
/// 返回分组名（空字符串 = 未分组），取消返回 null。
Future<String?> pickGroup(BuildContext context, {String current = ''}) async {
  final groups = await Store.loadGroups();
  if (!context.mounted) return null;
  final picked = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          const ListTile(
            title: Text('选择分组', style: TextStyle(fontWeight: FontWeight.w600)),
          ),
          ListTile(
            leading: Icon(current.isEmpty
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked),
            title: const Text('未分组'),
            onTap: () => Navigator.pop(ctx, ''),
          ),
          for (final g in groups)
            ListTile(
              leading: Icon(current == g.name
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked),
              title: Text(g.name),
              onTap: () => Navigator.pop(ctx, g.name),
            ),
          ListTile(
            leading: const Icon(Icons.create_new_folder_outlined),
            title: const Text('新建分组'),
            onTap: () => Navigator.pop(ctx, '\u0001new'),
          ),
        ],
      ),
    ),
  );
  if (picked == null) return null;
  if (picked == '\u0001new') {
    if (!context.mounted) return null;
    final name = await _askGroupName(context, title: '新建分组');
    if (name == null || name.isEmpty) return null;
    await Store.addGroup(name);
    return name;
  }
  return picked;
}

Future<String?> _askGroupName(BuildContext context,
    {required String title, String initial = ''}) async {
  final ctl = TextEditingController(text: initial);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctl,
        autofocus: true,
        decoration: const InputDecoration(labelText: '分组名'),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消')),
        FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定')),
      ],
    ),
  );
  if (ok != true) return null;
  return ctl.text.trim();
}

/// 分组管理页：新建 / 重命名 / 删除（删除后组内源回未分组）。
class GroupManagePage extends StatefulWidget {
  const GroupManagePage({super.key});

  @override
  State<GroupManagePage> createState() => _GroupManagePageState();
}

class _GroupManagePageState extends State<GroupManagePage> {
  List<SourceGroup> _groups = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final groups = await Store.loadGroups();
    if (!mounted) return;
    setState(() {
      _groups = groups;
      _loading = false;
    });
  }

  Future<void> _create() async {
    final name = await _askGroupName(context, title: '新建分组');
    if (name == null || name.isEmpty) return;
    await Store.addGroup(name);
    await _load();
  }

  Future<void> _rename(SourceGroup g) async {
    final name =
        await _askGroupName(context, title: '重命名分组', initial: g.name);
    if (name == null || name.isEmpty || name == g.name) return;
    await Store.renameGroup(g.name, name);
    await _load();
  }

  Future<void> _delete(SourceGroup g) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除分组'),
        content: Text('删除「${g.name}」？组内源会回到未分组，不会删除源本身。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    await Store.deleteGroup(g.name);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('分组管理')),
      floatingActionButton: FloatingActionButton(
        onPressed: _create,
        child: const Icon(Icons.create_new_folder_outlined),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _groups.isEmpty
              ? const Center(child: Text('还没有分组，点右下角新建'))
              : ListView(
                  children: [
                    for (final g in _groups)
                      ListTile(
                        leading: const Icon(Icons.folder_outlined),
                        title: Text(g.name),
                        trailing: PopupMenuButton<String>(
                          onSelected: (v) {
                            if (v == 'rename') _rename(g);
                            if (v == 'delete') _delete(g);
                          },
                          itemBuilder: (_) => const [
                            PopupMenuItem(value: 'rename', child: Text('重命名')),
                            PopupMenuItem(value: 'delete', child: Text('删除')),
                          ],
                        ),
                      ),
                  ],
                ),
    );
  }
}

/// 按分组把条目排成 (分组名, 条目) 段：有分组在前（按分组名单顺序），
/// 未分组最后。groups 为名单顺序；条目 group 不在名单里的也单列一段。
List<(String, List<T>)> groupSections<T>(
    List<T> items, List<SourceGroup> groups, String Function(T) groupOf) {
  final byGroup = <String, List<T>>{};
  for (final item in items) {
    byGroup.putIfAbsent(groupOf(item), () => []).add(item);
  }
  final sections = <(String, List<T>)>[];
  for (final g in groups) {
    final list = byGroup.remove(g.name);
    if (list != null && list.isNotEmpty) sections.add((g.name, list));
  }
  final rest = byGroup.keys.where((k) => k.isNotEmpty).toList()..sort();
  for (final k in rest) {
    sections.add((k, byGroup[k]!));
  }
  final ungrouped = byGroup[''];
  if (ungrouped != null && ungrouped.isNotEmpty) {
    sections.add(('未分组', ungrouped));
  }
  return sections;
}
