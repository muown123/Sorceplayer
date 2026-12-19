import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'tvbox.dart';
import 'local_files.dart';

/// MusicFree 音乐源引擎，兼容两种写法：
/// 1. tabLibrary 版（lytvs 等）：顶层 async function
///    getConfig/getSongs/getPlaylists/search(text)/getSongInfo(extText)，
///    宿主全局 $fetch.get/post、jsonify、argsify、ENV.get，
///    返回 jsonify 字符串 {list:[{id,name,artist:{name},album:{name},
///    cover,duration,ext}]} / {urls:[{url,headers}]}。
/// 2. 标准 MusicFree 版（TS 编译）：module.exports =
///    {platform, search(query,page,type), getMediaSource(item,quality),
///    getLyric, getTopLists, getTopListDetail}，require('axios'/'he')。
///
/// 统一输出与 IdjMedia 音乐方法形状一致：search→{items:[track]}，
/// charts→{charts:[{name,tracks}]}，play→{url,headers,quality}，
/// lyrics→{lrc,tlyric}。track 保留 ext（tab 版）与 mfRaw（标准版原对象）
/// 供 play/lyrics 回传。
///
/// 这类源有模块级缓存变量（ticket 等），必须每轮在新作用域重跑
/// 源码，否则重放序号错位（见 JsBridge.freshRuntimePerRound）。
class MusicFreeSpider {
  /// 标识：'musicfree:<源链接或 file:// 路径>'。
  final String id;
  final String name;

  MusicFreeSpider({required this.id, required this.name});

  static final _bridges = <String, JsBridge>{};
  JsBridge get _bridge => _bridges.putIfAbsent(id, JsBridge.new);

  /// 代码缓存带 10 分钟 TTL：源更新后不会永久用旧代码。
  static final _codeCache = <String, (String, int)>{};
  static const _codeTtlMs = 10 * 60 * 1000;

  static void clearCodeCache() => _codeCache.clear();

  static void seedCode(String id, String code) =>
      _codeCache[id] = (code, DateTime.now().millisecondsSinceEpoch);

