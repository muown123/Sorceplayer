import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'js_bridge.dart';
import 'spider.dart';

/// drpy JS 源（TVBox type=3，api=drpy2.min.js / drpy.min.js + ext 规则）。
///
/// 引擎是 ES module（import cheerio/crypto-js/模板/gbk），这里 Dart 预拉
/// 引擎+模板+gbk+规则，剥 import/export 后拼成一段 pluginCode，配合
/// bootstrap 里的宿主 stub（req/local/pdfh/pdfa/pd/cheerio/CryptoJS，
/// 纯 JS DOM 选择器实现）跑在重放桥上。重放桥每次新建 runtime，
/// 故 __call 内每次先 init(规则代码) 再调目标方法；规则代码由 Dart
/// 预拉缓存，避免 init 里 request 拉规则多一轮重放。
///
/// 非 drpy 源（csp_ jar 等）构造时直接抛明确异常，由路由层提示。
class DrpySpider implements Spider {
  @override
  final String name;

  /// 已解析的引擎绝对 URL，如 https://.../dr/lib/drpy2.min.js
  final String engineUrl;

  /// 规则：绝对 URL（http 开头）或规则代码字符串本身。
  final String ext;

  final JsBridge _bridge = JsBridge();
  String? _pluginCode;
  String? _ruleCode;
  Future<void>? _loading;

  DrpySpider({required this.name, required this.engineUrl, required this.ext}) {
    if (!engineUrl.toLowerCase().contains('drpy')) {
      throw ArgumentError(
          '「$name」不是 drpy 源（api=$engineUrl）：csp_ jar 源在 iOS 上无法运行');
    }
    if (ext.trim().isEmpty) {
      throw ArgumentError('「$name」drpy 规则 ext 为空');
    }
  }

  String get _bootstrap => '$_drpyBootstrapJs\nvar key = ${jsonEncode(name)};\n';

  Future<void> _ensureLoaded() {
    if (_pluginCode != null) return Future.value();
    return _loading ??= _load().whenComplete(() => _loading = null);
  }

  Future<String> _fetchText(String url, {bool optional = false}) async {
    try {
      final resp = await http.get(Uri.parse(url), headers: {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 11) AppleWebKit/537.36 Chrome/77 Mobile Safari/537.36',
      }).timeout(const Duration(seconds: 25));
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      return utf8.decode(resp.bodyBytes, allowMalformed: true);
    } catch (e) {
      if (optional) return '';
      throw Exception('drpy 源「$name」拉取失败 $url：$e');
    }
  }

  Future<void> _load() async {
    final engineUri = Uri.parse(engineUrl);
    // 模板.js/gbk.js 与引擎同目录；中文文件名需 URL 编码
    final templateUrl =
        engineUri.resolve(Uri.encodeComponent('模板.js')).toString();
    final gbkUrl = engineUri.resolve('gbk.js').toString();
    final engine = await _fetchText(engineUrl);
    // 模板/gbk 拉不到时用 stub 兜底：只有用到模板/GBK 编码的规则才受影响
    final template = await _fetchText(templateUrl, optional: true);
    final gbk = await _fetchText(gbkUrl, optional: true);
    _ruleCode =
        ext.trimLeft().startsWith('http') ? await _fetchText(ext.trim()) : ext;
    _pluginCode = _assemble(engine: engine, template: template, gbk: gbk);
  }

  static String _stripImports(String code) => code.replaceAll(
      RegExp(r"""import\s*(?:[^"';]*from\s*)?["'][^"']*["'];"""), '');

  String _assemble(
      {required String engine, required String template, required String gbk}) {
    final gbkCode = gbk.isEmpty
        ? 'function gbkTool(){ throw new Error("gbk.js 拉取失败，GBK 编码规则不可用"); }'
        : gbk.replaceAll('export function gbkTool', 'function gbkTool');
    final templateCode = template.isEmpty
        ? 'var muban = {}; function getMubans(){ return {}; }'
        : template.replaceAll(RegExp(r'export\s+default\s*\{[^}]*\};?'), '');
    final engineCode = _stripImports(engine)
        .replaceFirst(RegExp(r'export\s+default\s*'), 'var __drpy = ');
    if (!engineCode.contains('var __drpy')) {
      throw Exception('drpy 源「$name」引擎格式无法识别（无 export default）');
    }
    return [
      gbkCode,
      templateCode,
      'var 模板 = { muban: muban, getMubans: getMubans };',
      engineCode,
    ].join('\n;\n');
  }

  Future<Map<String, dynamic>> _invoke(
      String method, Map<String, dynamic> args) async {
    await _ensureLoaded();
    final dynamic r;
    try {
      r = await _bridge.call(
        bootstrap: _bootstrap,
        pluginCode: _pluginCode!,
        method: method,
        args: {'ext': _ruleCode, ...args},
      );
    } catch (e) {
      throw Exception('drpy 源「$name」$method 失败：$e');
    }
    if (r is Map) return Map<String, dynamic>.from(r);
    if (r is String && r.trim().isNotEmpty) {
      final decoded = jsonDecode(r);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    }
    return {};
  }

  List<Vod> _vods(dynamic list) => ((list as List?) ?? [])
      .whereType<Map>()
      .map((e) => Vod.fromJson(Map<String, dynamic>.from(e)))
      .where((v) => v.name.isNotEmpty || v.id.isNotEmpty)
      .toList();

  @override
  Future<void> init(String? ext) => _ensureLoaded();

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final r = await _invoke('homeAll', {});
    final home = (r['home'] as Map?) ?? {};
    final homeVod = (r['homeVod'] as Map?) ?? {};
    final cats = ((home['class'] as List?) ?? [])
        .whereType<Map>()
        .map((e) => Category(
            id: '${e['type_id'] ?? ''}', name: '${e['type_name'] ?? ''}'))
        .where((c) => c.name.isNotEmpty)
        .toList();
    final seen = <String>{};
    final vods = <Vod>[];
    for (final v in [..._vods(home['list']), ..._vods(homeVod['list'])]) {
      if (seen.add('${v.id}|${v.name}')) vods.add(v);
    }
    return (cats, vods);
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final r = await _invoke('category', {'tid': typeId, 'pg': page});
    return _vods(r['list']);
  }

  @override
  Future<Vod?> detail(String id) async {
    final r = await _invoke('detail', {'id': id});
    final list = _vods(r['list']);
    return list.isEmpty ? null : list.first;
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final r = await _invoke('search', {'wd': keyword});
    return _vods(r['list']);
  }

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final r = await _invoke('play', {'flag': flag, 'id': id});
    var rawUrl = r['url'];
    if (rawUrl is List) rawUrl = rawUrl.isEmpty ? '' : '${rawUrl.first}';
    final String url = '${rawUrl ?? ''}'.trim();
    if (url.isEmpty) throw Exception('drpy 源「$name」未获取到播放地址');
    final headers = <String, String>{};
    var header = r['header'] ?? r['headers'];
    if (header is String && header.trim().startsWith('{')) {
      try {
        header = jsonDecode(header);
      } catch (_) {}
    }
    if (header is Map) {
      header.forEach((k, v) => headers['$k'] = '$v');
    }
    // 引擎 lazy 免嗅返回直链时 parse 仍常为 1；直链后缀直接判直连
    final direct =
        RegExp(r'\.(m3u8|mp4|m4a|mp3|flv)(\?|#|$)', caseSensitive: false)
            .hasMatch(url);
    final parse = !direct && (r['parse'] == 1 || r['parse'] == true);
    return (url: url, parse: parse, headers: headers);
  }
}

