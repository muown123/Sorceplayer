import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'hg_spider.dart';
import 'idj_spider.dart';
import 'jar_hint.dart';
import 'rex_spider.dart';
import 'jar_spider.dart';
import 'py_spider.dart';
import 'catvod_js_spider.dart';
import 'plugin_guard.dart';
import 'source_router.dart';
import 'tvbox.dart';

/// 深查判定失败（已写明原因），与异常分类分开。
class _CheckFail implements Exception {
  final String msg;
  final bool needAction;
  const _CheckFail(this.msg, {this.needAction = false});
}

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

/// 订阅内源批量检测：复用打开路径（spiderForAsync/home→分类→详情→
/// 播放解析深查，绕结果缓存），只有分类/列表空/详情无资源/
/// 播放无直链都判失效。单站上限 15 秒（用户 2026-12-21 改，原 20 秒），
/// CMS/直连 6 并发、JS 插件 2 并发、py 串行。
/// 检测走 PluginGuard 探针模式：不弹新域名/真人验证窗，
/// 命中直接标黄「需验证/需授权」，免得批量检测连环弹窗。
class SourceChecker {
  static const _storeKey = 'source_check_results';

  /// 结果落盘版本号：自动检测在后台写结果时 +1，点播源页
  /// 监听后重读状态点，不用退出重进才看到新状态。
  static final resultsRevision = ValueNotifier<int>(0);

