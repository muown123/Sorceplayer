import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'spider.dart';

/// CatVod / FongMi JS 爬虫源（type=17）。
/// 形状：`export default __spider`（或 module.exports = {...}），
/// 方法 init/home/homeVod/category/detail/play/search，
/// 返回 TVBox JSON 字符串（{class:[...]} / {list:[...]} /
/// {parse,url,header}），宿主只给全局 req(url,opt)->{content,
/// headers,code}（个别源还用 local.get/set、md5）。
/// 如 manko.js（混淆过，方法名仍是明文键）。
/// Site.ext 存源码（本地文件/链接识别时写入）；订阅里
/// type=3、api 为 .js 链接的站，ext 是源配置、源码按 api 拉取。
class CatvodJsSpider implements Spider {
  @override
  final String name;

  /// 源码链接（订阅站）或本地引用（本地文件站，源码在 ext）。
  final String api;

  /// 本地站：JS 源码；订阅站：init 配置（可空）。
  final String? ext;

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

  CatvodJsSpider({required this.name, required this.api, this.ext});

  static final _bridges = <String, JsBridge>{};
  static final _codeCache = <String, String>{};
  static final _inited = <String>{};
  JsBridge get _bridge => _bridges.putIfAbsent(
      'catvod:$api', () => JsBridge(storageKey: 'catvod:$api'));

  bool get _extIsCode {
    final e = (ext ?? '').trim();
    return e.length > 200 &&
        (e.contains('__spider') ||
            e.contains('homeVod') ||
            e.contains('export default') ||
            e.contains('module.exports'));
  }

  Future<String> _code() async {
    if (_extIsCode) return ext!;
    final hit = _codeCache[api];
    if (hit != null && !freshProbe) return hit;
    final resp = await http
        .get(Uri.parse(api), headers: {
          'User-Agent':
              'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
                  'AppleWebKit/605.1.15'
        })
        .timeout(_probeCap(const Duration(seconds: 20)));
    if (resp.statusCode != 200) {
      throw Exception('JS 源下载失败 HTTP ${resp.statusCode}');
    }
    final code = utf8.decode(resp.bodyBytes, allowMalformed: true);
    _codeCache[api] = code;
    return code;
  }

  /// ES module 导出转普通脚本：export default X -> var __catvod = X；
  /// module.exports = X 同理。bootstrap 的 __call 读 __catvod，
  /// 没有导出时回退全局 __spider。
  static String transform(String code) {
    var c = code.replaceFirst(
        RegExp(r'export\s+default\s+'), 'var __catvod = ');
    c = c.replaceFirst(
        RegExp(r'module\.exports\s*=\s*'), 'var __catvod = ');
    // FongMi 模板常 import {req,local,md5,load,_} from
    // 'assets://js/lib/cat.js'：JSCore 无模块系统，import 语句
    // 直接语法错误整源加载失败。req/local/md5 宿主已提供，
    // 剥掉 import 后能跑的继续跑，缺 load/_ 的在调用处报
    // 明确 ReferenceError，不整源陪葬。只剥行首/分号后的
    // import，不误伤字符串里的 import 字样。
    c = c.replaceAllMapped(
        RegExp(r'''(^|[;\n])\s*import\s+(?:[^'\";]*?\s+from\s*)?['\x22][^'\x22]*['\x22];?''',
            multiLine: true),
        (m) => m.group(1) ?? '');
    return c;
  }

  static const _bootstrap = r'''
var console = {log: function(){}, warn: function(){}, error: function(){}, info: function(){}};
var local = {
  get: function(k){ return Object.prototype.hasOwnProperty.call(__storage,k) ? __storage[k] : ''; },
  set: function(k,v){ __storage[k] = v; }
};
function req(url, opt) {
  opt = opt || {};
  var body = opt.data != null ? opt.data : (opt.body != null ? opt.body : '');
  if (body && typeof body !== 'string') {
    if (opt.postType === 'form' || opt.postType === 'formData') {
      body = Object.keys(body).map(function(k){
        return encodeURIComponent(k) + '=' + encodeURIComponent(body[k]);
      }).join('&');
    } else body = JSON.stringify(body);
  }
  return __hostCall('req', {
    url: String(url),
    method: opt.method || 'GET',
    headers: opt.headers || {},
    body: body || '',
    buffer: opt.buffer || 0,
    redirect: opt.redirect,
    timeout: opt.timeout
  });
}
function md5(s){ return __hostCall('md5', String(s)); }
function sha1(s){ return __hostCall('sha1', String(s)); }
function sha256(s){ return __hostCall('sha256', String(s)); }
function __call(method, args) {
  var sp = (typeof __catvod !== 'undefined' && __catvod) ||
      (typeof __spider !== 'undefined' ? __spider : null);
  if (!sp || typeof sp[method] !== 'function') {
    // 缺方法回哨兵不抛错：init/homeVod 本就是可选方法，
    // 旧实现抛错走桥失败路径销毁 runtime，紧接着 home 又
    // 新建 runtime 重跑源码，反复建/销 JSCore 是闪退放大器。
    return {__missing: method};
  }
  return sp[method].apply(sp, args.list || []);
}
''';

