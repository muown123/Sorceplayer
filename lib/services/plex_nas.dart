import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'cloud_drives.dart';

/// Plex + 绿联云 + 飞牛影视接入服务层（未真机实测，无服务器样本）。
///
/// Plex（公开 API，已按文档实现，可测）：
/// - 服务器默认端口 32400，请求头 X-Plex-Token 鉴权，
///   Accept: application/json 返回 JSON（默认是 XML），
///   响应统一包在 MediaContainer 里。
/// - GET /library/sections 列媒体库分区（Directory[].key/title/type）；
///   GET /library/sections/{id}/all 列条目（Metadata[]，含
///   ratingKey/type/title/year，电影条目带 Media[].Part[].key）；
///   GET /library/metadata/{ratingKey} 取详情（含 Part），
///   GET /library/metadata/{ratingKey}/children 取季/集。
/// - 播放走 direct play：服务器地址 + Part.key（如
///   /library/parts/738/1767473373/file.mkv），带 X-Plex-Token 头，
///   不转码，解码交给 Sorce 播放器内核。
/// - PIN 登录：POST https://plex.tv/api/v2/pins（不带 strong，
///   得到 4 位 code）→ 用户在 https://plex.tv/link 输入 code →
///   GET https://plex.tv/api/v2/pins/{id} 轮询，授权后响应里
///   authToken 即 token。注意：PIN 拿到的 token 是 plex.tv 账号
///   token，对自有服务器可用；服务器地址仍需用户填写（局域网
///   IP:32400 或 plex.direct 地址），本层不做服务器发现。
/// 来源：https://support.plex.tv/articles/201638786-plex-media-server-url-commands
///       https://forums.plex.tv/t/authenticating-with-plex/609370
///
/// 绿联云 / 飞牛影视（影视海报墙是私有协议，只做 WebDAV 文件层）：
/// - 绿联影视中心「媒体服务器」是绿联私有接口（HTTPS 9443，
///   需在影视中心里建媒体库专用账号），目前只有 VidHub 完成
///   适配，没有公开协议文档，无法按公开资料实现海报墙接入；
///   飞牛影视（trim.media）同样无官方 API 文档，公开资料只有
///   逆向片段（POST /v/api/v1/login 取 token、
///   POST /v/api/v1/item/list，请求体与播放直链形态未公开），
///   不足以可靠实现，硬编只会假装成功。
/// - 两家都支持标准 WebDAV 文件共享（绿联 UGOS Pro 在应用中心
///   装 WebDAV Server，飞牛 fnOS 在系统设置→文件共享协议里开，
///   默认 HTTP 5005 / HTTPS 5006），这里按 WebDAV 实现
///   登录验证（PROPFIND Depth:0）、目录列表（PROPFIND Depth:1）
///   与播放直链（GET + Basic 鉴权头）。这是文件浏览，不是影视
///   中心的海报墙/刮削结果；cred['url'] 必须填 WebDAV 地址
///   （如 http://192.168.1.10:5005），填 NAS 管理页或绿联
///   9443 媒体服务器地址会真实报错并说明原因。
/// 来源：https://post.smzdm.com/p/ae6vg0m3/ （绿联 9443 私有接口）
///       https://juejin.cn/post/7521772773283577907 （飞牛逆向片段）
///       https://mangacapsule.com/zh/blog/webdav-smb-nas-manga-tutorial
///       （飞牛/绿联 WebDAV 5005/5006 开通方式）
///
/// 安全：token/密码只从 cred 传入、只发往用户填的服务器地址，
/// 不写日志、不落盘（落盘由上层负责）。
class PlexNas {
  static const _ua = 'Sorce/1.0';
  static const _timeout = Duration(seconds: 20);

