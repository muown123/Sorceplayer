import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../services/app_settings.dart';
import '../services/store.dart';

/// 设置页：主题、默认倍速、缓存清理。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  static const List<double> _speeds = [0.5, 1.0, 1.25, 1.5, 2.0, 3.0, 6.0, 8.0];
  double _speed = 1.0;
  int _skipIntro = 0;
  int _skipOutro = 0;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    Store.loadDefaultSpeed().then((s) {
      if (mounted) setState(() => _speed = s);
    });
    Store.loadSkipIntro().then((v) {
      if (mounted) setState(() => _skipIntro = v);
    });
    Store.loadSkipOutro().then((v) {
      if (mounted) setState(() => _skipOutro = v);
    });
  }

  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toInt()}x' : '${s}x';

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  /// 清理缓存：图片内存缓存 + 临时目录文件；不动订阅/收藏/历史。
  Future<void> _clearCache() async {
    setState(() => _clearing = true);
    var freed = 0;
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final tmp = await getTemporaryDirectory();
      if (await tmp.exists()) {
        await for (final e in tmp.list(recursive: true)) {
          if (e is File) {
            try {
              freed += await e.length();
              await e.delete();
            } catch (_) {}
          }
        }
      }
      _toast('缓存已清理（约 ${(freed / 1024 / 1024).toStringAsFixed(1)} MB）');
    } catch (e) {
      _toast('清理缓存失败：$e');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  Future<void> _confirm(String title, String content, Future<void> Function() fn,
      String done) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(content),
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
    if (ok != true) return;
    await fn();
    _toast(done);
  }

  Widget _skipRow(String label, int value, ValueChanged<int> onChanged) {
    return Row(
      children: [
        Expanded(child: Text(label)),
        IconButton(
          icon: const Icon(Icons.remove_circle_outline),
          onPressed: value <= 0
              ? null
              : () => onChanged((value - 5).clamp(0, 600)),
        ),
        SizedBox(
          width: 64,
          child: Text(value == 0 ? '关闭' : '$value 秒',
              textAlign: TextAlign.center),
        ),
        IconButton(
          icon: const Icon(Icons.add_circle_outline),
          onPressed: () => onChanged((value + 5).clamp(0, 600)),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('主题', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          ValueListenableBuilder<ThemeMode>(
            valueListenable: AppSettings.themeMode,
            builder: (ctx, mode, _) => SegmentedButton<ThemeMode>(
              segments: const [
                ButtonSegment(value: ThemeMode.system, label: Text('跟随系统')),
                ButtonSegment(value: ThemeMode.light, label: Text('浅色')),
                ButtonSegment(value: ThemeMode.dark, label: Text('深色')),
              ],
              selected: {mode},
              onSelectionChanged: (s) => AppSettings.setThemeMode(s.first),
            ),
          ),
          const SizedBox(height: 24),
          Text('默认倍速', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final s in _speeds)
                ChoiceChip(
                  label: Text(_speedLabel(s)),
                  selected: s == _speed,
                  onSelected: (_) async {
                    setState(() => _speed = s);
                    await Store.saveDefaultSpeed(s);
                  },
                ),
            ],
          ),
          const SizedBox(height: 24),
          Text('跳片头/片尾', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          _skipRow('跳片头', _skipIntro, (v) async {
            setState(() => _skipIntro = v);
            await Store.saveSkipIntro(v);
          }),
          _skipRow('跳片尾（到点自动下一集）', _skipOutro, (v) async {
            setState(() => _skipOutro = v);
            await Store.saveSkipOutro(v);
          }),
          const SizedBox(height: 24),
          Text('缓存与数据', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('清理缓存'),
                  subtitle: const Text('图片与临时文件，不影响订阅/收藏/历史'),
                  trailing: _clearing
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.chevron_right),
                  onTap: _clearing ? null : _clearCache,
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.history),
                  title: const Text('清空观看历史'),
                  onTap: () => _confirm('清空观看历史', '断点续播记录将全部删除，确定吗？',
                      Store.clearHistory, '观看历史已清空'),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.search),
                  title: const Text('清空搜索历史'),
                  onTap: () => _confirm('清空搜索历史', '搜索记录将全部删除，确定吗？',
                      Store.clearSearchHistory, '搜索历史已清空'),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.star_outline),
                  title: const Text('清空收藏'),
                  onTap: () => _confirm('清空收藏', '收藏/追剧将全部删除，确定吗？',
                      Store.clearFavorites, '收藏已清空'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
