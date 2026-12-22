import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'cloud_drives.dart';

/// WebDAV + FTP/FTPS 真接入（资源库的自建服务器类条目）。
///
/// 凭据由调用方存本机并以 Map 传入，本文件不落盘、不写日志：
/// - WebDAV cred：{url, user, pass}。url 可带路径（如
///   https://nas.example.com:5006/dav），没写协议时公网域名按
///   https、局域网地址按 http 猜。认证用 HTTP Basic（坚果云、
///   群晖/威联通 WebDAV、AList、Nextcloud 应用密码均为 Basic）；
///   服务器只支持 Digest 时登录会明说，不假装成功。
/// - FTP cred：{host, port, user, pass, tls:'0'/'1'}。user 为空
///   按匿名登录。tls=1 时端口 21 走显式 FTPS（AUTH TLS 升级，
///   PBSZ 0 + PROT P，数据连接也加密），端口 990 走隐式 FTPS；
///   服务器不支持 AUTH TLS 或证书不受信任时明说原因。自签名
///   证书不放行（放行等于把密码交给中间人）。
///
/// WebDAV 播放是直链 + Authorization 头（播放器带头直连服务器，
/// 支持 Range 由服务器负责）。FTP 协议播放器普遍不支持，播放走
/// 本地 HTTP 代理：127.0.0.1 随机端口单例 HttpServer，URL 里
/// 只有随机令牌 + 文件名，凭据只留在内存映射里；代理支持
/// HEAD 与单段 Range（REST + RETR 流式转发，超界截断），
/// 每次请求新开一条 FTP 连接，播放器并行拉流互不影响。
///
/// 超时统一：连接 15 秒，单条命令/请求 20 秒。错误一律中文
/// Exception 并带真实原因（状态码、服务器回复、DNS/拒绝/超时）。
class DavFtp {
  static const _connectTimeout = Duration(seconds: 15);
  static const _ioTimeout = Duration(seconds: 20);
  static const _ua = 'Sorce/1.0 (WebDAV/FTP client)';

  // ==================== WebDAV ====================

