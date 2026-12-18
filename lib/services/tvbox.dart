import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';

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
    if (u.startsWith('file://')) return u;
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

  /// file:// URI → 本地路径。存量条目可能存坏（二次编码 %25XX、
  /// 裸中文未编码、% 后非十六进制），逐级兜底自愈，不抛
  /// Illegal percent encoding。
  static String filePath(String uri) {
    try {
      return Uri.parse(uri).toFilePath();
    } catch (_) {}
    var p = uri.replaceFirst(RegExp(r'^file://'), '');
    // 二次编码：%25E7%259C%258B -> %E7%9C%8B -> 中文
    for (var i = 0; i < 2 && p.contains('%'); i++) {
      final d = safeDecode(p);
      if (d == p) break;
      p = d;
    }
    return p;
  }

  static Future<dynamic> _getJson(String url) async {
    final resp = await _client
        .get(Uri.parse(normalizeUrl(url)), headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    var text = utf8.decode(resp.bodyBytes).trim();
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

  /// 导入时自动备注名：订阅 JSON name / 插件 manifest name /
  /// iDuanju 订阅 name / WeBox name / py 文件名 / m3u 标题，
  /// 取不到用文件名，再取不到用域名。拉取失败不抛错，走兜底。
  static Future<String> suggestName(String url) async {
    String fallback() {
      final uri = Uri.tryParse(normalizeUrl(url));
      final seg = uri?.pathSegments.where((s) => s.isNotEmpty).toList() ?? [];
      if (seg.isNotEmpty) {
        var f = safeDecode(seg.last);
        f = f.replaceAll(
            RegExp(r'\.(json|py|m3u8?|txt|js)$', caseSensitive: false), '');
        if (f.isNotEmpty) return f;
      }
      return uri?.host ?? url;
    }

    final path = Uri.tryParse(normalizeUrl(url))?.path.toLowerCase() ?? '';
    if (path.endsWith('.py')) return fallback();
    try {
      final resp = await _client
          .get(Uri.parse(normalizeUrl(url)), headers: {'User-Agent': _ua})
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return fallback();
      final text = utf8.decode(resp.bodyBytes, allowMalformed: true).trim();
      if (text.contains('WeBox.define')) {
        final m = RegExp(r"name\s*:\s*'([^']+)'").firstMatch(text);
        if (m != null) return m.group(1)!;
      }
      if (text.startsWith('#EXTM3U')) {
        final m = RegExp(r'(?:name|tvg-name)="([^"]+)"').firstMatch(text);
        if (m != null && m.group(1)!.trim().isNotEmpty) {
          return m.group(1)!.trim();
        }
        return fallback();
      }
      var t = text;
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
    return fallback();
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
      if (url.startsWith('file://')) {
        return parseVersion(
            await File(filePath(url)).readAsString());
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
    if (hit != null && hit.sites.isNotEmpty) return hit.sites;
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
          .toList();
      if (sites.isEmpty) return null;
      _sitesCache[url] = (sites: sites, at: at);
      return sites;
    } catch (_) {
      return null;
    }
  }

  /// 后台刷新订阅并回写缓存（同链接去重，失败静默保留旧缓存）。
  /// onUpdated 收到新站点数，供 UI 更新计数；不打扰当前页面。
  static void refreshInBackground(String url,
      {void Function(int count)? onUpdated}) {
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
  static Future<List<Site>> fetchSites(String subscriptionUrl,
      {int depth = 0, bool forceRefresh = false}) async {
    if (depth == 0 && !forceRefresh) {
      final hit = _sitesCache[subscriptionUrl];
      if (hit != null &&
          DateTime.now().difference(hit.at) <
              const Duration(minutes: 10)) {
        return hit.sites;
      }
    }
    final sites = await _fetchSitesRaw(subscriptionUrl, depth: depth);
    if (depth == 0 && sites.isNotEmpty) {
      _sitesCache[subscriptionUrl] = (sites: sites, at: DateTime.now());
      unawaited(_writeDiskCache(subscriptionUrl, sites));
    }
    return sites;
  }

  static Future<List<Site>> _fetchSitesRaw(String subscriptionUrl,
      {int depth = 0}) async {
    // 本地 py 文件 / py 文件链接：直接一个 type=3 站。
    final subPath =
        Uri.tryParse(normalizeUrl(subscriptionUrl))?.path.toLowerCase() ?? '';
    if (subscriptionUrl.startsWith('file://') || subPath.endsWith('.py')) {
      final seg = Uri.tryParse(subscriptionUrl)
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
    final rawResp = await _client
        .get(Uri.parse(normalizeUrl(subscriptionUrl)),
            headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 20));
    if (rawResp.statusCode != 200) {
      throw Exception('HTTP ${rawResp.statusCode}');
    }
    final rawText = utf8.decode(rawResp.bodyBytes).trim();
    if (rawText.startsWith('WBXJS1.')) {
      throw Exception('这是 WeBox 加密源（WBXJS1），解密方式未知，暂不支持，请用明文版');
    }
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
    // 用已拉到的原文解析，避免二次请求：带 ticket 的插件链接
    // （hub 类分发）二次拉取可能被限流/失效，且省一轮往返。
    dynamic data;
    try {
      var t = rawText;
      if (t.startsWith('\uFEFF')) t = t.substring(1);
      if (t.startsWith('<')) {
        throw Exception('链接返回的是网页不是 JSON，检查链接是否完整');
      }
      t = t
          .split('\n')
          .map((l) => l.trimLeft().startsWith('//') ? '' : l)
          .join('\n');
      data = jsonDecode(t);
    } on FormatException {
      data = await _getJson(subscriptionUrl);
    }
    // iDuanju 插件订阅 {name, plugins:[{id,name,manifest,type,...}]}：
    // video/shortdrama 转 type=7 站点（api=manifest 链接，ext=type），
    // music/comic/novel/live 暂不支持，跳过不报错。
    if (data is Map<String, dynamic> && data['plugins'] is List) {
      final sites = <Site>[];
      for (final p in (data['plugins'] as List).whereType<Map>()) {
        final type = '${p['type'] ?? ''}';
        if (type != 'video' && type != 'shortdrama') continue;
        final manifest = '${p['manifest'] ?? ''}';
        if (manifest.isEmpty) continue;
        sites.add(Site(
          key: '${p['id'] ?? manifest}',
          name: '${p['name'] ?? 'iDuanju插件'}',
          type: 7,
          api: manifest,
          ext: type,
        ));
      }
      if (sites.isEmpty) {
        throw Exception('iDuanju 订阅里没有 video/shortdrama 插件');
      }
      return sites;
    }
    // 单个 iDuanju 插件链接 {manifest, files:{main.js}}：一个站点。
    if (data is Map<String, dynamic> &&
        data['manifest'] is Map &&
        data['files'] is Map) {
      final m = data['manifest'] as Map;
      return [
        Site(
            key: '${m['id'] ?? 'idj'}',
            name: '${m['name'] ?? 'iDuanju插件'}',
            type: 7,
            api: subscriptionUrl,
            ext: '${m['type'] ?? 'video'}')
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
            ext: rawText)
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
    final sites = ((data['sites'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Site.fromJson)
        .where((s) => s.api.isNotEmpty)
        .map((s) => _resolveSite(s, subscriptionUrl))
        .toList();
    if (sites.isNotEmpty) return sites;
    // 多仓：子订阅并发拉取（6 并发）再按原序合并，串行时
    // 总耗时是各子仓之和，慢子仓拖住整个订阅进入。
    final urls = (data['urls'] as List?) ?? [];
    if (urls.isNotEmpty && depth < 2) {
      final subs = <String>[
        for (final u in urls)
          if ((u is Map ? '${u['url'] ?? ''}' : '$u').isNotEmpty)
            u is Map ? '${u['url'] ?? ''}' : '$u',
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
    final base = Uri.parse(normalizeUrl(subscriptionUrl));
    String resolve(String v) {
      final t = v.trim();
      if (t.isEmpty ||
          t.startsWith('http://') ||
          t.startsWith('https://') ||
          t.startsWith('csp_')) {
        return v;
      }
      if (t.startsWith('./') || t.startsWith('../') || t.startsWith('/')) {
        return base.resolve(t).toString();
      }
      return v;
    }

    final ext = s.ext;
    return Site(
      key: s.key,
      name: s.name,
      type: s.type,
      api: resolve(s.api),
      // ext 只有长得像路径时才解析，避免误伤 JSON 参数/规则代码
      ext: ext == null
          ? null
          : (ext.trim().startsWith('./') ||
                  ext.trim().startsWith('../') ||
                  ext.trim().startsWith('/'))
              ? resolve(ext)
              : ext,
      searchable: s.searchable,
      quickSearch: s.quickSearch,
    );
  }

  static String _api(Site site, Map<String, String> params) {
    final base = Uri.parse(site.api);
    final merged = Map<String, String>.from(base.queryParameters)
      ..addAll(params);
    return base.replace(queryParameters: merged).toString();
  }

  /// 首页：分类 + 最新列表。CMS: ?ac=list
  static Future<(List<Category>, List<Vod>)> home(Site site) async {
    final data = await _getJson(_api(site, {'ac': 'list'}));
    final cats = <Category>[];
    for (final c in (data['class'] as List?) ?? []) {
      if (c is Map<String, dynamic>) {
        cats.add(Category(
            id: '${c['type_id']}', name: (c['type_name'] ?? '') as String));
      }
    }
    final vods = ((data['list'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Vod.fromJson)
        .toList();
    return (cats, vods);
  }

  /// 分类列表。CMS: ?ac=videolist&t=<分类>&pg=<页>
  static Future<List<Vod>> category(Site site, String typeId, int page) async {
    final data = await _getJson(
        _api(site, {'ac': 'videolist', 't': typeId, 'pg': '$page'}));
    return ((data['list'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Vod.fromJson)
        .toList();
  }

  /// 详情（含选集）。CMS: ?ac=detail&ids=<id>，部分站用 ac=videolist。
  static Future<Vod?> detail(Site site, String id) async {
    for (final ac in ['detail', 'videolist']) {
      try {
        final data = await _getJson(_api(site, {'ac': ac, 'ids': id}));
        final list = ((data['list'] as List?) ?? [])
            .whereType<Map<String, dynamic>>()
            .map(Vod.fromJson)
            .toList();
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
    return ((data['list'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Vod.fromJson)
        .toList();
  }
}
