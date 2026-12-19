import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/track_calendar.dart';
import '../services/tvbox.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/responsive.dart';
import 'detail_page.dart';

/// 参考 Rex App 的片库功能：待看 / 追剧日历 / 观影统计。
/// 数据全在本机（收藏/待看/历史）；追剧播出表有 TMDB Key
/// 时用 TMDB，无 Key 用源更新时间近似推算并标注（见
/// services/track_calendar.dart）。提醒为 App 内横幅，
/// 真·系统本地通知待插件（见《追剧提醒注入说明.md》）。

Widget _poster(BuildContext context, String pic, {String badge = ''}) {
  return Stack(
    fit: StackFit.expand,
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: pic.isEmpty
            ? Container(
                color: Colors.white10, child: const Icon(Icons.movie))
            : CoverImage(
                url: pic,
                width: double.infinity,
                fit: BoxFit.cover,
                placeholder: Container(
                    color: Colors.white10,
                    width: double.infinity,
                    child: const Icon(Icons.movie)),
              ),
      ),
      if (badge.isNotEmpty)
        Positioned(
          top: 6,
          right: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.redAccent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(badge,
                style: const TextStyle(color: Colors.white, fontSize: 11)),
          ),
        ),
    ],
  );
}

void _openFav(BuildContext context, Favorite f) {
  Navigator.push(
    context,
    MaterialPageRoute(
        builder: (_) => DetailPage(site: f.site, vod: f.toVod())),
  );
}

const _weekdayLabels = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

String _md(DateTime d) => '${d.month}月${d.day}日';

/// 追剧提醒横幅（已挂主框架顶部：启动/回前台自动查
/// 一次到期提醒，无到期时高度为 0）。
class TrackReminderBanner extends StatefulWidget {
  const TrackReminderBanner({super.key});
  @override
  State<TrackReminderBanner> createState() => _TrackReminderBannerState();
}

class _TrackReminderBannerState extends State<TrackReminderBanner>
    with WidgetsBindingObserver {
  List<Favorite> _favs = [];
  List<DueReminder> _due = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final favs = await Store.loadFavorites();
    final due = await TrackCalendar.dueReminders(favs);
    if (mounted) {
      setState(() {
        _favs = favs;
        _due = due;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_due.isEmpty) return const SizedBox.shrink();
    return _dueCard(
      context,
      _due,
      onTapItem: (d) async {
        await TrackCalendar.markSeen([d.id]);
        if (!mounted) return;
        setState(() => _due = _due.where((e) => e.id != d.id).toList());
        for (final f in _favs) {
          if (f.key == d.favKey) {
            _openFav(context, f);
            break;
          }
        }
      },
      onDismissAll: () async {
        await TrackCalendar.markSeen([for (final d in _due) d.id]);
        if (mounted) setState(() => _due = []);
      },
    );
  }
}

Widget _dueCard(
  BuildContext context,
  List<DueReminder> due, {
  required void Function(DueReminder) onTapItem,
  required VoidCallback onDismissAll,
}) {
  final scheme = Theme.of(context).colorScheme;
  return Card(
    color: scheme.primaryContainer,
    margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.notifications_active,
                  size: 18, color: scheme.onPrimaryContainer),
              const SizedBox(width: 6),
              Text('追剧提醒（${due.length}）',
                  style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: scheme.onPrimaryContainer)),
              const Spacer(),
              TextButton(onPressed: onDismissAll, child: const Text('知道了')),
            ],
          ),
          for (final d in due)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: SizedBox(
                  width: 32, height: 44, child: _poster(context, d.pic)),
              title: Text(d.name,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(d.text),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => onTapItem(d),
            ),
        ],
      ),
    ),
  );
}

/// 待看清单：详情页「待看」按钮加入，点开进详情，长按移除。
class WatchlistPage extends StatefulWidget {
  const WatchlistPage({super.key});
  @override
  State<WatchlistPage> createState() => _WatchlistPageState();
}

