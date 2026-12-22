import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../screens/audiobook_page.dart';
import '../screens/emby_page.dart';
import '../screens/group_picker.dart';
import '../screens/live_page.dart';
import '../screens/media_pages.dart';
import '../screens/site_page.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/option_sheet.dart';
import '../widgets/swipe_delete.dart';
import 'cloud_drives.dart';
import 'media_sources.dart';
import 'site_cache.dart';
import 'source_times.dart';
import 'store.dart';
import 'tvbox.dart';

/// 点播源概览（任务4）：顶部汇总卡 + 横滑订阅栏 + 资料库卡片
/// + 分组（歌单式）卡片。自包含组件，点播源页（home_page，
/// 不在本组可改范围）只需在列表顶部嵌入一行：
///   const SourceOverviewSection()
/// 在此之前设置页有「点播源概览」入口打开 [SourceOverviewPage]，
/// 功能完整可达，不是占位。
///
/// 数据全部真实读取：订阅/直播/Emby/媒体源计数、订阅站点数缓存
/// （sub_site_counts）、更新状态（sub_update_status）、最近使用
/// （sub_recent_used）、源检测结果（source_check_results）。
/// 没统计到的明确写「未统计/未检测」，不拿订阅数冒充源总数。
/// 该订阅引用到的、且本机已登录的网盘（删订阅时一并清授权）。
List<CloudKind> cloudKindsReferencedBy(Subscription sub, List<Site> sites) {
  final hay = [
    sub.url,
    sub.name,
    for (final s in sites) ...[s.api, s.name, s.ext ?? ''],
  ].join('\n').toLowerCase();
  bool has(List<String> keys) => keys.any(hay.contains);
  final kinds = <CloudKind>[
    if (has(['cloud://115', '115.com', '115网盘'])) CloudKind.pan115,
    if (has(['cloud://quark', 'quark.cn', '夸克'])) CloudKind.quark,
    if (has(['cloud://uc', 'drive-pc.uc.cn', 'uc网盘'])) CloudKind.uc,
    if (has(['cloud://baidu', 'pan.baidu', '百度网盘'])) CloudKind.baidu,
    if (has(['cloud://tianyi', 'cloud.189', '天翼'])) CloudKind.tianyi,
    if (has(['cloud://pikpak', 'pikpak'])) CloudKind.pikpak,
    if (has(['cloud://ali', 'aliyundrive', '阿里云盘'])) CloudKind.ali,
    if (has(['cloud://pan123', '123pan', '123云盘'])) CloudKind.pan123,
    if (has(['cloud://xunlei', 'xunlei.com', '迅雷'])) CloudKind.xunlei,
    if (has(['cloud://yidong', 'yun.139', '移动云盘'])) CloudKind.yidong,
  ];
  return kinds.where(CloudDrives.loggedIn).toList();
}

/// 删除订阅的统一入口（概览菜单/左滑、点播源列表菜单/左滑
/// 共用）：弹二次确认写清连带清理，确认后走级联删除并清
/// 站点缓存。取消返回 null，什么都不删。
Future<SubscriptionCleanupReport?> confirmAndDeleteSubscription(
    BuildContext context, Subscription sub) async {
  final sites = await TvBox.cachedSites(sub.url) ?? const <Site>[];
  final cloudKinds = cloudKindsReferencedBy(sub, sites);
  if (!context.mounted) return null;
  final ok = await confirmDelete(
    context,
    title: '删除订阅',
    content: '删除「${sub.name}」？将一并清理：站点偏好、搜索勾选、'
        '分组成员、检测结果、插件登记，以及该订阅源的变量/Cookie/账号'
        '${sites.isEmpty ? '（未缓存站点列表，只能清订阅本身那份配置）' : ''}'
        '${cloudKinds.isEmpty ? '' : '；并退出${cloudKinds.map((k) => k.label).join('、')}登录（网盘登录是全局一份，退出后资源库里也要重新登录）'}'
        '。之后需重新添加。',
  );
  if (!ok) return null;
  final report = await Store.deleteSubscriptionCascade(sub,
      sites: sites, cloudKinds: cloudKinds);
  await TvBox.invalidateCache(sub.url);
  for (final site in sites) {
    await SiteCache.invalidateSite(site);
  }
  return report;
}

/// 删除订阅内单个源的统一入口（左滑/菜单共用）：二次确认
/// 写清语义——源来自订阅，删除是记入已删名单，刷新订阅
/// 不会回来；同时清它的分组引用/搜索勾选/检测结果。
/// 取消返回 false。
Future<bool> confirmAndDeleteSite(
    BuildContext context, Subscription sub, Site site,
    {String displayName = ''}) async {
  final name = displayName.isEmpty ? site.name : displayName;
  final ok = await confirmDelete(
    context,
    title: '删除源',
    content: '删除「$name」？它来自订阅「${sub.name}」，删除后记入'
        '已删名单，刷新订阅也不会回来；它的分组引用、搜索勾选、'
        '检测结果一并清掉。想恢复只能删掉整个订阅后重新添加。',
  );
  if (!ok) return false;
  await Store.deleteSite(sub.url, site);
  await SiteCache.invalidateSite(site);
  return true;
}

class SourceOverviewSection extends StatefulWidget {
  /// 数据变化（开启/关闭/删除/刷新）后通知宿主页刷新自己的列表。
  final VoidCallback? onChanged;

  /// 资料库卡片点击（资源库/直播/媒体源/网盘的实际跳转由宿主
  /// 页决定）；为 null 时直接跳对应页，不弹提示。
  final void Function(String section)? onOpenLibrary;

  const SourceOverviewSection({super.key, this.onChanged, this.onOpenLibrary});

  @override
  State<SourceOverviewSection> createState() => _SourceOverviewSectionState();
}

class _OverviewData {
  List<Subscription> subs = [];
  int liveCount = 0;
  int embyCount = 0;
  Map<String, int> mediaCounts = {};
  int cloudLoggedIn = 0;
  int cloudExpired = 0;
  Map<String, int> siteCounts = {};
  Map<String, SubUpdateStatus> statuses = {};
  Map<String, int> recent = {};
  List<SourceGroup> groups = [];
  List<GroupMember> members = [];

  /// 统一分组计数（订阅/直播/媒体源/单源引用/旧单字段全计入，
  /// 与下方订阅文件夹行同一口径，见 Store.loadGroupCounts）。
  Map<String, int> groupCounts = {};
  int checkedOk = 0;
  int checkedTotal = 0;

