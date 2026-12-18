import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// 插件运行时防护（对齐 i短剧）：
/// 1. 新域名允许提示：插件 manifest 声明了 permissions.http/media
///    域名清单时，请求未声明域名先弹窗
///    「允许 *.根域名（含子域名）/ 仅允许该域名 / 拒绝」，
///    允许的选择按插件持久化，之后不再弹。拒绝只记本次运行，
///    避免误点后插件永久不可用且无处撤销。
///    没有声明清单的源（Venera/MusicFree/Rex/Legado 等）不弹域名
///    提示——它们本来就没有声明体系，逐个域名弹窗只会堵死使用。
/// 2. 真人验证：响应是 403/429/503 且带 Cloudflare/验证码特征
///    （或插件声明 permissions.cloudflare 且状态码命中）时，弹
///    WebView 让用户完成验证，取 cookie 持久化后重试原请求；
///    同时在 WebView 内同源 fetch 一次原请求（HttpOnly 的
///    cf_clearance 读不到，但浏览器自己发请求会带上），拿到
///    正常响应就直接用它。Windows 无 webview_flutter 实现，
///    明确提示改用手机端验证或在源配置里手填 Cookie。
class PluginGuardContext {
  /// 插件唯一键（manifest 链接 / 插件 id / 源 id），授权按它存。
  final String key;
  final String name;

  /// manifest 声明的域名清单（可含 *. 前缀）。空 = 无声明体系。
  final List<String> declaredDomains;

  /// manifest permissions.cloudflare == true：该站预期有 CF 验证，
  /// 403/429/503 直接按真人验证处理，不必等特征词命中。
  final bool cloudflare;

  const PluginGuardContext({
    required this.key,
    required this.name,
    this.declaredDomains = const [],
    this.cloudflare = false,
  });
}

typedef GuardFetched = ({
  int status,
  Map<String, String> headers,
  List<int> bytes
});

class GuardSolveResult {
  final String cookie;
  final GuardFetched? fetched;
  const GuardSolveResult({this.cookie = '', this.fetched});
}

class PluginGuard {
  /// main.dart 把它挂到 MaterialApp，服务层才能弹窗。
  static final navigatorKey = GlobalKey<NavigatorState>();

  static const _allowedKey = 'plugin_allowed_domains';
  static const _cookieKey = 'plugin_verify_cookies';

  /// 弹窗串行队列：多个并发请求同时命中新域名/验证时逐个弹，
  /// 不叠一摞对话框。
  static Future<void> _promptQueue = Future.value();

  /// 正在等用户操作（域名弹窗/验证页）：JsBridge 超时计时据此暂停，
  /// 否则用户验证到一半插件先超时报错。
  static int _interacting = 0;
  static bool get isInteracting => _interacting > 0;

  /// 本次运行内拒绝过的域名（插件键|域名），不再重复弹。
  static final _deniedThisRun = <String>{};

  /// 本次运行内已弹过验证但用户取消/失败的域名，避免同一插件
  /// 连发请求时反复弹验证页。成功后清除。
  static final _verifySkippedThisRun = <String>{};

  static Future<T> _prompt<T>(Future<T> Function() fn) {
    final run = _promptQueue.then((_) async {
      _interacting++;
      try {
        return await fn();
      } finally {
        _interacting--;
      }
    });
    _promptQueue = run.then((_) {}, onError: (_) {});
    return run;
  }

  // ---------- 域名声明解析 ----------

  /// 从插件 manifest 提取声明域名：permissions.http/media、
  /// network.origins（HGhubX）、domains。capabilities 是功能名
  /// 列表（home/search…）不是域名，绝不能混进来。
  static List<String> domainsFromManifest(Map manifest) {
    final out = <String>{};
    void add(dynamic v) {
      if (v is String) {
        var s = v.trim().toLowerCase();
        if (s.isEmpty) return;
        final uri = Uri.tryParse(s);
        if (uri != null && uri.host.isNotEmpty) {
          out.add(uri.host);
          return;
        }
        s = s.replaceFirst(RegExp(r'^https?://'), '').split('/').first;
        if (s.contains('.')) out.add(s);
      } else if (v is List) {
        v.forEach(add);
      }
    }

    final perms = manifest['permissions'];
    if (perms is Map) {
      add(perms['http']);
      add(perms['media']);
    }
    final network = manifest['network'];
    if (network is Map) {
      add(network['origins']);
      add(network['publishOrigins']);
    }
    add(manifest['domains']);
    return out.toList()..sort();
  }

