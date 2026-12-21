import 'dart:convert';

import '../models/models.dart';
import 'cover_proxy.dart';
import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'spider.dart';

/// HGhubX 插件源（{manifest, code}，QuickJS 同步宿主接口）。
/// Site.type=5，Site.ext 存原始插件 JSON（manifest+code）。
class HgSpider implements Spider {
  @override
  final String name;
  final Map<String, dynamic> manifest;
  final String code;
  // 性能：spider 每页重建，bridge/storage 必须静态共享，否则插件
  // session（handshake 结果）每页丢失，home/detail/play 各多一次
  // 握手请求+ECDH。按插件 id 分桶。
  static final _bridges = <String, JsBridge>{};
  static final _detailCache = <String, Vod>{};
  static final _playCache =
      <String, ({String url, Map<String, String> headers, DateTime at})>{};
  static final _homeCache =
      <String, ({List<Category> cats, List<Vod> vods, DateTime at})>{};
  static final _playInFlight =
      <String, Future<({String url, bool parse, Map<String, String> headers})>>{};
  JsBridge get _bridge => _bridges.putIfAbsent(
      '${manifest['id'] ?? name}',
      () => JsBridge(storageKey: 'hg:${manifest['id'] ?? name}'));

  // 在途去重：进入订阅预取与用户点进站点页同时要首页时共用
  // 同一 Future，不在 bridge 队列里再排一轮完整插件调用。
  static final _homeInFlight =
      <String, Future<(List<Category>, List<Vod>)>>{};
  static final _catCache =
      <String, ({List<Vod> vods, DateTime at})>{};
  static final _catInFlight = <String, Future<List<Vod>>>{};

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

  HgSpider({required this.name, required this.manifest, required this.code});

  factory HgSpider.fromExt(String ext) {
    final j = jsonDecode(ext) as Map<String, dynamic>;
    final m = (j['manifest'] ?? {}) as Map<String, dynamic>;
    return HgSpider(
      name: (m['name'] ?? 'HG插件') as String,
      manifest: m,
      code: (j['code'] ?? '') as String,
    );
  }

  String get _bootstrap {
    final network = (manifest['network'] ?? {}) as Map;
    final origins = (network['origins'] as List?) ?? [];
    return '''
// iOS JavaScriptCore 没有 window 的 btoa/atob，插件和下面的
// base64Encode/Decode 会用到，先补 polyfill（纯 JS 实现）。
if (typeof btoa === 'undefined') {
  var __B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var btoa = function(s) {
    var out = '', i = 0;
    while (i < s.length) {
      var a = s.charCodeAt(i++), b = i < s.length ? s.charCodeAt(i++) : NaN,
          c = i < s.length ? s.charCodeAt(i++) : NaN;
      out += __B64[a >> 2] + __B64[((a & 3) << 4) | (isNaN(b) ? 0 : b >> 4)] +
        (isNaN(b) ? '=' : __B64[((b & 15) << 2) | (isNaN(c) ? 0 : c >> 6)]) +
        (isNaN(c) ? '=' : __B64[c & 63]);
    }
    return out;
  };
  var atob = function(s) {
    s = String(s).replace(/=+\$/, '');
    var out = '', bits = 0, val = 0;
    for (var i = 0; i < s.length; i++) {
      var idx = __B64.indexOf(s[i]);
      if (idx < 0) continue;
      val = (val << 6) | idx; bits += 6;
      if (bits >= 8) { bits -= 8; out += String.fromCharCode((val >> bits) & 255); }
    }
    return out;
  };
}
var module = {exports: {}};
var host = {
  info: {
    baseUrl: ${jsonEncode(origins.isNotEmpty ? origins.first : '')},
    origins: ${jsonEncode(origins)},
    publishOrigins: ${jsonEncode(network['publishOrigins'] ?? [])}
  },
  auth: {token: null},
  storage: {
    get: function(k){ return Object.prototype.hasOwnProperty.call(__storage,k) ? __storage[k] : null; },
    set: function(k,v){ if (v === null || v === undefined) delete __storage[k]; else __storage[k] = v; }
  },
  fetch: function(o){ return __hostCall('fetch', o); },
  // 新版 HG 插件用异步 host.fetchAsync（Promise）+ async 导出函数；
  // 同步 throw __need 让桥层逐个履行后重放（并发 enrich 会串行化，
  // 轮次上限内完成），不能吞掉 need 否则封面/列表会静默降级。
  fetchAsync: function(o){ return Promise.resolve(__hostCall('fetch', o)); },
  htmlQuery: function(html, sel){ return __hostCall('htmlQuery', {html: html, selector: sel}); },
  crypto: {
    ecdhP256Create: function(){ return __hostCall('ecdhCreate', {}); },
    ecdhP256Derive: function(handle, serverPub, salt, infos){
      return __hostCall('ecdhDerive', {handle: handle, serverPub: serverPub, salt: salt, infos: infos}); },
    aes256GcmEncrypt: function(o){ return __hostCall('aesGcmEncrypt', o); },
    aes256GcmDecrypt: function(o){ return __hostCall('aesGcmDecrypt', o); },
    base64Encode: function(s){ try { return {b64: btoa(unescape(encodeURIComponent(s)))}; } catch (e) { return {b64: btoa(s)}; } },
    // 桥层 atob 已把合法 UTF-8 还原成文本，再 decodeURIComponent(escape())
    // 会对中文抛 URIError（黄果详情加密通道 body 解码即此坑）；先试
    // 经典路径，失败直接用 atob 结果（已是文本或二进制串）。
    base64Decode: function(b){ var t = atob(b); try { return decodeURIComponent(escape(t)); } catch (e) { return t; } }
  }
};
function __call(method, args){ return module.exports[method](args); }
''';
  }

