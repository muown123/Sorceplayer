import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../screens/group_picker.dart';
import '../screens/site_page.dart';
import '../widgets/confirm_delete.dart';
import 'cloud_drives.dart';
import 'site_cache.dart';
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
class SourceOverviewSection extends StatefulWidget {
  /// 数据变化（开启/关闭/删除/刷新）后通知宿主页刷新自己的列表。
  final VoidCallback? onChanged;

  /// 资料库卡片点击（资源库/直播/媒体源/网盘的实际跳转由宿主
  /// 页决定）；为 null 时只展示计数并提示入口位置。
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

  /// 该订阅引用到的、且本机已登录的网盘（删订阅时一并清授权）。
  List<CloudKind> _cloudKindsOf(Subscription sub, List<Site> sites) {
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

  Future<void> _deleteSubscription(Subscription sub) async {
    final sites = await TvBox.cachedSites(sub.url) ?? const <Site>[];
    final cloudKinds = _cloudKindsOf(sub, sites);
    if (!mounted) return;
    final ok = await confirmDelete(
      context,
      title: '删除订阅',
      content: '删除「${sub.name}」？将一并清理：站点偏好、搜索勾选、'
          '分组成员、检测结果、插件登记，以及该订阅源的变量/Cookie/账号'
          '${sites.isEmpty ? '（未缓存站点列表，只能清订阅本身那份配置）' : ''}'
          '${cloudKinds.isEmpty ? '' : '；并退出${cloudKinds.map((k) => k.label).join('、')}登录（网盘登录是全局一份，退出后资源库里也要重新登录）'}'
          '。之后需重新添加。',
    );
    if (!ok || !mounted) return;
    final report = await Store.deleteSubscriptionCascade(sub,
        sites: sites, cloudKinds: cloudKinds);
    await TvBox.invalidateCache(sub.url);
    for (final site in sites) {
      await SiteCache.invalidateSite(site);
    }
    _changed();
    _toast('已删除「${sub.name}」（清理：${report.summary}）');
  }

  /// 订阅菜单：返回 Future，动作真正做完才完成，
  /// 全部/已关闭列表 await 后刷新，不留已删订阅的残影。
  Future<void> _subMenu(Subscription sub) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text(sub.name,
                style: const TextStyle(fontWeight: FontWeight.w700)),
            subtitle: Text(_subReason(sub).isEmpty
                ? _subSubtitle(sub)
                : _subReason(sub)),
          ),
          ListTile(
            leading: const Icon(Icons.open_in_new),
            title: Text(sub.enabled ? '打开源列表' : '开启并打开'),
            onTap: () => Navigator.pop(ctx, 'open'),
          ),
          if (sub.enabled)
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('刷新订阅'),
              subtitle: const Text('重新拉取，更新源数与状态'),
              onTap: () => Navigator.pop(ctx, 'refresh'),
            ),
          ListTile(
            leading: Icon(sub.enabled
                ? Icons.toggle_off_outlined
                : Icons.toggle_on_outlined),
            title: Text(sub.enabled ? '关闭订阅' : '开启订阅'),
            onTap: () => Navigator.pop(ctx, 'toggle'),
          ),
          ListTile(
            leading: Icon(Icons.delete_outline,
                color: Theme.of(ctx).colorScheme.error),
            title: const Text('删除订阅'),
            subtitle: const Text('连同源变量/Cookie/相关网盘授权一并清理'),
            onTap: () => Navigator.pop(ctx, 'delete'),
          ),
        ]),
      ),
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
        ),
      ),
    ).then((_) => _load());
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
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(child: CircularProgressIndicator()),
      );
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
          Expanded(
            child: Text('像歌单：加入分组后源仍留在原订阅',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
        ]),
        const SizedBox(height: 8),
        if (d.groups.isEmpty)
          Text('还没有分组。进某个订阅的源列表，点源的菜单「加入分组」即可建组。',
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13))
        else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final g in d.groups)
                ActionChip(
                  avatar: const Icon(Icons.queue_music, size: 18),
                  label: Text(
                      '${g.name} · ${d.members.where((m) => m.group == g.name).length} 个源'),
                  onPressed: () => _openGroup(g),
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
            _toast(switch (section) {
              'library' => '资源库在底栏「资源库」页',
              'cloud' => '网盘在资源库页上方，点对应网盘进入',
              'live' => '直播源在点播源页「直播」分区',
              _ => '$title源在点播源页「$title」分区',
            });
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

/// 查看全部 / 已关闭订阅列表（懒加载）。
class _AllSubscriptionsPage extends StatefulWidget {
  final bool closedOnly;
  final Future<void> Function(Subscription) onOpen;
  final Future<void> Function(Subscription) onMenu;
  final Future<Subscription?> Function(Subscription, bool) onSetEnabled;
  final String Function(Subscription) subtitleOf;
  const _AllSubscriptionsPage({
    required this.closedOnly,
    required this.onOpen,
    required this.onMenu,
    required this.onSetEnabled,
    required this.subtitleOf,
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
                    return Card(
                      child: ListTile(
                        leading: Icon(Icons.movie_filter,
                            color: sub.enabled
                                ? cs.primary
                                : cs.onSurfaceVariant),
                        title: Text(sub.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            '${widget.subtitleOf(sub)}${used ? ' · 最近用过' : ''}'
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
                    );
                  },
                ),
    );
  }
}

/// 分组歌单页：成员引用列表。点成员回到原订阅里打开该源；
/// 移出分组只删引用，原订阅里的源不受影响。
class _GroupPlaylistPage extends StatefulWidget {
  final SourceGroup group;
  final VoidCallback? onChanged;
  const _GroupPlaylistPage({required this.group, this.onChanged});

  @override
  State<_GroupPlaylistPage> createState() => _GroupPlaylistPageState();
}

class _GroupPlaylistPageState extends State<_GroupPlaylistPage> {
  List<GroupMember> _members = [];

  /// 旧单字段分组（站点偏好 group）的成员：从已缓存订阅里扫出，
  /// 与歌单成员合并展示（去重）。未缓存的订阅扫不到，页内说明。
  List<GroupMember> _legacy = [];
  Map<String, Subscription> _subsByUrl = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final subs = await Store.loadSubscriptions();
    final members = (await Store.loadGroupMembers())
        .where((m) => m.group == widget.group.name)
        .toList();
    final prefs = await Store.loadSitePrefs();
    final legacy = <GroupMember>[];
    final seen = {
      for (final m in members) '${m.subUrl}|${m.siteKey}|${m.api}'
    };
    for (final sub in subs) {
      final sites = await TvBox.cachedSites(sub.url);
      if (sites == null) continue;
      for (final site in sites) {
        final pref = prefs[Store.sitePrefKey(sub.url, site)];
        if (pref?.group != widget.group.name) continue;
        final m = GroupMember(
            group: widget.group.name,
            subUrl: sub.url,
            siteKey: site.key,
            api: site.api,
            name: pref!.name.isEmpty ? site.name : pref.name);
        if (seen.add('${m.subUrl}|${m.siteKey}|${m.api}')) legacy.add(m);
      }
    }
    if (!mounted) return;
    setState(() {
      _members = members;
      _legacy = legacy;
      _subsByUrl = {for (final s in subs) s.url: s};
      _loading = false;
    });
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
    widget.onChanged?.call();
    _toast('已移出分组，原订阅里的源不受影响');
    _load();
  }

  void _toast(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final all = [..._members, ..._legacy];
    return Scaffold(
      appBar: AppBar(title: Text(widget.group.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(
                  '分组像歌单：这里是引用，源仍留在各自的原订阅里；'
                  '移出分组不会删源。旧版单字段分组的源只从已缓存的'
                  '订阅里扫出，没打开过的订阅先打开一次再看。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
              Expanded(
                child: all.isEmpty
                    ? Center(
                        child: Text('这个分组还没有源\n进订阅源列表，点源菜单「加入分组」',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: cs.onSurfaceVariant)))
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                        itemCount: all.length,
                        itemBuilder: (ctx, i) {
                          final m = all[i];
                          final legacy = i >= _members.length;
                          final sub = _subsByUrl[m.subUrl];
                          return Card(
                            child: ListTile(
                              leading: const Icon(Icons.queue_music),
                              title: Text(m.name.isEmpty ? m.siteKey : m.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis),
                              subtitle: Text(sub == null
                                  ? '原订阅已删除'
                                  : '来自订阅「${sub.name}」${sub.enabled ? '' : '（已关闭）'}'),
                              trailing: IconButton(
                                icon: const Icon(Icons.playlist_remove),
                                tooltip: '移出分组',
                                onPressed: () =>
                                    _removeMember(m, legacy: legacy),
                              ),
                              onTap: () => _openMember(m),
                            ),
                          );
                        },
                      ),
              ),
            ]),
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
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('加入分组像加歌单，源仍留在这里',
                        style: TextStyle(
                            fontSize: 12, color: cs.onSurfaceVariant)),
                  ),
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
                    return Card(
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
                            },
                            itemBuilder: (_) => [
                              const PopupMenuItem(
                                  value: 'group',
                                  child: Text('加入分组（歌单式）')),
                              PopupMenuItem(
                                  value: 'toggle',
                                  child: Text(pref.enabled ? '禁用' : '启用')),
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
                    );
                  },
                ),
              ),
            ]),
    );
  }
}
