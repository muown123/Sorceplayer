import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'cloud_drives.dart';

/// OneDrive / Dropbox / Google Drive 官方 OAuth 只读接入服务层。
///
/// 与 cloud_drives.dart 里靠 Cookie/网页接口的网盘不同，这三家
/// 走官方 OAuth 2.0 授权码流程 + 官方 API，只申请最小只读权限：
/// - OneDrive（Microsoft Graph）：Files.Read.All + offline_access
/// - Dropbox：files.metadata.read + files.content.read
///   （token_access_type=offline 换 refresh_token）
/// - Google Drive：drive.readonly
///   （access_type=offline + prompt=consent 换 refresh_token）
///
/// 凭据由调用方（UI）保管，本层不落盘、不写日志、不硬编码任何
/// client_id/secret：clientId/clientSecret 是用户在各家开发者
/// 后台自建应用后填进来的，secret/refreshToken 只存本机。
/// cred 结构（全是字符串）：
/// {clientId, clientSecret, refreshToken, accessToken, expiresAtMs}
/// expiresAtMs 为 accessToken 到期的毫秒时间戳（未知时为空串，
/// 此时靠服务端 401 判断过期）。
///
/// 回调地址 redirectUri 由 UI 定并传入 authUrl/exchangeCode，
/// 两处必须与开发者后台登记的完全一致（逐字，包括尾部斜杠）。
/// 建议三家统一用 http://localhost:53682/ 本地回调（UI 在
/// WebView/浏览器里拦截该地址取 code，或本机起临时监听）；
/// sorce://oauth 这类自定义 scheme 在 Google Web 类型客户端
/// 上登记不了，不要用。
///
/// access 过期时本层不自动 refresh（刷新后的 cred 需要回存，
/// 本层没有存储权）：list/play/login 抛带「登录已过期」字样的
/// Exception，UI 据此调 refresh() 并把返回的新 cred 回存后重试，
/// refresh 也失败（refresh_token 失效）再引导重新授权登录。
class OAuthDrives {
  static const _timeout = Duration(seconds: 30);

  /// 分页上限：防接口异常时无限翻页。OneDrive 每页 200、
  /// Dropbox/Google 每页 1000，上限内最多约 1万~2万条，
  /// 超出部分截断（正常目录不会到这个量级）。
  static const _maxPagesOneDrive = 50;
  static const _maxPagesDropbox = 20;
  static const _maxPagesGDrive = 20;

  static String _kind(String kind) {
    final k = kind.trim().toLowerCase();
    switch (k) {
      case 'onedrive':
      case 'one-drive':
        return 'onedrive';
      case 'dropbox':
        return 'dropbox';
      case 'gdrive':
      case 'google-drive':
      case 'googledrive':
        return 'gdrive';
      default:
        throw Exception(
            '不支持的网盘类型「$kind」，只支持 onedrive/dropbox/gdrive');
    }
  }

  static String _label(String kind) => switch (kind) {
        'onedrive' => 'OneDrive',
        'dropbox' => 'Dropbox',
        _ => 'Google Drive',
      };

  static String _scope(String kind) => switch (kind) {
        'onedrive' => 'Files.Read.All offline_access',
        'dropbox' => 'files.metadata.read files.content.read',
        _ => 'https://www.googleapis.com/auth/drive.readonly',
      };

  static int _num(Object? v) =>
      v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;

  static Map<String, dynamic> _map(Object? v) =>
      v is Map ? v.cast<String, dynamic>() : const {};

  static List<CloudFile> _sorted(List<CloudFile> l) {
    l.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    return l;
  }

  static Exception _expired(String kind, [String detail = '']) =>
      Exception('${_label(kind)} 登录已过期，请刷新或重新登录'
          '${detail.isEmpty ? '' : '（$detail）'}');

  /// 取可用 accessToken：缺失或本地记录的到期时间已过，
  /// 直接抛「登录已过期」，不发注定失败的请求。
  static String _accessToken(String kind, Map<String, String> cred) {
    final token = (cred['accessToken'] ?? '').trim();
    if (token.isEmpty) {
      throw _expired(kind, '缺少 accessToken');
    }
    final expiresAtMs = int.tryParse((cred['expiresAtMs'] ?? '').trim()) ?? 0;
    if (expiresAtMs > 0 &&
        DateTime.now().millisecondsSinceEpoch >= expiresAtMs) {
      throw _expired(kind, 'accessToken 已到期');
    }
    return token;
  }

