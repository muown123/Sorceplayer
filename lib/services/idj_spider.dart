import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'spider.dart';
import 'local_files.dart';

/// iDuanju 插件源（Site.type=7）。
///
/// 订阅格式 {name, plugins:[{id,name,manifest,type,adult,version}]}；
/// manifest 链接返回 {manifest:{entry,capabilities,...},
/// files:{"main.js": 代码}}。main.js 是 `export default (() => {...})()`
/// 的 async 插件，顶部 `const __H = host` 是宿主兼容层入口，插件
/// 内部再把旧 module API（catalogPage/detail/resolveMedia 等）适配成
/// home/category/search/detail/play。宿主接口（__H）：
/// - http.request/get/post：async，{url,method,headers,cookies,body,
///   bodyType,responseType,redirect,timeout} → {status,body,headers,url}
/// - storage.get/set/remove：同步，字符串值
/// - crypto.md5/sha1/sha256/sha512(base64,{in,out}) → base64；
///   crypto.aes({op,mode:cbc|gcm,key,iv,aad,data,padding:'none'}) → base64；
///   crypto.randomHex(n) → hex
/// - codec.gunzip(base64) → 文本；url.resolve(base,rel)；error/log/settings
///
/// 与 HGhubX 对比：HG 是同步 host.fetch + module.exports；iDuanju 是
/// async 方法 + Promise http。两者共用 JsBridge 重放桥：async 函数里
/// __hostCall 抛 __need 变成 rejected promise，__pendingNeed 机制
/// 兑现后按序号缓存重放，语义与 WeBox async 源一致。
///
/// Site.api = manifest 链接，Site.ext = 插件 type（video/shortdrama）。
/// 点开站点时才拉 manifest（静态缓存，同进程内只拉一次）。
class IdjSpider implements Spider {
  @override
  final String name;
  final String manifestUrl;
  // storage（章节缓存）须跨调用持久：bridge 按 manifestUrl 静态共享，
  // 否则 detail 存的章节表在 pages/content 调用时读不到。
  static final _bridges = <String, JsBridge>{};
  JsBridge get _bridge => _bridges.putIfAbsent(
      manifestUrl, () => JsBridge(storageKey: 'idj:$manifestUrl'));

  /// 检测探针：绕过结果缓存走真实请求，缓存不掩盖失效。
  bool freshProbe = false;

  /// 检测单站总截止（source_check 注入，开始+14 秒）：
  /// 内层每步超时按剩余预算封顶，串行叠加也不破 15 秒。
  DateTime? probeDeadline;
  Duration _probeCap(Duration d) {
    if (!freshProbe || probeDeadline == null) return d;
    final r = probeDeadline!.difference(DateTime.now());
    if (r <= Duration.zero) return const Duration(milliseconds: 1);
    return r < d ? r : d;
  }

  IdjSpider({required this.name, required this.manifestUrl});

  /// 代码缓存带 10 分钟 TTL，源更新后自动拉新。
  static final _cache = <String, (Future<String>, int)>{};
  static const _codeTtlMs = 10 * 60 * 1000;

  static void clearCodeCache() => _cache.clear();

