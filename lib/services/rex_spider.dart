import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'source_config.dart';
import 'spider.dart';
import 'encrypted_source.dart';
import 'tvbox.dart';
import 'local_files.dart';

/// Rex / Forward JS 模块源（WidgetMetadata 格式，明文版）。
///
/// Site.type=8，Site.api=模块链接（或 file:// 本地文件），
/// Site.ext=模块代码原文（导入时拉好存下，离线可开、覆盖更新清缓存）。
/// 加密模块（文件头 REXENC/FWENC 等）无法解密，导入/打开时
/// 按实际种类明确提示用明文版；文件名带 enc 的明文照常打开。
///
/// 首页功能：WidgetMetadata.modules 即首页分区/分类（推荐/榜单/分类），
/// 映射为站点页分类 chips，第一个模块同时作首页列表；
/// params 支持 constant/enumeration/input/page（enumeration 取默认值，
/// 可在源配置里改？本版取模块声明的 value/首个 enumOptions）。
/// 详情 loadDetail(link)，播放 loadResource({link}) 返回线路数组，
/// 图集类 backdropPaths 进详情页剧照区。
///
/// 源配置（键=模块链接）：Cookie 注入 Widget.http 请求、
/// Worker 中转改写请求 URL、调试日志记录请求/响应。
class RexSpider implements Spider {
  @override
  final String name;
  final String api;
  final String code;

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

  RexSpider({required this.name, required this.api, required this.code});

  // bridge 按模块链接共享：Widget.storage（登录态/代理设置等）
  // 跨页面保留，模块自己存的东西不因翻页丢失。
  static final _bridges = <String, JsBridge>{};
  JsBridge get _bridge => _bridges.putIfAbsent(api, () => JsBridge());

  Map<String, dynamic>? _meta;
  SourceConfig? _cfg;

  // 结果缓存（此前 Rex 无结果缓存且 meta 每页重跑插件）：meta
  // 按模块静态常驻，首页/分类 5 分钟、详情常驻、播放 10 分钟，
  // 在途去重。键带 api+代码长度，覆盖更新换代码自动失效。
  static final _metaCache = <String, Map<String, dynamic>>{};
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
  String get _ck => '$api|${code.length}';

  /// 确凿加密提示（文件头判定，种类对应）；明文返回 null。
  static String? encryptedMessage(String text, {String name = ''}) =>
      EncryptedSource.messageOf(text, name: name);

  static bool looksLikeRex(String text) =>
      text.contains('WidgetMetadata') &&
      (text.contains('modules') || text.contains('loadDetail'));

  Future<SourceConfig> _config() async =>
      _cfg ??= await SourceConfigs.load(api);