  static bool cloudflareFromManifest(Map manifest) {
    final perms = manifest['permissions'];
    return perms is Map && perms['cloudflare'] == true;
  }

  /// 域名是否命中声明/授权清单：*.example.com 命中子域名
  /// （不含 example.com 本身，i短剧清单里两者是分开声明的）；
  /// 裸域名只命中自身。
  static bool domainMatches(String host, Iterable<String> patterns) {
    final h = host.toLowerCase();
    for (final p in patterns) {
      final pat = p.trim().toLowerCase();
      if (pat.startsWith('*.')) {
        final suffix = pat.substring(1); // .example.com
        if (h.endsWith(suffix) && h.length > suffix.length) return true;
      } else if (h == pat) {
        return true;
      }
    }
    return false;
  }

  /// 根域名（近似 eTLD+1）：处理 com.cn/co.uk 等二级后缀。
  static String rootDomain(String host) {
    final parts = host.toLowerCase().split('.');
    if (parts.length <= 2) return host.toLowerCase();
    const secondLevel = {
      'com.cn', 'net.cn', 'org.cn', 'gov.cn', 'ac.cn', 'edu.cn',
      'co.uk', 'org.uk', 'com.tw', 'com.hk', 'co.jp', 'co.kr',
      'com.au', 'com.br', 'co.in',
    };
    final last2 = '${parts[parts.length - 2]}.${parts.last}';
    if (secondLevel.contains(last2) && parts.length >= 3) {
      return parts.sublist(parts.length - 3).join('.');
    }
    return last2;
  }

  // ---------- 授权持久化 ----------
  // 内存缓存：ensureDomain/cookieFor 在每个插件请求前都要查，
  // 旧实现每次读 prefs+JSON 解析，串行请求链上白白叠延迟。

  static Map<String, List<String>>? _allowedCache;
  static Map<String, String>? _cookieCache;

