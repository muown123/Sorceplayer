import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/cloud_drives.dart';

/// 天翼云盘网页登录：WebView 打开 cloud.189.cn 官方登录页，
/// 用户扫码/短信/账号登录后，自动抓取登录 Cookie 并验证保存，
/// 不用再手动复制（手动复制常只复制到 apm_* 统计项、漏掉登录项）。
///
/// 登录流程跨域（e.189.cn 下发 SSON/LT，cloud.189.cn 下发
/// COOKIE_LOGIN_USER/cookieUserSession），document.cookie 只能读
/// 当前域，所以轮询时把各域读到的 Cookie 合并累积；合并串里
/// 出现登录项后立刻用 CloudDrives.loginWithCookie 验证
/// （内部走 loginUrl 重定向链换云盘会话 + 拉根目录，成功才落盘）。
/// 若登录项是 HttpOnly，document.cookie 读不到，那时明示并保留
/// 返回粘贴 Cookie 的兜底，不假装登录成功。
class TianyiWebLoginPage extends StatefulWidget {
  const TianyiWebLoginPage({super.key});
  @override
  State<TianyiWebLoginPage> createState() => _TianyiWebLoginPageState();
}

class _TianyiWebLoginPageState extends State<TianyiWebLoginPage> {
  late final WebViewController _controller;
  Timer? _poll;
  bool _busy = false;
  bool _done = false;
  bool _mintTried = false;
  String _status = '在官方页面登录（扫码/短信/账号均可），登录后自动返回';
  final Map<String, String> _jar = {};
  String _failedSig = '';

  static const _loginItems = [
    'COOKIE_LOGIN_USER',
    'SSON',
    'cookieUserSession',
  ];

  // 桌面版登录页固定宽约1280，手机上右侧登录框溢出屏幕。
  // 注入 viewport 按页面实际宽度缩放适配整页（可双指放大点选），
  // 保留桌面UA保证扫码/短信登录流程不变。
  static const _fitJs = r'''
(function(){
  try {
    var w = Math.max(document.documentElement.scrollWidth||0,
                     document.body ? document.body.scrollWidth||0 : 0, 1024);
    var m = document.querySelector('meta[name="viewport"]');
    if (!m) { m = document.createElement('meta'); m.name='viewport';
              document.head.appendChild(m); }
    m.content = 'width=' + w + ', user-scalable=yes';
  } catch(e) {}
  return "ok";
})()''';

  static const _readJs = r'''
(function(){
  return JSON.stringify({href: location.href, cookie: document.cookie || ""});
})()''';

  // 已在 cloud.189.cn 但没读到登录项时，在页内带凭据走一遍
  // loginUrl 重定向链，让服务器把云盘会话 Cookie 下发到
  // WebView 的 Cookie 仓，再读一次 document.cookie。
  static const _mintJs = r'''
(function(){
  try {
    var u = "https://cloud.189.cn/api/portal/loginUrl.action"
      + "?redirectURL=" + encodeURIComponent(
          "https://cloud.189.cn/web/redirect.html?returnURL=/main.action")
      + "&defaultSaveName=3&defaultSaveNameCheck=uncheck";
    fetch(u, {credentials: "include", mode: "no-cors"})
      .then(function(){}, function(){});
  } catch(e) {}
  return "ok";
})()''';

  @override
  void initState() {
    super.initState();
    _controller = WebViewController();
    _setup();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!_busy && !_done) _tryCapture(auto: true);
    });
  }

  Future<void> _setup() async {
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.setUserAgent(
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/147.0.0.0 Safari/537.36');
    await _controller.enableZoom(true);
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
        await _jsString(_fitJs);
        // 登录框/二维码异步渲染后再适配一次
        Future.delayed(const Duration(milliseconds: 800),
            () => _jsString(_fitJs));
        if (!_busy && !_done) _tryCapture(auto: true);
      },
      onUrlChange: (_) => _jsString(_fitJs),
      onWebResourceError: (e) {
        if (e.isForMainFrame == true && mounted && !_done) {
          setState(() => _status =
              '登录页加载失败：${e.description}。检查网络后点右上刷新');
        }
      },
    ));
    if (!mounted) return;
    await _controller.loadRequest(Uri.parse('https://cloud.189.cn/'),
        headers: const {'Accept-Language': 'zh-CN,zh;q=0.9'});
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

  /// 读当前页 Cookie 并合并进累积仓，返回当前页地址。
  Future<String> _harvest() async {
    final raw = await _jsString(_readJs);
    if (raw.isEmpty) return '';
    try {
      final j = (jsonDecode(raw) as Map).cast<String, dynamic>();
      final cookie = '${j['cookie'] ?? ''}';
      for (final part in cookie.split(';')) {
        final p = part.trim();
        final eq = p.indexOf('=');
        if (eq <= 0) continue;
        final name = p.substring(0, eq).trim();
        final value = p.substring(eq + 1).trim();
        if (name.isNotEmpty && value.isNotEmpty) _jar[name] = value;
      }
      return '${j['href'] ?? ''}';
    } catch (_) {
      return '';
    }
  }

  bool get _hasLoginItem => _loginItems.any(_jar.containsKey);

  String get _merged =>
      _jar.entries.map((e) => '${e.key}=${e.value}').join('; ');

  Future<void> _tryCapture({bool auto = false}) async {
    if (_busy || _done || !mounted) return;
    final href = await _harvest();
    if (!_hasLoginItem) {
      // 已进云盘主站却读不到登录项：页内走一遍登录重定向链
      // 补下发云盘会话 Cookie，下一轮轮询再读。
      if (!_mintTried && href.contains('cloud.189.cn/web/')) {
        _mintTried = true;
        await _jsString(_mintJs);
      }
      if (!auto && mounted) {
        final names = _jar.keys.toList()..sort();
        setState(() => _status = names.isEmpty
            ? '还没抓到 Cookie：先在页面完成登录，等文件列表加载出来再点「完成登录」'
            : '已抓到 ${names.join('、')}，但没有登录项'
                '（COOKIE_LOGIN_USER/SSON/cookieUserSession）。'
                '确认已登录到文件列表页后再点「完成登录」；'
                '若仍没有，说明登录项是 HttpOnly 网页内读不到，'
                '请返回改粘贴 Cookie');
      }
      return;
    }
    final sig = _loginItems.map((n) => _jar[n] ?? '').join('|');
    if (auto && sig == _failedSig) return;
    setState(() {
      _busy = true;
      _status = '已抓到登录 Cookie，正在验证…';
    });
    try {
      await CloudDrives.loginWithCookie(CloudKind.tianyi, _merged);
      _done = true;
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      _failedSig = sig;
      if (mounted) {
        setState(() {
          _busy = false;
          _status = 'Cookie 验证失败：${'$e'.replaceFirst('Exception: ', '')}。'
              '等文件列表完全加载后点「完成登录」重试，或返回粘贴 Cookie';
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
        title: const Text('登录天翼云盘'),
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
                    .loadRequest(Uri.parse('https://cloud.189.cn/')),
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
