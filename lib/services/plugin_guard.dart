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

  /// 验证页实际用的 UA（平台原生形态，可能与插件请求 UA 不同）。
  /// cf_clearance 与它绑定，保存 cookie 时必须存这个，
  /// 后续 Dart 请求换成它才不会继续被拦。
  final String ua;

  /// 排队等弹窗期间同根域名已被前一个验证解决：不弹窗，
  /// 调用方静默重试原请求即可（旧实现排队几个弹几个，
  /// 是「重复人机验证」的来源之一）。
  final bool retrySilently;
  const GuardSolveResult(
      {this.cookie = '', this.fetched, this.ua = '', this.retrySilently = false});
}

/// 已保存的验证 cookie + 验证时用的 UA。cf_clearance 与 UA
/// 绑定，注入 cookie 时必须把请求 UA 换成验证时的 UA，
/// 否则站点照样拦、反复弹验证。
typedef GuardCookieInfo = ({String cookie, String ua});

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

  /// 探针模式（源批量检测）：不弹新域名/真人验证窗，
  /// 命中由调用方标「需授权/需验证」。计数式，支持并发检测。
  static int _probeDepth = 0;
  static bool get probing => _probeDepth > 0;
  static Future<T> probe<T>(Future<T> Function() fn) async {
    _probeDepth++;
    try {
      return await fn();
    } finally {
      _probeDepth--;
    }
  }

  /// 本次运行内拒绝过的域名（插件键|域名），不再重复弹。
  static final _deniedThisRun = <String>{};

  /// 本次运行内用户取消过验证的根域名（跨插件共享）：不再弹，
  /// 避免多个插件同域连环弹验证页。
  static final _verifySkippedThisRun = <String>{};

  /// 验证完成但重试仍被拦的根域名冷却截止时间：10 分钟内
  /// 不再弹（静默 WebView 通道仍会试），防无限循环。
  static final _verifyFailedUntil = <String, DateTime>{};

  /// 各根域名最近一次验证成功时间：排队弹窗复检用。
  static final _lastSolvedAt = <String, DateTime>{};

  /// 每插件最近一次验证弹窗时间：多镜像插件（如 17RIP 逐个
  /// 试 17rip.com/.net/17rib.com…）每个根域名都弹验证页会
  /// 连环弹窗拖死进程。60 秒内同一插件只弹一次，其余尝试
  /// 直接按被拦返回，插件自己试下一个镜像或报错。
  static final _lastPromptAt = <String, DateTime>{};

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
  static Map<String, GuardCookieInfo>? _cookieCache;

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
    if (probing) return false; // 检测不弹窗，标需授权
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
    // 插件声明了 cloudflare 权限且响应确来自 Cloudflare
    // （cf-ray / server: cloudflare）：纯 API 403 也按验证墙。
    // 没有 CF 痕迹的 403 多半是鉴权/防盗链，弹验证也解不了，
    // 旧实现无条件弹是重复验证的来源之一。
    if (!cloudflareDeclared) return false;
    return h.containsKey('cf-ray') ||
        (h['server'] ?? '').contains('cloudflare');
  }

  /// 已保存的验证 cookie（按域名存，跨插件同域共享）。
  /// 存储 v2：host -> {cookie, ua, ts}；旧版 host -> cookie
  /// 字符串自动迁移。保存时同时写精确 host 与根域名，
  /// 查询时 host 未命中回退根域名——CF 的 cookie 多挂在
  /// 根域名上，插件请求 www/api 子域时旧实现查不到。
  static Future<Map<String, GuardCookieInfo>> _loadCookies() async {
    var cache = _cookieCache;
    if (cache != null) return cache;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cookieKey);
      if (raw == null || raw.isEmpty) return _cookieCache = {};
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return _cookieCache = j.map((k, v) {
        if (v is Map) {
          return MapEntry(k,
              (cookie: '${v['cookie'] ?? ''}', ua: '${v['ua'] ?? ''}'));
        }
        return MapEntry(k, (cookie: '$v', ua: ''));
      });
    } catch (_) {
      return {};
    }
  }

  static Future<GuardCookieInfo?> cookieInfoFor(String host) async {
    final all = await _loadCookies();
    final h = host.toLowerCase();
    final hit = all[h] ?? all[rootDomain(h)];
    if (hit == null || hit.cookie.isEmpty) return null;
    return hit;
  }

  static Future<String> cookieFor(String host) async =>
      (await cookieInfoFor(host))?.cookie ?? '';

  static Future<void> _saveCookie(String host, String cookie,
      {String ua = ''}) async {
    if (cookie.trim().isEmpty) return;
    final all = Map<String, GuardCookieInfo>.from(await _loadCookies());
    final info = (cookie: cookie, ua: ua);
    all[host.toLowerCase()] = info;
    all[rootDomain(host)] = info;
    _cookieCache = all;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _cookieKey,
        jsonEncode(all.map((k, v) =>
            MapEntry(k, {'cookie': v.cookie, 'ua': v.ua}))));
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


  // ---------- 静默 WebView 通道 ----------
  // cf_clearance 是 HttpOnly，document.cookie 读不到；且它与
  // UA/IP/TLS 指纹绑定，Dart 侧带 cookie 重试经常仍被拦——
  // 旧实现于是每个后续请求都再弹一次验证，「始终无法完成」。
  // 修法：验证页的 WebView 不销毁，挂到 App 树里 1x1 隐藏
  // 保活（main.dart builder 里 PluginGuard.hiddenWebViews()），
  // 后续同根域名请求被拦时先静默走这个 WebView 同源 fetch
  // （浏览器自带全部 cookie），成功就不弹窗。验证一次，
  // 同域后续请求自动过。

  static final _sessions = <String, _VerifySession>{};

  /// 隐藏 WebView 挂载点（main.dart builder 调用）。
  static final sessionsNotifier = ValueNotifier<int>(0);

  static Widget hiddenWebViews() {
    return ValueListenableBuilder<int>(
      valueListenable: sessionsNotifier,
      builder: (_, __, ___) => Stack(
        children: [
          for (final sess in _sessions.values)
            Positioned(
              left: 0,
              top: 0,
              width: 1,
              height: 1,
              child: IgnorePointer(
                child: Opacity(
                  opacity: 0.01,
                  child: WebViewWidget(controller: sess.controller),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static void _registerSession(
      String host, WebViewController controller, String ua) {
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) return;
    final root = rootDomain(host);
    _sessions[root] = _VerifySession(controller, ua, host.toLowerCase());
    sessionsNotifier.value++;
  }

  static bool hasSession(String host) =>
      _sessions.containsKey(rootDomain(host));

  /// 静默同源 fetch：不弹窗。无会话/失败/仍是验证墙返回 null。
  static Future<GuardFetched?> silentFetch({
    required String url,
    required String method,
    required Map<String, String> headers,
    String body = '',
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final sess = _sessions[rootDomain(uri.host)];
    if (sess == null) return null;
    return sess.enqueue(() async {
      try {
        final current = await sess.controller.currentUrl();
        final curHost = Uri.tryParse(current ?? '')?.host.toLowerCase();
        if (curHost != uri.host.toLowerCase()) {
          // 切到目标 host 的根路径再 fetch，保证同源（CORS）。
          final loaded = Completer<void>();
          await sess.controller.setNavigationDelegate(NavigationDelegate(
            onPageFinished: (_) {
              if (!loaded.isCompleted) loaded.complete();
            },
            onWebResourceError: (_) {
              if (!loaded.isCompleted) loaded.complete();
            },
          ));
          await sess.controller
              .loadRequest(Uri.parse('${uri.scheme}://${uri.host}/'));
          await loaded.future
              .timeout(const Duration(seconds: 20), onTimeout: () {});
        }
        return await fetchInPage(sess.controller,
            url: url, method: method, headers: headers, body: body);
      } catch (_) {
        return null;
      }
    });
  }

  /// 在 WebView 内同源 fetch：浏览器自动带全部 cookie
  /// （含读不到的 HttpOnly cf_clearance）。
  static Future<GuardFetched?> fetchInPage(
    WebViewController controller, {
    required String url,
    required String method,
    required Map<String, String> headers,
    String body = '',
  }) async {
    final hdrs = Map<String, String>.from(headers)
      ..removeWhere((k, _) =>
          const {'cookie', 'host', 'content-length', 'referer'}
              .contains(k.toLowerCase()));
    final init = <String, dynamic>{
      'method': method.toUpperCase(),
      'headers': hdrs,
      'credentials': 'include',
      if (body.isNotEmpty &&
          method.toUpperCase() != 'GET' &&
          method.toUpperCase() != 'HEAD')
        'body': body,
    };
    await controller.runJavaScript("""
window.__sorceVerify = null;
fetch(${jsonEncode(url)}, ${jsonEncode(init)})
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
""");
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final str = await jsString(controller, 'window.__sorceVerify || ""');
      if (str.isEmpty) continue;
      final j = jsonDecode(str) as Map<String, dynamic>;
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

  static Future<String> jsString(
      WebViewController controller, String script) async {
    try {
      final r = await controller.runJavaScriptReturningResult(script);
      var str = '$r';
      if (str.length >= 2 && str.startsWith('"') && str.endsWith('"')) {
        try {
          str = jsonDecode(str) as String;
        } catch (_) {}
      }
      return str == 'null' ? '' : str;
    } catch (_) {
      return '';
    }
  }

  /// 验证重试仍被拦时调用：同根域名 10 分钟冷却，不再弹窗
  /// （静默通道照常试），防无限循环。
  static void markVerifyFailed(String host) {
    _verifyFailedUntil[rootDomain(host)] =
        DateTime.now().add(const Duration(minutes: 10));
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
    final root = rootDomain(host);
    if (_verifySkippedThisRun.contains(root)) return null;
    final failedUntil = _verifyFailedUntil[root];
    if (failedUntil != null && DateTime.now().isBefore(failedUntil)) {
      return null;
    }
    final budgetKey = ctx?.key ?? root;
    final lastPrompt = _lastPromptAt[budgetKey];
    if (lastPrompt != null &&
        DateTime.now().difference(lastPrompt) <
            const Duration(seconds: 60)) {
      return null;
    }
    _lastPromptAt[budgetKey] = DateTime.now();
    final queuedAt = DateTime.now();
    final result = await _prompt<GuardSolveResult?>(() async {
      // 排队期间同根域名刚验证成功：不重复弹窗，静默重试。
      final solvedAt = _lastSolvedAt[root];
      if (solvedAt != null && solvedAt.isAfter(queuedAt)) {
        return const GuardSolveResult(retrySilently: true);
      }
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
      _verifySkippedThisRun.add(root);
    } else if (!result.retrySilently) {
      _verifySkippedThisRun.remove(root);
      _lastSolvedAt[root] = DateTime.now();
      final headerUa = headers.entries
          .where((e) => e.key.toLowerCase() == 'user-agent')
          .map((e) => e.value)
          .firstOrNull;
      if (result.cookie.isNotEmpty) {
        await _saveCookie(host, result.cookie,
            ua: result.ua.isNotEmpty ? result.ua : (headerUa ?? ''));
      }
    }
    return result;
  }
}

class _VerifySession {
  final WebViewController controller;
  final String ua;
  String host;
  Future<void> _queue = Future.value();
  _VerifySession(this.controller, this.ua, this.host);

  Future<T> enqueue<T>(Future<T> Function() fn) {
    final run = _queue.then((_) => fn());
    _queue = run.then((_) {}, onError: (_) {});
    return run;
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
  bool _passed = false;
  bool _seenChallenge = false;
  Timer? _poll;
  DateTime? _challengeSince;
  DateTime? _lastAutoTry;
  DateTime? _stableSince;
  int _autoReloads = 0;
  bool _stuck = false;
  String _status = '完成页面上的验证，通过后会自动返回';

  String get _headerUa =>
      widget.headers.entries
          .where((e) => e.key.toLowerCase() == 'user-agent')
          .map((e) => e.value)
          .firstOrNull ??
      '';

  /// 验证页 UA 必须与 WebView 内核一致：iOS 是 WKWebView，
  /// 却套安卓 Chrome UA（js_bridge 默认头/插件自带）时，
  /// CF 挑战脚本查 navigator.platform/WebKit 特征与 UA
  /// 对不上，判定异常环境，页面无限转圈（7MMTV 实测）。
  /// iOS 一律用 Safari 形态，安卓保留安卓 Chrome 形态的
  /// 插件 UA、否则用 Chrome Mobile 形态。实际 UA 随结果
  /// 返回并与 cookie 一起存，后续请求换成它。
  String get _ua {
    if (Platform.isIOS) {
      return 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) '
          'Version/17.0 Mobile/15E148 Safari/604.1';
    }
    final h = _headerUa;
    if (h.contains('Android') && h.contains('Chrome')) return h;
    return 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/130.0.0.0 Mobile Safari/537.36';
  }

  @override
  void initState() {
    super.initState();
    _controller = WebViewController();
    _setup();
    // 自动检测验证通过：旧实现靠用户点「完成验证」，点早了
    // cookie 还没种下就返回，后续请求继续被拦、反复弹窗。
    _poll = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!_busy && !_passed) _checkPassed();
    });
  }

  Future<void> _setup() async {
    // 配置必须全部 await 完再 loadRequest：旧实现 setUserAgent
    // 没等完成就加载，首个请求可能带着默认 UA 出去、挑战
    // 中途 UA 又变，CF 直接卡住转圈。
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.setUserAgent(_ua);
    await _controller.setBackgroundColor(Colors.white);
    await _controller.enableZoom(false);
    await _controller.setNavigationDelegate(NavigationDelegate(
      // 挑战脚本/iframe 在 challenges.cloudflare.com 与
      // 本站 /cdn-cgi/challenge-platform/ 下，一律放行；
      // 只拦非 http(s) 的外部 scheme 跳转。
      onNavigationRequest: (req) {
        final scheme = Uri.tryParse(req.url)?.scheme ?? '';
        return const {'http', 'https', 'about', 'data', 'blob'}
                .contains(scheme)
            ? NavigationDecision.navigate
            : NavigationDecision.prevent;
      },
      onPageFinished: (_) => _checkPassed(),
      onWebResourceError: (e) {
        // 主框架加载失败（断网/节点不通）明确提示，不干转圈。
        if (e.isForMainFrame == true && mounted && !_passed) {
          setState(() => _status =
              '验证页加载失败：${e.description}。检查网络/代理节点后点右上刷新重试');
        }
      },
    ));
    if (!mounted) return;
    await _controller.loadRequest(Uri.parse(widget.url),
        headers: const {'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8'});
  }

  /// 手动/自动刷新：改加载站点根路径（CF 挑战在根路径
  /// 最规范，API 路径的挑战页偶发转圈），通过后仍 fetch
  /// 原请求。cookie 不清——清了已种下的 clearance 也没了。
  Future<void> _reload({bool auto = false}) async {
    final uri = Uri.tryParse(widget.url);
    if (uri == null) return;
    _challengeSince = null;
    _stableSince = null;
    _seenChallenge = false;
    if (mounted) {
      setState(() {
        _stuck = false;
        _status = auto ? '验证卡住，已自动刷新重试…' : '正在刷新验证页…';
      });
    }
    await _controller.loadRequest(
        Uri.parse('${uri.scheme}://${uri.host}/'),
        headers: const {'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8'});
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  /// 页面是否已脱离验证墙：标题/正文不再带挑战特征，
  /// 或已出现 cf_clearance（部分站点非 HttpOnly 时可见）。
  Future<void> _checkPassed() async {
    if (_busy || _passed || !mounted) return;
    final probe = await PluginGuard.jsString(_controller, r'''
(function(){
  var t = (document.title || '').toLowerCase();
  var b = (document.body ? document.body.innerText.slice(0, 2000) : '')
      .toLowerCase();
  var c = document.cookie || '';
  var challenge = /just a moment|attention required|verify you are human|checking your browser|真人验证|安全验证|人机验证|正在验证您是否是真人|验证您是否是真人|为什么验证时间较长|请稍候/.test(t + ' ' + b)
      || !!document.querySelector('script[src*="challenge-platform"], iframe[src*="challenges.cloudflare.com"], .cf-turnstile, [name="cf-turnstile-response"]');
  return JSON.stringify({challenge: challenge,
      clearance: c.indexOf('cf_clearance=') >= 0,
      ready: document.readyState});
})()''');
    if (!mounted || probe.isEmpty) return;
    try {
      final j = jsonDecode(probe) as Map<String, dynamic>;
      if (j['challenge'] == true && j['clearance'] != true) {
        _seenChallenge = true;
        _stableSince = null;
        _challengeSince ??= DateTime.now();
        final stuckFor = DateTime.now().difference(_challengeSince!);
        if (stuckFor > const Duration(seconds: 30) && _autoReloads < 1) {
          // 转圈 30 秒没过：自动刷新一次（根路径重走挑战），
          // 只刷一次防死循环，之后交给用户手动刷新/换节点。
          _autoReloads++;
          await _reload(auto: true);
        } else if (stuckFor > const Duration(seconds: 20) &&
            !_stuck &&
            mounted) {
          setState(() {
            _stuck = true;
            _status = '验证卡住超过 20 秒：多半是当前节点 IP 被 '
                'Cloudflare 标记。换个代理节点（或关代理）后点右上'
                '刷新；也可以稍等，挑战有时需要一分钟';
          });
        }
        return;
      }
      if (j['clearance'] == true ||
          (j['challenge'] == false && j['ready'] == 'complete')) {
        // 首次加载完成也可能误判（挑战页还没渲染）：要求先
        // 真见过挑战页再自动返回。旧实现没见过也在一轮后
        // 自动 _done，中文挑战页识别不到时每 2 秒 fetch 一次
        // 原请求，反过来干扰挑战完成。
        _stableSince ??= DateTime.now();
        final stable = DateTime.now().difference(_stableSince!) >=
            const Duration(seconds: 4);
        if (_seenChallenge || j['clearance'] == true || stable) {
          final last = _lastAutoTry;
          if (last != null &&
              DateTime.now().difference(last) <
                  const Duration(seconds: 15)) {
            return; // 刚试过仍被拦，等挑战状态变化再试
          }
          _lastAutoTry = DateTime.now();
          _passed = true;
          await _done(auto: true);
        } else if (mounted) {
          setState(() => _status = '页面已加载，完成验证后会自动返回');
        }
      }
    } catch (_) {}
  }

  Future<void> _done({bool auto = false, bool force = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '正在取验证结果并重试原请求…';
    });
    final cookie =
        await PluginGuard.jsString(_controller, 'document.cookie');
    GuardFetched? fetched;
    try {
      fetched = await PluginGuard.fetchInPage(_controller,
          url: widget.url,
          method: widget.method,
          headers: widget.headers,
          body: widget.body);
    } catch (_) {}
    if (!mounted) return;
    final stillChallenge = fetched != null &&
        PluginGuard.isChallenge(
          status: fetched.status,
          headers: fetched.headers,
          bodyText: utf8.decode(fetched.bytes, allowMalformed: true),
          cloudflareDeclared: true,
        );
    if (stillChallenge && !force) {
      // 还没真通过：留在验证页继续，别返回去让插件再弹一次。
      _challengeSince ??= DateTime.now();
      setState(() {
        _busy = false;
        _passed = false;
        _status = '验证还没通过，请完成页面上的验证（通过后自动返回）';
      });
      return;
    }
    // WebView 保活进静默通道：后续同域请求自动过，不再弹窗。
    final host = Uri.tryParse(widget.url)?.host ?? '';
    if (host.isNotEmpty) {
      PluginGuard._registerSession(host, _controller, _ua);
    }
    Navigator.pop(context,
        GuardSolveResult(cookie: cookie, fetched: fetched, ua: _ua));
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
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: '刷新验证页',
            onPressed: _busy ? null : () => _reload(),
          ),
          TextButton(
            onPressed: _busy ? null : () => _done(force: true),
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