  /// Plex 要求每个客户端有唯一 X-Plex-Client-Identifier；
  /// 本进程内生成一次复用（PIN 申请与轮询必须同标识）。
  static final String _clientId = () {
    final r = Random.secure();
    final hex = List.generate(
        16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    return 'sorce-$hex';
  }();

  // ================= 通用 =================

  /// 规范化服务器地址：补 http://、去尾部斜杠。空返回 ''。
  static String _base(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return '';
    if (!s.contains('://')) s = 'http://$s';
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  static int _num(Object? v) =>
      v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;

  static Map<String, dynamic> _map(Object? v) =>
      v is Map ? v.cast<String, dynamic>() : const {};

  static List<dynamic> _list(Object? v) => v is List ? v : const [];

  /// 网络类失败转中文真实报错（不带完整 URL，避免凭据进报错）。
  static Exception _netErr(String what, Object e) {
    final s = '$e';
    if (e is TimeoutException || s.contains('TimeoutException')) {
      return Exception('$what超时：检查服务器地址、端口和网络'
          '（手机与 NAS 是否同一局域网，或外网地址是否可达）');
    }
    if (s.contains('SocketException') ||
        s.contains('Connection refused') ||
        s.contains('Failed host lookup')) {
      return Exception('$what连不上：地址或端口不对，或服务没开'
          '（$s）');
    }
    if (s.contains('HandshakeException') || s.contains('CERTIFICATE')) {
      return Exception('$what证书校验失败：HTTPS 地址的证书不被信任，'
          '局域网可改用 HTTP 地址，或换有效证书的域名');
    }
    return Exception('$what失败：$s');
  }

  // ================= Plex =================

  static Map<String, String> _plexHeaders(String token) => {
        'Accept': 'application/json',
        'User-Agent': _ua,
        'X-Plex-Product': 'Sorce',
        'X-Plex-Version': '1.0',
        'X-Plex-Client-Identifier': _clientId,
        if (token.isNotEmpty) 'X-Plex-Token': token,
      };

  static (String, String) _plexCred(Map<String, String> cred) {
    final base = _base(cred['url'] ?? '');
    final token = (cred['token'] ?? '').trim();
    if (base.isEmpty) {
      throw Exception('先填 Plex 服务器地址（如 http://192.168.1.10:32400）');
    }
    if (token.isEmpty) {
      throw Exception('还没有 Plex token：先用 PIN 登录，或手动粘贴 token');
    }
    return (base, token);
  }

  /// GET Plex JSON，返回 MediaContainer。失败抛中文真实报错。
  static Future<Map<String, dynamic>> _plexGet(
      String base, String token, String path) async {
    http.Response resp;
    try {
      resp = await http
          .get(Uri.parse('$base$path'), headers: _plexHeaders(token))
          .timeout(_timeout);
    } catch (e) {
      throw _netErr('连接 Plex 服务器', e);
    }
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw Exception('Plex token 无效或已失效（HTTP ${resp.statusCode}），'
          '请重新 PIN 登录或换 token');
    }
    if (resp.statusCode != 200) {
      throw Exception('Plex 返回异常（HTTP ${resp.statusCode}）：'
          '确认地址是 Plex Media Server（默认端口 32400），不是网页管理页');
    }
    try {
      final j = jsonDecode(utf8.decode(resp.bodyBytes));
      final mc = _map(_map(j)['MediaContainer']);
      if (mc.isNotEmpty || j is Map) return mc;
    } catch (_) {}
    throw Exception('Plex 返回的不是预期数据：确认地址指向 '
        'Plex Media Server（默认端口 32400）');
  }

  /// 申请 PIN：返回 {id, code, url}，UI 显示 code 并引导用户
  /// 打开 url（plex.tv/link）输入。code 有效期约 15 分钟。
  static Future<Map<String, String>> plexPinStart() async {
    http.Response resp;
    try {
      resp = await http.post(
        Uri.parse('https://plex.tv/api/v2/pins'),
        headers: _plexHeaders(''),
        body: {
          'X-Plex-Product': 'Sorce',
          'X-Plex-Client-Identifier': _clientId,
        },
      ).timeout(_timeout);
    } catch (e) {
      throw _netErr('向 plex.tv 申请 PIN', e);
    }
    if (resp.statusCode != 200 && resp.statusCode != 201) {
      throw Exception('申请 Plex PIN 失败（HTTP ${resp.statusCode}），'
          '稍后重试，或改手动粘贴 token');
    }
    Map<String, dynamic> j;
    try {
      j = _map(jsonDecode(utf8.decode(resp.bodyBytes)));
    } catch (_) {
      throw Exception('plex.tv 返回异常，申请 PIN 失败，稍后重试');
    }
    final id = '${j['id'] ?? ''}';
    final code = '${j['code'] ?? ''}';
    if (id.isEmpty || code.isEmpty) {
      throw Exception('plex.tv 没返回 PIN，稍后重试，或改手动粘贴 token');
    }
    return {
      'id': id,
      'code': code,
      'url': 'https://plex.tv/link/?pin=$code',
    };
  }

  /// 轮询 PIN：用户已在 plex.tv/link 授权返回 token，
  /// 还没授权返回 null；PIN 过期抛中文报错。
  static Future<String?> plexPinPoll(String id) async {
    if (id.trim().isEmpty) throw Exception('PIN 已失效，请重新申请');
    http.Response resp;
    try {
      resp = await http
          .get(Uri.parse('https://plex.tv/api/v2/pins/${id.trim()}'),
              headers: _plexHeaders(''))
          .timeout(_timeout);
    } catch (e) {
      throw _netErr('查询 Plex PIN 状态', e);
    }
    if (resp.statusCode == 404) {
      throw Exception('PIN 已过期，请重新申请');
    }
    if (resp.statusCode != 200) {
      throw Exception('查询 Plex PIN 状态失败（HTTP ${resp.statusCode}）');
    }
    try {
      final j = _map(jsonDecode(utf8.decode(resp.bodyBytes)));
      final token = '${j['authToken'] ?? ''}';
      return token.isEmpty ? null : token;
    } catch (_) {
      throw Exception('plex.tv 返回异常，查询 PIN 状态失败');
    }
  }

  /// 验证 cred {url, token}：拉媒体库分区，成功才算登录。
  /// （/identity 不需要 token，证明不了 token 有效，故不用。）
  static Future<void> loginPlex(Map<String, String> cred) async {
    final (base, token) = _plexCred(cred);
    await _plexGet(base, token, '/library/sections');
  }

  /// 把一条 Metadata 转 CloudFile：剧集/季/艺人/专辑等容器
  /// 作目录（meta:<ratingKey>），电影/集/曲目取第一个 Part
  /// 作文件（part:<partKey>，extra=ratingKey）；条目没带 Part
  /// 时退为目录，点进去再取详情拿 Part。
  static CloudFile _plexItem(Map<String, dynamic> m) {
    final rk = '${m['ratingKey'] ?? ''}';
    final type = '${m['type'] ?? ''}';
    final title = '${m['title'] ?? ''}';
    final year = _num(m['year']);
    final label = year > 0 ? '$title ($year)' : title;
    const containerTypes = {'show', 'season', 'artist', 'album', 'collection'};
    if (containerTypes.contains(type)) {
      // 季的 title 形如「第 1 季」/Season 1，原样显示。
      return CloudFile('meta:$rk', type == 'season' ? title : label, 0, true,
          rk);
    }
    // 集：拼 SxxExx 前缀，列表里能看清集数。
    var name = label;
    if (type == 'episode') {
      final s = _num(m['parentIndex']);
      final e = _num(m['index']);
      final tag = 'S${s.toString().padLeft(2, '0')}'
          'E${e.toString().padLeft(2, '0')}';
      name = title.isEmpty ? tag : '$tag $title';
    }
    for (final media in _list(m['Media'])) {
      for (final part in _list(_map(media)['Part'])) {
        final p = _map(part);
        final key = '${p['key'] ?? ''}';
        if (key.isEmpty) continue;
        // 补扩展名（CloudFile 靠名字后缀判视频/音频）：
        // 优先 Part.file 的真实后缀，其次 Media.container。
        var ext = '';
        final file = '${p['file'] ?? ''}';
        final dot = file.lastIndexOf('.');
        if (dot > 0 && file.length - dot <= 6) {
          ext = file.substring(dot).toLowerCase();
        } else {
          final c = '${_map(media)['container'] ?? ''}';
          if (c.isNotEmpty) ext = '.$c';
        }
        return CloudFile(
            'part:$key', '$name$ext', _num(p['size']), false, rk);
      }
    }
    return CloudFile('meta:$rk', name, 0, true, rk);
  }

  /// parent='' 列分区；'section:<id>' 列条目；
  /// 'meta:<ratingKey>' 列季/集（无子项时取自身 Part）。
  static Future<List<CloudFile>> listPlex(
      Map<String, String> cred, String parent) async {
    final (base, token) = _plexCred(cred);
    if (parent.isEmpty) {
      final mc = await _plexGet(base, token, '/library/sections');
      return [
        for (final d in _list(mc['Directory']))
          CloudFile(
            'section:${_map(d)['key'] ?? ''}',
            '${_map(d)['title'] ?? ''}',
            0,
            true,
            '${_map(d)['type'] ?? ''}',
          ),
      ];
    }
    if (parent.startsWith('section:')) {
      final id = parent.substring('section:'.length);
      final out = <CloudFile>[];
      // 分页拉全（X-Plex-Container-Start/Size），上限防死循环。
      for (var start = 0; start < 20000; start += 1000) {
        final mc = await _plexGet(base, token,
            '/library/sections/$id/all'
            '?X-Plex-Container-Start=$start&X-Plex-Container-Size=1000');
        final items = _list(mc['Metadata']);
        out.addAll([for (final m in items) _plexItem(_map(m))]);
        final total = _num(mc['totalSize']);
        if (items.length < 1000 || (total > 0 && out.length >= total)) {
          break;
        }
      }
      return out;
    }
    if (parent.startsWith('meta:')) {
      final rk = parent.substring('meta:'.length);
      try {
        final mc =
            await _plexGet(base, token, '/library/metadata/$rk/children');
        final items = _list(mc['Metadata']);
        if (items.isNotEmpty) {
          return [for (final m in items) _plexItem(_map(m))];
        }
      } catch (e) {
        // 无子项的条目 children 可能 404，落到取自身 Part；
        // token/网络类错误不吞，直接抛。
        final s = '$e';
        if (!s.contains('HTTP 404')) rethrow;
      }
      final mc = await _plexGet(base, token, '/library/metadata/$rk');
      return [for (final m in _list(mc['Metadata'])) _plexItem(_map(m))];
    }
    throw Exception('Plex 目录标识不对（$parent），请返回上一级重试');
  }

  /// direct play：服务器地址 + Part.key，带 X-Plex-Token 头。
  /// f 是 meta: 目录时先取详情拿第一个 Part。
  static Future<CloudPlay> playPlex(
      Map<String, String> cred, CloudFile f) async {
    final (base, token) = _plexCred(cred);
    var partKey = '';
    if (f.id.startsWith('part:')) {
      partKey = f.id.substring('part:'.length);
    } else if (f.id.startsWith('meta:')) {
      final files = await listPlex(cred, f.id);
      for (final x in files) {
        if (x.id.startsWith('part:')) {
          partKey = x.id.substring('part:'.length);
          break;
        }
      }
    }
    if (partKey.isEmpty) {
      throw Exception('这个 Plex 条目没有可播放的文件（可能还没入库完成）');
    }
    final url = partKey.startsWith('http') ? partKey : '$base$partKey';
    return CloudPlay(url, {
      'User-Agent': _ua,
      'X-Plex-Token': token,
      'X-Plex-Client-Identifier': _clientId,
    });
  }

  /// Plex 无容量接口，不编造，返回 null。
  static Future<CloudQuota?> quotaPlex(Map<String, String> cred) async =>
      null;

  // ================= 绿联 / 飞牛（WebDAV 文件层） =================

  static (String, String, String) _davCred(
      Map<String, String> cred, String label) {
    final base = _base(cred['url'] ?? '');
    final user = (cred['user'] ?? '').trim();
    final pass = cred['pass'] ?? '';
    if (base.isEmpty) {
      throw Exception('先填$label WebDAV 地址'
          '（如 http://192.168.1.10:5005，不是 NAS 管理页地址）');
    }
    if (user.isEmpty) throw Exception('先填$label账号');
    return (base, user, pass);
  }

  static String _davHint(String label) => label == '绿联云'
      ? '绿联需先在应用中心安装并开启 WebDAV Server'
          '（默认 HTTP 5005 / HTTPS 5006），地址填 WebDAV 地址；'
          '影视中心的 9443 媒体服务器是绿联私有接口、'
          '没有公开协议，Sorce 接不了海报墙，只能走 WebDAV 文件'
      : '飞牛需先在系统设置→文件共享协议里开启 WebDAV'
          '（默认 HTTP 5005 / HTTPS 5006），地址填 WebDAV 地址；'
          '飞牛影视没有公开 API，Sorce 接不了海报墙，只能走 WebDAV 文件';

  static Map<String, String> _davHeaders(String user, String pass,
          {int? depth}) =>
      {
        'User-Agent': _ua,
        'Authorization':
            'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
        if (depth != null) 'Depth': '$depth',
        if (depth != null) 'Content-Type': 'application/xml; charset=utf-8',
      };

  /// 路径逐段编码（保留斜杠），供拼请求 URL。
  static String _encodePath(String path) => path
      .split('/')
      .map((s) => s.isEmpty ? s : Uri.encodeComponent(s))
      .join('/');

  /// 发 PROPFIND 并返回响应体文本。失败抛中文真实报错。
  static Future<String> _propfind(
      String label, String url, String user, String pass, int depth) async {
    final client = http.Client();
    http.Response resp;
    try {
      final req = http.Request('PROPFIND', Uri.parse(url))
        ..headers.addAll(_davHeaders(user, pass, depth: depth))
        ..body = '<?xml version="1.0" encoding="utf-8"?>'
            '<propfind xmlns="DAV:"><prop><displayname/>'
            '<getcontentlength/><resourcetype/></prop></propfind>';
      resp = await http.Response.fromStream(
              await client.send(req).timeout(_timeout))
          .timeout(_timeout);
    } catch (e) {
      throw _netErr('连接$label WebDAV', e);
    } finally {
      client.close();
    }
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw Exception('$label账号或密码不对，或该账号没有 WebDAV 权限'
          '（HTTP ${resp.statusCode}）。${_davHint(label)}');
    }
    if (resp.statusCode == 404 || resp.statusCode == 405) {
      throw Exception('这个地址不是 WebDAV 服务'
          '（HTTP ${resp.statusCode}）。${_davHint(label)}');
    }
    if (resp.statusCode != 207 && resp.statusCode != 200) {
      throw Exception('$label WebDAV 返回异常（HTTP ${resp.statusCode}）。'
          '${_davHint(label)}');
    }
    return utf8.decode(resp.bodyBytes, allowMalformed: true);
  }