  // 超时分级：日常列表类 20 秒、详情/播放 25 秒；检测
  // 模式单站全程 15 秒封顶，内层按剩余预算封顶。
  Future<dynamic> _invoke(String method, Map<String, dynamic> args) {
    final secs = freshProbe
        ? 15
        : (method == 'detail' || method == 'playback')
            ? 25
            : 20;
    return _bridge
          .call(
              bootstrap: _bootstrap,
              pluginCode: code,
              method: method,
              reuseRuntime: true,
              timeout: _probeCap(Duration(seconds: secs)),
              args: args,
              guard: PluginGuardContext(
                key: '${manifest['id'] ?? name}',
                name: name,
                declaredDomains: PluginGuard.domainsFromManifest(manifest),
                cloudflare: PluginGuard.cloudflareFromManifest(manifest),
              ))
          .timeout(_probeCap(Duration(seconds: secs)),
              onTimeout: () =>
                  throw Exception('插件 $method 响应超时（$secs 秒）'));
  }

  List<Category> get _cats {
    final catalog = (manifest['catalog'] ?? {}) as Map;
    final cats = <Category>[];
    for (final s in (catalog['shortcuts'] as List?) ?? []) {
      cats.add(Category(id: '${s['id']}', name: '${s['label']}'));
    }
    for (final c in (catalog['channels'] as List?) ?? []) {
      // 同族变体（如红果吃瓜）的 channels 没有 kind 字段，全部收；
      // 有 kind 时只收 video（post 类是图文帖）。
      if (c['kind'] == null || c['kind'] == 'video') {
        cats.add(Category(id: '${c['id']}', name: '${c['label']}'));
      }
    }
    return cats;
  }

  String _str(Map j, List<String> keys) {
    for (final k in keys) {
      final v = j[k];
      if (v is String && v.isNotEmpty) return v;
      if (v is num) return '$v';
    }
    return '';
  }

  Map<String, String> get _picHeaders {
    final network = (manifest['network'] ?? {}) as Map;
    final origins = (network['origins'] as List?) ?? [];
    return {
      'User-Agent':
          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
      if (origins.isNotEmpty) 'Referer': '${origins.first}/',
    };
  }

  Vod _vod(Map j) {
    var pic = _str(j,
        ['cover', 'pic', 'image', 'poster', 'cover_url', 'img', 'thumb', 'thumbnail']);
    if (pic.startsWith('//')) pic = 'https:$pic';
    return Vod(
      id: _str(j, ['id', 'video_id', 'vid']),
      name: _str(j, ['title', 'name']),
      pic: _cover(pic),
      picHeaders: _picHeaders,
      remarks: (j['remark'] as String?)?.isNotEmpty == true
          ? j['remark'] as String
          : (j['total_episodes'] != null
              ? '全${j['total_episodes']}集'
              : (j['score'] != null && j['score'] != 0
                  ? '${j['score']}分'
                  : _str(j, ['remarks', 'subtitle', 'update_status']))),
      content: (j['description'] ?? j['intro'] ?? j['content']) as String?,
    );
  }

  String _cover(String url) {
    final dec = ((manifest['media'] ?? {}) as Map)['imageDecrypt'] as Map?;
    if (dec == null || url.isEmpty) return url;
    return CoverProxy.wrap(url, '${dec['key']}', '${dec['iv']}');
  }

  List<Vod> _items(dynamic r) => (((r as Map?)?['items'] as List?) ?? [])
      .whereType<Map>()
      .map((e) => _vod(Map<String, dynamic>.from(e)))
      .toList();

