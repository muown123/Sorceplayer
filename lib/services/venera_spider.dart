import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'tvbox.dart';
import 'local_files.dart';

/// Venera 漫画源引擎（class X extends ComicSource 的 .js 源）。
///
/// 宿主接口全部在 bootstrap JS 里实现，底层复用 JsBridge 重放桥：
/// - Network.get/post/sendRequest → __hostCall('idjHttp')
/// - Convert.md5/sha* → __hostCall('idjHash')（base64 进出，JS 层转
///   Uint8Array；同步调用靠重放桥抛 __need 后缓存重放，语义成立）
/// - Convert.encrypt/decryptAesEcb/Cbc → __hostCall('idjAes')：
///   idjAes 是 CBC+无填充，PKCS7 填充在 JS 层做；ECB 逐块用
///   IV=0 的单块 CBC 等价实现。
/// - HtmlDocument 是 bootstrap 内的纯 JS 解析器 + CSS 选择器子集
///   （tag/.class/#id/[attr]/[attr=val]/后代/子代 >/:nth-child/逗号）。
///
/// __call 分发与 IdjMedia 的形状对齐：home/category/search 返回
/// {categories,items}，detail 返回 {title,cover,desc,author,chapters}，
/// pages 返回 {images:[{url,headers}]}，media_pages 无需区分格式。
class VeneraSpider {
  /// 标识：'venera:<源链接或 file:// 路径>'。
  final String id;
  final String name;

  VeneraSpider({required this.id, required this.name});

  // storage（登录态/缓存）跨调用持久：bridge 按 id 静态共享。
  static final _bridges = <String, JsBridge>{};
  JsBridge get _bridge => _bridges.putIfAbsent(id, JsBridge.new);

  /// 代码缓存带 10 分钟 TTL：源更新后不会永久用旧代码。
  static final _codeCache = <String, (String, int)>{};
  static const _codeTtlMs = 10 * 60 * 1000;