  int get enabledSubs => subs.where((s) => s.enabled).length;
  int get disabledSubs => subs.length - enabledSubs;
  int get knownSiteTotal => siteCounts.values.fold(0, (a, b) => a + b);
  int get uncountedSubs =>
      subs.where((s) => !siteCounts.containsKey(s.url)).length;
  int get failedSubs => subs
      .where((s) => statuses[s.url] != null && !statuses[s.url]!.ok)
      .length;

  /// 横滑栏顺序：最近用过的在前（新到旧），没用过的置顶优先、
  /// 其余保持订阅原序。加载时算好，build 不重排（任务8）。
  List<Subscription> orderedSubs() {
    final idx = List.generate(subs.length, (i) => i);
    idx.sort((a, b) {
      final ra = recent[subs[a].url] ?? 0;
      final rb = recent[subs[b].url] ?? 0;
      if (ra != rb) return rb.compareTo(ra);
      final pa = subs[a].pinned ? 0 : 1;
      final pb = subs[b].pinned ? 0 : 1;
      return pa != pb ? pa - pb : a - b;
    });
    return [for (final i in idx) subs[i]];
  }
}

class _SourceOverviewSectionState extends State<SourceOverviewSection> {
  _OverviewData _data = _OverviewData();
  List<Subscription> _ordered = [];
  bool _loading = true;
  bool _refreshingAll = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final d = _OverviewData();
    try {
      d.subs = await Store.loadSubscriptions();
    } catch (_) {}
    try {
      d.liveCount = (await Store.loadLiveSources()).length;
    } catch (_) {}
    try {
      d.embyCount = (await Store.loadEmbyServers()).length;
    } catch (_) {}
    for (final (key, label) in const [
      ('media_sources_music', '音乐'),
      ('media_sources_comic', '漫画'),
      ('media_sources_novel', '小说'),
      ('media_sources_audiobook', '听书'),
    ]) {
      try {
        d.mediaCounts[label] = (await Store.loadJsonList(key)).length;
      } catch (_) {
        d.mediaCounts[label] = 0;
      }
    }
    try {
      await CloudDrives.load();
      d.cloudLoggedIn =
          CloudKind.values.where(CloudDrives.loggedIn).length;
      d.cloudExpired =
          CloudKind.values.where(CloudDrives.authExpired).length;
    } catch (_) {}
    try {
      d.siteCounts = await Store.loadSubSiteCounts();
      d.statuses = await Store.loadSubStatuses();
      d.recent = await Store.loadSubRecentUsed();
      d.groups = await Store.loadGroups();
      d.members = await Store.loadGroupMembers();
      d.groupCounts = await Store.loadGroupCounts();
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('source_check_results');
      if (raw != null && raw.isNotEmpty) {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        d.checkedTotal = j.length;
        d.checkedOk = j.values
            .where((v) => v is Map && v['s'] == 'ok')
            .length;
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _data = d;
      _ordered = d.orderedSubs();
      _loading = false;
    });
  }

  void _changed() {
    widget.onChanged?.call();
    _load();
  }

  void _toast(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  String _subSubtitle(Subscription sub) {
    if (!sub.enabled) return '已关闭';
    final st = _data.statuses[sub.url];
    if (st != null && !st.ok) {
      return st.siteCount == 0 ? '无可用源' : '更新失败';
    }
    final n = _data.siteCounts[sub.url];
    if (n != null) return '$n 个源';
    return '源数未统计';
  }

  String _subReason(Subscription sub) {
    if (!sub.enabled) {
      return '这个订阅已关闭（禁用），不会参与搜索和首页选源。开启后即可打开。';
    }
    final st = _data.statuses[sub.url];
    if (st != null && !st.ok) {
      return st.error.isEmpty
          ? '上次更新失败，原因未记录。点「刷新」重新拉取。'
          : '上次更新失败：${st.error}';
    }
    return '';
  }

  /// 点订阅进源列表：缓存秒进、后台不抢；无缓存现拉，
  /// 成功/无源/失败都写更新状态，失败说明原因并给刷新。
  Future<void> _openSubscription(Subscription sub,
      {bool forceFresh = false}) async {
    if (!sub.enabled) {
      await _showDisabledDialog(sub);
      return;
    }
    await Store.touchSubscription(sub.url);
    if (!forceFresh) {
      final cached = await TvBox.cachedSites(sub.url);
      if (!mounted) return;
      if (cached != null && cached.isNotEmpty) {
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => _OverviewSiteListPage(
                sub: sub, sites: cached, onChanged: _changed),
          ),
        );
        _load();
        return;
      }
    }
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      final sites = await TvBox.fetchSites(sub.url, forceRefresh: true);
      await Store.saveSubStatus(SubUpdateStatus(
        url: sub.url,
        ok: sites.isNotEmpty,
        error: sites.isEmpty
            ? '订阅里没有可用站点（链接内容为空、格式不对，'
                '或站点已被订阅作者移除）'
            : '',
        atMs: DateTime.now().millisecondsSinceEpoch,
        siteCount: sites.length,
      ));
      if (!mounted) return;
      Navigator.pop(context);
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => _OverviewSiteListPage(
              sub: sub, sites: sites, onChanged: _changed),
        ),
      );
      _load();
    } catch (e) {
      final msg = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      await Store.saveSubStatus(SubUpdateStatus(
        url: sub.url,
        ok: false,
        error: msg,
        atMs: DateTime.now().millisecondsSinceEpoch,
      ));
      if (!mounted) return;
      Navigator.pop(context);
      _load();
      await _showFailedDialog(sub, msg);
    }
  }

  Future<void> _showDisabledDialog(Subscription sub) async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('「${sub.name}」已关闭'),
        content: Text(_subReason(sub)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, 'enable'),
              child: const Text('只开启')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, 'open'),
              child: const Text('开启并打开')),
        ],
      ),
    );
    if (action == null || !mounted) return;
    final enabled = await _setEnabled(sub, true);
    if (action == 'open' && enabled != null && mounted) {
      await _openSubscription(enabled);
    }
  }

  Future<void> _showFailedDialog(Subscription sub, String msg) async {
    final retry = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('「${sub.name}」更新失败'),
        content: Text('原因：$msg\n\n'
            '常见情况：订阅链接失效/被墙、源站临时故障、本地文件丢失。'
            '可以刷新重试，或稍后再试。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('知道了')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('刷新重试')),
        ],
      ),
    );
    if (retry == true && mounted) {
      await _openSubscription(sub, forceFresh: true);
    }
  }

  Future<Subscription?> _setEnabled(Subscription sub, bool enabled) async {
    final subs = await Store.loadSubscriptions();
    final i = subs.indexWhere((s) => s.url == sub.url);
    if (i < 0) return null;
    subs[i] = subs[i].copyWith(enabled: enabled);
    await Store.saveSubscriptions(subs);
    _changed();
    _toast(enabled ? '已开启「${sub.name}」' : '已关闭「${sub.name}」');
    return subs[i];
  }

  /// 刷新单个订阅（不进源列表）：更新状态与源数。
  Future<bool> _refreshSubscription(Subscription sub,
      {bool quiet = false}) async {
    try {
      final sites = await TvBox.fetchSites(sub.url, forceRefresh: true);
      await Store.saveSubStatus(SubUpdateStatus(
        url: sub.url,
        ok: sites.isNotEmpty,
        error: sites.isEmpty ? '订阅里没有可用站点' : '',
        atMs: DateTime.now().millisecondsSinceEpoch,
        siteCount: sites.length,
      ));
      if (!quiet) {
        _toast(sites.isEmpty
            ? '「${sub.name}」刷新完成，但里面没有可用站点'
            : '「${sub.name}」已更新，${sites.length} 个源');
      }
      return sites.isNotEmpty;
    } catch (e) {
      final msg = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      await Store.saveSubStatus(SubUpdateStatus(
        url: sub.url,
        ok: false,
        error: msg,
        atMs: DateTime.now().millisecondsSinceEpoch,
      ));
      if (!quiet) _toast('「${sub.name}」更新失败：$msg');
      return false;
    }
  }

  Future<void> _refreshAll() async {
    if (_refreshingAll) return;
    final targets = _data.subs.where((s) => s.enabled).toList();
    if (targets.isEmpty) {
      _toast('没有已开启的订阅可刷新');
      return;
    }
    setState(() => _refreshingAll = true);
    var ok = 0;
    // 4 路并发，不一次打爆全部订阅源站。
    for (var i = 0; i < targets.length; i += 4) {
      final chunk = targets.skip(i).take(4);
      final results = await Future.wait(
          chunk.map((s) => _refreshSubscription(s, quiet: true)));
      ok += results.where((r) => r).length;
    }
    if (!mounted) return;
    setState(() => _refreshingAll = false);
    _changed();
    _toast('全部更新完成：$ok/${targets.length} 个订阅可用'
        '${ok < targets.length ? '，失败的已在卡片上标明原因' : ''}');
  }

  Future<void> _deleteSubscription(Subscription sub) async {
    final report = await confirmAndDeleteSubscription(context, sub);
    if (report == null || !mounted) return;
    _changed();
    _toast('已删除「${sub.name}」（清理：${report.summary}）');
  }

  /// 订阅菜单：返回 Future，动作真正做完才完成，
  /// 全部/已关闭列表 await 后刷新，不留已删订阅的残影。
  Future<void> _subMenu(Subscription sub) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => OptionSheetBody(title: sub.name, children: [
        OptionTile(
          icon: Icons.open_in_new,
          title: sub.enabled ? '打开源列表' : '开启并打开',
          subtitle:
              _subReason(sub).isEmpty ? _subSubtitle(sub) : _subReason(sub),
          onTap: () => Navigator.pop(ctx, 'open'),
        ),
        if (sub.enabled)
          OptionTile(
            icon: Icons.refresh,
            title: '刷新订阅',
            subtitle: '重新拉取，更新源数与状态',
            onTap: () => Navigator.pop(ctx, 'refresh'),
          ),
        OptionTile(
          icon: sub.enabled
              ? Icons.toggle_off_outlined
              : Icons.toggle_on_outlined,
          title: sub.enabled ? '关闭订阅' : '开启订阅',
          onTap: () => Navigator.pop(ctx, 'toggle'),
        ),
        OptionTile(
          icon: Icons.delete_outline,
          title: '删除订阅',
          subtitle: '连同源变量/Cookie/相关网盘授权一并清理',
          destructive: true,
          onTap: () => Navigator.pop(ctx, 'delete'),
        ),
      ]),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'open':
        await _openSubscription(sub);
      case 'refresh':
        await _refreshSubscription(sub);
        _changed();
      case 'toggle':
        await _setEnabled(sub, !sub.enabled);
      case 'delete':
        await _deleteSubscription(sub);
    }
  }

  void _openAll({bool closedOnly = false}) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _AllSubscriptionsPage(
          closedOnly: closedOnly,
          onOpen: _openSubscription,
          onMenu: _subMenu,
          onSetEnabled: _setEnabled,
          subtitleOf: _subSubtitle,
          onChanged: _changed,
        ),
      ),
    ).then((_) => _load());
  }

  Future<void> _createGroup() async {
    final name = await askGroupName(context, title: '新建分组');
    if (name == null || name.isEmpty || !mounted) return;
    final created = await Store.addGroup(name);
    if (!mounted) return;
    _toast(created ? '已新建分组「$name」' : '分组「$name」已存在');
    await _load();
    _changed();
  }

  void _openGroup(SourceGroup group) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _GroupPlaylistPage(group: group, onChanged: _changed),
      ),
    ).then((_) => _load());
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_loading) {
      // 预留与加载完成接近的高度（汇总卡+横滑栏+分组+资料库
      // 网格，网格按宽算三行）：旧占位只有约84高，数据回来
      // 撑到约750，用户正上滑时下方内容被顶走、页面跳位。
      return LayoutBuilder(builder: (ctx, c) {
        final cellW = (c.maxWidth - 20) / 3;
        final gridH = cellW / 1.15 * 3 + 20;
        return SizedBox(
          height: 478 + gridH,
          child: const Padding(
            padding: EdgeInsets.only(top: 24),
            child: Align(
              alignment: Alignment.topCenter,
              child: CircularProgressIndicator(),
            ),
          ),
        );
      });
    }
    final d = _data;
    final rail = _ordered.take(8).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ---- 顶部汇总卡（真实数据）----
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(children: [
            Row(children: [
              _stat(cs, '${d.subs.length}', '订阅',
                  '开启 ${d.enabledSubs} · 关闭 ${d.disabledSubs}'),
              _stat(
                  cs,
                  d.knownSiteTotal > 0 ? '${d.knownSiteTotal}' : '未统计',
                  '源总数',
                  d.uncountedSubs > 0
                      ? '${d.uncountedSubs} 个订阅未统计'
                      : '全部订阅已统计'),
              _stat(
                  cs,
                  d.checkedTotal > 0
                      ? '${d.checkedOk}/${d.checkedTotal}'
                      : '未检测',
                  '检测可用',
                  d.checkedTotal > 0 ? '上次检测结果' : '进订阅点检测'),
            ]),
            const SizedBox(height: 12),
            Row(children: [
              _stat(cs, '${d.failedSubs}', '更新失败',
                  d.failedSubs > 0 ? '点卡片看原因' : '无失败订阅',
                  alert: d.failedSubs > 0),
              _stat(cs, '${d.liveCount}', '直播列表', 'M3U / TXT'),
              _stat(cs, '${d.embyCount}', '资源库服务器', 'Emby / Jellyfin'),
            ]),
          ]),
        ),
        const SizedBox(height: 16),
        // ---- 横滑订阅栏：最近用过 8 个在前 + 查看全部 + 已关闭 ----
        Row(children: [
          const Text('订阅',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(width: 8),
          Text('最近用过的在前',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          const Spacer(),
          TextButton.icon(
            onPressed: _refreshingAll ? null : _refreshAll,
            icon: _refreshingAll
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 18),
            label: const Text('全部更新'),
          ),
        ]),
        const SizedBox(height: 8),
        if (d.subs.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text('还没有订阅，点右上角 + 添加',
                style: TextStyle(color: cs.onSurfaceVariant)),
          )
        else
          SizedBox(
            height: 112,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              // 懒加载：订阅再多也只建可见卡片（任务8）。
              itemCount: rail.length + 2,
              itemBuilder: (ctx, i) {
                if (i == rail.length) {
                  return _railActionCard(
                    cs,
                    icon: Icons.grid_view_rounded,
                    title: '查看全部',
                    subtitle: '共 ${d.subs.length} 个订阅',
                    onTap: () => _openAll(),
                  );
                }
                if (i == rail.length + 1) {
                  return _railActionCard(
                    cs,
                    icon: Icons.toggle_off_outlined,
                    title: '已关闭',
                    subtitle: d.disabledSubs > 0
                        ? '${d.disabledSubs} 个，可开启'
                        : '没有关闭的订阅',
                    onTap: () => _openAll(closedOnly: true),
                  );
                }
                final sub = rail[i];
                final failed = d.statuses[sub.url] != null &&
                    !d.statuses[sub.url]!.ok;
                return Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: SizedBox(
                    width: 132,
                    child: Material(
                      color: cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(18),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(18),
                        onTap: () => _openSubscription(sub),
                        onLongPress: () => _subMenu(sub),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(children: [
                                Icon(Icons.movie_filter,
                                    size: 22,
                                    color: sub.enabled
                                        ? cs.primary
                                        : cs.onSurfaceVariant),
                                const Spacer(),
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: !sub.enabled
                                        ? cs.onSurfaceVariant
                                        : failed
                                            ? cs.error
                                            : Colors.green,
                                  ),
                                ),
                              ]),
                              const SizedBox(height: 8),
                              Expanded(
                                child: Text(sub.name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: sub.enabled
                                            ? null
                                            : cs.onSurfaceVariant)),
                              ),
                              Text(_subSubtitle(sub),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 12,
                                      color: failed && sub.enabled
                                          ? cs.error
                                          : cs.onSurfaceVariant)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        const SizedBox(height: 16),
        // ---- 分组（歌单式）----
        Row(children: [
          const Text('分组',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(width: 8),
          const Spacer(),
          FilledButton.tonalIcon(
            onPressed: _createGroup,
            icon: const Icon(Icons.create_new_folder_outlined, size: 18),
            label: const Text('新建分组'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12),
            ),
          ),
        ]),
        const SizedBox(height: 8),
        if (d.groups.isEmpty)
          Text('还没有分组。点右上角「新建分组」，或进订阅源列表点源菜单「加入分组」。',
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13))
        else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final g in d.groups)
                ActionChip(
                  avatar: const Icon(Icons.folder_outlined, size: 18),
                  // 与下方订阅文件夹行同一数字：组内全部条目数
                  // （订阅/直播/媒体源/单源），不再只数单源引用。
                  label: Text('${g.name} · ${d.groupCounts[g.name] ?? 0}'),
                  onPressed: () => _openGroup(g),
                ),
              ActionChip(
                avatar: const Icon(Icons.add, size: 18),
                label: const Text('新建分组'),
                onPressed: _createGroup,
              ),
            ],
          ),
        const SizedBox(height: 16),
        // ---- 其余资料库卡片 ----
        const Text('资料库',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        GridView.count(
          crossAxisCount: 3,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 1.15,
          children: [
            _libraryCard(cs, Icons.dns_rounded, '资源库',
                '${d.embyCount} 台服务器', 'library'),
            _libraryCard(
                cs, Icons.sensors, '直播', '${d.liveCount} 个列表', 'live'),
            _libraryCard(cs, Icons.cloud_outlined, '网盘',
                d.cloudExpired > 0
                    ? '已登录 ${d.cloudLoggedIn} · 过期 ${d.cloudExpired}'
                    : '已登录 ${d.cloudLoggedIn} 个',
                'cloud',
                alert: d.cloudExpired > 0),
            for (final e in d.mediaCounts.entries)
              _libraryCard(
                  cs,
                  switch (e.key) {
                    '音乐' => Icons.music_note,
                    '漫画' => Icons.menu_book,
                    '小说' => Icons.book,
                    _ => Icons.headphones,
                  },
                  e.key,
                  '${e.value} 个源',
                  e.key),
          ],
        ),
      ],
    );
  }

  Widget _stat(ColorScheme cs, String value, String label, String sub,
      {bool alert = false}) {
    return Expanded(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: alert ? cs.error : null)),
        Text(label,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
        Text(sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
      ]),
    );
  }

  Widget _railActionCard(ColorScheme cs,
      {required IconData icon,
      required String title,
      required String subtitle,
      required VoidCallback onTap}) {
    return Padding(
      padding: const EdgeInsets.only(right: 10),
      child: SizedBox(
        width: 112,
        child: Material(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, size: 22, color: cs.primary),
                  const Spacer(),
                  Text(title,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.w700)),
                  Text(subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12, color: cs.onSurfaceVariant)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 资料库卡直接跳对应页（2026-12-21：点了不要提示，直接跳转）。
  /// 资源库/网盘都进资源库页（网盘卡就在该页上方）；
  /// 直播进直播列表页；音乐/漫画/小说进对应媒体主页；听书进听书页。
  void _openLibrarySection(String section) {
    final page = switch (section) {
      'library' || 'cloud' => const EmbyPage(),
      'live' => const _OverviewLiveListPage(),
      '音乐' => const MediaHomePage(kind: MediaKind.music),
      '漫画' => const MediaHomePage(kind: MediaKind.comic),
      '小说' => const MediaHomePage(kind: MediaKind.novel),
      '听书' => const AudiobookPage(),
      _ => null,
    };
    if (page == null) return;
    Navigator.push(context, MaterialPageRoute(builder: (_) => page))
        .then((_) => _load());
  }

  Widget _libraryCard(ColorScheme cs, IconData icon, String title,
      String subtitle, String section,
      {bool alert = false}) {
    return Material(
      color: cs.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () {
          if (widget.onOpenLibrary != null) {
            widget.onOpenLibrary!(section);
          } else {
            _openLibrarySection(section);
          }
        },
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 24, color: alert ? cs.error : cs.primary),
              const Spacer(),
              Text(title,
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w700)),
              Text(subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 12,
                      color: alert ? cs.error : cs.onSurfaceVariant)),
            ],
          ),
        ),
      ),
    );
  }
}

