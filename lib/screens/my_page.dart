import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import '../services/cover_image.dart';
import '../services/favorites.dart';
import '../services/store.dart';
import '../widgets/responsive.dart';
import '../widgets/clearable_search_field.dart';
import 'detail_page.dart';

/// 「我的」观影记录页（参考映匣）：日历追剧 / 观看概览 / 历史热力 /
/// 收藏 / 待看在看 / 本月观看 / 类型分布 / 播放列表，模块可开关排序。
/// 数据全部来自现有观看历史、收藏、待看与进度真实统计：
/// 历史只存每条最新断点（positionSec），时长按断点位置累计，
/// 无数据显 0，不编造。
class MyPage extends StatefulWidget {
  const MyPage({super.key});
  @override
  State<MyPage> createState() => _MyPageState();
}

class _CalEntry {
  String id, title, cover, time, genre, source;
  int weekday, season, ep, total;
  String year;
  _CalEntry({
    required this.id,
    required this.title,
    this.cover = '',
    required this.weekday,
    this.time = '20:00',
    this.season = 1,
    this.ep = 0,
    this.total = 0,
    this.year = '',
    this.genre = '',
    this.source = '',
  });
  Map<String, dynamic> toJson() => {
        'id': id, 'title': title, 'cover': cover, 'weekday': weekday,
        'time': time, 'season': season, 'ep': ep, 'total': total,
        'year': year, 'genre': genre, 'source': source,
      };
  factory _CalEntry.fromJson(Map<String, dynamic> j) => _CalEntry(
        id: '${j['id'] ?? ''}',
        title: '${j['title'] ?? ''}',
        cover: '${j['cover'] ?? ''}',
        weekday: (j['weekday'] as num?)?.toInt() ?? 1,
        time: '${j['time'] ?? '20:00'}',
        season: (j['season'] as num?)?.toInt() ?? 1,
        ep: (j['ep'] as num?)?.toInt() ?? 0,
        total: (j['total'] as num?)?.toInt() ?? 0,
        year: '${j['year'] ?? ''}',
        genre: '${j['genre'] ?? ''}',
        source: '${j['source'] ?? ''}',
      );
}

class _MyPageState extends State<MyPage> {
  static const _modulesKey = 'my_modules_v1';
  static const _calKey = 'my_calendar_v1';
  static const _playlistKey = 'my_playlists_v1';
  static const _allModules = [
    ('calendar', '日历', Icons.calendar_month_outlined),
    ('overview', '观看概览', Icons.bar_chart_outlined),
    ('history', '历史观看', Icons.history),
    ('favorites', '收藏', Icons.favorite_border),
    ('watching', '待看 / 在看', Icons.play_circle_outline),
    ('month', '本月观看', Icons.calendar_today_outlined),
    ('types', '类型分布', Icons.pie_chart_outline),
    ('playlists', '播放列表', Icons.queue_music_outlined),
  ];

