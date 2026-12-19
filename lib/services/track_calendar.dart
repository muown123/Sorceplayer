import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'tmdb.dart';

/// 追剧日历数据层（Rex 参考清单第七/十节：按周播出表 + 提醒）。
///
/// 数据来源两档，UI 必须把档位标出来，不许把推算冒充播出表：
/// 1. TMDB（用户在设置里填了自己的 Key 时）：/tv/{id} 的
///    next_episode_to_air / last_episode_to_air / status，
///    再拉当季 /tv/{id}/season/{n} 的每集 air_date，
///    一周内多集也能排进周视图。tmdb.dart 没有播出接口且
///    本批不改它，这里复用 TmdbSettings + Tmdb 搜索匹配，
///    播出字段自己发请求解析。缓存 12 小时。
/// 2. 近似（无 Key / TMDB 没匹配上）：用源「检查更新」发现
///    新集的时间推算下一集（上次更新 + 7 天，按周滚动），
///    标注「近似推算」。从没查到过更新的剧没有日期，
///    进「未更新」组，不编日期。
///
/// 提醒：每剧一份设置（关/播出前/播出后/固定时间），
/// 到期判定在这里算，展示由 library_pages 的横幅负责
/// （App 内启动/回前台/进追剧页检查）。真·系统本地通知
/// 本批没加插件，评估与注入步骤见《追剧提醒注入说明.md》。
enum TrackReminderMode { off, before, after, fixed }

extension TrackReminderModeLabel on TrackReminderMode {
  String get label => switch (this) {
        TrackReminderMode.off => '关闭',
        TrackReminderMode.before => '播出前',
        TrackReminderMode.after => '播出后',
        TrackReminderMode.fixed => '固定时间',
      };
}

class TrackReminderSetting {
  final TrackReminderMode mode;

  /// before/after 的提前/延后分钟数。
  final int offsetMinutes;

  /// fixed 模式在播出日当天的提醒时刻。
  final int fixedHour;
  final int fixedMinute;

  const TrackReminderSetting({
    this.mode = TrackReminderMode.off,
    this.offsetMinutes = 60,
    this.fixedHour = 20,
    this.fixedMinute = 0,
  });

  TrackReminderSetting copyWith({
    TrackReminderMode? mode,
    int? offsetMinutes,
    int? fixedHour,
    int? fixedMinute,
  }) =>
      TrackReminderSetting(
        mode: mode ?? this.mode,
        offsetMinutes: offsetMinutes ?? this.offsetMinutes,
        fixedHour: fixedHour ?? this.fixedHour,
        fixedMinute: fixedMinute ?? this.fixedMinute,
      );

  String get summary {
    switch (mode) {
      case TrackReminderMode.off:
        return '提醒关';
      case TrackReminderMode.before:
        return '播出前${_offsetLabel(offsetMinutes)}提醒';
      case TrackReminderMode.after:
        return '播出后${_offsetLabel(offsetMinutes)}提醒';
      case TrackReminderMode.fixed:
        return '播出日 ${_pad(fixedHour)}:${_pad(fixedMinute)} 提醒';
    }
  }

  static String _offsetLabel(int m) {
    if (m < 60) return '$m 分钟';
    if (m < 1440) return '${m ~/ 60} 小时';
    return '${m ~/ 1440} 天';
  }

  static String _pad(int v) => v.toString().padLeft(2, '0');

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        'offsetMinutes': offsetMinutes,
        'fixedHour': fixedHour,
        'fixedMinute': fixedMinute,
      };

  factory TrackReminderSetting.fromJson(Map<String, dynamic> j) =>
      TrackReminderSetting(
        mode: TrackReminderMode.values.firstWhere(
          (m) => m.name == '${j['mode'] ?? 'off'}',
          orElse: () => TrackReminderMode.off,
        ),
        offsetMinutes: (j['offsetMinutes'] as num?)?.toInt() ?? 60,
        fixedHour: (j['fixedHour'] as num?)?.toInt() ?? 20,
        fixedMinute: (j['fixedMinute'] as num?)?.toInt() ?? 0,
      );
}

/// 一集的播出日（TMDB air_date 只有日期，时刻按 20:00 近似，
/// 只用于提醒触发点计算，UI 只展示日期）。
class TrackAir {
  final DateTime date;
  final String epLabel; // 如 S02E05 / 第 12 集
  final bool approx; // true = 源更新时间推算，不是播出表

  const TrackAir({required this.date, this.epLabel = '', this.approx = false});