  static Map<String, String> _authHeaders(String token, {bool json = false}) =>
      {
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
        if (json) 'Content-Type': 'application/json',
      };

  static Future<http.Response> _send(
      String kind, String action, Future<http.Response> Function() run) async {
    try {
      return await run().timeout(_timeout);
    } on TimeoutException {
      throw Exception(
          '${_label(kind)} $action超时（${_timeout.inSeconds} 秒），请检查网络后重试');
    } on http.ClientException catch (e) {
      throw Exception('${_label(kind)} $action网络请求失败：${e.message}');
    }
  }

  static Map<String, dynamic> _decode(http.Response resp) {
    try {
      final v = jsonDecode(utf8.decode(resp.bodyBytes));
      if (v is Map) return v.cast<String, dynamic>();
    } catch (_) {}
    return const {};
  }

  /// 从各家错误响应里提取真实原因（不编造、不吞掉）：
  /// Graph {error:{code,message}}、Dropbox {error_summary}、
  /// Google {error:{message,status}}、令牌接口 {error,error_description}。
  static String _errorDetail(Map<String, dynamic> j) {
    final summary = '${j['error_summary'] ?? ''}'.trim();
    if (summary.isNotEmpty) return summary;
    final err = j['error'];
    if (err is Map) {
      final m = err.cast<String, dynamic>();
      final code = '${m['code'] ?? m['status'] ?? ''}'.trim();
      final message = '${m['message'] ?? ''}'.trim();
      if (message.isNotEmpty) {
        return code.isEmpty ? message : '$code: $message';
      }
      final tag = '${m['.tag'] ?? ''}'.trim();
      if (tag.isNotEmpty) return tag;
    }
    if (err is String && err.trim().isNotEmpty) {
      final desc = '${j['error_description'] ?? ''}'.trim();
      return desc.isEmpty ? err.trim() : '${err.trim()}: $desc';
    }
    final message = '${j['message'] ?? ''}'.trim();
    return message;
  }

  /// 业务接口统一出口：2xx 返回 JSON；401 转「登录已过期」；
  /// 其余状态带 HTTP 码 + 服务端真实原因抛出。
  static Map<String, dynamic> _ensureOk(
      String kind, http.Response resp, String action) {
    final j = _decode(resp);
    if (resp.statusCode >= 200 && resp.statusCode < 300) return j;
    final detail = _errorDetail(j);
    if (resp.statusCode == 401) {
      throw _expired(
          kind, 'HTTP 401${detail.isEmpty ? '' : '，$detail'}');
    }
    throw Exception('${_label(kind)} $action失败（HTTP ${resp.statusCode}'
        '${detail.isEmpty ? '' : '，$detail'}）');
  }

  // ================= 授权与令牌 =================

  /// 生成官方授权页地址，UI 用 WebView/浏览器打开并拦截
  /// redirectUri 回调取 code。state 防 CSRF 由 UI 自行在
  /// 返回的地址后追加 &state= 并在回调时核对（本层不生成，
  /// 生成了 UI 也无从核对）。
  static String authUrl(String kind, String clientId, String redirectUri) {
    final k = _kind(kind);
    if (clientId.trim().isEmpty) {
      throw Exception('先填 ${_label(k)} 应用的 clientId（App key）');
    }
    if (redirectUri.trim().isEmpty) {
      throw Exception('缺少回调地址 redirectUri');
    }
    final common = {
      'client_id': clientId.trim(),
      'response_type': 'code',
      'redirect_uri': redirectUri.trim(),
      'scope': _scope(k),
    };
    final uri = switch (k) {
      'onedrive' => Uri.https(
          'login.microsoftonline.com',
          '/common/oauth2/v2.0/authorize',
          {...common, 'response_mode': 'query'}),
      'dropbox' => Uri.https('www.dropbox.com', '/oauth2/authorize',
          {...common, 'token_access_type': 'offline'}),
      _ => Uri.https('accounts.google.com', '/o/oauth2/v2/auth',
          {...common, 'access_type': 'offline', 'prompt': 'consent'}),
    };
    return uri.toString();
  }

  static String _tokenUrl(String kind) => switch (kind) {
        'onedrive' =>
          'https://login.microsoftonline.com/common/oauth2/v2.0/token',
        'dropbox' => 'https://api.dropboxapi.com/oauth2/token',
        _ => 'https://oauth2.googleapis.com/token',
      };