class _WatchlistPageState extends State<WatchlistPage> {
  List<Favorite> _list = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await Store.loadWatchlist();
    if (mounted) {
      setState(() {
        _list = list;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('待看（${_list.length}）')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _list.isEmpty
              ? const Center(child: Text('待看清单是空的\n在影片详情页点「待看」加入'))
              : GridView.builder(
                  padding: const EdgeInsets.all(16),
                  gridDelegate:
                      SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: posterColumns(context),
                    mainAxisSpacing: 16,
                    crossAxisSpacing: 12,
                    childAspectRatio: 0.50,
                  ),
                  itemCount: _list.length,
                  itemBuilder: (ctx, i) {
                    final f = _list[i];
                    return GestureDetector(
                      onTap: () => _openFav(context, f),
                      onLongPress: () async {
                        final ok = await confirmDelete(context,
                            title: '移出待看',
                            content: '将「${f.name}」移出待看清单？',
                            confirmLabel: '移出');
                        if (!ok) return;
                        await Store.removeWatchlist(f.key);
                        await _load();
                      },
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: _poster(context, f.pic)),
                          const SizedBox(height: 6),
                          Text(f.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w600)),
                          Text(f.remarks,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant)),
                        ],
                      ),
                    );
                  },
                ),
    );
  }
}

/// 追剧：周视图播出表 + 列表（源检查更新）双形态。
/// 有 TMDB Key 用 next_episode_to_air/当季 air dates；
/// 无 Key 用源更新时间近似推算并打「近似」标。
/// 本周更新计数、完结标记、未更新展示开关、每剧提醒设置。
class FollowPage extends StatefulWidget {
  const FollowPage({super.key});
  @override
  State<FollowPage> createState() => _FollowPageState();
}