  DateTime get airDateTime =>
      DateTime(date.year, date.month, date.day, 20);

  Map<String, dynamic> toJson() => {
        'ms': DateTime(date.year, date.month, date.day).millisecondsSinceEpoch,
        'ep': epLabel,
        'approx': approx,
      };

  factory TrackAir.fromJson(Map<String, dynamic> j) => TrackAir(
        date: DateTime.fromMillisecondsSinceEpoch(
            (j['ms'] as num?)?.toInt() ?? 0),
        epLabel: '${j['ep'] ?? ''}',
        approx: j['approx'] == true,
      );
}

class TrackEntry {
  final String favKey;
  final String name;
  final String pic;
  final String remarks;
  final int totalEps;
  final int newEps;
  final bool finished;

  /// 完结判定来源：tmdb / remarks / ''（未完结）。
  final String finishedBy;

  /// 播出数据来源：tmdb / approx / none。
  final String source;
  final int tmdbId;
  final String tmdbStatus;
  final List<TrackAir> airs;
  final int lastCheckedMs; // 上次源检查更新时间
  final int lastUpdatedMs; // 上次查到新集的时间
  final int fetchedMs; // TMDB 播出数据抓取时间（缓存节流）

  const TrackEntry({
    required this.favKey,
    required this.name,
    this.pic = '',
    this.remarks = '',
    this.totalEps = 0,
    this.newEps = 0,
    this.finished = false,
    this.finishedBy = '',
    this.source = 'none',
    this.tmdbId = 0,
    this.tmdbStatus = '',
    this.airs = const [],
    this.lastCheckedMs = 0,
    this.lastUpdatedMs = 0,
    this.fetchedMs = 0,
  });

  bool get hasDate => airs.isNotEmpty;
  bool get isApprox => source == 'approx';

  /// 今天（含）之后最近一集；没有则取最近一集过去的。
  TrackAir? get nextAir {
    if (airs.isEmpty) return null;
    final today = DateTime.now();
    final start = DateTime(today.year, today.month, today.day);
    for (final a in airs) {
      if (!a.date.isBefore(start)) return a;
    }
    return airs.last;
  }

  bool airsInWeek(DateTime monday) {
    final end = monday.add(const Duration(days: 7));
    return airs.any((a) => !a.date.isBefore(monday) && a.date.isBefore(end));
  }

  /// 本周有更新：本周播出，或本周源检查查到了新集。
  bool updatedInWeek(DateTime monday) {
    if (airsInWeek(monday)) return true;
    if (lastUpdatedMs <= 0) return false;
    final d = DateTime.fromMillisecondsSinceEpoch(lastUpdatedMs);
    final end = monday.add(const Duration(days: 7));
    return !d.isBefore(monday) && d.isBefore(end);
  }

  TrackEntry copyWith({
    int? totalEps,
    int? newEps,
    bool? finished,
    String? finishedBy,
    String? source,
    int? tmdbId,
    String? tmdbStatus,
    List<TrackAir>? airs,
    int? lastCheckedMs,
    int? lastUpdatedMs,
    int? fetchedMs,
  }) =>
      TrackEntry(
        favKey: favKey,
        name: name,
        pic: pic,
        remarks: remarks,
        totalEps: totalEps ?? this.totalEps,
        newEps: newEps ?? this.newEps,
        finished: finished ?? this.finished,
        finishedBy: finishedBy ?? this.finishedBy,
        source: source ?? this.source,
        tmdbId: tmdbId ?? this.tmdbId,
        tmdbStatus: tmdbStatus ?? this.tmdbStatus,
        airs: airs ?? this.airs,
        lastCheckedMs: lastCheckedMs ?? this.lastCheckedMs,
        lastUpdatedMs: lastUpdatedMs ?? this.lastUpdatedMs,
        fetchedMs: fetchedMs ?? this.fetchedMs,
      );

  Map<String, dynamic> toJson() => {
        'favKey': favKey,
        'name': name,
        'pic': pic,
        'remarks': remarks,
        'totalEps': totalEps,
        'newEps': newEps,
        'finished': finished,
        'finishedBy': finishedBy,
        'source': source,
        'tmdbId': tmdbId,
        'tmdbStatus': tmdbStatus,
        'airs': [for (final a in airs) a.toJson()],
        'lastCheckedMs': lastCheckedMs,
        'lastUpdatedMs': lastUpdatedMs,
        'fetchedMs': fetchedMs,
      };

