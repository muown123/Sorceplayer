import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/cover_proxy.dart';
import '../services/local_files.dart';
import '../services/store.dart';
import 'live_page.dart';
import 'player_page.dart';
import 'search_page.dart';

/// HTML 浏览页：本地 .html 文件 / 网页链接在 App 内打开。
/// 与源引擎的区别：HTML 不是爬虫源协议，这里只做浏览 +
/// 提取页面里的视频/图片链接播放查看，不生成站点/分类/搜索。
class HtmlPage extends StatefulWidget {
  final String title;

  /// http(s) 链接或 file:// 本地文件
  final String url;
  const HtmlPage({super.key, required this.title, required this.url});

  @override
  State<HtmlPage> createState() => _HtmlPageState();
}

class _HtmlPageState extends State<HtmlPage> {
  WebViewController? _controller;
  bool _loading = true;
  String _pageTitle = '';
  String? _error;

  /// 规范化后的远程地址（本地文件为空）：无 scheme 的
  /// 网页链接补 https，协议相对补 https。
  String get _remoteUrl {
    var u = widget.url.trim();
    if (u.startsWith('//')) u = 'https:$u';
    if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').hasMatch(u)) {
      u = 'https://$u';
    }
    return u;
  }

  bool get _webViewSupported =>
      Platform.isIOS || Platform.isAndroid || Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    _pageTitle = widget.title;
    if (_webViewSupported) {
      _controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        // WebHome fm 桥通道：只有带桥标记的页面才注入
        // window.fm（见 _load），普通网页拿不到桥。
        ..addJavaScriptChannel('SorceFm',
            onMessageReceived: _onFmMessage)
        ..setNavigationDelegate(NavigationDelegate(
          onPageStarted: (_) {
            if (mounted) setState(() => _loading = true);
          },
          onPageFinished: (_) async {
            if (!mounted) return;
            setState(() => _loading = false);
            final t = await _controller?.getTitle();
            if (t != null && t.isNotEmpty && mounted) {
              setState(() => _pageTitle = t);
            }
          },
          onWebResourceError: (e) {
            if (mounted && e.isForMainFrame == true) {
              // 主框架加载失败明确报错+重试，不白屏装没反应
              // （-999 是导航取消，不算失败）。
              setState(() {
                _loading = false;
                if (e.errorCode != -999) {
                  _error = '网页打开失败：${e.description}';
                }
              });
            }
          },
        ));
      _load();
    } else {
      _loading = false;
    }
  }

  /// 打开页面：本地导入的 .html 存的是相对引用
  /// （imported_files/x.html），必须先拼当前 Documents
  /// 再 loadFile；旧实现直接 loadRequest 相对 URI，
  /// WebView 静默失败表现为点源没反应/白屏。远程链接
  /// 无 scheme 同理补 https。失败明确报错+可重试。
  Future<void> _load() async {
    final c = _controller;
    if (c == null) return;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      if (LocalFiles.isLocalRef(widget.url)) {
        final path = await LocalFiles.resolvePath(widget.url);
        if (!await File(path).exists()) {
          throw Exception(LocalFiles.missingMessage(widget.url));
        }
        final text = await File(path).readAsString();
        if (_isWebHome(text)) {
          await CoverProxy.ensureStarted();
          await c.loadHtmlString(_injectFmBridge(text),
              baseUrl: Uri.file(path).toString());
        } else {
          await c.loadFile(path);
        }
      } else {
        // 先拉原文识别 WebHome：命中才注入 fm 桥再加载，
        // 否则页面进「浏览器预览」降级（搜索/播放/历史
        // 全是假的，内容不对）。拉取失败回退直开网页。
        String? html;
        try {
          final resp = await http
              .get(Uri.parse(_remoteUrl))
              .timeout(const Duration(seconds: 15));
          if (resp.statusCode >= 200 && resp.statusCode < 300) {
            html = utf8.decode(resp.bodyBytes, allowMalformed: true);
          }
        } catch (_) {}
        if (html != null && _isWebHome(html)) {
          await CoverProxy.ensureStarted();
          await c.loadHtmlString(_injectFmBridge(html),
              baseUrl: _remoteUrl);
        } else {
          await c.loadRequest(Uri.parse(_remoteUrl));
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '网页打开失败：${'$e'.replaceFirst('Exception: ', '')}';
      });
    }
  }

  // ── FongMi WebHome fm SDK 桥 ──────────────────────────
  // WebHome 首页靠 window.fm 工作：cache/req/search/play/
  // pan/history/vod/openLive/device/site/config/ui。
  // 无桥时页面走浏览器预览降级，内容不对。桥只注入带
  // WEBHOME_CONFIG/fongmiBridge 标记的页面，方法映射到
  // Sorce 真功能；做不到的（网盘分享解析/网盘检测）如实
  // 说明，不假装。
  static bool _isWebHome(String html) =>
      html.contains('WEBHOME_CONFIG') || html.contains('fongmiBridge');

  String _injectFmBridge(String html) {
    final script =
        '<script>${_fmBridgeJs.replaceAll('__SORCE_RES_BASE__', CoverProxy.baseUrl)}</script>';
    final head = RegExp(r'<head[^>]*>', caseSensitive: false)
        .firstMatch(html);
    if (head != null) {
      return html.replaceRange(head.end, head.end, script);
    }
    return script + html;
  }

  static const _fmBridgeJs = r'''
window.fongmiClient = { isMobile: true, mode: "mobile" };
(function () {
  var seq = 0, cbs = {};
  window.__sorceFmResolve = function (id, ok, val) {
    var cb = cbs[id]; if (!cb) return; delete cbs[id];
    if (ok) cb.res(val); else cb.rej(new Error(String(val || "fm 调用失败")));
  };
  function call(m, args) {
    return new Promise(function (res, rej) {
      var id = ++seq; cbs[id] = { res: res, rej: rej };
      SorceFm.postMessage(JSON.stringify({ id: id, method: m, args: args || [] }));
    });
  }
  window.fm = {
    cache: {
      get: function (k) { return call("cache.get", [k]); },
      set: function (k, v) { return call("cache.set", [k, String(v)]); },
      del: function (k) { return call("cache.del", [k]); }
    },
    req: function (u, o) { return call("req", [u, o || {}]); },
    res: function (u, o) {
      var base = "__SORCE_RES_BASE__";
      if (!base || !u || !/^https?:/i.test(u)) return u;
      var h = (o && o.headers) || {};
      return base + "/img?u=" + encodeURIComponent(u) +
        "&h=" + encodeURIComponent(JSON.stringify(h));
    },
    play: function (u, t) { return call("play", [u, t || ""]); },
    search: function (kw, o) { return call("search", [kw, o || {}]); },
    openLive: function () { return call("openLive", []); },
    openKeep: function () { return call("openKeep", []); },
    history: function () { return call("history", []); },
    vod: function (a, b, c, d) { return call("vod", [a, b, c || "", d || ""]); },
    pan: {
      check: function (items) { return call("pan.check", [items || []]); },
      play: function (p) { return call("pan.play", [p || {}]); }
    },
    check: function (items) { return call("pan.check", [items || []]); },
    ui: {
      setToolbar: function () { return Promise.resolve(); },
      setChrome: function () { return Promise.resolve(); },
      restoreChrome: function () { return Promise.resolve(); },
      clearHistory: function () { return call("ui.clearHistory", []); },
      getViewport: function () {
        return Promise.resolve({ width: innerWidth, height: innerHeight,
          safeTop: 0, safeRight: 0, safeBottom: 0, safeLeft: 0,
          chromeMode: "normal", systemBarsHidden: false });
      }
    },
    site: function () { return call("site", []); },
    config: function () { return call("config", []); },
    device: function () { return Promise.resolve({ type: 1, mode: "mobile" }); },
    back: function () { return call("back", []); },
    stat: function () { return Promise.resolve({ position: 0, duration: 0 }); }
  };
  window.fongmiBridge = {
    clearHistory: function () { return call("ui.clearHistory", []); }
  };
})();
''';

  String get _fmCachePrefix =>
      'webhome_${Uri.tryParse(_remoteUrl)?.host ?? 'local'}_';

  bool _isDirectMedia(String url) => RegExp(
          r'\.(m3u8|mp4|mkv|mov|webm|flv|ts|avi)(\?|#|$)',
          caseSensitive: false)
      .hasMatch(url);

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _onFmMessage(JavaScriptMessage message) async {
    int id = 0;
    try {
      final m = (jsonDecode(message.message) as Map).cast<String, dynamic>();
      id = (m['id'] as num?)?.toInt() ?? 0;
      final method = '${m['method'] ?? ''}';
      final args = (m['args'] as List?) ?? const [];
      final result = await _fmCall(method, args);
      await _controller?.runJavaScript(
          'window.__sorceFmResolve($id,true,${jsonEncode(result)})');
    } catch (e) {
      await _controller?.runJavaScript(
          'window.__sorceFmResolve($id,false,${jsonEncode('$e'.replaceFirst('Exception: ', ''))})');
    }
  }

  Future<dynamic> _fmCall(String method, List<dynamic> args) async {
    switch (method) {
      case 'cache.get':
        final prefs = await SharedPreferences.getInstance();
        return prefs.getString('$_fmCachePrefix${args[0]}') ?? '';
      case 'cache.set':
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('$_fmCachePrefix${args[0]}', '${args[1]}');
        return true;
      case 'cache.del':
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('$_fmCachePrefix${args[0]}');
        return true;
      case 'req':
        final url = '${args[0]}';
        final opts =
            args.length > 1 && args[1] is Map ? args[1] as Map : const {};
        final headers = <String, String>{};
        if (opts['headers'] is Map) {
          (opts['headers'] as Map)
              .forEach((k, v) => headers['$k'] = '$v');
        }
        final timeout =
            Duration(seconds: (opts['timeout'] as num?)?.toInt() ?? 18);
        try {
          final resp = '${opts['method'] ?? 'GET'}'.toUpperCase() == 'POST'
              ? await http
                  .post(Uri.parse(url),
                      headers: headers, body: '${opts['body'] ?? ''}')
                  .timeout(timeout)
              : await http
                  .get(Uri.parse(url), headers: headers)
                  .timeout(timeout);
          // responseType: text/json/base64（FongMi 文档）。
          // 漫画 WebHome 用 base64 拉章节图字节再 AES 解密，
          // 不按 base64 返回会把二进制 utf8 解坏、图全废。
          final rtype = '${opts['responseType'] ?? 'text'}';
          final body = rtype == 'base64'
              ? base64Encode(resp.bodyBytes)
              : utf8.decode(resp.bodyBytes, allowMalformed: true);
          return {
            'ok': resp.statusCode >= 200 && resp.statusCode < 300,
            'status': resp.statusCode,
            'headers': resp.headers,
            'body': body,
            'data': body,
          };
        } catch (e) {
          return {'ok': false, 'status': 0, 'headers': {}, 'body': '',
            'error': '$e'};
        }
      case 'site':
        return {'key': 'webhome', 'name': _pageTitle};
      case 'config':
        // 网盘检测未接入：driveCheck 如实关，页面不发起检测
        return {'id': 'sorce', 'url': _remoteUrl, 'driveCheck': false};
      case 'history':
        final list = await Store.loadHistory();
        return [
          for (final h in list)
            {
              'key': 'push_agent@@@${h.url}',
              'siteKey': 'push_agent',
              'vodId': h.url,
              'vodName': h.title,
              'vodPic': h.pic,
              'vodRemarks': h.episode,
              'position': h.positionSec * 1000,
              'duration': h.durationSec * 1000,
              'createTime': h.updatedAtMs,
            }
        ];
      case 'ui.clearHistory':
        await Store.clearHistory();
        return true;
      case 'search':
        final kw = '${args[0]}'.trim();
        if (kw.isNotEmpty && mounted) {
          Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => SearchPage(initialKeyword: kw)));
        }
        return true;
      case 'play':
        await _fmPlay('${args[0]}', args.length > 1 ? '${args[1]}' : '');
        return true;
      case 'pan.play':
        final p = args[0] is Map ? args[0] as Map : const {};
        await _fmPlay('${p['url'] ?? ''}', '${p['title'] ?? ''}',
            pic: '${p['pic'] ?? ''}');
        return true;
      case 'pan.check':
        final items = args[0] is List ? args[0] as List : const [];
        return {
          'results': [
            for (final it in items)
              {
                'type': it is Map ? it['type'] : null,
                'url': it is Map ? it['url'] : null,
                'normalized_url': it is Map ? it['url'] : null,
                'state': 'idle',
                'summary': 'Sorce 未开启网盘检测',
                'cache_hit': false,
                'checked_at': DateTime.now().millisecondsSinceEpoch,
                'expires_at':
                    DateTime.now().millisecondsSinceEpoch + 300000,
              }
          ]
        };
      case 'vod':
        final vodId = args.length > 1 ? '${args[1]}' : '';
        final title = args.length > 2 ? '${args[2]}' : '';
        final pic = args.length > 3 ? '${args[3]}' : '';
        if (_isDirectMedia(vodId)) {
          await _fmPlay(vodId, title, pic: pic);
        } else if (title.trim().isNotEmpty && mounted) {
          Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) =>
                      SearchPage(initialKeyword: title.trim())));
        }
        return true;
      case 'openLive':
        final lives = await Store.loadLiveSources();
        if (lives.isEmpty) {
          _toast('还没有直播源，先到点播源添加直播');
        } else if (mounted) {
          Navigator.push(context,
              MaterialPageRoute(builder: (_) => LivePage(source: lives.first)));
        }
        return true;
      case 'openKeep':
        _toast('收藏在首页「我的收藏」');
        return true;
      case 'back':
        if (await _controller?.canGoBack() ?? false) {
          await _controller?.goBack();
        } else if (mounted) {
          Navigator.pop(context);
        }
        return true;
      default:
        throw Exception('Sorce 未支持 fm.$method');
    }
  }

  Future<void> _fmPlay(String url, String title, {String pic = ''}) async {
    final u = url.trim();
    if (u.isEmpty) throw Exception('播放地址为空');
    if (_isDirectMedia(u) && mounted) {
      Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => PlayerPage(
                  title: title.isEmpty ? _pageTitle : title,
                  url: u,
                  pic: pic,
                  sourceName: _pageTitle)));
      return;
    }
    // 网盘分享链接：Sorce 未接入分享解析，如实用浏览器打开
    _toast('网盘分享链接 Sorce 未接入解析，已用浏览器打开');
    await launchUrl(Uri.parse(u), mode: LaunchMode.externalApplication);
  }

  /// 提取页面媒体：video/source/img/a[href] 里的直链。
  Future<void> _extract() async {
    var items = <({String url, bool video})>[];
    if (_controller != null) {
      try {
        final r = await _controller!.runJavaScriptReturningResult(r'''
          (() => {
            const out = new Set();
            document.querySelectorAll('video,source').forEach(e => {
              const u = e.currentSrc || e.src;
              if (u) out.add('v|' + u);
            });
            document.querySelectorAll('a[href],img[src]').forEach(e => {
              const u = e.href || e.src;
              if (/\.(m3u8|mp4|mkv|mov|webm|flv)(\?|#|$)/i.test(u)) out.add('v|' + u);
              else if (e.tagName === 'IMG' && u) out.add('i|' + u);
            });
            return JSON.stringify([...out].slice(0, 200));
          })()
        ''');
        var s = '$r';
        if (s.startsWith('"')) s = jsonDecode(s) as String;
        for (final e in (jsonDecode(s) as List).cast<String>()) {
          items.add((url: e.substring(2), video: e.startsWith('v|')));
        }
      } catch (_) {}
    }
    if (items.isEmpty && !LocalFiles.isLocalRef(widget.url)) {
      // Windows 无 WebView / JS 提取失败：抓 HTML 正则提取兜底
      try {
        final resp = await http
            .get(Uri.parse(_remoteUrl))
            .timeout(const Duration(seconds: 15));
        final html = utf8.decode(resp.bodyBytes, allowMalformed: true);
        final base = Uri.parse(_remoteUrl);
        for (final m in RegExp(
                r'''(?:src|href)\s*=\s*["']([^"']+\.(?:m3u8|mp4|mkv|mov|webm|flv|jpe?g|png|gif|webp)(?:\?[^"']*)?)["']''',
                caseSensitive: false)
            .allMatches(html)) {
          final u = base.resolve(m.group(1)!).toString();
          items.add((
            url: u,
            video: RegExp(r'\.(m3u8|mp4|mkv|mov|webm|flv)',
                    caseSensitive: false)
                .hasMatch(u)
          ));
        }
      } catch (_) {}
    }
    // 去重，视频在前
    final seen = <String>{};
    items = items.where((e) => seen.add(e.url)).toList()
      ..sort((a, b) => (b.video ? 1 : 0) - (a.video ? 1 : 0));
    if (!mounted) return;
    if (items.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('这个页面没提取到视频/图片直链')));
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: items.length,
          itemBuilder: (_, i) {
            final it = items[i];
            return ListTile(
              leading: Icon(it.video
                  ? Icons.play_circle_outline
                  : Icons.image_outlined),
              title: Text(it.url,
                  maxLines: 2, overflow: TextOverflow.ellipsis),
              onTap: () {
                Navigator.pop(ctx);
                if (it.video) {
                  Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => PlayerPage(
                              title: _pageTitle,
                              url: it.url,
                              headers: {
                                'Referer': _remoteUrl,
                              })));
                } else {
                  showDialog<void>(
                    context: context,
                    builder: (d) => Dialog(
                      child: InteractiveViewer(
                          child: Image.network(it.url,
                              headers: {'Referer': _remoteUrl})),
                    ),
                  );
                }
              },
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_pageTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: const Icon(Icons.arrow_back_ios_new, size: 18),
            tooltip: '后退',
            onPressed: () async {
              if (await _controller?.canGoBack() ?? false) {
                _controller?.goBack();
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: () => _error != null ? _load() : _controller?.reload(),
          ),
          IconButton(
            icon: const Icon(Icons.smart_display_outlined),
            tooltip: '提取视频/图片',
            onPressed: _extract,
          ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: _load, child: const Text('重试')),
                ]),
              ),
            )
          : _webViewSupported && _controller != null
              ? Stack(children: [
                  WebViewWidget(controller: _controller!),
                  if (_loading) const LinearProgressIndicator(),
                ])
          : Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Text('此平台不支持内嵌网页浏览，'
                      '可点右上角提取页面里的视频/图片链接播放。'),
                  const SizedBox(height: 12),
                  SelectableText(widget.url),
                ]),
              ),
            ),
    );
  }
}
