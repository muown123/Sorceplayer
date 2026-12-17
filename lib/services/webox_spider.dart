import '../models/models.dart';
import 'js_bridge.dart';
import 'spider.dart';

/// WeBox 明文源（WeBox.define，api 1.1，async 函数 + ctx 宿主接口）。
/// Site.type=6，Site.ext 存 JS 源码。加密版（WBXJS1. 开头）解密方式
/// 未知，不支持，订阅解析时会明确报错。
class WeBoxSpider implements Spider {
  @override
  String name = 'WeBox源';
  final String code;
  final JsBridge _bridge = JsBridge();
  List<Category> _cats = [];

  WeBoxSpider({required this.code});

  static const _bootstrap = '''
var __def = null;
var WeBox = { define: function(d){ __def = d; } };
var __ctx = {
  settings: {},
  cache: {generation: 0, seconds: function(s){ return s; }},
  signal: {throwIfAborted: function(){}},
  store: {
    get: function(k){ return Object.prototype.hasOwnProperty.call(__storage,k) ? __storage[k] : null; },
    set: function(k,v){ __storage[k] = v; }
  },
  fail: function(code, msg){ throw new Error(code + ': ' + msg); },
  url: {origin: function(u){ var m = String(u).match(/^https?:\\/\\/[^\\/]+/); return m ? m[0] : ''; }},
  crypto: {
    md5: function(s){ return __hostCall('md5', s); },
    aesEncrypt: function(s,k,iv){ return __hostCall('aesCbcEncrypt', {data:s,key:k,iv:iv}); },
    aesDecrypt: function(s,k,iv){ return __hostCall('aesCbcDecrypt', {data:s,key:k,iv:iv}); }
  },
  http: {
    post: function(url, o){
      var r = __hostCall('fetch', {method:'POST', url:url, headers:(o&&o.headers)||{},
        body:(o&&o.text)||'', timeoutMs:(o&&o.timeoutMs)||15000});
      return {status: r.status, ok: r.ok, data: r.text, text: r.text, headers: r.headers};
    },
    get: function(url, o){
      var r = __hostCall('fetch', {method:'GET', url:url, headers:(o&&o.headers)||{},
        timeoutMs:(o&&o.timeoutMs)||15000});
      return {status: r.status, ok: r.ok, data: r.text, text: r.text, headers: r.headers};
    }
  }
};
function __call(method, args){
  if (method === '__meta') return {id: __def.id, name: __def.name, api: __def.api};
  return __def[method](__ctx, args);
}
''';

  Future<dynamic> _invoke(String method, Map<String, dynamic> args) =>
      _bridge.call(
          bootstrap: _bootstrap, pluginCode: code, method: method, args: args);

  Vod _vod(Map j) => Vod(
        id: '${j['id'] ?? ''}',
        name: (j['title'] ?? '') as String,
        pic: (j['poster'] ?? '') as String,
        remarks: (j['subtitle'] ?? '') as String,
      );

  List<Vod> _items(dynamic r) => (((r as Map?)?['items'] as List?) ?? [])
      .whereType<Map>()
      .map((e) => _vod(Map<String, dynamic>.from(e)))
      .toList();

  @override
  Future<void> init(String? ext) async {
    final meta = await _invoke('__meta', {}) as Map;
    name = (meta['name'] ?? name) as String;
    final filters = await _invoke('filters', {}) as List? ?? [];
    for (final f in filters.whereType<Map>()) {
      if (f['key'] == 'category') {
        _cats = ((f['options'] as List?) ?? [])
            .whereType<Map>()
            .map((o) => Category(id: '${o['value']}', name: '${o['label']}'))
            .toList();
      }
    }
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    if (_cats.isEmpty) await init(null);
    final first = _cats.isNotEmpty ? _cats.first.id : 'newest';
    final r = await _invoke('list', {
      'cursor': null,
      'filters': {'category': first}
    });
    return (_cats, _items(r));
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final r = await _invoke('list', {
      'cursor': page <= 1 ? null : '$page',
      'filters': {'category': typeId}
    });
    return _items(r);
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final r = await _invoke('search', {'query': keyword, 'cursor': null});
    return _items(r);
  }

  @override
  Future<Vod?> detail(String id) async {
    final r = await _invoke('detail', {'id': id}) as Map;
    final groups = ((r['groups'] as List?) ?? []).whereType<Map>();
    final froms = <String>[], urls = <String>[];
    for (final g in groups) {
      froms.add('${g['name'] ?? '播放'}');
      urls.add(((g['episodes'] as List?) ?? [])
          .whereType<Map>()
          .map((e) => '${e['name']}\$wbplay://$id/${g['id']}/${e['id']}')
          .join('#'));
    }
    return Vod(
      id: id,
      name: (r['title'] ?? '') as String,
      pic: (r['poster'] ?? '') as String,
      content: r['summary'] as String?,
      playFrom: froms.join(r'$$$'),
      playUrl: urls.join(r'$$$'),
    );
  }

  /// id = wbplay://<contentId>/<groupId>/<episodeId>
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final parts = id.replaceFirst('wbplay://', '').split('/');
    if (parts.length != 3) throw Exception('播放标识无效');
    final r = await _invoke('play', {
      'contentId': parts[0],
      'groupId': parts[1],
      'episodeId': parts[2],
    }) as Map;
    final sources = ((r['sources'] as List?) ?? []).whereType<Map>();
    if (sources.isEmpty) throw Exception('未获取到播放地址');
    final s = sources.first;
    return (
      url: s['url'] as String,
      parse: false,
      headers: const <String, String>{}
    );
  }
}
