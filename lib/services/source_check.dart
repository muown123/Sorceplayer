import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'plugin_guard.dart';
import 'source_router.dart';
import 'tvbox.dart';

/// 源检测状态：绿=可用，黄=需用户处理（验证/授权/登录），
/// 红=失效/超时/报错，灰=跳过（已禁用/不支持）。
enum SourceCheckStatus { ok, needAction, failed, skipped }

class SourceCheckResult {
  final SourceCheckStatus status;
  final String msg;
  final int checkedAtMs;
  const SourceCheckResult(this.status, this.msg, {this.checkedAtMs = 0});
  bool get ok => status == SourceCheckStatus.ok;
  Map<String, dynamic> toJson() =>
      {'s': status.name, 'm': msg, 't': checkedAtMs};
  factory SourceCheckResult.fromJson(Map j) => SourceCheckResult(
        SourceCheckStatus.values.firstWhere((e) => e.name == j['s'],
            orElse: () => SourceCheckStatus.failed),
        '${j['m'] ?? ''}',
        checkedAtMs: (j['t'] as num?)?.toInt() ?? 0,
      );
}

/// 订阅内源批量检测：复用打开路径（spiderForAsync/TvBox.home，
/// 只测首页第一页）。单站 20 秒（用户规矩，不缩短），
/// CMS/直连 10 并发、JS 插件 3 并发、py 串行。
/// 检测走 PluginGuard 探针模式：不弹新域名/真人验证窗，
/// 命中直接标黄「需验证/需授权」，免得批量检测连环弹窗。
class SourceChecker {
  static const _storeKey = 'source_check_results';

  static bool _isPy(Site s) =>
      s.type == 3 && s.api.trim().toLowerCase().endsWith('.py');
  static bool _isJar(Site s) =>
      s.type == 3 && s.api.trim().toLowerCase().startsWith('csp_');
  static bool _isJs(Site s) =>
      s.type == 3 || (s.type >= 5 && s.type <= 9);

  /// 测单个源。enabled=false 直接灰标跳过。
  static Future<SourceCheckResult> checkOne(Site site,
      {bool enabled = true}) async {
    SourceCheckResult r(SourceCheckStatus s, String m) => SourceCheckResult(
        s, m,
        checkedAtMs: DateTime.now().millisecondsSinceEpoch);
    if (!enabled) return r(SourceCheckStatus.skipped, '已禁用 · 跳过检测');
    if (_isJar(site)) {
      return r(SourceCheckStatus.skipped, '不支持 · jar 爬虫源 iOS 无法运行');
    }
    if (site.type == 13) {
      return r(SourceCheckStatus.skipped, '网页源 · 打开浏览，不检测');
    }
    final sw = Stopwatch()..start();
    try {
      final (cats, vods) = await PluginGuard.probe(() async {
        final spider = await spiderForAsync(site);
        return spider != null
            ? spider.home()
            : TvBox.home(site);
      }).timeout(const Duration(seconds: 20));
      sw.stop();
      if (cats.isNotEmpty || vods.isNotEmpty) {
        return r(SourceCheckStatus.ok,
            '可用 · ${sw.elapsedMilliseconds}ms · ${vods.length} 条');
      }
      return r(SourceCheckStatus.failed, '失效 · 首页无内容（源站可能已挂或改版）');
    } catch (e) {
      sw.stop();
      return r(_classify(e), _describe(e));
    }
  }

  static SourceCheckStatus _classify(Object e) {
    final m = '$e';
    if (m.contains('已不存在') ||
        m.contains('重新导入') ||
        m.contains('无法解密') ||
        m.contains('需真人验证') ||
        m.contains('新域名') ||
        m.contains('已拒绝插件') ||
        m.contains('验证码') ||
        m.contains('登录') ||
        m.contains('Cookie') ||
        m.contains('cookie')) {
      return SourceCheckStatus.needAction;
    }
    return SourceCheckStatus.failed;
  }