  factory TrackEntry.fromJson(Map<String, dynamic> j) => TrackEntry(
        favKey: '${j['favKey'] ?? ''}',
        name: '${j['name'] ?? ''}',
        pic: '${j['pic'] ?? ''}',
        remarks: '${j['remarks'] ?? ''}',
        totalEps: (j['totalEps'] as num?)?.toInt() ?? 0,
        newEps: (j['newEps'] as num?)?.toInt() ?? 0,
        finished: j['finished'] == true,
        finishedBy: '${j['finishedBy'] ?? ''}',
        source: '${j['source'] ?? 'none'}',
        tmdbId: (j['tmdbId'] as num?)?.toInt() ?? 0,
        tmdbStatus: '${j['tmdbStatus'] ?? ''}',
        airs: [
          for (final a in (j['airs'] as List? ?? const []))
            if (a is Map) TrackAir.fromJson(a.cast<String, dynamic>()),
        ],
        lastCheckedMs: (j['lastCheckedMs'] as num?)?.toInt() ?? 0,
        lastUpdatedMs: (j['lastUpdatedMs'] as num?)?.toInt() ?? 0,
        fetchedMs: (j['fetchedMs'] as num?)?.toInt() ?? 0,
      );
}

class DueReminder {
  final String id;
  final String favKey;
  final String name;
  final String pic;
  final String text;

  const DueReminder({
    required this.id,
    required this.favKey,
    required this.name,
    this.pic = '',
    required this.text,
  });
}

class TrackCalendar {
  static const _cacheKey = 'track_calendar_cache';
  static const _remindersKey = 'track_reminders';
  static const _seenKey = 'track_reminder_seen';
  static const _showNotUpdatedKey = 'track_show_not_updated';
  static const _tmdbTtl = Duration(hours: 12);
  static const _timeout = Duration(seconds: 12);

  static DateTime mondayOf(DateTime d) {
    final day = DateTime(d.year, d.month, d.day);
    return day.subtract(Duration(days: day.weekday - 1));
  }

  // ---------- 持久化 ----------

