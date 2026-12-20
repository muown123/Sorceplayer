import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'plugin_guard.dart';
import 'source_router.dart';
import 'tvbox.dart';

/// 站点内容统一缓存（首页/分类第一页/详情/搜索/翻页）。
///
/// 以前只有 CMS 站在 SitePage 里有 5 分钟内存缓存，其余
/// spider（drpy/py/插件/Rex/RSS/AList/平台直连…）每次点进
/// 都从零拉一轮，杀进程后 CMS 也要重拉——「加载源慢、
/// 进入慢、每次重新加载」主要出在这里。
///
/// 现在全部源类型共用一层：
/// - 内存缓存 + 磁盘落盘（首页/分类/详情），重启后二次
///   进入先显缓存秒开；
/// - 新鲜期内（首页/分类 10 分钟、详情 30 分钟）直接用
///   缓存不发请求；过期先上屏旧内容、后台刷新覆盖
///   （stale-while-revalidate），刷新失败保留旧内容；
/// - 同站同请求在途去重：预取与点进、首页与站点页
///   并发拉同一站时共用一个 Future，不重复打源站；
/// - 空结果不缓存（源站临时空列表不许毒化缓存）。
///
/// 健康检测不走这里（source_check 直连 spider + freshProbe），
/// 缓存不会把失效源测成可用。
class SiteCache {
  static const homeFresh = Duration(minutes: 10);
  static const detailFresh = Duration(minutes: 30);

  /// 首页/分类加载规格（用户 2026-12-21 要求缩短等待）：
  /// 5 秒还没出来提示「继续等待加载」，总共不超过 15 秒，超时快速失败
  /// 并提示重试（以前插件类列表等满 30 秒）。内层请求不
  /// 取消、继续跑，迟到成功仍回写缓存，点重试多半直接
  /// 命中。等用户真人验证/新域名弹窗时暂停计时，不误杀
  /// 验证流程。健康检测不走这里，单站 20 秒规矩不变。
  static const listSlowHint = Duration(seconds: 5);
  static const listDeadline = Duration(seconds: 15);

  static Future<T> _withListDeadline<T>(Future<T> future, String what,
      {void Function()? onSlow}) {
    final completer = Completer<T>();
    var startedAt = DateTime.now();
    var hinted = false;
    final timer = Timer.periodic(const Duration(milliseconds: 250), (t) {
      if (completer.isCompleted) {
        t.cancel();
        return;
      }
      if (PluginGuard.isInteracting) {
        // 验证/弹窗期间不计时：起点顺延，提示与截止都后移。
        startedAt = DateTime.now();
        return;
      }
      final elapsed = DateTime.now().difference(startedAt);
      if (!hinted && elapsed >= listSlowHint) {
        hinted = true;
        onSlow?.call();
      }
      if (elapsed >= listDeadline) {
        t.cancel();
        completer.completeError(Exception(
            '$what加载超时（${listDeadline.inSeconds} 秒），源站响应太慢，点重试再试或换个源'));
      }
    });
    future.then((v) {
      timer.cancel();
      if (!completer.isCompleted) completer.complete(v);
    }, onError: (Object e, StackTrace st) {
      timer.cancel();
      if (!completer.isCompleted) completer.completeError(e, st);
    });
    return completer.future;
  }

  /// 磁盘缓存最长保留：超过直接当没有（源站大改版后
  /// 旧列表留太久反而误导），7 天足够覆盖日常二次进入。
  static const _diskMaxAge = Duration(days: 7);

  static String siteKey(Site s) => '${s.type}|${s.key}|${s.api}';

  static bool isFresh(DateTime at, Duration ttl) =>
      DateTime.now().difference(at) < ttl;

  // ---- 内存层 ----
  static final _homeMem =
      <String, ({List<Category> cats, List<Vod> vods, DateTime at})>{};
  static final _catMem = <String, ({List<Vod> vods, DateTime at})>{};
  static final _detailMem = <String, ({Vod vod, DateTime at})>{};
  static final _searchMem = <String, ({List<Vod> vods, DateTime at})>{};
  static final _flights = <String, Future<dynamic>>{};

  /// 在途去重：同 key 已有请求在跑就共用，跑完自动摘除。
  static Future<T> _flight<T>(String key, Future<T> Function() run) {
    final hit = _flights[key];
    if (hit != null) return hit as Future<T>;
    late final Future<T> fut;
    fut = run().whenComplete(() {
      if (identical(_flights[key], fut)) _flights.remove(key);
    });
    _flights[key] = fut;
    return fut;
  }

  // ---- Vod 序列化（vod_* 键与 CMS 原始字段一致，
  // 另带 picHeaders/backdrops 两个 Vod.fromJson 不认的字段）----
  static Map<String, dynamic> _vodJson(Vod v) => {
        'vod_id': v.id,
        'vod_name': v.name,
        'vod_pic': v.pic,
        'vod_remarks': v.remarks,
        'vod_year': v.year,
        'vod_area': v.area,
        'vod_director': v.director,
        'vod_actor': v.actor,
        'vod_content': v.content,
        'vod_play_from': v.playFrom,
        'vod_play_url': v.playUrl,
        'picHeaders': v.picHeaders,
        'backdrops': v.backdrops,
      };