  static String _describe(Object e) {
    var msg = '$e'.replaceAll('Exception: ', '').trim();
    if (e is TimeoutException || msg.contains('TimeoutException')) {
      return '超时 · 20 秒无响应（源站慢/被墙/已失效）';
    }
    if (msg.contains('无法解密')) return '需处理 · $msg';
    if (msg.contains('已不存在') || msg.contains('重新导入')) {
      return '需处理 · $msg';
    }
    if (msg.contains('PathNotFoundException') ||
        msg.contains('No such file')) {
      return '需处理 · 本地源文件已不存在，请重新导入该文件';
    }
    if (msg.contains('需真人验证')) return '需验证 · 点开该源完成一次真人验证';
    if (msg.contains('已拒绝插件') || msg.contains('新域名')) {
      final host = RegExp(r'域名\s*([\w.-]+)').firstMatch(msg)?.group(1);
      return '需授权 · 点开该源允许新域名${host == null ? '' : ' $host'}';
    }
    if (msg.contains('SocketException') ||
        msg.contains('Failed host lookup') ||
        msg.contains('Connection refused') ||
        msg.contains('Connection reset')) {
      return '失效 · 连不上源站（域名失效或网络不通）';
    }
    if (msg.contains('HandshakeException') ||
        msg.contains('CERTIFICATE') ||
        msg.contains('certificate')) {
      return '失效 · 源站证书异常';
    }
    final http = RegExp(r'\b(403|404|410|429|500|502|503|504)\b')
        .firstMatch(msg)
        ?.group(1);
    if (http == '403' || http == '429') {
      return '需验证 · 源站拦截（HTTP $http），点开该源试一次';
    }
    if (http != null) return '失效 · 源站返回 HTTP $http';
    if (msg.length > 70) msg = '${msg.substring(0, 70)}…';
    return '失效 · $msg';
  }

  /// 批量检测。onProgress(done,total,index,result) 每完成一个回调；
  /// isCancelled 返回 true 后不再派新任务（已在测的等它结束，
  /// 单站最多 20 秒），已测结果保留。
  static Future<void> checkAll(
    List<Site> sites, {
    required bool Function(int index) enabledOf,
    required void Function(int done, int index, SourceCheckResult r)
        onProgress,
    required bool Function() isCancelled,
  }) async {
    var done = 0;
    final cmsQ = <int>[], jsQ = <int>[], pyQ = <int>[];
    for (var i = 0; i < sites.length; i++) {
      final s = sites[i];
      if (!enabledOf(i) || _isJar(s) || s.type == 13) {
        final r = await checkOne(s, enabled: enabledOf(i));
        done++;
        onProgress(done, i, r);
      } else if (_isPy(s)) {
        pyQ.add(i);
      } else if (_isJs(s)) {
        jsQ.add(i);
      } else {
        cmsQ.add(i);
      }
    }
    Future<void> runQueue(List<int> q, int workers) async {
      var next = 0;
      Future<void> worker() async {
        while (next < q.length) {
          if (isCancelled()) return;
          final i = q[next++];
          final r = await checkOne(sites[i]);
          done++;
          onProgress(done, i, r);
        }
      }

      await Future.wait(List.generate(
          workers.clamp(1, q.isEmpty ? 1 : q.length), (_) => worker()));
    }

    await Future.wait([runQueue(cmsQ, 10), runQueue(jsQ, 3), runQueue(pyQ, 1)]);
  }

  // ---------- 结果持久化（按订阅 URL + 源标识） ----------

  static String keyOf(String subUrl, Site s) =>
      '$subUrl|${s.key.isNotEmpty ? s.key : s.name}|${s.api}';

  static Future<Map<String, SourceCheckResult>> loadAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_storeKey);
      if (raw == null || raw.isEmpty) return {};
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return j.map((k, v) =>
          MapEntry(k, SourceCheckResult.fromJson(v as Map)));
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveAll(Map<String, SourceCheckResult> all) async {
    // 只留最近 2000 条，防无限膨胀。
    var entries = all.entries.toList()
      ..sort((a, b) => b.value.checkedAtMs.compareTo(a.value.checkedAtMs));
    if (entries.length > 2000) entries = entries.sublist(0, 2000);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storeKey,
        jsonEncode({for (final e in entries) e.key: e.value.toJson()}));
  }
}
