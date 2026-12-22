import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'encrypted_source.dart';
import 'local_files.dart';
import 'source_times.dart';

/// TVBox 订阅与 type=1 CMS API 客户端。
class TvBox {
  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  /// keep-alive 客户端：订阅/分类/详情同域请求复用连接，
  /// 省每请求一次 TLS 握手（http.get 每次新建 Client）。
  static final _client = http.Client();

  /// 规范化用户粘贴的订阅链接：补 https://，截掉 .json 后粘连的中文注释。
  static String normalizeUrl(String raw) {
    var u = raw.trim();
    // 本地文件 URI 原样返回：走 http 那套（补 https:// + encodeFull）
    // 会把中文文件名的 %XX 二次编码/校验，报 Illegal percent encoding。
    // 本地引用（相对 imported_files/… 或旧绝对 file://）：
    // 统一成相对路径存储/比较，读取时再拼当前 Documents。
    if (LocalFiles.isLocalRef(u)) return LocalFiles.storedRef(u);
    final m = RegExp(r"https?://[^\s']+|[^\s']+\.json[^\s']*")
        .firstMatch(u);
    if (m != null) u = m.group(0)!;
    final ji = u.toLowerCase().indexOf('.json');
    if (ji >= 0) {
      final rest = u.substring(ji + 5);
      // .json 后只保留 ?query，其余（中文说明等）截掉。
      // 注意：允许字符集必须包含 '?' 本身，否则 split 的首段是空串，
      // 整个 query（带 ticket 的订阅链接）会被截掉导致源站 401。
      u = u.substring(0, ji + 5) +
          (rest.startsWith('?')
              ? rest.split(RegExp(r'[^A-Za-z0-9_=&%+./?~#-]')).first
              : '');
    }
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      u = 'https://$u';
    }
    return Uri.encodeFull(u);
  }

  /// 安全解码一个 URI 组件：已解码的中文/裸 % 不抛错，原样返回。
  static String safeDecode(String s) {
    try {
      return Uri.decodeComponent(s);
    } catch (_) {
      return s;
    }
  }

  /// 相对路径按基准链接解析为绝对 URL：订阅里插件 manifest 常写
  /// 相对路径（packages/xx.idjplugin、./xx.js、/xx.json、//cdn/xx），
  /// 不解析直接 Uri.parse 会报 No host specified in URI。
  /// 已是绝对 URL / file:// / csp_ jar 名时原样返回；基准不是
  /// http(s)（本地文件订阅）时按 file:// 目录解析。
  static String resolveRelative(String base, String rel) {
    final t = rel.trim();
    if (t.isEmpty) return rel;
    if (RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(t) ||
        t.startsWith('csp_')) {
      return rel;
    }
    try {
      final b = Uri.parse(LocalFiles.isLocalRef(base)
          ? Uri.file(LocalFiles.syncPath(base)).toString()
          : normalizeUrl(base));
      if (b.host.isEmpty && b.scheme != 'file') return rel;
      return b.resolve(t).toString();
    } catch (_) {
      return rel;
    }
  }

  /// file:// URI → 本地路径。存量条目可能存坏（二次编码 %25XX、
  /// 裸中文未编码、% 后非十六进制），逐级兜底自愈，不抛
  /// Illegal percent encoding。
  static String filePath(String uri) => LocalFiles.syncPath(uri);

  /// 本地引用 -> 当前容器实际路径（旧绝对路径迁移/按名找回）。
  static Future<String> localPath(String ref) =>
      LocalFiles.resolvePath(ref);

  static Future<dynamic> _getJson(String url,
      {Duration timeout = const Duration(seconds: 15),
      DateTime? deadline}) async {
    // 检测传入 deadline：每步超时按剩余预算封顶，重试也
    // 不破单站 15 秒（旧版单次 15 秒+重试一次最坏 30 秒）。
    Duration budget() {
      if (deadline == null) return timeout;
      final r = deadline.difference(DateTime.now());
      if (r <= Duration.zero) return const Duration(milliseconds: 1);
      return r < timeout ? r : timeout;
    }
    // 流式读 + 16MB 上限：旧实现整包 bodyBytes 无界进内存，
    // 批量检测 10 路 CMS 并发时源站回巨型/异常响应叠加 OOM。
    Future<({int status, List<int> bytes})> fetchOnce() async {
      final req = http.Request('GET', Uri.parse(normalizeUrl(url)))
        ..headers['User-Agent'] = _ua;
      final streamed = await _client.send(req).timeout(budget());
      final buf = <int>[];
      await for (final chunk in streamed.stream.timeout(budget())) {
        buf.addAll(chunk);
        if (buf.length > 16 * 1024 * 1024) {
          throw Exception('响应过大（>16MB），已中止');
        }
      }
      return (status: streamed.statusCode, bytes: buf);
    }

    ({int status, List<int> bytes}) resp;
    try {
      resp = await fetchOnce();
    } catch (e) {
      if ('$e'.contains('响应过大')) rethrow;
      // 幂等 GET：连接被重置/偶发失败重试一次；检测有
      // deadline 时预算耗尽不重试，日常最坏 2×timeout。
      if (deadline != null && !DateTime.now().isBefore(deadline)) {
        rethrow;
      }
      resp = await fetchOnce();
    }
    if (resp.status != 200) {
      throw Exception('HTTP ${resp.status}');
    }
    var text = utf8.decode(resp.bytes).trim();
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    if (text.startsWith('<')) {
      throw Exception('链接返回的是网页不是 JSON，检查链接是否完整');
    }
    // 去掉 // 行注释（TVBox 订阅常见）
    text = text
        .split('\n')
        .map((l) => l.trimLeft().startsWith('//') ? '' : l)
        .join('\n');
    return jsonDecode(text);
  }

  /// 链接兜底名（文件名/域名）：同步无请求，乐观添加先显这个，
  /// 后台识别到真源名再更新。
  static String fallbackName(String url) {
    final uri = Uri.tryParse(normalizeUrl(url));
    final seg = uri?.pathSegments.where((s) => s.isNotEmpty).toList() ?? [];
    if (seg.isNotEmpty) {
      var f = safeDecode(seg.last);
      f = f.replaceAll(
          RegExp(r'\.(json|py|m3u8?|txt|js|db|sqlite3?)$',
              caseSensitive: false),
          '');
      if (f.isNotEmpty) return f;
    }
    return uri?.host ?? url;
  }

  /// 从已拉到的源原文同步解析源名（不发请求）：订阅 JSON name /
  /// 插件 manifest name / Rex title / WeBox name / m3u 标题，
  /// 取不到走 [fallbackName]。添加流程已拉过原文时用这个，
  /// 不再为取名字重复拉一次链接。
  static String nameFromText(String url, String text) {
    final t0 = text.trim();
    try {
      if (t0.contains('WidgetMetadata')) {
        final m =
            RegExp(r'title\s*:\s*["\x27]([^"\x27]+)["\x27]').firstMatch(t0);
        if (m != null) return m.group(1)!;
      }
      if (t0.contains('WeBox.define')) {
        final m = RegExp(r"name\s*:\s*'([^']+)'").firstMatch(t0);
        if (m != null) return m.group(1)!;
      }
      if (t0.startsWith('#EXTM3U')) {
        final m = RegExp(r'(?:name|tvg-name)="([^"]+)"').firstMatch(t0);
        if (m != null && m.group(1)!.trim().isNotEmpty) {
          return m.group(1)!.trim();
        }
        return fallbackName(url);
      }
      var t = t0;
      if (t.startsWith('\uFEFF')) t = t.substring(1);
      t = t
          .split('\n')
          .map((l) => l.trimLeft().startsWith('//') ? '' : l)
          .join('\n');
      final data = jsonDecode(t);
      if (data is Map) {
        final n = '${data['name'] ?? ''}'.trim();
        if (n.isNotEmpty) return n;
        if (data['manifest'] is Map) {
          final mn = '${(data['manifest'] as Map)['name'] ?? ''}'.trim();
          if (mn.isNotEmpty) return mn;
        }
        final urls = data['urls'];
        if (urls is List && urls.length == 1 && urls.first is Map) {
          final un = '${(urls.first as Map)['name'] ?? ''}'.trim();
          if (un.isNotEmpty) return un;
        }
      }
    } catch (_) {}
    return fallbackName(url);
  }

  /// 导入时自动备注名：拉原文后 [nameFromText]，拉取失败走兜底。
  /// 已有原文的调用方直接用 nameFromText，勿再走这里重复拉取。
  static Future<String> suggestName(String url) async {
    final path = LocalFiles.isLocalRef(url)
        ? LocalFiles.fileNameOf(url).toLowerCase()
        : Uri.tryParse(normalizeUrl(url))?.path.toLowerCase() ?? '';
    if (path.endsWith('.py') ||
        RegExp(r'\.(db|sqlite3?)$').hasMatch(path)) {
      return fallbackName(url);
    }
    try {
      final resp = await _client
          .get(Uri.parse(normalizeUrl(url)), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return fallbackName(url);
      return nameFromText(
          url, utf8.decode(resp.bodyBytes, allowMalformed: true));
    } catch (_) {}
    return fallbackName(url);
  }

  /// 从源原文解析版本号：JSON 的 manifest.version / version /
  /// bookSourceVersion、Venera 仓库/Legado 数组首项、JS/py 的
  /// version = 'x' / version: 'x' / @version。解析不到返回 null。
  static String? parseVersion(String text) {
    String? clean(dynamic v) {
      final s = '${v ?? ''}'.trim();
      if (s.isEmpty || s.length > 30 || s.contains(' ')) return null;
      return RegExp(r'^v?\d').hasMatch(s) ? s : null;
    }

    try {
      var t = text.trim();
      if (t.startsWith('\uFEFF')) t = t.substring(1);
      final data = jsonDecode(t);
      if (data is Map) {
        final m = data['manifest'];
        if (m is Map) {
          final v = clean(m['version']);
          if (v != null) return v;
        }
        return clean(data['version']) ?? clean(data['bookSourceVersion']);
      }
      if (data is List) {
        for (final e in data.whereType<Map>()) {
          final v = clean(e['version']) ?? clean(e['bookSourceVersion']);
          if (v != null) return v;
        }
        return null;
      }
    } catch (_) {}
    for (final re in [
      RegExp(r'@version\s+([^\s*]+)'),
      RegExp(r'bookSourceVersion["\x27]?\s*[:=]\s*["\x27]?([^"\x27,\s}]+)'),
      RegExp(r'(?<![A-Za-z])version["\x27]?\s*[:=]\s*["\x27]([^"\x27]+)["\x27]',
          caseSensitive: false),
    ]) {
      final v = clean(re.firstMatch(text)?.group(1));
      if (v != null) return v;
    }
    return null;
  }

  static String _v(String? v) {
    final s = (v ?? '').trim();
    if (s.isEmpty) return '';
    return s.toLowerCase().startsWith('v') ? s : 'v$s';
  }

  /// 覆盖弹窗的版本文案：旧→新；旧未知只显示新；新未知显示版本未知。
  static String versionLine(String? oldVersion, String? newVersion) {
    final o = _v(oldVersion), n = _v(newVersion);
    if (o.isNotEmpty && n.isNotEmpty) {
      return o == n ? '当前 $o，覆盖更新至 $n（版本相同）。' : '当前 $o，覆盖更新至 $n。';
    }
    if (n.isNotEmpty) return '覆盖更新至 $n。';
    if (o.isNotEmpty) return '当前 $o，新版本未知。';
    return '新版本未知。';
  }

  /// 拉取链接/读取本地文件并解析版本，失败返回 null（不抛错）。
  static Future<String?> fetchVersion(String url) async {
    try {
      if (LocalFiles.isLocalRef(url)) {
        final fp = await LocalFiles.resolvePath(url);
        // 本地数据库库/文件夹：二进制大文件不读全文找版本号
        if (RegExp(r'\.(db|sqlite3?)$', caseSensitive: false).hasMatch(fp) ||
            await Directory(fp).exists()) {
          return null;
        }
        return parseVersion(await LocalFiles.readText(url));
      }
      final resp = await _client
          .get(Uri.parse(normalizeUrl(url)), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return null;
      return parseVersion(utf8.decode(resp.bodyBytes, allowMalformed: true));
    } catch (_) {
      return null;
    }
  }

  // 订阅站点列表缓存：内存 10 分钟 TTL + 磁盘持久化（重启后
  // 点开订阅先显缓存秒进、后台刷新，见 cachedSites /
  // refreshInBackground）。插件类订阅 ext 含整份代码，ticket
  // 链接经代理节点拉取很慢，磁盘缓存收益最大。「全部更新」
  // 走 forceRefresh 绕过并回写磁盘。
  static final _sitesCache =
      <String, ({List<Site> sites, DateTime at})>{};
  static final _refreshing = <String>{};

  /// 已删除的单个源过滤（左滑删除，2026-12-21）：删除记录
  /// 存 SharedPreferences `deleted_sites`（键 = 订阅链接|
  /// 站点key|api，与 Store.sitePrefKey 同形；这里直读避免
  /// tvbox 反向依赖 store）。缓存里存原始列表，返回前过滤，
  /// 刷新订阅拉回的源也不会复活；搜索/选源/计数走同一
  /// 出口，数字一致。
  static Future<List<Site>> _withoutDeleted(
      String url, List<Site> sites) async {
    if (sites.isEmpty) return sites;
    try {
      final prefs = await SharedPreferences.getInstance();
      final deleted =
          (prefs.getStringList('deleted_sites') ?? const []).toSet();
      if (deleted.isEmpty) return sites;
      return sites
          .where((s) => !deleted.contains('$url|${s.key}|${s.api}'))
          .toList();
    } catch (_) {
      return sites;
    }
  }

  static Future<File> _cacheFile(String url) async {
    final dir = await getApplicationDocumentsDirectory();
    final name = sha256.convert(utf8.encode(url)).toString();
    return File('${dir.path}/sub_cache/$name.json');
  }

  static Future<void> _writeDiskCache(String url, List<Site> sites) async {
    try {
      final text = jsonEncode({
        'at': DateTime.now().millisecondsSinceEpoch,
        'sites': sites.map((s) => s.toJson()).toList(),
      });
      // 超大订阅（插件代码堆叠）不落盘，避免文档目录膨胀。
      if (text.length > 12 * 1024 * 1024) return;
      final f = await _cacheFile(url);
      await f.parent.create(recursive: true);
      await f.writeAsString(text, flush: false);
    } catch (_) {}
  }

  /// 只读缓存（内存优先，其次磁盘），不发网络请求。
  /// 无缓存/损坏/超过 30 天返回 null。命中即回填内存缓存，
  /// 时间戳保留磁盘上的，后台刷新判定不受影响。
  static Future<List<Site>?> cachedSites(String url) async {
    final hit = _sitesCache[url];
    if (hit != null && hit.sites.isNotEmpty) {
      return _withoutDeleted(url, hit.sites);
    }
    try {
      final f = await _cacheFile(url);
      if (!await f.exists()) return null;
      final data = jsonDecode(await f.readAsString());
      if (data is! Map) return null;
      final at = DateTime.fromMillisecondsSinceEpoch(
          (data['at'] as num?)?.toInt() ?? 0);
      if (DateTime.now().difference(at) > const Duration(days: 30)) {
        return null;
      }
      final sites = ((data['sites'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => Site.fromJson(e.cast<String, dynamic>()))
          .where((s) => s.api.isNotEmpty)
          // 旧缓存里 iDuanju manifest 可能是相对路径（修复前存的），
          // 按订阅链接解析自愈，不必等后台刷新才可用。
          .map((s) => _resolveSite(s, url))
          .toList();
      // 旧缓存自愈：本地单插件文件曾被存成 type=3 py 站
      // （api=file://…/imported_files/io.dramasq.kr.json，
      // 容器 UUID 已变），打开/检测都报爬虫类型不支持。
      // 先把 api 迁移为相对路径，再读当前 Documents 里的
      // 文件按 siteFromText 重新判定（与打开/检测路径一致）。
      for (var i = 0; i < sites.length; i++) {
        var s = sites[i];
        if (LocalFiles.isLocalRef(s.api)) {
          s = Site(
              key: s.key,
              name: s.name,
              type: s.type,
              api: LocalFiles.storedRef(s.api),
              ext: s.ext,
              searchable: s.searchable,
              quickSearch: s.quickSearch,
              version: s.version);
          sites[i] = s;
        }
        if (s.type == 3 &&
            LocalFiles.isLocalRef(s.api) &&
            !s.api.toLowerCase().endsWith('.py')) {
          try {
            final text = await LocalFiles.readText(s.api);
            final healed = siteFromText(s.api, text);
            if (healed != null) sites[i] = healed;
          } catch (_) {
            // 文件真丢了/enc 加密：保留原站，检测/打开时
            // 由 resolveSite 给明确提示，不在这里吞掉。
          }
        }
      }
      if (sites.isEmpty) return null;
      _sitesCache[url] = (sites: sites, at: at);
      // 存量子源首次见到补记添加时间（后台，不阻塞秒开）；
      // 缓存内容与时间表签名不一致说明期间更新过，同样对账。
      unawaited(SourceTimes.reconcileSites(url, sites));
      return _withoutDeleted(url, sites);
    } catch (_) {
      return null;
    }
  }

  /// 订阅缓存年龄（内存时间戳，磁盘命中时已回填）；
  /// 无缓存返回 null。
  static Duration? cacheAge(String url) {
    final hit = _sitesCache[url];
    return hit == null ? null : DateTime.now().difference(hit.at);
  }

  /// 后台刷新订阅并回写缓存（同链接去重，失败静默保留旧缓存）。
  /// onUpdated 收到新站点数，供 UI 更新计数；不打扰当前页面。
  /// 节流：缓存未满 30 分钟不刷新——以前每次点进订阅都
  /// 后台全量重拉一遍大 JSON，与点站加载抢带宽/连接，
  /// 表现为进入慢；订阅内容半小时内极少变化，覆盖更新
  /// 走 forceRefresh 不受此限。
  static void refreshInBackground(String url,
      {void Function(int count)? onUpdated,
      Duration minAge = const Duration(minutes: 30)}) {
    final age = cacheAge(url);
    if (age != null && age < minAge) return;
    if (!_refreshing.add(url)) return;
    unawaited(() async {
      try {
        final sites = await fetchSites(url, forceRefresh: true);
        onUpdated?.call(sites.length);
      } catch (_) {
        // 离线/源站故障：旧缓存继续可用，下次进入再试。
      } finally {
        _refreshing.remove(url);
      }
    }());
  }

  /// 覆盖更新/删除订阅后清缓存，避免秒开进旧站点列表。
  static Future<void> invalidateCache(String url) async {
    _sitesCache.remove(url);
    try {
      final f = await _cacheFile(url);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// 拉取订阅 JSON，返回站点列表。支持单仓 {sites:[]} 与多仓 {urls:[{name,url}]}。
  static final _fetchFlights = <String, Future<List<Site>>>{};

  static Future<List<Site>> fetchSites(String subscriptionUrl,
      {int depth = 0, bool forceRefresh = false}) async {
    if (depth == 0 && !forceRefresh) {
      final hit = _sitesCache[subscriptionUrl];
      if (hit != null &&
          DateTime.now().difference(hit.at) <
              const Duration(minutes: 10)) {
        return _withoutDeleted(subscriptionUrl, hit.sites);
      }
    }
    // 在途去重：选源展开/分区解析/后台刷新并发拉同一
    // 订阅时共用一个请求，不重复下载大 JSON。
    if (depth == 0) {
      final flight = _fetchFlights[subscriptionUrl];
      if (flight != null) {
        return _withoutDeleted(subscriptionUrl, await flight);
      }
      late final Future<List<Site>> fut;
      fut = _fetchAndCache(subscriptionUrl).whenComplete(() {
        if (identical(_fetchFlights[subscriptionUrl], fut)) {
          _fetchFlights.remove(subscriptionUrl);
        }
      });
      _fetchFlights[subscriptionUrl] = fut;
      return _withoutDeleted(subscriptionUrl, await fut);
    }
    return _fetchSitesRaw(subscriptionUrl, depth: depth);
  }

  static Future<List<Site>> _fetchAndCache(String subscriptionUrl) async {
    final sites = await _fetchSitesRaw(subscriptionUrl, depth: 0);
    if (sites.isNotEmpty) {
      _sitesCache[subscriptionUrl] = (sites: sites, at: DateTime.now());
      unawaited(_writeDiskCache(subscriptionUrl, sites));
      // 源时间对账（后台不阻塞返回）：子源首次见到记添加、
      // 定义变化记更新；订阅内容确有变化时订阅本身记更新
      // 时间（首次建表不算，见 SourceTimes.reconcileSites）。
      unawaited(() async {
        if (await SourceTimes.reconcileSites(subscriptionUrl, sites)) {
          await SourceTimes.markSubscriptionUpdated(subscriptionUrl);
        }
      }());
    }
    return sites;
  }

  /// RSS / AList 配置原文 -> 单站点（type 11=RSS，10=AList）。
  /// 不是这两类返回 null，走原订阅解析。
  /// 内容识别单站点（HG/iDuanju/WeBox/Rex/RSS/AList），
  /// 打开与健康检测共用同一判定，勿在别处另写一套。
  /// FongMi WebHome 首页标记（靠 fm SDK 桥工作）。
  static bool isWebHome(String text) =>
      text.contains('WEBHOME_CONFIG') || text.contains('fongmiBridge');

  static String? htmlTitle(String text) => RegExp(
          r'<title[^>]*>([^<]+)</title>', caseSensitive: false)
      .firstMatch(text)
      ?.group(1)
      ?.trim();

  static Site? siteFromText(String origin, String rawText) {
    final t = rawText.trim();
    // WebHome 首页（本地 .html / 链接原文）：type=13 网页站，
    // ext=webhome 标记，打开时注入 fm 桥（见 HtmlPage），
    // 名字取 <title>。不当普通网页进浏览器预览降级。
    if ((t.toLowerCase().startsWith('<!doctype html') ||
            t.toLowerCase().startsWith('<html')) &&
        isWebHome(t)) {
      final title = htmlTitle(t);
      return Site(
          key: 'webhome:$origin',
          name: (title == null || title.isEmpty) ? 'WebHome 首页' : title,
          type: 13,
          api: origin,
          ext: 'webhome');
    }
    if ((t.startsWith('<?xml') || t.startsWith('<rss') ||
            t.startsWith('<feed')) &&
        (t.contains('<rss') || t.contains('<feed') ||
            t.contains('<channel'))) {
      final title = RegExp(r'<title>(?:<!\[CDATA\[)?([^<\]]+)')
          .firstMatch(t)
          ?.group(1)
          ?.trim();
      return Site(
          key: 'rss:$origin',
          name: (title == null || title.isEmpty) ? 'RSS订阅' : title,
          type: 11,
          api: origin,
          ext: LocalFiles.isLocalRef(origin) ? t : null);
    }
    // 加密只认文件头/.webox.enc/.sjs，种类与提示一一对应；
    // 文件名带 enc 的明文不拦，走下面正常识别。
    final encMsg = EncryptedSource.messageOf(t, name: origin);
    if (encMsg != null) throw Exception(encMsg);
    if (t.contains('WidgetMetadata')) {
      final title = RegExp(r'title\s*:\s*["\x27]([^"\x27]+)["\x27]')
          .firstMatch(t)
          ?.group(1);
      final id = RegExp(r'id\s*:\s*["\x27]([^"\x27]+)["\x27]')
          .firstMatch(t)
          ?.group(1);
      return Site(
          key: id ?? 'rex',
          name: title ?? 'Rex模块',
          type: 8,
          api: origin,
          ext: t);
    }
    if (t.contains('WeBox.define')) {
      final nameM = RegExp(r"name\s*:\s*'([^']+)'").firstMatch(t);
      final idM = RegExp(r"id\s*:\s*'([^']+)'").firstMatch(t);
      return Site(
          key: idM?.group(1) ?? 'webox',
          name: nameM?.group(1) ?? 'WeBox源',
          type: 6,
          api: origin,
          ext: t);
    }
    // CatVod/FongMi JS 爬虫（export default __spider，方法
    // init/home/homeVod/category/detail/play/search，混淆后
    // 方法名仍是明文键，如 manko.js）：type=17，源码存 ext，
    // 名字取文件名（不改名）。
    final isCatvodJs = t.contains('__spider') ||
        ((t.contains('homeVod') || t.contains('category')) &&
            t.contains('detail') &&
            t.contains('search') &&
            (t.contains('export default') ||
                t.contains('module.exports')));
    if (isCatvodJs) {
      var name = LocalFiles.isLocalRef(origin)
          ? LocalFiles.fileNameOf(origin)
          : (Uri.tryParse(origin)?.pathSegments.lastOrNull ?? 'JS源');
      name = safeDecode(name)
          .replaceAll(RegExp(r'\.js$', caseSensitive: false), '');
      return Site(
          key: 'catvod:$origin',
          name: name.isEmpty ? 'JS源' : name,
          type: 17,
          api: origin,
          ext: t);
    }
    try {
      final j = jsonDecode(t);
      if (j is Map) {
        final m = j.cast<String, dynamic>();
        // 单个 HGhubX 插件 {schemaVersion,manifest,code}：
        // 一个 type=5 站直接打开，不能当订阅/py 爬虫。
        if (m['manifest'] is Map && m['code'] is String) {
          final mf = (m['manifest'] as Map).cast<String, dynamic>();
          return Site(
              key: '${mf['id'] ?? 'hg'}',
              name: '${mf['name'] ?? 'HG插件'}',
              type: 5,
              api: origin,
              ext: t,
              version: '${mf['version'] ?? ''}');
        }
        // 单个 iDuanju 插件 {manifest,files}
        if (m['manifest'] is Map && (m['files'] is Map || m['files'] is List)) {
          final mf = (m['manifest'] as Map).cast<String, dynamic>();
          return Site(
              key: '${mf['id'] ?? 'idj'}',
              name: '${mf['name'] ?? 'iDuanju插件'}',
              type: 7,
              api: origin,
              ext: '${mf['type'] ?? 'video'}',
              version: '${mf['version'] ?? ''}');
        }
        final isAlist = m.containsKey('alist') ||
            '${m['type'] ?? ''}'.toLowerCase() == 'alist' ||
            (m['server'] is String && m['username'] != null);
        if (isAlist) {
          final server =
              '${m['server'] ?? m['address'] ?? m['url'] ?? m['alist'] ?? ''}'
                  .trim();
          if (server.startsWith('http')) {
            return Site(
                key: 'alist:$server',
                name: '${m['name'] ?? Uri.tryParse(server)?.host ?? 'AList'}',
                type: 10,
                api: server,
                ext: t);
          }
        }
      }
    } catch (_) {}
    // 识别不出就是识别不出：返回 null 由调用方按真实原因
    // 提示（格式无法识别等），不因文件名带 enc 猜加密。
    return null;
  }

  static Future<List<Site>> _fetchSitesRaw(String subscriptionUrl,
      {int depth = 0}) async {
    // Emby/Jellyfin 服务器：订阅链接形如 emby://http://host:8096
    // （添加服务器时生成），展开为一个 type=9 站，账号/token
    // 在源配置里（键=服务器地址）。
    if (subscriptionUrl.startsWith('emby://') ||
        subscriptionUrl.startsWith('jellyfin://')) {
      final server = subscriptionUrl
          .replaceFirst(RegExp(r'^(emby|jellyfin)://'), '');
      final host = Uri.tryParse(server)?.host ?? server;
      return [
        Site(key: 'emby:$host', name: host, type: 9, api: server)
      ];
    }
    // 本地引用统一相对路径（旧绝对容器路径在此迁移），
    // 后续 Site.api 只存相对引用，读取拼当前 Documents。
    final isLocal = LocalFiles.isLocalRef(subscriptionUrl);
    if (isLocal) subscriptionUrl = LocalFiles.storedRef(subscriptionUrl);
    final subPath = isLocal
        ? LocalFiles.fileNameOf(subscriptionUrl).toLowerCase()
        : Uri.tryParse(normalizeUrl(subscriptionUrl))?.path.toLowerCase() ??
            '';
    // AiniPlayer 式数据库文件夹：订阅是本地目录，递归扫 .db，
    // 每库一个 type=12 站（全球丽影库/女优库放同一文件夹也行）。
    if (isLocal) {
      final dirPath = await LocalFiles.resolvePath(subscriptionUrl);
      if (await Directory(dirPath).exists()) {
        final dbs = <File>[];
        await for (final e in Directory(dirPath)
            .list(recursive: true, followLinks: false)) {
          if (e is File &&
              RegExp(r'\.(db|sqlite3?)$', caseSensitive: false)
                  .hasMatch(e.path) &&
              !e.path.endsWith('.sorce-cache.json')) {
            dbs.add(e);
            if (dbs.length >= 50) break;
          }
        }
        if (dbs.isEmpty) {
          throw Exception('该文件夹里没有 .db 数据库文件');
        }
        dbs.sort((a, b) => a.path.compareTo(b.path));
        return [
          for (final f in dbs)
            Site(
                key: 'sqlite:${LocalFiles.storedRef(f.path)}',
                name: f.uri.pathSegments.last.replaceAll(
                    RegExp(r'\.(db|sqlite3?)$', caseSensitive: false), ''),
                type: 12,
                api: LocalFiles.storedRef(f.path))
        ];
      }
    }
    // SQLite 本地源库 .db：一个 type=12 站（文件导入/链接下载后）。
    if (RegExp(r'\.(db|sqlite3?)$').hasMatch(subPath)) {
      final seg = isLocal
          ? [LocalFiles.fileNameOf(subscriptionUrl)]
          : Uri.tryParse(subscriptionUrl)
                  ?.pathSegments
                  .where((e) => e.isNotEmpty)
                  .toList() ??
              [];
      final name = seg.isEmpty
          ? '本地源库'
          : safeDecode(seg.last).replaceAll(
              RegExp(r'\.(db|sqlite3?)$', caseSensitive: false), '');
      return [
        Site(key: 'sqlite:$subscriptionUrl', name: name, type: 12, api: subscriptionUrl)
      ];
    }
    // 本地/远程 HTML：一个 type=13 网页站，WebView 打开。
    if (subPath.endsWith('.html') || subPath.endsWith('.htm')) {
      final seg = isLocal
          ? LocalFiles.fileNameOf(subscriptionUrl)
          : Uri.tryParse(subscriptionUrl)?.pathSegments.last ?? 'HTML';
      return [
        Site(
            key: 'html:$subscriptionUrl',
            name: safeDecode(seg),
            type: 13,
            api: subscriptionUrl)
      ];
    }
    // 本地 py 文件 / py 文件链接：直接一个 type=3 站。
    if (isLocal && subPath.endsWith('.js')) {
      // 本地 Rex 模块文件：读代码识别，明文存 ext；
      // 文件丢了按缺失提示，确凿加密按种类提示。
      final code = await LocalFiles.readText(subscriptionUrl);
      final encMsg =
          EncryptedSource.messageOf(code, name: subscriptionUrl);
      if (encMsg != null) throw Exception(encMsg);
      if (code.contains('WidgetMetadata')) {
        final title = RegExp(r'title\s*:\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(code)
            ?.group(1);
        final id = RegExp(r'id\s*:\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(code)
            ?.group(1);
        return [
          Site(
              key: id ?? 'rex',
              name: title ?? 'Rex模块',
              type: 8,
              api: subscriptionUrl,
              ext: code)
        ];
      }
      // WeBox 明文等同样走统一识别（加密已在上面按文件头抛错）
      final jsSite = siteFromText(subscriptionUrl, code);
      if (jsSite != null) return [jsSite];
    }
    if (isLocal && !subPath.endsWith('.py')) {
      // 本地导入的 HG/RSS/AList 等配置文件：读内容识别成
      // 对应站点，不能一律当 py 源。文件缺失/加密不吞：
      // 明确提示重新导入/导入明文版。
      final text = await LocalFiles.readText(subscriptionUrl);
      final site = siteFromText(subscriptionUrl, text);
      if (site != null) return [site];
      // 内容识别不出且不是 py：不伪装成 py 站报类型不支持，
      // 直接说明格式问题（确凿加密已在 siteFromText 抛错）。
      if (!subPath.endsWith('.json') && !subPath.endsWith('.txt')) {
        throw Exception(
            '本地源文件「${LocalFiles.fileNameOf(subscriptionUrl)}」'
            '格式无法识别，请确认文件完整后重新导入');
      }
    }
    if (subPath.endsWith('.py')) {
      final seg = isLocal
          ? [LocalFiles.fileNameOf(subscriptionUrl)]
          : Uri.tryParse(subscriptionUrl)
                  ?.pathSegments
                  .where((s) => s.isNotEmpty)
                  .toList() ??
              [];
      final name = seg.isEmpty
          ? 'py源'
          : safeDecode(seg.last)
              .replaceAll(RegExp(r'\.py$', caseSensitive: false), '');
      return [
        Site(
            key: name,
            name: name,
            type: 3,
            api: subscriptionUrl,
            ext: null)
      ];
    }
    // HGhubX 插件 / WeBox 明文源：先拉原文识别，不是 TVBox 订阅结构。
    // 本地订阅文件（zip 包内 vod.json 等）：读本地原文走同一套
    // sites/urls 解析，相对 api（./xx.py）按本地目录解析；
    // 以前本地 .json 被误当 py 站，vod.json 根本进不去。
    final String rawText;
    if (isLocal) {
      rawText = (await LocalFiles.readText(subscriptionUrl)).trim();
    } else {
      final rawResp = await _client
          .get(Uri.parse(normalizeUrl(subscriptionUrl)),
              headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (rawResp.statusCode != 200) {
        throw Exception('HTTP ${rawResp.statusCode}');
      }
      rawText = utf8.decode(rawResp.bodyBytes).trim();
    }
    // siteFromText 内已按文件头/.webox.enc/.sjs 判加密并抛提示
    final textSite = siteFromText(subscriptionUrl, rawText);
    if (textSite != null) return [textSite];
    if (rawText.contains('WeBox.define')) {
      final nameM = RegExp(r"name\s*:\s*'([^']+)'").firstMatch(rawText);
      final idM = RegExp(r"id\s*:\s*'([^']+)'").firstMatch(rawText);
      return [
        Site(
            key: idM?.group(1) ?? 'webox',
            name: nameM?.group(1) ?? 'WeBox源',
            type: 6,
            api: subscriptionUrl,
            ext: rawText)
      ];
    }
    if (rawText.contains('WidgetMetadata')) {
      final title = RegExp(r'title\s*:\s*["\x27]([^"\x27]+)["\x27]')
          .firstMatch(rawText)
          ?.group(1);
      final id = RegExp(r'id\s*:\s*["\x27]([^"\x27]+)["\x27]')
          .firstMatch(rawText)
          ?.group(1);
      return [
        Site(
            key: id ?? 'rex',
            name: title ?? 'Rex模块',
            type: 8,
            api: subscriptionUrl,
            ext: rawText)
      ];
    }
    // 用已拉到的原文解析，避免二次请求：带 ticket 的插件链接
    // （hub 类分发）二次拉取可能被限流/失效，且省一轮往返。
    dynamic data;
    try {
      var t = rawText;
      if (t.startsWith('\uFEFF')) t = t.substring(1);
      if (t.startsWith('<')) {
        // 订阅/源返回 HTML：不白屏，转成 HTML 网页站（type=13）
        // 在 App 内 WebView 打开，可提取视频/图片。WebHome
        // 首页带 fm 桥标记+页面标题，打开时注入桥真工作。
        final webHome = isWebHome(t);
        final title = htmlTitle(t);
        return [
          Site(
              key: webHome ? 'webhome:$subscriptionUrl' : 'html',
              name: (title == null || title.isEmpty)
                  ? (webHome ? 'WebHome 首页' : 'HTML 网页')
                  : title,
              type: 13,
              api: subscriptionUrl,
              ext: webHome ? 'webhome' : null)
        ];
      }
      t = t
          .split('\n')
          .map((l) => l.trimLeft().startsWith('//') ? '' : l)
          .join('\n');
      data = jsonDecode(t);
    } on FormatException {
      if (isLocal) {
        throw Exception('本地订阅文件不是有效的 JSON，请确认文件完整后重新导入');
      }
      data = await _getJson(subscriptionUrl);
    }
    // iDuanju 插件订阅 {name, plugins:[{id,name,manifest,type,...}]}：
    // 已支持 type 全转 type=7 站点（api=manifest 链接，ext=type）；
    // music/comic/novel/audiobook 点开由 SitePage 转对应媒体页
    // （纯音乐订阅如音源缝合版不再整订阅报错）。不支持的 type
    // 跳过计数，不整订阅失败。
    if (data is Map<String, dynamic> && data['plugins'] is List) {
      final sites = <Site>[];
      final seenTypes = <String>{};
      var skipped = 0;
      for (final p in (data['plugins'] as List).whereType<Map>()) {
        final type = '${p['type'] ?? ''}'.trim().toLowerCase();
        if (type.isNotEmpty) seenTypes.add(type);
        if (!const {
          'video',
          'shortdrama',
          'music',
          'comic',
          'novel',
          'audiobook'
        }.contains(type)) {
          skipped++;
          continue;
        }
        final manifestRaw =
            '${p['manifest'] ?? p['url'] ?? p['downloadUrl'] ?? ''}';
        if (manifestRaw.isEmpty) continue;
        // manifest 常是相对订阅链接的路径（packages/xx.idjplugin），
        // 必须按订阅 URL 解析，否则点开报 No host in URI。
        final manifest = resolveRelative(subscriptionUrl, manifestRaw);
        sites.add(Site(
          key: '${p['id'] ?? manifest}',
          name: '${p['name'] ?? 'iDuanju插件'}',
          type: 7,
          api: manifest,
          ext: type,
          version: '${p['version'] ?? ''}',
        ));
      }
      if (sites.isEmpty) {
        throw Exception('iDuanju 订阅里没有可用的插件'
            '（插件类型：${seenTypes.isEmpty ? '未标注' : seenTypes.join('/')}，'
            '跳过不支持的 $skipped 个）');
      }
      return sites;
    }
    // 单个 iDuanju 插件链接 {manifest, files:{main.js}}：一个站点。
    if (data is Map<String, dynamic> &&
        data['manifest'] is Map &&
        (data['files'] is Map || data['files'] is List)) {
      final m = data['manifest'] as Map;
      return [
        Site(
            key: '${m['id'] ?? 'idj'}',
            name: '${m['name'] ?? 'iDuanju插件'}',
            type: 7,
            api: subscriptionUrl,
            ext: '${m['type'] ?? 'video'}',
            version: '${m['version'] ?? ''}')
      ];
    }
    // HGhubX 同族插件格式 {schemaVersion, manifest, code, updateUrls}
    // （含 hub 分发的带 ticket 链接）：作为一个站点加入，ext 存原文。
    if (data is Map<String, dynamic> &&
        data['manifest'] is Map &&
        data['code'] is String) {
      final m = data['manifest'] as Map;
      return [
        Site(
            key: '${m['id'] ?? 'hg'}',
            name: '${m['name'] ?? 'HG插件'}',
            type: 5,
            api: subscriptionUrl,
            ext: rawText,
            version: '${m['version'] ?? ''}')
      ];
    }
    if (data is List) {
      return data
          .whereType<Map<String, dynamic>>()
          .map(Site.fromJson)
          .where((s) => s.api.isNotEmpty)
          .map((s) => _resolveSite(s, subscriptionUrl))
          .toList();
    }
    if (data is! Map<String, dynamic>) throw Exception('订阅格式不正确');
    // 顶层 spider = jar 爬虫包（url 或 url;md5），挂到每个
    // 没自带 jar 的站点上，安卓 jar 引擎下载加载用。
    final topJar = '${data['spider'] ?? ''}'.trim();
    final sites = ((data['sites'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Site.fromJson)
        .where((s) => s.api.isNotEmpty)
        .map((s) => _resolveSite(
            s.jar.isEmpty && topJar.isNotEmpty
                ? Site(
                    key: s.key,
                    name: s.name,
                    type: s.type,
                    api: s.api,
                    ext: s.ext,
                    searchable: s.searchable,
                    quickSearch: s.quickSearch,
                    version: s.version,
                    jar: topJar)
                : s,
            subscriptionUrl))
        .toList();
    if (sites.isNotEmpty) return sites;
    // 多仓：子订阅并发拉取（6 并发）再按原序合并，串行时
    // 总耗时是各子仓之和，慢子仓拖住整个订阅进入。
    final urls = (data['urls'] as List?) ?? [];
    if (urls.isNotEmpty && depth < 2) {
      final subs = <String>[
        for (final u in urls)
          if ((u is Map ? '${u['url'] ?? ''}' : '$u').isNotEmpty)
            resolveRelative(subscriptionUrl,
                u is Map ? '${u['url'] ?? ''}' : '$u'),
      ];
      final parts = List<List<Site>?>.filled(subs.length, null);
      var next = 0;
      Future<void> worker() async {
        while (next < subs.length) {
          final i = next++;
          try {
            parts[i] = await fetchSites(subs[i], depth: depth + 1);
          } catch (_) {}
        }
      }

      await Future.wait(
          List.generate(subs.length.clamp(1, 6), (_) => worker()));
      final all = [for (final p in parts) ...?p];
      if (all.isNotEmpty) return all;
      throw Exception('多仓订阅的子链接都拉取失败');
    }
    return sites;
  }


  /// 把站点 api/ext 里的相对路径（./dr/lib/drpy2.min.js、./dr/js/xx.js、
  /// ./xx.py 等）按订阅链接所在目录解析为绝对 URL；已是绝对 URL、
  /// csp_ jar 名、或 ext 为 JSON/代码字符串时原样保留。
  static Site _resolveSite(Site s, String subscriptionUrl) {
    bool pathLike(String v) {
      final t = v.trim();
      if (t.isEmpty ||
          RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(t) ||
          t.startsWith('csp_') ||
          t.startsWith('{') ||
          t.startsWith('[')) {
        return false;
      }
      // ./ ../ / 开头，或裸相对路径 packages/xx.idjplugin、dr/js/xx.js
      return t.startsWith('./') ||
          t.startsWith('../') ||
          t.startsWith('/') ||
          (t.contains('/') && !t.contains(' '));
    }

    final ext = s.ext;
    return Site(
      key: s.key,
      name: s.name,
      type: s.type,
      api: pathLike(s.api) ? resolveRelative(subscriptionUrl, s.api) : s.api,
      // ext 只有长得像路径时才解析，避免误伤 JSON 参数/规则代码
      ext: ext == null
          ? null
          : pathLike(ext)
              ? resolveRelative(subscriptionUrl, ext)
              : ext,
      searchable: s.searchable,
      quickSearch: s.quickSearch,
      version: s.version,
      // jar 可能是相对路径（./spider.jar;md5），解析 url 部分
      jar: s.jar.isEmpty
          ? ''
          : () {
              final parts = s.jar.split(';');
              final u = parts.first.trim();
              final resolved =
                  pathLike(u) ? resolveRelative(subscriptionUrl, u) : u;
              return parts.length > 1
                  ? '$resolved;${parts.sublist(1).join(';')}'
                  : resolved;
            }(),
    );
  }

  static String _api(Site site, Map<String, String> params) {
    final base = Uri.parse(site.api);
    final merged = Map<String, String>.from(base.queryParameters)
      ..addAll(params);
    return base.replace(queryParameters: merged).toString();
  }

  /// CMS 影片解析：封面常是相对路径 / 协议相对 //cdn / 带
  /// &amp; 实体 / 空格中文，不规范化 CoverImage 直接判不可缓存
  /// 走 Image.network 必失败（封面大面积不显示的主因之一）。
  /// 防盗链 Referer 用站点域名根（图片域名根很多站不认）。
  static Vod _vod(Site site, Map<String, dynamic> j) {
    final v = Vod.fromJson(j);
    var pic = v.pic.replaceAll('&amp;', '&').trim();
    if (pic.startsWith('//')) pic = 'https:$pic';
    if (pic.isNotEmpty && !pic.startsWith('http')) {
      pic = resolveRelative(site.api, pic);
    }
    if (pic.contains(' ') || pic.runes.any((r) => r > 127)) {
      pic = Uri.encodeFull(pic);
    }
    final apiUri = Uri.tryParse(site.api);
    final referer = (apiUri != null && apiUri.host.isNotEmpty)
        ? '${apiUri.scheme}://${apiUri.host}/'
        : '';
    return Vod(
      id: v.id,
      name: v.name,
      pic: pic,
      picHeaders: referer.isEmpty ? const {} : {'Referer': referer},
      remarks: v.remarks,
      year: v.year,
      area: v.area,
      director: v.director,
      actor: v.actor,
      content: v.content,
      playFrom: v.playFrom,
      playUrl: v.playUrl,
      backdrops: v.backdrops,
    );
  }

  static List<Vod> _vods(Site site, dynamic data) =>
      ((data is Map ? data['list'] : null) as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .map((j) => _vod(site, j))
          .toList();

  /// 首页：分类 + 最新列表并行拉（ac=list 拿分类、ac=videolist
  /// 拿最新），谁先到谁先经 onPartial 上屏，不串行等两轮；
  /// 不少 CMS 的 ac=list 只回分类不回 list，旧实现首页直接
  /// 「暂无内容」。任一失败用另一路结果兜底，两路都失败才抛。
  static Future<(List<Category>, List<Vod>)> home(Site site,
      {void Function(List<Category>? cats, List<Vod>? vods)? onPartial,
      DateTime? deadline}) async {
    List<Category>? cats;
    List<Vod>? vods;
    Object? firstError;
    Future<void> loadCats() async {
      try {
        final data =
            await _getJson(_api(site, {'ac': 'list'}), deadline: deadline);
        cats = <Category>[];
        for (final c in (data['class'] as List?) ?? []) {
          if (c is Map<String, dynamic>) {
            cats!.add(Category(
                id: '${c['type_id']}',
                name: '${c['type_name'] ?? ''}'));
          }
        }
        // ac=list 自带 list 时先上屏，videolist 到达再覆盖
        final own = _vods(site, data);
        if (own.isNotEmpty && vods == null) {
          vods = own;
          onPartial?.call(cats, vods);
        } else {
          onPartial?.call(cats, null);
        }
      } catch (e) {
        firstError ??= e;
      }
    }

    Future<void> loadLatest() async {
      try {
        final data =
            await _getJson(_api(site, {'ac': 'videolist', 'pg': '1'}),
                deadline: deadline);
        final list = _vods(site, data);
        if (list.isNotEmpty || vods == null) {
          vods = list;
          onPartial?.call(null, vods);
        }
      } catch (e) {
        firstError ??= e;
      }
    }

    await Future.wait([loadCats(), loadLatest()]);
    if (cats == null && vods == null) {
      throw firstError ?? Exception('站点首页加载失败');
    }
    return (cats ?? [], vods ?? []);
  }

  /// 分类列表。CMS: ?ac=videolist&t=<分类>&pg=<页>
  static Future<List<Vod>> category(Site site, String typeId, int page,
      {DateTime? deadline}) async {
    final data = await _getJson(
        _api(site, {'ac': 'videolist', 't': typeId, 'pg': '$page'}),
        deadline: deadline);
    return _vods(site, data);
  }

  /// 详情（含选集）。CMS: ?ac=detail&ids=<id>，部分站用 ac=videolist。
  static Future<Vod?> detail(Site site, String id,
      {DateTime? deadline}) async {
    for (final ac in ['detail', 'videolist']) {
      try {
        final data =
            await _getJson(_api(site, {'ac': ac, 'ids': id}), deadline: deadline);
        final list = _vods(site, data);
        if (list.isNotEmpty && (list.first.playUrl ?? '').isNotEmpty) {
          return list.first;
        }
        if (list.isNotEmpty && ac == 'videolist') return list.first;
      } catch (_) {
        // 换下一种 ac 重试
      }
    }
    return null;
  }

  /// 搜索。CMS: ?ac=videolist&wd=<关键词>
  static Future<List<Vod>> search(Site site, String keyword) async {
    final data = await _getJson(_api(site, {'ac': 'videolist', 'wd': keyword}));
    return _vods(site, data);
  }
}
