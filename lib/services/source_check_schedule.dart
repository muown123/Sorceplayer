import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'source_check.dart';
import 'store.dart';
import 'tvbox.dart';

/// 源检测自动调度（2026-12-22 用户要求：设置里可设多久检测
/// 一次，也可打开 app 自动检测）。
///
/// 默认关（保持旧行为：只手动检测、不打扰）；用户在设置里
/// 打开后，冷启动/回前台时按间隔判断到期才在后台静默跑，
/// 复用 SourceChecker（单站最多 15 秒、多队列并发、
/// ≤5 秒标可用口径不变），不阻塞界面、不弹窗。
/// 检测全部已启用订阅的源，结果合并进 source_check_results，
/// 点播源页状态点随之更新（SourceChecker.resultsRevision）。
class SourceCheckSchedule {
  static const _autoKey = 'source_check_auto';
  static const _intervalKey = 'source_check_interval';
  static const _lastAtKey = 'source_check_last_at';

  /// 间隔档位（用户 2026-12-22 指定）：打开 app 时距上次
  /// 检测超过所选间隔才自动检测；never=永不自动。
  static const intervals = <String, String>{
    '1h': '1 小时',
    '6h': '6 小时',
    '12h': '12 小时',
    '1d': '1 天',
    '3d': '3 天',
    '5d': '5 天',
    'never': '永不',
  };
  static const _intervalMs = {
    '1h': 3600 * 1000,
    '6h': 6 * 3600 * 1000,
    '12h': 12 * 3600 * 1000,
    '1d': 24 * 3600 * 1000,
    '3d': 3 * 24 * 3600 * 1000,
    '5d': 5 * 24 * 3600 * 1000,
  };

  static bool _running = false;
  static bool get running => _running;

  static Future<({bool auto, String interval, int lastAtMs})>
      load() async {
    final prefs = await SharedPreferences.getInstance();
    final interval = prefs.getString(_intervalKey) ?? '1d';
    return (
      auto: prefs.getBool(_autoKey) ?? false,
      interval: intervals.containsKey(interval) ? interval : '1d',
      lastAtMs: prefs.getInt(_lastAtKey) ?? 0,
    );
  }

  static Future<void> saveAuto(bool v) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoKey, v);
  }

  static Future<void> saveInterval(String v) async {
    if (!intervals.containsKey(v)) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_intervalKey, v);
  }

  /// 记上次检测时间（自动全量跑完、手动批量检测完成都记，
  /// 设置里显示；自动到期判断也以它为准，手动测过就不
  /// 马上再自动测一遍）。
  static Future<void> markCheckedNow() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
        _lastAtKey, DateTime.now().millisecondsSinceEpoch);
  }

  static String lastLabel(int lastAtMs) {
    if (lastAtMs <= 0) return '未检测';
    final t = DateTime.fromMillisecondsSinceEpoch(lastAtMs);
    final now = DateTime.now();
    String hm =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    if (t.year == now.year && t.month == now.month && t.day == now.day) {
      return '今天 $hm';
    }
    final yesterday = now.subtract(const Duration(days: 1));
    if (t.year == yesterday.year &&
        t.month == yesterday.month &&
        t.day == yesterday.day) {
      return '昨天 $hm';
    }
    return t.year == now.year
        ? '${t.month}月${t.day}日 $hm'
        : '${t.year}年${t.month}月${t.day}日 $hm';
  }

  /// 冷启动（coldStart=true）/回前台时调用：开关开且到期
  /// 才跑；检测中不重复触发。静默后台跑，调用方不用等。
  static Future<void> maybeRun({required bool coldStart}) async {
    if (_running) return;
    final cfg = await load();
    if (!cfg.auto) return;
    final gapMs = _intervalMs[cfg.interval];
    if (gapMs == null) return; // 永不：不自动检测
    if (cfg.lastAtMs > 0 &&
        DateTime.now().millisecondsSinceEpoch - cfg.lastAtMs <= gapMs) {
      return; // 距上次检测还没超过间隔
    }
    if (coldStart) {
      // 冷启动先让首屏出来，晚几秒再测，不抢启动资源。
      await Future<void>.delayed(const Duration(seconds: 3));
      if (_running) return;
    }
    await _runAll();
  }

  static Future<void> _runAll() async {
    if (_running) return;
    _running = true;
    try {
      final subs = (await Store.loadSubscriptions())
          .where((s) => s.enabled)
          .toList();
      if (subs.isEmpty) return;
      final prefs = await Store.loadSitePrefs();
      final all = await SourceChecker.loadAll();
      var any = false;
      for (final sub in subs) {
        List<Site> sites;
        try {
          sites = await TvBox.fetchSites(sub.url);
        } catch (_) {
          continue; // 订阅拉不到就跳过，不拖住其余订阅
        }
        if (sites.isEmpty) continue;
        await SourceChecker.checkAll(
          sites,
          enabledOf: (i) =>
              prefs[Store.sitePrefKey(sub.url, sites[i])]?.enabled ??
              true,
          isCancelled: () => false,
          onProgress: (done, i, r) {
            all[SourceChecker.keyOf(sub.url, sites[i])] = r;
            any = true;
          },
        );
        // 每个订阅测完就落盘+通知页面刷新，测一半杀进程
        // 已测结果不丢，点播源页状态点逐步更新。
        await SourceChecker.saveAll(all);
      }
      if (any) await markCheckedNow();
    } catch (_) {
      // 自动检测失败静默：不弹窗、不打扰，下次到期再试。
    } finally {
      _running = false;
    }
  }
}