  static String _xmlUnescape(String s) => s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&');

  /// 解析 PROPFIND 的 multistatus（命名空间前缀各家不一，
  /// 用不带前缀的正则匹配）。返回 (路径, 名字, 大小, 是否目录)。
  static List<(String, String, int, bool)> _parseDav(String xml) {
    final out = <(String, String, int, bool)>[];
    final respRe = RegExp(
        r'<(?:\w+:)?response[^>]*>(.*?)</(?:\w+:)?response>',
        dotAll: true,
        caseSensitive: false);
    String? tag(String block, String name) {
      final m = RegExp('<(?:\\w+:)?$name[^>]*>(.*?)</(?:\\w+:)?$name>',
              dotAll: true, caseSensitive: false)
          .firstMatch(block);
      return m == null ? null : _xmlUnescape(m.group(1)!.trim());
    }

    for (final m in respRe.allMatches(xml)) {
      final block = m.group(1)!;
      var href = tag(block, 'href') ?? '';
      if (href.isEmpty) continue;
      // href 可能是完整 URL，只留路径部分。
      if (href.contains('://')) {
        href = Uri.tryParse(href)?.path ?? href;
      }
      String path;
      try {
        path = Uri.decodeFull(href);
      } catch (_) {
        path = href;
      }
      if (!path.startsWith('/')) path = '/$path';
      final isDir = RegExp(r'<(?:\w+:)?collection\s*/>',
              caseSensitive: false)
          .hasMatch(block);
      var name = tag(block, 'displayname') ?? '';
      if (name.isEmpty) {
        final segs = path.split('/').where((s) => s.isNotEmpty).toList();
        name = segs.isEmpty ? '/' : segs.last;
      }
      out.add((path, name, _num(tag(block, 'getcontentlength')), isDir));
    }
    return out;
  }