  static Future<Map<String, TrackEntry>> loadCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw == null || raw.isEmpty) return {};
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      return {
        for (final e in j.entries)
          if (e.value is Map)
            e.key: TrackEntry.fromJson(
                (e.value as Map).cast<String, dynamic>()),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveCache(Map<String, TrackEntry> cache) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _cacheKey,
        jsonEncode({for (final e in cache.entries) e.key: e.value.toJson()}),
      );
    } catch (_) {}
  }

  static Future<Map<String, TrackReminderSetting>> loadReminders() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_remindersKey);
      if (raw == null || raw.isEmpty) return {};
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      return {
        for (final e in j.entries)
          if (e.value is Map)
            e.key: TrackReminderSetting.fromJson(
                (e.value as Map).cast<String, dynamic>()),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveReminder(
      String favKey, TrackReminderSetting setting) async {
    final all = await loadReminders();
    if (setting.mode == TrackReminderMode.off) {
      all.remove(favKey);
    } else {
      all[favKey] = setting;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _remindersKey,
        jsonEncode({for (final e in all.entries) e.key: e.value.toJson()}),
      );
    } catch (_) {}
  }

  static Future<bool> loadShowNotUpdated() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_showNotUpdatedKey) ?? true;
  }

  static Future<void> saveShowNotUpdated(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_showNotUpdatedKey, v);
  }

  // ---------- 源检查结果回写（FollowPage._check 调用） ----------

  /// 记录一次源检查：总集数、是否查到新集。
  /// 查到新集的时间是无 Key 时近似推算的唯一依据，别丢。
  static Future<void> recordCheck(
      Favorite fav, int totalEps, int newEps) async {
    final cache = await loadCache();
    final now = DateTime.now().millisecondsSinceEpoch;
    final old = cache[fav.key];
    var entry = (old ??
            TrackEntry(favKey: fav.key, name: fav.name, pic: fav.pic,
                remarks: fav.remarks))
        .copyWith(
      totalEps: totalEps > 0 ? totalEps : old?.totalEps,
      newEps: newEps,
      lastCheckedMs: now,
      lastUpdatedMs: newEps > 0 ? now : old?.lastUpdatedMs,
    );
    entry = _applyApproxOrRemarks(entry);
    cache[fav.key] = entry;
    await _saveCache(cache);
  }

  // ---------- 条目构建 ----------

  /// 收藏 → 日历条目。有 TMDB Key 且缓存过期（12h）/强制时
  /// 刷新播出表；否则用缓存 + 近似推算。失败静默降级近似。
  static Future<List<TrackEntry>> buildEntries(
    List<Favorite> favs,
    Map<String, int> counts, {
    bool forceTmdb = false,
  }) async {
    final cache = await loadCache();
    final settings = await TmdbSettings.load();
    final hasKey = settings.enabled && settings.apiKey.trim().isNotEmpty;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final entries = <String, TrackEntry>{};
    final stale = <Favorite>[];
    for (final f in favs) {
      final old = cache[f.key];
      var entry = TrackEntry(
        favKey: f.key,
        name: f.name,
        pic: f.pic,
        remarks: f.remarks,
        totalEps: counts[f.key] ?? old?.totalEps ?? 0,
        newEps: old?.newEps ?? 0,
        finished: old?.finished ?? false,
        finishedBy: old?.finishedBy ?? '',
        source: old?.source ?? 'none',
        tmdbId: old?.tmdbId ?? 0,
        tmdbStatus: old?.tmdbStatus ?? '',
        airs: old?.airs ?? const [],
        lastCheckedMs: old?.lastCheckedMs ?? 0,
        lastUpdatedMs: old?.lastUpdatedMs ?? 0,
        fetchedMs: old?.fetchedMs ?? 0,
      );
      if (!hasKey && entry.source == 'tmdb') {
        // Key 被删了：旧播出表不再可信，退回近似并标注。
        entry = entry.copyWith(source: 'none', airs: const [], fetchedMs: 0);
      }
      entry = _applyApproxOrRemarks(entry);
      entries[f.key] = entry;
      if (hasKey &&
          (forceTmdb || nowMs - entry.fetchedMs > _tmdbTtl.inMilliseconds)) {
        stale.add(f);
      }
    }

    if (stale.isNotEmpty) {
      // 4 路并发，收藏再多也不一口气打爆 TMDB/反代。
      for (var i = 0; i < stale.length; i += 4) {
        final chunk = stale.skip(i).take(4).toList();
        final results = await Future.wait([
          for (final f in chunk) _fetchTmdb(settings, f),
        ]);
        for (var k = 0; k < chunk.length; k++) {
          final fetched = results[k];
          final base = entries[chunk[k].key]!;
          if (fetched != null) {
            entries[chunk[k].key] = base.copyWith(
              finished: fetched.finished,
              finishedBy: fetched.finished ? 'tmdb' : '',
              source: 'tmdb',
              tmdbId: fetched.tmdbId,
              tmdbStatus: fetched.tmdbStatus,
              airs: fetched.airs,
              fetchedMs: nowMs,
            );
          } else {
            // 没匹配上也记抓取时间，12h 内别反复搜同一部。
            entries[chunk[k].key] = base.copyWith(fetchedMs: nowMs);
          }
        }
      }
    }

    // 只留还在收藏里的，缓存不无限涨。
    await _saveCache(entries);
    return [for (final f in favs) entries[f.key]!];
  }

  /// 无 TMDB 数据时的完结判定 + 近似下一集推算。
  static TrackEntry _applyApproxOrRemarks(TrackEntry e) {
    var entry = e;
    if (entry.source != 'tmdb') {
      final byRemarks = _finishedByRemarks(entry.remarks, entry.totalEps);
      entry = entry.copyWith(
        finished: byRemarks,
        finishedBy: byRemarks ? 'remarks' : '',
      );
    }
    if (entry.source == 'tmdb' || entry.finished) {
      if (entry.finished && entry.source != 'tmdb') {
        entry = entry.copyWith(source: 'none', airs: const []);
      }
      return entry;
    }
    final predicted = _predictNext(entry.lastUpdatedMs);
    if (predicted == null) {
      return entry.copyWith(source: 'none', airs: const []);
    }
    return entry.copyWith(
      source: 'approx',
      airs: [
        TrackAir(
          date: predicted,
          epLabel: entry.totalEps > 0 ? '第 ${entry.totalEps + 1} 集（推算）' : '下一集（推算）',
          approx: true,
        ),
      ],
    );
  }

  static bool _finishedByRemarks(String remarks, int totalEps) {
    final r = remarks.trim();
    if (r.isEmpty) return false;
    if (r.contains('完结') || r.contains('全集')) return true;
    final m = RegExp(r'全\s*(\d+)\s*[集话期]').firstMatch(r);
    if (m != null && totalEps > 0) {
      final all = int.tryParse(m.group(1)!) ?? 0;
      if (all > 0 && totalEps >= all) return true;
    }
    return false;
  }

  /// 上次查到新集 +7 天，按周滚动到不早于昨天；
  /// 超过 60 天没更新视为停更/弃更，不再推算。
  static DateTime? _predictNext(int lastUpdatedMs) {
    if (lastUpdatedMs <= 0) return null;
    final last = DateTime.fromMillisecondsSinceEpoch(lastUpdatedMs);
    final now = DateTime.now();
    if (now.difference(last).inDays > 60) return null;
    var next = DateTime(last.year, last.month, last.day)
        .add(const Duration(days: 7));
    final floor = DateTime(now.year, now.month, now.day)
        .subtract(const Duration(days: 1));
    var guard = 0;
    while (next.isBefore(floor) && guard < 9) {
      next = next.add(const Duration(days: 7));
      guard++;
    }
    return next;
  }

  // ---------- TMDB 播出表 ----------

  static Future<TrackEntry?> _fetchTmdb(
      TmdbSettings settings, Favorite fav) async {
    try {
      var info = await Tmdb.scrape(fav.name);
      if (info == null || info.mediaType != 'tv') {
        final candidates = await Tmdb.searchCandidates(fav.name);
        info = null;
        for (final c in candidates) {
          if (c.mediaType == 'tv') {
            info = c;
            break;
          }
        }
      }
      if (info == null || info.id <= 0) return null;
      final detail = await _get(settings, '/tv/${info.id}', const {});
      if (detail == null) return null;
      final status = '${detail['status'] ?? ''}';
      final finished = status == 'Ended' || status == 'Canceled';
      final next = (detail['next_episode_to_air'] as Map?)
          ?.cast<String, dynamic>();
      final last = (detail['last_episode_to_air'] as Map?)
          ?.cast<String, dynamic>();

      var airs = <TrackAir>[];
      final seasonNo = (next?['season_number'] as num?)?.toInt() ??
          (last?['season_number'] as num?)?.toInt();
      if (seasonNo != null && seasonNo > 0) {
        final season =
            await _get(settings, '/tv/${info.id}/season/$seasonNo', const {});
        final eps = (season?['episodes'] as List?) ?? const [];
        final now = DateTime.now();
        final from = DateTime(now.year, now.month, now.day)
            .subtract(const Duration(days: 45));
        final to = DateTime(now.year, now.month, now.day)
            .add(const Duration(days: 75));
        for (final ep in eps) {
          if (ep is! Map) continue;
          final j = ep.cast<String, dynamic>();
          final date = DateTime.tryParse('${j['air_date'] ?? ''}');
          if (date == null) continue;
          final day = DateTime(date.year, date.month, date.day);
          if (day.isBefore(from) || day.isAfter(to)) continue;
          final epNo = (j['episode_number'] as num?)?.toInt() ?? 0;
          airs.add(TrackAir(
            date: day,
            epLabel: 'S${seasonNo.toString().padLeft(2, '0')}'
                'E${epNo.toString().padLeft(2, '0')}',
          ));
        }
      }
      if (airs.isEmpty) {
        for (final ep in [last, next]) {
          if (ep == null) continue;
          final date = DateTime.tryParse('${ep['air_date'] ?? ''}');
          if (date == null) continue;
          final s = (ep['season_number'] as num?)?.toInt() ?? 0;
          final n = (ep['episode_number'] as num?)?.toInt() ?? 0;
          airs.add(TrackAir(
            date: DateTime(date.year, date.month, date.day),
            epLabel: 'S${s.toString().padLeft(2, '0')}'
                'E${n.toString().padLeft(2, '0')}',
          ));
        }
      }
      airs.sort((a, b) => a.date.compareTo(b.date));
      return TrackEntry(
        favKey: fav.key,
        name: fav.name,
        finished: finished,
        finishedBy: finished ? 'tmdb' : '',
        source: 'tmdb',
        tmdbId: info.id,
        tmdbStatus: status,
        airs: airs,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> _get(TmdbSettings s, String path,
      Map<String, String> params) async {
    final key = s.apiKey.trim();
    final bearer = key.startsWith('eyJ');
    var base = s.effectiveApiBase.trim();
    if (base.isEmpty) base = 'https://api.themoviedb.org';
    if (!base.contains('://')) base = 'https://$base';
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    final bu = Uri.tryParse(base);
    if (bu != null && (bu.path.isEmpty || bu.path == '/')) base = '$base/3';
    final uri = Uri.parse('$base$path').replace(queryParameters: {
      'language': 'zh-CN',
      ...params,
      if (!bearer) 'api_key': key,
    });
    final resp = await http.get(uri, headers: {
      'Accept': 'application/json',
      if (bearer) 'Authorization': 'Bearer $key',
    }).timeout(_timeout);
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(utf8.decode(resp.bodyBytes));
    return data is Map ? data.cast<String, dynamic>() : null;
  }

  // ---------- 到期提醒（App 内横幅用） ----------

  /// 已到期且没展示过的提醒。只读缓存、不发网络请求，
  /// 启动/回前台调用不拖慢。展示后调 markSeen 防重复弹。
  static Future<List<DueReminder>> dueReminders(
      List<Favorite> favs) async {
    final settings = await loadReminders();
    if (settings.isEmpty) return const [];
    final cache = await loadCache();
    final seen = await _loadSeen();
    final now = DateTime.now();
    final due = <DueReminder>[];
    for (final fav in favs) {
      final setting = settings[fav.key];
      if (setting == null || setting.mode == TrackReminderMode.off) {
        continue;
      }
      final entry = cache[fav.key];
      if (entry == null) continue;

      // 源查到新集（播出后/固定时间模式才报，播出前模式
      // 报的是将播，不拿已更新的凑数）。报了新集就不再报
      // 同一部的播出日，免得一条更新弹两条。
      var reportedNew = false;
      if (setting.mode != TrackReminderMode.before &&
          entry.newEps > 0 &&
          entry.lastUpdatedMs > 0 &&
          now.millisecondsSinceEpoch - entry.lastUpdatedMs <
              const Duration(days: 3).inMilliseconds) {
        final id = '${fav.key}|new|${entry.lastUpdatedMs}|${entry.totalEps}';
        if (!seen.contains(id)) {
          due.add(DueReminder(
            id: id,
            favKey: fav.key,
            name: fav.name,
            pic: fav.pic,
            text: '新增 ${entry.newEps} 集（共 ${entry.totalEps} 集）',
          ));
          reportedNew = true;
        }
      }
      if (reportedNew) continue;

      for (final air in entry.airs) {
        final trigger = switch (setting.mode) {
          TrackReminderMode.before => air.airDateTime
              .subtract(Duration(minutes: setting.offsetMinutes)),
          TrackReminderMode.after =>
            air.airDateTime.add(Duration(minutes: setting.offsetMinutes)),
          TrackReminderMode.fixed => DateTime(air.date.year, air.date.month,
              air.date.day, setting.fixedHour, setting.fixedMinute),
          TrackReminderMode.off => null,
        };
        if (trigger == null) continue;
        final windowEnd = air.airDateTime.add(const Duration(days: 2));
        if (now.isBefore(trigger) || now.isAfter(windowEnd)) continue;
        final id =
            '${fav.key}|air|${air.date.millisecondsSinceEpoch}|${setting.mode.name}';
        if (seen.contains(id)) continue;
        final when = air.approx ? '预计更新（近似推算）' : '播出';
        due.add(DueReminder(
          id: id,
          favKey: fav.key,
          name: fav.name,
          pic: fav.pic,
          text: '${air.epLabel.isEmpty ? '新一集' : air.epLabel} '
              '$when · ${air.date.month}月${air.date.day}日',
        ));
        break; // 一部剧一次只报最近一集
      }
    }
    return due;
  }

  static Future<Set<String>> _loadSeen() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_seenKey);
      if (raw == null || raw.isEmpty) return {};
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      final cutoff = DateTime.now()
          .subtract(const Duration(days: 30))
          .millisecondsSinceEpoch;
      return {
        for (final e in j.entries)
          if (((e.value as num?)?.toInt() ?? 0) > cutoff) e.key,
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> markSeen(List<String> ids) async {
    if (ids.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_seenKey);
      final j = raw == null || raw.isEmpty
          ? <String, dynamic>{}
          : (jsonDecode(raw) as Map).cast<String, dynamic>();
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final id in ids) {
        j[id] = now;
      }
      // 只留 30 天内的，防无限涨。
      final cutoff =
          now - const Duration(days: 30).inMilliseconds;
      j.removeWhere((_, v) => ((v as num?)?.toInt() ?? 0) <= cutoff);
      await prefs.setString(_seenKey, jsonEncode(j));
    } catch (_) {}
  }
}
