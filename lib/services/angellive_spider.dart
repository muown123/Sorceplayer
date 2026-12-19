import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'js_bridge.dart';
import 'live.dart';
import 'plugin_guard.dart';
import 'local_files.dart';

/// AngelLive / LiveParse 风格直播插件源。
///
/// origin 三种形态，拉取内容后自动识别：
/// (a) JS 插件（链接或文件）：导出 getCategoryList / getRoomList /
///     searchRooms / getPlayQualites（原文拼写）/ getPlayUrl 等
///     函数——全局函数、module.exports、platform/plugin 对象、
///     export default 等形状都认，参数形状多试（分类 id / 分类
///     对象 / {categoryId,page}，roomId / {roomId}，
///     getPlayUrl(roomId, quality) / (quality) 等）。
///     插件经 JsBridge 重放桥执行（freshRuntimePerRound，
///     与 MusicFree 同路），宿主给 fetch / request / $fetch /
///     axios / require('axios'|'he') 垫片，全部转
///     __hostCall('idjHttp', {method,url,headers,body})
///     -> {status,body,headers}。
/// (b) JSON 配置 {name,url/server,...}：url 指向 m3u/txt/JSON
///     房间列表时递归拉取；自带 channels/rooms/list 数组时
///     直接解析房间（name/title + url/playUrl/roomId）。
/// (c) 直接 m3u/txt：复用 LiveParser.parse。
///
/// fetchChannels：JS 插件先取分类（失败/没有则默认分类），
/// 取第一分类房间列表（上限 100），频道
/// urls=['angellive://'+encodeComponent(origin)+'#'+roomId]，
/// group=分类名或插件名；房间自带直链且无 roomId 时直接给直链。
/// resolvePlay：解析占位符，重新拉插件调
/// getPlayQualites/getPlayUrl 拿第一条 http(s) url+headers；
/// JSON/m3u/txt 频道本来就是直链，原样返回。
/// 未真机验证（无 AngelLive 真插件样本），按 LiveParse 常见
/// 插件接口形状宽容适配。
class AngelLiveSpider {
  final String name;

  /// 插件/配置/列表的链接、file:// 或本地路径（也可直接是内容文本）。
  final String origin;

  const AngelLiveSpider({required this.name, required this.origin});

  Future<List<LiveChannel>> channels() => fetchChannels(origin);

  static final _bridges = <String, JsBridge>{};

  static JsBridge _bridgeFor(String origin) =>
      _bridges.putIfAbsent(origin, JsBridge.new);

  static const _maxRooms = 100;

  /// 拉取 origin 内容识别形态并返回频道列表。
  static Future<List<LiveChannel>> fetchChannels(String origin) async {
    final text = await _fetchText(origin);
    return _channelsFrom(origin, text, depth: 0);
  }

  /// 已有原文时直接解析（LiveParser 拉过一遍不再重复请求）。
  static Future<List<LiveChannel>> channelsFromText(
          String origin, String text) =>
      _channelsFrom(origin, text, depth: 0);

  /// 占位符 angellive://<encode(origin)>#<roomId> -> 真实播放
  /// 地址+头；非占位符（JSON/m3u/txt 的直链）原样返回。
  static Future<({String url, Map<String, String> headers})> resolvePlay(
      String placeholderUrl) async {
    if (!placeholderUrl.startsWith('angellive://')) {
      return (url: placeholderUrl, headers: const <String, String>{});
    }
    final rest = placeholderUrl.substring('angellive://'.length);
    final hash = rest.indexOf('#');
    if (hash < 0) throw Exception('AngelLive 占位符格式不正确');
    final origin = Uri.decodeComponent(rest.substring(0, hash));
    var roomId = rest.substring(hash + 1);
    if (roomId.contains('%')) {
      try {
        roomId = Uri.decodeComponent(roomId);
      } catch (_) {}
    }

    final text = await _fetchText(origin);
    final kind = _classify(text);
    if (kind == _Kind.js) {
      final r = await _callPlugin(origin, text, 'play', {'roomId': roomId});
      final m = (r as Map?)?.cast<String, dynamic>() ?? {};
      final url = '${m['url'] ?? ''}';
      if (!url.startsWith('http')) {
        throw Exception('AngelLive 未获取到播放地址（roomId=$roomId）');
      }
      return (url: url, headers: _stringMap(m['headers']));
    }
    if (kind == _Kind.json) {
      final url = _jsonRoomUrl(text, roomId);
      if (url != null && url.startsWith('http')) {
        return (url: url, headers: const <String, String>{});
      }
      throw Exception('AngelLive JSON 配置里找不到房间 $roomId 的播放地址');
    }
    // m3u/txt 频道本应是直链；占位符落到这里说明 roomId 本身是链
    if (roomId.startsWith('http')) {
      return (url: roomId, headers: const <String, String>{});
    }
    throw Exception('AngelLive 无法解析播放地址（roomId=$roomId）');
  }