  /// 校验 clientId/secret。OneDrive 若在后台建的是
  /// 「移动和桌面应用」公共客户端则没有 secret，允许为空；
  /// Dropbox/Google 的 Web 类型客户端必须带 secret。
  static (String, String) _client(String kind, Map<String, String> cred) {
    final id = (cred['clientId'] ?? '').trim();
    final secret = (cred['clientSecret'] ?? '').trim();
    if (id.isEmpty) {
      throw Exception('先填 ${_label(kind)} 应用的 clientId（App key）');
    }
    if (secret.isEmpty && kind != 'onedrive') {
      throw Exception(
          '先填 ${_label(kind)} 应用的 clientSecret（App secret）');
    }
    return (id, secret);
  }

  static String _tokenHint(String errorCode) {
    if (errorCode.contains('redirect_uri_mismatch') ||
        errorCode.contains('redirect_uri')) {
      return '多半是回调地址与开发者后台登记的不一致（逐字核对，含尾部斜杠）';
    }
    if (errorCode.contains('invalid_client')) {
      return '多半是 clientId/clientSecret 填错，或 secret 已过期/被重置';
    }
    if (errorCode.contains('invalid_scope')) {
      return '多半是开发者后台没开齐所需只读权限（Dropbox 开完要点 Submit）';
    }
    return '';
  }

  static Future<Map<String, dynamic>> _tokenRequest(
      String kind, Map<String, String> form, String action) async {
    final resp = await _send(
        kind,
        action,
        () => http.post(Uri.parse(_tokenUrl(kind)),
            headers: const {
              'Content-Type': 'application/x-www-form-urlencoded',
              'Accept': 'application/json',
            },
            body: form));
    final j = _decode(resp);
    if (resp.statusCode >= 200 && resp.statusCode < 300) return j;
    final detail = _errorDetail(j);
    final errorCode = '${j['error'] is String ? j['error'] : ''}';
    final hint = _tokenHint('$errorCode $detail');
    // refresh_token 失效/被撤销时带上「登录已过期」，
    // UI 才能引导重新授权，而不是无限重试刷新。
    final expired = action == '刷新登录' && errorCode.contains('invalid_grant');
    throw Exception('${_label(kind)} ${expired ? '登录已过期，' : ''}$action失败'
        '（HTTP ${resp.statusCode}${detail.isEmpty ? '' : '，$detail'}）'
        '${hint.isEmpty ? '' : '。$hint'}'
        '${expired ? '。refresh_token 已失效，请重新授权登录' : ''}');
  }

  /// 把令牌响应合并回 cred：保留调用方原有键，更新
  /// accessToken/expiresAtMs；服务端轮换了 refresh_token
  /// （OneDrive 常见）就用新的，没返回（Google/Dropbox 刷新时）
  /// 保留旧的。exchange 时若 refreshToken 仍为空，说明没拿到
  /// 离线授权（权限没开齐/没走 offline），调用方应提示用户
  /// 检查后台设置后重新授权，否则 access 到期就得重登。
  static Map<String, String> _applyToken(
      String kind, Map<String, String> cred, Map<String, dynamic> j) {
    final access = '${j['access_token'] ?? ''}'.trim();
    if (access.isEmpty) {
      throw Exception(
          '${_label(kind)} 令牌响应里没有 access_token：${_errorDetail(j)}');
    }
    final out = Map<String, String>.from(cred);
    out['clientId'] = (cred['clientId'] ?? '').trim();
    out['clientSecret'] = (cred['clientSecret'] ?? '').trim();
    out['accessToken'] = access;
    final refresh = '${j['refresh_token'] ?? ''}'.trim();
    out['refreshToken'] =
        refresh.isNotEmpty ? refresh : (cred['refreshToken'] ?? '').trim();
    final expiresIn = _num(j['expires_in']);
    out['expiresAtMs'] = expiresIn > 0
        ? '${DateTime.now().millisecondsSinceEpoch + expiresIn * 1000}'
        : '';
    return out;
  }