  bool _loading = true;
  List<WatchHistory> _history = [];
  List<FavEntry> _favs = [];
  List<Favorite> _watchlist = [];
  List<_CalEntry> _calendar = [];
  List<Map<String, dynamic>> _playlists = [];
  List<String> _moduleOrder = [for (final m in _allModules) m.$1];
  Set<String> _moduleHidden = {};
  late int _selWeekday = DateTime.now().weekday;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final history = await Store.loadHistory();
    final favs = await Favorites.loadAll();
    final watchlist = await Store.loadWatchlist();
    // 模块顺序/开关
    try {
      final raw = prefs.getString(_modulesKey);
      if (raw != null) {
        final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
        final order = [for (final e in (j['order'] as List? ?? [])) '$e']
            .where((id) => _allModules.any((m) => m.$1 == id))
            .toList();
        for (final m in _allModules) {
          if (!order.contains(m.$1)) order.add(m.$1);
        }
        _moduleOrder = order;
        _moduleHidden = {
          for (final e in (j['hidden'] as List? ?? [])) '$e'
        };
      }
    } catch (_) {}
    try {
      final raw = prefs.getString(_calKey);
      if (raw != null) {
        _calendar = [
          for (final e in jsonDecode(raw) as List)
            if (e is Map) _CalEntry.fromJson(e.cast<String, dynamic>())
        ];
      }
    } catch (_) {}
    try {
      final raw = prefs.getString(_playlistKey);
      if (raw != null) {
        _playlists = [
          for (final e in jsonDecode(raw) as List)
            if (e is Map) e.cast<String, dynamic>()
        ];
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _history = history;
      _favs = favs;
      _watchlist = watchlist;
      _loading = false;
    });
  }

  Future<void> _saveModules() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _modulesKey,
        jsonEncode(
            {'order': _moduleOrder, 'hidden': _moduleHidden.toList()}));
  }

  Future<void> _saveCalendar() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _calKey, jsonEncode([for (final e in _calendar) e.toJson()]));
  }

  Future<void> _savePlaylists() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_playlistKey, jsonEncode(_playlists));
  }

  // ---- 真实统计 ----
  int _secOf(WatchHistory h) =>
      h.durationSec > 0 ? math.min(h.positionSec, h.durationSec) : h.positionSec;
  bool _isSeries(WatchHistory h) => h.episode.trim().isNotEmpty;
  bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  List<WatchHistory> get _today => _history
      .where((h) => _sameDay(
          DateTime.fromMillisecondsSinceEpoch(h.updatedAtMs), DateTime.now()))
      .toList();

  double get _totalHours =>
      _history.fold<int>(0, (s, h) => s + _secOf(h)) / 3600;

  void _openFav(FavEntry f) {
    if (f.kind == 'video' && f.video != null) {
      Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) =>
                  DetailPage(site: f.video!.site, vod: f.video!.toVod())));
    }
  }

  void _openTitle(String title) {
    for (final f in _favs) {
      if (f.title.trim() == title.trim() && f.kind == 'video') {
        _openFav(f);
        return;
      }
    }
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('收藏里没有这部，无法定位源站详情')));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: centeredPadding(context, top: 8, bottom: 110),
                  children: [
                    Row(
                      children: [
                        Icon(Icons.account_circle,
                            size: 34, color: cs.onSurfaceVariant),
                        const SizedBox(width: 10),
                        const Text('默认',
                            style: TextStyle(
                                fontSize: 20, fontWeight: FontWeight.w700)),
                        const Spacer(),
                        OutlinedButton(
                            onPressed: _manageModules,
                            child: const Text('编辑')),
                      ],
                    ),
                    const SizedBox(height: 14),
                    for (final id in _moduleOrder)
                      if (!_moduleHidden.contains(id)) ...[
                        _module(id),
                        const SizedBox(height: 22),
                      ],
                    Center(
                      child: OutlinedButton.icon(
                        onPressed: _manageModules,
                        icon: const Icon(Icons.tune),
                        label: const Text('管理模块'),
                      ),
                    ),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _module(String id) => switch (id) {
        'calendar' => _calendarModule(),
        'overview' => _overviewModule(),
        'history' => _historyModule(),
        'favorites' => _favoritesModule(),
        'watching' => _watchingModule(),
        'month' => _monthModule(),
        'types' => _typesModule(),
        'playlists' => _playlistsModule(),
        _ => const SizedBox.shrink(),
      };

  Widget _card(Widget child) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(24),
      ),
      child: child,
    );
  }

  Widget _sectionTitle(String t, {String? trailing, VoidCallback? onTap}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: InkWell(
          onTap: onTap,
          child: Row(children: [
            Text(t,
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              Text(trailing,
                  style: TextStyle(
                      fontSize: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
              const Icon(Icons.chevron_right),
            ],
          ]),
        ),
      );

  Widget _cover(String url, double w, double h, {double radius = 14}) =>
      ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: url.isEmpty
            ? Container(
                width: w,
                height: h,
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: const Icon(Icons.movie_outlined),
              )
            : CoverImage(url: url, width: w, height: h, cacheWidth: 540, placeholder: const Icon(Icons.movie_outlined)),
      );

  // ---- 日历 ----
  static const _weekNames = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

  Widget _calendarModule() {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    final cs = Theme.of(context).colorScheme;
    final dayEntries =
        _calendar.where((e) => e.weekday == _selWeekday).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        for (var i = 0; i < 7; i++)
          Expanded(
            child: InkWell(
              onTap: () => setState(() => _selWeekday = i + 1),
              borderRadius: BorderRadius.circular(14),
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(
                  color: _selWeekday == i + 1
                      ? cs.surfaceContainerHighest
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(14),
                  border: _selWeekday == i + 1
                      ? Border.all(color: cs.outlineVariant)
                      : null,
                ),
                child: Column(children: [
                  Text('${monday.add(Duration(days: i)).day}',
                      style: const TextStyle(
                          fontSize: 19, fontWeight: FontWeight.w700)),
                  Text(_weekNames[i],
                      style: TextStyle(
                          fontSize: 12,
                          color: i + 1 == now.weekday
                              ? cs.error
                              : cs.onSurfaceVariant)),
                ]),
              ),
            ),
          ),
        IconButton(
          tooltip: '本周追剧日历',
          icon: const Icon(Icons.north_east),
          onPressed: () async {
            await Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) => _WeekCalendarPage(
                          entries: _calendar,
                          onChanged: (list) {
                            setState(() => _calendar = list);
                            _saveCalendar();
                          },
                          candidates: _candidates(),
                          onOpenTitle: _openTitle,
                        )));
            if (mounted) setState(() {});
          },
        ),
      ]),
      const SizedBox(height: 12),
      if (dayEntries.isEmpty)
        _card(Row(children: [
          const Expanded(child: Text('这一天还没有追剧安排')),
          TextButton(onPressed: _addCalendar, child: const Text('添加剧')),
        ]))
      else
        SizedBox(
          height: 168,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: dayEntries.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (_, i) {
              final e = dayEntries[i];
              return InkWell(
                onTap: () => _openTitle(e.title),
                child: Stack(children: [
                  _cover(e.cover, 112, 168),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(8, 18, 8, 8),
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [Colors.transparent, Colors.black87]),
                        borderRadius:
                            BorderRadius.vertical(bottom: Radius.circular(14)),
                      ),
                      child: Text(
                          '${e.title}\nS${e.season} E${e.ep} · ${e.time}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12)),
                    ),
                  ),
                ]),
              );
            },
          ),
        ),
    ]);
  }

  List<({String title, String cover, String sub, int ep, int total})>
      _candidates() {
    final seen = <String>{};
    final out =
        <({String title, String cover, String sub, int ep, int total})>[];
    int parseEp(String s) {
      final m = RegExp(r'(\d+)').firstMatch(s);
      return m == null ? 0 : int.parse(m.group(1)!);
    }

    for (final f in _favs.where((f) => f.kind == 'video')) {
      if (!seen.add(f.title.trim())) continue;
      out.add((
        title: f.title,
        cover: f.cover,
        sub: '收藏 · ${f.sourceName} ${f.subtitle}',
        ep: parseEp(f.subtitle),
        total: parseEp(f.subtitle),
      ));
    }
    for (final h in _history) {
      if (!seen.add(h.title.trim())) continue;
      out.add((
        title: h.title,
        cover: h.pic,
        sub: '历史 · ${h.sourceName} ${h.episode}',
        ep: parseEp(h.episode),
        total: 0,
      ));
    }
    return out;
  }

  Future<void> _addCalendar() async {
    final entry = await showModalBottomSheet<_CalEntry>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _AddCalendarSheet(candidates: _candidates()),
    );
    if (entry == null) return;
    setState(() {
      _calendar.removeWhere((e) => e.id == entry.id);
      _calendar.add(entry);
      _selWeekday = entry.weekday;
    });
    await _saveCalendar();
  }

  // ---- 观看概览（今日）----
  Widget _overviewModule() {
    final today = _today;
    final hours = today.fold<int>(0, (s, h) => s + _secOf(h)) / 3600;
    final movies =
        today.where((h) => h.kind == 'video' && !_isSeries(h)).length;
    final eps = today.where(_isSeries).length;
    final now = DateTime.now();
    final cs = Theme.of(context).colorScheme;
    return _card(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('今天', style: TextStyle(fontSize: 16)),
        const Spacer(),
        Text('${now.year}年${now.month}月${now.day}日',
            style: TextStyle(color: cs.onSurfaceVariant)),
      ]),
      const SizedBox(height: 14),
      _bigStat(hours.toStringAsFixed(1), '小时'),
      _bigStat('$movies', '部电影'),
      _bigStat('$eps', '集剧'),
      const SizedBox(height: 8),
      Row(children: [
        for (var i = 0; i <= 24; i += 2)
          Expanded(
            child: Column(children: [
              Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: today.any((h) =>
                              DateTime.fromMillisecondsSinceEpoch(
                                          h.updatedAtMs)
                                      .hour ~/
                                  2 ==
                              i ~/ 2)
                          ? cs.primary
                          : cs.surfaceContainerHighest)),
              if (i % 12 == 0)
                Text('${i.toString().padLeft(2, '0')}:00',
                    style: TextStyle(
                        fontSize: 11, color: cs.onSurfaceVariant)),
            ]),
          ),
      ]),
    ]));
  }

  Widget _bigStat(String v, String unit) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic, children: [
          Text(v,
              style:
                  const TextStyle(fontSize: 34, fontWeight: FontWeight.w800)),
          const SizedBox(width: 8),
          Text(unit,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ]),
      );

  // ---- 历史观看热力格（近 70 天）----
  Widget _historyModule() {
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final counts = <String, int>{};
    for (final h in _history) {
      final d = DateTime.fromMillisecondsSinceEpoch(h.updatedAtMs);
      final k = '${d.year}-${d.month}-${d.day}';
      counts[k] = (counts[k] ?? 0) + 1;
    }
    return _card(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('历史观看', style: TextStyle(fontSize: 16)),
      const SizedBox(height: 12),
      LayoutBuilder(builder: (_, c) {
        const cols = 14;
        final cell = (c.maxWidth - (cols - 1) * 6) / cols;
        return Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (var i = 69; i >= 0; i--)
              Builder(builder: (_) {
                final d = now.subtract(Duration(days: i));
                final n = counts['${d.year}-${d.month}-${d.day}'] ?? 0;
                return Tooltip(
                  message: '${d.month}月${d.day}日 · $n 条',
                  child: Container(
                    width: cell,
                    height: cell,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      color: n == 0
                          ? cs.surfaceContainerHighest
                          : cs.primary
                              .withValues(alpha: (0.25 + n * 0.2).clamp(0, 1)),
                    ),
                  ),
                );
              }),
          ],
        );
      }),
    ]));
  }

  // ---- 收藏横排 ----
  Widget _favoritesModule() {
    final favs = _favs.where((f) => f.kind == 'video').toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _sectionTitle('收藏', trailing: '${favs.length}'),
      if (favs.isEmpty)
        _card(const Text('还没有收藏'))
      else
        SizedBox(
          height: 196,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: favs.length,
            separatorBuilder: (_, __) => const SizedBox(width: 14),
            itemBuilder: (_, i) {
              final f = favs[i];
              return InkWell(
                onTap: () => _openFav(f),
                child: SizedBox(
                  width: 118,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _cover(f.cover, 118, 148),
                        const SizedBox(height: 6),
                        Text(f.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                        Text(f.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant)),
                      ]),
                ),
              );
            },
          ),
        ),
    ]);
  }

  // ---- 待看 / 在看计数卡 ----
  Widget _watchingModule() {
    final watchingTitles = <String>{};
    final watchingCovers = <String>[];
    for (final h in _history) {
      if (h.positionSec > 0 && h.progress < 0.95 &&
          watchingTitles.add(h.title.trim())) {
        if (h.pic.isNotEmpty) watchingCovers.add(h.pic);
      }
    }
    Widget countCard(int n, String label, List<String> covers) => Expanded(
          child: _card(SizedBox(
            height: 150,
            child: Stack(children: [
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('$n',
                    style: const TextStyle(
                        fontSize: 40, fontWeight: FontWeight.w800)),
                Text(label),
              ]),
              for (var i = 0; i < math.min(3, covers.length); i++)
                Positioned(
                  right: 6 + i * 26,
                  bottom: 0,
                  child: Transform.rotate(
                    angle: (i - 1) * 0.12,
                    child: _cover(covers[i], 62, 86, radius: 10),
                  ),
                ),
            ]),
          )),
        );
    return Row(children: [
      countCard(_watchlist.length, '待看',
          [for (final f in _watchlist) if (f.pic.isNotEmpty) f.pic]),
      const SizedBox(width: 14),
      countCard(watchingTitles.length, '在看', watchingCovers),
    ]);
  }

  // ---- 本月观看柱状 + TOP3 ----
  Widget _monthModule() {
    final now = DateTime.now();
    final daysInMonth = DateTime(now.year, now.month + 1, 0).day;
    final perDay = List<double>.filled(daysInMonth, 0);
    final perTitle = <String, int>{};
    var monthSec = 0, lastMonthSec = 0;
    for (final h in _history) {
      final d = DateTime.fromMillisecondsSinceEpoch(h.updatedAtMs);
      if (d.year == now.year && d.month == now.month) {
        perDay[d.day - 1] += _secOf(h) / 3600;
        monthSec += _secOf(h);
        perTitle[h.title] = (perTitle[h.title] ?? 0) + _secOf(h);
      } else if (d.year == now.year && d.month == now.month - 1 ||
          now.month == 1 && d.year == now.year - 1 && d.month == 12) {
        lastMonthSec += _secOf(h);
      }
    }
    final diff = (monthSec - lastMonthSec) / 3600;
    final maxH = math.max(1.0, perDay.fold(0.0, math.max));
    final top = perTitle.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final cs = Theme.of(context).colorScheme;
    const monthNames = [
      '一月','二月','三月','四月','五月','六月',
      '七月','八月','九月','十月','十一月','十二月'
    ];
    return _card(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('本月观看', style: TextStyle(fontSize: 16)),
        const Spacer(),
        Text(monthNames[now.month - 1]),
      ]),
      const SizedBox(height: 8),
      Row(crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic, children: [
        Text('${(monthSec / 3600).toStringAsFixed(1)} 小时',
            style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
        const SizedBox(width: 10),
        Text('${diff >= 0 ? '↑' : '↓'}${diff.abs().toStringAsFixed(1)}小时',
            style: TextStyle(color: diff >= 0 ? Colors.green : cs.error)),
      ]),
      const SizedBox(height: 6),
      Row(children: [
        Container(width: 10, height: 10,
            decoration: const BoxDecoration(
                shape: BoxShape.circle, color: Colors.amber)),
        const SizedBox(width: 6),
        const Text('剧集'),
        const SizedBox(width: 16),
        Container(width: 10, height: 10,
            decoration: BoxDecoration(
                shape: BoxShape.circle, color: cs.primary)),
        const SizedBox(width: 6),
        const Text('电影'),
      ]),
      const SizedBox(height: 14),
      SizedBox(
        height: 110,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (var i = 0; i < daysInMonth; i++)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1.5),
                  child: Container(
                    height: perDay[i] <= 0
                        ? 7
                        : math.max(10, 100 * perDay[i] / maxH),
                    decoration: BoxDecoration(
                      color: perDay[i] <= 0
                          ? cs.surfaceContainerHighest
                          : Colors.amber,
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text('${now.month}/1',
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
        Text('${now.month}/15',
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
        Text('${now.month}/$daysInMonth',
            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
      ]),
      if (top.isNotEmpty) ...[
        const SizedBox(height: 16),
        const Text('刷剧 TOP3', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        for (final e in top.take(3))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(children: [
              Expanded(
                  child: Text(e.key,
                      maxLines: 1, overflow: TextOverflow.ellipsis)),
              SizedBox(
                width: 130,
                child: LinearProgressIndicator(
                  value: top.first.value == 0
                      ? 0
                      : e.value / top.first.value,
                  minHeight: 10,
                  borderRadius: BorderRadius.circular(6),
                  color: Colors.amber,
                  backgroundColor: cs.surfaceContainerHighest,
                ),
              ),
              const SizedBox(width: 8),
              Text('${(e.value / 3600).toStringAsFixed(1)}h'),
            ]),
          ),
      ],
    ]));
  }

  // ---- 类型分布（按真实 kind/剧集电影统计）----
  Widget _typesModule() {
    final counts = <String, int>{};
    void add(String k) => counts[k] = (counts[k] ?? 0) + 1;
    final seenTitles = <String>{};
    for (final h in _history) {
      if (!seenTitles.add('${h.kind}|${h.title.trim()}')) continue;
      add(h.kind == 'live'
          ? '直播'
          : _isSeries(h)
              ? '剧集'
              : '电影');
    }
    for (final f in _favs) {
      if (f.kind != 'video') add(FavEntry.labelOf(f.kind));
    }
    final total = counts.values.fold(0, (a, b) => a + b);
    final sorted = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final colors = [
      const Color(0xFF5B5BD6), const Color(0xFF8E8EE8),
      const Color(0xFFB9B9F2), Colors.redAccent, Colors.teal,
      Colors.orange, Colors.pink,
    ];
    final movieTitles = _history
        .where((h) => h.kind == 'video' && !_isSeries(h))
        .map((h) => h.title.trim())
        .toSet()
        .length;
    final seriesTitles =
        _history.where(_isSeries).map((h) => h.title.trim()).toSet().length;
    return _card(Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('类型分布', style: TextStyle(fontSize: 16)),
          const SizedBox(height: 56),
          Text('${_totalHours.toStringAsFixed(1)}h',
              style:
                  const TextStyle(fontSize: 38, fontWeight: FontWeight.w800)),
          Text('$movieTitles 部电影 · $seriesTitles 部剧',
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ]),
      ),
      Expanded(
        child: total == 0
            ? const Text('暂无观看记录')
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                    '${sorted.first.key} ${(sorted.first.value * 100 / total).round()}%',
                    style: const TextStyle(
                        fontSize: 22, fontWeight: FontWeight.w700)),
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: Row(children: [
                    for (var i = 0; i < sorted.length; i++)
                      Expanded(
                        flex: sorted[i].value,
                        child: Container(
                            height: 14, color: colors[i % colors.length]),
                      ),
                  ]),
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < sorted.length; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(children: [
                      Container(
                          width: 16,
                          height: 16,
                          decoration: BoxDecoration(
                              color: colors[i % colors.length],
                              borderRadius: BorderRadius.circular(5))),
                      const SizedBox(width: 8),
                      Text(
                          '${sorted[i].key} ${(sorted[i].value * 100 / total).round()}%'),
                    ]),
                  ),
              ]),
      ),
    ]));
  }

  // ---- 播放列表 ----
  Widget _playlistsModule() {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        _sectionTitle('播放列表', trailing: '${_playlists.length}'),
        const Spacer(),
        IconButton(
            icon: const Icon(Icons.more_horiz), onPressed: _createPlaylist),
      ]),
      if (_playlists.isEmpty)
        _card(SizedBox(
          height: 150,
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.queue_music, size: 40),
              const SizedBox(height: 10),
              const Text('还没有播放列表'),
              TextButton(
                  onPressed: _createPlaylist, child: const Text('新建列表')),
            ]),
          ),
        ))
      else
        for (var i = 0; i < _playlists.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _card(ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.queue_music),
              title: Text('${_playlists[i]['name'] ?? ''}'),
              subtitle:
                  Text('${(_playlists[i]['items'] as List? ?? []).length} 部'),
              trailing: PopupMenuButton<String>(
                onSelected: (v) async {
                  if (v == 'add') await _addToPlaylist(i);
                  if (v == 'delete') {
                    setState(() => _playlists.removeAt(i));
                    await _savePlaylists();
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'add', child: Text('添加剧目')),
                  PopupMenuItem(value: 'delete', child: Text('删除列表')),
                ],
              ),
              onTap: () => _showPlaylist(i),
            )),
          ),
    ]);
  }

  Future<void> _createPlaylist() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('新建播放列表'),
        content: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(hintText: '列表名称')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, ctrl.text.trim()),
              child: const Text('创建')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    setState(() => _playlists.add({'name': name, 'items': []}));
    await _savePlaylists();
  }

  Future<void> _addToPlaylist(int i) async {
    final cands = _candidates();
    final picked = await showModalBottomSheet<
        ({String title, String cover, String sub, int ep, int total})>(
      context: context,
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('从收藏 / 历史添加')),
            for (final c in cands)
              ListTile(
                leading: _cover(c.cover, 40, 52, radius: 8),
                title: Text(c.title),
                subtitle: Text(c.sub, maxLines: 1),
                onTap: () => Navigator.pop(context, c),
              ),
            if (cands.isEmpty) const ListTile(title: Text('收藏和历史都是空的')),
          ],
        ),
      ),
    );
    if (picked == null) return;
    final items = (_playlists[i]['items'] as List? ?? [])
        .cast<Map<String, dynamic>>();
    if (!items.any((e) => e['title'] == picked.title)) {
      items.add({'title': picked.title, 'cover': picked.cover});
    }
    setState(() => _playlists[i]['items'] = items);
    await _savePlaylists();
  }

  void _showPlaylist(int i) {
    final items = (_playlists[i]['items'] as List? ?? [])
        .cast<Map<String, dynamic>>();
    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(title: Text('${_playlists[i]['name']}')),
          for (final e in items)
            ListTile(
              leading: _cover('${e['cover'] ?? ''}', 40, 52, radius: 8),
              title: Text('${e['title'] ?? ''}'),
              onTap: () {
                Navigator.pop(context);
                _openTitle('${e['title'] ?? ''}');
              },
            ),
          if (items.isEmpty) const ListTile(title: Text('列表是空的')),
        ]),
      ),
    );
  }

  // ---- 管理模块 ----
  Future<void> _manageModules() async {
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.72,
            child: Column(children: [
              ListTile(
                leading: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx)),
                title: const Text('管理模块',
                    style: TextStyle(fontWeight: FontWeight.w700)),
              ),
              Expanded(
                child: ReorderableListView.builder(
                  itemCount: _moduleOrder.length,
                  onReorder: (o, n) {
                    if (n > o) n--;
                    setSheet(() =>
                        _moduleOrder.insert(n, _moduleOrder.removeAt(o)));
                    setState(() {});
                    _saveModules();
                  },
                  itemBuilder: (_, i) {
                    final id = _moduleOrder[i];
                    final m = _allModules.firstWhere((e) => e.$1 == id);
                    return ListTile(
                      key: ValueKey(id),
                      leading: Icon(m.$3),
                      title: Text(m.$2),
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        Switch(
                          value: !_moduleHidden.contains(id),
                          onChanged: (v) {
                            setSheet(() => v
                                ? _moduleHidden.remove(id)
                                : _moduleHidden.add(id));
                            setState(() {});
                            _saveModules();
                          },
                        ),
                        const Icon(Icons.drag_handle),
                      ]),
                    );
                  },
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// 本周追剧日历页：按周几分组，封面/名/年份类型/季集进度/更新时间。
class _WeekCalendarPage extends StatefulWidget {
  final List<_CalEntry> entries;
  final void Function(List<_CalEntry>) onChanged;
  final List<({String title, String cover, String sub, int ep, int total})>
      candidates;
  final void Function(String) onOpenTitle;
  const _WeekCalendarPage({
    required this.entries,
    required this.onChanged,
    required this.candidates,
    required this.onOpenTitle,
  });
  @override
  State<_WeekCalendarPage> createState() => _WeekCalendarPageState();
}

class _WeekCalendarPageState extends State<_WeekCalendarPage> {
  late List<_CalEntry> _entries = List.of(widget.entries);

  Future<void> _add() async {
    final entry = await showModalBottomSheet<_CalEntry>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _AddCalendarSheet(candidates: widget.candidates),
    );
    if (entry == null) return;
    setState(() {
      _entries.removeWhere((e) => e.id == entry.id);
      _entries.add(entry);
    });
    widget.onChanged(_entries);
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    final sunday = monday.add(const Duration(days: 6));
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(
            '本周 · ${monday.month}月${monday.day}日–${sunday.month}月${sunday.day}日'),
        actions: [
          IconButton(
              tooltip: '添加剧到日历',
              icon: const Icon(Icons.add),
              onPressed: _add),
        ],
      ),
      body: ListView(
        padding: centeredPadding(context, bottom: 40),
        children: [
          for (var wd = 1; wd <= 7; wd++)
            if (_entries.any((e) => e.weekday == wd)) ...[
              Padding(
                padding: const EdgeInsets.only(top: 18, bottom: 10),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(
                    width: 64,
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(_MyPageState._weekNames[wd - 1],
                              style: const TextStyle(
                                  fontSize: 22, fontWeight: FontWeight.w800)),
                          Text(
                              '${monday.add(Duration(days: wd - 1)).month}/${monday.add(Duration(days: wd - 1)).day}',
                              style: TextStyle(color: cs.onSurfaceVariant)),
                          Text(
                              wd == now.weekday
                                  ? '今天'
                                  : wd > now.weekday
                                      ? '${wd - now.weekday}天后'
                                      : '${now.weekday - wd}天前',
                              style: TextStyle(color: cs.onSurfaceVariant)),
                        ]),
                  ),
                  Expanded(
                    child: Column(children: [
                      for (final e
                          in _entries.where((e) => e.weekday == wd))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: InkWell(
                            onTap: () => widget.onOpenTitle(e.title),
                            onLongPress: () async {
                              final ok = await showDialog<bool>(
                                context: context,
                                builder: (_) => AlertDialog(
                                  title: const Text('移出日历'),
                                  content: Text('把「${e.title}」移出追剧日历？'),
                                  actions: [
                                    TextButton(
                                        onPressed: () =>
                                            Navigator.pop(context, false),
                                        child: const Text('取消')),
                                    FilledButton(
                                        onPressed: () =>
                                            Navigator.pop(context, true),
                                        child: const Text('移出')),
                                  ],
                                ),
                              );
                              if (ok == true) {
                                setState(() => _entries.remove(e));
                                widget.onChanged(_entries);
                              }
                            },
                            child: Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Row(children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(12),
                                  child: e.cover.isEmpty
                                      ? Container(
                                          width: 72,
                                          height: 96,
                                          color:
                                              cs.surfaceContainerHighest,
                                          child:
                                              const Icon(Icons.movie_outlined))
                                      : CoverImage(
                                          url: e.cover,
                                          width: 72,
                                          height: 96,
                                          cacheWidth: 300,
                                          placeholder: const Icon(
                                              Icons.movie_outlined)),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(e.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                                fontSize: 18,
                                                fontWeight: FontWeight.w700)),
                                        Text(
                                            [e.year, e.genre, e.source]
                                                .where((s) => s.isNotEmpty)
                                                .join('  '),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                                color: cs.onSurfaceVariant)),
                                        const SizedBox(height: 14),
                                        Row(children: [
                                          Expanded(
                                            child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Text(
                                                      '第${e.season}季 集 ${e.ep}/${e.total > 0 ? e.total : '?'}'),
                                                  const SizedBox(height: 6),
                                                  LinearProgressIndicator(
                                                    value: e.total > 0
                                                        ? (e.ep / e.total)
                                                            .clamp(0, 1)
                                                        : 0,
                                                    minHeight: 5,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            4),
                                                  ),
                                                ]),
                                          ),
                                          const SizedBox(width: 12),
                                          Chip(
                                            avatar: const Icon(
                                                Icons.notifications_none,
                                                size: 16),
                                            label: Text(e.time),
                                            visualDensity:
                                                VisualDensity.compact,
                                          ),
                                        ]),
                                      ]),
                                ),
                              ]),
                            ),
                          ),
                        ),
                    ]),
                  ),
                ]),
              ),
            ],
          if (_entries.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 80),
              child: Column(children: [
                const Text('日历里还没有剧'),
                const SizedBox(height: 12),
                FilledButton(onPressed: _add, child: const Text('添加剧')),
              ]),
            ),
          const Padding(
            padding: EdgeInsets.only(top: 24),
            child: Row(children: [
              Expanded(child: Divider()),
              Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text('下周播出')),
              Expanded(child: Divider()),
            ]),
          ),
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Text('长按卡片可移出日历', textAlign: TextAlign.center),
          ),
        ],
      ),
    );
  }
}