class _FollowPageState extends State<FollowPage>
    with WidgetsBindingObserver {
  List<Favorite> _list = [];
  Map<String, int> _counts = {};
  Map<String, TrackEntry> _entries = {};
  Map<String, TrackReminderSetting> _reminders = {};
  List<DueReminder> _due = [];
  bool _loading = true;
  bool _checking = false;
  bool _calendarMode = true;
  int _weekOffset = 0;
  int? _selectedDay; // 0=周一，null=整周
  bool _showNotUpdated = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回前台查一次到期提醒（App 内横幅方案）。
    if (state == AppLifecycleState.resumed) _refreshDue();
  }

  Future<void> _load() async {
    final favs = await Store.loadFavorites();
    final counts = await Store.loadFollowCounts();
    final reminders = await TrackCalendar.loadReminders();
    final showNotUpdated = await TrackCalendar.loadShowNotUpdated();
    final cached = await TrackCalendar.loadCache();
    if (!mounted) return;
    setState(() {
      _list = favs;
      _counts = counts;
      _reminders = reminders;
      _showNotUpdated = showNotUpdated;
      _entries = cached;
      _loading = false;
    });
    await _refreshDue();
    // TMDB 播出表后台刷新（12h 节流在数据层），先出缓存不白等。
    final entries = await TrackCalendar.buildEntries(favs, counts);
    if (!mounted) return;
    setState(() => _entries = {for (final e in entries) e.favKey: e});
    await _refreshDue();
  }

  Future<void> _refreshDue() async {
    if (_list.isEmpty) return;
    final due = await TrackCalendar.dueReminders(_list);
    if (mounted) setState(() => _due = due);
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    var found = 0;
    for (final f in _list) {
      try {
        final spider = await spiderForAsync(f.site);
        final d = spider != null
            ? await spider.detail(f.vodId)
            : await TvBox.detail(f.site, f.vodId);
        final total = d?.episodes.fold<int>(
                0, (sum, line) => sum + line.$2.length) ??
            0;
        if (total <= 0) continue;
        final known = _counts[f.key] ?? 0;
        final fresh = known > 0 && total > known ? total - known : 0;
        if (fresh > 0) found++;
        _counts[f.key] = total;
        // 更新时间落盘：无 Key 时近似推算靠它。
        await TrackCalendar.recordCheck(f, total, fresh);
      } catch (_) {
        // 单个源失效不阻断其余检查
      }
      if (mounted) setState(() {});
    }
    await Store.saveFollowCounts(_counts);
    final entries =
        await TrackCalendar.buildEntries(_list, _counts, forceTmdb: true);
    if (!mounted) return;
    setState(() {
      _entries = {for (final e in entries) e.favKey: e};
      _checking = false;
    });
    await _refreshDue();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(found > 0 ? '$found 部有新集' : '检查完成，暂无新集')));
  }

  TrackEntry _entryOf(Favorite f) =>
      _entries[f.key] ??
      TrackEntry(
          favKey: f.key,
          name: f.name,
          pic: f.pic,
          remarks: f.remarks,
          totalEps: _counts[f.key] ?? 0);

  Future<void> _editReminder(Favorite f) async {
    var setting = _reminders[f.key] ?? const TrackReminderSetting();
    final saved = await showModalBottomSheet<TrackReminderSetting>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('提醒 · ${f.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(ctx).textTheme.titleMedium),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final m in TrackReminderMode.values)
                      ChoiceChip(
                        label: Text(m.label),
                        selected: setting.mode == m,
                        onSelected: (_) =>
                            setSheet(() => setting = setting.copyWith(mode: m)),
                      ),
                  ],
                ),
                if (setting.mode == TrackReminderMode.before ||
                    setting.mode == TrackReminderMode.after) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final m in const [10, 60, 180, 1440])
                        ChoiceChip(
                          label: Text(m < 60
                              ? '$m 分钟'
                              : m < 1440
                                  ? '${m ~/ 60} 小时'
                                  : '1 天'),
                          selected: setting.offsetMinutes == m,
                          onSelected: (_) => setSheet(() =>
                              setting = setting.copyWith(offsetMinutes: m)),
                        ),
                    ],
                  ),
                ],
                if (setting.mode == TrackReminderMode.fixed) ...[
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.schedule),
                    label: Text(
                        '播出日 ${setting.fixedHour.toString().padLeft(2, '0')}:${setting.fixedMinute.toString().padLeft(2, '0')}'),
                    onPressed: () async {
                      final t = await showTimePicker(
                        context: ctx,
                        initialTime: TimeOfDay(
                            hour: setting.fixedHour,
                            minute: setting.fixedMinute),
                      );
                      if (t != null) {
                        setSheet(() => setting = setting.copyWith(
                            fixedHour: t.hour, fixedMinute: t.minute));
                      }
                    },
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  '提醒在打开 App / 回到前台时以横幅出现；'
                  '系统通知栏真推送待本地通知插件接入后开启。'
                  '无 TMDB Key 时按源更新时间近似推算播出日。',
                  style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton(
                        onPressed: () => Navigator.pop(ctx, setting),
                        child: const Text('保存'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (saved == null) return;
    await TrackCalendar.saveReminder(f.key, saved);
    final reminders = await TrackCalendar.loadReminders();
    if (!mounted) return;
    setState(() => _reminders = reminders);
    await _refreshDue();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('追剧'),
        actions: [
          IconButton(
            tooltip: _calendarMode ? '列表' : '日历',
            icon: Icon(_calendarMode ? Icons.view_list : Icons.calendar_month),
            onPressed: () =>
                setState(() => _calendarMode = !_calendarMode),
          ),
          TextButton.icon(
            onPressed: _checking || _list.isEmpty ? null : _check,
            icon: _checking
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.update),
            label: const Text('检查更新'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _list.isEmpty
              ? const Center(child: Text('还没有收藏的剧\n收藏后这里看播出日历'))
              : Column(
                  children: [
                    if (_due.isNotEmpty)
                      _dueCard(
                        context,
                        _due,
                        onTapItem: (d) async {
                          await TrackCalendar.markSeen([d.id]);
                          if (!mounted) return;
                          setState(() => _due =
                              _due.where((e) => e.id != d.id).toList());
                          for (final f in _list) {
                            if (f.key == d.favKey) {
                              _openFav(context, f);
                              break;
                            }
                          }
                        },
                        onDismissAll: () async {
                          await TrackCalendar.markSeen(
                              [for (final d in _due) d.id]);
                          if (mounted) setState(() => _due = []);
                        },
                      ),
                    Expanded(
                      child: _calendarMode
                          ? _calendarView(context)
                          : _listView(context),
                    ),
                  ],
                ),
    );
  }

  Widget _chips(BuildContext context, TrackEntry e) {
    final scheme = Theme.of(context).colorScheme;
    Widget chip(String label, Color bg, Color fg) => Container(
          margin: const EdgeInsets.only(left: 6),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration:
              BoxDecoration(color: bg, borderRadius: BorderRadius.circular(8)),
          child: Text(label, style: TextStyle(color: fg, fontSize: 11)),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (e.newEps > 0) chip('新集 +${e.newEps}', Colors.redAccent, Colors.white),
        if (e.finished)
          chip('完结', scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
        if (e.isApprox)
          chip('近似', scheme.secondaryContainer, scheme.onSecondaryContainer),
      ],
    );
  }

  Widget _reminderButton(Favorite f) {
    final on =
        (_reminders[f.key]?.mode ?? TrackReminderMode.off) !=
            TrackReminderMode.off;
    return IconButton(
      tooltip: _reminders[f.key]?.summary ?? '设置提醒',
      icon: Icon(on ? Icons.notifications_active : Icons.notifications_none,
          size: 20),
      onPressed: () => _editReminder(f),
    );
  }

  Widget _row(BuildContext context, Favorite f, String subtitle) {
    final e = _entryOf(f);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading:
            SizedBox(width: 44, height: 60, child: _poster(context, f.pic)),
        title: Row(
          children: [
            Expanded(
              child: Text(f.name,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            _chips(context, e),
          ],
        ),
        subtitle: Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
        trailing: _reminderButton(f),
        onTap: () => _openFav(context, f),
      ),
    );
  }

  Widget _listView(BuildContext context) {
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: _list.length,
      itemBuilder: (ctx, i) {
        final f = _list[i];
        final e = _entryOf(f);
        final next = e.nextAir;
        final parts = <String>[
          if (e.totalEps > 0) '共 ${e.totalEps} 集' else '未检查（点右上角检查更新）',
          if (e.finished) '已完结',
          if (next != null)
            '${next.approx ? '预计' : '下一集'} ${_md(next.date)}'
                '${next.epLabel.isEmpty ? '' : ' ${next.epLabel}'}',
          if ((_reminders[f.key]?.mode ?? TrackReminderMode.off) !=
              TrackReminderMode.off)
            _reminders[f.key]!.summary,
        ];
        return _row(context, f, parts.join(' · '));
      },
    );
  }

  Widget _calendarView(BuildContext context) {
    final now = DateTime.now();
    final thisMonday = TrackCalendar.mondayOf(now);
    final monday = thisMonday.add(Duration(days: 7 * _weekOffset));
    final entries = [for (final f in _list) _entryOf(f)];
    final byKey = {for (final f in _list) f.key: f};

    final weekUpdated =
        entries.where((e) => e.updatedInWeek(thisMonday)).length;
    final finishedCount = entries.where((e) => e.finished).length;
    final tmdbCount = entries.where((e) => e.source == 'tmdb').length;
    final approxCount = entries.where((e) => e.isApprox).length;
    final noDateCount =
        entries.where((e) => !e.hasDate && !e.finished).length;

    // 本周播出展开到天：(日期, 条目, 该集)
    final byDay = <int, List<(TrackEntry, TrackAir)>>{};
    for (final e in entries) {
      for (final air in e.airs) {
        final diff = DateTime(air.date.year, air.date.month, air.date.day)
            .difference(monday)
            .inDays;
        if (diff >= 0 && diff < 7) {
          byDay.putIfAbsent(diff, () => []).add((e, air));
        }
      }
    }
    for (final v in byDay.values) {
      v.sort((a, b) => a.$1.name.compareTo(b.$1.name));
    }
    final notUpdated = entries
        .where((e) => !e.finished && !e.updatedInWeek(monday))
        .toList();
    final finished = entries.where((e) => e.finished).toList();
    final scheme = Theme.of(context).colorScheme;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('本周更新 $weekUpdated 部 · 完结 $finishedCount 部',
                    style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                  tmdbCount > 0
                      ? '播出表：TMDB $tmdbCount 部'
                          '${approxCount > 0 ? ' · 近似推算 $approxCount 部' : ''}'
                          '${noDateCount > 0 ? ' · 无日期 $noDateCount 部' : ''}'
                      : '未用 TMDB 播出表：按源更新时间近似推算'
                          '（设置里填 TMDB Key 后显示真实播出日）',
                  style: TextStyle(
                      fontSize: 12, color: scheme.onSurfaceVariant),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('显示未更新剧集'),
                  value: _showNotUpdated,
                  onChanged: (v) async {
                    setState(() => _showNotUpdated = v);
                    await TrackCalendar.saveShowNotUpdated(v);
                  },
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            IconButton(
              icon: const Icon(Icons.chevron_left),
              onPressed: () => setState(() {
                _weekOffset--;
                _selectedDay = null;
              }),
            ),
            Expanded(
              child: Text(
                _weekOffset == 0
                    ? '本周 ${_md(monday)} 起'
                    : '${_md(monday)} 起一周',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            if (_weekOffset != 0)
              TextButton(
                onPressed: () => setState(() {
                  _weekOffset = 0;
                  _selectedDay = null;
                }),
                child: const Text('回本周'),
              ),
            IconButton(
              icon: const Icon(Icons.chevron_right),
              onPressed: () => setState(() {
                _weekOffset++;
                _selectedDay = null;
              }),
            ),
          ],
        ),
        Row(
          children: [
            for (var d = 0; d < 7; d++)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: ChoiceChip(
                    labelPadding: EdgeInsets.zero,
                    label: SizedBox(
                      width: double.infinity,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_weekdayLabels[d],
                              style: const TextStyle(fontSize: 11)),
                          Text('${monday.add(Duration(days: d)).day}',
                              style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: monday
                                              .add(Duration(days: d))
                                              .day ==
                                          now.day &&
                                      _weekOffset == 0
                                      ? FontWeight.bold
                                      : FontWeight.normal)),
                          Text(
                              (byDay[d]?.isNotEmpty ?? false)
                                  ? '${byDay[d]!.length} 部'
                                  : '·',
                              style: const TextStyle(fontSize: 10)),
                        ],
                      ),
                    ),
                    selected: _selectedDay == d,
                    onSelected: (sel) =>
                        setState(() => _selectedDay = sel ? d : null),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        for (var d = 0; d < 7; d++)
          if (_selectedDay == null || _selectedDay == d) ...[
            if ((byDay[d] ?? const []).isNotEmpty) ...[
              Text(
                  '${_weekdayLabels[d]} ${_md(monday.add(Duration(days: d)))}',
                  style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 6),
              for (final (e, air) in byDay[d]!)
                if (byKey[e.favKey] != null)
                  _row(
                    context,
                    byKey[e.favKey]!,
                    '${air.epLabel.isEmpty ? '新一集' : air.epLabel}'
                    '${air.approx ? ' · 近似推算（按上次源更新）' : ' · TMDB 播出表'}'
                    '${e.totalEps > 0 ? ' · 共 ${e.totalEps} 集' : ''}',
                  ),
              const SizedBox(height: 8),
            ] else if (_selectedDay == d)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Center(child: Text('这天没有播出/预计更新')),
              ),
          ],
        if (_selectedDay == null && byDay.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(
                child: Text('这一周没有播出安排\n点右上角「检查更新」刷新源与播出表')),
          ),
        if (_showNotUpdated && notUpdated.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('未更新（${notUpdated.length}）',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          for (final e in notUpdated)
            if (byKey[e.favKey] != null)
              _row(
                context,
                byKey[e.favKey]!,
                e.lastCheckedMs > 0
                    ? '本周无更新${e.totalEps > 0 ? ' · 共 ${e.totalEps} 集' : ''}'
                    : '未检查（点右上角检查更新）',
              ),
        ],
        if (finished.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('已完结（${finished.length}）',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          for (final e in finished)
            if (byKey[e.favKey] != null)
              _row(
                context,
                byKey[e.favKey]!,
                '已完结${e.finishedBy == 'tmdb' ? '（TMDB）' : e.finishedBy == 'remarks' ? '（源标注）' : ''}'
                '${e.totalEps > 0 ? ' · 共 ${e.totalEps} 集' : ''}',
              ),
        ],
      ],
    );
  }
}

