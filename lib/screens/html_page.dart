import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart';

import '../services/local_files.dart';
import 'player_page.dart';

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
        await c.loadFile(path);
      } else {
        await c.loadRequest(Uri.parse(_remoteUrl));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '网页打开失败：${'$e'.replaceFirst('Exception: ', '')}';
      });
    }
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