  /// 规范化凭据：补协议、拆 url 里内嵌的 user:pass@、去尾斜杠
  /// 之外的多余空白。返回 (baseUri, user, pass)。
  static (Uri, String, String) _davCred(Map<String, String> cred) {
    var raw = (cred['url'] ?? '').trim();
    var user = (cred['user'] ?? '').trim();
    var pass = cred['pass'] ?? '';
    if (raw.isEmpty) throw Exception('先填 WebDAV 服务器地址');
    if (!raw.contains('://')) {
      // 没写协议：局域网/本机地址多半是 http，公网域名按 https。
      final hostPart = raw.split('/').first.split(':').first.toLowerCase();
      final local = hostPart == 'localhost' ||
          hostPart.endsWith('.local') ||
          RegExp(r'^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|127\.)')
              .hasMatch(hostPart);
      raw = '${local ? 'http' : 'https'}://$raw';
    }
    Uri uri;
    try {
      uri = Uri.parse(raw);
    } catch (_) {
      throw Exception('WebDAV 地址格式不对：${cred['url']}');
    }
    if (uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw Exception('WebDAV 地址格式不对，应形如 https://域名:端口/路径');
    }
    if (uri.userInfo.isNotEmpty) {
      final ui = uri.userInfo;
      final colon = ui.indexOf(':');
      if (user.isEmpty) {
        user = Uri.decodeComponent(
            colon < 0 ? ui : ui.substring(0, colon));
        if (pass.isEmpty && colon >= 0) {
          pass = Uri.decodeComponent(ui.substring(colon + 1));
        }
      }
      uri = uri.replace(userInfo: '');
    }
    // 去掉 query/fragment，路径保留（根目录就是这个路径）。
    // 不能用 replace(query:'')，那会留下尾巴 '?' 导致 404。
    uri = Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      pathSegments: uri.pathSegments,
    );
    return (uri, user, pass);
  }

  static Map<String, String> _davHeaders(String user, String pass) => {
        'User-Agent': _ua,
        if (user.isNotEmpty)
          'Authorization':
              'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
      };

  static String _netError(Object e, String host, String what) {
    if (e is TimeoutException) {
      return '$what超时（${_ioTimeout.inSeconds} 秒无响应），'
          '检查地址、端口和网络，或服务器太慢';
    }
    if (e is HandshakeException) {
      return '$what TLS 握手失败：证书不受信任或已过期，'
          '或该端口其实不是 https（$e）';
    }
    if (e is SocketException) {
      final m = e.message;
      if (m.contains('Failed host lookup') ||
          m.contains('Name or service not known') ||
          m.contains('nodename nor servname')) {
        return '$what DNS 解析失败：找不到主机 $host，检查域名拼写和网络';
      }
      if (m.contains('Connection refused')) {
        return '$what连接被拒绝：$host 端口不对或服务未开启';
      }
      if (m.contains('timed out') || m.contains('Connection timed out')) {
        return '$what连接超时：$host 无响应，检查地址、端口和防火墙';
      }
      if (m.contains('Network is unreachable') ||
          m.contains('No route to host')) {
        return '$what网络不可达：检查手机网络/代理设置';
      }
      return '$what网络失败：$m';
    }
    if (e is HttpException) return '$what HTTP 失败：${e.message}';
    return '$what失败：$e';
  }

  static String _davStatusError(int status, String? wwwAuth) {
    switch (status) {
      case 401:
        final a = (wwwAuth ?? '').toLowerCase();
        if (a.contains('digest') && !a.contains('basic')) {
          return 'WebDAV 服务器只支持 Digest 认证（HTTP 401），'
              '当前接入只支持 Basic：请在服务器侧开启 Basic 认证'
              '（NAS 的 WebDAV 设置里通常可切换），或改用应用密码';
        }
        return 'WebDAV 账号或密码错误（HTTP 401），'
            '检查用户名/密码；坚果云、Nextcloud 需用应用密码而非登录密码';
      case 403:
        return 'WebDAV 无权限访问（HTTP 403），'
            '检查该账号是否有此目录权限，或服务器拒绝了该路径';
      case 404:
        return 'WebDAV 路径不存在（HTTP 404），检查地址里的路径是否写对';
      case 405:
        return '该地址不支持 WebDAV（HTTP 405，PROPFIND 被拒），'
            '检查是否填成了普通网页地址，或服务器未开启 WebDAV';
      case 407:
        return 'WebDAV 需要代理认证（HTTP 407），检查网络代理设置';
      default:
        if (status >= 500) {
          return 'WebDAV 服务器错误（HTTP $status），稍后再试或检查服务器状态';
        }
        return 'WebDAV 请求失败（HTTP $status）';
    }
  }

  /// 发 PROPFIND 并手动跟随重定向（尾斜杠 301 等，方法不变；
  /// 跨主机重定向不再带 Authorization，避免凭据外泄）。
  /// 返回 (状态码, 响应体, 最终 Uri, WWW-Authenticate)。
  static Future<(int, String, Uri, String?)> _propfind(
      Uri uri, String user, String pass, int depth, String body) async {
    final client = HttpClient()
      ..connectionTimeout = _connectTimeout
      ..userAgent = _ua;
    try {
      var current = uri;
      for (var hop = 0; hop <= 5; hop++) {
        final req = await client
            .openUrl('PROPFIND', current)
            .timeout(_ioTimeout);
        req.followRedirects = false;
        req.headers.set('Depth', '$depth');
        req.headers.set('Content-Type', 'application/xml; charset=utf-8');
        final sameHost = current.host == uri.host;
        _davHeaders(sameHost ? user : '', pass)
            .forEach((k, v) => req.headers.set(k, v));
        final bodyBytes = utf8.encode(body);
        req.contentLength = bodyBytes.length;
        req.add(bodyBytes);
        final resp = await req.close().timeout(_ioTimeout);
        final bytes = await resp
            .timeout(_ioTimeout)
            .fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        final text = utf8.decode(bytes, allowMalformed: true);
        final loc = resp.headers.value('location');
        if (resp.statusCode >= 300 &&
            resp.statusCode < 400 &&
            loc != null &&
            loc.isNotEmpty) {
          if (hop == 5) {
            throw Exception('WebDAV 重定向次数过多，检查服务器地址');
          }
          current = current.resolve(loc);
          continue;
        }
        return (
          resp.statusCode,
          text,
          current,
          resp.headers.value('www-authenticate')
        );
      }
      throw Exception('WebDAV 重定向次数过多，检查服务器地址');
    } catch (e) {
      if (e is Exception && '$e'.contains('重定向')) rethrow;
      throw Exception(_netError(e, uri.host, 'WebDAV '));
    } finally {
      client.close(force: true);
    }
  }

  static String _propfindBody(List<String> props) =>
      '<?xml version="1.0" encoding="utf-8"?>'
      '<propfind xmlns="DAV:"><prop>'
      '${props.map((p) => '<$p/>').join()}'
      '</prop></propfind>';

  /// 验证登录：对根目录 PROPFIND Depth:1，必须拿到 207
  /// multistatus 才算成功（200 但非 multistatus 的多半是普通
  /// 网页，明说）。
  static Future<void> loginWebDav(Map<String, String> cred) async {
    final (base, user, pass) = _davCred(cred);
    final (status, body, _, wwwAuth) = await _propfind(
        base,
        user,
        pass,
        1,
        _propfindBody(
            ['displayname', 'getcontentlength', 'resourcetype']));
    if (status == 207) {
      if (!_isMultistatus(body)) {
        throw Exception('服务器返回了 207 但内容不是 WebDAV 列表，'
            '检查地址路径是否正确');
      }
      return;
    }
    if (status == 200 && _isMultistatus(body)) return; // 少数服务器
    throw Exception(_davStatusError(status, wwwAuth));
  }

  static bool _isMultistatus(String body) =>
      RegExp(r'<(?:[A-Za-z0-9_-]+:)?multistatus[\s>]',
              caseSensitive: false)
          .hasMatch(body);

  /// 列目录。parent='' 为根（cred url 的路径）；否则为上次
  /// 返回的 CloudFile.id（解码后的完整 href 路径）。
  static Future<List<CloudFile>> listWebDav(
      Map<String, String> cred, String parent) async {
    final (base, user, pass) = _davCred(cred);
    final uri = parent.isEmpty ? base : _davUriForPath(base, parent);
    final (status, body, finalUri, wwwAuth) = await _propfind(
        uri,
        user,
        pass,
        1,
        _propfindBody(
            ['displayname', 'getcontentlength', 'resourcetype']));
    if (status != 207 && !(status == 200 && _isMultistatus(body))) {
      throw Exception(_davStatusError(status, wwwAuth));
    }
    return _parseMultistatus(body, finalUri);
  }

  /// 由解码后的完整路径拼请求 Uri（逐段编码，中文/空格/# 等
  /// 都安全）。
  static Uri _davUriForPath(Uri base, String path) {
    final encoded =
        path.split('/').map(Uri.encodeComponent).join('/');
    return base.replace(path: encoded.startsWith('/') ? encoded : '/$encoded');
  }

  static String _xmlUnescape(String s) {
    var out = s
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'");
    out = out.replaceAllMapped(RegExp(r'&#(x[0-9a-fA-F]+|\d+);'), (m) {
      final g = m.group(1)!;
      final code = g.startsWith('x')
          ? int.tryParse(g.substring(1), radix: 16)
          : int.tryParse(g);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    return out.replaceAll('&amp;', '&');
  }

  /// 取某个标签的内层文本（任意命名空间前缀或无前缀），
  /// 自闭合/不存在返回 ''。
  static String _xmlTag(String block, String name) {
    final m = RegExp(
            '<(?:[A-Za-z0-9_-]+:)?$name(?:\\s[^>]*)?>(.*?)'
            '</(?:[A-Za-z0-9_-]+:)?$name\\s*>',
            caseSensitive: false,
            dotAll: true)
        .firstMatch(block);
    return m == null ? '' : _xmlUnescape(m.group(1)!.trim());
  }

  static String _decodePath(String p) {
    try {
      return Uri.decodeComponent(p);
    } catch (_) {
      return p;
    }
  }

  static String _normPath(String p) {
    var s = _decodePath(p);
    if (s.isEmpty) return '/';
    if (s.length > 1 && s.endsWith('/')) s = s.substring(0, s.length - 1);
    return s;
  }

  /// 手写解析 multistatus：response 块 → href/displayname/
  /// getcontentlength/resourcetype(collection)。href 可为完整
  /// URL 或路径、可百分号编码；跳过自身条目与 . / ..；
  /// 目录优先、名称排序。
  static List<CloudFile> _parseMultistatus(String body, Uri requestUri) {
    final selfPath = _normPath(requestUri.path);
    final out = <CloudFile>[];
    final respRe = RegExp(
        r'<(?:[A-Za-z0-9_-]+:)?response(?:\s[^>]*)?>(.*?)'
        r'</(?:[A-Za-z0-9_-]+:)?response\s*>',
        caseSensitive: false,
        dotAll: true);
    for (final m in respRe.allMatches(body)) {
      final block = m.group(1)!;
      final hrefRaw = _xmlTag(block, 'href');
      if (hrefRaw.isEmpty) continue;
      // href 可能是完整 URL、绝对路径或相对路径。
      String hrefPath;
      try {
        hrefPath = requestUri.resolve(hrefRaw).path;
      } catch (_) {
        hrefPath = hrefRaw;
      }
      final decoded = _decodePath(hrefPath);
      if (_normPath(hrefPath) == selfPath) continue; // 自身
      // 属性优先从 200 的 propstat 里取（404 的 propstat 里
      // 同名标签为空，会抢先匹配）。
      var props = block;
      final okStats = RegExp(
              r'<(?:[A-Za-z0-9_-]+:)?propstat(?:\s[^>]*)?>(.*?)'
              r'</(?:[A-Za-z0-9_-]+:)?propstat\s*>',
              caseSensitive: false,
              dotAll: true)
          .allMatches(block)
          .map((e) => e.group(1)!)
          .where((s) => _xmlTag(s, 'status').contains(' 200'))
          .toList();
      if (okStats.isNotEmpty) props = okStats.join();
      final resType = _xmlTag(props, 'resourcetype');
      final isDir = RegExp(r'<(?:[A-Za-z0-9_-]+:)?collection[\s/>]',
                  caseSensitive: false)
              .hasMatch(resType) ||
          hrefPath.endsWith('/');
      var name = _xmlTag(props, 'displayname');
      if (name.contains('/')) name = name.split('/').last;
      if (name.isEmpty) {
        final segs =
            decoded.split('/').where((s) => s.isNotEmpty).toList();
        name = segs.isEmpty ? decoded : segs.last;
      }
      if (name == '.' || name == '..' || name.isEmpty) continue;
      final size = int.tryParse(_xmlTag(props, 'getcontentlength')) ?? 0;
      out.add(CloudFile(decoded, name, isDir ? 0 : size, isDir));
    }
    return _sorted(out);
  }

  /// 播放直链 + Basic 认证头。f.id 为解码后的完整路径，
  /// 逐段重新编码拼回源站地址。
  static Future<CloudPlay> playWebDav(
      Map<String, String> cred, CloudFile f) async {
    final (base, user, pass) = _davCred(cred);
    if (f.isDir) throw Exception('这是文件夹，不能直接播放');
    final uri = (f.id.startsWith('http://') || f.id.startsWith('https://'))
        ? Uri.parse(f.id)
        : _davUriForPath(base, f.id);
    return CloudPlay(uri.toString(), _davHeaders(user, pass));
  }

  /// 容量：PROPFIND Depth:0 取 quota-used-bytes /
  /// quota-available-bytes（RFC 4331）。服务器不提供、或
  /// available 为负数（无限额）时返回 null，不编造。
  static Future<CloudQuota?> quotaWebDav(Map<String, String> cred) async {
    final (base, user, pass) = _davCred(cred);
    try {
      final (status, body, _, _) = await _propfind(
          base,
          user,
          pass,
          0,
          _propfindBody(['quota-available-bytes', 'quota-used-bytes']));
      if (status != 207 && status != 200) return null;
      final avail =
          int.tryParse(_xmlTag(body, 'quota-available-bytes'));
      final used = int.tryParse(_xmlTag(body, 'quota-used-bytes'));
      if (avail == null || used == null || avail < 0 || used < 0) {
        return null;
      }
      // 个别服务器回一个天文数字表示无限额，同样不展示。
      if (avail > 1 << 62) return null;
      return CloudQuota(used, used + avail);
    } catch (_) {
      return null;
    }
  }

  // ==================== FTP ====================

  /// 规范化 FTP 凭据：容忍 host 里带 ftp:// 前缀、路径、
  /// host:port 写法。返回 (host, port, user, pass, tls)。
  static (String, int, String, String, bool) _ftpCred(
      Map<String, String> cred) {
    var host = (cred['host'] ?? '').trim();
    var port = int.tryParse((cred['port'] ?? '').trim()) ?? 0;
    final user = (cred['user'] ?? '').trim();
    final pass = cred['pass'] ?? '';
    final tls = (cred['tls'] ?? '0').trim() == '1';
    if (host.isEmpty) throw Exception('先填 FTP 服务器地址');
    host = host.replaceFirst(
        RegExp(r'^(ftp|ftps)://', caseSensitive: false), '');
    host = host.split('/').first;
    // host:port（IPv6 字面量 [::1]:21 单独处理）
    if (host.startsWith('[')) {
      final close = host.indexOf(']');
      if (close > 0) {
        final rest = host.substring(close + 1);
        if (rest.startsWith(':') && port == 0) {
          port = int.tryParse(rest.substring(1)) ?? 0;
        }
        host = host.substring(1, close);
      }
    } else if (host.contains(':')) {
      final parts = host.split(':');
      if (parts.length == 2) {
        if (port == 0) port = int.tryParse(parts[1]) ?? 0;
        host = parts[0];
      }
    }
    if (host.isEmpty) throw Exception('FTP 服务器地址格式不对');
    if (port <= 0 || port > 65535) port = tls ? 21 : 21;
    return (host, port, user, pass, tls);
  }

  /// 验证登录：连控制端口、（TLS 升级）、USER/PASS、PWD。
  static Future<void> loginFtp(Map<String, String> cred) async {
    final conn = await _FtpConn.connect(cred);
    try {
      await conn.pwd();
    } finally {
      await conn.quit();
    }
  }

  /// 列目录。parent='' 为登录根目录；否则为完整路径（上次
  /// 返回的 CloudFile.id）。优先 MLSD（服务器 FEAT 声明
  /// MLST 时），否则 PASV/EPSV + LIST 解析 Unix/Windows 格式。
  static Future<List<CloudFile>> listFtp(
      Map<String, String> cred, String parent) async {
    final conn = await _FtpConn.connect(cred);
    try {
      if (parent.isNotEmpty) await conn.cwd(parent);
      final dir = await conn.pwd();
      final lines = await conn.listLines();
      final out = <CloudFile>[];
      for (final line in lines) {
        final f = _parseFtpLine(line, dir);
        if (f != null) out.add(f);
      }
      return _sorted(out);
    } finally {
      await conn.quit();
    }
  }

  /// FTP 无标准容量接口，返回 null（不编造）。
  static Future<CloudQuota?> quotaFtp(Map<String, String> cred) async =>
      null;

  static List<CloudFile> _sorted(List<CloudFile> l) {
    l.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    return l;
  }

  static String _joinPath(String dir, String name) =>
      dir.endsWith('/') ? '$dir$name' : '$dir/$name';

  /// 解析一行 MLSD / Unix LIST / Windows LIST。认不出返回
  /// null（跳过，不把垃圾行当文件）。
  static CloudFile? _parseFtpLine(String rawLine, String dir) {
    final line = rawLine.replaceAll('\r', '');
    if (line.trim().isEmpty) return null;

    // MLSD：Type=dir;Size=123;Modify=...; 名称
    if (line.contains('=') && line.contains('; ')) {
      final sp = line.indexOf('; ');
      final facts = line.substring(0, sp + 1);
      final name = line.substring(sp + 2);
      final map = <String, String>{};
      for (final fact in facts.split(';')) {
        final eq = fact.indexOf('=');
        if (eq > 0) {
          map[fact.substring(0, eq).trim().toLowerCase()] =
              fact.substring(eq + 1).trim();
        }
      }
      final type = (map['type'] ?? '').toLowerCase();
      if (type == 'cdir' || type == 'pdir') return null;
      if (name.isEmpty || name == '.' || name == '..') return null;
      final isDir = type == 'dir';
      final size = int.tryParse(map['size'] ?? '') ?? 0;
      return CloudFile(
          _joinPath(dir, name), name, isDir ? 0 : size, isDir);
    }

    // Unix：drwxr-xr-x 2 user group 4096 Jan  1  2024 名称 带 空格
    // 也有省略 user/group 的变体，大小取日期前最后一个数字组。
    var m = RegExp(
            r'^([bcdlps-])[rwxstST-]{9}[.+@]?\s+\d+\s+(?:\S+\s+){0,2}?'
            r'(\d+)\s+\w{3}\s+\d{1,2}\s+(?:\d{4}|\d{1,2}:\d{2})\s+(.+)$')
        .firstMatch(line);
    if (m != null) {
      final kind = m.group(1)!;
      var name = m.group(3)!;
      if (kind == 'l') {
        // 符号链接：名称 -> 目标，按文件处理（目标是目录时
        // 服务器多半也允许 CWD 进去，但 LIST 看不出来）。
        final arrow = name.indexOf(' -> ');
        if (arrow > 0) name = name.substring(0, arrow);
      }
      if (name == '.' || name == '..' || name.isEmpty) return null;
      final isDir = kind == 'd';
      final size = int.tryParse(m.group(2)!) ?? 0;
      return CloudFile(
          _joinPath(dir, name), name, isDir ? 0 : size, isDir);
    }

    // Windows IIS：01-01-24  01:00PM       <DIR>          名称
    //              01-01-24  01:00PM            12345 名称
    m = RegExp(
            r'^\d{2}-\d{2}-\d{2,4}\s+\d{1,2}:\d{2}(?:AM|PM)\s+'
            r'(<DIR>|\d+)\s+(.+)$',
            caseSensitive: false)
        .firstMatch(line);
    if (m != null) {
      final name = m.group(2)!;
      if (name == '.' || name == '..' || name.isEmpty) return null;
      final isDir = m.group(1)!.toUpperCase() == '<DIR>';
      final size = isDir ? 0 : (int.tryParse(m.group(1)!) ?? 0);
      return CloudFile(_joinPath(dir, name), name, size, isDir);
    }
    return null;
  }

  // ---------- FTP 本地 HTTP 代理（播放） ----------

  static HttpServer? _proxyServer;
  static final Map<String, _FtpProxyEntry> _proxyEntries = {};
  static final _rng = Random.secure();

  /// 返回本地代理直链 http://127.0.0.1:端口/令牌/文件名。
  /// 令牌随机 128 位，凭据只存在内存映射中、不进 URL；
  /// 代理单例复用，映射最多保留最近 64 个文件。
  static Future<CloudPlay> playFtp(
      Map<String, String> cred, CloudFile f) async {
    if (f.isDir) throw Exception('这是文件夹，不能直接播放');
    _ftpCred(cred); // 先校验地址格式，错了当场报
    _proxyServer ??= await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _proxyServer!;
    // 监听只挂一次（bind 后立刻 listen，之后复用同一 server）。
    if (!_proxyListening) {
      _proxyListening = true;
      server.listen(_handleProxy,
          onError: (_) {}, cancelOnError: false);
    }
    final token = List.generate(
            16, (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
    _proxyEntries[token] =
        _FtpProxyEntry(Map<String, String>.from(cred), f.id, f.size);
    while (_proxyEntries.length > 64) {
      _proxyEntries.remove(_proxyEntries.keys.first);
    }
    final url = 'http://127.0.0.1:${server.port}/$token/'
        '${Uri.encodeComponent(f.name)}';
    return CloudPlay(url, const {});
  }

  static bool _proxyListening = false;

  static String _contentType(String path) {
    final ext = path.split('.').last.toLowerCase();
    return switch (ext) {
      'mp4' || 'm4v' => 'video/mp4',
      'mkv' => 'video/x-matroska',
      'mov' => 'video/quicktime',
      'webm' => 'video/webm',
      'avi' => 'video/x-msvideo',
      'flv' => 'video/x-flv',
      'wmv' => 'video/x-ms-wmv',
      'ts' || 'm2ts' => 'video/mp2t',
      'mp3' => 'audio/mpeg',
      'flac' => 'audio/flac',
      'aac' || 'm4a' => 'audio/mp4',
      'ogg' => 'audio/ogg',
      'wav' => 'audio/wav',
      _ => 'application/octet-stream',
    };
  }

  static Future<void> _handleProxy(HttpRequest req) async {
    final resp = req.response;
    try {
      final segs = req.uri.pathSegments;
      final entry = segs.isEmpty ? null : _proxyEntries[segs.first];
      if (entry == null) {
        resp.statusCode = HttpStatus.notFound;
        resp.write('链接已失效，请重新打开文件');
        await resp.close();
        return;
      }
      if (req.method != 'GET' && req.method != 'HEAD') {
        resp.statusCode = HttpStatus.methodNotAllowed;
        await resp.close();
        return;
      }
      // 文件大小：列表带回来的优先，没有就 SIZE 问一次并缓存。
      var size = entry.size;
      if (size <= 0) {
        size = await _ftpSize(entry) ?? 0;
        if (size > 0) entry.size = size;
      }
      resp.headers.set('accept-ranges', 'bytes');
      resp.headers.contentType =
          ContentType.parse(_contentType(entry.path));

      // 解析单段 Range（多段只取第一段，播放器不用多段）。
      var start = 0;
      var end = size > 0 ? size - 1 : -1;
      var ranged = false;
      final rangeHeader = req.headers.value('range');
      if (rangeHeader != null && size > 0) {
        final m = RegExp(r'bytes=(\d*)-(\d*)')
            .firstMatch(rangeHeader.split(',').first);
        if (m != null && (m.group(1)!.isNotEmpty || m.group(2)!.isNotEmpty)) {
          if (m.group(1)!.isEmpty) {
            final suffix = int.parse(m.group(2)!);
            start = max(0, size - suffix);
          } else {
            start = int.parse(m.group(1)!);
            if (m.group(2)!.isNotEmpty) {
              end = min(int.parse(m.group(2)!), size - 1);
            }
          }
          ranged = true;
          if (start >= size || start > end) {
            resp.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            resp.headers.set('content-range', 'bytes */$size');
            await resp.close();
            return;
          }
        }
      }

      if (req.method == 'HEAD' || size == 0) {
        if (ranged) {
          resp.statusCode = HttpStatus.partialContent;
          resp.headers.set('content-range', 'bytes $start-$end/$size');
          resp.headers.contentLength = end - start + 1;
        } else if (size > 0) {
          resp.headers.contentLength = size;
        }
        await resp.close();
        return;
      }

      await _proxyStream(entry, resp, start, end, size, ranged);
    } catch (_) {
      // 头可能已发出，只能断开；播放器会重试/报错。
      try {
        await resp.close();
      } catch (_) {}
    }
  }

  static Future<int?> _ftpSize(_FtpProxyEntry entry) async {
    _FtpConn? conn;
    try {
      conn = await _FtpConn.connect(entry.cred);
      return await conn.size(entry.path);
    } catch (_) {
      return null;
    } finally {
      await conn?.quit();
    }
  }

  /// REST + RETR 流式转发。REST 被拒且 start>0 时退回整文件
  /// 200（头还没发，可以改）；转发到 end 即截断并断开数据
  /// 连接，不把整个文件拖完。客户端断开时同步断 FTP。
  static Future<void> _proxyStream(_FtpProxyEntry entry,
      HttpResponse resp, int start, int end, int size, bool ranged) async {
    final conn = await _FtpConn.connect(entry.cred);
    Socket? data;
    try {
      data = await conn.openData();
      var effStart = start;
      var effRanged = ranged;
      if (start > 0 && !await conn.rest(start)) {
        effStart = 0;
        effRanged = false;
        end = size - 1;
      }
      final (code, text) = await conn.cmd('RETR ${entry.path}');
      if (code != 150 && code != 125) {
        data.destroy();
        resp.statusCode = HttpStatus.badGateway;
        resp.write('FTP 取文件失败（$code $text）');
        await resp.close();
        return;
      }
      if (effRanged) {
        resp.statusCode = HttpStatus.partialContent;
        resp.headers
            .set('content-range', 'bytes $effStart-$end/$size');
        resp.headers.contentLength = end - effStart + 1;
      } else if (size > 0) {
        resp.headers.contentLength = size;
      }
      resp.bufferOutput = false;
      var remaining = size > 0 ? end - effStart + 1 : -1;
      await for (final chunk in data.timeout(_ioTimeout)) {
        var out = chunk;
        if (remaining >= 0) {
          if (chunk.length > remaining) {
            out = chunk.sublist(0, remaining);
          }
          remaining -= out.length;
        }
        resp.add(out);
        if (remaining == 0) break;
      }
      await resp.close();
      // 正常读完服务器会回 226；截断/断开时不等，直接关。
      if (remaining < 0 || remaining == 0) {
        try {
          await conn.readReply().timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
    } finally {
      data?.destroy();
      conn.destroy();
    }
  }
}

class _FtpProxyEntry {
  final Map<String, String> cred;
  final String path;
  int size;
  _FtpProxyEntry(this.cred, this.path, this.size);
}

/// FTP 控制连接：多行响应、EPSV/PASV、MLSD/LIST、AUTH TLS。
class _FtpConn {
  final String host;
  final int port;
  final bool tls;
  Socket _sock;
  StreamSubscription<String>? _sub;
  String _buf = '';
  final List<String> _lines = [];
  Completer<void>? _waiter;
  Object? _err;
  bool _closed = false;
  bool _protP = false;
  bool _mlsd = false;

  _FtpConn(this.host, this.port, this.tls, this._sock) {
    _listen();
  }

  void _listen() {
    _sub = _sock
        .cast<List<int>>()
        .transform(utf8.decoder)
        .listen((s) {
      _buf += s;
      var idx = _buf.indexOf('\n');
      while (idx >= 0) {
        var line = _buf.substring(0, idx);
        if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
        _lines.add(line);
        _buf = _buf.substring(idx + 1);
        idx = _buf.indexOf('\n');
      }
      _wake();
    }, onError: (Object e) {
      _err = e;
      _wake();
    }, onDone: () {
      _closed = true;
      _wake();
    });
  }

  void _wake() {
    final w = _waiter;
    _waiter = null;
    w?.complete();
  }

  Future<String> _nextLine() async {
    final deadline = DateTime.now().add(DavFtp._ioTimeout);
    while (true) {
      if (_lines.isNotEmpty) return _lines.removeAt(0);
      if (_err != null) {
        throw Exception(DavFtp._netError(_err!, host, 'FTP '));
      }
      if (_closed) throw Exception('FTP 服务器断开了连接');
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) {
        throw Exception('FTP 服务器超时无响应（'
            '${DavFtp._ioTimeout.inSeconds} 秒），检查网络或服务器状态');
      }
      _waiter ??= Completer<void>();
      await _waiter!.future.timeout(left, onTimeout: () {});
      _waiter = null;
    }
  }

  /// 读一条完整响应（处理 NNN- 多行）。返回 (代码, 全文)。
  Future<(int, String)> readReply() async {
    final first = await _nextLine();
    final m = RegExp(r'^(\d{3})([ -])(.*)$').firstMatch(first);
    if (m == null) {
      // 无代码行（个别服务器的欢迎语），当作 0 继续读下一条。
      return readReply();
    }
    final code = int.parse(m.group(1)!);
    if (m.group(2) == ' ') return (code, m.group(3)!);
    final parts = <String>[m.group(3)!];
    while (true) {
      final line = await _nextLine();
      if (line == '$code' || line.startsWith('$code ')) {
        parts.add(line.length > 4 ? line.substring(4) : '');
        break;
      }
      parts.add(line);
    }
    return (code, parts.join('\n'));
  }

  Future<(int, String)> cmd(String c) async {
    _sock.add(utf8.encode('$c\r\n'));
    await _sock.flush();
    return readReply();
  }

  static String _short(String s) {
    final t = s.replaceAll('\n', ' ').trim();
    return t.length > 160 ? '${t.substring(0, 160)}…' : t;
  }

  /// 连接 + 登录全流程。失败抛中文 Exception 带服务器回复。
  static Future<_FtpConn> connect(Map<String, String> cred) async {
    final (host, port, user, pass, tls) = DavFtp._ftpCred(cred);
    final implicitTls = tls && port == 990;
    Socket sock;
    try {
      if (implicitTls) {
        sock = await SecureSocket.connect(host, port,
            timeout: DavFtp._connectTimeout,
            onBadCertificate: (_) => false);
      } else {
        sock = await Socket.connect(host, port,
            timeout: DavFtp._connectTimeout);
      }
    } catch (e) {
      throw Exception(DavFtp._netError(e, host, 'FTP '));
    }
    final conn = _FtpConn(host, port, tls, sock);
    try {
      final (greet, greetText) = await conn.readReply();
      if (greet != 220) {
        throw Exception('FTP 服务器拒绝连接（$greet ${_short(greetText)}）');
      }
      if (tls && !implicitTls) {
        final (code, text) = await conn.cmd('AUTH TLS');
        if (code != 234) {
          throw Exception('FTP 服务器不支持 AUTH TLS 加密连接'
              '（$code ${_short(text)}）：请关掉「加密连接」用明文，'
              '或确认服务器开启了 FTPS');
        }
        await conn._upgradeTls();
      }
      if (tls) {
        await conn.cmd('PBSZ 0');
        final (code, text) = await conn.cmd('PROT P');
        if (code != 200) {
          throw Exception('FTP 服务器拒绝加密数据连接 PROT P'
              '（$code ${_short(text)}），无法安全传输');
        }
        conn._protP = true;
      }
      final loginUser = user.isEmpty ? 'anonymous' : user;
      var (code, text) = await conn.cmd('USER $loginUser');
      if (code == 331) {
        final loginPass =
            pass.isEmpty && user.isEmpty ? 'anonymous@' : pass;
        (code, text) = await conn.cmd('PASS $loginPass');
      }
      if (code == 530) {
        throw Exception('FTP 账号或密码错误（530 ${_short(text)}）');
      }
      if (code != 230) {
        throw Exception('FTP 登录失败（$code ${_short(text)}）');
      }
      // 尽力而为：UTF-8 文件名、二进制模式、MLSD 能力探测。
      try {
        await conn.cmd('OPTS UTF8 ON');
      } catch (_) {}
      await conn.cmd('TYPE I');
      try {
        final (fc, ft) = await conn.cmd('FEAT');
        if (fc == 211 && ft.toUpperCase().contains('MLST')) {
          conn._mlsd = true;
        }
      } catch (_) {}
      return conn;
    } catch (e) {
      conn.destroy();
      rethrow;
    }
  }

  Future<void> _upgradeTls() async {
    await _sub?.cancel();
    _sub = null;
    try {
      _sock = await SecureSocket.secure(_sock,
          host: host, onBadCertificate: (_) => false)
          .timeout(DavFtp._connectTimeout);
    } catch (e) {
      throw Exception('FTPS TLS 升级失败：证书不受信任或服务器'
          '加密配置有问题（${DavFtp._netError(e, host, '')}）');
    }
    _buf = '';
    _lines.clear();
    _closed = false;
    _err = null;
    _listen();
  }

  Future<String> pwd() async {
    final (code, text) = await cmd('PWD');
    if (code != 257) {
      throw Exception('FTP 获取当前目录失败（$code ${_short(text)}）');
    }
    final m = RegExp(r'"((?:[^"]|"")*)"').firstMatch(text);
    if (m == null) return '/';
    final p = m.group(1)!.replaceAll('""', '"');
    return p.isEmpty ? '/' : p;
  }

  Future<void> cwd(String path) async {
    final (code, text) = await cmd('CWD $path');
    if (code != 250) {
      throw Exception(code == 550
          ? 'FTP 目录不存在或无权限：$path（550 ${_short(text)}）'
          : 'FTP 切换目录失败（$code ${_short(text)}）');
    }
  }

  Future<int?> size(String path) async {
    try {
      final (code, text) = await cmd('SIZE $path');
      if (code != 213) return null;
      return int.tryParse(text.trim().split(' ').last);
    } catch (_) {
      return null;
    }
  }

  Future<bool> rest(int offset) async {
    final (code, _) = await cmd('REST $offset');
    return code == 350;
  }

  bool _isPrivateIp(String ip) =>
      RegExp(r'^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|127\.|0\.)')
          .hasMatch(ip);

  Future<Socket> _dataSocket(String dataHost, int dataPort) async {
    var sock = await Socket.connect(dataHost, dataPort,
            timeout: DavFtp._connectTimeout)
        .catchError((Object e) =>
            throw Exception(DavFtp._netError(e, host, 'FTP 数据连接')));
    if (_protP) {
      try {
        sock = await SecureSocket.secure(sock,
                host: host, onBadCertificate: (_) => false)
            .timeout(DavFtp._connectTimeout);
      } catch (e) {
        sock.destroy();
        throw Exception('FTPS 数据连接加密失败（服务器可能要求 '
            'TLS 会话复用，当前不支持）：${_short('$e')}');
      }
    }
    return sock;
  }

  /// 开数据连接：先 EPSV（229），不行退 PASV（227）。
  /// PASV 回内网地址而控制连接是公网时改用控制主机地址
  /// （NAT 后服务器的经典坑）。
  Future<Socket> openData() async {
    final (ec, et) = await cmd('EPSV');
    if (ec == 229) {
      final m = RegExp(r'\(\D{3}(\d+)\D\)').firstMatch(et);
      if (m != null) {
        try {
          return await _dataSocket(host, int.parse(m.group(1)!));
        } catch (_) {
          // EPSV 端口连不上再退 PASV 试一次。
        }
      }
    }
    final (pc, pt) = await cmd('PASV');
    if (pc != 227) {
      throw Exception('FTP 服务器拒绝被动模式 PASV'
          '（$pc ${_short(pt)}），无法传输数据');
    }
    final m =
        RegExp(r'\((\d+),(\d+),(\d+),(\d+),(\d+),(\d+)\)').firstMatch(pt);
    if (m == null) {
      throw Exception('FTP PASV 响应无法解析：${_short(pt)}');
    }
    var ip = '${m.group(1)}.${m.group(2)}.${m.group(3)}.${m.group(4)}';
    final dataPort =
        int.parse(m.group(5)!) * 256 + int.parse(m.group(6)!);
    if (_isPrivateIp(ip) && !_isPrivateIp(host)) ip = host;
    return _dataSocket(ip, dataPort);
  }

  /// MLSD 或 LIST 取原始行。
  Future<List<String>> listLines() async {
    final data = await openData();
    try {
      final verb = _mlsd ? 'MLSD' : 'LIST';
      var (code, text) = await cmd(verb);
      if (code == 550 && _mlsd) {
        // FEAT 说支持 MLST 但 MLSD 被拒，退回 LIST。
        _mlsd = false;
        data.destroy();
        return await listLines();
      }
      if (code != 150 && code != 125 && code != 226 && code != 250) {
        throw Exception('FTP 列目录失败（$code ${_short(text)}）');
      }
      final bytes = await data
          .timeout(DavFtp._ioTimeout)
          .fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      if (code == 150 || code == 125) {
        final (fc, ft) = await readReply();
        if (fc != 226 && fc != 250) {
          throw Exception('FTP 列目录未完成（$fc ${_short(ft)}）');
        }
      }
      return utf8
          .decode(bytes, allowMalformed: true)
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
    } finally {
      data.destroy();
    }
  }

  Future<void> quit() async {
    try {
      _sock.add(utf8.encode('QUIT\r\n'));
      await _sock.flush().timeout(const Duration(seconds: 2));
    } catch (_) {}
    destroy();
  }

  void destroy() {
    _sub?.cancel();
    _sock.destroy();
  }
}