  static Vod _vodFrom(Map<String, dynamic> j) {
    final base = Vod.fromJson(j);
    final headers = <String, String>{};
    final rawH = j['picHeaders'];
    if (rawH is Map) {
      rawH.forEach((k, v) => headers['$k'] = '$v');
    }
    final backdrops = <String>[
      for (final e in (j['backdrops'] as List? ?? const [])) '$e',
    ];
    if (headers.isEmpty && backdrops.isEmpty) return base;
    return Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      picHeaders: headers,
      remarks: base.remarks,
      year: base.year,
      area: base.area,
      director: base.director,
      actor: base.actor,
      content: base.content,
      playFrom: base.playFrom,
      playUrl: base.playUrl,
      backdrops: backdrops,
    );
  }

  // ---- 磁盘层 ----
  static Future<File> _file(String key) async {
    final dir = await getApplicationDocumentsDirectory();
    final name = sha256.convert(utf8.encode(key)).toString();
    return File('${dir.path}/site_cache/$name.json');
  }

  static int _writes = 0;

  static Future<void> _writeDisk(String key, Map<String, dynamic> data) async {
    try {
      final text = jsonEncode(data);
      // 单站缓存封顶 2MB，异常大列表不落盘。
      if (text.length > 2 * 1024 * 1024) return;
      final f = await _file(key);
      await f.parent.create(recursive: true);
      await f.writeAsString(text, flush: false);
      // 每 20 次写入顺手清理：过期/超量删最旧的，
      // 避免长期使用 site_cache 无界膨胀。
      if (++_writes % 20 == 0) unawaited(_prune());
    } catch (_) {}
  }

  static Future<void> _prune() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final folder = Directory('${dir.path}/site_cache');
      if (!await folder.exists()) return;
      final files = <File>[];
      await for (final e in folder.list()) {
        if (e is File) files.add(e);
      }
      final now = DateTime.now();
      final alive = <(File, DateTime)>[];
      for (final f in files) {
        final m = (await f.stat()).modified;
        if (now.difference(m) > _diskMaxAge) {
          await f.delete().catchError((_) => f);
        } else {
          alive.add((f, m));
        }
      }
      if (alive.length > 300) {
        alive.sort((a, b) => a.$2.compareTo(b.$2));
        for (final (f, _) in alive.take(alive.length - 300)) {
          await f.delete().catchError((_) => f);
        }
      }
    } catch (_) {}
  }

  static Future<Map<String, dynamic>?> _readDisk(String key) async {
    try {
      final f = await _file(key);
      if (!await f.exists()) return null;
      final data = jsonDecode(await f.readAsString());
      if (data is! Map) return null;
      final m = data.cast<String, dynamic>();
      final at = DateTime.fromMillisecondsSinceEpoch(
          (m['at'] as num?)?.toInt() ?? 0);
      if (DateTime.now().difference(at) > _diskMaxAge) return null;
      return m;
    } catch (_) {
      return null;
    }
  }

  static List<Vod> _vodsOf(Map<String, dynamic> m) => [
        for (final e in (m['vods'] as List? ?? const []))
          if (e is Map) _vodFrom(e.cast<String, dynamic>()),
      ];

  // ---- 首页 ----
  /// 只读缓存（内存优先，其次磁盘），不发网络请求。
  static Future<({List<Category> cats, List<Vod> vods, DateTime at})?>
      peekHome(Site site) async {
    final key = siteKey(site);
    final mem = _homeMem[key];
    if (mem != null) return mem;
    final m = await _readDisk('home|$key');
    if (m == null) return null;
    final cats = <Category>[
      for (final e in (m['cats'] as List? ?? const []))
        if (e is Map)
          Category(id: '${e['id'] ?? ''}', name: '${e['name'] ?? ''}'),
    ];
    final vods = _vodsOf(m);
    if (cats.isEmpty && vods.isEmpty) return null;
    final hit = (
      cats: cats,
      vods: vods,
      at: DateTime.fromMillisecondsSinceEpoch(
          (m['at'] as num?)?.toInt() ?? 0),
    );
    _homeMem[key] = hit;
    return hit;
  }

  /// 拉首页并回写缓存（在途去重）。CMS 的 onPartial
  /// 分类/列表谁先到谁先回调上屏，其余类型无此回调。
  static Future<(List<Category>, List<Vod>)> fetchHome(Site site,
      {void Function(List<Category>? cats, List<Vod>? vods)? onPartial,
      void Function()? onSlow}) {
    final key = siteKey(site);
    return _withListDeadline(
        _flight('home|$key', () async {
      final spider = await spiderForAsync(site);
      final (cats, vods) = spider != null
          ? await spider.home()
          : await TvBox.home(site, onPartial: onPartial);
      if (cats.isNotEmpty || vods.isNotEmpty) {
        _homeMem[key] = (cats: cats, vods: vods, at: DateTime.now());
        unawaited(_writeDisk('home|$key', {
          'at': DateTime.now().millisecondsSinceEpoch,
          'cats': [
            for (final c in cats) {'id': c.id, 'name': c.name},
          ],
          'vods': [for (final v in vods.take(120)) _vodJson(v)],
        }));
      }
      return (cats, vods);
        }),
        '源「${site.name}」首页/分类',
        onSlow: onSlow);
  }

  // ---- 分类（含翻页；page=1 落盘，>1 只内存）----
  static Future<({List<Vod> vods, DateTime at})?> peekCategory(
      Site site, String catId,
      {int page = 1}) async {
    final key = '${siteKey(site)}|$catId|$page';
    final mem = _catMem[key];
    if (mem != null) return mem;
    if (page != 1) return null;
    final m = await _readDisk('cat|$key');
    if (m == null) return null;
    final vods = _vodsOf(m);
    if (vods.isEmpty) return null;
    final hit = (
      vods: vods,
      at: DateTime.fromMillisecondsSinceEpoch(
          (m['at'] as num?)?.toInt() ?? 0),
    );
    _catMem[key] = hit;
    return hit;
  }

  static Future<List<Vod>> fetchCategory(Site site, String catId, int page,
      {void Function()? onSlow}) {
    final key = '${siteKey(site)}|$catId|$page';
    return _withListDeadline(
        _flight('cat|$key', () async {
      final spider = await spiderForAsync(site);
      final vods = spider != null
          ? await spider.category(catId, page)
          : await TvBox.category(site, catId, page);
      if (vods.isNotEmpty) {
        _catMem[key] = (vods: vods, at: DateTime.now());
        if (page == 1) {
          unawaited(_writeDisk('cat|$key', {
            'at': DateTime.now().millisecondsSinceEpoch,
            'vods': [for (final v in vods.take(120)) _vodJson(v)],
          }));
        }
      }
      return vods;
        }),
        '源「${site.name}」分类',
        onSlow: onSlow);
  }

  // ---- 详情 ----
  static Future<({Vod vod, DateTime at})?> peekDetail(
      Site site, String id) async {
    final key = '${siteKey(site)}|detail|$id';
    final mem = _detailMem[key];
    if (mem != null) return mem;
    final m = await _readDisk(key);
    if (m == null || m['vod'] is! Map) return null;
    final hit = (
      vod: _vodFrom((m['vod'] as Map).cast<String, dynamic>()),
      at: DateTime.fromMillisecondsSinceEpoch(
          (m['at'] as num?)?.toInt() ?? 0),
    );
    _detailMem[key] = hit;
    return hit;
  }

  static Future<Vod?> fetchDetail(Site site, String id) {
    final key = '${siteKey(site)}|detail|$id';
    // 详情同样 15 秒截止（旧版无截止，慢源能干等 30 秒+）；
    // 内层继续跑并回写缓存，点重试多半直接命中。
    return _withListDeadline(_flight(key, () async {
      final spider = await spiderForAsync(site);
      final vod = spider != null
          ? await spider.detail(id)
          : await TvBox.detail(site, id);
      if (vod != null) {
        _detailMem[key] = (vod: vod, at: DateTime.now());
        unawaited(_writeDisk(key, {
          'at': DateTime.now().millisecondsSinceEpoch,
          'vod': _vodJson(vod),
        }));
      }
      return vod;
    }), '源「${site.name}」详情');
  }

  // ---- 搜索（内存 10 分钟，同词二次搜秒出）----
  static Future<List<Vod>> search(Site site, String keyword) async {
    final kw = keyword.trim();
    final key = '${siteKey(site)}|search|$kw';
    final mem = _searchMem[key];
    if (mem != null && isFresh(mem.at, homeFresh)) return mem.vods;
    return _withListDeadline(_flight(key, () async {
      final spider = await spiderForAsync(site);
      final vods = spider != null
          ? await spider.search(kw)
          : await TvBox.search(site, kw);
      if (vods.isNotEmpty) {
        _searchMem[key] = (vods: vods, at: DateTime.now());
      }
      return vods;
    }), '源「${site.name}」搜索');
  }

  /// 订阅覆盖更新/站点配置变更后清该站缓存，
  /// 避免秒开进旧内容。内存全清，磁盘按前缀文件逐个删
  /// （文件名是哈希无法按前缀扫，靠 _diskMaxAge 与下次
  /// fetch 覆盖；这里只清内存并删首页文件）。
  static Future<void> invalidateSite(Site site) async {
    final key = siteKey(site);
    _homeMem.remove(key);
    _catMem.removeWhere((k, _) => k.startsWith('$key|'));
    _detailMem.removeWhere((k, _) => k.startsWith('$key|'));
    _searchMem.removeWhere((k, _) => k.startsWith('$key|'));
    try {
      final f = await _file('home|$key');
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}
