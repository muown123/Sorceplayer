import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/cloud_drives.dart';
import '../widgets/web_login_fit.dart';

/// 移动云盘网页短信登录（仿截图）：WebView 打开 yun.139.com
/// 官方登录页，用户短信/账号登录后，在页内 hook fetch/XHR
/// 捕获 Authorization 头，验证拉到根目录后自动返回。
class YidongWebLoginPage extends StatefulWidget {
  const YidongWebLoginPage({super.key});
  @override
  State<YidongWebLoginPage> createState() => _YidongWebLoginPageState();
}

class _YidongWebLoginPageState extends State<YidongWebLoginPage> {
  late final WebViewController _controller;
  Timer? _poll;
  bool _busy = false;
  bool _done = false;
  String _status = '在官方页面用手机号+验证码登录，登录后自动返回';

  static const _hookJs = r'''
(function(){
  if (window.__sorceHooked) return "ok";
  window.__sorceHooked = true;
  window.__sorceAuth = window.__sorceAuth || "";
  function cap(v){
    try {
      if (v && typeof v === "string" && v.length > 20) {
        window.__sorceAuth = v.replace(/^Basic\s+/i, "");
      }
    } catch(e) {}
  }
  var of = window.fetch;
  if (of) {
    window.fetch = function(input, init){
      try {
        var h = (init && init.headers) || (input && input.headers);
        if (h) {
          if (h.get) cap(h.get("Authorization") || h.get("authorization"));
          else cap(h.Authorization || h.authorization);
        }
      } catch(e) {}
      return of.apply(this, arguments);
    };
  }
  var osh = XMLHttpRequest.prototype.setRequestHeader;
  XMLHttpRequest.prototype.setRequestHeader = function(k, v){
    try { if (/^authorization$/i.test(k)) cap(v); } catch(e) {}
    return osh.apply(this, arguments);
  };
  return "ok";
})()''';

  static const _scanJs = r'''
(function(){
  if (window.__sorceAuth) return window.__sorceAuth;
  function scan(store){
    try {
      for (var i = 0; i < store.length; i++) {
        var k = store.key(i), v = store.getItem(k) || "";
        if (/auth/i.test(k) && v.length > 20) {
          var m = v.match(/Basic\s+([A-Za-z0-9+/=_-]{20,})/i);
          if (m) return m[1];
          if (/^[A-Za-z0-9+/=_-]{30,}$/.test(v.trim())) return v.trim();
        }
      }
    } catch(e) {}
    return "";
  }
  return scan(localStorage) || scan(sessionStorage) || "";
})()''';

  @override
  void initState() {
    super.initState();
    _controller = WebViewController();
    _setup();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!_busy && !_done) _tryCapture(auto: true);
    });
  }

  Future<void> _setup() async {
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.setUserAgent(
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/147.0.0.0 Safari/537.36');
    await _controller.setBackgroundColor(Colors.white);
    await _controller.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (req) {
        final scheme = Uri.tryParse(req.url)?.scheme ?? '';
        return const {'http', 'https', 'about', 'data', 'blob'}
                .contains(scheme)
            ? NavigationDecision.navigate
            : NavigationDecision.prevent;
      },
      onPageFinished: (_) async {
        await applyWebLoginFit(_controller);
        await _inject();
        if (!_busy && !_done) _tryCapture(auto: true);
      },
      onUrlChange: (_) => applyWebLoginFit(_controller),
      onWebResourceError: (e) {
        if (e.isForMainFrame == true && mounted && !_done) {
          setState(() => _status =
              '登录页加载失败：${e.description}。检查网络后点右上刷新');
        }
      },
    ));
    if (!mounted) return;
    await _controller.loadRequest(Uri.parse('https://yun.139.com/'),
        headers: const {'Accept-Language': 'zh-CN,zh;q=0.9'});
  }

  Future<void> _inject() async {
    try {
      await _controller.runJavaScriptReturningResult(_hookJs);
    } catch (_) {}
  }

  Future<String> _jsString(String js) async {
    try {
      final r = await _controller.runJavaScriptReturningResult(js);
      var s = '$r'.trim();
      if (s.startsWith('"') && s.endsWith('"')) {
        try {
          s = jsonDecode(s) as String;
        } catch (_) {}
      }
      return s == 'null' ? '' : s;
    } catch (_) {
      return '';
    }
  }

  Future<void> _tryCapture({bool auto = false}) async {
    if (_busy || _done || !mounted) return;
    await _inject();
    final auth = await _jsString(_scanJs);
    if (auth.isEmpty) {
      if (!auto && mounted) {
        setState(() => _status =
            '还没捕获到授权：先在页面完成短信登录，等文件列表加载出来再点「完成登录」');
      }
      return;
    }
    setState(() {
      _busy = true;
      _status = '已捕获授权，正在验证…';
    });
    try {
      await CloudDrives.loginYidongWithAuth(auth);
      _done = true;
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _status = '授权验证失败：${'$e'.replaceFirst('Exception: ', '')}。'
              '等文件列表加载后点「完成登录」重试，或返回粘贴 Authorization';
        });
      }
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('登录移动云盘'),
        leading: TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        leadingWidth: 64,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新',
            onPressed: _busy
                ? null
                : () => _controller
                    .loadRequest(Uri.parse('https://yun.139.com/')),
          ),
          TextButton(
            onPressed: _busy ? null : () => _tryCapture(),
            child: const Text('完成登录'),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Row(children: [
              if (_busy) ...[
                const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 8),
              ],
              Expanded(
                  child: Text(_status,
                      style: Theme.of(context).textTheme.bodySmall)),
            ]),
          ),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}