  /// 用授权回调的 code 换 refresh/access token，返回更新后的
  /// cred（调用方回存）。redirectUri 必须与 authUrl 时一致。
  static Future<Map<String, String>> exchangeCode(String kind,
      Map<String, String> cred, String code, String redirectUri) async {
    final k = _kind(kind);
    final (id, secret) = _client(k, cred);
    if (code.trim().isEmpty) {
      throw Exception('${_label(k)} 授权回调里没有 code，请重新授权');
    }
    if (redirectUri.trim().isEmpty) {
      throw Exception('缺少回调地址 redirectUri');
    }
    final j = await _tokenRequest(
        k,
        {
          'client_id': id,
          if (secret.isNotEmpty) 'client_secret': secret,
          'code': code.trim(),
          'redirect_uri': redirectUri.trim(),
          'grant_type': 'authorization_code',
          // Microsoft 要求换令牌时带 scope；Dropbox/Google 不需要。
          if (k == 'onedrive') 'scope': _scope(k),
        },
        '换取令牌');
    return _applyToken(k, cred, j);
  }

  /// 用 refresh_token 刷新 accessToken，返回更新后的 cred
  /// （调用方必须回存：OneDrive 可能轮换 refresh_token，
  /// 不回存下次刷新会失效）。
  static Future<Map<String, String>> refresh(
      String kind, Map<String, String> cred) async {
    final k = _kind(kind);
    final (id, secret) = _client(k, cred);
    final refreshToken = (cred['refreshToken'] ?? '').trim();
    if (refreshToken.isEmpty) {
      throw _expired(k, '缺少 refreshToken');
    }
    final j = await _tokenRequest(
        k,
        {
          'client_id': id,
          if (secret.isNotEmpty) 'client_secret': secret,
          'refresh_token': refreshToken,
          'grant_type': 'refresh_token',
          if (k == 'onedrive') 'scope': _scope(k),
        },
        '刷新登录');
    return _applyToken(k, cred, j);
  }

  // ================= 验证登录 =================

  /// 用现有 accessToken 验证登录是否有效（只验证、不改 cred）。
  /// 验证接口都选在已申请的只读 scope 内：OneDrive 用
  /// /me/drive（/me 需要额外的 User.Read，没申请）、Dropbox
  /// 用根目录列表（get_current_account 需要 account_info.read，
  /// 没申请）、Google 用 about。
  static Future<void> login(String kind, Map<String, String> cred) async {
    final k = _kind(kind);
    final token = _accessToken(k, cred);
    switch (k) {
      case 'onedrive':
        final resp = await _send(
            k,
            '验证登录',
            () => http.get(
                Uri.https('graph.microsoft.com', '/v1.0/me/drive',
                    {'\$select': 'id,driveType'}),
                headers: _authHeaders(token)));
        _ensureOk(k, resp, '验证登录');
      case 'dropbox':
        final resp = await _send(
            k,
            '验证登录',
            () => http.post(
                Uri.parse(
                    'https://api.dropboxapi.com/2/files/list_folder'),
                headers: _authHeaders(token, json: true),
                body: jsonEncode({
                  'path': '',
                  'recursive': false,
                  'include_deleted': false,
                  'limit': 1,
                })));
        _ensureOk(k, resp, '验证登录');
      default:
        final resp = await _send(
            k,
            '验证登录',
            () => http.get(
                Uri.https('www.googleapis.com', '/drive/v3/about',
                    {'fields': 'user,storageQuota'}),
                headers: _authHeaders(token)));
        _ensureOk(k, resp, '验证登录');
    }
  }

  // ================= 文件列表 =================

  /// 列目录。parent='' 为根目录；子目录传上次列表里
  /// CloudFile.id（Dropbox 的 id:xxx 或 /路径均可）。
  /// 结果文件夹在前、按名称排序。access 过期抛「登录已过期」。
  static Future<List<CloudFile>> list(
      String kind, Map<String, String> cred, String parent) async {
    final k = _kind(kind);
    final token = _accessToken(k, cred);
    switch (k) {
      case 'onedrive':
        return _listOneDrive(token, parent.trim());
      case 'dropbox':
        return _listDropbox(token, parent.trim());
      default:
        return _listGDrive(token, parent.trim());
    }
  }