  Future<String> _code() async {
    final cached = _codeCache[id];
    if (cached != null &&
        DateTime.now().millisecondsSinceEpoch - cached.$2 < _codeTtlMs) {
      return cached.$1;
    }
    final origin = id.startsWith('musicfree:') ? id.substring(10) : id;
    String code;
    if (LocalFiles.isLocalRef(origin)) {
      code = await LocalFiles.readText(origin);
    } else {
      final _u = Uri.parse(origin);
      final resp = await http.get(
          _u.replace(queryParameters: {
            ..._u.queryParameters,
            '_sorce_t': '${DateTime.now().millisecondsSinceEpoch}'
          }),
          headers: const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36'
      }).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw Exception('音乐源下载失败 HTTP ${resp.statusCode}');
      }
      code = utf8.decode(resp.bodyBytes, allowMalformed: true);
    }
    if (code.length > 2 * 1024 * 1024) {
      throw Exception('音乐源代码过大（${code.length ~/ 1024} KB），已中止加载');
    }
    _codeCache[id] = (code, DateTime.now().millisecondsSinceEpoch);
    return code;
  }

  Future<dynamic> invokeRaw(String method, Map<String, dynamic> args) async {
    final code = await _code();
    return _bridge.call(
      bootstrap: _bootstrap,
      pluginCode: code,
      method: method,
      args: args,
      guard: PluginGuardContext(key: id, name: name),
      freshRuntimePerRound: true,
      // 榜单翻页类源宿主调用多，但给上限+总超时，超限抛错进
      // 错误页，不拖死进程（Build #24 点音乐源闪退防御）。
      maxRounds: 80,
      timeout: const Duration(seconds: 60),
    );
  }

  static const _bootstrap = r'''
var exports = {};
var module = { exports: exports };
function jsonify(o) { return JSON.stringify(o); }
function argsify(t) {
  if (t == null) return {};
  if (typeof t === 'string') {
    try { var v = JSON.parse(t); return (v && typeof v === 'object') ? v : {}; }
    catch (e) { return {}; }
  }
  return t;
}
var ENV = { get: function (k, d) { return d === undefined ? '' : d; } };
if (typeof atob === 'undefined') {
  var __b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var atob = function (s) {
    s = String(s).replace(/[^A-Za-z0-9+/=]/g, '');
    var out = '';
    for (var i = 0; i < s.length; i += 4) {
      var a = __b64chars.indexOf(s[i]), b = __b64chars.indexOf(s[i + 1]);
      var c = __b64chars.indexOf(s[i + 2]), d = __b64chars.indexOf(s[i + 3]);
      out += String.fromCharCode((a << 2) | (b >> 4));
      if (c >= 0 && s[i + 2] !== '=') out += String.fromCharCode(((b & 15) << 4) | (c >> 2));
      if (d >= 0 && s[i + 3] !== '=') out += String.fromCharCode(((c & 3) << 6) | d);
    }
    return out;
  };
  var btoa = function (s) {
    var out = '';
    for (var i = 0; i < s.length; i += 3) {
      var a = s.charCodeAt(i), b = i + 1 < s.length ? s.charCodeAt(i + 1) : 0,
          c = i + 2 < s.length ? s.charCodeAt(i + 2) : 0;
      out += __b64chars[a >> 2] + __b64chars[((a & 3) << 4) | (b >> 4)] +
        (i + 1 < s.length ? __b64chars[((b & 15) << 2) | (c >> 6)] : '=') +
        (i + 2 < s.length ? __b64chars[c & 63] : '=');
    }
    return out;
  };
}
function __mfParseBody(text) {
  if (typeof text !== 'string') return text;
  var t = text.trim();
  if (t && (t[0] === '{' || t[0] === '[')) {
    try { return JSON.parse(t); } catch (e) {}
  }
  return text;
}
function __mfHttp(method, url, body, options) {
  options = options || {};
  var headers = {};
  var oh = options.headers || {};
  for (var k in oh) headers[k] = String(oh[k]);
  var bodyText = '';
  if (body != null) {
    if (typeof body === 'string') bodyText = body;
    else if (body instanceof FormData) bodyText = body.__mfToString();
    else {
      bodyText = JSON.stringify(body);
      var hasCt = false;
      for (var h in headers) if (h.toLowerCase() === 'content-type') hasCt = true;
      if (!hasCt) headers['Content-Type'] = 'application/json';
    }
  }
  var r = __hostCall('idjHttp', {
    method: method, url: String(url), headers: headers, body: bodyText,
    timeoutMs: options.timeout || 20000
  });
  return {
    data: __mfParseBody(r.body), body: r.body,
    status: r.status, statusCode: r.status, headers: r.headers || {}
  };
}
var $fetch = {
  get: function (url, a, b) {
    var opt = (a && (a.headers || a.timeout)) ? a : (b || {});
    return Promise.resolve(__mfHttp('GET', url, null, opt));
  },
  post: function (url, body, opt) {
    return Promise.resolve(__mfHttp('POST', url, body, opt || {}));
  },
  put: function (url, body, opt) {
    return Promise.resolve(__mfHttp('PUT', url, body, opt || {}));
  },
  delete: function (url, a, b) {
    var opt = (a && (a.headers || a.timeout)) ? a : (b || {});
    return Promise.resolve(__mfHttp('DELETE', url, null, opt));
  }
};
function __mfQuery(url, params) {
  if (!params) return url;
  var parts = [];
  for (var k in params) {
    if (params[k] === undefined || params[k] === null) continue;
    parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(params[k])));
  }
  if (!parts.length) return url;
  return url + (url.indexOf('?') >= 0 ? '&' : '?') + parts.join('&');
}
function __mfAxios(defaults) {
  defaults = defaults || {};
  function req(config) {
    config = config || {};
    var method = String(config.method || 'get').toUpperCase();
    var url = __mfQuery(String(config.url || ''), config.params);
    var headers = {};
    var dh = defaults.headers || {};
    for (var k in dh) headers[k] = dh[k];
    var ch = config.headers || {};
    for (var k2 in ch) headers[k2] = ch[k2];
    var body = config.data !== undefined ? config.data : null;
    var r = __mfHttp(method, url, body, { headers: headers, timeout: config.timeout });
    if (r.status >= 400) {
      var err = new Error('Request failed with status code ' + r.status);
      err.response = r;
      throw err;
    }
    return Promise.resolve(r);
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
  req.create = function (d) { return __mfAxios(d); };
  req.default = req;
  return req;
}
var __mfHe = {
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
function __mfUtf8B64(s) {
  var bytes = [];
  var str = String(s);
  for (var i = 0; i < str.length; i++) {
    var cp = str.codePointAt(i);
    if (cp > 0xffff) i++;
    if (cp < 0x80) bytes.push(cp);
    else if (cp < 0x800) bytes.push(0xc0 | (cp >> 6), 0x80 | (cp & 63));
    else if (cp < 0x10000) bytes.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
    else bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
  }
  var bin = '';
  for (var j = 0; j < bytes.length; j++) bin += String.fromCharCode(bytes[j]);
  return btoa(bin);
}
function __mfB64Hex(b64) {
  var bin = atob(b64), out = '';
  for (var i = 0; i < bin.length; i++) {
    var h = bin.charCodeAt(i).toString(16);
    out += h.length < 2 ? '0' + h : h;
  }
  return out;
}
function __mfHash(alg) {
  return function (s) {
    var hex = __mfB64Hex(__hostCall('idjHash', { alg: alg, data: __mfUtf8B64(s) }));
    return { toString: function () { return hex; } };
  };
}
var __mfCryptoJs = {
  MD5: __mfHash('md5'), SHA1: __mfHash('sha1'), SHA256: __mfHash('sha256'),
  enc: {
    Utf8: { parse: function (s) { return s; }, stringify: function (s) { return String(s); } },
    Hex: { parse: function (s) { return s; }, stringify: function (s) { return String(s); } }
  }
};
function FormData() { this.__mfParts = []; }
FormData.prototype.append = function (k, v) { this.__mfParts.push([k, v]); };
FormData.prototype.__mfToString = function () {
  return this.__mfParts.map(function (p) {
    return encodeURIComponent(p[0]) + '=' + encodeURIComponent(String(p[1]));
  }).join('&');
};
function require(name) {
  if (name === 'axios') return __mfAxios();
  if (name === 'he') return __mfHe;
  if (name === 'crypto-js') return __mfCryptoJs;
  throw new Error('MusicFree 源 require 了未支持的模块: ' + name);
}
function __mfUnwrap(v) {
  if (typeof v === 'string') {
    try { return JSON.parse(v); } catch (e) { return v; }
  }
  return v;
}
function __mfName(v) {
  if (v == null) return '';
  if (typeof v === 'object') return String(v.name || '');
  return String(v);
}
function __mfTrack(it) {
  it = it || {};
  return {
    id: String(it.id == null ? '' : it.id),
    title: String(it.title || it.name || ''),
    artist: __mfName(it.artist),
    album: __mfName(it.album),
    cover: String(it.cover || it.artwork || it.pic || ''),
    duration: Number(it.duration || 0) || 0,
    ext: it.ext || null,
    mfRaw: it
  };
}
function __mfTracks(list) {
  return (Array.isArray(list) ? list : []).map(__mfTrack)
    .filter(function (t) { return t.id && t.title; });
}

function __mfLyricText(v) {
  v = __mfUnwrap(v);
  if (v == null) return '';
  if (typeof v === 'string') return v;
  if (Array.isArray(v)) {
    return v.map(function (x) {
      if (typeof x === 'string') return x;
      if (x && typeof x === 'object') {
        var t = String(x.text || x.lyric || x.lrc || x.content || '');
        var sec = Number(x.time != null ? x.time : (x.sec != null ? x.sec : -1));
        if (t && sec >= 0) {
          if (sec > 10000) sec = sec / 1000;
          var mm = Math.floor(sec / 60), ss = Math.floor(sec % 60);
          return '[' + (mm < 10 ? '0' : '') + mm + ':' + (ss < 10 ? '0' : '') + ss + ']' + t;
        }
        return t;
      }
      return '';
    }).filter(Boolean).join('\n');
  }
  if (typeof v === 'object') {
    var keys = ['rawLrc', 'lrc', 'lyric', 'lyrics', 'text', 'content', 'data'];
    for (var i = 0; i < keys.length; i++) {
      var t2 = __mfLyricText(v[keys[i]]);
      if (t2) return t2;
    }
  }
  return '';
}
function __mfLyricTrans(v) {
  v = __mfUnwrap(v);
  if (v && typeof v === 'object' && !Array.isArray(v)) {
    return __mfLyricText(v.translation || v.tlyric || v.translatedLyric || '');
  }
  return '';
}
function __mfStd() {
  var e = module.exports;
  return (e && (typeof e.getMediaSource === 'function' ||
    (typeof e.search === 'function' && e.platform))) ? e : null;
}
async function __mfCharts() {
  var std = __mfStd();
  if (std && typeof std.getTopLists === 'function') {
    var groups = __mfUnwrap(await std.getTopLists()) || [];
    for (var i = 0; i < groups.length; i++) {
      var lists = groups[i].data || groups[i].list || [];
      if (!lists.length) continue;
      var detail = __mfUnwrap(await std.getTopListDetail(lists[0])) || {};
      var tracks = __mfTracks(detail.musicList || detail.list || []);
      if (tracks.length) {
        return { charts: [{ name: String(lists[0].title || groups[i].title || '榜单'), tracks: tracks }] };
      }
    }
    throw new Error('榜单为空');
  }
  if (typeof getConfig === 'function') {
    var cfg = __mfUnwrap(await getConfig()) || {};
    var gs = (cfg.tabLibrary && cfg.tabLibrary.groups) || cfg.groups || [];
    var songGroups = gs.filter(function (g) { return g.type === 'song'; });
    var pick = null;
    for (var j = 0; j < songGroups.length; j++) {
      if (/榜|热歌|飙升|新歌/.test(songGroups[j].name || '')) { pick = songGroups[j]; break; }
    }
    if (!pick) {
      for (var k = 0; k < songGroups.length; k++) {
        if (!/每日|喜欢|收藏|我的/.test(songGroups[k].name || '')) { pick = songGroups[k]; break; }
      }
    }
    if (pick && typeof getSongs === 'function') {
      var ext = Object.assign({}, pick.ext || {}, { page: 1 });
      var r = __mfUnwrap(await getSongs(JSON.stringify(ext))) || {};
      var tracks2 = __mfTracks(r.list || r.songs || []);
      if (tracks2.length) return { charts: [{ name: String(pick.name || '榜单'), tracks: tracks2 }] };
    }
    var plGroups = gs.filter(function (g) { return g.type === 'playlist'; });
    plGroups.sort(function (a, b) {
      var sa = /榜/.test(a.name || '') ? 0 : 1;
      var sb = /榜/.test(b.name || '') ? 0 : 1;
      return sa - sb;
    });
    if (plGroups.length && typeof getPlaylists === 'function' &&
        typeof getSongs === 'function') {
      var ext2 = Object.assign({}, plGroups[0].ext || {}, { page: 1 });
      var rp = __mfUnwrap(await getPlaylists(JSON.stringify(ext2))) || {};
      var pls = rp.list || [];
      if (pls.length && pls[0].ext) {
        var ext3 = Object.assign({}, pls[0].ext, { page: 1 });
        var rs = __mfUnwrap(await getSongs(JSON.stringify(ext3))) || {};
        var tracks3 = __mfTracks(rs.list || []);
        if (tracks3.length) {
          return { charts: [{ name: String(pls[0].name || plGroups[0].name || '歌单'), tracks: tracks3 }] };
        }
      }
    }
    if (songGroups.length && typeof getSongs === 'function') {
      var ext4 = Object.assign({}, songGroups[0].ext || {}, { page: 1 });
      var r4 = __mfUnwrap(await getSongs(JSON.stringify(ext4))) || {};
      var tracks4 = __mfTracks(r4.list || []);
      if (tracks4.length) {
        return { charts: [{ name: String(songGroups[0].name || '推荐'), tracks: tracks4 }] };
      }
    }
    throw new Error('榜单为空');
  }
  throw new Error('该音乐源不支持榜单');
}
async function __call(method, args) {
  args = args || {};
  var std = __mfStd();
  if (method === 'meta') {
    if (std) return { name: String(std.platform || ''), version: String(std.version || '') };
    if (typeof getConfig === 'function') {
      var cfg = __mfUnwrap(await getConfig()) || {};
      return { name: String(cfg.name || ''), version: '' };
    }
    return { name: '', version: '' };
  }
  if (method === 'charts') return __mfCharts();
  if (method === 'search') {
    var kw = String(args.keyword || ''), page = args.page || 1;
    if (std && typeof std.search === 'function') {
      var r = __mfUnwrap(await std.search(kw, page, 'music')) || {};
      return { items: __mfTracks(r.data || r.list || []) };
    }
    if (typeof search === 'function') {
      var r2 = __mfUnwrap(await search(JSON.stringify(
        { text: kw, keyword: kw, type: 'song', page: page }))) || {};
      return { items: __mfTracks(r2.list || r2.data || []) };
    }
    throw new Error('该音乐源不支持搜索');
  }
  if (method === 'play') {
    var quality = String(args.quality || '320k');
    if (std && typeof std.getMediaSource === 'function') {
      var qmap = { '128k': 'low', '320k': 'standard', 'flac': 'high' };
      var raw = args.mfRaw || args;
      var ms = __mfUnwrap(await std.getMediaSource(raw, qmap[quality] || quality)) || {};
      if (!ms.url) throw new Error('未获取到播放地址，换个源或音质试试');
      return { url: String(ms.url), headers: ms.headers || {}, quality: quality };
    }
    if (typeof getSongInfo === 'function') {
      var ext = args.ext || args.mfRaw || args;
      var info = __mfUnwrap(await getSongInfo(JSON.stringify(ext))) || {};
      var urls = info.urls || (info.url ? [info] : []);
      if (!urls.length || !urls[0].url) {
        throw new Error('未获取到播放地址，换个源或音质试试');
      }
      return {
        url: String(urls[0].url), headers: urls[0].headers || {},
        quality: quality
      };
    }
    throw new Error('该音乐源不支持播放');
  }
  if (method === 'lyrics') {
    // 各源 getLyric 入参/返回形状不一：函数名、传原对象还是 JSON
    // 字符串、返回字符串还是 {rawLrc} 都试，拿到非空即返回。
    var attempts = [];
    if (std) {
      var stdFn = std.getLyric || std.getLyrics || std.getLyricText;
      if (typeof stdFn === 'function') {
        attempts.push(function () { return stdFn.call(std, args.mfRaw || args); });
        attempts.push(function () { return stdFn.call(std, args); });
      }
    }
    var tabFn = (typeof getLyric === 'function') ? getLyric
      : (typeof getLyrics === 'function') ? getLyrics : null;
    if (tabFn) {
      attempts.push(function () { return tabFn(JSON.stringify(args.ext || args.mfRaw || args)); });
      attempts.push(function () { return tabFn(args.ext || args.mfRaw || args); });
      attempts.push(function () { return tabFn(JSON.stringify(args)); });
    }
    for (var ai = 0; ai < attempts.length; ai++) {
      try {
        var ly = await attempts[ai]();
        var lrc = __mfLyricText(ly);
        if (lrc) return { lrc: lrc, tlyric: __mfLyricTrans(ly) };
      } catch (e) {
        if (e && e.__need) throw e;
      }
    }
    return { lrc: '', tlyric: '' };
  }
  throw new Error('未知方法 ' + method);
}
''';
}
