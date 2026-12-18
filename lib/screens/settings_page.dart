import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import '../widgets/responsive.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'package:path_provider/path_provider.dart';

import '../services/app_settings.dart';
import '../services/store.dart';

/// 设置页：主题、默认倍速、缓存清理、检测版本。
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
  bool _pipEnabled = true;
  bool _checking = false;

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
    Store.loadPipEnabled().then((v) {
      if (mounted) setState(() => _pipEnabled = v);
    });
  }

  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toInt()}x' : '${s}x';

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  static const _appVersion =
      String.fromEnvironment('APP_VERSION', defaultValue: '1.0.0');
  static const _actionsUrl =
      'https://github.com/muown123/muown-player/actions';
  static const _versionJsonUrl =
      'https://tanghulu-sources.pages.dev/sorce-version.json';

  /// 打开外部链接；失败弹对话框给复制兜底。
  Future<void> _openUrl(String url) async {
    var ok = false;
    try {
      ok = await launchUrl(Uri.parse(url),
          mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('打开下载页失败'),
          content: Text('请复制链接到浏览器打开，选最新一次成功构建，'
              '下载对应平台产物：\n$url'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消')),
            FilledButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: url));
                if (ctx.mounted) Navigator.pop(ctx);
                _toast('链接已复制');
              },
              child: const Text('复制链接'),
            ),
          ],
        ),
      );
    }
  }

  /// 版本号按段比较：返回 >0 表示 a 比 b 新。
  static int _compareVersion(String a, String b) {
    List<int> parts(String v) => v
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split(RegExp(r'[^0-9]+'))
        .where((e) => e.isNotEmpty)
        .map((e) => int.tryParse(e) ?? 0)
        .toList();
    final pa = parts(a);
    final pb = parts(b);
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    return 0;
  }

  /// 检测版本：先查版本 JSON，有新版再进 GitHub 最新构建页下载。
  Future<void> _checkVersion() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final uri = Uri.parse(
          '$_versionJsonUrl?t=${DateTime.now().millisecondsSinceEpoch}');
      final resp = await http.get(uri, headers: {
        'Cache-Control': 'no-cache',
      }).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      final data = jsonDecode(utf8.decode(resp.bodyBytes));
      if (data is! Map) throw Exception('版本信息格式不对');
      final latest = '${data['version'] ?? ''}'.trim();
      final url = '${data['url'] ?? ''}'.trim();
      if (latest.isEmpty) throw Exception('版本信息缺少版本号');
      // build 字段优先（与 1.0.<run> 的末段同口径），没有再比版本号。
      final latestBuild = data['build'] is num
          ? (data['build'] as num).toInt()
          : int.tryParse('${data['build'] ?? ''}');
      final currentBuild =
          int.tryParse(_appVersion.split('.').last) ?? 0;
      final hasNew = latestBuild != null
          ? latestBuild > currentBuild
          : _compareVersion(latest, _appVersion) > 0;
      if (!mounted) return;
      if (!hasNew) {
        _toast('已是最新版 v$_appVersion');
        return;
      }
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('发现新版'),
          content: Text('发现新版 v$latest，当前 v$_appVersion。'
              '去 GitHub 最新构建页下载对应平台产物？'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('稍后再说')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('去下载')),
          ],
        ),
      );
      if (go == true) {
        await _openUrl(url.isNotEmpty ? url : _actionsUrl);
      }
    } catch (e) {
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('检测版本失败'),
          content: Text('没能获取最新版本信息（$e）。'
              '可以直接打开 GitHub 构建页查看最新包。'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('打开 GitHub')),
          ],
        ),
      );
      if (go == true) await _openUrl(_actionsUrl);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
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
        padding: centeredPadding(context, bottom: 32),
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
          Text('画中画', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: SwitchListTile(
              secondary: const Icon(Icons.picture_in_picture_alt_outlined),
              title: const Text('画中画'),
              subtitle: const Text('看剧时退出或切到桌面自动小窗播放；关闭后不自动进入，播放页也不显示画中画按钮'),
              value: _pipEnabled,
              onChanged: (v) async {
                setState(() => _pipEnabled = v);
                await Store.savePipEnabled(v);
              },
            ),
          ),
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
          const SizedBox(height: 24),
          Text('关于', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: ListTile(
              leading: const Icon(Icons.system_update_outlined),
              title: const Text('检测版本'),
              subtitle: Text(_checking
                  ? '当前版本 v$_appVersion · 正在检测…'
                  : '当前版本 v$_appVersion · 点击检测是否有新版'),
              trailing: _checking
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.open_in_new),
              onTap: _checking ? null : _checkVersion,
            ),
          ),
        ],
      ),
    );
  }
}