  /// 从插件包 {manifest, files} 里自动识别入口代码。
  ///
  /// 标准包 entry=main.js、files={"main.js": 代码}；变体包
  /// （如多多全量）入口可能叫 index.js、藏在子目录
  /// （src/main.js、插件名/main.js）、files 是嵌套目录或
  /// [{path,content}] 列表、值是 {content: 代码}。顺序：
  /// manifest 声明（entry/main/entryPoint/script 等）→
  /// integrity 文件清单 → 常见入口名 → 带 export default 的
  /// js → 唯一/最大 js。找不到返回 null，调用方报错带包内
  /// 文件名清单便于定位。
  static String? entryCodeFromPackage(Map data) {
    final manifest =
        data['manifest'] is Map ? data['manifest'] as Map : const {};
    final flat = <String, String>{};
    void addFile(String path, dynamic v) {
      final p = _normPath(path);
      if (p.isEmpty) return;
      if (v is String) {
        if (v.trim().isNotEmpty) flat[p] = v;
      } else if (v is Map) {
        for (final k in const ['content', 'code', 'source', 'text', 'data']) {
          if (v[k] is String && (v[k] as String).trim().isNotEmpty) {
            flat[p] = v[k] as String;
            return;
          }
        }
        // 嵌套目录 {src: {main.js: 代码}}：递归拼路径。
        v.forEach((k, sub) => addFile('$p/$k', sub));
      }
    }

    final files = data['files'];
    if (files is Map) {
      files.forEach((k, v) => addFile('$k', v));
    } else if (files is List) {
      for (final f in files.whereType<Map>()) {
        addFile(
            '${f['path'] ?? f['name'] ?? f['file'] ?? f['filename'] ?? ''}', f);
      }
    }
    // 包顶层直接带代码的变体。
    for (final k in const ['code', 'main', 'script']) {
      if (data[k] is String && (data[k] as String).trim().isNotEmpty) {
        return data[k] as String;
      }
    }
    if (flat.isEmpty) return null;

    String? matchPath(String cand) {
      final c = _normPath(cand);
      if (c.isEmpty) return null;
      if (flat.containsKey(c)) return flat[c];
      // 子目录/前缀差异：任一方向以 /候选 结尾。
      for (final e in flat.entries) {
        if (e.key.endsWith('/$c') || c.endsWith('/${e.key}')) return e.value;
      }
      // 只比文件名：声明 src/index.js、包内只有 index.js 等。
      final base = c.split('/').last;
      final hits = flat.entries
          .where((e) => e.key.split('/').last == base)
          .toList()
        ..sort((a, b) =>
            a.key.split('/').length.compareTo(b.key.split('/').length));
      return hits.isEmpty ? null : hits.first.value;
    }

    for (final k in const [
      'entry',
      'main',
      'entryPoint',
      'entrypoint',
      'script',
      'index',
      'file'
    ]) {
      if (manifest[k] is String) {
        final hit = matchPath(manifest[k] as String);
        if (hit != null) return hit;
      }
    }
    final integrity = manifest['integrity'];
    if (integrity is Map && integrity['files'] is Map) {
      for (final k in (integrity['files'] as Map).keys) {
        final hit = matchPath('$k');
        if (hit != null) return hit;
      }
    }
    for (final name in const [
      'main.js',
      'index.js',
      'app.js',
      'plugin.js',
      'spider.js',
      'source.js',
      'bundle.js',
      'main.mjs',
      'index.mjs'
    ]) {
      final hit = matchPath(name);
      if (hit != null) return hit;
    }
    final js = flat.entries
        .where((e) =>
            e.key.toLowerCase().endsWith('.js') ||
            e.key.toLowerCase().endsWith('.mjs'))
        .toList();
    if (js.isEmpty) return null;
    if (js.length == 1) return js.first.value;
    // 多个 js：入口带 export default（兼容层），优先它里面最大的；
    // 都没有就取最大 js（打包入口通常最大）。
    final exported = js
        .where((e) => RegExp(r'export\s+default').hasMatch(e.value))
        .toList();
    final pool = exported.isNotEmpty ? exported : js;
    pool.sort((a, b) => b.value.length.compareTo(a.value.length));
    return pool.first.value;
  }

  static String _normPath(String p) {
    var s = p.trim().replaceAll('\\', '/');
    try {
      s = Uri.decodeComponent(s);
    } catch (_) {}
    s = s.replaceAll(RegExp(r'/+'), '/');
    while (s.startsWith('./')) {
      s = s.substring(2);
    }
    while (s.startsWith('/')) {
      s = s.substring(1);
    }
    return s;
  }

  /// 包内文件名清单（报错诊断用，最多 8 个）。
  static String packageFileNames(Map data) {
    final names = <String>[];
    void walk(String prefix, dynamic v) {
      if (names.length >= 8) return;
      if (v is Map) {
        final hasCode = const ['content', 'code', 'source', 'text', 'data']
            .any((k) => v[k] is String);
        if (hasCode || prefix.isEmpty) {
          if (hasCode) names.add(prefix);
          if (prefix.isNotEmpty && hasCode) return;
        }
        v.forEach((k, sub) => walk(prefix.isEmpty ? '$k' : '$prefix/$k', sub));
      } else if (v is List) {
        for (final f in v.whereType<Map>()) {
          names.add(
              '${f['path'] ?? f['name'] ?? f['file'] ?? f['filename'] ?? '?'}');
          if (names.length >= 8) return;
        }
      } else if (prefix.isNotEmpty) {
        names.add(prefix);
      }
    }

    walk('', data['files']);
    return names.isEmpty ? '无文件' : names.join('、');
  }

  /// manifest 声明的域名/Cloudflare 权限（拉 manifest 时记录），
  /// 供新域名弹窗与真人验证判定。
  static final _guardInfo =
      <String, ({List<String> domains, bool cloudflare})>{};