  static Future<void> _davLogin(
      String label, Map<String, String> cred) async {
    final (base, user, pass) = _davCred(cred, label);
    await _propfind(label, '$base/', user, pass, 0);
  }

  /// parent='' 列 WebDAV 根目录；否则 parent 是目录路径
  /// （list 返回的 CloudFile.id）。
  static Future<List<CloudFile>> _davList(
      String label, Map<String, String> cred, String parent) async {
    final (base, user, pass) = _davCred(cred, label);
    final basePath = Uri.tryParse(base)?.path ?? '';
    var dir = parent.trim();
    if (dir.contains('://')) dir = Uri.tryParse(dir)?.path ?? '';
    if (dir.isEmpty) dir = basePath.isEmpty ? '/' : basePath;
    if (!dir.startsWith('/')) dir = '/$dir';
    final origin = base.substring(0, base.length - basePath.length);
    final xml = await _propfind(
        label, '$origin${_encodePath(dir)}', user, pass, 1);
    String norm(String p) =>
        p.length > 1 && p.endsWith('/') ? p.substring(0, p.length - 1) : p;
    final out = <CloudFile>[
      for (final (path, name, size, isDir) in _parseDav(xml))
        if (norm(path) != norm(dir))
          CloudFile(path, name, size, isDir),
    ];
    out.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    return out;
  }

