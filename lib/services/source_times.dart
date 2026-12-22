import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';

/// 源的添加/更新时间（2026-12-22 用户要求：源列表显示源
/// 更新时间，若未更新显示添加时间）。
///
/// - 订阅/直播源：时间存在 Subscription.addedAtMs/updatedAtMs
///   字段里（随备份走），Store 保存时与存量合并保时间；
///   订阅刷新拉到新内容由 markSubscriptionUpdated 回写字段。
/// - 订阅内子源：站点每次从订阅内容解析、不单独落盘，
///   时间存这里的 site_source_times 表，键 = 订阅链接|
///   站点key|api（与 Store.sitePrefKey 同形）。首次见到记
///   添加时间（存量源即升级后首次见到，不编造历史），
///   站点定义（名/类型/api/ext/版本等）变化记更新时间。
class SourceTimes {
  static const _siteKey = 'site_source_times';

  /// 列表小字：有更新记录「更新于 1分钟前」，否则
  /// 「添加于 1天前」；两个都没有返回空（不编造）。
  /// 相对时间（2026-12-22 用户要求）：超过 59 秒按分钟、
  /// 超过 59 分钟按小时，依此类推天/月/年。列表刷新时
  /// 重新计算，不做每秒重绘。
  static String label(int addedAtMs, int updatedAtMs) {
    if (updatedAtMs > 0) return '更新于 ${_fmt(updatedAtMs)}';
    if (addedAtMs > 0) return '添加于 ${_fmt(addedAtMs)}';
    return '';
  }

  static String _fmt(int ms) {
    final diffMs = DateTime.now().millisecondsSinceEpoch - ms;
    if (diffMs < 1000) return '刚刚'; // 含时钟偏差的未来时间
    final sec = diffMs ~/ 1000;
    if (sec < 60) return '$sec秒前';
    final min = sec ~/ 60;
    if (min < 60) return '$min分钟前';
    final hour = min ~/ 60;
    if (hour < 24) return '$hour小时前';
    final day = hour ~/ 24;
    if (day < 30) return '$day天前';
    final month = day ~/ 30;
    if (day < 365) return '$month个月前'; // 360~364 天为 12个月前
    return '${day ~/ 365}年前';
  }

  static String siteKey(String subUrl, Site site) =>
      '$subUrl|${site.key}|${site.api}';

  /// 站点定义签名：ext 可能含整份插件代码，哈希后只存短串。
  static String _sig(Site s) => sha256
      .convert(utf8.encode(jsonEncode(s.toJson())))
      .toString()
      .substring(0, 16);

  static Future<Map<String, ({int added, int updated, String sig})>>
      loadSiteTimes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_siteKey);
      if (raw == null || raw.isEmpty) return {};
      final map = jsonDecode(raw);
      if (map is! Map) return {};
      return {
        for (final e in map.entries)
          if (e.value is Map)
            '${e.key}': (
              added: ((e.value as Map)['a'] as num?)?.toInt() ?? 0,
              updated: ((e.value as Map)['u'] as num?)?.toInt() ?? 0,
              sig: '${(e.value as Map)['s'] ?? ''}',
            ),
      };
    } catch (_) {
      return {};
    }
  }

  /// 对照一份订阅的站点列表更新时间表：新站点记添加时间，
  /// 定义变了的记更新时间；没变化不写盘。返回是否有站点
  /// 定义变化（订阅内容更新判定用；首次见到不算更新）。
  static Future<bool> reconcileSites(String subUrl, List<Site> sites) =>
      reconcileKeyed('$subUrl|', {
        for (final s in sites) siteKey(subUrl, s): _sig(s),
      });

  /// 通用对账：prefix 下 key->定义签名。媒体仓库子源同样
  /// 用这张表（prefix=条目 origin，key=origin|插件标识）。
  static Future<bool> reconcileKeyed(
      String prefix, Map<String, String> sigs) async {
    if (sigs.isEmpty) return false;
    try {
      final times = await loadSiteTimes();
      final now = DateTime.now().millisecondsSinceEpoch;
      var changed = false;
      var contentChanged = false;
      // 同组旧集合：成员被删/新增也算内容更新，但首次
      // 建表（旧集合为空）不算，避免升级后全标更新。
      final oldKeys = times.keys.where((k) => k.startsWith(prefix)).toSet();
      for (final e in sigs.entries) {
        final old = times[e.key];
        if (old == null) {
          times[e.key] = (added: now, updated: 0, sig: e.value);
          changed = true;
          if (oldKeys.isNotEmpty) contentChanged = true;
        } else if (old.sig != e.value) {
          times[e.key] = (added: old.added, updated: now, sig: e.value);
          changed = true;
          contentChanged = true;
        }
      }
      if (oldKeys.isNotEmpty &&
          oldKeys.difference(sigs.keys.toSet()).isNotEmpty) {
        contentChanged = true;
      }
      if (changed) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            _siteKey,
            jsonEncode({
              for (final e in times.entries)
                e.key: {
                  'a': e.value.added,
                  'u': e.value.updated,
                  's': e.value.sig
                }
            }));
      }
      return contentChanged;
    } catch (_) {
      return false;
    }
  }

  /// 任意定义文本的短签名（媒体子源用）。
  static String sigOf(String text) =>
      sha256.convert(utf8.encode(text)).toString().substring(0, 16);

  /// 订阅刷新拉到新内容：回写 subscriptions 里该条的
  /// updatedAtMs。直写 prefs 避免 tvbox 反向依赖 store；
  /// Store 保存时取 max 合并，界面旧快照不会把它冲掉。
  static Future<void> markSubscriptionUpdated(String url) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getStringList('subscriptions') ?? [];
      final now = DateTime.now().millisecondsSinceEpoch;
      var changed = false;
      final out = <String>[];
      for (final s in raw) {
        try {
          final j = jsonDecode(s) as Map<String, dynamic>;
          if ('${j['url']}' == url &&
              ((j['updatedAtMs'] as num?)?.toInt() ?? 0) < now) {
            j['updatedAtMs'] = now;
            changed = true;
            out.add(jsonEncode(j));
          } else {
            out.add(s);
          }
        } catch (_) {
          out.add(s);
        }
      }
      if (changed) await prefs.setStringList('subscriptions', out);
    } catch (_) {}
  }
}