  /// 本地文件导入的单插件：把代码直接种进缓存，manifestUrl 用
  /// 'local:<标识>' 占位，不发网络请求。
  static void seedLocalCode(String key, String code, String type,
      {Map<String, dynamic>? manifest}) {
    if (manifest != null) {
      _guardInfo[key] = (
        domains: PluginGuard.domainsFromManifest(manifest),
        cloudflare: PluginGuard.cloudflareFromManifest(manifest),
      );
    }
    var c = code.replaceFirst(
        RegExp(r'export\s+default\s+'), 'var __idjPlugin = ');
    if (type.isNotEmpty) c = c.replaceAll('__adType__', type);
    _cache[key] = (Future.value(c), 1 << 62); // 本地插件不过期
  }

  Future<String> _code() {
    final hit = _cache[manifestUrl];
    if (hit != null &&
        DateTime.now().millisecondsSinceEpoch - hit.$2 < _codeTtlMs) {
      return hit.$1;
    }
    final fut = () async {
        // 本地导入的单插件文件：直接读文件，不发网络请求。
        final String raw;
        if (LocalFiles.isLocalRef(manifestUrl)) {
          raw = await LocalFiles.readText(manifestUrl);
        } else {
          final uri = Uri.tryParse(manifestUrl);
          if (uri == null || uri.host.isEmpty) {
            throw Exception('插件链接不完整（$manifestUrl），'
                '请重新打开订阅刷新后再试');
          }
          final resp = await http
              .get(Uri.parse(manifestUrl), headers: const {
                'User-Agent':
                    'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36'
              })
              .timeout(_probeCap(const Duration(seconds: 15)));
          if (resp.statusCode != 200) {
            throw Exception('插件下载失败 HTTP ${resp.statusCode}');
          }
          raw = utf8.decode(resp.bodyBytes);
        }
        final data = jsonDecode(raw);
        if (data is! Map) throw Exception('插件格式不正确');
        final manifest = (data['manifest'] ?? {}) as Map;
        _guardInfo[manifestUrl] = (
          domains: PluginGuard.domainsFromManifest(
              manifest.cast<String, dynamic>()),
          cloudflare: PluginGuard.cloudflareFromManifest(
              manifest.cast<String, dynamic>()),
        );
        var code = entryCodeFromPackage(data) ?? '';
        if (code.isEmpty) {
          throw Exception(
              '插件缺少入口文件（包内文件：${packageFileNames(data)}）');
        }
        // ES module → 普通脚本：export default 表达式赋给全局变量。
        code = code.replaceFirst(
            RegExp(r'export\s+default\s+'), 'var __idjPlugin = ');
        // comic/novel 兼容层模板含占位符 __adType__，必须替换成插件
        // type，否则 detail 永远返回视频形状（lines/episodes）。
        final type = '${manifest['type'] ?? ''}';
        if (type.isNotEmpty) code = code.replaceAll('__adType__', type);
        return code;
      }();
    _cache[manifestUrl] = (fut, DateTime.now().millisecondsSinceEpoch);
    return fut;
  }

  // 宿主 bootstrap。保持无插值的 raw 字符串，Node mock 可直接抽取复用。
  static const _bootstrap = r'''
//__IDJ_BOOTSTRAP_START__
var host = {
  version: '1.6',
  settings: {},
  error: function(code, msg) {
    var e = new Error(msg || code); e.code = code; return e;
  },
  log: function() {},
  has: function() { return false; },
  storage: {
    get: function(k) {
      return Object.prototype.hasOwnProperty.call(__storage, k)
        ? __storage[k] : null;
    },
    set: function(k, v) { __storage[k] = String(v); },
    remove: function(k) { delete __storage[k]; }
  },
  http: {
    request: function(o) { return __hostCall('idjHttp', o || {}); },
    get: function(url, o) {
      o = o || {}; o.url = url; o.method = 'GET';
      return __hostCall('idjHttp', o);
    },
    post: function(url, body, o) {
      o = o || {}; o.url = url; o.method = 'POST'; o.body = body;
      return __hostCall('idjHttp', o);
    }
  },
  crypto: {
    md5: function(d) { return __hostCall('idjHash', {alg: 'md5', data: d}); },
    sha1: function(d) { return __hostCall('idjHash', {alg: 'sha1', data: d}); },
    sha256: function(d) { return __hostCall('idjHash', {alg: 'sha256', data: d}); },
    sha512: function(d) { return __hostCall('idjHash', {alg: 'sha512', data: d}); },
    aes: function(o) { return __hostCall('idjAes', o || {}); },
    randomHex: function(n) { return __hostCall('idjRandomHex', {n: n || 16}); },
    rsa: function(o) { return __hostCall('idjRsa', o || {}); }
  },
  codec: {
    gunzip: function(d) { return __hostCall('idjGunzip', {data: d}); }
  },
  url: {
    resolve: function(base, rel) {
      rel = String(rel || ''); base = String(base || '');
      if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(rel)) return rel;
      var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^/?#]*)([^?#]*)/.exec(base);
      if (!m) return rel;
      if (rel.indexOf('//') === 0) return m[1].split(':')[0] + ':' + rel;
      if (rel.charAt(0) === '/') return m[1] + rel;
      var dir = (m[2] || '/').replace(/[^/]*$/, '');
      var parts = (dir + rel).split('/'), out = [];
      for (var i = 0; i < parts.length; i++) {
        if (parts[i] === '..') out.pop();
        else if (parts[i] !== '.') out.push(parts[i]);
      }
      return m[1] + out.join('/');
    }
  },
  cookie: {},
  html: {},
  m3u8: {}
};
function __call(method, args) { return __idjPlugin[method](args); }
//__IDJ_BOOTSTRAP_END__
''';