/// 添加剧到日历：搜索收藏/历史选剧，设星期与更新时间。
class _AddCalendarSheet extends StatefulWidget {
  final List<({String title, String cover, String sub, int ep, int total})>
      candidates;
  const _AddCalendarSheet({required this.candidates});
  @override
  State<_AddCalendarSheet> createState() => _AddCalendarSheetState();
}

class _AddCalendarSheetState extends State<_AddCalendarSheet> {
  String _query = '';
  ({String title, String cover, String sub, int ep, int total})? _picked;
  int _weekday = DateTime.now().weekday;
  TimeOfDay _time = const TimeOfDay(hour: 20, minute: 0);
  final _seasonCtrl = TextEditingController(text: '1');
  final _epCtrl = TextEditingController();
  final _totalCtrl = TextEditingController();

  @override
  void dispose() {
    _seasonCtrl.dispose();
    _epCtrl.dispose();
    _totalCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final list = widget.candidates
        .where((c) =>
            _query.isEmpty || c.title.toLowerCase().contains(_query))
        .toList();
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 16,
            bottom: MediaQuery.viewInsetsOf(context).bottom + 16),
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.78,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('添加剧到日历',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            ClearableSearchField(
              decoration: const InputDecoration(
                  hintText: '搜索收藏 / 历史里的剧',
                  prefixIcon: Icon(Icons.search),
                  border: OutlineInputBorder()),
              onChanged: (v) =>
                  setState(() => _query = v.trim().toLowerCase()),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: list.isEmpty
                  ? const Center(child: Text('收藏和历史里没有这部剧'))
                  : ListView.builder(
                      itemCount: list.length,
                      itemBuilder: (_, idx) {
                        final c = list[idx];
                        final sel = _picked?.title == c.title;
                        return ListTile(
                          selected: sel,
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: c.cover.isEmpty
                                ? const SizedBox(
                                    width: 40,
                                    height: 52,
                                    child: Icon(Icons.movie_outlined))
                                : CoverImage(
                                    url: c.cover,
                                    width: 40,
                                    height: 52,
                                    cacheWidth: 200,
                                    placeholder:
                                        const Icon(Icons.movie_outlined)),
                          ),
                          title: Text(c.title),
                          subtitle: Text(c.sub, maxLines: 1),
                          trailing: sel ? const Icon(Icons.check_circle) : null,
                          onTap: () => setState(() {
                            _picked = c;
                            _epCtrl.text = c.ep > 0 ? '${c.ep}' : '';
                            _totalCtrl.text =
                                c.total > 0 ? '${c.total}' : '';
                          }),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 8),
            LiquidChipRow(
              labels: _MyPageState._weekNames,
              selectedIndex: _weekday - 1,
              padding: EdgeInsets.zero,
              onTap: (i) => setState(() => _weekday = i + 1),
            ),
            const SizedBox(height: 10),
            Row(children: [
              OutlinedButton.icon(
                icon: const Icon(Icons.schedule),
                label: Text(_time.format(context)),
                onPressed: () async {
                  final t = await showTimePicker(
                      context: context, initialTime: _time);
                  if (t != null) setState(() => _time = t);
                },
              ),
              const SizedBox(width: 10),
              Expanded(
                  child: TextField(
                      controller: _seasonCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '季'))),
              const SizedBox(width: 8),
              Expanded(
                  child: TextField(
                      controller: _epCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '当前集'))),
              const SizedBox(width: 8),
              Expanded(
                  child: TextField(
                      controller: _totalCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: '总集数'))),
            ]),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _picked == null
                    ? null
                    : () => Navigator.pop(
                          context,
                          _CalEntry(
                            id: _picked!.title.trim(),
                            title: _picked!.title,
                            cover: _picked!.cover,
                            weekday: _weekday,
                            time:
                                '${_time.hour.toString().padLeft(2, '0')}:${_time.minute.toString().padLeft(2, '0')}',
                            season: int.tryParse(_seasonCtrl.text) ?? 1,
                            ep: int.tryParse(_epCtrl.text) ?? 0,
                            total: int.tryParse(_totalCtrl.text) ?? 0,
                            source: _picked!.sub,
                          ),
                        ),
                child: const Text('加入日历'),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