  static Future<Map<String, List<String>>> _loadAllowed() async {
    final hit = _allowedCache;
    if (hit != null) return hit;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_allowedKey);
      if (raw == null || raw.isEmpty) return _allowedCache = {};
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return _allowedCache = j.map((k, v) =>
          MapEntry(k, ((v as List?) ?? []).map((e) => '$e').toList()));
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveAllowed(String key, String pattern) async {
    final all = await _loadAllowed();
    final list = all.putIfAbsent(key, () => []);
    if (!list.contains(pattern)) list.add(pattern);
    _allowedCache = all;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_allowedKey, jsonEncode(all));
  }

  /// 请求前域名检查。返回 true 放行，false 拒绝（调用方抛错提示）。
  static Future<bool> ensureDomain(
      PluginGuardContext? ctx, Uri uri) async {
    if (ctx == null || ctx.declaredDomains.isEmpty) return true;
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return true;
    if (domainMatches(host, ctx.declaredDomains)) return true;
    final allowed = (await _loadAllowed())[ctx.key] ?? const [];
    if (domainMatches(host, allowed)) return true;
    if (_deniedThisRun.contains('${ctx.key}|$host')) return false;
    return _prompt(() async {
      // 排队期间可能已被前一个弹窗授权（同根域名一次放行多个子域）。
      final again = (await _loadAllowed())[ctx.key] ?? const [];
      if (domainMatches(host, again)) return true;
      final nav = navigatorKey.currentState;
      if (nav == null || !nav.mounted) return false;
      final root = rootDomain(host);
      final choice = await showDialog<String>(
        context: nav.context,
        barrierDismissible: false,
        builder: (dialogCtx) => AlertDialog(
          title: const Text('允许插件访问新域名？'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('插件「${ctx.name}」请求访问未声明的域名：\n$host\n\n'
                  '部分站点会定期更换域名或使用独立接口/图床域名，'
                  '确认信任后可加入该插件的域名权限。'),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => Navigator.pop(dialogCtx, 'wildcard'),
                child: Text('允许 *.$root（含子域名）'),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: () => Navigator.pop(dialogCtx, 'exact'),
                child: Text('仅允许 $host'),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, 'deny'),
                child: const Text('拒绝'),
              ),
            ],
          ),
        ),
      );
      switch (choice) {
        case 'wildcard':
          await _saveAllowed(ctx.key, '*.$root');
          // *.root 不含 root 本身，一并授权省得再弹一次。
          await _saveAllowed(ctx.key, root);
          return true;
        case 'exact':
          await _saveAllowed(ctx.key, host);
          return true;
        default:
          _deniedThisRun.add('${ctx.key}|$host');
          return false;
      }
    });
  }

  // ---------- 真人验证 ----------

  static bool isChallenge({
    required int status,
    required Map<String, String> headers,
    required String bodyText,
    bool cloudflareDeclared = false,
  }) {
    if (status != 403 && status != 429 && status != 503) return false;
    final h = headers.map((k, v) => MapEntry(k.toLowerCase(), v));
    if ((h['cf-mitigated'] ?? '').contains('challenge')) return true;
    final body = bodyText.length > 20000
        ? bodyText.substring(0, 20000).toLowerCase()
        : bodyText.toLowerCase();
    const markers = [
      'challenge-platform',
      '__cf_chl',
      'cf-challenge',
      'turnstile',
      'just a moment',
      'attention required',
      'verify you are human',
      'are you a robot',
      'hcaptcha',
      'recaptcha',
      'captcha',
      '真人验证',
      '安全验证',
      '人机验证',
      '请输入验证码',
    ];
    if (markers.any(body.contains)) return true;
    // 插件声明了 cloudflare 权限：403/429/503 基本就是验证墙，
    // 哪怕响应体没带特征词（纯 API 403）也弹验证。
    return cloudflareDeclared;
  }

  /// 已保存的验证 cookie（按域名存，跨插件同域共享）。
  static Future<String> cookieFor(String host) async {
    try {
      var cache = _cookieCache;
      if (cache == null) {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_cookieKey);
        cache = _cookieCache = (raw == null || raw.isEmpty)
            ? {}
            : (jsonDecode(raw) as Map<String, dynamic>)
                .map((k, v) => MapEntry(k, '$v'));
      }
      return cache[host.toLowerCase()] ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<void> _saveCookie(String host, String cookie) async {
    if (cookie.trim().isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    Map<String, dynamic> j = {};
    try {
      final raw = prefs.getString(_cookieKey);
      if (raw != null && raw.isNotEmpty) {
        j = jsonDecode(raw) as Map<String, dynamic>;
      }
    } catch (_) {}
    j[host.toLowerCase()] = cookie;
    _cookieCache = j.map((k, v) => MapEntry(k, '$v'));
    await prefs.setString(_cookieKey, jsonEncode(j));
  }

  /// 合并 Cookie 头：extra（验证 cookie）同名覆盖 existing。
  static String mergeCookie(String existing, String extra) {
    final map = <String, String>{};
    void parse(String s) {
      for (final part in s.split(';')) {
        final i = part.indexOf('=');
        if (i <= 0) continue;
        map[part.substring(0, i).trim()] = part.substring(i + 1).trim();
      }
    }

    parse(existing);
    parse(extra);
    return map.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// 弹 WebView 验证。用户完成并点「完成验证」后返回 cookie 与
  /// WebView 内同源 fetch 原请求的结果（可能为 null）；取消返回 null。
  static Future<GuardSolveResult?> solveChallenge({
    required PluginGuardContext? ctx,
    required String url,
    required String method,
    required Map<String, String> headers,
    String body = '',
  }) async {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return null;
    final skipKey = '${ctx?.key ?? ''}|$host';
    if (_verifySkippedThisRun.contains(skipKey)) return null;
    final result = await _prompt<GuardSolveResult?>(() async {
      final nav = navigatorKey.currentState;
      if (nav == null || !nav.mounted) return null;
      if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
        await showDialog<void>(
          context: nav.context,
          builder: (dialogCtx) => AlertDialog(
            title: const Text('需要真人验证'),
            content: Text('「${ctx?.name ?? '该源'}」访问 $host 被站点要求真人验证。\n\n'
                'Windows 版暂不支持内置验证页：请在手机端打开该源完成验证，'
                '或在源配置里手动填入浏览器里拿到的 Cookie 后重试。'),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(dialogCtx),
                child: const Text('知道了'),
              ),
            ],
          ),
        );
        return null;
      }
      return nav.push<GuardSolveResult>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => _VerifyPage(
            pluginName: ctx?.name ?? '插件',
            url: url,
            method: method,
            headers: headers,
            body: body,
          ),
        ),
      );
    });
    if (result == null) {
      _verifySkippedThisRun.add(skipKey);
    } else {
      _verifySkippedThisRun.remove(skipKey);
      if (result.cookie.isNotEmpty) await _saveCookie(host, result.cookie);
    }
    return result;
  }
}