/// 概览独立页（设置入口用；点播源页嵌入 section 后此页可保留）。
class SourceOverviewPage extends StatelessWidget {
  const SourceOverviewPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('点播源概览')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: const [SourceOverviewSection()],
      ),
    );
  }
}

/// 直播列表页（资料库「直播」卡直达）：点列表进直播页。
class _OverviewLiveListPage extends StatefulWidget {
  const _OverviewLiveListPage();

  @override
  State<_OverviewLiveListPage> createState() => _OverviewLiveListPageState();
}

class _OverviewLiveListPageState extends State<_OverviewLiveListPage> {
  List<Subscription> _lives = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    Store.loadLiveSources().then((lives) {
      if (!mounted) return;
      setState(() {
        _lives = lives;
        _loading = false;
      });
    }).catchError((_) {
      if (mounted) setState(() => _loading = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('直播')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _lives.isEmpty
              ? Center(
                  child: Text('还没有直播列表，回点播源页添加',
                      style: TextStyle(color: cs.onSurfaceVariant)))
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  itemCount: _lives.length,
                  itemBuilder: (ctx, i) {
                    final live = _lives[i];
                    return SwipeDelete(
                      key: ValueKey('live-${live.url}'),
                      borderRadius: 12,
                      margin: const EdgeInsets.only(bottom: 8),
                      onDelete: () async {
                        final ok = await confirmDelete(ctx,
                            title: '删除直播源',
                            content:
                                '删除「${live.name}」？该直播源将从列表移除，之后需重新添加。');
                        if (!ok) return;
                        final lives = await Store.loadLiveSources()
                          ..removeWhere((x) => x.url == live.url);
                        await Store.saveLiveSources(lives);
                        if (mounted) setState(() => _lives = lives);
                      },
                      child: Card(
                        margin: EdgeInsets.zero,
                        child: ListTile(
                        leading: Icon(Icons.sensors,
                            color: live.enabled
                                ? cs.primary
                                : cs.onSurfaceVariant),
                        title: Text(live.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(live.enabled ? '直播列表' : '已关闭'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: live.enabled
                            ? () => Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          LivePage(source: live)),
                                )
                            : null,
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

/// 查看全部 / 已关闭订阅列表（懒加载）。
class _AllSubscriptionsPage extends StatefulWidget {
  final bool closedOnly;
  final Future<void> Function(Subscription) onOpen;
  final Future<void> Function(Subscription) onMenu;
  final Future<Subscription?> Function(Subscription, bool) onSetEnabled;
  final String Function(Subscription) subtitleOf;
  final VoidCallback? onChanged;
  const _AllSubscriptionsPage({
    required this.closedOnly,
    required this.onOpen,
    required this.onMenu,
    required this.onSetEnabled,
    required this.subtitleOf,
    this.onChanged,
  });

  @override
  State<_AllSubscriptionsPage> createState() => _AllSubscriptionsPageState();
}

class _AllSubscriptionsPageState extends State<_AllSubscriptionsPage> {
  List<Subscription> _subs = [];
  Map<String, int> _recent = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final subs = await Store.loadSubscriptions();
    final recent = await Store.loadSubRecentUsed();
    final list = widget.closedOnly
        ? subs.where((s) => !s.enabled).toList()
        : [...subs];
    list.sort((a, b) {
      final ra = recent[a.url] ?? 0;
      final rb = recent[b.url] ?? 0;
      if (ra != rb) return rb.compareTo(ra);
      return (a.pinned ? 0 : 1).compareTo(b.pinned ? 0 : 1);
    });
    if (!mounted) return;
    setState(() {
      _subs = list;
      _recent = recent;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.closedOnly ? '已关闭的订阅' : '全部订阅')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _subs.isEmpty
              ? Center(
                  child: Text(
                      widget.closedOnly ? '没有关闭的订阅' : '还没有订阅',
                      style: TextStyle(color: cs.onSurfaceVariant)))
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  itemCount: _subs.length,
                  itemBuilder: (ctx, i) {
                    final sub = _subs[i];
                    final used = (_recent[sub.url] ?? 0) > 0;
                    return SwipeDelete(
                      key: ValueKey('sub-${sub.url}'),
                      borderRadius: 12,
                      margin: const EdgeInsets.only(bottom: 8),
                      onDelete: () async {
                        final report =
                            await confirmAndDeleteSubscription(ctx, sub);
                        if (report == null) return;
                        widget.onChanged?.call();
                        await _load();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                  content: Text(
                                      '已删除「${sub.name}」（清理：${report.summary}）')));
                        }
                      },
                      child: Card(
                        margin: EdgeInsets.zero,
                        child: ListTile(
                        leading: Icon(Icons.movie_filter,
                            color: sub.enabled
                                ? cs.primary
                                : cs.onSurfaceVariant),
                        title: Text(sub.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            '${widget.subtitleOf(sub)}${used ? ' · 最近用过' : ''}${SourceTimes.label(sub.addedAtMs, sub.updatedAtMs).isEmpty ? '' : ' · ${SourceTimes.label(sub.addedAtMs, sub.updatedAtMs)}'}'
                            '${sub.group.isEmpty ? '' : ' · ${sub.group}'}'),
                        trailing: widget.closedOnly
                            ? FilledButton(
                                onPressed: () async {
                                  await widget.onSetEnabled(sub, true);
                                  _load();
                                },
                                child: const Text('开启'),
                              )
                            : IconButton(
                                icon: const Icon(Icons.more_vert),
                                onPressed: () async {
                                  await widget.onMenu(sub);
                                  _load();
                                },
                              ),
                        onTap: () async {
                          await widget.onOpen(sub);
                          _load();
                        },
                        onLongPress: () async {
                          await widget.onMenu(sub);
                          _load();
                        },
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

/// 分组页：同名分组全 app 一个实体，这里列全组内全部条目——
/// 订阅、直播、媒体源（条目 group 字段）+ 单源引用
/// （source_group_members）+ 旧单字段站点偏好 group，
/// 与概览 chip 计数（Store.loadGroupCounts）同一口径，
/// 列表条数与 chip 数字一致。移出分组不删源本身。
class _GroupPlaylistPage extends StatefulWidget {
  final SourceGroup group;
  final VoidCallback? onChanged;
  const _GroupPlaylistPage({required this.group, this.onChanged});

  @override
  State<_GroupPlaylistPage> createState() => _GroupPlaylistPageState();
}

class _GroupPlaylistPageState extends State<_GroupPlaylistPage> {
  List<Subscription> _subs = [];
  List<Subscription> _lives = [];
  List<MediaSourceEntry> _media = [];
  List<GroupMember> _members = [];

  /// 旧单字段分组（站点偏好 group）的成员：直接从偏好键
  /// subUrl|siteKey|api 解析，不依赖订阅缓存，
  /// 与单源引用同一源去重。
  List<GroupMember> _legacy = [];
  Map<String, Subscription> _subsByUrl = {};
  bool _loading = true;

  String get _name => widget.group.name;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final subs = await Store.loadSubscriptions();
    final lives = await Store.loadLiveSources();
    final media = <MediaSourceEntry>[];
    for (final kind in MediaKind.values) {
      media.addAll((await MediaSources.load(kind))
          .where((e) => e.group == _name));
    }
    final members = (await Store.loadGroupMembers())
        .where((m) => m.group == _name)
        .toList();
    final prefs = await Store.loadSitePrefs();
    final legacy = <GroupMember>[];
    final seen = {
      for (final m in members) '${m.subUrl}|${m.siteKey}|${m.api}'
    };
    for (final e in prefs.entries) {
      if (e.value.group != _name) continue;
      final parts = e.key.split('|');
      if (parts.length < 3) continue;
      final api = parts.last;
      final siteKey = parts[parts.length - 2];
      final subUrl = parts.sublist(0, parts.length - 2).join('|');
      if (!seen.add('$subUrl|$siteKey|$api')) continue;
      legacy.add(GroupMember(
          group: _name,
          subUrl: subUrl,
          siteKey: siteKey,
          api: api,
          name: e.value.name));
    }
    if (!mounted) return;
    setState(() {
      _subs = subs.where((s) => s.group == _name).toList();
      _lives = lives.where((s) => s.group == _name).toList();
      _media = media;
      _members = members;
      _legacy = legacy;
      _subsByUrl = {for (final s in subs) s.url: s};
      _loading = false;
    });
  }

  int get _total =>
      _subs.length + _lives.length + _media.length + _members.length +
      _legacy.length;

  void _afterChange(String msg) {
    widget.onChanged?.call();
    _toast(msg);
    _load();
  }

  Future<void> _openSub(Subscription sub) async {
    if (!sub.enabled) {
      _toast('订阅「${sub.name}」已关闭，先开启再打开');
      return;
    }
    await Store.touchSubscription(sub.url);
    var sites = await TvBox.cachedSites(sub.url);
    sites ??= await TvBox.fetchSites(sub.url).catchError((_) => <Site>[]);
    if (!mounted) return;
    if (sites.isEmpty) {
      _toast('订阅「${sub.name}」暂时拉不到源，稍后再试');
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => _OverviewSiteListPage(
              sub: sub, sites: sites!, onChanged: widget.onChanged)),
    );
    _load();
  }

  Future<void> _removeSub(Subscription sub, {required bool live}) async {
    if (live) {
      final lives = await Store.loadLiveSources();
      await Store.saveLiveSources([
        for (final s in lives) s.url == sub.url ? s.copyWith(group: '') : s
      ]);
    } else {
      final subs = await Store.loadSubscriptions();
      await Store.saveSubscriptions([
        for (final s in subs) s.url == sub.url ? s.copyWith(group: '') : s
      ]);
    }
    _afterChange('已移出分组，${live ? '直播' : '订阅'}本身不受影响');
  }

  Future<void> _removeMedia(MediaSourceEntry entry) async {
    final list = await MediaSources.load(entry.kind);
    await MediaSources.save(entry.kind, [
      for (final e in list)
        e.origin == entry.origin && e.name == entry.name
            ? e.copyWith(group: '')
            : e
    ]);
    _afterChange('已移出分组，源本身不受影响');
  }

  Future<void> _openMember(GroupMember m) async {
    final sub = _subsByUrl[m.subUrl];
    if (sub == null) {
      _toast('原订阅已删除，这个分组引用已失效，可移出分组');
      return;
    }
    if (!sub.enabled) {
      _toast('原订阅「${sub.name}」已关闭，先开启订阅再打开');
      return;
    }
    var sites = await TvBox.cachedSites(sub.url);
    sites ??= await TvBox.fetchSites(sub.url).catchError((_) => <Site>[]);
    if (!mounted) return;
    Site? site;
    for (final s in sites) {
      if (s.key == m.siteKey && s.api == m.api) site = s;
    }
    site ??= sites.where((s) => s.api == m.api).firstOrNull;
    if (site == null) {
      _toast('这个源已不在原订阅里（订阅更新可能移除了它），可移出分组');
      return;
    }
    await Store.touchSubscription(sub.url);
    if (!mounted) return;
    await Navigator.push(
        context, MaterialPageRoute(builder: (_) => SitePage(site: site!)));
  }

  Future<void> _removeMember(GroupMember m, {required bool legacy}) async {
    if (legacy) {
      final prefs = await Store.loadSitePrefs();
      final key = '${m.subUrl}|${m.siteKey}|${m.api}';
      final cur = prefs[key];
      if (cur != null) {
        await Store.saveSitePref(key, (
          pinned: cur.pinned,
          enabled: cur.enabled,
          name: cur.name,
          remark: cur.remark,
          group: '',
        ));
      }
    } else {
      await Store.removeGroupMember(m);
    }
    _afterChange('已移出分组，原订阅里的源不受影响');
  }

  void _toast(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Widget _row({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    required VoidCallback onRemove,
  }) {
    return Card(
      child: ListTile(
        leading: Icon(icon),
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: IconButton(
          icon: const Icon(Icons.playlist_remove),
          tooltip: '移出分组',
          onPressed: onRemove,
        ),
        onTap: onTap,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(_name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(
                  '共 $_total 项：加入本分组的订阅、直播、媒体源和单个源都在这里，'
                  '源仍留在各自的原处；移出分组不会删源。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
              Expanded(
                child: _total == 0
                    ? Center(
                        child: Text('这个分组还没有内容\n把订阅或源加入分组后会显示在这里',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: cs.onSurfaceVariant)))
                    : ListView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                        children: [
                          for (final sub in _subs)
                            _row(
                              icon: Icons.movie_filter_outlined,
                              title: sub.name,
                              subtitle:
                                  '订阅${sub.enabled ? '' : '（已关闭）'}${SourceTimes.label(sub.addedAtMs, sub.updatedAtMs).isEmpty ? '' : ' · ${SourceTimes.label(sub.addedAtMs, sub.updatedAtMs)}'}',
                              onTap: () => _openSub(sub),
                              onRemove: () => _removeSub(sub, live: false),
                            ),
                          for (final live in _lives)
                            _row(
                              icon: Icons.sensors,
                              title: live.name,
                              subtitle:
                                  '直播${live.enabled ? '' : '（已关闭）'}${SourceTimes.label(live.addedAtMs, live.updatedAtMs).isEmpty ? '' : ' · ${SourceTimes.label(live.addedAtMs, live.updatedAtMs)}'}',
                              onTap: () => Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          LivePage(source: live))),
                              onRemove: () => _removeSub(live, live: true),
                            ),
                          for (final e in _media)
                            _row(
                              icon: switch (e.kind) {
                                MediaKind.music => Icons.music_note,
                                MediaKind.comic => Icons.menu_book,
                                MediaKind.novel => Icons.book,
                                MediaKind.audiobook => Icons.headphones,
                              },
                              title: e.name,
                              subtitle:
                                  '${e.kind.label}源${e.enabled ? '' : '（已关闭）'}${SourceTimes.label(e.addedAtMs, e.updatedAtMs).isEmpty ? '' : ' · ${SourceTimes.label(e.addedAtMs, e.updatedAtMs)}'}',
                              onTap: () {
                                if (!e.enabled) {
                                  _toast('这个源已关闭，先开启再打开');
                                  return;
                                }
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) =>
                                          e.kind == MediaKind.audiobook
                                              ? AudiobookPage(initialEntry: e)
                                              : e.isRepo
                                                  ? RepoSourceListPage(
                                                      kind: e.kind, entry: e)
                                                  : MediaHomePage(
                                                      kind: e.kind,
                                                      initialEntry: e,
                                                      onlyEntry: e)),
                                );
                              },
                              onRemove: () => _removeMedia(e),
                            ),
                          for (final m in _members)
                            _memberRow(m, legacy: false),
                          for (final m in _legacy)
                            _memberRow(m, legacy: true),
                        ],
                      ),
              ),
            ]),
    );
  }

  Widget _memberRow(GroupMember m, {required bool legacy}) {
    final sub = _subsByUrl[m.subUrl];
    return _row(
      icon: Icons.queue_music,
      title: m.name.isEmpty ? m.siteKey : m.name,
      subtitle: sub == null
          ? '原订阅已删除'
          : '来自订阅「${sub.name}」${sub.enabled ? '' : '（已关闭）'}',
      onTap: () => _openMember(m),
      onRemove: () => _removeMember(m, legacy: legacy),
    );
  }
}

/// 订阅内源列表（概览点订阅进入）：全部源都在这里，
/// 加入分组只是加引用，不从本列表消失（歌单式）。
class _OverviewSiteListPage extends StatefulWidget {
  final Subscription sub;
  final List<Site> sites;
  final VoidCallback? onChanged;
  const _OverviewSiteListPage(
      {required this.sub, required this.sites, this.onChanged});

  @override
  State<_OverviewSiteListPage> createState() => _OverviewSiteListPageState();
}

class _OverviewSiteListPageState extends State<_OverviewSiteListPage> {
  late List<Site> _sites = widget.sites;
  Map<String, ({bool pinned, bool enabled, String name, String remark, String group})>
      _prefs = {};
  List<GroupMember> _members = [];
  List<int> _order = [];
  bool _refreshing = false;
  String _error = '';

  ({bool pinned, bool enabled, String name, String remark, String group})
      _pref(Site site) =>
          _prefs[Store.sitePrefKey(widget.sub.url, site)] ??
          (pinned: false, enabled: true, name: '', remark: '', group: '');

  @override
  void initState() {
    super.initState();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await Store.loadSitePrefs();
    final members = (await Store.loadGroupMembers())
        .where((m) => m.subUrl == widget.sub.url)
        .toList();
    if (!mounted) return;
    setState(() {
      _prefs = prefs;
      _members = members;
      _recomputeOrder();
    });
  }

  /// 顺序在数据变化时算一次，itemBuilder 只取下标（任务8）。
  void _recomputeOrder() {
    final idx = List.generate(_sites.length, (i) => i);
    int rank(int i) {
      final p = _pref(_sites[i]);
      return !p.enabled ? 2 : (p.pinned ? 0 : 1);
    }

    idx.sort((a, b) {
      final d = rank(a) - rank(b);
      return d != 0 ? d : a - b;
    });
    _order = idx;
  }

  List<String> _groupsOf(Site site) {
    final groups = <String>{
      for (final m in _members)
        if (m.siteKey == site.key && m.api == site.api) m.group,
      if (_pref(site).group.isNotEmpty) _pref(site).group,
    };
    return groups.toList()..sort();
  }

  String _typeLabel(Site site) => switch (site.type) {
        0 || 1 => 'CMS 源',
        3 => '爬虫源',
        4 => '远程源',
        5 || 6 || 7 => '插件源',
        8 => 'Rex 模块',
        9 => 'Emby/Jellyfin',
        10 => 'AList',
        11 => 'RSS',
        13 => '网页源',
        14 => '哔哩哔哩',
        15 => '抖音',
        16 => '红果',
        17 => 'JS 插件源',
        _ => '源',
      };

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _error = '';
    });
    try {
      final sites = await TvBox.fetchSites(widget.sub.url, forceRefresh: true);
      await Store.saveSubStatus(SubUpdateStatus(
        url: widget.sub.url,
        ok: sites.isNotEmpty,
        error: sites.isEmpty
            ? '订阅里没有可用站点（链接内容为空、格式不对，'
                '或站点已被订阅作者移除）'
            : '',
        atMs: DateTime.now().millisecondsSinceEpoch,
        siteCount: sites.length,
      ));
      if (!mounted) return;
      setState(() {
        _sites = sites;
        _recomputeOrder();
      });
      widget.onChanged?.call();
    } catch (e) {
      final msg = '$e'.replaceFirst(RegExp(r'^Exception:\s*'), '');
      await Store.saveSubStatus(SubUpdateStatus(
        url: widget.sub.url,
        ok: false,
        error: msg,
        atMs: DateTime.now().millisecondsSinceEpoch,
      ));
      if (mounted) setState(() => _error = msg);
      widget.onChanged?.call();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _toggleSite(Site site, bool enabled) async {
    final cur = _pref(site);
    final next = (
      pinned: cur.pinned,
      enabled: enabled,
      name: cur.name,
      remark: cur.remark,
      group: cur.group,
    );
    final key = Store.sitePrefKey(widget.sub.url, site);
    setState(() {
      _prefs = {..._prefs, key: next};
      _recomputeOrder();
    });
    await Store.saveSitePref(key, next);
  }

  Future<void> _addToGroup(Site site) async {
    final picked = await pickGroup(context);
    if (picked == null || picked.isEmpty || !mounted) return;
    final added = await Store.addGroupMember(GroupMember(
      group: picked,
      subUrl: widget.sub.url,
      siteKey: site.key,
      api: site.api,
      name: _pref(site).name.isEmpty ? site.name : _pref(site).name,
    ));
    await _loadPrefs();
    widget.onChanged?.call();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(added
            ? '已加入分组「$picked」，源仍留在这个订阅里'
            : '已经在分组「$picked」里了')));
  }

  Future<void> _deleteSite(Site site) async {
    final deleted = await confirmAndDeleteSite(context, widget.sub, site,
        displayName: _pref(site).name);
    if (!deleted || !mounted) return;
    setState(() {
      _sites = _sites.where((x) => x != site).toList();
      _recomputeOrder();
    });
    await _loadPrefs();
    // 站点数缓存同步减一，概览/点播源计数立即对上。
    await Store.saveSubSiteCount(widget.sub.url, _sites.length);
    widget.onChanged?.call();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已删除源「${site.name}」，刷新订阅不会回来')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.sub.name),
        actions: [
          IconButton(
            icon: _refreshing
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
            tooltip: '刷新订阅',
            onPressed: _refreshing ? null : _refresh,
          ),
        ],
      ),
      body: _sites.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.inbox_outlined,
                      size: 44, color: cs.onSurfaceVariant),
                  const SizedBox(height: 12),
                  const Text('这个订阅里没有可用源',
                      style:
                          TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 8),
                  Text(
                    _error.isNotEmpty
                        ? '更新失败：$_error'
                        : '原因可能是：链接内容为空、格式不对，'
                            '或站点已被订阅作者移除。刷新可重新拉取。',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _refreshing ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                    label: const Text('刷新'),
                  ),
                ]),
              ),
            )
          : Column(children: [
              if (_error.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.errorContainer,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Text('刷新失败：$_error（下面仍是上次的源列表）',
                      style: TextStyle(color: cs.onErrorContainer)),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Row(children: [
                  Text('共 ${_sites.length} 个源',
                      style: const TextStyle(fontWeight: FontWeight.w700)),

                ]),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  itemCount: _order.length,
                  itemBuilder: (ctx, pos) {
                    final site = _sites[_order[pos]];
                    final pref = _pref(site);
                    final groups = _groupsOf(site);
                    return SwipeDelete(
                      key: ValueKey('site-${site.key}|${site.api}'),
                      borderRadius: 12,
                      margin: const EdgeInsets.only(bottom: 8),
                      onDelete: () => _deleteSite(site),
                      child: Card(
                        margin: EdgeInsets.zero,
                        child: ListTile(
                        leading: Icon(
                          pref.pinned
                              ? Icons.push_pin
                              : Icons.movie_outlined,
                          color: pref.enabled
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                        title: Text(
                            pref.name.isEmpty ? site.name : pref.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: pref.enabled
                                    ? null
                                    : cs.onSurfaceVariant)),
                        subtitle: Text(
                          [
                            _typeLabel(site),
                            if (!pref.enabled) '已禁用',
                            if (groups.isNotEmpty)
                              '分组：${groups.join('、')}',
                            if (pref.remark.isNotEmpty) pref.remark,
                          ].join(' · '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          Switch(
                            value: pref.enabled,
                            onChanged: (v) => _toggleSite(site, v),
                          ),
                          PopupMenuButton<String>(
                            onSelected: (v) {
                              if (v == 'group') _addToGroup(site);
                              if (v == 'toggle') {
                                _toggleSite(site, !pref.enabled);
                              }
                              if (v == 'delete') _deleteSite(site);
                            },
                            itemBuilder: (_) => [
                              const PopupMenuItem(
                                  value: 'group',
                                  child: Text('加入分组')),
                              PopupMenuItem(
                                  value: 'toggle',
                                  child: Text(pref.enabled ? '禁用' : '启用')),
                              const PopupMenuItem(
                                  value: 'delete', child: Text('删除源')),
                            ],
                          ),
                        ]),
                        onTap: () async {
                          if (!pref.enabled) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content: Text('这个源已禁用，打开右侧开关启用')));
                            return;
                          }
                          await Store.touchSubscription(widget.sub.url);
                          if (!context.mounted) return;
                          await Navigator.push(
                            context,
                            MaterialPageRoute(
                                builder: (_) => SitePage(site: site)),
                          );
                        },
                        ),
                      ),
                    );
                  },
                ),
              ),
            ]),
    );
  }
}