  static Future<CloudPlay> _davPlay(
      String label, Map<String, String> cred, CloudFile f) async {
    final (base, user, pass) = _davCred(cred, label);
    if (f.isDir) throw Exception('这是目录，点进去选文件播放');
    final basePath = Uri.tryParse(base)?.path ?? '';
    final origin = base.substring(0, base.length - basePath.length);
    final path = f.id.contains('://')
        ? (Uri.tryParse(f.id)?.path ?? f.id)
        : f.id;
    final decoded = () {
      try {
        return Uri.decodeFull(path);
      } catch (_) {
        return path;
      }
    }();
    return CloudPlay('$origin${_encodePath(decoded)}', {
      'User-Agent': _ua,
      'Authorization': 'Basic ${base64Encode(utf8.encode('$user:$pass'))}',
    });
  }

  /// 绿联云：cred {url(WebDAV 地址), user, pass}，见文件头说明。
  static Future<void> loginUgreen(Map<String, String> cred) =>
      _davLogin('绿联云', cred);

  static Future<List<CloudFile>> listUgreen(
          Map<String, String> cred, String parent) =>
      _davList('绿联云', cred, parent);

  static Future<CloudPlay> playUgreen(
          Map<String, String> cred, CloudFile f) =>
      _davPlay('绿联云', cred, f);

  /// 飞牛：cred {url(WebDAV 地址), user, pass}，见文件头说明。
  static Future<void> loginFnos(Map<String, String> cred) =>
      _davLogin('飞牛', cred);

  static Future<List<CloudFile>> listFnos(
          Map<String, String> cred, String parent) =>
      _davList('飞牛', cred, parent);

  static Future<CloudPlay> playFnos(Map<String, String> cred, CloudFile f) =>
      _davPlay('飞牛', cred, f);
}