  // ---- 内容拉取与形态识别 ----

  static Future<String> _fetchText(String origin) async {
    final o = origin.trim();
    if (LocalFiles.isLocalRef(o)) {
      return LocalFiles.readText(o);
    }
    if (o.startsWith('http://') || o.startsWith('https://')) {
      final resp = await http.get(Uri.parse(o), headers: const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 '
                'Chrome/130 Mobile Safari/537.36',
      }).timeout(const Duration(seconds: 25));
      if (resp.statusCode != 200) {
        throw Exception('AngelLive 源下载失败 HTTP ${resp.statusCode}');
      }
      final text = utf8.decode(resp.bodyBytes, allowMalformed: true);
      if (text.length > 2 * 1024 * 1024) {
        throw Exception('AngelLive 源内容过大（${text.length ~/ 1024} KB），已中止');
      }
      return text;
    }
    // 本地文件路径（文件导入存的绝对路径）
    final f = File(o);
    if (await f.exists()) return f.readAsString();
    // 直接传进来的内容文本（JS/JSON/m3u/txt 全文）
    if (o.contains('\n') || o.startsWith('{') || o.startsWith('[')) {
      return origin;
    }
    throw Exception('AngelLive 源地址无法识别：$origin');
  }

  static _Kind _classify(String text) {
    final t = text.trim();
    if (t.startsWith('#EXTM3U') || t.contains('#EXTINF')) {
      return _Kind.playlist;
    }
    if (t.startsWith('{') || t.startsWith('[')) {
      try {
        jsonDecode(t);
        return _Kind.json;
      } catch (_) {
        // 以 { 开头但不是 JSON，可能是 JS 对象字面量插件，往下判
      }
    }
    if (_looksLikeJs(t)) return _Kind.js;
    // txt 直播列表：#genre# 分组行或 频道名,http... 行
    if (t.contains('#genre#') ||
        RegExp(r'^[^,\n]+,https?://', multiLine: true).hasMatch(t)) {
      return _Kind.playlist;
    }
    return _Kind.js;
  }

  static bool _looksLikeJs(String t) {
    return t.contains('getCategoryList') ||
        t.contains('getRoomList') ||
        t.contains('getPlayQualit') ||
        t.contains('getPlayUrl') ||
        t.contains('searchRooms') ||
        t.contains('module.exports') ||
        t.contains('export default') ||
        RegExp(r'\bfunction\s+\w+\s*\(').hasMatch(t) ||
        t.contains('=>');
  }

  static Future<List<LiveChannel>> _channelsFrom(String origin, String text,
      {required int depth}) async {
    switch (_classify(text)) {
      case _Kind.playlist:
        return LiveParser.parse(text);
      case _Kind.json:
        return _channelsFromJson(origin, text, depth: depth);
      case _Kind.js:
        return _channelsFromPlugin(origin, text);
    }
  }

  // ---- JSON 配置 / 房间列表 ----

  static Future<List<LiveChannel>> _channelsFromJson(
      String origin, String text,
      {required int depth}) async {
    final j = jsonDecode(text);
    if (j is List) return _roomsToChannels(origin, j, group: '直播');
    if (j is! Map) throw Exception('AngelLive JSON 配置格式不正确');
    final m = j.cast<String, dynamic>();
    final cfgName = '${m['name'] ?? m['title'] ?? ''}';

    // 自带房间数组优先
    for (final key in ['channels', 'rooms', 'list', 'data', 'items']) {
      final v = m[key];
      if (v is List && v.isNotEmpty) {
        return _roomsToChannels(origin, v,
            group: cfgName.isEmpty ? '直播' : cfgName);
      }
      if (v is Map) {
        for (final k2 in ['list', 'rooms', 'channels']) {
          final v2 = v[k2];
          if (v2 is List && v2.isNotEmpty) {
            return _roomsToChannels(origin, v2,
                group: cfgName.isEmpty ? '直播' : cfgName);
          }
        }
      }
    }

    // {name,url/server,...} 指向 m3u/txt/JSON/JS 插件：递归拉取。
    // 占位符挂 target（真正产出房间的那一层），resolve 时直接
    // 回 target 按 roomId 取链，不必再绕一层 JSON。
    final target =
        '${m['url'] ?? m['server'] ?? m['apiUrl'] ?? m['api'] ?? m['link'] ?? ''}'
            .trim();
    if (target.startsWith('http') && depth < 2) {
      final inner = await _fetchText(target);
      final channels = await _channelsFrom(target, inner, depth: depth + 1);
      if (cfgName.isEmpty) return channels;
      return [
        for (final c in channels)
          LiveChannel(
            group: c.group == '直播' ? cfgName : c.group,
            name: c.name,
            urls: c.urls,
          ),
      ];
    }
    throw Exception('AngelLive JSON 配置里没有房间列表也没有列表地址');
  }

  static List<LiveChannel> _roomsToChannels(
      String origin, List<dynamic> rooms,
      {required String group}) {
    final out = <LiveChannel>[];
    for (final r in rooms) {
      if (r is! Map) continue;
      final m = r.cast<String, dynamic>();
      final title = '${m['title'] ?? m['name'] ?? ''}'.trim();
      final user = '${m['userName'] ?? m['nickname'] ?? m['anchor'] ?? ''}'
          .trim();
      final channelName = title.isNotEmpty && user.isNotEmpty && title != user
          ? '$user - $title'
          : (title.isNotEmpty ? title : user);
      if (channelName.isEmpty) continue;
      final direct = _firstHttpUrl(m);
      final roomId = '${m['roomId'] ?? m['id'] ?? m['rid'] ?? ''}'.trim();
      final urls = <String>[
        if (roomId.isNotEmpty)
          'angellive://${Uri.encodeComponent(origin)}#$roomId'
        else if (direct != null)
          direct,
      ];
      if (urls.isEmpty) continue;
      out.add(LiveChannel(
        group: '${m['group'] ?? m['category'] ?? m['platform'] ?? group}',
        name: channelName,
        urls: urls,
      ));
      if (out.length >= _maxRooms) break;
    }
    return out;
  }

  static String? _firstHttpUrl(Map<String, dynamic> m) {
    for (final k in ['url', 'playUrl', 'streamUrl', 'm3u8', 'liveUrl']) {
      final v = '${m[k] ?? ''}'.trim();
      if (v.startsWith('http')) return v;
    }
    final qualities = m['qualitys'] ?? m['qualities'];
    if (qualities is List) {
      for (final q in qualities) {
        if (q is Map) {
          final v = '${q['url'] ?? ''}'.trim();
          if (v.startsWith('http')) return v;
        }
      }
    }
    return null;
  }

  /// JSON 占位符回查：按 roomId 在房间数组里找直链。
  static String? _jsonRoomUrl(String text, String roomId) {
    final j = jsonDecode(text);
    final lists = <List<dynamic>>[];
    if (j is List) lists.add(j);
    if (j is Map) {
      for (final key in ['channels', 'rooms', 'list', 'data', 'items']) {
        final v = j[key];
        if (v is List) lists.add(v);
        if (v is Map) {
          for (final k2 in ['list', 'rooms', 'channels']) {
            if (v[k2] is List) lists.add(v[k2] as List);
          }
        }
      }
    }
    for (final list in lists) {
      for (final r in list) {
        if (r is! Map) continue;
        final m = r.cast<String, dynamic>();
        final id = '${m['roomId'] ?? m['id'] ?? m['rid'] ?? ''}'.trim();
        if (id == roomId) return _firstHttpUrl(m);
      }
    }
    return null;
  }

  // ---- JS 插件 ----

  static Future<List<LiveChannel>> _channelsFromPlugin(
      String origin, String code) async {
    final r = await _callPlugin(origin, code, 'channels', const {});
    final m = (r as Map?)?.cast<String, dynamic>() ?? {};
    final group = '${m['group'] ?? ''}'.trim();
    final pluginName = '${m['pluginName'] ?? ''}'.trim();
    final rooms = (m['rooms'] as List?) ?? const [];
    final out = <LiveChannel>[];
    for (final room in rooms) {
      if (room is! Map) continue;
      final rm = room.cast<String, dynamic>();
      final title = '${rm['title'] ?? ''}'.trim();
      final user = '${rm['userName'] ?? ''}'.trim();
      final channelName = title.isNotEmpty && user.isNotEmpty && title != user
          ? '$user - $title'
          : (title.isNotEmpty ? title : user);
      if (channelName.isEmpty) continue;
      final roomId = '${rm['roomId'] ?? ''}'.trim();
      final direct = '${rm['url'] ?? ''}'.trim();
      final urls = <String>[
        if (roomId.isNotEmpty)
          'angellive://${Uri.encodeComponent(origin)}#$roomId'
        else if (direct.startsWith('http'))
          direct,
      ];
      if (urls.isEmpty) continue;
      out.add(LiveChannel(
        group: group.isNotEmpty
            ? group
            : (pluginName.isNotEmpty ? pluginName : '直播'),
        name: channelName,
        urls: urls,
      ));
      if (out.length >= _maxRooms) break;
    }
    if (out.isEmpty) {
      throw Exception('AngelLive 插件没有返回房间列表');
    }
    return out;
  }

  static Future<dynamic> _callPlugin(String origin, String code,
      String method, Map<String, dynamic> args) {
    return _bridgeFor(origin).call(
      bootstrap: _bootstrap,
      pluginCode: _preprocessJs(code),
      method: method,
      args: args,
      // origin 可能是整段插件代码原文，授权键别存全文
      guard: PluginGuardContext(
        key: origin.length <= 500 ? origin : 'angellive:${origin.hashCode}',
        name: _originLabel(origin),
      ),
      freshRuntimePerRound: true,
      maxRounds: 80,
      timeout: const Duration(seconds: 60),
    );
  }

  static String _originLabel(String origin) {
    final o = origin.trim();
    if (o.startsWith('http') || LocalFiles.isLocalRef(o)) {
      final seg = Uri.tryParse(o)?.pathSegments.lastOrNull ?? '';
      if (seg.isNotEmpty) return seg;
    }
    return 'AngelLive 插件';
  }

  static Map<String, String> _stringMap(dynamic v) {
    if (v is! Map) return const {};
    return {
      for (final e in v.entries)
        if ('${e.value}'.isNotEmpty) '${e.key}': '${e.value}',
    };
  }

  /// ESM 写法粗转 CJS：import 行删掉（axios 等垫片已是全局），
  /// export default -> module.exports，export const/function
  /// 去掉 export。只在出现 export/import 时动，避免误伤字符串。
  static String _preprocessJs(String code) {
    if (!code.contains('export ') && !code.contains('import ')) return code;
    var c = code;
    c = c.replaceAll(
        RegExp(r'''^\s*import\s+[^;\n]*?from\s*['"][^'"]*['"];?\s*$''',
            multiLine: true),
        '');
    c = c.replaceAll(
        RegExp(r'''^\s*import\s*['"][^'"]*['"];?\s*$''', multiLine: true), '');
    c = c.replaceAll(RegExp(r'\bexport\s+default\s+'), 'module.exports = ');
    c = c.replaceAll(
        RegExp(r'\bexport\s+(?=(?:const|let|var|function|class|async)\b)'),
        '');
    c = c.replaceAllMapped(
        RegExp(r'\bexport\s*\{([^}]*)\}\s*;?'),
        (m) => 'module.exports = {${m[1]}};');
    return c;
  }

  /// 插件宿主垫片 + __call 分发。方法发现宽容：全局函数 /
  /// module.exports / platform / plugin / LiveParse / AngelLive
  /// 对象都找，函数名别名与参数形状逐个试（__need 必须上抛，
  /// 否则重放桥拿不到宿主请求）。返回值在 JS 侧先归一成
  /// {group,pluginName,rooms:[{roomId,title,userName,cover,url}]}
  /// / {url,headers}，Dart 侧只做映射。
  static const _bootstrap = r'''
var exports = {};
var module = { exports: exports };
if (typeof console === 'undefined') {
  globalThis.console = { log: function () {}, warn: function () {},
    error: function () {}, info: function () {}, debug: function () {} };
}
function __alParseBody(text) {
  if (typeof text !== 'string') return text;
  var t = text.trim();
  if (t && (t[0] === '{' || t[0] === '[')) {
    try { return JSON.parse(t); } catch (e) {}
  }
  return text;
}
function __alHeadersMap(h) {
  var out = {};
  if (!h) return out;
  if (h.__alMap) h = h.__alMap;
  if (typeof h.forEach === 'function' && !Array.isArray(h)) {
    try { h.forEach(function (v, k) { out[String(k)] = String(v); }); return out; }
    catch (e) {}
  }
  if (Array.isArray(h)) {
    h.forEach(function (p) { if (p && p.length >= 2) out[String(p[0])] = String(p[1]); });
    return out;
  }
  for (var k in h) out[k] = String(h[k]);
  return out;
}
function __alHttp(method, url, body, options) {
  options = options || {};
  var headers = __alHeadersMap(options.headers);
  var bodyText = '';
  var data = body !== undefined && body !== null ? body : options.body;
  if (data === undefined || data === null) data = options.data;
  if (data != null) {
    if (typeof data === 'string') bodyText = data;
    else if (typeof URLSearchParams !== 'undefined' && data instanceof URLSearchParams) {
      bodyText = data.toString();
    } else {
      bodyText = JSON.stringify(data);
      var hasCt = false;
      for (var h in headers) if (h.toLowerCase() === 'content-type') hasCt = true;
      if (!hasCt) headers['Content-Type'] = 'application/json';
    }
  }
  var r = __hostCall('idjHttp', {
    method: String(method || 'GET').toUpperCase(), url: String(url),
    headers: headers, body: bodyText, timeoutMs: options.timeout || 20000
  });
  return { status: r.status, body: r.body, headers: r.headers || {} };
}
function __alResponse(r) {
  var hdrs = {};
  for (var k in r.headers) hdrs[k] = r.headers[k];
  hdrs.get = function (n) {
    var ln = String(n).toLowerCase();
    for (var kk in r.headers) if (kk.toLowerCase() === ln) return r.headers[kk];
    return null;
  };
  return {
    ok: r.status >= 200 && r.status < 300,
    status: r.status, statusText: '', headers: hdrs,
    body: r.body, data: __alParseBody(r.body),
    text: function () { return Promise.resolve(r.body); },
    json: function () { return Promise.resolve(JSON.parse(r.body)); }
  };
}
// fetch：标准 Response 形状（text()/json()/ok/status/headers.get），
// 额外带 body/data 兼容非标准插件。挂 globalThis 而非 var 声明，
// 插件自带 const fetch 时不冲突。
globalThis.fetch = function (url, options) {
  options = options || {};
  var u = (url && typeof url === 'object') ? (url.url || '') : url;
  return Promise.resolve(__alResponse(
    __alHttp(options.method || 'GET', u, null, options)));
};
// request：返回带 body/data/status/text()/json() 属性的 String 对象，
// JSON.parse(res)、res.body、res.data 三种用法都能通。
function __alRequestResult(r) {
  var s = new String(r.body);
  s.body = r.body;
  s.data = __alParseBody(r.body);
  s.status = r.status;
  s.statusCode = r.status;
  s.headers = r.headers;
  s.text = function () { return Promise.resolve(r.body); };
  s.json = function () { return Promise.resolve(JSON.parse(r.body)); };
  return s;
}
globalThis.request = function (a, b) {
  var opt = {};
  var url = '';
  if (typeof a === 'string') { url = a; opt = b || {}; }
  else if (a && typeof a === 'object') { opt = a; url = a.url || ''; }
  return Promise.resolve(__alRequestResult(
    __alHttp(opt.method || 'GET', url, null, opt)));
};
globalThis.request.get = function (url, opt) {
  opt = opt || {}; opt.method = 'GET';
  return globalThis.request(url, opt);
};
globalThis.request.post = function (url, body, opt) {
  opt = opt || {}; opt.method = 'POST'; opt.body = body;
  return globalThis.request(url, opt);
};
// $fetch：MusicFree 形状 {data,body,status,headers}
function __alFetchResult(r) {
  return { data: __alParseBody(r.body), body: r.body,
    status: r.status, statusCode: r.status, headers: r.headers };
}
globalThis.$fetch = function (url, options) {
  options = options || {};
  return Promise.resolve(__alFetchResult(
    __alHttp(options.method || 'GET', url, null, options)));
};
globalThis.$fetch.get = function (url, a, b) {
  var opt = (a && (a.headers || a.timeout)) ? a : (b || {});
  return Promise.resolve(__alFetchResult(__alHttp('GET', url, null, opt)));
};
globalThis.$fetch.post = function (url, body, opt) {
  return Promise.resolve(__alFetchResult(__alHttp('POST', url, body, opt || {})));
};
function __alQuery(url, params) {
  if (!params) return url;
  var parts = [];
  for (var k in params) {
    if (params[k] === undefined || params[k] === null) continue;
    parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(params[k])));
  }
  if (!parts.length) return url;
  return url + (url.indexOf('?') >= 0 ? '&' : '?') + parts.join('&');
}
function __alAxios(defaults) {
  defaults = defaults || {};
  function req(config) {
    config = config || {};
    var method = String(config.method || 'get').toUpperCase();
    var url = __alQuery(String(config.url || ''), config.params);
    var headers = {};
    var dh = __alHeadersMap(defaults.headers);
    for (var k in dh) headers[k] = dh[k];
    var ch = __alHeadersMap(config.headers);
    for (var k2 in ch) headers[k2] = ch[k2];
    var r = __alHttp(method, url, config.data, { headers: headers, timeout: config.timeout });
    var out = { data: __alParseBody(r.body), body: r.body,
      status: r.status, statusCode: r.status, headers: r.headers };
    if (r.status >= 400) {
      var err = new Error('Request failed with status code ' + r.status);
      err.response = out;
      throw err;
    }
    return Promise.resolve(out);
  }
  req.get = function (url, config) {
    config = config || {}; config.method = 'get'; config.url = url; return req(config);
  };
  req.post = function (url, data, config) {
    config = config || {}; config.method = 'post'; config.url = url; config.data = data; return req(config);
  };
  req.put = function (url, data, config) {
    config = config || {}; config.method = 'put'; config.url = url; config.data = data; return req(config);
  };
  req.delete = function (url, config) {
    config = config || {}; config.method = 'delete'; config.url = url; return req(config);
  };
  req.create = function (d) { return __alAxios(d); };
  req.default = req;
  return req;
}
globalThis.axios = __alAxios();
var __alHe = {
  decode: function (s) {
    if (s == null) return '';
    return String(s)
      .replace(/&#x([0-9a-fA-F]+);/g, function (_, h) { return String.fromCharCode(parseInt(h, 16)); })
      .replace(/&#(\d+);/g, function (_, d) { return String.fromCharCode(parseInt(d, 10)); })
      .replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&#39;/g, "'")
      .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&nbsp;/g, ' ')
      .replace(/&amp;/g, '&');
  },
  encode: function (s) {
    return String(s == null ? '' : s).replace(/&/g, '&amp;').replace(/</g, '&lt;')
      .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }
};
function require(name) {
  if (name === 'axios') return __alAxios();
  if (name === 'he') return __alHe;
  throw new Error('AngelLive 插件 require 了未支持的模块: ' + name);
}
if (typeof globalThis.Headers === 'undefined') {
  globalThis.Headers = function (init) {
    this.__alMap = __alHeadersMap(init);
  };
  globalThis.Headers.prototype.get = function (n) {
    var ln = String(n).toLowerCase();
    for (var k in this.__alMap) if (k.toLowerCase() === ln) return this.__alMap[k];
    return null;
  };
  globalThis.Headers.prototype.set = function (n, v) { this.__alMap[String(n)] = String(v); };
  globalThis.Headers.prototype.append = globalThis.Headers.prototype.set;
  globalThis.Headers.prototype.has = function (n) { return this.get(n) !== null; };
}
if (typeof globalThis.URLSearchParams === 'undefined') {
  globalThis.URLSearchParams = function (init) {
    this.__alPairs = [];
    if (typeof init === 'string') {
      var s = init.replace(/^\?/, '');
      if (s) s.split('&').forEach(function (p) {
        var i = p.indexOf('=');
        this.__alPairs.push(i < 0
          ? [decodeURIComponent(p), '']
          : [decodeURIComponent(p.slice(0, i)), decodeURIComponent(p.slice(i + 1).replace(/\+/g, ' '))]);
      }, this);
    } else if (init && typeof init === 'object') {
      for (var k in init) this.__alPairs.push([k, String(init[k])]);
    }
  };
  globalThis.URLSearchParams.prototype.append = function (k, v) {
    this.__alPairs.push([String(k), String(v)]);
  };
  globalThis.URLSearchParams.prototype.set = function (k, v) {
    this.__alPairs = this.__alPairs.filter(function (p) { return p[0] !== String(k); });
    this.__alPairs.push([String(k), String(v)]);
  };
  globalThis.URLSearchParams.prototype.get = function (k) {
    for (var i = 0; i < this.__alPairs.length; i++) {
      if (this.__alPairs[i][0] === String(k)) return this.__alPairs[i][1];
    }
    return null;
  };
  globalThis.URLSearchParams.prototype.toString = function () {
    return this.__alPairs.map(function (p) {
      return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
    }).join('&');
  };
}
function __alUnwrap(v) {
  if (typeof v === 'string') {
    var t = v.trim();
    if (t && (t[0] === '{' || t[0] === '[')) {
      try { return JSON.parse(t); } catch (e) {}
    }
  }
  return v;
}
// 从各种返回形状里抠数组：本身 / {list|data|rooms|items|result:[...]}
// / {data:{list:[...]}}
function __alList(v) {
  v = __alUnwrap(v);
  if (Array.isArray(v)) return v;
  if (v && typeof v === 'object') {
    var keys = ['list', 'rooms', 'items', 'result', 'data', 'channels'];
    for (var i = 0; i < keys.length; i++) {
      var inner = __alUnwrap(v[keys[i]]);
      if (Array.isArray(inner)) return inner;
      if (inner && typeof inner === 'object') {
        var deep = __alList(inner);
        if (deep.length) return deep;
      }
    }
  }
  return [];
}
var __alAliases = {
  categories: ['getCategoryList', 'getCategories', 'getCategory',
    'getLiveCategories', 'categories', 'getChannelList'],
  rooms: ['getRoomList', 'getRooms', 'getLiveList', 'getRecommendRooms',
    'getRoomListByCategory', 'rooms', 'getList'],
  search: ['searchRooms', 'searchRoom', 'search'],
  qualities: ['getPlayQualites', 'getPlayQualities', 'getQualities',
    'getPlayQuality', 'getStreamQualities', 'getQualityList'],
  playUrl: ['getPlayUrl', 'getPlayURL', 'getStreamUrl', 'getLiveUrl',
    'playUrl', 'getUrl']
};
// 插件对象候选：module.exports / exports / 全局 platform、plugin、
// LiveParse、AngelLive / 顶层函数拼成的对象。裸标识符用 typeof
// 探，插件用 const 声明时闭包可见、未声明时不抛错。
function __alCandidates() {
  var out = [];
  function push(o) {
    if (o && (typeof o === 'object' || typeof o === 'function') &&
        out.indexOf(o) < 0) out.push(o);
  }
  push(module.exports);
  push(exports);
  if (typeof platform !== 'undefined') push(platform);
  if (typeof plugin !== 'undefined') push(plugin);
  if (typeof LiveParse !== 'undefined') push(LiveParse);
  if (typeof AngelLive !== 'undefined') push(AngelLive);
  push(globalThis.platform);
  push(globalThis.plugin);
  push(globalThis.LiveParse);
  push(globalThis.AngelLive);
  push(globalThis.default);
  var globals = {};
  var names = [];
  for (var k in __alAliases) names = names.concat(__alAliases[k]);
  names.forEach(function (n) {
    try {
      var f = eval('typeof ' + n + " !== 'undefined' ? " + n + ' : undefined');
      if (typeof f === 'function') globals[n] = f;
    } catch (e) {}
  });
  if (Object.keys(globals).length) push(globals);
  return out;
}
function __alFind(kind) {
  var aliases = __alAliases[kind] || [];
  var cands = __alCandidates();
  for (var i = 0; i < cands.length; i++) {
    for (var j = 0; j < aliases.length; j++) {
      if (typeof cands[i][aliases[j]] === 'function') {
        return { fn: cands[i][aliases[j]], self: cands[i] };
      }
    }
  }
  return null;
}
function __alPluginName() {
  var cands = __alCandidates();
  for (var i = 0; i < cands.length; i++) {
    var n = cands[i].name || cands[i].platform || cands[i].id;
    if (typeof n === 'string' && n) return n;
  }
  return '';
}
// 逐个试参数形状；__need 是重放桥的宿主请求信号，必须上抛，
// 其余异常视为该形状不对，试下一个。validate 返回真才算成功。
async function __alTry(found, argSets, validate) {
  if (!found) return null;
  var lastErr = null;
  for (var i = 0; i < argSets.length; i++) {
    try {
      var v = __alUnwrap(await found.fn.apply(found.self, argSets[i]));
      if (!validate || validate(v)) return v;
    } catch (e) {
      if (e && e.__need) throw e;
      lastErr = e;
    }
  }
  if (lastErr) throw lastErr;
  return null;
}
function __alCategoryOf(c) {
  if (!c || typeof c !== 'object') return null;
  var kids = c.children || c.subCategories || c.subs || c.list;
  if (Array.isArray(kids) && kids.length && typeof kids[0] === 'object' &&
      (kids[0].id !== undefined || kids[0].categoryId !== undefined)) {
    var leaf = __alCategoryOf(kids[0]);
    if (leaf) {
      leaf.name = String(c.name || c.title || '') +
        (leaf.name ? ' · ' + leaf.name : '');
      return leaf;
    }
  }
  var id = c.id !== undefined ? c.id
    : (c.categoryId !== undefined ? c.categoryId
    : (c.cid !== undefined ? c.cid
    : (c.typeId !== undefined ? c.typeId : '')));
  return { id: id, name: String(c.name || c.title || ''), raw: c };
}
function __alRoomOf(r) {
  if (!r || typeof r !== 'object') return null;
  var roomId = r.roomId !== undefined ? r.roomId
    : (r.id !== undefined ? r.id
    : (r.rid !== undefined ? r.rid : ''));
  var url = '';
  var urlKeys = ['url', 'playUrl', 'streamUrl', 'm3u8', 'liveUrl'];
  for (var i = 0; i < urlKeys.length; i++) {
    var v = String(r[urlKeys[i]] || '');
    if (v.indexOf('http') === 0) { url = v; break; }
  }
  return {
    roomId: String(roomId === null || roomId === undefined ? '' : roomId),
    title: String(r.title || r.name || ''),
    userName: String(r.userName || r.nickname || r.anchor || r.user || ''),
    cover: String(r.cover || r.pic || r.avatar || r.thumb || ''),
    online: r.online !== undefined ? r.online : (r.onlineCount || ''),
    url: url
  };
}
async function __alChannels() {
  var group = '';
  var category = null;
  var catFn = __alFind('categories');
  if (catFn) {
    try {
      var catsRaw = await __alTry(catFn, [[], [1], [{ page: 1 }]],
        function (v) { return __alList(v).length > 0; });
      var cats = __alList(catsRaw);
      if (cats.length) category = __alCategoryOf(cats[0]);
    } catch (e) {
      if (e && e.__need) throw e;
      // 分类取不到走默认分类，不挡房间列表
    }
  }
  if (!category) category = { id: '', name: '', raw: {} };
  group = category.name;
  var roomFn = __alFind('rooms');
  if (!roomFn) throw new Error('AngelLive 插件没有 getRoomList 函数');
  var cid = category.id;
  var argSets = [
    [cid, 1],
    [cid],
    [category.raw, 1],
    [category.raw],
    [{ categoryId: cid, id: cid, page: 1 }],
    [{ category: category.raw, page: 1 }],
    [1],
    []
  ];
  var roomsRaw = await __alTry(roomFn, argSets,
    function (v) { return __alList(v).length > 0; });
  var rooms = __alList(roomsRaw).map(__alRoomOf)
    .filter(function (r) { return r && (r.roomId || r.url) && (r.title || r.userName); })
    .slice(0, 100);
  return { group: group, pluginName: __alPluginName(), rooms: rooms };
}
function __alPlayOf(v) {
  v = __alUnwrap(v);
  if (typeof v === 'string' && v.indexOf('http') === 0) {
    return { url: v, headers: {} };
  }
  if (Array.isArray(v)) {
    for (var i = 0; i < v.length; i++) {
      var p = __alPlayOf(v[i]);
      if (p) return p;
    }
    return null;
  }
  if (v && typeof v === 'object') {
    var keys = ['url', 'playUrl', 'streamUrl', 'm3u8', 'liveUrl', 'data'];
    for (var j = 0; j < keys.length; j++) {
      var inner = v[keys[j]];
      if (typeof inner === 'string' && inner.indexOf('http') === 0) {
        var headers = {};
        var h = v.headers || v.header || {};
        if (h && typeof h === 'object') {
          for (var k in h) headers[k] = String(h[k]);
        }
        return { url: inner, headers: headers };
      }
      if (inner && typeof inner === 'object') {
        var deep = __alPlayOf(inner);
        if (deep) return deep;
      }
    }
  }
  return null;
}
async function __alPlay(roomId) {
  var roomObj = { roomId: roomId, id: roomId };
  var quality = null;
  var qFn = __alFind('qualities');
  if (qFn) {
    try {
      var qRaw = await __alTry(qFn,
        [[roomId], [roomObj], [{ roomId: roomId }]],
        function (v) { return __alList(v).length > 0 || !!__alPlayOf(v); });
      // 清晰度列表里直接带 url 时拿第一条
      var direct = __alPlayOf(qRaw);
      if (direct) return direct;
      var qs = __alList(qRaw);
      if (qs.length) quality = qs[0];
    } catch (e) {
      if (e && e.__need) throw e;
      // 清晰度取不到不挡 getPlayUrl 直取
    }
  }
  var pFn = __alFind('playUrl');
  if (!pFn) {
    throw new Error('AngelLive 插件没有 getPlayUrl 函数，清晰度列表也不带地址');
  }
  var argSets = quality !== null
    ? [[roomId, quality], [roomObj, quality], [quality],
       [{ roomId: roomId, quality: quality }], [roomId], [roomObj]]
    : [[roomId], [roomObj], [{ roomId: roomId }]];
  var played = await __alTry(pFn, argSets,
    function (v) { return !!__alPlayOf(v); });
  var out = __alPlayOf(played);
  if (!out) throw new Error('AngelLive 未获取到播放地址');
  return out;
}
async function __call(method, args) {
  args = args || {};
  if (method === 'channels') return __alChannels();
  if (method === 'play') return __alPlay(String(args.roomId || ''));
  throw new Error('未知方法 ' + method);
}
''';
}

enum _Kind { js, json, playlist }