  /// 媒体源（音乐/漫画/小说）共用入口：直接调插件任意方法。
  Future<dynamic> invokeRaw(String method, Map<String, dynamic> args) =>
      _invoke(method, args);

  // 结果缓存（此前 iDuanju 无任何结果缓存，每进一页都完整重跑
  // 插件+网络）：首页/分类 5 分钟、详情常驻、播放 10 分钟，
  // 在途去重共用同一 Future。键带 manifestUrl 防串插件。
  static final _homeCache =
      <String, ({List<Category> cats, List<Vod> vods, DateTime at})>{};
  static final _homeInFlight =
      <String, Future<(List<Category>, List<Vod>)>>{};
  static final _catCache = <String, ({List<Vod> vods, DateTime at})>{};
  static final _catInFlight = <String, Future<List<Vod>>>{};
  static final _detailCache = <String, Vod>{};
  static final _playCache =
      <String, ({String url, Map<String, String> headers, DateTime at})>{};
  static final _playInFlight =
      <String, Future<({String url, bool parse, Map<String, String> headers})>>{};

  Future<dynamic> _invoke(String method, Map<String, dynamic> args) async {
    final code = await _code();
    final info = _guardInfo[manifestUrl];
    // 超时分级：日常播放 25 秒、列表/搜索/详情 15 秒、
    // 媒体方法 45 秒；检测模式单站全程 15 秒封顶。
    final secs = freshProbe
        ? 15
        : switch (method) {
      // 漫画章节图 15 秒封顶：会员/限流章快速失败提示，
      // 不加载半天才说可能需要会员。
      'pages' => 15,
      'play' => 25,
      'detail' || 'home' || 'category' || 'search' => 15,
      _ => 45,
    };
    return _bridge
        .call(
        bootstrap: _bootstrap,
        pluginCode: code,
        method: method,
        reuseRuntime: true,
        timeout: _probeCap(Duration(seconds: secs)),
        args: args,
        guard: PluginGuardContext(
          key: manifestUrl,
          name: name,
          declaredDomains: info?.domains ?? const [],
          cloudflare: info?.cloudflare ?? false,
        ))
        .timeout(_probeCap(Duration(seconds: secs)),
            onTimeout: () =>
                throw Exception('插件 $method 响应超时（$secs 秒）'));
  }

  Vod _vod(Map j) => Vod(
        id: '${j['id'] ?? ''}',
        name: '${j['title'] ?? j['name'] ?? ''}',
        pic: '${j['cover'] ?? ''}',
        remarks: '${j['remarks'] ?? ''}'.isNotEmpty
            ? '${j['remarks']}'
            : (j['episodeCount'] != null ? '全${j['episodeCount']}集' : ''),
      );

  // 结果校验：插件返回形状异常/巨量条目时报错或截断，
  // 不让异常数据进 UI 把进程拖死（闪退变可读提示）。
  Map _resultMap(dynamic r, String method) {
    if (r is Map) return r;
    throw Exception('插件 $method 返回格式不正确');
  }

  List<Vod> _items(dynamic r) => (((r as Map?)?['items'] as List?) ?? [])
      .whereType<Map>()
      .take(200)
      .map((e) => _vod(Map<String, dynamic>.from(e)))
      .where((v) => v.id.isNotEmpty && v.name.isNotEmpty)
      .toList();

  @override
  Future<void> init(String? ext) async {}

