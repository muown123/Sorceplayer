import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart';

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
              setState(() => _loading = false);
            }
          },
        ));
      final uri = Uri.tryParse(widget.url);
      if (uri != null && uri.scheme == 'file') {
        _controller!.loadFile(uri.toFilePath());
      } else if (uri != null) {
        _controller!.loadRequest(uri);
      }
    } else {
      _loading = false;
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
    if (items.isEmpty && widget.url.startsWith('http')) {
      // Windows 无 WebView / JS 提取失败：抓 HTML 正则提取兜底
      try {
        final resp = await http
            .get(Uri.parse(widget.url))
            .timeout(const Duration(seconds: 15));
        final html = utf8.decode(resp.bodyBytes, allowMalformed: true);
        final base = Uri.parse(widget.url);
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
                                'Referer': widget.url,
                              })));
                } else {
                  showDialog<void>(
                    context: context,
                    builder: (d) => Dialog(
                      child: InteractiveViewer(
                          child: Image.network(it.url,
                              headers: {'Referer': widget.url})),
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
            onPressed: () => _controller?.reload(),
          ),
          IconButton(
            icon: const Icon(Icons.smart_display_outlined),
            tooltip: '提取视频/图片',
            onPressed: _extract,
          ),
        ],
      ),
      body: _webViewSupported && _controller != null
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