  static void clearCodeCache() {
    _codeCache.clear();
    // 磁盘缓存一并清（覆盖导入后强制拉新代码）
    () async {
      try {
        final dir = await _diskDir();
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }();
  }

  static Future<Directory> _diskDir() async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}/venera_code_cache');
  }

  Future<File> _diskFile() async {
    final dir = await _diskDir();
    return File(
        '${dir.path}/${sha256.convert(utf8.encode(id))}.js');
  }

  /// expand 时把已拉到的代码种进缓存，避免重复下载。
  static void seedCode(String id, String code) =>
      _codeCache[id] = (code, DateTime.now().millisecondsSinceEpoch);

  Future<String> _code() async {
    final cached = _codeCache[id];
    if (cached != null &&
        DateTime.now().millisecondsSinceEpoch - cached.$2 < _codeTtlMs) {
      return cached.$1;
    }
    final origin = id.startsWith('venera:') ? id.substring(7) : id;
    // 磁盘缓存（1 天）：重启后点源秒开，不重拉代码
    if (!LocalFiles.isLocalRef(origin)) {
      try {
        final f = await _diskFile();
        if (await f.exists()) {
          final age = DateTime.now().difference(await f.lastModified());
          if (age < const Duration(days: 1)) {
            final disk = await f.readAsString();
            if (disk.contains('extends ComicSource')) {
              _codeCache[id] =
                  (disk, DateTime.now().millisecondsSinceEpoch);
              return disk;
            }
          }
        }
      } catch (_) {}
    }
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
        throw Exception('漫画源下载失败 HTTP ${resp.statusCode}');
      }
      code = utf8.decode(resp.bodyBytes, allowMalformed: true);
    }
    if (!code.contains('extends ComicSource')) {
      throw Exception('不是 Venera 漫画源（缺少 extends ComicSource）');
    }
    _codeCache[id] = (code, DateTime.now().millisecondsSinceEpoch);
    if (!LocalFiles.isLocalRef(origin)) {
      try {
        final f = await _diskFile();
        await f.parent.create(recursive: true);
        await f.writeAsString(code);
      } catch (_) {}
    }
    return code;
  }

  Future<dynamic> invokeRaw(String method, Map<String, dynamic> args) async {
    var code = await _code();
    // 个别源写 export default class，普通脚本里去掉 export。
    code = code.replaceAll(
        RegExp(r'export\s+default\s+(?=class\s)'), '');
    code = code.replaceAll(RegExp(r'export\s+(?=class\s)'), '');
    // 行首锚定：避免匹配文件头注释里的示例 "class X extends ComicSource"
    final m = RegExp(
            r'(?:^|\n)\s*class\s+([A-Za-z_$][\w$]*)\s+extends\s+ComicSource')
        .firstMatch(code);
    if (m == null) throw Exception('漫画源里找不到 ComicSource 子类');
    final pluginCode = '$code\nvar __veneraSource = new ${m.group(1)}();\n';
    // 进入偶发失败自动重试：403/5xx/超时/断连多为上游 WAF 或
    // 代理缓存中毒，重试 2 次退避；域名授权/真人验证类不重试。
    // 429（限流/会员章）与会员/付费类绝不重试：越重试越被限，
    // 还让用户多等两轮才看到提示。
    Object? lastErr;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) {
        await Future.delayed(Duration(milliseconds: 700 * attempt));
      }
      try {
        return await _bridge.call(
            bootstrap: _bootstrap,
            pluginCode: pluginCode,
            method: method,
            args: args,
            guard: PluginGuardContext(key: id, name: name));
      } catch (e) {
        lastErr = e;
        final msg = '$e';
        final blocked = msg.contains('429') ||
            msg.contains('会员') ||
            msg.contains('付费') ||
            msg.contains('需要登录') ||
            msg.contains('请先登录');
        final transient = !blocked &&
            (msg.contains('403') ||
            msg.contains('502') ||
            msg.contains('503') ||
            msg.contains('504') ||
                msg.contains('Timeout') ||
                msg.contains('SocketException') ||
                msg.contains('Connection closed'));
        if (!transient || attempt == 2) rethrow;
      }
    }
    throw lastErr ?? Exception('漫画源加载失败');
  }

  // 宿主 bootstrap。保持无插值的 raw 字符串，Node 测试可直接抽取复用
  // （test_venera/ 按标记抽取）。
  static const _bootstrap = r'''
//__VENERA_BOOTSTRAP_START__
// ---------- 基础工具 ----------
function __vRethrowNeed(e) { if (e && e.__need) throw e; }
function __vStr(v) { return v == null ? '' : String(v); }

// ---------- Convert ----------
function __vBytes(x) {
  if (x instanceof Uint8Array) return x;
  if (x instanceof ArrayBuffer) return new Uint8Array(x);
  if (Array.isArray(x)) return new Uint8Array(x);
  if (typeof x === 'string') return Convert.encodeUtf8(x);
  return new Uint8Array(0);
}
var __vB64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
function __vB64Encode(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i += 3) {
    var a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0,
        c = i + 2 < bytes.length ? bytes[i + 2] : 0;
    out += __vB64.charAt(a >> 2);
    out += __vB64.charAt(((a & 3) << 4) | (b >> 4));
    out += i + 1 < bytes.length ? __vB64.charAt(((b & 15) << 2) | (c >> 6)) : '=';
    out += i + 2 < bytes.length ? __vB64.charAt(c & 63) : '=';
  }
  return out;
}
function __vB64Decode(s) {
  s = String(s || '').replace(/[^A-Za-z0-9+/=]/g, '');
  var out = [];
  for (var i = 0; i < s.length; i += 4) {
    var a = __vB64.indexOf(s.charAt(i)), b = __vB64.indexOf(s.charAt(i + 1));
    var c = s.charAt(i + 2) === '=' ? -1 : __vB64.indexOf(s.charAt(i + 2));
    var d = s.charAt(i + 3) === '=' ? -1 : __vB64.indexOf(s.charAt(i + 3));
    if (a < 0 || b < 0) break;
    out.push((a << 2) | (b >> 4));
    if (c >= 0) out.push(((b & 15) << 4) | (c >> 2));
    if (d >= 0) out.push(((c & 3) << 6) | d);
  }
  return new Uint8Array(out);
}
function __vHash(alg, data) {
  var r = __hostCall('idjHash', {alg: alg, data: __vB64Encode(__vBytes(data))});
  return __vB64Decode(r);
}
function __vAes(op, mode, data, key, iv) {
  var bytes = __vBytes(data), k = __vBytes(key);
  var ivBytes = iv ? __vBytes(iv) : new Uint8Array(16);
  var input = bytes;
  if (op === 'encrypt') {
    // PKCS7 填充（idjAes 无填充，JS 层补齐到 16 对齐）
    var pad = 16 - (bytes.length % 16);
    input = new Uint8Array(bytes.length + pad);
    input.set(bytes);
    for (var i = bytes.length; i < input.length; i++) input[i] = pad;
  }
  var out;
  if (mode === 'ecb') {
    // ECB = 逐块 IV=0 的单块 CBC
    out = new Uint8Array(input.length);
    for (var off = 0; off < input.length; off += 16) {
      var block = input.subarray(off, off + 16);
      var r = __hostCall('idjAes', {op: op, mode: 'cbc',
        key: __vB64Encode(k), iv: __vB64Encode(new Uint8Array(16)),
        data: __vB64Encode(block)});
      out.set(__vB64Decode(r).subarray(0, 16), off);
    }
  } else {
    var r2 = __hostCall('idjAes', {op: op, mode: 'cbc',
      key: __vB64Encode(k), iv: __vB64Encode(ivBytes),
      data: __vB64Encode(input)});
    out = __vB64Decode(r2);
  }
  if (op === 'decrypt' && out.length > 0) {
    var p = out[out.length - 1];
    if (p >= 1 && p <= 16 && p <= out.length) {
      var ok = true;
      for (var j = out.length - p; j < out.length; j++) {
        if (out[j] !== p) { ok = false; break; }
      }
      if (ok) out = out.subarray(0, out.length - p);
    }
  }
  return out;
}
var Convert = {
  encodeUtf8: function(s) {
    s = String(s == null ? '' : s);
    var out = [];
    for (var i = 0; i < s.length; i++) {
      var c = s.charCodeAt(i);
      if (c < 0x80) out.push(c);
      else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
      else if (c >= 0xd800 && c <= 0xdbff && i + 1 < s.length) {
        var cp = 0x10000 + ((c - 0xd800) << 10) + (s.charCodeAt(++i) - 0xdc00);
        out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63),
                 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
      } else {
        out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
      }
    }
    return new Uint8Array(out);
  },
  decodeUtf8: function(bytes) {
    var b = __vBytes(bytes), out = '', i = 0;
    while (i < b.length) {
      var c = b[i];
      if (c < 0x80) { out += String.fromCharCode(c); i++; }
      else if ((c & 0xe0) === 0xc0 && i + 1 < b.length) {
        out += String.fromCharCode(((c & 31) << 6) | (b[i + 1] & 63)); i += 2;
      } else if ((c & 0xf0) === 0xe0 && i + 2 < b.length) {
        out += String.fromCharCode(
          ((c & 15) << 12) | ((b[i + 1] & 63) << 6) | (b[i + 2] & 63));
        i += 3;
      } else if ((c & 0xf8) === 0xf0 && i + 3 < b.length) {
        var cp = ((c & 7) << 18) | ((b[i + 1] & 63) << 12) |
                 ((b[i + 2] & 63) << 6) | (b[i + 3] & 63);
        cp -= 0x10000;
        out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 1023));
        i += 4;
      } else { out += '�'; i++; }
    }
    return out;
  },
  encodeBase64: function(bytes) { return __vB64Encode(__vBytes(bytes)); },
  decodeBase64: function(s) { return __vB64Decode(s); },
  encodeHex: function(bytes) {
    var b = __vBytes(bytes), out = '';
    for (var i = 0; i < b.length; i++) {
      out += ('0' + b[i].toString(16)).slice(-2);
    }
    return out;
  },
  decodeHex: function(s) {
    s = String(s || '').replace(/[^0-9a-fA-F]/g, '');
    var out = new Uint8Array(s.length >> 1);
    for (var i = 0; i < out.length; i++) {
      out[i] = parseInt(s.substr(i * 2, 2), 16);
    }
    return out;
  },
  md5: function(data) { return __vHash('md5', data); },
  sha1: function(data) { return __vHash('sha1', data); },
  sha256: function(data) { return __vHash('sha256', data); },
  sha512: function(data) { return __vHash('sha512', data); },
  encryptAesEcb: function(data, key) { return __vAes('encrypt', 'ecb', data, key, null); },
  decryptAesEcb: function(data, key) { return __vAes('decrypt', 'ecb', data, key, null); },
  encryptAesCbc: function(data, key, iv) { return __vAes('encrypt', 'cbc', data, key, iv); },
  decryptAesCbc: function(data, key, iv) { return __vAes('decrypt', 'cbc', data, key, iv); }
};

// ---------- Cookie / FormData / UI ----------
function Cookie(name, value, domain, path) {
  if (name && typeof name === 'object') {
    this.name = name.name || ''; this.value = name.value || '';
    this.domain = name.domain || ''; this.path = name.path || '/';
  } else {
    this.name = name || ''; this.value = value || '';
    this.domain = domain || ''; this.path = path || '/';
  }
}
function FormData() { this.fields = {}; }
FormData.prototype.append = function(k, v) { this.fields[k] = v; };
FormData.prototype.add = FormData.prototype.append;
var UI = {
  showMessage: function() {},
  showDialog: function() { return Promise.resolve(null); },
  showInputDialog: function() { return Promise.resolve(null); }
};
function loadDynamicContent() {
  throw new Error('该源需要 WebView 渲染（loadDynamicContent），暂不支持');
}
function randomInt(min, max) {
  return Math.floor(Math.random() * (max - min + 1)) + min;
}

// ---------- Network ----------
function __vCookieJar() {
  if (!Array.isArray(__storage.__veneraCookies)) {
    __storage.__veneraCookies = [];
  }
  return __storage.__veneraCookies;
}
function __vHostOf(url) {
  var m = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^/?#:]+)/.exec(String(url || ''));
  return m ? m[1].toLowerCase() : '';
}
async function __vHttp(method, url, headers, data) {
  headers = headers || {};
  var body = '';
  if (data != null) {
    if (data instanceof FormData) {
      var parts = [];
      for (var k in data.fields) {
        parts.push(encodeURIComponent(k) + '=' +
                   encodeURIComponent(__vStr(data.fields[k])));
      }
      body = parts.join('&');
      if (!headers['Content-Type'] && !headers['content-type']) {
        headers['Content-Type'] = 'application/x-www-form-urlencoded';
      }
    } else if (typeof data === 'object') {
      body = JSON.stringify(data);
      if (!headers['Content-Type'] && !headers['content-type']) {
        headers['Content-Type'] = 'application/json';
      }
    } else {
      body = String(data);
    }
  }
  var host = __vHostOf(url);
  var jar = __vCookieJar().filter(function(c) {
    return !c.domain || host === c.domain ||
           host.slice(-(c.domain.length + 1)) === '.' + c.domain;
  });
  if (jar.length && !headers['Cookie'] && !headers['cookie']) {
    headers['Cookie'] = jar.map(function(c) {
      return c.name + '=' + c.value;
    }).join('; ');
  }
  var res = await __hostCall('idjHttp',
    {url: String(url), method: method, headers: headers, body: body});
  var setCookie = res.headers &&
    (res.headers['set-cookie'] || res.headers['Set-Cookie']);
  if (setCookie) {
    var all = __vCookieJar();
    String(setCookie).split(/,(?=[^;,]+=)/).forEach(function(line) {
      var first = line.split(';')[0];
      var eq = first.indexOf('=');
      if (eq <= 0) return;
      var name = first.slice(0, eq).trim();
      var value = first.slice(eq + 1).trim();
      var dm = /domain=([^;]+)/i.exec(line);
      var domain = dm ? dm[1].trim().replace(/^\./, '').toLowerCase() : host;
      all = all.filter(function(c) {
        return !(c.name === name && c.domain === domain);
      });
      if (value) all.push({name: name, value: value, domain: domain, path: '/'});
    });
    __storage.__veneraCookies = all;
  }
  return {status: res.status, body: res.body, headers: res.headers || {}};
}
var Network = {
  get: function(url, headers) { return __vHttp('GET', url, headers, null); },
  post: function(url, headers, data) {
    return __vHttp('POST', url, headers, data);
  },
  sendRequest: function(method, url, headers, data) {
    return __vHttp(String(method || 'GET').toUpperCase(), url, headers, data);
  },
  setCookies: function(url, cookies) {
    var host = __vHostOf(url);
    var all = __vCookieJar();
    (cookies || []).forEach(function(c) {
      var cookie = c instanceof Cookie ? c : new Cookie(c);
      if (!cookie.domain) cookie.domain = host;
      all = all.filter(function(x) {
        return !(x.name === cookie.name && x.domain === cookie.domain);
      });
      all.push({name: cookie.name, value: cookie.value,
                domain: cookie.domain, path: cookie.path || '/'});
    });
    __storage.__veneraCookies = all;
  },
  deleteCookies: function(url) {
    var host = __vHostOf(url);
    __storage.__veneraCookies = __vCookieJar().filter(function(c) {
      return c.domain !== host &&
             host.slice(-(c.domain.length + 1)) !== '.' + c.domain;
    });
  },
  getCookies: function(url) {
    var host = __vHostOf(url);
    return __vCookieJar()
      .filter(function(c) { return !c.domain || c.domain === host; })
      .map(function(c) { return new Cookie(c); });
  }
};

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
function Comic(o) { Object.assign(this, o || {}); }
function ComicDetails(o) { Object.assign(this, o || {}); }
function ComicSource() {}
ComicSource.prototype.loadData = function(k) {
  var all = __storage.__veneraData || {};
  var mine = all[this.key || this.name || ''] || {};
  return Object.prototype.hasOwnProperty.call(mine, k) ? mine[k] : null;
};
ComicSource.prototype.saveData = function(k, v) {
  if (!__storage.__veneraData) __storage.__veneraData = {};
  var id = this.key || this.name || '';
  if (!__storage.__veneraData[id]) __storage.__veneraData[id] = {};
  __storage.__veneraData[id][k] = v;
};
ComicSource.prototype.deleteData = function(k) {
  var all = __storage.__veneraData || {};
  var mine = all[this.key || this.name || ''];
  if (mine) delete mine[k];
};
ComicSource.prototype.loadSetting = function(k) {
  var s = this.settings || {};
  var item = s[k];
  if (item && typeof item === 'object' && 'default' in item) {
    return item.default;
  }
  return item == null ? null : item;
};

// ---------- __call 分发（形状对齐 IdjMedia）----------
function __vCategories(src) {
  var cats = [];
  var parts = (src.category && src.category.parts) || [];
  parts.forEach(function(part) {
    var names = part.categories || [];
    var params = part.categoryParams || [];
    names.forEach(function(cat, idx) {
      var name, param;
      if (cat && typeof cat === 'object') {
        name = cat.label || cat.name || __vStr(cat.target);
        param = cat.target != null ? __vStr(cat.target)
                                   : __vStr(params[idx] || '');
      } else {
        name = __vStr(cat);
        param = __vStr(params[idx] || '');
      }
      cats.push({id: name + '\u0001' + param, name: name});
    });
  });
  return cats;
}
function __vItems(result) {
  var comics = [];
  if (result && Array.isArray(result.comics)) comics = result.comics;
  else if (result && Array.isArray(result.data)) {
    result.data.forEach(function(section) {
      if (section && Array.isArray(section.comics)) {
        comics = comics.concat(section.comics);
      }
    });
  } else if (Array.isArray(result)) {
    // multiPartPage 首页返回分区数组 [{title, comics}]，展开合并；
    // 普通数组则是 Comic 列表本身。
    result.forEach(function(section) {
      if (section && Array.isArray(section.comics)) {
        comics = comics.concat(section.comics);
      } else if (section && (section.id != null || section.title)) {
        comics.push(section);
      }
    });
  }
  return comics.map(function(c) {
    var tags = Array.isArray(c.tags) ? c.tags.join(' ') : '';
    return {
      id: __vStr(c.id),
      title: __vStr(c.title),
      cover: __vStr(c.cover),
      remarks: __vStr(c.description) || tags,
      author: __vStr(c.subTitle)
    };
  }).filter(function(i) { return i.id && i.title; });
}
// 章节日期：源给了才带（date/updateTime/updatedAt/publishTime），
// 没给留空串，宿主不编日期。值可能是字符串或时间戳数字。
function __vChapterDate(v) {
  if (!v || typeof v !== 'object') return '';
  var d = v.date != null ? v.date
        : v.updateTime != null ? v.updateTime
        : v.updatedAt != null ? v.updatedAt
        : v.publishTime != null ? v.publishTime
        : v.time != null ? v.time : '';
  return __vStr(d);
}
function __vChapterName(v) {
  if (v && typeof v === 'object') return __vStr(v.name || v.title);
  return __vStr(v);
}
function __vChapters(chapters) {
  var out = [];
  if (!chapters) return out;
  if (Array.isArray(chapters)) {
    chapters.forEach(function(c) {
      if (c && typeof c === 'object') {
        out.push({id: __vStr(c.id), name: __vChapterName(c),
                  date: __vChapterDate(c)});
      }
    });
    return out;
  }
  var groups = chapters instanceof Map
    ? Array.from(chapters.entries())
    : Object.entries(chapters);
  // 扁平形状 {章节id: 章节名}（无分组）直接展开
  if (groups.length && groups.every(function(e) {
        return typeof e[1] === 'string' || typeof e[1] === 'number' ||
               (e[1] && typeof e[1] === 'object' &&
                (e[1].name != null || e[1].title != null));
      })) {
    return groups.map(function(e) {
      return {id: __vStr(e[0]), name: __vChapterName(e[1]),
              date: __vChapterDate(e[1])};
    });
  }
  var multi = groups.length > 1;
  groups.forEach(function(entry) {
    var groupName = entry[0], eps = entry[1];
    var list = eps instanceof Map ? Array.from(eps.entries())
               : (eps && typeof eps === 'object' ? Object.entries(eps) : []);
    list.forEach(function(ep) {
      out.push({id: __vStr(ep[0]),
        name: (multi ? groupName + ' · ' : '') + __vChapterName(ep[1]),
        date: __vChapterDate(ep[1])});
    });
  });
  return out;
}
// 详情标签：Venera ComicDetails.tags 常见形状是
// Map/对象 {分组名: [标签...]}（如 作者/标签/状态），
// 个别源给字符串数组。统一拍平成 {group, name} 列表，
// 宿主按分组挑作者/画师/状态，其余作题材标签展示。
function __vDetailTags(d) {
  var out = [];
  var tags = d && d.tags;
  if (!tags) return out;
  function push(group, v) {
    if (Array.isArray(v)) { v.forEach(function(x) { push(group, x); }); return; }
    var s = __vStr(v && typeof v === 'object' ? (v.name || v.title) : v).trim();
    if (s) out.push({group: __vStr(group), name: s});
  }
  if (Array.isArray(tags)) {
    tags.forEach(function(t) { push('', t); });
  } else {
    var entries = tags instanceof Map
      ? Array.from(tags.entries()) : Object.entries(tags);
    entries.forEach(function(e) { push(e[0], e[1]); });
  }
  return out;
}
function __vTagValues(tags, groups) {
  var out = [];
  tags.forEach(function(t) {
    if (groups.indexOf(t.group) >= 0 && out.indexOf(t.name) < 0) {
      out.push(t.name);
    }
  });
  return out;
}
async function __call(method, args) {
  var src = __veneraSource;
  args = args || {};
  if (typeof src.init === 'function') {
    try { await src.init(); } catch (e) { __vRethrowNeed(e); }
  }
  if (method === 'meta') {
    return {name: __vStr(src.name), key: __vStr(src.key),
            version: __vStr(src.version)};
  }
  if (method === 'home') {
    var cats = __vCategories(src);
    var explore = Array.isArray(src.explore) ? src.explore : [];
    if (!explore.length || typeof explore[0].load !== 'function') {
      throw new Error('该源没有 explore 首页，试试分类或搜索');
    }
    var r = await explore[0].load(1);
    return {categories: cats, items: __vItems(r),
            hasMore: !!(r && r.maxPage > 1)};
  }
  if (method === 'category') {
    if (!src.categoryComics ||
        typeof src.categoryComics.load !== 'function') {
      throw new Error('该源不支持分类浏览');
    }
    var parts = __vStr(args.id).split('\u0001');
    var r2 = await src.categoryComics.load(
      parts[0] || '', parts.length > 1 ? parts[1] : null, [],
      args.page || 1);
    return {items: __vItems(r2), hasMore: !!(r2 && r2.maxPage > (args.page || 1))};
  }
  if (method === 'search') {
    if (!src.search || typeof src.search.load !== 'function') {
      throw new Error('该源不支持搜索');
    }
    var r3 = await src.search.load(__vStr(args.keyword), [], args.page || 1);
    return {items: __vItems(r3), hasMore: !!(r3 && r3.maxPage > (args.page || 1))};
  }
  if (method === 'detail') {
    if (!src.comic || typeof src.comic.loadInfo !== 'function') {
      throw new Error('该源不支持详情');
    }
    var d = await src.comic.loadInfo(__vStr(args.id));
    var detailTags = __vDetailTags(d);
    // 作者/画师：优先源的显式字段，其次 tags 分组（作者/画师/
    // Author/Artist 等），再退 subTitle（旧行为）。没有就留空，
    // 不拿标签/简介冒充作者。
    var authors = __vTagValues(detailTags,
      ['作者', '原作', 'Author', 'author', 'Authors']);
    var artists = __vTagValues(detailTags,
      ['画师', '绘者', '作画', 'Artist', 'artist', 'Artists', 'Illustrator']);
    var statusVals = __vTagValues(detailTags,
      ['状态', '连载状态', 'Status', 'status']);
    var updateRaw = d.updateTime != null ? d.updateTime
      : d.updatedAt != null ? d.updatedAt
      : d.lastUpdate != null ? d.lastUpdate
      : d.update != null ? d.update : '';
    return {
      title: __vStr(d.title),
      cover: __vStr(d.cover),
      desc: __vStr(d.description),
      author: __vStr(d.author) || authors.join(' / ') || __vStr(d.subTitle),
      artist: __vStr(d.artist) || artists.join(' / '),
      status: __vStr(d.status) || statusVals.join(' / '),
      updateTime: __vStr(updateRaw),
      tags: detailTags,
      chapters: __vChapters(d.chapters)
    };
  }
  if (method === 'pages') {
    if (!src.comic || typeof src.comic.loadEp !== 'function') {
      throw new Error('该源不支持章节图片');
    }
    var ep = await src.comic.loadEp(__vStr(args.id), __vStr(args.chapterId));
    var images = (ep && ep.images) || [];
    return {images: images.map(function(u) {
      var url = __vStr(u && u.url ? u.url : u);
      var headers = (u && u.headers) || {};
      var transform = false;
      if (typeof src.comic.onImageLoad === 'function') {
        try {
          var info = src.comic.onImageLoad(
            url, __vStr(args.id), __vStr(args.chapterId));
          if (info) {
            if (info.headers) headers = info.headers;
            if (info.url) url = __vStr(info.url);
            // onResponse 图片解密（如漫蛙 AES）：标记后由宿主本地代理
            // 拉字节再回调 transformImage 解密，阅读器才能显示。
            if (typeof info.onResponse === 'function') transform = true;
          }
        } catch (e) { __vRethrowNeed(e); }
      }
      return {url: url, headers: headers, transform: transform};
    })};
  }
  if (method === 'transformImage') {
    var info2 = src.comic.onImageLoad(
      __vStr(args.url), __vStr(args.id), __vStr(args.chapterId));
    if (!info2 || typeof info2.onResponse !== 'function') {
      return {data: args.data};
    }
    var out = info2.onResponse(__vB64Decode(args.data).buffer);
    return {data: __vB64Encode(__vBytes(out))};
  }
  throw new Error('未知方法 ' + method);
}
//__VENERA_BOOTSTRAP_END__
''';
}
