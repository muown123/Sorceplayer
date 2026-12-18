import 'dart:convert';
import 'dart:io';

import 'js_bridge.dart';
import 'plugin_guard.dart';

/// 听书插件引擎（ShunSources，ctts.zip：manifest.json + scripts[]）。
///
/// 协议（样本 v5.5 实测）：脚本按 manifest 顺序同作用域 eval，
/// registerSource({id,name,url,description,loginUrl?,search,
/// categoryMenus,categoryPage,bookDetail,audio}) 注册源（样本 37 个）；
/// 方法内 this.host 为宿主：getJson/getString/getStrings/getHtml/
/// parseHtml/fetch/status/finalUrl/cookies/getPref/setPref/readCache/
/// writeCache/cacheAge/sleep/log/progress/toast/uuid/userAgent/
/// webViewUA/htmlDecode/md5/base64Decode/aesEcbDecrypt/render/sniff。
/// 另有宿主注入的全局 helper：at/str/int/items/regexInt（JSON 路径取值）。
/// 全部同步，走 JsBridge 重放桥；HTML 解析复用 Venera 的纯 JS
/// HtmlDocument，元素 API 适配为 select/first/text()/attr()/absUrl()。
/// render/sniff（WebView 验证/嗅探）与登录（B站/喜马拉雅 cookie）
/// 当前不做，调用时抛明确提示。
class CttsSpider {
  /// 插件解压目录。
  final String dir;
  const CttsSpider({required this.dir});

  static final _bridges = <String, JsBridge>{};
  JsBridge get _bridge => _bridges.putIfAbsent(dir, JsBridge.new);

  static final _codeCache = <String, String>{};

  Future<String> _code() async {
    final cached = _codeCache[dir];
    if (cached != null) return cached;
    final manifestFile = await _find('manifest.json');
    final manifest =
        jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final scripts = (manifest['scripts'] as List).cast<dynamic>();
    final buf = StringBuffer();
    for (final s in scripts) {
      final f = await _find('$s');
      buf.writeln(await f.readAsString());
    }
    final code = buf.toString();
    _codeCache[dir] = code;
    return code;
  }

  Future<File> _find(String basename) async {
    await for (final e in Directory(dir).list(recursive: true)) {
      if (e is File && e.path.split('/').last == basename) return e;
    }
    throw Exception('听书插件缺少文件 $basename');
  }

  Future<dynamic> invokeRaw(String method, Map<String, dynamic> args) async {
    final code = await _code();
    return _bridge.call(
        bootstrap: _bootstrap,
        pluginCode: code,
        method: method,
        args: args,
        guard: PluginGuardContext(key: dir, name: '听书插件'));
  }