  static bool _isPy(Site s) =>
      s.type == 3 &&
      s.api.trim().toLowerCase().split('?').first.split('#').first.endsWith('.py');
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
    if (_isJar(site) && !JarSpider.supported) {
      return r(SourceCheckStatus.skipped, JarHint.checkMessage(site.api));
    }
    if (site.type == 13) {
      return r(SourceCheckStatus.skipped, '网页源 · 打开浏览，不检测');
    }
    final sw = Stopwatch()..start();
    // 响应速度口径（用户 2026-12-20）：5 秒内响应视为
    // 可用（原 3 秒口径放宽到 5 秒）；超过 5 秒仍可用，
    // 标「较慢」提示。单站 15 秒上限。
    String speedLabel() =>
        sw.elapsedMilliseconds <= 5000 ? '可用' : '可用 · 较慢';
    // 阶段跟踪：首页已出内容、深查超时时标黄「点开确认」，
    // 不把慢源误判失效，也不给绿标掩盖无资源。
    var phase = 'home';
    var homeHadContent = false;
    try {
      final probeFuture = PluginGuard.probe(() async {
        final spider = await spiderForAsync(site);
        // 检测与实际打开同一链路，但绕过结果缓存：
        // 5 分钟前的首页/常驻详情缓存不能掩盖现在已无资源。
        // 单站全程封顶 15 秒：内层截止设开始+14 秒，每步
        // 超时按剩余预算封顶（初始化+首页+详情+播放串行
        // 叠加也不破上限），外层 15 秒兜底出结果。
        final probeDeadline =
            DateTime.now().add(const Duration(seconds: 14));
        if (spider is HgSpider) {
          spider.freshProbe = true;
          spider.probeDeadline = probeDeadline;
        }
        if (spider is IdjSpider) {
          spider.freshProbe = true;
          spider.probeDeadline = probeDeadline;
        }
        if (spider is RexSpider) {
          spider.freshProbe = true;
          spider.probeDeadline = probeDeadline;
        }
        if (spider is PySpider) {
          spider.freshProbe = true;
          spider.probeDeadline = probeDeadline;
        }
        if (spider is JarSpider) {
          spider.freshProbe = true;
          spider.probeDeadline = probeDeadline;
        }
        if (spider is CatvodJsSpider) {
          spider.freshProbe = true;
          spider.probeDeadline = probeDeadline;
        }
        // iDuanju 音乐插件没有视频 home：用 charts 探针判可用，
        // 不误判失效（纯音乐订阅进点播列表时同理）。
        if (site.type == 7 &&
            (site.ext ?? '').trim().toLowerCase() == 'music' &&
            spider is IdjSpider) {
          phase = 'charts';
          final r = await spider.invokeRaw('charts', {});
          final list = ((r as Map?)?['charts'] as List?) ??
              ((r as Map?)?['items'] as List?) ??
              [];
          final tracks = list
              .whereType<Map>()
              .expand((c) => ((c['tracks'] as List?) ?? []))
              .length;
          if (list.isEmpty) {
            throw const _CheckFail('失效 · 音乐插件榜单为空（源站可能已挂或改版）');
          }
          return '${speedLabel()} · ${sw.elapsedMilliseconds}ms · '
              '音乐榜单 ${list.length} 个 · 曲目 $tracks 首';
        }
        Future<List<Vod>> catOf(Category c) => spider != null
            ? spider.category(c.id, 1)
            : TvBox.category(site, c.id, 1, deadline: probeDeadline);
        Future<Vod?> detailOf(String id) =>
            spider != null
              ? spider.detail(id)
              : TvBox.detail(site, id, deadline: probeDeadline);

        final (cats, homeVods) =
            spider != null
                ? await spider.home()
                : await TvBox.home(site, deadline: probeDeadline);
        var vods = homeVods;
        var from = '首页';
        if (vods.isEmpty && cats.isEmpty) {
          throw const _CheckFail('失效 · 首页无内容（源站可能已挂或改版）');
        }
        homeHadContent = vods.isNotEmpty;
        if (vods.isEmpty) {
          // 只有静态分类不算可用：插件常回写死分类、列表全空，
          // 进去无资源。抽查前 3 个分类，任一有列表才继续。
          phase = 'category';
          var tried = 0;
          Object? lastErr;
          for (final c in cats.where((c) => c.id.isNotEmpty).take(3)) {
            tried++;
            try {
              final list = await catOf(c);
              if (list.isNotEmpty) {
                vods = list;
                from = '分类「${c.name}」';
                break;
              }
            } catch (e) {
              if (_classify(e) == SourceCheckStatus.needAction) rethrow;
              lastErr = e;
            }
          }
          if (vods.isEmpty) {
            throw _CheckFail('失效 · 首页只有 ${cats.length} 个分类，'
                '抽查 $tried 个分类列表均为空（进去无资源）'
                '${lastErr == null ? '' : '，最近错误：${_short(lastErr)}'}');
          }
          homeHadContent = true;
        }
        // 详情+播放抽查：列表有条目但点进去无选集、或选集
        // 解析不出直链（短剧TV 暴风云/快鸟云「播放页无直链」
        // 却曾标可用）同样不算可用。RSS 文章型免抽查。
        if (site.type != 11) {
          phase = 'detail';
          var tried = 0;
          var unverified = false;
          var sawEpisodes = false;
          Object? lastErr;
          String? playFail;
          bool isDirect(String u) =>
              u.contains('.m3u8') || u.contains('.mp4') || u.contains('.flv');
          // 与详情页点播同一解析链路：爬虫源经 spider.play
          // （db 直链也要规范化），CMS 只认直链；解析结果
          // 非 http 或仍需网页嗅探 = 播不了，写明线路与原因。
          Future<String?> probePlay(List<(String, List<(String, String)>)> eps) async {
            final fails = <String>[];
            for (final (line, list) in eps.take(3)) {
              final real =
                  list.where((e) => !e.$2.contains('1%230')).toList();
              if (real.isEmpty) continue;
              var url = real.first.$2.trim();
              try {
                if (spider != null && (!isDirect(url) || site.type == 12)) {
                  final r = await spider.play(line, url);
                  url = r.url.trim();
                  if (r.parse && !isDirect(url)) {
                    fails.add('「$line」需网页嗅探（暂不支持）');
                    continue;
                  }
                }
                if (url.startsWith('http://') || url.startsWith('https://')) {
                  return line;
                }
                fails.add('「$line」播放页无直链');
              } catch (e) {
                if (_classify(e) == SourceCheckStatus.needAction) rethrow;
                fails.add('「$line」${_short(e)}');
              }
            }
            playFail = fails.isEmpty ? '无可抽查线路' : fails.join('；');
            return null;
          }

          for (final v in vods.where((v) => v.id.isNotEmpty).take(2)) {
            tried++;
            try {
              final d = await detailOf(v.id);
              if (d == null) continue;
              final eps = d.episodes;
              // iDuanju 详情无 lines 时会捏一个默认集占位，
              // 那不证明有资源，只算未证实。
              final realEps = eps
                  .expand((g) => g.$2)
                  .where((e) => !e.$2.contains('1%230'))
                  .length;
              if (realEps > 0) {
                sawEpisodes = true;
                // Emby 播放解析会起转码会话、红果需 App 签名
                // 本就看说明，两者不做播放抽查，详情通过即可。
                if (site.type == 9 || site.type == 16) {
                  return '${speedLabel()} · ${sw.elapsedMilliseconds}ms · '
                      '$from ${vods.length} 条 · 详情抽查通过';
                }
                phase = 'play';
                final line = await probePlay(eps);
                if (line != null) {
                  return '${speedLabel()} · ${sw.elapsedMilliseconds}ms · '
                      '$from ${vods.length} 条 · 详情+播放抽查通过（$line）';
                }
                phase = 'detail';
                continue;
              }
              if (d.backdrops.isNotEmpty) {
                return '${speedLabel()} · ${sw.elapsedMilliseconds}ms · '
                    '$from ${vods.length} 条 · 详情抽查通过（图集）';
              }
              if (eps.isNotEmpty) unverified = true;
            } catch (e) {
              if (_classify(e) == SourceCheckStatus.needAction) rethrow;
              lastErr = e;
            }
          }
          if (sawEpisodes) {
            throw _CheckFail('失效 · $from有 ${vods.length} 条、详情有选集，'
                '但播放抽查失败：${playFail ?? '播放页无直链'}（点开也播不了）');
          }
          if (unverified) {
            throw const _CheckFail(
                '需处理 · 列表有内容但详情无选集信息，点开确认能否播放',
                needAction: true);
          }
          throw _CheckFail('失效 · $from有 ${vods.length} 条，'
              '但抽查 $tried 条详情均无播放资源（进去看不了）'
              '${lastErr == null ? '' : '，最近错误：${_short(lastErr)}'}');
        }
        return '${speedLabel()} · ${sw.elapsedMilliseconds}ms · $from ${vods.length} 条';
      });
      // 15 秒必出结果：旧版超时后占槽等内层结束（最多再等
      // 30 秒）才回调进度，单站实际可达 45 秒，用户看到的
      // 就是「说了 15 秒还是等 20 秒+」。现在内层已按
      // probeDeadline 剩余预算封顶、14 秒内自行结束，
      // JS 并发另有 JsBridge 全局闸（2）防堆积，不再占槽。
      final msg = await probeFuture.timeout(const Duration(seconds: 15));
      sw.stop();
      return r(SourceCheckStatus.ok, msg);
    } on _CheckFail catch (e) {
      sw.stop();
      return r(
          e.needAction
              ? SourceCheckStatus.needAction
              : SourceCheckStatus.failed,
          e.msg);
    } catch (e) {
      sw.stop();
      if ((e is TimeoutException || '$e'.contains('TimeoutException')) &&
          phase != 'home' &&
          homeHadContent) {
        return r(SourceCheckStatus.needAction,
            '需处理 · 首页有内容，但${phase == 'category' ? '分类' : phase == 'play' ? '播放' : '详情'}抽查 15 秒内未完成（源站慢），点开确认');
      }
      return r(_classify(e), _describe(e));
    }
  }

  static String _short(Object e) {
    var m = '$e'.replaceAll('Exception: ', '').trim();
    if (m.length > 40) m = '${m.substring(0, 40)}…';
    return m;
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
      return '超时 · 15 秒无响应（源站慢/被墙/已失效）';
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
  /// 单站最多 15 秒），已测结果保留。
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
      if (!enabledOf(i) ||
          (_isJar(s) && !JarSpider.supported) ||
          s.type == 13) {
        final r = await checkOne(s, enabled: enabledOf(i));
        done++;
        onProgress(done, i, r);
      } else if (_isPy(s) || _isJar(s)) {
        // jar 原生引擎串行测，避免多 dex 并发加载抢资源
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

    // 深查（首页+分类+详情）比旧版只查首页重得多：CMS 10→6、
    // JS 3→2（与 JsBridge 全局闸一致），单站 15 秒上限。
    // yw.json 151 站检测闪退后下调，宁慢勿崩。
    await Future.wait([runQueue(cmsQ, 6), runQueue(jsQ, 2), runQueue(pyQ, 1)]);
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
    resultsRevision.value++;
  }
}