// __DRPY_BOOTSTRAP_START__
const String _drpyBootstrapJs = r'''
// ===== drpy bootstrap（Sorce）=====
// 宿主约定：__hostCall(kind,args) 同步接口（重放桥），__storage 快照对象。
// 本文件同时被 Dart（drpy_spider.dart 内嵌字符串）与 Node mock 测试共用，
// 测试从 Dart 文件中按标记提取，保证测的就是真机跑的那份逻辑。
// 注意：不要定义 jsp/jq/rule/HOST/print/log/fetch/request/urlencode 等
// 引擎自己声明的名字（const 重声明会直接报错）。

if (typeof console === 'undefined') {
  var console = { log: function () {}, warn: function () {}, error: function () {} };
}
if (typeof btoa === 'undefined') {
  var __B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var btoa = function (s) {
    var out = '', i = 0;
    while (i < s.length) {
      var a = s.charCodeAt(i++) & 255;
      var b = i < s.length ? s.charCodeAt(i++) & 255 : NaN;
      var c = i < s.length ? s.charCodeAt(i++) & 255 : NaN;
      out += __B64[a >> 2] + __B64[((a & 3) << 4) | (isNaN(b) ? 0 : b >> 4)] +
        (isNaN(b) ? '=' : __B64[((b & 15) << 2) | (isNaN(c) ? 0 : c >> 6)]) +
        (isNaN(c) ? '=' : __B64[c & 63]);
    }
    return out;
  };
  var atob = function (s) {
    s = String(s).replace(/[^A-Za-z0-9+\/]/g, '');
    var out = '', bits = 0, val = 0;
    for (var i = 0; i < s.length; i++) {
      val = (val << 6) | __B64.indexOf(s[i]); bits += 6;
      if (bits >= 8) { bits -= 8; out += String.fromCharCode((val >> bits) & 255); }
    }
    return out;
  };
}
if (!String.prototype.replaceAll) {
  String.prototype.replaceAll = function (a, b) { return this.split(a).join(b); };
}

// ---- local 存储（CatVod local.get/set/delete，落 __storage 快照）----
var local = {
  get: function (rkey, k) {
    var v = __storage['drpy:' + rkey + ':' + k];
    return v === undefined ? null : v;
  },
  set: function (rkey, k, v) { __storage['drpy:' + rkey + ':' + k] = String(v); },
  delete: function (rkey, k) { delete __storage['drpy:' + rkey + ':' + k]; }
};

// ---- req：引擎 request() 的底层，返回 {content, headers, code} ----
var req = function (url, obj) {
  obj = obj || {};
  var headers = {};
  var src = obj.headers || {};
  for (var k in src) if (Object.prototype.hasOwnProperty.call(src, k)) headers[k] = src[k];
  // 规则 lazy 里常见 request(url,{Referer:.., "User-Agent":..}) 顶层写法
  for (var k2 in obj) {
    if (/^(referer|user-agent|cookie|content-type|origin)$/i.test(k2) &&
        !Object.prototype.hasOwnProperty.call(headers, k2)) headers[k2] = obj[k2];
  }
  var body = '';
  if (obj.body !== undefined && obj.body !== null) body = obj.body;
  else if (obj.data !== undefined && obj.data !== null) body = obj.data;
  if (body && typeof body === 'object') {
    var ct = '';
    for (var k3 in headers) if (k3.toLowerCase() === 'content-type') ct = headers[k3];
    if (/json/i.test(ct)) body = JSON.stringify(body);
    else {
      var parts = [];
      for (var k4 in body) if (Object.prototype.hasOwnProperty.call(body, k4))
        parts.push(encodeURIComponent(k4) + '=' + encodeURIComponent(body[k4]));
      body = parts.join('&');
    }
  }
  var res = __hostCall('req', {
    url: String(url),
    method: obj.method || (body ? 'POST' : 'GET'),
    headers: headers,
    body: body ? String(body) : '',
    timeoutMs: obj.timeout || 15000,
    encoding: obj.encoding || '',
    buffer: obj.buffer || 0,
    redirect: obj.redirect === undefined ? 1 : obj.redirect
  });
  if (!res || typeof res !== 'object') return { content: '', headers: {}, code: 0 };
  if (!res.headers) res.headers = {};
  if (res.content === undefined || res.content === null) res.content = '';
  return res;
};

// ===== 极简 DOM + 选择器（pdfh/pdfa/pd 与 cheerio.load 共用）=====
// 纯 JS 实现的原因：重放桥每轮只兑现一个宿主调用，pdf* 若走宿主，
// 列表页几十个条目 x 每条 4 个字段 = 上百轮重放；纯 JS 零宿主调用，
// 且 Node 测试与真机跑同一份代码。JS 解析抛错时才回退宿主 pdf*。
var __VOID = { area:1, base:1, br:1, col:1, embed:1, hr:1, img:1, input:1,
  link:1, meta:1, param:1, source:1, track:1, wbr:1 };
var __RAW = { script:1, style:1, textarea:1, title:1 };
var __AUTOCLOSE = { li:1, p:1, tr:1, td:1, th:1, option:1, dt:1, dd:1 };

function __decodeEntities(s) {
  if (!s || s.indexOf('&') < 0) return s || '';
  return s.replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z]+);/g, function (m, e) {
    if (e[0] === '#') {
      var code = (e[1] === 'x' || e[1] === 'X')
        ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
      return isNaN(code) ? m : String.fromCharCode(code);
    }
    var map = { amp:'&', lt:'<', gt:'>', quot:'"', apos:"'", nbsp:' ',
      copy:'©', reg:'®', hellip:'…', mdash:'—', ndash:'–', laquo:'«', raquo:'»' };
    return map[e] !== undefined ? map[e] : m;
  });
}
function __escText(s) {
  return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}
function __escAttr(s) { return __escText(s).replace(/"/g, '&quot;'); }

function __parseHtml(html) {
  var root = { tag: '#root', attrs: {}, children: [], parent: null };
  var stack = [root];
  var i = 0, n = html.length;
  function top() { return stack[stack.length - 1]; }
  function addText(t, raw) {
    if (t) top().children.push({ tag: '#text', text: raw ? t : __decodeEntities(t), parent: top() });
  }
  while (i < n) {
    var lt = html.indexOf('<', i);
    if (lt < 0) { addText(html.slice(i)); break; }
    if (lt > i) addText(html.slice(i, lt));
    if (html.startsWith('<!--', lt)) {
      var ce = html.indexOf('-->', lt + 4);
      i = ce < 0 ? n : ce + 3; continue;
    }
    if (html.startsWith('<!', lt) || html.startsWith('<?', lt)) {
      var de = html.indexOf('>', lt);
      i = de < 0 ? n : de + 1; continue;
    }
    var gt = html.indexOf('>', lt);
    if (gt < 0) { addText(html.slice(lt)); break; }
    var inside = html.slice(lt + 1, gt);
    i = gt + 1;
    if (inside[0] === '/') { // 闭合标签：弹栈到匹配处
      var cname = inside.slice(1).trim().split(/\s/)[0].toLowerCase();
      for (var s = stack.length - 1; s > 0; s--) {
        if (stack[s].tag === cname) { stack.length = s; break; }
      }
      continue;
    }
    var selfClose = /\/\s*$/.test(inside);
    if (selfClose) inside = inside.replace(/\/\s*$/, '');
    var sp = inside.search(/\s/);
    var tag = (sp < 0 ? inside : inside.slice(0, sp)).toLowerCase();
    if (!/^[a-z][a-z0-9-]*$/.test(tag)) { addText('<' + inside + '>'); continue; }
    var attrs = {};
    if (sp >= 0) {
      var attrStr = inside.slice(sp);
      var re = /([^\s=\/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]*)))?/g, m;
      while ((m = re.exec(attrStr)) !== null) {
        var val = m[2] !== undefined ? m[2] : (m[3] !== undefined ? m[3] : (m[4] || ''));
        attrs[m[1].toLowerCase()] = __decodeEntities(val);
      }
    }
    if (__AUTOCLOSE[tag] && top().tag === tag) stack.pop();
    var node = { tag: tag, attrs: attrs, children: [], parent: top() };
    top().children.push(node);
    if (__VOID[tag] || selfClose) continue;
    if (__RAW[tag]) {
      var close = '</' + tag;
      var ci = html.toLowerCase().indexOf(close, i);
      if (ci < 0) { node.children.push({ tag:'#text', text: html.slice(i), parent: node }); i = n; }
      else {
        node.children.push({ tag:'#text', text: html.slice(i, ci), parent: node });
        var cgt = html.indexOf('>', ci);
        i = cgt < 0 ? n : cgt + 1;
      }
      continue;
    }
    stack.push(node);
  }
  return root;
}

var __lastHtml = null, __lastRoot = null;
function __doc(html) {
  if (html === __lastHtml && __lastRoot) return __lastRoot;
  var root = __parseHtml(html);
  __lastHtml = html; __lastRoot = root;
  return root;
}
function __textOf(node, excludeSel) {
  var out = '';
  (function walk(nd) {
    for (var i = 0; i < nd.children.length; i++) {
      var c = nd.children[i];
      if (c.tag === '#text') out += c.text;
      else if (c.tag === 'script' || c.tag === 'style') continue;
      else if (excludeSel && __matchesCompound(c, excludeSel)) continue;
      else walk(c);
    }
  })(node);
  return out;
}
function __innerHtml(node, excludeSel) {
  var out = '';
  for (var i = 0; i < node.children.length; i++) {
    var c = node.children[i];
    if (excludeSel && c.tag !== '#text' && __matchesCompound(c, excludeSel)) continue;
    out += __outerHtml(c);
  }
  return out;
}
function __outerHtml(node) {
  if (node.tag === '#text') return __escText(node.text);
  if (node.tag === '#root') return __innerHtml(node);
  var out = '<' + node.tag;
  for (var k in node.attrs) out += ' ' + k + '="' + __escAttr(node.attrs[k]) + '"';
  out += '>';
  if (__VOID[node.tag]) return out;
  if (__RAW[node.tag]) {
    for (var i = 0; i < node.children.length; i++)
      out += node.children[i].tag === '#text' ? node.children[i].text : __outerHtml(node.children[i]);
  } else out += __innerHtml(node);
  return out + '</' + node.tag + '>';
}

// ---- 选择器 ----
// compound: tag|* #id .cls [attr] [attr=v|*=|^=|$=] :eq/:first/:last/:lt/:gt/:contains
function __parseCompound(sel) {
  var c = { tag: null, id: null, classes: [], attrs: [], pos: [] };
  var rest = sel.trim();
  var m = rest.match(/^(\*|[a-zA-Z][\w-]*)/);
  if (m) { c.tag = m[1].toLowerCase(); rest = rest.slice(m[1].length); }
  while (rest.length) {
    if (rest[0] === '#') {
      m = rest.match(/^#([\w-]+)/); if (!m) throw new Error('选择器不支持: ' + sel);
      c.id = m[1]; rest = rest.slice(m[0].length);
    } else if (rest[0] === '.') {
      m = rest.match(/^\.([\w-]+)/); if (!m) throw new Error('选择器不支持: ' + sel);
      c.classes.push(m[1]); rest = rest.slice(m[0].length);
    } else if (rest[0] === '[') {
      m = rest.match(/^\[\s*([\w-]+)\s*(?:([*^$]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\]/);
      if (!m) throw new Error('选择器不支持: ' + sel);
      c.attrs.push({ name: m[1].toLowerCase(), op: m[2] || '',
        val: (m[3] !== undefined ? m[3] : (m[4] !== undefined ? m[4] : (m[5] || ''))).trim() });
      rest = rest.slice(m[0].length);
    } else if (rest[0] === ':') {
      m = rest.match(/^:(eq|lt|gt|nth-child)\(\s*(-?\d+)\s*\)/) ||
          rest.match(/^:(first|last)\b/) ||
          rest.match(/^:contains\(\s*(?:"([^"]*)"|'([^']*)'|([^)]*))\)/);
      if (!m) throw new Error('选择器不支持: ' + sel);
      if (m[1] === 'contains') c.pos.push({ type: 'contains', val: m[2] || m[3] || m[4] || '' });
      else if (m[1] === 'first' || m[1] === 'last') c.pos.push({ type: m[1] });
      else c.pos.push({ type: m[1], n: parseInt(m[2], 10) });
      rest = rest.slice(m[0].length);
    } else throw new Error('选择器不支持: ' + sel);
  }
  return c;
}
function __matchesCompound(node, selOrCompound) {
  if (!node || node.tag === '#text' || node.tag === '#root') return false;
  var c = typeof selOrCompound === 'string' ? __parseCompound(selOrCompound) : selOrCompound;
  if (c.tag && c.tag !== '*' && node.tag !== c.tag) return false;
  if (c.id && node.attrs.id !== c.id) return false;
  if (c.classes.length) {
    var have = (node.attrs.class || '').split(/\s+/);
    for (var i = 0; i < c.classes.length; i++)
      if (have.indexOf(c.classes[i]) < 0) return false;
  }
  for (var j = 0; j < c.attrs.length; j++) {
    var a = c.attrs[j], v = node.attrs[a.name];
    if (v === undefined) return false;
    if (a.op === '=' && v !== a.val) return false;
    if (a.op === '*=' && v.indexOf(a.val) < 0) return false;
    if (a.op === '^=' && v.indexOf(a.val) !== 0) return false;
    if (a.op === '$=' && v.slice(-a.val.length) !== a.val) return false;
  }
  return true;
}
function __applyPos(nodes, pos) {
  var out = nodes;
  for (var i = 0; i < pos.length; i++) {
    var p = pos[i];
    if (p.type === 'eq') {
      var idx = p.n < 0 ? out.length + p.n : p.n;
      out = (idx >= 0 && idx < out.length) ? [out[idx]] : [];
    } else if (p.type === 'first') out = out.slice(0, 1);
    else if (p.type === 'last') out = out.slice(-1);
    else if (p.type === 'lt') out = out.slice(0, p.n < 0 ? out.length + p.n : p.n);
    else if (p.type === 'gt') out = out.slice(p.n < 0 ? out.length + p.n + 1 : p.n + 1);
    else if (p.type === 'contains')
      out = out.filter(function (nd) { return __textOf(nd).indexOf(p.val) >= 0; });
    else if (p.type === 'nth-child')
      out = out.filter(function (nd) {
        if (!nd.parent) return false;
        var sibs = nd.parent.children.filter(function (x) { return x.tag !== '#text'; });
        return sibs.indexOf(nd) + 1 === p.n;
      });
  }
  return out;
}
// 把选择器拆成 [{combinator:' '|'>', compound}]，支持逗号分组（返回多组）
function __splitSelector(sel) {
  var groups = [], cur = '', depth = 0, quote = null;
  for (var i = 0; i < sel.length; i++) {
    var ch = sel[i];
    if (quote) { cur += ch; if (ch === quote) quote = null; continue; }
    if (ch === '"' || ch === "'") { quote = ch; cur += ch; continue; }
    if (ch === '[' || ch === '(') depth++;
    if (ch === ']' || ch === ')') depth--;
    if (ch === ',' && depth === 0) { groups.push(cur); cur = ''; continue; }
    cur += ch;
  }
  if (cur.trim()) groups.push(cur);
  return groups.map(function (g) {
    var steps = [], buf = '', comb = ' ';
    depth = 0; quote = null;
    function flush() {
      if (buf.trim()) { steps.push({ comb: comb, compound: __parseCompound(buf) }); buf = ''; }
    }
    for (var i = 0; i < g.length; i++) {
      var ch = g[i];
      if (quote) { buf += ch; if (ch === quote) quote = null; continue; }
      if (ch === '"' || ch === "'") { quote = ch; buf += ch; continue; }
      if (ch === '[' || ch === '(') depth++;
      if (ch === ']' || ch === ')') depth--;
      if (depth === 0 && ch === '>') { flush(); comb = '>'; continue; }
      if (depth === 0 && /\s/.test(ch)) {
        flush();
        if (steps.length && comb !== '>') comb = ' ';
        continue;
      }
      if (depth === 0 && (ch === '+' || ch === '~'))
        throw new Error('选择器不支持相邻/兄弟组合: ' + sel);
      buf += ch;
    }
    flush();
    if (!steps.length) throw new Error('选择器为空: ' + sel);
    steps[0].comb = ' ';
    return steps;
  });
}
function __descendants(node, out) {
  for (var i = 0; i < node.children.length; i++) {
    var c = node.children[i];
    if (c.tag !== '#text') { out.push(c); __descendants(c, out); }
  }
  return out;
}
// 在 roots（节点数组）范围内按选择器查找；includeSelf 时 roots 本身也可命中第一步
function __query(roots, sel, includeSelf) {
  var groups = __splitSelector(sel);
  var result = [];
  groups.forEach(function (steps) {
    var current = roots;
    steps.forEach(function (step, si) {
      var found = [], seen = [];
      current.forEach(function (base) {
        var pool;
        if (step.comb === '>') pool = base.children.filter(function (x) { return x.tag !== '#text'; });
        else {
          pool = __descendants(base, []);
          if (si === 0 && includeSelf && base.tag !== '#root') pool.unshift(base);
        }
        pool.forEach(function (nd) {
          if (__matchesCompound(nd, step.compound) && seen.indexOf(nd) < 0) {
            seen.push(nd); found.push(nd);
          }
        });
      });
      current = __applyPos(found, step.compound.pos);
    });
    current.forEach(function (nd) { if (result.indexOf(nd) < 0) result.push(nd); });
  });
  return result;
}

// ---- pdfh/pdfa/pd（drpy && 链语法）----
function __pdfParts(parse) {
  // 返回 {steps:[选择器...], option:末段|null, exclude:'--x' 排除选择器|null}
  var parts = String(parse).split('&&').map(function (s) { return s.trim(); });
  var option = null;
  if (parts.length > 1) option = parts.pop();
  var exclude = null;
  parts = parts.map(function (p) {
    var di = p.indexOf('--');
    if (di > 0) { exclude = p.slice(di + 2).trim(); return p.slice(0, di).trim(); }
    return p;
  });
  return { steps: parts, option: option, exclude: exclude };
}
function __pdfFind(html, parse, all) {
  var root = typeof html === 'string' ? __doc(html) : html;
  var pp = __pdfParts(parse);
  var current = [root];
  for (var i = 0; i < pp.steps.length; i++) {
    var step = pp.steps[i];
    var isLast = i === pp.steps.length - 1;
    if (!step) continue;
    if (step === 'body' && current.length === 1 && current[0].tag === '#root') {
      // 片段上 body&&Text 指片段本身；整页上找 body 元素
      var bodies = __query(current, 'body', false);
      current = bodies.length ? bodies : current;
      continue;
    }
    var found = __query(current, step, i === 0);
    if (!found.length) return { nodes: [], option: pp.option, exclude: pp.exclude };
    current = (isLast && all) ? found : [found[0]];
  }
  return { nodes: current, option: pp.option, exclude: pp.exclude };
}
function __pdfhJs(html, parse) {
  if (!parse || !String(parse).trim()) return '';
  var r = __pdfFind(html, parse, false);
  if (!r.nodes.length) return '';
  var node = r.nodes[0];
  if (!r.option) return __outerHtml(node);
  if (r.option === 'Text') return __textOf(node, r.exclude);
  if (r.option === 'Html') return __innerHtml(node, r.exclude);
  var v = node.attrs[r.option.toLowerCase()];
  if (v === undefined) v = '';
  if (/style/i.test(r.option) && /url\(/.test(v)) {
    var m = v.match(/url\((.*?)\)/);
    if (m) v = m[1].replace(/^['"]|['"]$/g, '');
  }
  return v;
}
function __pdfaJs(html, parse) {
  if (!parse || !String(parse).trim()) return [];
  var r = __pdfFind(html, parse, true);
  return r.nodes.map(function (nd) { return __outerHtml(nd); });
}
function __urljoin(base, rel) {
  if (!rel) return rel || '';
  if (/^https?:\/\//i.test(rel)) return rel;
  if (!base) return rel;
  if (rel[0] === '?') return base.split('?')[0] + rel;
  if (rel.startsWith('//')) return base.split(':')[0] + ':' + rel;
  var m = base.match(/^(https?:\/\/[^\/]+)(\/.*)?$/i);
  if (!m) return rel;
  if (rel[0] === '/') return m[1] + rel;
  var path = (m[2] || '/').split('?')[0];
  path = path.slice(0, path.lastIndexOf('/') + 1);
  var segs = (path + rel).split('/'), out = [];
  segs.forEach(function (s) {
    if (s === '..') out.pop();
    else if (s !== '.') out.push(s);
  });
  return m[1] + out.join('/');
}
// 引擎 urljoin() 委托宿主 joinUrl（CatVod 全局），必须补
var joinUrl = function (fromPath, nowPath) {
  return __urljoin(fromPath || '', nowPath || '');
};
function __pdJs(html, parse, base) {
  var v = __pdfhJs(html, parse);
  if (!v) return '';
  if (/https?:\/\//.test(v)) return v.slice(v.search(/https?:\/\//));
  return __urljoin(base || '', v);
}
// JS 实现抛错（不支持的选择器等）时回退宿主 Dart pdf*；__need 必须透传
var pdfh = function (html, parse) {
  try { return __pdfhJs(html, parse); }
  catch (e) {
    if (e && e.__need) throw e;
    return __hostCall('pdfh', { html: String(html), parse: String(parse) });
  }
};
var pdfa = function (html, parse) {
  try { return __pdfaJs(html, parse); }
  catch (e) {
    if (e && e.__need) throw e;
    return __hostCall('pdfa', { html: String(html), parse: String(parse) });
  }
};
var pd = function (html, parse, base) {
  try { return __pdJs(html, parse, base); }
  catch (e) {
    if (e && e.__need) throw e;
    return __hostCall('pd', { html: String(html), parse: String(parse), base: base || '' });
  }
};

// ---- cheerio stub：jp(jsonpath) / jinja2(模板) / load(cheerio 子集) ----
function __jp(path, obj) {
  var p = String(path).trim();
  if (p[0] !== '$') throw new Error('jsonpath 不支持: ' + path);
  var tokens = [], i = 1;
  while (i < p.length) {
    if (p.startsWith('..', i)) {
      var m1 = p.slice(i + 2).match(/^([\w-]+|\*)/);
      if (!m1) throw new Error('jsonpath 不支持: ' + path);
      tokens.push({ type: 'deep', key: m1[1] }); i += 2 + m1[1].length;
    } else if (p[i] === '.') {
      var m2 = p.slice(i + 1).match(/^([\w-]+|\*)/);
      if (!m2) throw new Error('jsonpath 不支持: ' + path);
      tokens.push({ type: 'child', key: m2[1] }); i += 1 + m2[1].length;
    } else if (p[i] === '[') {
      var end = p.indexOf(']', i);
      if (end < 0) throw new Error('jsonpath 不支持: ' + path);
      var inner = p.slice(i + 1, end).trim();
      if (inner === '*') tokens.push({ type: 'child', key: '*' });
      else if (/^-?\d+$/.test(inner)) tokens.push({ type: 'index', n: parseInt(inner, 10) });
      else {
        var m3 = inner.match(/^['"]([^'"]*)['"]$/);
        if (!m3) throw new Error('jsonpath 不支持过滤表达式: ' + path);
        tokens.push({ type: 'child', key: m3[1] });
      }
      i = end + 1;
    } else throw new Error('jsonpath 不支持: ' + path);
  }
  var current = [obj];
  tokens.forEach(function (t) {
    var next = [];
    current.forEach(function (cur) {
      if (cur === null || cur === undefined) return;
      if (t.type === 'child') {
        if (t.key === '*') {
          if (Array.isArray(cur)) next.push.apply(next, cur);
          else if (typeof cur === 'object')
            Object.keys(cur).forEach(function (k) { next.push(cur[k]); });
        } else if (typeof cur === 'object' && cur[t.key] !== undefined) next.push(cur[t.key]);
      } else if (t.type === 'index') {
        if (Array.isArray(cur)) {
          var v = cur[t.n < 0 ? cur.length + t.n : t.n];
          if (v !== undefined) next.push(v);
        }
      } else { // deep
        (function walk(x) {
          if (x === null || typeof x !== 'object') return;
          if (Array.isArray(x)) { x.forEach(walk); return; }
          Object.keys(x).forEach(function (k) {
            if (t.key === '*' || k === t.key) next.push(x[k]);
            walk(x[k]);
          });
        })(cur);
      }
    });
    current = next;
  });
  return current;
}
function __jinja2(tpl, data) {
  return String(tpl).replace(/\{\{\s*([^}]+?)\s*\}\}/g, function (m, expr) {
    var orParts = expr.split(/\s+or\s+/);
    var val = data;
    var path = orParts[0].trim().split('.');
    for (var i = 0; i < path.length; i++) {
      if (val === null || val === undefined) break;
      val = val[path[i]];
    }
    if ((val === undefined || val === null || val === '') && orParts.length > 1)
      return orParts[1].trim().replace(/^['"]|['"]$/g, '');
    return val === undefined || val === null ? '' : String(val);
  }).replace(/\{%[^%]*%\}/g, ''); // {% if/for %} 不支持，剥掉避免污染 URL
}
function __cheerioLoad(html) {
  var root = __doc(String(html));
  function wrap(nodes) {
    var w = { length: nodes.length, __nodes: nodes };
    nodes.forEach(function (nd, idx) { w[idx] = nd; });
    w.each = function (fn) { nodes.forEach(function (nd, idx) { fn(idx, nd); }); return w; };
    w.text = function () { return nodes.map(function (nd) { return __textOf(nd); }).join(''); };
    w.html = function () { return nodes.length ? __innerHtml(nodes[0]) : null; };
    w.attr = function (name) {
      return nodes.length ? nodes[0].attrs[String(name).toLowerCase()] : undefined;
    };
    w.is = function (sel) {
      return nodes.length > 0 && __query([root], sel, true).indexOf(nodes[0]) >= 0;
    };
    w.find = function (sel) { return wrap(__query(nodes, sel, false)); };
    w.eq = function (i) { var nd = nodes[i < 0 ? nodes.length + i : i]; return wrap(nd ? [nd] : []); };
    w.first = function () { return w.eq(0); };
    w.toString = function () { return nodes.map(__outerHtml).join(''); };
    return w;
  }
  function $(arg) {
    if (typeof arg === 'string') return wrap(__query([root], arg, true));
    if (arg && arg.__nodes) return arg;
    if (Array.isArray(arg)) return wrap(arg);
    if (arg && arg.tag) return wrap([arg]);
    return wrap([]);
  }
  return $;
}
var cheerio = { jp: __jp, jinja2: __jinja2, jinja: __jinja2, load: __cheerioLoad };

// ---- CryptoJS stub：MD5/SHA/AES-CBC 走宿主，WordArray 最小实现 ----
function __utf8Bytes(s) {
  var out = [], str = unescape(encodeURIComponent(String(s)));
  for (var i = 0; i < str.length; i++) out.push(str.charCodeAt(i) & 255);
  return out;
}
function __utf8String(bytes) {
  var s = '';
  bytes.forEach(function (b) { s += String.fromCharCode(b); });
  try { return decodeURIComponent(escape(s)); } catch (e) { return s; }
}
function __WordArray(bytes, hex) {
  this._bytes = bytes || [];
  this._hex = hex || null;
  this.sigBytes = this._bytes.length;
}
__WordArray.prototype.toString = function (enc) {
  if (enc === __encUtf8) return __utf8String(this._bytes);
  if (enc === __encBase64) return __b64EncodeBytes(this._bytes);
  if (enc === __encLatin1)
    return this._bytes.map(function (b) { return String.fromCharCode(b); }).join('');
  if (this._hex) return this._hex; // 默认 Hex
  return this._bytes.map(function (b) {
    return (b < 16 ? '0' : '') + b.toString(16);
  }).join('');
};
function __b64EncodeBytes(bytes) {
  var s = '';
  bytes.forEach(function (b) { s += String.fromCharCode(b); });
  return btoa(s);
}
function __b64DecodeBytes(b64) {
  var s = atob(String(b64)), out = [];
  for (var i = 0; i < s.length; i++) out.push(s.charCodeAt(i) & 255);
  return out;
}
var __encUtf8 = {
  parse: function (s) { return new __WordArray(__utf8Bytes(s)); },
  stringify: function (wa) { return __utf8String(wa._bytes); }
};
var __encBase64 = {
  parse: function (s) { return new __WordArray(__b64DecodeBytes(s)); },
  stringify: function (wa) { return __b64EncodeBytes(wa._bytes); }
};
var __encHex = {
  parse: function (s) {
    var out = [], str = String(s);
    for (var i = 0; i + 1 < str.length; i += 2) out.push(parseInt(str.substr(i, 2), 16));
    return new __WordArray(out);
  },
  stringify: function (wa) { return wa.toString(); }
};
var __encLatin1 = {
  parse: function (s) {
    var out = [];
    for (var i = 0; i < String(s).length; i++) out.push(String(s).charCodeAt(i) & 255);
    return new __WordArray(out);
  },
  stringify: function (wa) { return wa.toString(__encLatin1); }
};
function __waToUtf8String(v) {
  if (typeof v === 'string') return v;
  if (v && v._bytes) return __utf8String(v._bytes);
  return String(v);
}
function __hash(kind, input) {
  var hex = __hostCall(kind, __waToUtf8String(input));
  return new __WordArray(__encHex.parse(hex)._bytes, hex);
}
var CryptoJS = {
  enc: { Utf8: __encUtf8, Base64: __encBase64, Hex: __encHex, Latin1: __encLatin1 },
  mode: { CBC: 'CBC', ECB: 'ECB', CFB: 'CFB', OFB: 'OFB', CTR: 'CTR' },
  pad: { Pkcs7: 'Pkcs7', NoPadding: 'NoPadding', ZeroPadding: 'ZeroPadding' },
  MD5: function (input) { return __hash('md5', input); },
  SHA1: function (input) { return __hash('sha1', input); },
  SHA256: function (input) { return __hash('sha256', input); },
  AES: {
    encrypt: function (message, key, cfg) {
      cfg = cfg || {};
      if (cfg.mode && cfg.mode !== 'CBC') throw new Error('CryptoJS stub 仅支持 AES-CBC');
      if (cfg.padding && cfg.padding !== 'Pkcs7')
        throw new Error('CryptoJS stub 仅支持 Pkcs7 填充');
      var b64 = __hostCall('aesCbcEncrypt', {
        data: __waToUtf8String(message),
        key: __waToUtf8String(key),
        iv: cfg.iv ? __waToUtf8String(cfg.iv) : __waToUtf8String(key)
      });
      return {
        ciphertext: new __WordArray(__b64DecodeBytes(b64)),
        toString: function () { return b64; }
      };
    },
    decrypt: function (cipher, key, cfg) {
      cfg = cfg || {};
      if (cfg.mode && cfg.mode !== 'CBC') throw new Error('CryptoJS stub 仅支持 AES-CBC');
      if (cfg.padding && cfg.padding !== 'Pkcs7')
        throw new Error('CryptoJS stub 仅支持 Pkcs7 填充');
      var b64;
      if (typeof cipher === 'string') b64 = cipher;
      else if (cipher && cipher.ciphertext) b64 = __b64EncodeBytes(cipher.ciphertext._bytes);
      else if (cipher && cipher._bytes) b64 = __b64EncodeBytes(cipher._bytes);
      else throw new Error('CryptoJS AES.decrypt 入参不支持');
      var plain = __hostCall('aesCbcDecrypt', {
        data: b64,
        key: __waToUtf8String(key),
        iv: cfg.iv ? __waToUtf8String(cfg.iv) : __waToUtf8String(key)
      });
      return new __WordArray(__utf8Bytes(plain));
    }
  }
};

// ---- __call 分发：重放桥每次新建 runtime，故每次先 init(ext) ----
// ext 传规则代码字符串（Dart 预拉缓存），避免 init 里再 request 拉规则。
function __call(method, args) {
  __drpy.init(args.ext);
  switch (method) {
    case 'init': return '{}';
    case 'home': return __drpy.home(false);
    case 'homeVod': return __drpy.homeVod();
    case 'homeAll': {
      var h = {}, hv = {};
      try { h = JSON.parse(__drpy.home(false) || '{}'); } catch (e) { if (e && e.__need) throw e; }
      try { hv = JSON.parse(__drpy.homeVod() || '{}'); } catch (e) { if (e && e.__need) throw e; }
      return JSON.stringify({ home: h, homeVod: hv });
    }
    case 'category': return __drpy.category(args.tid, args.pg, false, {});
    case 'detail': return __drpy.detail(args.id);
    case 'play': return __drpy.play(args.flag || '', args.id, []);
    case 'search': return __drpy.search(args.wd, false);
    default: throw new Error('drpy 未知方法 ' + method);
  }
}
''';
// __DRPY_BOOTSTRAP_END__