  static const _bootstrap = r'''

// ---------- ShunSources 宿主适配 ----------
var __sources = [];
function registerSource(s) { s.host = __host; __sources.push(s); }
// 宿主注入的 JSON 路径 helper（样本脚本直接用，未在包内定义）
function at(o, path) {
  var cur = o;
  var parts = String(path).split('.');
  for (var i = 0; i < parts.length; i++) {
    if (cur == null) return null;
    cur = cur[parts[i]];
  }
  return cur == null ? null : cur;
}
function str(o, path) { var v = at(o, path); return v == null ? '' : String(v); }
function int(o, path, d) {
  var v = parseInt(at(o, path), 10);
  return isNaN(v) ? (d || 0) : v;
}
function items(o, path) { var v = at(o, path); return Array.isArray(v) ? v : []; }
function regexInt(s, re) {
  var m = re.exec(s || '');
  return m ? (parseInt(m[1], 10) || 0) : 0;
}
var __prefs = __storage.prefs || (__storage.prefs = {});
var __cache = __storage.cache || (__storage.cache = {});
var __jar = __storage.jar || (__storage.jar = {});
function __uuid() {
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function(c) {
    var r = Math.random() * 16 | 0;
    return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16);
  });
}
var __UA_MOBILE = 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Mobile Safari/537.36';
var __UA_DESKTOP = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36';
function __http(url, options) {
  options = options || {};
  var headers = {};
  var src = options.headers || {};
  for (var k in src) headers[k] = src[k];
  if (!headers['User-Agent'] && !headers['user-agent']) {
    headers['User-Agent'] = options.desktop ? __UA_DESKTOP : __UA_MOBILE;
  }
  if (options.contentType && !headers['Content-Type']) {
    headers['Content-Type'] = options.contentType;
  }
  var hostName = '';
  try { hostName = String(url).split('/')[2] || ''; } catch (e) {}
  if (__jar[hostName] && !headers.Cookie && !headers.cookie) {
    headers.Cookie = __jar[hostName];
  }
  var r = __hostCall('cttsHttp', {
    url: String(url),
    method: options.method || (options.body ? 'POST' : 'GET'),
    headers: headers,
    body: options.body == null ? null : String(options.body),
    encoding: options.encoding || null
  });
  if (r.setCookie && hostName) __jar[hostName] = r.setCookie;
  return r;
}
function __httpOk(url, options) {
  var r = __http(url, options);
  if (r.status >= 400) {
    var e = new Error('HTTP ' + r.status + '：' + url);
    e.status = r.status;
    throw e;
  }
  return r;
}
// HTML 元素包装：样本用 doc.select()/el.text()/el.attr()/el.absUrl()/el.first()
function __wrapEl(el, baseUrl) {
  if (!el) return __noneEl;
  return {
    _el: el,
    exists: function() { return true; },
    text: function() { return el.text; },
    ownText: function() {
      var out = '';
      el.childNodes.forEach(function(n) { if (!(n instanceof __VEl)) out += n.text; });
      return out.replace(/\s+/g, ' ').trim();
    },
    html: function() { return el.innerHTML; },
    attr: function(name) {
      var v = el.getAttribute(name);
      return v == null ? '' : v;
    },
    absUrl: function(name) {
      var v = el.getAttribute(name) || '';
      return __absUrl(v, baseUrl);
    },
    select: function(sel) {
      return el.querySelectorAll(sel).map(function(e) { return __wrapEl(e, baseUrl); });
    },
    first: function(sel) {
      var e = el.querySelector(sel);
      return e ? __wrapEl(e, baseUrl) : __noneEl;
    }
  };
}
var __noneEl = {
  exists: function() { return false; },
  text: function() { return ''; },
  ownText: function() { return ''; },
  html: function() { return ''; },
  attr: function() { return ''; },
  absUrl: function() { return ''; },
  select: function() { return []; },
  first: function() { return __noneEl; }
};
function __absUrl(v, base) {
  v = String(v || '').trim();
  if (!v) return '';
  if (/^https?:\/\//i.test(v)) return v;
  if (v.indexOf('//') === 0) return 'https:' + v;
  if (!base) return v;
  var m = /^(https?:\/\/[^\/]+)(\/[^?#]*)?/.exec(base);
  if (!m) return v;
  if (v.charAt(0) === '/') return m[1] + v;
  var path = (m[2] || '/').replace(/[^\/]*$/, '');
  return m[1] + path + v;
}
function __wrapDoc(html, baseUrl) {
  var doc = new HtmlDocument(html);
  return {
    select: function(sel) {
      return doc.querySelectorAll(sel).map(function(e) { return __wrapEl(e, baseUrl); });
    },
    first: function(sel) {
      var e = doc.querySelector(sel);
      return e ? __wrapEl(e, baseUrl) : __noneEl;
    },
    text: function() {
      var b = doc.querySelector('body');
      return b ? b.text : '';
    }
  };
}
var __host = {
  getJson: function(url, options) {
    var r = __httpOk(url, options);
    return JSON.parse(r.text);
  },
  getString: function(url, options) { return __httpOk(url, options).text; },
  getStrings: function(urls, options) {
    return (urls || []).map(function(u) {
      try { return __httpOk(u, options).text; } catch (e) { return ''; }
    });
  },
  getHtml: function(url, options) {
    var r = __httpOk(url, options);
    return __wrapDoc(r.text, r.url || url);
  },
  parseHtml: function(html, baseUrl) { return __wrapDoc(html, baseUrl || ''); },
  fetch: function(url, options) {
    var r = __http(url, options);
    return { status: r.status, body: r.text, url: r.url, headers: r.headers || {} };
  },
  status: function(url, options) {
    try { return __http(url, options).status; } catch (e) { return 0; }
  },
  finalUrl: function(url, options) {
    var r = __http(url, options);
    return r.url || url;
  },
  cookies: function(url) {
    var hostName = String(url || '').split('/')[2] || '';
    return __jar[hostName] || '';
  },
  getPref: function(key, def) {
    return Object.prototype.hasOwnProperty.call(__prefs, key) ? __prefs[key] : def;
  },
  setPref: function(key, value) {
    if (value == null) delete __prefs[key]; else __prefs[key] = value;
  },
  readCache: function(key) {
    var c = __cache[key];
    return c ? c.v : null;
  },
  writeCache: function(key, value) {
    __cache[key] = { v: String(value), t: Date.now() };
  },
  cacheAge: function(key) {
    var c = __cache[key];
    return c ? Math.floor((Date.now() - c.t) / 1000) : -1;
  },
  sleep: function() {},
  log: function() {},
  progress: function() {},
  toast: function() {},
  uuid: __uuid,
  userAgent: function() { return __UA_MOBILE; },
  webViewUA: function() { return __UA_MOBILE; },
  htmlDecode: function(s) { return __vDecodeEntities(String(s || '')); },
  md5: function(s) {
    var r = __hostCall('idjHash', { alg: 'md5', data: __b64utf8(String(s)) });
    return __hexFromB64(r);
  },
  base64Decode: function(s) { return atob(String(s)); },
  aesEcbDecrypt: function(data, key) {
    // data 为 base64 密文，key 为字符串密钥；逐块 IV=0 CBC 等价 ECB
    var bytes = __b64ToBytes(String(data));
    var keyB64 = __b64utf8(String(key));
    var out = [];
    for (var i = 0; i < bytes.length; i += 16) {
      var block = bytes.slice(i, i + 16);
      var dec = __hostCall('idjAes', {
        op: 'decrypt', mode: 'cbc', key: keyB64, iv: __b64Zero16(),
        data: __bytesToB64(block)
      });
      out = out.concat(__b64ToBytes(dec));
    }
    // 去 PKCS7
    if (out.length) {
      var pad = out[out.length - 1];
      if (pad > 0 && pad <= 16) out = out.slice(0, out.length - pad);
    }
    return __utf8FromBytes(out);
  },
  render: function() {
    throw new Error('该源需要网页验证（WebView 渲染），当前版本暂不支持');
  },
  sniff: function() {
    throw new Error('该源需要网页嗅探播放地址，当前版本暂不支持');
  },
  playsAnyDownload: false
};
function __b64utf8(s) {
  var bytes = unescape(encodeURIComponent(s));
  return btoa(bytes);
}
function __b64ToBytes(b64) {
  var bin = atob(b64);
  var out = [];
  for (var i = 0; i < bin.length; i++) out.push(bin.charCodeAt(i) & 0xff);
  return out;
}
function __bytesToB64(bytes) {
  var bin = '';
  bytes.forEach(function(b) { bin += String.fromCharCode(b & 0xff); });
  return btoa(bin);
}
function __b64Zero16() { return __bytesToB64([0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]); }
function __hexFromB64(b64) {
  return __b64ToBytes(b64).map(function(b) {
    return ('0' + b.toString(16)).slice(-2);
  }).join('');
}
function __utf8FromBytes(bytes) {
  var bin = '';
  bytes.forEach(function(b) { bin += String.fromCharCode(b & 0xff); });
  try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
}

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

function __book(b) {
  return {
    id: String(b.bookUrl || ''),
    title: String(b.title || ''),
    cover: String(b.coverUrl || ''),
    author: String(b.author || b.artist || ''),
    desc: String(b.intro || ''),
    remarks: String(b.status || '')
  };
}
function __call(method, args) {
  if (method === 'list') {
    return __sources.map(function(s) {
      return {
        id: String(s.id || s.name), name: String(s.name || ''),
        url: String(s.url || ''), description: String(s.description || ''),
        login: !!s.loginUrl
      };
    });
  }
  var s = null;
  for (var i = 0; i < __sources.length; i++) {
    if (String(__sources[i].id || __sources[i].name) === String(args.sourceId)) {
      s = __sources[i]; break;
    }
  }
  if (!s) throw new Error('听书源不存在：' + args.sourceId);
  if (method === 'menus') {
    var menus = s.categoryMenus ? s.categoryMenus() : [];
    var cats = [];
    (menus || []).forEach(function(m) {
      (m.tabs || []).forEach(function(t) {
        cats.push({ id: String(t.url), name: (m.title ? m.title + ' · ' : '') + t.title });
      });
    });
    return { categories: cats };
  }
  if (method === 'home' || method === 'category') {
    var menus2 = s.categoryMenus ? s.categoryMenus() : [];
    var firstTab = null;
    if (menus2 && menus2.length && menus2[0].tabs && menus2[0].tabs.length) {
      firstTab = menus2[0].tabs[0];
    }
    var url = method === 'category' && args.categoryId
      ? String(args.categoryId) : (firstTab ? String(firstTab.url) : '');
    if (!url || !s.categoryPage) return { items: [] };
    var page = s.categoryPage(url);
    var out = { items: (page.books || []).map(__book) };
    if (method === 'home') {
      var cats = [];
      (menus2 || []).forEach(function(m) {
        (m.tabs || []).forEach(function(t) {
          cats.push({ id: String(t.url), name: (m.title ? m.title + ' · ' : '') + t.title });
        });
      });
      out.categories = cats;
    }
    return out;
  }
  if (method === 'search') {
    var r = s.search(String(args.keyword || ''), args.page || 1);
    return { items: ((r && r.books) || []).map(__book) };
  }
  if (method === 'detail') {
    var d = s.bookDetail(String(args.id), true, true) || {};
    return {
      title: String(d.title || ''), cover: String(d.coverUrl || ''),
      desc: String(d.intro || ''), author: String(d.author || d.artist || ''),
      chapters: (d.episodes || []).map(function(e) {
        return { id: String(e.url), name: String(e.title || '') };
      })
    };
  }
  if (method === 'audio') {
    var a = s.audio(String(args.id));
    if (typeof a === 'string') {
      if (!a || a === 'None') throw new Error('没有获取到播放地址（可能是付费内容）');
      return { url: a, headers: {} };
    }
    if (a && a.url) return { url: String(a.url), headers: a.headers || {} };
    if (Array.isArray(a) && a.length) {
      var first = a[0];
      return typeof first === 'string'
        ? { url: first, headers: {} }
        : { url: String(first.url || ''), headers: first.headers || {} };
    }
    throw new Error('没有获取到播放地址');
  }
  throw new Error('未知方法 ' + method);
}

''';
}