  @override
  Future<(List<Category>, List<Vod>)> home() {
    final hit = freshProbe ? null : _homeCache[manifestUrl];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return Future.value((hit.cats, hit.vods));
    }
    return _homeInFlight.putIfAbsent(manifestUrl, () async {
      try {
        final r = _resultMap(await _invoke('home', {}), 'home');
        final cats = (((r as Map?)?['categories'] as List?) ?? [])
            .whereType<Map>()
            .take(100)
            .map((c) => Category(id: '${c['id']}', name: '${c['name']}'))
            .toList();
        final result = (cats, _items(r));
        if (result.$2.isNotEmpty) {
          _homeCache[manifestUrl] =
              (cats: result.$1, vods: result.$2, at: DateTime.now());
        }
        return result;
      } finally {
        _homeInFlight.remove(manifestUrl);
      }
    });
  }

  @override
  Future<List<Vod>> category(String typeId, int page) {
    final key = '$manifestUrl|$typeId|$page';
    final hit = freshProbe ? null : _catCache[key];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return Future.value(hit.vods);
    }
    return _catInFlight.putIfAbsent(key, () async {
      try {
        final r = _resultMap(
            await _invoke(
                'category', {'id': typeId, 'page': page, 'filters': {}}),
            'category');
        final vods = _items(r);
        if (vods.isNotEmpty) _catCache[key] = (vods: vods, at: DateTime.now());
        return vods;
      } finally {
        _catInFlight.remove(key);
      }
    });
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final r = _resultMap(
        await _invoke('search', {'keyword': keyword, 'page': 1}), 'search');
    return _items(r);
  }

  @override
  Future<Vod?> detail(String id) async {
    final cached = freshProbe ? null : _detailCache['$manifestUrl|$id'];
    if (cached != null) return cached;
    final r = await _invoke('detail', {'id': id});
    if (r is! Map) return null;
    final froms = <String>[];
    final groups = <String>[];
    for (final line
        in ((r['lines'] as List?) ?? []).whereType<Map>().take(20)) {
      final eps = ((line['episodes'] as List?) ?? [])
          .whereType<Map>()
          .take(2000)
          .map((e) =>
              '${e['name'] ?? '播放'}\$idjplay://${Uri.encodeComponent(id)}/${Uri.encodeComponent('${e['id']}')}')
          .join('#');
      if (eps.isEmpty) continue;
      froms.add('${line['name'] ?? '播放'}');
      groups.add(eps);
    }
    if (groups.isEmpty) {
      froms.add('播放');
      groups.add(
          '播放\$idjplay://${Uri.encodeComponent(id)}/${Uri.encodeComponent('1#0')}');
    }
    final actors = ((r['actors'] as List?) ?? []).join(' ');
    final vod = Vod(
      id: id,
      name: '${r['title'] ?? ''}',
      pic: '${r['cover'] ?? ''}',
      content: '${r['desc'] ?? r['description'] ?? ''}',
      actor: actors.isEmpty ? null : actors,
      playFrom: froms.join(r'$$$'),
      playUrl: groups.join(r'$$$'),
    );
    if (groups.length > 1 || !groups.first.contains('1#0')) {
      _detailCache['$manifestUrl|$id'] = vod;
    }
    // 预取第一集播放地址（不阻塞详情），点播放命中在途/缓存。
    final firstEp = groups.first.split('#').first.split(r'$').last;
    // ignore: unawaited_futures
    play('', firstEp).catchError((_) =>
        (url: '', parse: false, headers: const <String, String>{}));
    return vod;
  }

  /// flag/id 约定：id = idjplay://<vodId>/<episodeId>（均 encodeComponent）
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) {
    final key = '$manifestUrl|$id';
    final hit = _playCache[key];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 10)) {
      return Future.value((url: hit.url, parse: false, headers: hit.headers));
    }
    return _playInFlight.putIfAbsent(key, () async {
      try {
        return await _playInner(id, key);
      } finally {
        _playInFlight.remove(key);
      }
    });
  }

  Future<({String url, bool parse, Map<String, String> headers})> _playInner(
      String id, String key) async {
    final m = RegExp(r'idjplay://([^/]+)/(.+)').firstMatch(id);
    if (m == null) throw Exception('播放标识无效');
    final r = await _invoke('play', {
      'id': Uri.decodeComponent(m.group(1)!),
      'episodeId': Uri.decodeComponent(m.group(2)!),
    });
    final streams = (((r as Map?)?['streams'] as List?) ?? [])
        .whereType<Map>()
        .take(20)
        .toList();
    if (streams.isEmpty) throw Exception('未获取到播放地址');
    final s = streams.first;
    final url = '${s['url'] ?? ''}';
    if (url.isEmpty) throw Exception('未获取到播放地址');
    final headers = <String, String>{};
    ((s['headers'] as Map?) ?? {})
        .forEach((k, v) => headers['$k'] = '$v');
    _playCache[key] = (url: url, headers: headers, at: DateTime.now());
    return (url: url, parse: false, headers: headers);
  }
}