  static Future<List<CloudFile>> _listOneDrive(
      String token, String parent) async {
    final isRoot = parent.isEmpty || parent == 'root' || parent == '/';
    var url = Uri.https(
            'graph.microsoft.com',
            isRoot
                ? '/v1.0/me/drive/root/children'
                : '/v1.0/me/drive/items/${Uri.encodeComponent(parent)}/children',
            {'\$top': '200', '\$select': 'id,name,size,folder,file'})
        .toString();
    final out = <CloudFile>[];
    for (var page = 0; page < _maxPagesOneDrive; page++) {
      final resp = await _send('onedrive', '读取文件列表',
          () => http.get(Uri.parse(url), headers: _authHeaders(token)));
      final j = _ensureOk('onedrive', resp, '读取文件列表');
      final value = (j['value'] as List?) ?? const [];
      for (final e in value) {
        final m = _map(e);
        final id = '${m['id'] ?? ''}';
        final name = '${m['name'] ?? ''}';
        if (id.isEmpty || name.isEmpty) continue;
        out.add(CloudFile(id, name, _num(m['size']), m['folder'] is Map));
      }
      final next = '${j['@odata.nextLink'] ?? ''}';
      if (next.isEmpty) break;
      // nextLink 带着 Authorization 发出，只跟官方域名，
      // 防异常响应把令牌带到别处。
      if (!next.startsWith('https://graph.microsoft.com/')) {
        throw Exception('OneDrive 分页地址异常，已停止翻页');
      }
      url = next;
    }
    return _sorted(out);
  }

  static Future<List<CloudFile>> _listDropbox(
      String token, String parent) async {
    // Dropbox 根目录 path 必须是空串；id:xxx 或 /路径原样传，
    // 裸路径补上开头的 /。
    final path = (parent.isEmpty || parent == '/')
        ? ''
        : (parent.startsWith('/') || parent.startsWith('id:'))
            ? parent
            : '/$parent';
    final out = <CloudFile>[];
    var cursor = '';
    for (var page = 0; page < _maxPagesDropbox; page++) {
      final isContinue = cursor.isNotEmpty;
      final resp = await _send(
          'dropbox',
          '读取文件列表',
          () => http.post(
              Uri.parse(isContinue
                  ? 'https://api.dropboxapi.com/2/files/list_folder/continue'
                  : 'https://api.dropboxapi.com/2/files/list_folder'),
              headers: _authHeaders(token, json: true),
              body: jsonEncode(isContinue
                  ? {'cursor': cursor}
                  : {
                      'path': path,
                      'recursive': false,
                      'include_deleted': false,
                      'limit': 1000,
                    })));
      final j = _ensureOk('dropbox', resp, '读取文件列表');
      final entries = (j['entries'] as List?) ?? const [];
      for (final e in entries) {
        final m = _map(e);
        final tag = '${m['.tag'] ?? ''}';
        if (tag != 'folder' && tag != 'file') continue;
        final id = '${m['id'] ?? ''}';
        final name = '${m['name'] ?? ''}';
        if (id.isEmpty || name.isEmpty) continue;
        out.add(CloudFile(
            id, name, tag == 'file' ? _num(m['size']) : 0, tag == 'folder'));
      }
      if (j['has_more'] != true) break;
      cursor = '${j['cursor'] ?? ''}';
      if (cursor.isEmpty) break;
    }
    return _sorted(out);
  }

  static Future<List<CloudFile>> _listGDrive(
      String token, String parent) async {
    final parentId =
        (parent.isEmpty || parent == '/' || parent == 'root')
            ? 'root'
            : parent;
    final escaped = parentId.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
    final out = <CloudFile>[];
    var pageToken = '';
    for (var page = 0; page < _maxPagesGDrive; page++) {
      final resp = await _send(
          'gdrive',
          '读取文件列表',
          () => http.get(
              Uri.https('www.googleapis.com', '/drive/v3/files', {
                'q': "'$escaped' in parents and trashed = false",
                'fields': 'nextPageToken,files(id,name,size,mimeType)',
                'pageSize': '1000',
                'orderBy': 'folder,name',
                'spaces': 'drive',
                'supportsAllDrives': 'true',
                'includeItemsFromAllDrives': 'true',
                if (pageToken.isNotEmpty) 'pageToken': pageToken,
              }),
              headers: _authHeaders(token)));
      final j = _ensureOk('gdrive', resp, '读取文件列表');
      final files = (j['files'] as List?) ?? const [];
      for (final e in files) {
        final m = _map(e);
        final id = '${m['id'] ?? ''}';
        final name = '${m['name'] ?? ''}';
        if (id.isEmpty || name.isEmpty) continue;
        out.add(CloudFile(
            id,
            name,
            _num(m['size']),
            '${m['mimeType'] ?? ''}' ==
                'application/vnd.google-apps.folder'));
      }
      pageToken = '${j['nextPageToken'] ?? ''}';
      if (pageToken.isEmpty) break;
    }
    return _sorted(out);
  }

  // ================= 播放直链 =================