  Future<dynamic> _invoke(String method, List<dynamic> args) async {
    final code = transform(await _code());
    // 检测模式单站全程 15 秒封顶，内层按剩余预算封顶。
    final secs = freshProbe
        ? 15
        : (method == 'detail' || method == 'play')
            ? 25
            : 20;
    return _bridge.call(
      bootstrap: _bootstrap,
      pluginCode: code,
      method: method,
      args: {'list': args},
      reuseRuntime: true,
      // 重放轮次封顶 80：每轮在主线程同步重跑插件 JS，
      // 160 轮的源点开能冻 UI 到被 watchdog 杀（闪退）。
      maxRounds: 80,
      timeout: _probeCap(Duration(seconds: secs)),
      guard: PluginGuardContext(key: 'catvod:$api', name: name),
    );
  }

  Future<void> _ensureInit() async {
    if (_inited.contains(api) && !freshProbe) return;
    _inited.add(api);
    try {
      await _invoke('init', [_extIsCode ? '' : (ext ?? '')]);
    } catch (_) {
      // 个别源没有 init 或 init 需配置，失败不挡后续调用；
      // 真失效会在 home/category 报错。
    }
  }

  Map<String, dynamic> _map(dynamic r) {
    if (r is String) {
      final t = r.trim();
      if (t.isEmpty) return {};
      Object? j;
      try {
        j = jsonDecode(t);
      } catch (_) {
        throw Exception('JS 源返回非 JSON 内容（${t.length > 60 ? t.substring(0, 60) : t}…）');
      }
      return j is Map ? Map<String, dynamic>.from(j) : {};
    }
    if (r is Map) return Map<String, dynamic>.from(r);
    return {};
  }

  List<Vod> _vods(dynamic r) => ((_map(r)['list'] as List?) ?? [])
      .whereType<Map>()
      .map((e) => Vod.fromJson(Map<String, dynamic>.from(e)))
      .where((v) => v.id.isNotEmpty || v.name.isNotEmpty)
      .toList();

  @override
  Future<void> init(String? ext) async => _ensureInit();

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    await _ensureInit();
    final homeMap = _map(await _invoke('home', [false]));
    if (homeMap['__missing'] != null) {
      throw Exception('JS 源没有 home 方法，格式不兼容');
    }
    final cats = ((homeMap['class'] as List?) ?? [])
        .whereType<Map>()
        .map((e) => Category(
            id: '${e['type_id'] ?? ''}', name: '${e['type_name'] ?? ''}'))
        .where((c) => c.id.isNotEmpty && c.name.isNotEmpty)
        .toList();
    var vods = _vods(homeMap);
    if (vods.isEmpty) {
      try {
        vods = _vods(await _invoke('homeVod', []));
      } catch (_) {}
    }
    if (vods.isEmpty && cats.isNotEmpty) {
      vods = await category(cats.first.id, 1);
    }
    return (cats, vods);
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    await _ensureInit();
    return _vods(await _invoke('category', [typeId, page, false, {}]));
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    await _ensureInit();
    return _vods(await _invoke('search', [keyword, false, 1]));
  }

  @override
  Future<Vod?> detail(String id) async {
    await _ensureInit();
    final list = _vods(await _invoke('detail', [id]));
    return list.isEmpty ? null : list.first;
  }

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    await _ensureInit();
    final r = _map(await _invoke('play', [flag, id, []]));
    var url = '${r['url'] ?? ''}';
    // url 可能是数组（多清晰度 [名称,地址,...]），取第一个 http
    if (r['url'] is List) {
      url = (r['url'] as List)
          .map((e) => '$e')
          .firstWhere((e) => e.startsWith('http'), orElse: () => '');
    }
    if (url.isEmpty) throw Exception('未获取到播放地址');
    final headers = <String, String>{};
    final raw = r['header'] ?? r['headers'];
    if (raw is Map) raw.forEach((k, v) => headers['$k'] = '$v');
    final parse = r['parse'] == 1 || r['parse'] == true;
    return (url: url, parse: parse, headers: headers);
  }
}
