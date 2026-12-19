import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'spider.dart';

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

  IdjSpider({required this.name, required this.manifestUrl});

  /// 代码缓存带 10 分钟 TTL，源更新后自动拉新。
  static final _cache = <String, (Future<String>, int)>{};
  static const _codeTtlMs = 10 * 60 * 1000;

  static void clearCodeCache() => _cache.clear();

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
        if (manifestUrl.startsWith('file://')) {
          raw = await File(Uri.parse(manifestUrl).toFilePath())
              .readAsString();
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
              .timeout(const Duration(seconds: 30));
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
        final files = (data['files'] ?? {}) as Map;
        final entry = '${manifest['entry'] ?? 'main.js'}';
        var code = '${files[entry] ?? files['main.js'] ?? ''}';
        if (code.isEmpty) throw Exception('插件缺少 $entry');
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

  Future<dynamic> _invoke(String method, Map<String, dynamic> args) async {
    final code = await _code();
    final info = _guardInfo[manifestUrl];
    return _bridge.call(
        bootstrap: _bootstrap,
        pluginCode: code,
        method: method,
        args: args,
        guard: PluginGuardContext(
          key: manifestUrl,
          name: name,
          declaredDomains: info?.domains ?? const [],
          cloudflare: info?.cloudflare ?? false,
        ));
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
  Future<(List<Category>, List<Vod>)> home() async {
    final r = _resultMap(await _invoke('home', {}), 'home');
    final cats = (((r as Map?)?['categories'] as List?) ?? [])
        .whereType<Map>()
        .take(100)
        .map((c) => Category(id: '${c['id']}', name: '${c['name']}'))
        .toList();
    return (cats, _items(r));
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final r = _resultMap(
        await _invoke('category', {'id': typeId, 'page': page, 'filters': {}}),
        'category');
    return _items(r);
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final r = _resultMap(
        await _invoke('search', {'keyword': keyword, 'page': 1}), 'search');
    return _items(r);
  }

  @override
  Future<Vod?> detail(String id) async {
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
    return Vod(
      id: id,
      name: '${r['title'] ?? ''}',
      pic: '${r['cover'] ?? ''}',
      content: '${r['desc'] ?? r['description'] ?? ''}',
      actor: actors.isEmpty ? null : actors,
      playFrom: froms.join(r'$$$'),
      playUrl: groups.join(r'$$$'),
    );
  }

  /// flag/id 约定：id = idjplay://<vodId>/<episodeId>（均 encodeComponent）
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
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
    return (url: url, parse: false, headers: headers);
  }
}
