import 'dart:convert';

import '../models/models.dart';
import 'js_bridge.dart';
import 'spider.dart';

/// HGhubX 插件源（{manifest, code}，QuickJS 同步宿主接口）。
/// Site.type=5，Site.ext 存原始插件 JSON（manifest+code）。
class HgSpider implements Spider {
  @override
  final String name;
  final Map<String, dynamic> manifest;
  final String code;
  final JsBridge _bridge = JsBridge();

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
  htmlQuery: function(html, sel){ return __hostCall('htmlQuery', {html: html, selector: sel}); },
  crypto: {
    ecdhP256Create: function(){ return __hostCall('ecdhCreate', {}); },
    ecdhP256Derive: function(handle, serverPub, salt, infos){
      return __hostCall('ecdhDerive', {handle: handle, serverPub: serverPub, salt: salt, infos: infos}); },
    aes256GcmEncrypt: function(o){ return __hostCall('aesGcmEncrypt', o); },
    aes256GcmDecrypt: function(o){ return __hostCall('aesGcmDecrypt', o); },
    base64Encode: function(s){ return {b64: btoa(unescape(encodeURIComponent(s)))}; },
    base64Decode: function(b){ return decodeURIComponent(escape(atob(b))); }
  }
};
function __call(method, args){ return module.exports[method](args); }
''';
  }

  Future<dynamic> _invoke(String method, Map<String, dynamic> args) =>
      _bridge.call(
          bootstrap: _bootstrap, pluginCode: code, method: method, args: args);

  List<Category> get _cats {
    final catalog = (manifest['catalog'] ?? {}) as Map;
    final cats = <Category>[];
    for (final s in (catalog['shortcuts'] as List?) ?? []) {
      cats.add(Category(id: '${s['id']}', name: '${s['label']}'));
    }
    for (final c in (catalog['channels'] as List?) ?? []) {
      if (c['kind'] == 'video') {
        cats.add(Category(id: '${c['id']}', name: '${c['label']}'));
      }
    }
    return cats;
  }

  Vod _vod(Map j) => Vod(
        id: '${j['id'] ?? j['video_id'] ?? ''}',
        name: (j['title'] ?? '') as String,
        pic: (j['cover'] ?? '') as String,
        remarks: j['total_episodes'] != null
            ? '全${j['total_episodes']}集'
            : (j['score'] != null ? '${j['score']}分' : ''),
        content: j['description'] as String?,
      );

  List<Vod> _items(dynamic r) => (((r as Map?)?['items'] as List?) ?? [])
      .whereType<Map>()
      .map((e) => _vod(Map<String, dynamic>.from(e)))
      .toList();

  @override
  Future<void> init(String? ext) async {
    await _invoke('init', {});
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final r = await _invoke('home', {'page': 1, 'size': 24});
    return (_cats, _items(r));
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final r = await _invoke(
        'category', {'cate': typeId, 'page': page, 'size': 24});
    return _items(r);
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final r = await _invoke(
        'search', {'q': keyword, 'page': 1, 'size': 24, 'kind': 'video'});
    return _items(r);
  }

  @override
  Future<Vod?> detail(String id) async {
    final r = await _invoke('detail', {'id': int.tryParse(id) ?? id});
    if (r is! Map) return null;
    final eps = ((r['episodes'] as List?) ?? [])
        .whereType<Map>()
        .map((e) =>
            '第${e['ep_num']}集\$hgplay://$id/${e['ep_num']}')
        .join('#');
    final base = _vod(Map<String, dynamic>.from(r));
    return Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      remarks: base.remarks,
      content: base.content,
      playFrom: '播放',
      playUrl: eps,
    );
  }

  /// flag/id 约定：id = hgplay://<videoId>/<ep>
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final m = RegExp(r'hgplay://([^/]+)/(\d+)').firstMatch(id);
    if (m == null) throw Exception('播放标识无效');
    final r = await _invoke('playback', {
      'id': int.tryParse(m.group(1)!) ?? m.group(1),
      'ep': int.parse(m.group(2)!),
    }) as Map;
    final streams = (r['streams'] ?? {}) as Map;
    final url = (streams['main'] ?? r['video_url'] ?? '') as String;
    if (url.isEmpty) throw Exception('未获取到播放地址');
    return (url: url, parse: false, headers: const <String, String>{});
  }
}
