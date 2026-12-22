import 'dart:convert';

import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import '../widgets/responsive.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../services/app_settings.dart';
import '../services/bottom_bar.dart';
import '../services/discover_layout.dart';
import '../services/store.dart';
import 'backup_page.dart';
import 'export_subscription_page.dart';
import 'discover_edit_page.dart';
import 'data_resources_page.dart';
import 'icon_library_page.dart';
import 'deep_link_page.dart';
import 'player_controls_page.dart';
import 'player_gestures_page.dart';
import 'player_interface_page.dart';
import 'source_manage_page.dart';
import '../services/player_controls.dart';
import '../services/player_kernel.dart';
import '../services/poster_badge.dart';
import '../services/source_check_schedule.dart';
import '../services/source_overview.dart';
import '../widgets/option_sheet.dart';

/// 设置页：只放大类入口——主题、首页（收起，点击展开）、播放器设置（点进去）、
/// 数据与资源、缓存与数据、关于。默认倍速等播放相关项都在播放器设置里。
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _homeContinueWatching = true;
  bool _homeFavorites = true;
  bool _homeWatchlist = true;
  bool _mediaContinue = true;
  bool _mediaFavorites = true;
  bool _checking = false;
  bool _checkAuto = false;
  String _checkInterval = '1d';
  int _checkLastAtMs = 0;

  @override
  void initState() {
    super.initState();
    DiscoverLayout.loadHomeToggles().then((t) {
      if (mounted) {
        setState(() {
          _homeContinueWatching = t.continueWatching;
          _homeFavorites = t.favorites;
          _homeWatchlist = t.watchlist;
        });
      }
    });
    SourceCheckSchedule.load().then((c) {
      if (mounted) {
        setState(() {
          _checkAuto = c.auto;
          _checkInterval = c.interval;
          _checkLastAtMs = c.lastAtMs;
        });
      }
    });
    DiscoverLayout.loadMediaHomeToggles().then((t) {
      if (mounted) {
        setState(() {
          _mediaContinue = t.continueReading;
          _mediaFavorites = t.favorites;
        });
      }
    });
  }

  Future<void> _pickCheckInterval() async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => OptionSheetBody(
        title: '源检测间隔',
        children: [
          for (final e in SourceCheckSchedule.intervals.entries)
            OptionTile(
              icon: Icons.schedule_outlined,
              title: e.value,
              subtitle: e.key == 'never'
                  ? '不自动检测，只手动检测'
                  : '打开 App 时距上次检测超过 ${e.value} 就自动检测',
              selected: e.key == _checkInterval,
              showChevron: false,
              trailing: e.key == _checkInterval
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.pop(ctx, e.key),
            ),
        ],
      ),
    );
    if (picked == null || picked == _checkInterval) return;
    setState(() => _checkInterval = picked);
    await SourceCheckSchedule.saveInterval(picked);
    // 改短间隔后若已超过，马上补测一轮（永不档不测）。
    SourceCheckSchedule.maybeRun(coldStart: false);
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  static const _appVersion =
      String.fromEnvironment('APP_VERSION', defaultValue: '1.0.0');
  static const _appBuildEnv =
      String.fromEnvironment('APP_BUILD', defaultValue: '');

  /// build 次数：优先 APP_BUILD 注入；旧包无注入时从 1.0.<build> 末段推。
  static int get _appBuild {
    final n = int.tryParse(_appBuildEnv);
    if (n != null) return n;
    final parts = _appVersion.split('.');
    if (parts.length == 3 && parts[0] == '1' && parts[1] == '0') {
      return int.tryParse(parts[2]) ?? 0;
    }
    return 0;
  }

  /// 版本显示：点后数字每满 30 进 1。
  /// build N → v1.<N~/30>.<N%30> (build N)，如 33 → v1.1.3 (build 33)。
  static String versionLabel(int build) =>
      'v1.${build ~/ 30}.${build % 30} (build $build)';

  static String get _versionLabel => versionLabel(_appBuild);
  static const _actionsUrl =
      'https://github.com/muown123/Sorceplayer/actions';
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
      // build 字段优先（run_number 口径），没有再比版本号。
      final latestBuild = data['build'] is num
          ? (data['build'] as num).toInt()
          : int.tryParse('${data['build'] ?? ''}');
      final currentBuild = _appBuild;
      final hasNew = latestBuild != null
          ? latestBuild > currentBuild
          : _compareVersion(latest, _appVersion) > 0;
      if (!mounted) return;
      if (!hasNew) {
        _toast('已是最新版 $_versionLabel');
        return;
      }
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('发现新版'),
          content: Text('发现新版 ${latestBuild != null ? versionLabel(latestBuild) : 'v$latest'}，当前 $_versionLabel。'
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
            builder: (ctx, mode, _) => LiquidSegmented<ThemeMode>(
              values: const [ThemeMode.system, ThemeMode.light, ThemeMode.dark],
              labels: const ['跟随系统', '浅色', '深色'],
              selected: mode,
              onChanged: AppSettings.setThemeMode,
            ),
          ),
          const SizedBox(height: 24),
          Card(
            child: ExpansionTile(
              leading: const Icon(Icons.home_outlined),
              title: const Text('首页设置'),
              subtitle: const Text('继续观看 / 收藏 / 待看 / 自定义首页，点击展开'),
              shape: const Border(),
              collapsedShape: const Border(),
              children: [
                SwitchListTile(
                  secondary: const Icon(Icons.play_circle_outline),
                  title: const Text('首页显示继续观看'),
                  subtitle: const Text('没看完的影片在首页一行展示，点开接着看'),
                  value: _homeContinueWatching,
                  onChanged: (v) async {
                    setState(() => _homeContinueWatching = v);
                    await DiscoverLayout.saveHomeToggle(
                        continueWatching: v);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.favorite_border),
                  title: const Text('首页显示收藏'),
                  subtitle: const Text('我的收藏在首页一行展示'),
                  value: _homeFavorites,
                  onChanged: (v) async {
                    setState(() => _homeFavorites = v);
                    await DiscoverLayout.saveHomeToggle(favorites: v);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.bookmark_border),
                  title: const Text('首页显示待看'),
                  subtitle: const Text('待看清单在首页一行展示'),
                  value: _homeWatchlist,
                  onChanged: (v) async {
                    setState(() => _homeWatchlist = v);
                    await DiscoverLayout.saveHomeToggle(watchlist: v);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.menu_book_outlined),
                  title: const Text('漫画/小说/音乐显示继续阅读'),
                  subtitle: const Text('源首页顶部小一行展示；关掉整栏不显示，进度不删'),
                  value: _mediaContinue,
                  onChanged: (v) async {
                    setState(() => _mediaContinue = v);
                    await DiscoverLayout.saveMediaHomeToggle(
                        continueReading: v);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.favorite_border),
                  title: const Text('漫画/小说/音乐显示收藏'),
                  subtitle: const Text('源首页顶部小一行展示；关掉整栏不显示，收藏不删'),
                  value: _mediaFavorites,
                  onChanged: (v) async {
                    setState(() => _mediaFavorites = v);
                    await DiscoverLayout.saveMediaHomeToggle(favorites: v);
                  },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.dashboard_customize_outlined),
                  title: const Text('自定义首页'),
                  subtitle: const Text(
                      '增删、排序、显隐首页区块：源栏目 / Rex / 插件 / Emby 库 / 继续观看 / 收藏 / 待看'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const DiscoverEditPage()),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              leading: const Icon(Icons.view_column_outlined),
              title: const Text('自定义底栏'),
              subtitle: const Text('底栏各栏（含「我的」观影记录）的显示、隐藏、排序与默认启动页，改完即时生效'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => const BottomBarSettingsPage()),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              leading: const Icon(Icons.play_circle_outline),
              title: const Text('播放器设置'),
              subtitle: const Text(
                  '默认倍速、跳片头/片尾、画中画、广告屏蔽、操控、手势、界面偏好、OSD'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => const PlayerSettingsPage()),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.badge_outlined),
                  title: const Text('媒体徽章'),
                  subtitle: const Text(
                      '海报角标分类开关：分辨率 / 动态范围 / 音频 / 帧率 / 原盘REMUX / 视频格式'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const PosterBadgeSettingsPage()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.grid_view_rounded),
                  title: const Text('点播源概览'),
                  subtitle: const Text(
                      '订阅/源总数汇总、最近用过的订阅、已关闭与更新失败、分组与资料库'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const SourceOverviewPage()),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Text('数据与资源', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: [
                ListTile(
              leading: const Icon(Icons.movie_outlined),
              title: const Text('数据与资源'),
              subtitle: const Text('自定义 TMDB API、图片加载修复、弹幕 API'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => const DataResourcesPage()),
              ),
                ),
                const Divider(height: 1),
                ListTile(
              leading: const Icon(Icons.link),
              title: const Text('专用链接'),
              subtitle: const Text('生成 sorce:// 链接，点一下唤起 Sorce 添加源/打开订阅/播放'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const DeepLinkPage()),
              ),
                ),
                const Divider(height: 1),
                ListTile(
              leading: const Icon(Icons.collections_outlined),
              title: const Text('自定义图标库'),
              subtitle: const Text('可添加多个图标库链接，给 Emby 服务器选自定义图标'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => const IconLibraryPage(pick: false)),
              ),
                ),
                const Divider(height: 1),
                ListTile(
              leading: const Icon(Icons.restore_outlined),
              title: const Text('源管理'),
              subtitle: const Text('恢复被禁用/隐藏的源与停用插件（检测失效后可在这里恢复）'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const SourceManagePage()),
              ),
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.fact_check_outlined),
                  title: const Text('打开 App 自动检测源'),
                  subtitle: Text('后台静默检测全部订阅的源，不打扰使用；'
                      '上次检测：${SourceCheckSchedule.lastLabel(_checkLastAtMs)}'),
                  value: _checkAuto,
                  onChanged: (v) async {
                    setState(() => _checkAuto = v);
                    await SourceCheckSchedule.saveAuto(v);
                    // 刚打开且已超过间隔（如从未检测）就先测一轮；
                    // 选了「永不」则不测。
                    if (v) {
                      SourceCheckSchedule.maybeRun(coldStart: false);
                    }
                  },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.schedule_outlined),
                  title: const Text('源检测间隔'),
                  subtitle: Text(_checkAuto
                      ? '打开 App 时距上次检测超过这个间隔就自动检测；选「永不」不自动'
                      : '先打开上方开关，再选间隔'),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                          SourceCheckSchedule.intervals[_checkInterval] ??
                              '1 天',
                          style: TextStyle(
                              color: _checkAuto
                                  ? null
                                  : Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant)),
                      const Icon(Icons.chevron_right),
                    ],
                  ),
                  onTap: _checkAuto ? _pickCheckInterval : null,
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Text('缓存与数据', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.backup_outlined),
                  title: const Text('备份与缓存'),
                  subtitle: const Text('备份导出/导入（订阅/收藏/历史/设置）、缓存分项清理'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const BackupPage()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.ios_share_outlined),
                  title: const Text('导出订阅'),
                  subtitle: const Text('勾选源生成订阅 JSON，放到网上就是订阅链接'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const ExportSubscriptionPage()),
                  ),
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
                  ? '当前版本 $_versionLabel · 正在检测…'
                  : '当前版本 $_versionLabel · 点击检测是否有新版'),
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