  /// 拉模块代码（链接/本地文件），确凿加密按种类明确报错。
  static Future<String> fetchCode(String api) async {
    String text;
    if (LocalFiles.isLocalRef(api)) {
      text = await LocalFiles.readText(api);
    } else {
      final resp = await http
          .get(Uri.parse(TvBox.normalizeUrl(api)),
              headers: const {'User-Agent': 'Mozilla/5.0'})
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        throw Exception('Rex 模块下载失败 HTTP ${resp.statusCode}');
      }
      text = utf8.decode(resp.bodyBytes, allowMalformed: true);
    }
    final encMsg = encryptedMessage(text, name: api);
    if (encMsg != null) throw Exception(encMsg);
    return text;
  }

  Future<String> _code() async =>
      code.isNotEmpty ? code : await fetchCode(api);

  // bootstrap：Widget 宿主接口。http 走 JsBridge 的 idjHttp
  // （{status,body,headers,url}），Cookie/Worker 中转/调试日志
  // 在 Dart 侧 _invoke 前把配置注入 __rexCfg，bootstrap 内改写。
  static const _bootstrapHead = r'''
var __rexCfg = {cookie: '', workerUrl: '', debug: false};
function __rexRelay(url) {
  var w = __rexCfg.workerUrl || '';
  url = String(url || '');
  if (!w || url.indexOf(w) === 0) return url;
  if (/[=\/]$/.test(w)) return w + encodeURIComponent(url);
  if (w.indexOf('?') >= 0) return w + '&url=' + encodeURIComponent(url);
  return w + '/?url=' + encodeURIComponent(url);
}
function __rexHttp(method, url, options) {
  options = options || {};
  var headers = {};
  var src = options.headers || {};
  Object.keys(src).forEach(function(k) { headers[k] = String(src[k]); });
  var hasCookie = Object.keys(headers).some(function(k) {
    return k.toLowerCase() === 'cookie';
  });
  if (__rexCfg.cookie && !hasCookie) headers['Cookie'] = __rexCfg.cookie;
  var body = '';
  if (options.data != null) {
    body = typeof options.data === 'string'
      ? options.data : JSON.stringify(options.data);
    if (!Object.keys(headers).some(function(k) {
          return k.toLowerCase() === 'content-type'; }) &&
        typeof options.data !== 'string') {
      headers['Content-Type'] = 'application/json';
    }
  } else if (options.body != null) {
    body = typeof options.body === 'string'
      ? options.body : JSON.stringify(options.body);
  }
  var finalUrl = __rexRelay(url);
  if (options.params && typeof options.params === 'object') {
    var qs = Object.keys(options.params).map(function(k) {
      return encodeURIComponent(k) + '=' +
        encodeURIComponent(String(options.params[k]));
    }).join('&');
    if (qs) finalUrl += (finalUrl.indexOf('?') >= 0 ? '&' : '?') + qs;
  }
  var r = __hostCall('idjHttp', {
    method: method, url: finalUrl, headers: headers, body: body,
    timeoutMs: Math.round((options.timeout || 20) * 1000)
  });
  if (__rexCfg.debug) {
    __hostCall('rexLog', {key: __rexCfg.key || '', line: method + ' ' + finalUrl +
      ' -> HTTP ' + r.status + '（' + String(r.body || '').length + ' 字）'});
  }
  var data = r.body;
  var ct = (r.headers && (r.headers['content-type'] || '')) || '';
  if (typeof data === 'string' &&
      (ct.indexOf('json') >= 0 || /^\s*[\[{]/.test(data))) {
    try { data = JSON.parse(data); } catch (e) {}
  }
  return {data: data, status: r.status, statusCode: r.status,
          headers: r.headers || {}, url: r.url || finalUrl};
}
var Widget = {
  http: {
    get: function(url, options) {
      return Promise.resolve(__rexHttp('GET', url, options || {}));
    },
    post: function(url, options) {
      return Promise.resolve(__rexHttp('POST', url, options || {}));
    },
    request: function(options) {
      options = options || {};
      return Promise.resolve(__rexHttp(
        String(options.method || 'GET').toUpperCase(),
        options.url, options));
    }
  },
  storage: {
    get: function(k) {
      return Promise.resolve(
        Object.prototype.hasOwnProperty.call(__storage, k)
          ? __storage[k] : null);
    },
    set: function(k, v) {
      if (v === null || v === undefined) delete __storage[k];
      else __storage[k] = v;
      return Promise.resolve();
    },
    remove: function(k) { delete __storage[k]; return Promise.resolve(); },
    getItem: function(k) { return Widget.storage.get(k); },
    setItem: function(k, v) { return Widget.storage.set(k, v); },
    removeItem: function(k) { return Widget.storage.remove(k); }
  },
  html: { load: function(html) { return __rexCheerio(html); } }
};
if (typeof console === 'undefined') {
  var console = {log: function() {}, error: function() {},
                 warn: function() {}, info: function() {}};
}
''';

  // cheerio 子集：复用 Venera 的 HtmlDocument 解析器（__VEl/__vQuery），
  // 外层包 $(sel).each/find/attr/text/html/first/eq/length。
  static const _bootstrapTail = r'''
function __rexWrap(els) {
  var arr = els || [];
  var w = {length: arr.length};
  arr.forEach(function(el, i) { w[i] = el; });
  w.each = function(cb) {
    arr.forEach(function(el, i) { cb(i, el); });
    return w;
  };
  w.map = function(cb) {
    return __rexWrap(arr.map(function(el, i) { return cb(i, el); })
      .filter(function(x) { return x != null; }));
  };
  w.find = function(sel) {
    var out = [];
    arr.forEach(function(el) {
      if (el && el.querySelectorAll) {
        el.querySelectorAll(sel).forEach(function(x) { out.push(x); });
      }
    });
    return __rexWrap(out);
  };
  w.first = function() { return __rexWrap(arr.slice(0, 1)); };
  w.last = function() { return __rexWrap(arr.slice(-1)); };
  w.eq = function(i) {
    return __rexWrap(i < 0 ? arr.slice(i, i + 1 || undefined)
                           : arr.slice(i, i + 1));
  };
  w.attr = function(name) {
    var el = arr[0];
    return el && el.getAttribute ? el.getAttribute(name) : undefined;
  };
  w.text = function() {
    return arr.map(function(el) { return el ? el.text : ''; }).join('');
  };
  w.html = function() {
    var el = arr[0];
    return el ? el.innerHTML : null;
  };
  w.children = function(sel) {
    var out = [];
    arr.forEach(function(el) {
      (el && el.children ? el.children : []).forEach(function(c) {
        if (!sel || __vQuery(el, sel).indexOf(c) >= 0) out.push(c);
      });
    });
    return __rexWrap(out);
  };
  w.parent = function() {
    var out = [];
    arr.forEach(function(el) { if (el && el.parentNode) out.push(el.parentNode); });
    return __rexWrap(out);
  };
  w.toArray = function() { return arr.slice(); };
  w.get = function(i) { return arr[i]; };
  return w;
}
function __rexCheerio(html) {
  var doc = new HtmlDocument(String(html || ''));
  var root = doc._root;
  var $ = function(sel) {
    if (typeof sel === 'string') {
      return __rexWrap(root.querySelectorAll
        ? root.querySelectorAll(sel) : []);
    }
    if (sel && sel.tagName) return __rexWrap([sel]);
    if (Array.isArray(sel)) return __rexWrap(sel);
    return __rexWrap([]);
  };
  $.html = function() { return root.innerHTML || ''; };
  $.text = function() { return root.text || ''; };
  return $;
}
async function __call(method, args) {
  args = args || {};
  if (args.__cfg) __rexCfg = args.__cfg;
  if (method === 'meta') {
    return (typeof WidgetMetadata !== 'undefined') ? WidgetMetadata : null;
  }
  var fn = __rexFns[method];
  if (typeof fn !== 'function') {
    throw new Error('Rex 模块没有函数 ' + method);
  }
  return await fn(args.arg);
}
''';

  String get _bootstrap => _bootstrapHead + _htmlDocJs + _bootstrapTail;

  /// HtmlDocument 解析器（与 Venera 引擎同款纯 JS 实现，抽取复用）。
  static const _htmlDocJs = r'''
// ---------- HtmlDocument（纯 JS 解析 + 选择器子集）----------
var __vVoidTags = {area:1, base:1, br:1, col:1, embed:1, hr:1, img:1,
  input:1, link:1, meta:1, param:1, source:1, track:1, wbr:1};
function __vDecodeEntities(s) {
  return String(s)
    .replace(/&#x([0-9a-fA-F]+);/g, function(_, h) {
      return String.fromCharCode(parseInt(h, 16));
    })
    .replace(/&#(\d+);/g, function(_, d) {
      return String.fromCharCode(parseInt(d, 10));
    })
    .replace(/&nbsp;/g, ' ').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"').replace(/&#39;|&apos;/g, "'")
    .replace(/&amp;/g, '&');
}
function __VEl(tag, attrs, parent) {
  this.tagName = tag;
  this.attributes = attrs || {};
  this.parent = parent || null;
  this.childNodes = [];
}
Object.defineProperty(__VEl.prototype, 'children', {
  get: function() {
    return this.childNodes.filter(function(n) { return n instanceof __VEl; });
  }
});
Object.defineProperty(__VEl.prototype, 'parentNode', {
  get: function() { return this.parent; }
});
Object.defineProperty(__VEl.prototype, 'text', {
  get: function() {
    var out = '';
    this.childNodes.forEach(function(n) {
      out += n instanceof __VEl ? n.text : n.text;
    });
    return out.replace(/\s+/g, ' ').trim();
  }
});
Object.defineProperty(__VEl.prototype, 'innerHTML', {
  get: function() {
    return this.childNodes.map(__vSerialize).join('');
  }
});
Object.defineProperty(__VEl.prototype, 'outerHTML', {
  get: function() { return __vSerialize(this); }
});
__VEl.prototype.getAttribute = function(name) {
  var v = this.attributes[String(name).toLowerCase()];
  return v == null ? null : v;
};
__VEl.prototype.querySelectorAll = function(sel) {
  return __vQuery(this, sel);
};
__VEl.prototype.querySelector = function(sel) {
  var r = __vQuery(this, sel);
  return r.length ? r[0] : null;
};
function __vSerialize(node) {
  if (!(node instanceof __VEl)) return node.text;
  var attrs = '';
  for (var k in node.attributes) {
    attrs += ' ' + k + '="' +
      String(node.attributes[k]).replace(/"/g, '&quot;') + '"';
  }
  if (__vVoidTags[node.tagName]) return '<' + node.tagName + attrs + '>';
  return '<' + node.tagName + attrs + '>' +
    node.childNodes.map(__vSerialize).join('') + '</' + node.tagName + '>';
}
function __vParseHtml(html) {
  var root = new __VEl('#document', {}, null);
  var stack = [root];
  var s = String(html || '');
  var i = 0;
  function addText(t) {
    if (t) {
      stack[stack.length - 1].childNodes.push(
        {nodeType: 3, text: __vDecodeEntities(t)});
    }
  }
  while (i < s.length) {
    var lt = s.indexOf('<', i);
    if (lt < 0) { addText(s.slice(i)); break; }
    if (lt > i) addText(s.slice(i, lt));
    if (s.substr(lt, 4) === '<!--') {
      var endComment = s.indexOf('-->', lt + 4);
      i = endComment < 0 ? s.length : endComment + 3;
      continue;
    }
    var gt = s.indexOf('>', lt);
    if (gt < 0) { addText(s.slice(lt)); break; }
    var inside = s.slice(lt + 1, gt);
    i = gt + 1;
    if (!inside || inside.charAt(0) === '!' || inside.charAt(0) === '?') {
      continue;
    }
    if (inside.charAt(0) === '/') {
      var closeTag = inside.slice(1).trim().split(/\s/)[0].toLowerCase();
      for (var j = stack.length - 1; j > 0; j--) {
        if (stack[j].tagName === closeTag) { stack.length = j; break; }
      }
      continue;
    }
    var selfClose = /\/\s*$/.test(inside);
    if (selfClose) inside = inside.replace(/\/\s*$/, '');
    var nameMatch = /^([a-zA-Z][^\s/>]*)/.exec(inside);
    if (!nameMatch) continue;
    var tag = nameMatch[1].toLowerCase();
    var attrText = inside.slice(nameMatch[0].length);
    var attrs = {};
    var attrRe = /([^\s=\/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/g;
    var am;
    while ((am = attrRe.exec(attrText)) !== null) {
      var val = am[2] != null ? am[2] : (am[3] != null ? am[3] :
                (am[4] != null ? am[4] : ''));
      attrs[am[1].toLowerCase()] = __vDecodeEntities(val);
    }
    var el = new __VEl(tag, attrs, stack[stack.length - 1]);
    stack[stack.length - 1].childNodes.push(el);
    if (tag === 'script' || tag === 'style' ||
        tag === 'textarea' || tag === 'title') {
      var closeAt = s.toLowerCase().indexOf('</' + tag, i);
      var raw = closeAt < 0 ? s.slice(i) : s.slice(i, closeAt);
      if (raw) el.childNodes.push({nodeType: 3, text: raw});
      if (closeAt < 0) { i = s.length; }
      else {
        var closeGt = s.indexOf('>', closeAt);
        i = closeGt < 0 ? s.length : closeGt + 1;
      }
      continue;
    }
    if (!selfClose && !__vVoidTags[tag]) stack.push(el);
  }
  return root;
}
function __vParseCompound(s) {
  var c = {tag: null, id: null, classes: [], attrs: [], nth: null,
           firstChild: false, lastChild: false};
  var re = /(\*|[a-zA-Z][\w-]*)|#([\w-]+)|\.([\w-]+)|\[([^\]]+)\]|:([\w-]+)(?:\(([^)]*)\))?/g;
  var m;
  while ((m = re.exec(s)) !== null) {
    if (m[1]) c.tag = m[1] === '*' ? null : m[1].toLowerCase();
    else if (m[2]) c.id = m[2];
    else if (m[3]) c.classes.push(m[3]);
    else if (m[4]) {
      var am = /^([\w-]+)\s*(?:([~|^$*]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?$/
        .exec(m[4].trim());
      if (am) {
        c.attrs.push({name: am[1].toLowerCase(), op: am[2] || null,
          val: am[3] != null ? am[3] : (am[4] != null ? am[4] :
               (am[5] != null ? am[5].trim() : ''))});
      }
    } else if (m[5]) {
      if (m[5] === 'nth-child') c.nth = (m[6] || '').trim();
      else if (m[5] === 'first-child') c.firstChild = true;
      else if (m[5] === 'last-child') c.lastChild = true;
    }
  }
  return c;
}
function __vMatchCompound(el, c) {
  if (!(el instanceof __VEl) || el.tagName === '#document') return false;
  if (c.tag && el.tagName !== c.tag) return false;
  if (c.id && el.attributes.id !== c.id) return false;
  if (c.classes.length) {
    var have = String(el.attributes.class || '').split(/\s+/);
    for (var i = 0; i < c.classes.length; i++) {
      if (have.indexOf(c.classes[i]) < 0) return false;
    }
  }
  for (var j = 0; j < c.attrs.length; j++) {
    var a = c.attrs[j];
    var v = el.attributes[a.name];
    if (v == null) return false;
    if (!a.op) continue;
    if (a.op === '=' && v !== a.val) return false;
    if (a.op === '*=' && v.indexOf(a.val) < 0) return false;
    if (a.op === '^=' && v.indexOf(a.val) !== 0) return false;
    if (a.op === '$=' && v.slice(-a.val.length) !== a.val) return false;
    if (a.op === '~=' && v.split(/\s+/).indexOf(a.val) < 0) return false;
    if (a.op === '|=' && v !== a.val && v.indexOf(a.val + '-') !== 0) {
      return false;
    }
  }
  if (c.nth != null || c.firstChild || c.lastChild) {
    if (!el.parent) return false;
    var siblings = el.parent.children;
    var idx = siblings.indexOf(el) + 1;
    if (c.firstChild && idx !== 1) return false;
    if (c.lastChild && idx !== siblings.length) return false;
    if (c.nth != null) {
      var nth = c.nth.toLowerCase();
      if (nth === 'odd') { if (idx % 2 !== 1) return false; }
      else if (nth === 'even') { if (idx % 2 !== 0) return false; }
      else if (/^\d+$/.test(nth)) { if (idx !== parseInt(nth, 10)) return false; }
      else {
        var nm = /^([+-]?\d*)n([+-]\d+)?$/.exec(nth.replace(/\s+/g, ''));
        if (!nm) return false;
        var coef = nm[1] === '' || nm[1] === '+' ? 1 :
                   (nm[1] === '-' ? -1 : parseInt(nm[1], 10));
        var offset = nm[2] ? parseInt(nm[2], 10) : 0;
        var diff = idx - offset;
        if (coef === 0 ? diff !== 0
                       : (diff % coef !== 0 || diff / coef < 0)) return false;
      }
    }
  }
  return true;
}
function __vParseChain(group) {
  // 返回 [{compound, combinator}]，combinator 是与前一段的关系
  var parts = [];
  var i = 0, combinator = null;
  while (i < group.length) {
    while (i < group.length && /\s/.test(group.charAt(i))) {
      if (parts.length && combinator === null) combinator = ' ';
      i++;
    }
    if (i >= group.length) break;
    if (group.charAt(i) === '>') { combinator = '>'; i++; continue; }
    var start = i, depth = 0;
    while (i < group.length) {
      var ch = group.charAt(i);
      if (ch === '[') depth++;
      else if (ch === ']') depth--;
      else if (depth === 0 && (ch === '>' || /\s/.test(ch))) break;
      i++;
    }
    parts.push({compound: __vParseCompound(group.slice(start, i)),
                combinator: parts.length ? (combinator || ' ') : null});
    combinator = null;
  }
  return parts;
}
function __vMatchChain(el, parts, idx, scope) {
  if (!__vMatchCompound(el, parts[idx].compound)) return false;
  if (idx === 0) return true;
  if (parts[idx].combinator === '>') {
    return !!el.parent && __vMatchChain(el.parent, parts, idx - 1, scope);
  }
  var p = el.parent;
  while (p) {
    if (__vMatchChain(p, parts, idx - 1, scope)) return true;
    if (p === scope) break;
    p = p.parent;
  }
  return false;
}
function __vQuery(scope, selector) {
  var groups = [];
  var depth = 0, start = 0, sel = String(selector || '');
  for (var i = 0; i < sel.length; i++) {
    var ch = sel.charAt(i);
    if (ch === '[') depth++;
    else if (ch === ']') depth--;
    else if (ch === ',' && depth === 0) {
      groups.push(sel.slice(start, i)); start = i + 1;
    }
  }
  groups.push(sel.slice(start));
  var chains = groups.map(function(g) { return __vParseChain(g.trim()); })
                     .filter(function(c) { return c.length; });
  var out = [];
  (function walk(node) {
    node.children.forEach(function(child) {
      for (var g = 0; g < chains.length; g++) {
        if (__vMatchChain(child, chains[g], chains[g].length - 1, scope)) {
          out.push(child);
          break;
        }
      }
      walk(child);
    });
  })(scope);
  return out;
}
function HtmlDocument(html) {
  this._root = __vParseHtml(html);
}
HtmlDocument.prototype.querySelectorAll = function(sel) {
  return __vQuery(this._root, sel);
};
HtmlDocument.prototype.querySelector = function(sel) {
  var r = __vQuery(this._root, sel);
  return r.length ? r[0] : null;
};
HtmlDocument.prototype.dispose = function() {};

// ---------- 数据模型 / 基类 ----------
''';

  Future<dynamic> _invoke(String method, dynamic arg,
      {List<String> fnNames = const []}) async {
    final cfg = await _config();
    final code = await _code();
    final encMsg = encryptedMessage(code, name: api);
    if (encMsg != null) throw Exception(encMsg);
    // 模块函数是顶层 function 声明：同脚本尾部按名捕获进 __rexFns，
    // 名字来自 WidgetMetadata.modules/search 的 functionName
    // 与约定的 loadDetail/loadResource。
    final names = <String>{
      'loadDetail',
      'loadResource',
      'search',
      ...fnNames,
    }.where((n) => RegExp(r'^[A-Za-z_$][\w$]*$').hasMatch(n));
    final trailer = StringBuffer('\nvar __rexFns = {};\n');
    for (final n in names) {
      trailer.writeln(
          'try { __rexFns[${jsonEncode(n)}] = $n; } catch (e) {}');
    }
    // 超时分级：日常 meta 10 秒、详情/播放 25 秒、列表/
    // 搜索 20 秒；检测模式单站全程 15 秒封顶。
    final secs = freshProbe
        ? 15
        : method == 'meta'
            ? 10
            : (method == 'loadDetail' || method == 'loadResource')
                ? 25
                : 20;
    final result = await _bridge
        .call(
          bootstrap: _bootstrap,
          pluginCode: '$code$trailer',
          method: method,
          reuseRuntime: true,
          timeout: _probeCap(Duration(seconds: secs)),
          guard: PluginGuardContext(key: api, name: name),
          args: {
            'arg': arg,
            '__cfg': {
              'cookie': cfg.cookie,
              'workerUrl': cfg.workerUrl,
              'debug': cfg.debug,
              'key': api,
            },
          },
        )
        .timeout(_probeCap(Duration(seconds: secs)),
            onTimeout: () =>
                throw Exception('Rex 模块 $method 响应超时（$secs 秒）'));
    if (cfg.debug) {
      SourceDebugLog.add(api, '$method 返回 ${SourceDebugLog.clip('$result')}');
    }
    return result;
  }

  Future<Map<String, dynamic>> meta() async {
    if (_meta != null) return _meta!;
    final hit = _metaCache[_ck];
    if (hit != null) return _meta = hit;
    final r = await _invoke('meta', null);
    if (r is! Map) throw Exception('Rex 模块缺少 WidgetMetadata');
    return _meta = _metaCache[_ck] = r.cast<String, dynamic>();
  }

  List<Map<String, dynamic>> get _modules {
    final list = (_meta?['modules'] as List?) ?? [];
    return list
        .whereType<Map>()
        .map((e) => e.cast<String, dynamic>())
        .where((m) => '${m['type'] ?? ''}' != 'stream')
        .toList();
  }

  List<String> get _fnNames {
    final names = <String>[];
    for (final m in (_meta?['modules'] as List?) ?? []) {
      if (m is Map && m['functionName'] != null) {
        names.add('${m['functionName']}');
      }
    }
    final search = _meta?['search'];
    if (search is Map && search['functionName'] != null) {
      names.add('${search['functionName']}');
    }
    return names;
  }

  /// 模块 params → 调用参数：constant/enumeration 取 value
  /// （无 value 取首个 enumOptions），page 填页码，input 留空。
  Map<String, dynamic> _paramsFor(
      Map<String, dynamic> module, int page) {
    final out = <String, dynamic>{};
    for (final p in (module['params'] as List?) ?? []) {
      if (p is! Map) continue;
      final name = '${p['name'] ?? ''}';
      if (name.isEmpty) continue;
      switch ('${p['type'] ?? ''}') {
        case 'page':
          out[name] = page;
        case 'constant':
        case 'enumeration':
          var v = p['value'];
          if (v == null && p['enumOptions'] is List &&
              (p['enumOptions'] as List).isNotEmpty) {
            final first = (p['enumOptions'] as List).first;
            v = first is Map ? first['value'] : first;
          }
          if (v != null) out[name] = v;
        default:
          if (p['value'] != null) out[name] = p['value'];
      }
    }
    out['page'] = page;
    return out;
  }

  Vod _toVod(Map m) {
    final link = '${m['link'] ?? m['id'] ?? ''}';
    final pic = '${m['posterPath'] ?? m['coverUrl'] ?? m['backdropPath'] ?? ''}';
    final remarks = [
      if ('${m['genreTitle'] ?? ''}'.isNotEmpty) '${m['genreTitle']}',
      if ('${m['durationText'] ?? ''}'.isNotEmpty) '${m['durationText']}',
      if (m['rating'] is num && (m['rating'] as num) > 0)
        '★${m['rating']}',
    ].join(' · ');
    return Vod(
      id: link,
      name: '${m['title'] ?? ''}',
      pic: pic,
      remarks: remarks,
      year: '${m['releaseDate'] ?? ''}'.length >= 4
          ? '${m['releaseDate']}'.substring(0, 4)
          : null,
      content: '${m['description'] ?? ''}',
    );
  }

  List<Vod> _toVods(dynamic r) {
    final list = r is List ? r : (r is Map ? (r['items'] ?? r['data']) : null);
    if (list is! List) return [];
    return list
        .whereType<Map>()
        .map((e) => _toVod(e.cast<String, dynamic>()))
        .where((v) => v.id.isNotEmpty && v.name.isNotEmpty)
        .toList();
  }

  @override
  Future<void> init(String? ext) async {}

  /// 首页：modules 作分类（推荐/榜单/各分类），第一个模块的
  /// 列表作首页内容；无 modules 时退回 loadCategory 约定函数。
  @override
  Future<(List<Category>, List<Vod>)> home() {
    final hit = freshProbe ? null : _homeCache[_ck];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return Future.value((hit.cats, hit.vods));
    }
    return _homeInFlight.putIfAbsent(_ck, () async {
      try {
        final result = await _homeInner();
        if (result.$2.isNotEmpty) {
          _homeCache[_ck] =
              (cats: result.$1, vods: result.$2, at: DateTime.now());
        }
        return result;
      } finally {
        _homeInFlight.remove(_ck);
      }
    });
  }

  Future<(List<Category>, List<Vod>)> _homeInner() async {
    await meta();
    final modules = _modules;
    final cats = [
      for (final m in modules)
        Category(id: '${m['id'] ?? m['functionName']}', name: '${m['title'] ?? m['id']}')
    ];
    if (modules.isEmpty) {
      final r = await _invoke('loadCategory', {'page': 1},
          fnNames: _fnNames);
      return (cats, _toVods(r));
    }
    final first = modules.first;
    final r = await _invoke('${first['functionName']}',
        _paramsFor(first, 1),
        fnNames: _fnNames);
    return (cats, _toVods(r));
  }

  @override
  Future<List<Vod>> category(String typeId, int page) {
    final key = '$_ck|$typeId|$page';
    final hit = freshProbe ? null : _catCache[key];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 5)) {
      return Future.value(hit.vods);
    }
    return _catInFlight.putIfAbsent(key, () async {
      try {
        final vods = await _categoryInner(typeId, page);
        if (vods.isNotEmpty) _catCache[key] = (vods: vods, at: DateTime.now());
        return vods;
      } finally {
        _catInFlight.remove(key);
      }
    });
  }

  Future<List<Vod>> _categoryInner(String typeId, int page) async {
    await meta();
    final module = _modules.firstWhere(
      (m) => '${m['id'] ?? m['functionName']}' == typeId,
      orElse: () => _modules.isEmpty ? {} : _modules.first,
    );
    if (module.isEmpty) return [];
    final r = await _invoke('${module['functionName']}',
        _paramsFor(module, page),
        fnNames: _fnNames);
    return _toVods(r);
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    await meta();
    final search = _meta?['search'];
    final fn = search is Map ? '${search['functionName'] ?? 'search'}' : 'search';
    final r = await _invoke(fn, {'keyword': keyword, 'page': 1},
        fnNames: _fnNames);
    return _toVods(r);
  }

  /// 详情：loadDetail(link)；episodeItems → 选集（集 id=link），
  /// backdropPaths → 剧照，videoUrl 直达时作单集。
  @override
  Future<Vod?> detail(String id) async {
    final cached = freshProbe ? null : _detailCache['$_ck|$id'];
    if (cached != null) return cached;
    await meta();
    final r = await _invoke('loadDetail', id, fnNames: _fnNames);
    if (r is! Map) return null;
    final m = r.cast<String, dynamic>();
    final eps = <String>[];
    for (final e in (m['episodeItems'] as List?) ?? []) {
      if (e is! Map) continue;
      final link = '${e['link'] ?? e['id'] ?? ''}';
      if (link.isEmpty) continue;
      final title = '${e['title'] ?? '第${eps.length + 1}集'}'
          .replaceAll(RegExp(r'[$#]'), ' ');
      // link 里的 $/# 会破坏选集编码，编码后 play 时解回
      eps.add('$title\$${Uri.encodeComponent(link)}');
    }
    if (eps.isEmpty && '${m['videoUrl'] ?? ''}'.isNotEmpty) {
      eps.add('播放\$${Uri.encodeComponent(id)}');
    }
    final backdrops = [
      for (final b in (m['backdropPaths'] as List?) ?? [])
        if ('$b'.isNotEmpty) '$b'
    ];
    final peoples = [
      for (final p in (m['peoples'] as List?) ?? [])
        if (p is Map) '${p['title'] ?? ''}'
    ].where((s) => s.isNotEmpty).join(' ');
    final vod = Vod(
      id: id,
      name: '${m['title'] ?? ''}',
      pic: '${m['posterPath'] ?? m['coverUrl'] ?? m['backdropPath'] ?? ''}',
      remarks: '${m['genreTitle'] ?? m['durationText'] ?? ''}',
      year: '${m['releaseDate'] ?? ''}'.length >= 4
          ? '${m['releaseDate']}'.substring(0, 4)
          : null,
      actor: peoples.isEmpty ? null : peoples,
      content: '${m['description'] ?? ''}',
      playFrom: eps.isEmpty ? null : '播放',
      playUrl: eps.isEmpty ? null : eps.join('#'),
      backdrops: backdrops,
    );
    if (eps.isNotEmpty || backdrops.isNotEmpty) _detailCache['$_ck|$id'] = vod;
    return vod;
  }

  /// 播放：loadResource({link}) 返回线路数组，取第一条可用 url；
  /// 模块直接给 videoUrl 时 detail 已把 id 编进选集，这里同样走
  /// loadResource，拿不到再把 id 本身当直链试。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) {
    final key = '$_ck|$id';
    final hit = _playCache[key];
    if (hit != null &&
        DateTime.now().difference(hit.at) < const Duration(minutes: 10)) {
      return Future.value((url: hit.url, parse: false, headers: hit.headers));
    }
    return _playInFlight.putIfAbsent(key, () async {
      try {
        final r = await _playInner(id);
        _playCache[key] = (url: r.url, headers: r.headers, at: DateTime.now());
        return r;
      } finally {
        _playInFlight.remove(key);
      }
    });
  }

  Future<({String url, bool parse, Map<String, String> headers})> _playInner(
      String id) async {
    await meta();
    final link = Uri.decodeComponent(id);
    dynamic r;
    try {
      r = await _invoke('loadResource', {'link': link, 'id': link},
          fnNames: _fnNames);
    } catch (_) {
      r = null;
    }
    final list = r is List ? r : (r is Map ? [r] : []);
    for (final e in list.whereType<Map>()) {
      final url = '${e['url'] ?? ''}';
      if (!url.startsWith('http')) continue;
      final headers = <String, String>{};
      final h = e['customHeaders'] ?? e['headers'];
      if (h is Map) h.forEach((k, v) => headers['$k'] = '$v');
      final cfg = await _config();
      if (cfg.cookie.isNotEmpty &&
          !headers.keys.any((k) => k.toLowerCase() == 'cookie')) {
        headers['Cookie'] = cfg.cookie;
      }
      return (url: url, parse: false, headers: headers);
    }
    if (link.startsWith('http') &&
        RegExp(r'\.(m3u8|mp4|flv|mov)(\?|$)').hasMatch(link)) {
      return (url: link, parse: false, headers: const <String, String>{});
    }
    throw Exception('Rex 模块没有返回可播放地址（图集类模块请在详情页看剧照）');
  }
}