  @override
  Future<void> init(String? ext) async {
    await CoverProxy.ensureStarted();
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    await CoverProxy.ensureStarted();
    final key = '${manifest['id'] ?? name}';
    final hit = freshProbe ? null : _homeCache[key];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return (hit.cats, hit.vods);
    }
    return _homeInFlight.putIfAbsent(key, () async {
      try {
        final r = await _invoke('home', {'page': 1, 'size': 24});
        final result = (_cats, _items(r));
        if (result.$2.isNotEmpty) {
          _homeCache[key] =
              (cats: result.$1, vods: result.$2, at: DateTime.now());
        }
        return result;
      } finally {
        _homeInFlight.remove(key);
      }
    });
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    await CoverProxy.ensureStarted();
    final key = '${manifest['id'] ?? name}|$typeId|$page';
    final hit = freshProbe ? null : _catCache[key];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return hit.vods;
    }
    return _catInFlight.putIfAbsent(key, () async {
      try {
        final r = await _invoke(
            'category', {'cate': typeId, 'page': page, 'size': 24});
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
    await CoverProxy.ensureStarted();
    final r = await _invoke(
        'search', {'q': keyword, 'page': 1, 'size': 24, 'kind': 'video'});
    return _items(r);
  }

  @override
  Future<Vod?> detail(String id) async {
    await CoverProxy.ensureStarted();
    final cached = freshProbe ? null : _detailCache[id];
    if (cached != null) return cached;
    final r = await _invoke('detail', {'id': int.tryParse(id) ?? id});
    if (r is! Map) return null;
    final epList = ((r['episodes'] ?? r['eps'] ?? r['list']) as List?) ?? [];
    String epNum(Map e, int i) =>
        '${e['ep_num'] ?? e['ep'] ?? e['num'] ?? e['index'] ?? (i + 1)}';
    final eps = epList
        .whereType<Map>()
        .toList()
        .asMap()
        .entries
        .map((en) =>
            '第${epNum(en.value, en.key)}集\$hgplay://$id/${epNum(en.value, en.key)}')
        .join('#');
    final base = _vod(Map<String, dynamic>.from(r));
    // 预取第 1 集播放地址（不阻塞详情页），点播放时直接命中缓存，
    // 省掉 playback 的握手+请求往返，这是起播慢的大头。
    // ignore: unawaited_futures
    if (epList.isNotEmpty) {
      final maps = epList.whereType<Map>().toList();
      final first = maps.isEmpty ? null : maps.first;
      if (first != null) {
        play('', 'hgplay://$id/${epNum(first, 0)}').catchError((_) =>
            (url: '', parse: false, headers: const <String, String>{}));
      }
    }
    final vod = Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      picHeaders: base.picHeaders,
      remarks: base.remarks,
      content: base.content,
      playFrom: '播放',
      playUrl: eps,
    );
    if (eps.isNotEmpty) _detailCache[id] = vod;
    return vod;
  }

  /// flag/id 约定：id = hgplay://<videoId>/<ep>
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) {
    final hit = _playCache[id];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 10)) {
      return Future.value((url: hit.url, parse: false, headers: hit.headers));
    }
    // 预取与点播同集时共用同一 Future，不重复调插件。
    return _playInFlight.putIfAbsent(id, () async {
      try {
        return await _playInner(id);
      } finally {
        _playInFlight.remove(id);
      }
    });
  }

  Future<({String url, bool parse, Map<String, String> headers})> _playInner(
      String id) async {
    final m = RegExp(r'hgplay://([^/]+)/(\d+)').firstMatch(id);
    if (m == null) throw Exception('播放标识无效');
    final r = await _invoke('playback', {
      'id': int.tryParse(m.group(1)!) ?? m.group(1),
      'ep': int.parse(m.group(2)!),
    });
    if (r is! Map) throw Exception('未获取到播放地址');
    var url = '';
    final streams = r['streams'];
    if (streams is Map) {
      url = _str(streams, ['main', 'url', 'hls', 'm3u8', 'play_url']);
      if (url.isEmpty) {
        for (final v in streams.values) {
          if (v is String && v.startsWith('http')) {
            url = v;
            break;
          }
          if (v is Map) {
            url = _str(v, ['url', 'main', 'hls']);
            if (url.isNotEmpty) break;
          }
        }
      }
    } else if (streams is List && streams.isNotEmpty) {
      final first = streams.first;
      url = first is Map
          ? _str(first, ['url', 'main', 'hls'])
          : '$first';
    }
    if (url.isEmpty) {
      url = _str(r, ['video_url', 'url', 'play_url', 'hls', 'm3u8']);
    }
    if (url.isEmpty) throw Exception('未获取到播放地址');
    // 同族变体的 playback 带 headers（Referer/UA），透传给播放器。
    final headers = <String, String>{};
    final rawHeaders = r['headers'] ?? r['header'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) => headers['$k'] = '$v');
    }
    _playCache[id] = (url: url, headers: headers, at: DateTime.now());
    return (url: url, parse: false, headers: headers);
  }
}