/// 自定义底栏：拖动排序、开关显示/隐藏、单选默认启动页，改动即时生效并保存。
/// 「更多」是设置入口锁定显示；至少保留两栏；默认启动页只能选显示中的栏，
/// 把默认页隐藏时默认自动落到第一个显示的栏（bottom_bar.dart 容错）。
class BottomBarSettingsPage extends StatefulWidget {
  const BottomBarSettingsPage({super.key});

  @override
  State<BottomBarSettingsPage> createState() => _BottomBarSettingsPageState();
}

class _BottomBarSettingsPageState extends State<BottomBarSettingsPage> {
  BottomBarConfig _config = BottomBarSettings.notifier.value;

  static const _icons = {
    'home': Icons.home_rounded,
    'sources': Icons.grid_view_rounded,
    'library': Icons.dns_rounded,
    'search': Icons.search,
    'mine': Icons.account_circle,
    'more': Icons.more_horiz,
  };

  @override
  void initState() {
    super.initState();
    BottomBarSettings.load().then((c) {
      if (mounted) setState(() => _config = c);
    });
  }

  Future<void> _apply(BottomBarConfig next) async {
    setState(() => _config = next);
    await BottomBarSettings.save(next);
    if (mounted) setState(() => _config = BottomBarSettings.notifier.value);
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('自定义底栏'),
        actions: [
          TextButton(
            onPressed: () async {
              await BottomBarSettings.reset();
              if (mounted) {
                setState(() => _config = BottomBarSettings.notifier.value);
              }
              _toast('已恢复默认底栏');
            },
            child: const Text('恢复默认'),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              '拖动右侧把手排序，开关控制显示/隐藏，单选框设进入 App 时'
              '默认打开的页面，改完即时生效。'
              '「更多」是设置入口，不能隐藏；至少保留两栏。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          Expanded(
            child: ReorderableListView.builder(
              padding: centeredPadding(context, bottom: 32),
              buildDefaultDragHandles: false,
              itemCount: _config.order.length,
              onReorder: (oldIndex, newIndex) {
                final order = List<String>.of(_config.order);
                if (newIndex > oldIndex) newIndex--;
                order.insert(newIndex, order.removeAt(oldIndex));
                _apply(_config.copyWith(order: order));
              },
              itemBuilder: (context, i) {
                final id = _config.order[i];
                final visible = _config.isVisible(id);
                final locked = id == BottomBarConfig.lockedId;
                return Card(
                  key: ValueKey(id),
                  child: ListTile(
                    leading: Icon(_icons[id],
                        color: visible
                            ? null
                            : Theme.of(context).disabledColor),
                    title: Text(BottomBarConfig.labels[id] ?? id,
                        style: visible
                            ? null
                            : TextStyle(
                                color: Theme.of(context).disabledColor)),
                    subtitle: Text(_config.defaultTab == id
                        ? '默认启动页 · 进入 App 先打开这一页'
                        : locked
                            ? '设置入口，始终显示'
                            : visible
                                ? '显示中'
                                : '已隐藏'),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // 默认启动页单选：隐藏的栏不能设为默认。
                        IconButton(
                          tooltip: '设为默认启动页',
                          icon: Icon(_config.defaultTab == id
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked),
                          onPressed: visible
                              ? () => _apply(
                                  _config.copyWith(defaultTab: id))
                              : null,
                        ),
                        Switch(
                          value: visible,
                          onChanged: locked
                              ? null
                              : (v) {
                                  if (!v && !_config.canHide(id)) {
                                    _toast('至少保留两栏显示');
                                    return;
                                  }
                                  final hidden =
                                      Set<String>.of(_config.hidden);
                                  if (v) {
                                    hidden.remove(id);
                                  } else {
                                    hidden.add(id);
                                  }
                                  _apply(_config.copyWith(hidden: hidden));
                                },
                        ),
                        ReorderableDragStartListener(
                          index: i,
                          child: const Padding(
                            padding: EdgeInsets.only(left: 4),
                            child: Icon(Icons.drag_handle),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 播放器设置：默认倍速、跳片头/片尾、画中画、广告屏蔽、自动横屏，
/// 以及操控 / 播放手势 / 界面偏好 / OSD 的入口。点进来才展示，不占设置首页。
class PlayerSettingsPage extends StatefulWidget {
  const PlayerSettingsPage({super.key});

  @override
  State<PlayerSettingsPage> createState() => _PlayerSettingsPageState();
}

class _PlayerSettingsPageState extends State<PlayerSettingsPage> {
  static const List<double> _speeds = [0.5, 1.0, 1.25, 1.5, 2.0, 3.0, 6.0, 8.0];
  double _speed = 1.0;
  int _skipIntro = 0;
  int _skipOutro = 0;
  bool _pipEnabled = true;
  bool _adBlockEnabled = true;
  bool _autoLandscape = true;
  PlayerKernel _kernel = PlayerKernel.system;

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
    Store.loadAdBlockEnabled().then((v) {
      if (mounted) setState(() => _adBlockEnabled = v);
    });
    PlayerControls.load().then((c) {
      if (mounted) setState(() => _autoLandscape = c.autoLandscape);
    });
    PlayerKernelSetting.load().then((k) {
      if (mounted) setState(() => _kernel = k);
    });
  }

  String _speedLabel(double s) =>
      s == s.truncateToDouble() ? '${s.toInt()}x' : '${s}x';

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

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(title, style: Theme.of(context).textTheme.titleMedium),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('播放器设置')),
      body: ListView(
        padding: centeredPadding(context, bottom: 32),
        children: [
          _section('播放内核'),
          Card(
            child: Column(
              children: [
                for (final k in PlayerKernel.values) ...[
                  RadioListTile<PlayerKernel>(
                    value: k,
                    groupValue: _kernel,
                    onChanged: k.available
                        ? (v) async {
                            if (v == null) return;
                            setState(() => _kernel = v);
                            await PlayerKernelSetting.save(v);
                          }
                        : null,
                    title: Text(k.label),
                    subtitle: Text(!k.available
                        ? '${k.desc}（当前平台不可用）'
                        : k.autoAvailable
                            ? k.desc
                            : '${k.desc}（本构建未注入，选它自动回退 MPV）'),
                  ),
                  if (k != PlayerKernel.values.last)
                    const Divider(height: 1),
                ],
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Text(
                    '播放中也可在右下「更多」里手动换内核；失败按 KSPlayer→MPV→系统自动切换，Emby 直链 iOS 默认 KSPlayer。',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          _section('默认倍速 · 记忆上次播放倍速'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: LiquidChipRow(
                labels: [for (final s in _speeds) _speedLabel(s)],
                selectedIndex: _speeds.indexOf(_speed),
                padding: EdgeInsets.zero,
                onTap: (i) async {
                  setState(() => _speed = _speeds[i]);
                  await Store.saveDefaultSpeed(_speeds[i]);
                },
              ),
            ),
          ),
          const SizedBox(height: 24),
          _section('跳片头/片尾'),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                children: [
                  _skipRow('跳片头', _skipIntro, (v) async {
                    setState(() => _skipIntro = v);
                    await Store.saveSkipIntro(v);
                  }),
                  _skipRow('跳片尾（到点自动下一集）', _skipOutro, (v) async {
                    setState(() => _skipOutro = v);
                    await Store.saveSkipOutro(v);
                  }),
                ],
              ),
            ),
          ),
          const SizedBox(height: 24),
          _section('播放'),
          Card(
            child: Column(
              children: [
                SwitchListTile(
                  secondary: const Icon(Icons.picture_in_picture_alt_outlined),
                  title: const Text('画中画'),
                  subtitle: const Text(
                      '看剧时切到桌面自动小窗播放，点关闭直接退出；关闭后不自动进入，播放页也不显示画中画按钮'),
                  value: _pipEnabled,
                  onChanged: (v) async {
                    setState(() => _pipEnabled = v);
                    await Store.savePipEnabled(v);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.block_outlined),
                  title: const Text('广告屏蔽'),
                  subtitle: const Text('去除插件/HLS 的前贴、中插、后贴广告段与广告线路；保守判定不误杀正片'),
                  value: _adBlockEnabled,
                  onChanged: (v) async {
                    setState(() => _adBlockEnabled = v);
                    await Store.saveAdBlockEnabled(v);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.screen_rotation_outlined),
                  title: const Text('观看视频时自动横屏'),
                  subtitle: const Text('进入播放器自动转横屏；方向细节在「界面偏好」'),
                  value: _autoLandscape,
                  onChanged: (v) async {
                    setState(() => _autoLandscape = v);
                    final c = await PlayerControls.load();
                    c.autoLandscape = v;
                    await c.save();
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          _section('操控与界面'),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.touch_app_outlined),
                  title: const Text('操控'),
                  subtitle: const Text('手势、倍速快进、旋转、播放器按钮'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const PlayerControlsPage()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.gesture_outlined),
                  title: const Text('播放手势'),
                  subtitle: const Text('倍速速度、单击/双击、震动、双指缩放、滑动调节'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const PlayerGesturesPage()),
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.tune_outlined),
                  title: const Text('界面偏好'),
                  subtitle: const Text('进度条时间、自动隐藏、屏幕方向、提示信息'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const PlayerInterfacePage()),
                    );
                    final c = await PlayerControls.load();
                    if (mounted) {
                      setState(() => _autoLandscape = c.autoLandscape);
                    }
                  },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.info_outline),
                  title: const Text('OSD信息显示'),
                  subtitle: const Text('时间、网速、电量常驻小字，及右下媒体徽标自选'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const PlayerOsdPage()),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}


/// 媒体徽章设置（独立页）：海报角标按分类开关，
/// 改动即时生效（PosterBadges 监听同一 notifier）。
/// 集数角标（更新至X集/全X集）不在分类内，始终显示。
class PosterBadgeSettingsPage extends StatefulWidget {
  const PosterBadgeSettingsPage({super.key});

  @override
  State<PosterBadgeSettingsPage> createState() =>
      _PosterBadgeSettingsPageState();
}

class _PosterBadgeSettingsPageState extends State<PosterBadgeSettingsPage> {
  @override
  void initState() {
    super.initState();
    PosterBadgeSettings.load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('媒体徽章')),
      body: ValueListenableBuilder<Map<PosterBadgeCategory, bool>>(
        valueListenable: PosterBadgeSettings.notifier,
        builder: (ctx, settings, _) {
          final preview = PosterBadge.parseWith(
            '示例影片 4K HDR10+ 杜比全景声 60fps REMUX HEVC',
            '更新至12集',
            enabled: (c) => settings[c] ?? true,
          );
          return ListView(
            padding: centeredPadding(context, bottom: 32),
            children: [
              Text(
                '海报左上角的媒体信息角标，从标题/备注里解析。'
                '关掉的分类不再显示；集数角标（更新至X集 / 全X集 / 完结）'
                '始终显示。改动即时生效，不用重启。',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('预览',
                          style: TextStyle(fontWeight: FontWeight.w700)),
                      const SizedBox(height: 4),
                      Text('示例影片 4K HDR10+ 杜比全景声 60fps REMUX HEVC · 更新至12集',
                          style: TextStyle(
                              fontSize: 12, color: cs.onSurfaceVariant)),
                      const SizedBox(height: 10),
                      if (preview.isEmpty)
                        Text('当前开关下没有角标',
                            style: TextStyle(color: cs.onSurfaceVariant))
                      else
                        Wrap(
                          spacing: 4,
                          runSpacing: 4,
                          children: [
                            for (final b in preview)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 5, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.62),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(b,
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        height: 1.1)),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Card(
                child: Column(
                  children: [
                    for (final c in PosterBadgeCategory.values) ...[
                      SwitchListTile(
                        title: Text(c.label),
                        subtitle: Text(c.hint),
                        value: settings[c] ?? true,
                        onChanged: (v) => PosterBadgeSettings.save(c, v),
                      ),
                      if (c != PosterBadgeCategory.values.last)
                        const Divider(height: 1),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