/// 真人验证页：WebView 打开被拦的 URL，用户完成验证后点
/// 「完成验证」，取 document.cookie 并在页内同源 fetch 原请求。
class _VerifyPage extends StatefulWidget {
  final String pluginName;
  final String url;
  final String method;
  final Map<String, String> headers;
  final String body;
  const _VerifyPage({
    required this.pluginName,
    required this.url,
    required this.method,
    required this.headers,
    required this.body,
  });

  @override
  State<_VerifyPage> createState() => _VerifyPageState();
}

class _VerifyPageState extends State<_VerifyPage> {
  late final WebViewController _controller;
  bool _busy = false;
  String _status = '完成页面上的验证后，点右上角「完成验证」';

  @override
  void initState() {
    super.initState();
    final ua = widget.headers.entries
        .where((e) => e.key.toLowerCase() == 'user-agent')
        .map((e) => e.value)
        .firstOrNull;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onPageFinished: (_) {
          if (mounted) setState(() => _status = '页面已加载，完成验证后点「完成验证」');
        },
      ));
    if (ua != null && ua.isNotEmpty) _controller.setUserAgent(ua);
    _controller.loadRequest(Uri.parse(widget.url));
  }

  Future<String> _jsString(String script) async {
    try {
      final r = await _controller.runJavaScriptReturningResult(script);
      var s = '$r';
      // Android 返回带引号的 JSON 字符串，iOS 返回原值。
      if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
        try {
          s = jsonDecode(s) as String;
        } catch (_) {}
      }
      return s == 'null' ? '' : s;
    } catch (_) {
      return '';
    }
  }

  Future<void> _done() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '正在取验证结果并重试原请求…';
    });
    final cookie = await _jsString('document.cookie');
    GuardFetched? fetched;
    try {
      fetched = await _fetchInPage();
    } catch (_) {}
    if (!mounted) return;
    Navigator.pop(
        context, GuardSolveResult(cookie: cookie, fetched: fetched));
  }

  /// 在验证页内同源 fetch 原请求：浏览器自动带全部 cookie
  /// （含读不到的 HttpOnly cf_clearance）。跨源/CORS/超大响应
  /// 时返回 null，调用方改走 cookie 重试。
  Future<GuardFetched?> _fetchInPage() async {
    final headers = Map<String, String>.from(widget.headers)
      ..removeWhere((k, _) =>
          const {'cookie', 'host', 'content-length', 'referer'}
              .contains(k.toLowerCase()));
    final init = <String, dynamic>{
      'method': widget.method.toUpperCase(),
      'headers': headers,
      'credentials': 'include',
      if (widget.body.isNotEmpty &&
          widget.method.toUpperCase() != 'GET' &&
          widget.method.toUpperCase() != 'HEAD')
        'body': widget.body,
    };
    await _controller.runJavaScript('''
window.__sorceVerify = null;
fetch(${jsonEncode(widget.url)}, ${jsonEncode(init)})
  .then(function(r) {
    return r.arrayBuffer().then(function(buf) {
      if (buf.byteLength > 8 * 1024 * 1024) {
        window.__sorceVerify = JSON.stringify({error: 'too-large'});
        return;
      }
      var bytes = new Uint8Array(buf), bin = '';
      for (var i = 0; i < bytes.length; i += 32768) {
        bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 32768));
      }
      var hdrs = {};
      r.headers.forEach(function(v, k) { hdrs[k] = v; });
      window.__sorceVerify = JSON.stringify(
        {status: r.status, headers: hdrs, bodyB64: btoa(bin)});
    });
  })
  .catch(function(e) {
    window.__sorceVerify = JSON.stringify({error: String(e)});
  });
''');
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final s = await _jsString('window.__sorceVerify || ""');
      if (s.isEmpty) continue;
      final j = jsonDecode(s) as Map<String, dynamic>;
      if (j['error'] != null) return null;
      return (
        status: (j['status'] as num).toInt(),
        headers: ((j['headers'] as Map?) ?? {})
            .map((k, v) => MapEntry('$k'.toLowerCase(), '$v')),
        bytes: base64Decode('${j['bodyB64'] ?? ''}'),
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('真人验证 · ${widget.pluginName}'),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: _busy ? null : () => Navigator.pop(context),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : _done,
            child: const Text('完成验证'),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Row(
              children: [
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
              ],
            ),
          ),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    );
  }
}