  /// 现取现用（直链有时效，不要缓存复用）。
  /// OneDrive/Dropbox 返回预签名直链，headers 为空；
  /// Google Drive 是 alt=media 下载地址，必须带
  /// Authorization 头，Range 由播放内核连同该头一起发。
  /// access 过期抛「登录已过期」（Google 不发请求，
  /// 靠 expiresAtMs 本地判断；未知时内核会收到 401）。
  static Future<CloudPlay> play(
      String kind, Map<String, String> cred, CloudFile f) async {
    final k = _kind(kind);
    if (f.isDir) {
      throw Exception('「${f.name}」是文件夹，不能播放');
    }
    if (f.id.trim().isEmpty) {
      throw Exception('${_label(k)} 文件缺少 id，无法取播放直链');
    }
    final token = _accessToken(k, cred);
    switch (k) {
      case 'onedrive':
        final resp = await _send(
            k,
            '取播放直链',
            () => http.get(
                Uri.https('graph.microsoft.com',
                    '/v1.0/me/drive/items/${Uri.encodeComponent(f.id)}'),
                headers: _authHeaders(token)));
        final j = _ensureOk(k, resp, '取播放直链');
        final url = '${j['@microsoft.graph.downloadUrl'] ?? ''}';
        if (url.isEmpty) {
          throw Exception(
              'OneDrive 没返回「${f.name}」的下载直链（文件可能已被删除或不支持直链）');
        }
        return CloudPlay(url, const {});
      case 'dropbox':
        final resp = await _send(
            k,
            '取播放直链',
            () => http.post(
                Uri.parse(
                    'https://api.dropboxapi.com/2/files/get_temporary_link'),
                headers: _authHeaders(token, json: true),
                body: jsonEncode({'path': f.id})));
        final j = _ensureOk(k, resp, '取播放直链');
        final url = '${j['link'] ?? ''}';
        if (url.isEmpty) {
          throw Exception('Dropbox 没返回「${f.name}」的临时直链');
        }
        return CloudPlay(url, const {});
      default:
        final url = Uri.https('www.googleapis.com',
            '/drive/v3/files/${Uri.encodeComponent(f.id)}', {
          'alt': 'media',
          'supportsAllDrives': 'true',
        }).toString();
        return CloudPlay(url, {'Authorization': 'Bearer $token'});
    }
  }

  // ================= 容量 =================

  /// 拉容量（字节）。取不到（无权限/无上限/网络失败/已过期）
  /// 一律返回 null 不编造、不抛错，卡片保留旧值即可；
  /// 是否过期以 list/login 的结果为准。
  /// 注意 Dropbox 的 get_space_usage 需要 account_info.read，
  /// 不在本层最小 scope 内，未额外开权限时会 403 并返回 null。
  static Future<CloudQuota?> quota(
      String kind, Map<String, String> cred) async {
    final k = _kind(kind);
    try {
      final token = _accessToken(k, cred);
      switch (k) {
        case 'onedrive':
          final resp = await _send(
              k,
              '读取容量',
              () => http.get(
                  Uri.https('graph.microsoft.com', '/v1.0/me/drive',
                      {'\$select': 'quota'}),
                  headers: _authHeaders(token)));
          final q = _map(_ensureOk(k, resp, '读取容量')['quota']);
          final total = _num(q['total']);
          if (total <= 0) return null;
          return CloudQuota(_num(q['used']), total);
        case 'dropbox':
          final resp = await _send(
              k,
              '读取容量',
              () => http.post(
                  Uri.parse(
                      'https://api.dropboxapi.com/2/users/get_space_usage'),
                  headers: _authHeaders(token)));
          final j = _ensureOk(k, resp, '读取容量');
          final total = _num(_map(j['allocation'])['allocated']);
          if (total <= 0) return null;
          return CloudQuota(_num(j['used']), total);
        default:
          final resp = await _send(
              k,
              '读取容量',
              () => http.get(
                  Uri.https('www.googleapis.com', '/drive/v3/about',
                      {'fields': 'storageQuota'}),
                  headers: _authHeaders(token)));
          final q = _map(_ensureOk(k, resp, '读取容量')['storageQuota']);
          // limit 缺失 = 无上限（部分 Workspace 账号），不编造总数。
          final total = _num(q['limit']);
          if (total <= 0) return null;
          return CloudQuota(_num(q['usage']), total);
      }
    } catch (_) {
      return null;
    }
  }
}