/// 观影统计：总时长/部数/近7天/类型走势/刷剧 TOP3/
/// 本月月历热力/类型分布/海报墙 + 分享图（截图存相册）。
/// 时长按历史 positionSec 累计（同一集多次看取最大值近似）。
/// 历史记录只有剧集/电影之分（无题材字段），类型走势
/// 按这两类画，不编题材数据。
class StatsPage extends StatefulWidget {
  const StatsPage({super.key});
  @override
  State<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends State<StatsPage> {
  List<WatchHistory> _history = [];
  bool _loading = true;
  bool _savingShare = false;
  final _shareKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    Store.loadHistory().then((h) {
      if (mounted) {
        setState(() {
          _history = h;
          _loading = false;
        });
      }
    });
  }

  bool _isSeries(WatchHistory h) =>
      h.episode.contains('集') || h.episode.contains('EP');

  DateTime _dayOf(WatchHistory h) {
    final d = DateTime.fromMillisecondsSinceEpoch(h.updatedAtMs);
    return DateTime(d.year, d.month, d.day);
  }

  /// 分享图：RepaintBoundary 截统计卡存相册（已有 gal 依赖，
  /// 零新依赖）；相册不可用（如 Windows）退到文档目录存文件。
  Future<void> _saveShareImage() async {
    if (_savingShare) return;
    setState(() => _savingShare = true);
    try {
      final boundary = _shareKey.currentContext?.findRenderObject()
          as RenderRepaintBoundary?;
      if (boundary == null) throw Exception('统计卡未就绪');
      final image = await boundary.toImage(pixelRatio: 3.0);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null || data.lengthInBytes < 1024) {
        throw Exception('截到的图片为空');
      }
      final bytes = data.buffer.asUint8List();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      var saved = '';
      try {
        if (!await Gal.hasPermission() && !await Gal.requestPermission()) {
          throw Exception('没有相册权限');
        }
        await Gal.putImageBytes(bytes, name: 'sorce_stats_$stamp');
        saved = '分享图已保存到相册，去相册里分享';
      } catch (_) {
        final docs = await getApplicationDocumentsDirectory();
        final file = File('${docs.path}/sorce_stats_$stamp.png');
        await file.writeAsBytes(bytes);
        saved = '分享图已保存到 ${file.path}';
      }
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(saved)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('生成分享图失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _savingShare = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final titles = _history.map((h) => h.title).toSet();
    final totalSec =
        _history.fold<int>(0, (sum, h) => sum + h.positionSec);
    final series = _history.where(_isSeries).length;
    final single = _history.length - series;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final daysInMonth = DateTime(now.year, now.month + 1, 0).day;
    final perDay = <int, int>{};
    for (final h in _history) {
      final d = DateTime.fromMillisecondsSinceEpoch(h.updatedAtMs);
      if (d.year == now.year && d.month == now.month) {
        perDay[d.day] = (perDay[d.day] ?? 0) + 1;
      }
    }
    final maxPerDay =
        perDay.values.isEmpty ? 1 : perDay.values.reduce((a, b) => a > b ? a : b);
    final posters = <String, String>{};
    for (final h in _history) {
      if (h.pic.isNotEmpty) posters[h.title] = h.pic;
    }

    // 近 7 天（含今天）：次数 + 时长。
    final last7 = <(DateTime, int, int)>[];
    for (var i = 6; i >= 0; i--) {
      final day = today.subtract(Duration(days: i));
      var count = 0;
      var sec = 0;
      for (final h in _history) {
        if (_dayOf(h) == day) {
          count++;
          sec += h.positionSec;
        }
      }
      last7.add((day, count, sec));
    }
    final max7 = last7.fold<int>(1, (m, e) => e.$2 > m ? e.$2 : m);
    final last7Count = last7.fold<int>(0, (s, e) => s + e.$2);
    final last7Sec = last7.fold<int>(0, (s, e) => s + e.$3);

    // 类型走势：最近 4 周每周剧集/电影次数。
    final thisMonday = TrackCalendar.mondayOf(now);
    final trend = <(String, int, int)>[];
    for (var w = 3; w >= 0; w--) {
      final start = thisMonday.subtract(Duration(days: 7 * w));
      final end = start.add(const Duration(days: 7));
      var sCount = 0;
      var mCount = 0;
      for (final h in _history) {
        final d = _dayOf(h);
        if (!d.isBefore(start) && d.isBefore(end)) {
          if (_isSeries(h)) {
            sCount++;
          } else {
            mCount++;
          }
        }
      }
      trend.add((
        w == 0 ? '本周' : w == 1 ? '上周' : '${start.month}/${start.day}',
        sCount,
        mCount,
      ));
    }
    var maxTrend = 1;
    for (final e in trend) {
      if (e.$2 > maxTrend) maxTrend = e.$2;
      if (e.$3 > maxTrend) maxTrend = e.$3;
    }

    // 刷剧 TOP3：按部聚合集数/时长/最近观看。
    final byTitle = <String, List<WatchHistory>>{};
    for (final h in _history) {
      byTitle.putIfAbsent(h.title, () => []).add(h);
    }
    final top = byTitle.entries.toList()
      ..sort((a, b) {
        final byCount = b.value.length.compareTo(a.value.length);
        if (byCount != 0) return byCount;
        final aSec = a.value.fold<int>(0, (s, h) => s + h.positionSec);
        final bSec = b.value.fold<int>(0, (s, h) => s + h.positionSec);
        return bSec.compareTo(aSec);
      });
    final top3 = top.take(3).toList();

    Widget statCard(String label, String value) => Expanded(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Text(value,
                      style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 4),
                  Text(label,
                      style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                ],
              ),
            ),
          ),
        );

    Widget sectionTitle(String text) => Padding(
          padding: const EdgeInsets.only(top: 20, bottom: 8),
          child: Text(text, style: Theme.of(context).textTheme.titleMedium),
        );

    return Scaffold(
      appBar: AppBar(
        title: const Text('观影统计'),
        actions: [
          TextButton.icon(
            onPressed: _loading || _history.isEmpty || _savingShare
                ? null
                : _saveShareImage,
            icon: _savingShare
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.ios_share),
            label: const Text('分享图'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _history.isEmpty
              ? const Center(child: Text('还没有观看记录'))
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    // 分享卡：纯文字+色块（不放网络海报，
                    // 截图时不会因图片没加载完缺图）。
                    RepaintBoundary(
                      key: _shareKey,
                      child: Container(
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(16),
                          gradient: const LinearGradient(
                            colors: [Color(0xFF1E3440), Color(0xFF2A4020)],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Sorce 观影统计',
                                style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 20,
                                    fontWeight: FontWeight.bold)),
                            Text('${now.year}年${_md(now)}',
                                style: const TextStyle(
                                    color: Colors.white70, fontSize: 12)),
                            const SizedBox(height: 16),
                            Row(
                              children: [
                                _shareStat(
                                    '${(totalSec / 3600).toStringAsFixed(1)} 小时',
                                    '累计观看'),
                                _shareStat('${titles.length} 部', '看过'),
                                _shareStat('$last7Count 次', '近 7 天'),
                              ],
                            ),
                            if (top3.isNotEmpty) ...[
                              const SizedBox(height: 14),
                              Text(
                                '刷得最多：${top3.first.key}'
                                '（${top3.first.value.length} 集/次）',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 14),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(children: [
                      statCard('观看时长', '${(totalSec / 3600).toStringAsFixed(1)} 小时'),
                      statCard('看过部数', '${titles.length} 部'),
                      statCard('本月观看', '${perDay.length} 天'),
                    ]),
                    sectionTitle(
                        '近 7 天（$last7Count 次 · ${(last7Sec / 3600).toStringAsFixed(1)} 小时）'),
                    SizedBox(
                      height: 130,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (final (day, count, sec) in last7)
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  Text(count > 0 ? '$count' : '',
                                      style: const TextStyle(fontSize: 11)),
                                  const SizedBox(height: 4),
                                  Container(
                                    margin: const EdgeInsets.symmetric(
                                        horizontal: 6),
                                    height: 72.0 * count / max7 + 2,
                                    decoration: BoxDecoration(
                                      color: day == today
                                          ? Theme.of(context)
                                              .colorScheme
                                              .primary
                                          : Theme.of(context)
                                              .colorScheme
                                              .primary
                                              .withValues(alpha: 0.45),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                      day == today
                                          ? '今天'
                                          : _weekdayLabels[day.weekday - 1]
                                              .substring(1),
                                      style: const TextStyle(fontSize: 11)),
                                  Text(
                                      sec > 0
                                          ? '${(sec / 3600).toStringAsFixed(1)}h'
                                          : '',
                                      style: TextStyle(
                                          fontSize: 10,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurfaceVariant)),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    sectionTitle('类型走势（近 4 周）'),
                    Row(
                      children: [
                        _legendDot(
                            context, Theme.of(context).colorScheme.primary),
                        const Text(' 剧集   '),
                        _legendDot(
                            context, Theme.of(context).colorScheme.secondary),
                        const Text(' 电影/单集'),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      height: 130,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (final (label, sCount, mCount) in trend)
                            Expanded(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.end,
                                    children: [
                                      _trendBar(
                                          context,
                                          sCount,
                                          maxTrend,
                                          Theme.of(context)
                                              .colorScheme
                                              .primary),
                                      const SizedBox(width: 4),
                                      _trendBar(
                                          context,
                                          mCount,
                                          maxTrend,
                                          Theme.of(context)
                                              .colorScheme
                                              .secondary),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Text(label,
                                      style: const TextStyle(fontSize: 11)),
                                  Text('$sCount / $mCount',
                                      style: TextStyle(
                                          fontSize: 10,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurfaceVariant)),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (top3.isNotEmpty) ...[
                      sectionTitle('刷剧 TOP3'),
                      for (var i = 0; i < top3.length; i++)
                        _topRow(context, i + 1, top3[i].key, top3[i].value),
                    ],
                    sectionTitle('${now.year} 年 ${now.month} 月'),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 7,
                        mainAxisSpacing: 6,
                        crossAxisSpacing: 6,
                      ),
                      itemCount: daysInMonth,
                      itemBuilder: (ctx, i) {
                        final day = i + 1;
                        final n = perDay[day] ?? 0;
                        final alpha = n == 0 ? 0.06 : 0.25 + 0.75 * n / maxPerDay;
                        return Container(
                          decoration: BoxDecoration(
                            color: Theme.of(context)
                                .colorScheme
                                .primary
                                .withValues(alpha: alpha),
                            borderRadius: BorderRadius.circular(6),
                            border: day == now.day
                                ? Border.all(
                                    color:
                                        Theme.of(context).colorScheme.primary)
                                : null,
                          ),
                          alignment: Alignment.center,
                          child: Text('$day',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: n == 0
                                      ? Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant
                                      : Colors.white)),
                        );
                      },
                    ),
                    sectionTitle('类型分布'),
                    _distRow(context, '剧集', series, _history.length),
                    _distRow(context, '电影/单集', single, _history.length),
                    sectionTitle('海报墙'),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: posterColumns(context),
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 0.7,
                      ),
                      itemCount: posters.length,
                      itemBuilder: (ctx, i) =>
                          _poster(context, posters.values.elementAt(i)),
                    ),
                  ],
                ),
    );
  }

  Widget _shareStat(String value, String label) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold)),
            Text(label,
                style: const TextStyle(color: Colors.white70, fontSize: 12)),
          ],
        ),
      );

  Widget _legendDot(BuildContext context, Color color) => Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );

  Widget _trendBar(BuildContext context, int n, int max, Color color) =>
      Container(
        width: 18,
        height: 76.0 * n / max + 2,
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(5),
        ),
      );

  Widget _topRow(
      BuildContext context, int rank, String title, List<WatchHistory> items) {
    final sec = items.fold<int>(0, (s, h) => s + h.positionSec);
    final lastMs =
        items.fold<int>(0, (m, h) => h.updatedAtMs > m ? h.updatedAtMs : m);
    final last = DateTime.fromMillisecondsSinceEpoch(lastMs);
    final pic = items.map((h) => h.pic).firstWhere((p) => p.isNotEmpty,
        orElse: () => '');
    const medals = [Color(0xFFFFC107), Color(0xFFB0BEC5), Color(0xFFBCAAA4)];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 14,
              backgroundColor: medals[rank - 1],
              child: Text('$rank',
                  style: const TextStyle(
                      color: Colors.black87, fontWeight: FontWeight.bold)),
            ),
            const SizedBox(width: 10),
            SizedBox(width: 40, height: 56, child: _poster(context, pic)),
          ],
        ),
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text('${items.length} 集/次 · '
            '${(sec / 3600).toStringAsFixed(1)} 小时 · 最近 ${_md(last)}'),
      ),
    );
  }

  Widget _distRow(BuildContext context, String label, int n, int total) {
    final ratio = total == 0 ? 0.0 : n / total;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(width: 72, child: Text(label)),
          Expanded(
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 10,
              borderRadius: BorderRadius.circular(5),
            ),
          ),
          const SizedBox(width: 8),
          Text('$n 次'),
        ],
      ),
    );
  }
}
