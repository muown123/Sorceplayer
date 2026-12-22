import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 光鸭云盘（guangyapan.com，迅雷旗下）接入。
///
/// 官方无公开开发者 API，这里按网页端同款接口实现（与 OpenList
/// GuangYaPan 驱动、guangyapan 开源客户端一致）：
/// - 登录：手机号短信验证码（captcha/init -> verification ->
///   verification/verify -> signin），或光鸭 App 扫码（device/code
///   出 verification_uri_complete，轮询 auth/token）。
/// - 文件：POST api.guangyapan.com/userres/v1/file/get_file_list
/// - 直链：POST /userres/v1/get_res_download_url（signedURL）
///
/// 安全：不存手机号验证码、不存任何密码（光鸭本身无密码登录）；
/// access/refresh token 只存本机 SharedPreferences，绝不写日志。
/// 备份导出白名单不含本文件键，token 不会随备份出去。
class GuangyaFile {
  final String id;
  final String name;
  final int size;
  final bool isDir;
  final int utime;
  const GuangyaFile(this.id, this.name, this.size, this.isDir, this.utime);

  bool get isVideo => RegExp(
          r'\.(mp4|mkv|mov|avi|flv|wmv|webm|m4v|ts|m2ts|rmvb|mpg|mpeg)$',
          caseSensitive: false)
      .hasMatch(name);
  bool get isAudio => RegExp(r'\.(mp3|flac|aac|m4a|ogg|wav)$',
          caseSensitive: false)
      .hasMatch(name);
  bool get isImage => RegExp(r'\.(jpg|jpeg|png|gif|webp|bmp)$',
          caseSensitive: false)
      .hasMatch(name);
}

class Guangya {
  static const _clientId = 'aMe-8VSlkrbQXpUR';
  static const _account = 'https://account.guangyapan.com';
  static const _api = 'https://api.guangyapan.com';
  static const _kAccess = 'guangya_access_token';
  static const _kRefresh = 'guangya_refresh_token';
  static const _kDevice = 'guangya_device_id';
  static const _kPhone = 'guangya_phone_masked';
  static const _kLastLogin = 'guangya_last_login';
  static const _kLastOpened = 'guangya_last_opened';

  static String _access = '';
  static String _refresh = '';
  static String _deviceId = '';
  static String phoneMasked = '';
  static bool _loaded = false;

  /// 最近一次登录成功时间（落盘，卡片显示用）；0 = 无记录。
  static int lastLoginMs = 0;

  /// 上次打开光鸭页时间（落盘，卡片显示用）；0 = 没打开过。
  static int lastOpenedMs = 0;

  static bool get loggedIn => _access.isNotEmpty || _refresh.isNotEmpty;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final p = await SharedPreferences.getInstance();
    _access = p.getString(_kAccess) ?? '';
    _refresh = p.getString(_kRefresh) ?? '';
    _deviceId = p.getString(_kDevice) ?? '';
    phoneMasked = p.getString(_kPhone) ?? '';
    lastLoginMs = p.getInt(_kLastLogin) ?? 0;
    lastOpenedMs = p.getInt(_kLastOpened) ?? 0;
    if (_deviceId.isEmpty) {
      final r = Random.secure();
      _deviceId = List.generate(
              32, (_) => '0123456789abcdef'[r.nextInt(16)])
          .join();
      await p.setString(_kDevice, _deviceId);
    }
  }

  static Future<void> _saveTokens(Map<String, dynamic> j) async {
    final a = '${j['access_token'] ?? ''}';
    final r = '${j['refresh_token'] ?? ''}';
    if (a.isEmpty) throw Exception(_errText(j, '登录失败，未拿到令牌'));
    _access = a;
    if (r.isNotEmpty) _refresh = r;
    final p = await SharedPreferences.getInstance();
    await p.setString(_kAccess, _access);
    await p.setString(_kRefresh, _refresh);
  }

  static Future<void> _markLoggedIn() async {
    lastLoginMs = DateTime.now().millisecondsSinceEpoch;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_kLastLogin, lastLoginMs);
    } catch (_) {}
  }

  static Future<void> markOpened() async {
    await load();
    lastOpenedMs = DateTime.now().millisecondsSinceEpoch;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_kLastOpened, lastOpenedMs);
    } catch (_) {}
  }

  /// 多账号槽位切换时恢复该账号自己的登录时间（不算新登录）。
  static Future<void> setLastLoginMs(int ms) async {
    await load();
    lastLoginMs = ms;
    try {
      final p = await SharedPreferences.getInstance();
      if (ms > 0) {
        await p.setInt(_kLastLogin, ms);
      } else {
        await p.remove(_kLastLogin);
      }
    } catch (_) {}
  }

  static Future<void> logout() async {
    await load();
    try {
      await _post('$_account/v1/auth/revoke', {'token': _access},
          account: true);
    } catch (_) {}
    _access = '';
    _refresh = '';
    phoneMasked = '';
    lastLoginMs = 0;
    lastOpenedMs = 0;
    final p = await SharedPreferences.getInstance();
    await p.remove(_kLastOpened);
    await p.remove(_kAccess);
    await p.remove(_kRefresh);
    await p.remove(_kPhone);
    await p.remove(_kLastLogin);
  }

  /// 多账号实例凭据槽位切换（library_instances.dart）：
  /// 导出/换入令牌（JSON 字符串）。换入只动本机，
  /// 绝不调 logout 的服务端撤销，旧账号令牌保持有效。
  static String exportCredential() => jsonEncode({
        'access': _access,
        'refresh': _refresh,
        'phone': phoneMasked,
      });

  static Future<void> importCredential(String cred) async {
    await load();
    var access = '', refresh = '', phone = '';
    if (cred.isNotEmpty) {
      try {
        final j = (jsonDecode(cred) as Map).cast<String, dynamic>();
        access = '${j['access'] ?? ''}';
        refresh = '${j['refresh'] ?? ''}';
        phone = '${j['phone'] ?? ''}';
      } catch (_) {}
    }
    _access = access;
    _refresh = refresh;
    phoneMasked = phone;
    final p = await SharedPreferences.getInstance();
    if (access.isEmpty && refresh.isEmpty) {
      await p.remove(_kAccess);
      await p.remove(_kRefresh);
      await p.remove(_kPhone);
    } else {
      await p.setString(_kAccess, _access);
      await p.setString(_kRefresh, _refresh);
      await p.setString(_kPhone, phoneMasked);
    }
  }

  static Map<String, String> _headers({bool account = false}) => {
        'Accept': 'application/json, text/plain, */*',
        'Content-Type': 'application/json',
        'User-Agent': 'Mozilla/5.0',
        if (account) ...{
          'X-Device-Model': 'chrome%2F147.0.0.0',
          'X-Device-Name': 'PC-Chrome',
          'X-Device-Sign': 'wdi10.$_deviceId',
          'X-Net-Work-Type': 'NONE',
          'X-OS-Version': 'MacIntel',
          'X-Platform-Version': '1',
          'X-Protocol-Version': '301',
          'X-Provider-Name': 'NONE',
          'X-SDK-Version': '9.0.2',
          'X-Client-Id': _clientId,
          'X-Client-Version': '0.0.1',
          'X-Device-Id': _deviceId,
        } else ...{
          'Did': _deviceId,
          'Dt': '4',
        },
        if (_access.isNotEmpty) 'Authorization': 'Bearer $_access',
      };

  static String _errText(Map<String, dynamic> j, String fallback) {
    final m = '${j['error_description'] ?? j['msg'] ?? j['error'] ?? ''}'
        .trim();
    return m.isEmpty ? fallback : m;
  }

  static Future<Map<String, dynamic>> _post(
      String url, Map<String, dynamic> body,
      {bool account = false}) async {
    final resp = await http
        .post(Uri.parse(url),
            headers: _headers(account: account), body: jsonEncode(body))
        .timeout(const Duration(seconds: 30));
    Map<String, dynamic> j;
    try {
      j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      throw Exception('光鸭返回异常（HTTP ${resp.statusCode}）');
    }
    return j;
  }

  // ---------- 短信登录 ----------

  static String _normalizePhone(String raw) {
    var s = raw.replaceAll(RegExp(r'[\s-]'), '');
    if (s.startsWith('+86')) return '+86 ${s.substring(3)}';
    if (RegExp(r'^1\d{10}$').hasMatch(s)) return '+86 $s';
    return raw.trim();
  }

  /// 发送短信验证码，返回 verification_id。
  static Future<String> sendSmsCode(String phoneRaw) async {
    await load();
    final phone = _normalizePhone(phoneRaw);
    final cap = await _post('$_account/v1/shield/captcha/init', {
      'action': 'POST:/v1/auth/verification',
      'client_id': _clientId,
      'device_id': _deviceId,
      'meta': {'phone_number': phone},
    }, account: true);
    final captchaToken = '${cap['captcha_token'] ?? ''}';
    if (captchaToken.isEmpty) {
      throw Exception(_errText(cap, '发送验证码失败（人机校验未通过）'));
    }
    final ver = await _post('$_account/v1/auth/verification', {
      'client_id': _clientId,
      'target': 'ANY',
      'phone_number': phone,
      'captcha_token': captchaToken,
    }, account: true);
    final vid = '${ver['verification_id'] ?? ''}';
    if (vid.isEmpty) throw Exception(_errText(ver, '发送验证码失败'));
    final digits = phone.replaceAll(RegExp(r'\D'), '');
    phoneMasked = digits.length >= 7
        ? '${digits.substring(digits.length - 11, digits.length - 7)}****${digits.substring(digits.length - 4)}'
        : '';
    return vid;
  }

  static Future<void> loginWithSms(
      String phoneRaw, String verificationId, String code) async {
    await load();
    final phone = _normalizePhone(phoneRaw);
    final v = await _post('$_account/v1/auth/verification/verify', {
      'client_id': _clientId,
      'verification_id': verificationId,
      'verification_code': code.trim(),
    }, account: true);
    final vtoken = '${v['verification_token'] ?? ''}';
    if (vtoken.isEmpty) throw Exception(_errText(v, '验证码不正确或已过期'));
    final s = await _post('$_account/v1/auth/signin', {
      'client_id': _clientId,
      'verification_code': code.trim(),
      'verification_token': vtoken,
      'username': phone,
    }, account: true);
    await _saveTokens(s);
    await _markLoggedIn();
    final p = await SharedPreferences.getInstance();
    await p.setString(_kPhone, phoneMasked);
  }

  // ---------- 扫码登录 ----------

  /// 返回 (二维码内容, device_code)。
  static Future<(String, String)> qrCode() async {
    await load();
    final j = await _post('$_account/v1/auth/device/code',
        {'client_id': _clientId, 'scope': 'user'},
        account: true);
    final uri = '${j['verification_uri_complete'] ?? ''}';
    final dc = '${j['device_code'] ?? ''}';
    if (uri.isEmpty || dc.isEmpty) {
      throw Exception(_errText(j, '获取登录二维码失败'));
    }
    return (uri, dc);
  }

  /// 轮询一次：true=已登录，false=等待扫码，抛错=二维码失效等。
  static Future<bool> pollQr(String deviceCode) async {
    final j = await _post('$_account/v1/auth/token', {
      'client_id': _clientId,
      'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
      'device_code': deviceCode,
    }, account: true);
    if ('${j['error'] ?? ''}' == 'authorization_pending') return false;
    if ('${j['access_token'] ?? ''}'.isEmpty) {
      throw Exception(_errText(j, '二维码已失效，请刷新'));
    }
    await _saveTokens(j);
    await _markLoggedIn();
    return true;
  }

  // ---------- 文件 ----------

  static Future<bool> _refreshToken() async {
    if (_refresh.isEmpty) return false;
    try {
      final j = await _post('$_account/v1/auth/token', {
        'client_id': _clientId,
        'grant_type': 'refresh_token',
        'refresh_token': _refresh,
      }, account: true);
      if ('${j['access_token'] ?? ''}'.isEmpty) return false;
      await _saveTokens(j);
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> _apiPost(
      String path, Map<String, dynamic> body) async {
    await load();
    var j = await _post('$_api$path', body);
    final msg = '${j['msg'] ?? ''}';
    final code = (j['code'] as num?)?.toInt() ?? 0;
    if (msg != 'success' && code != 0) {
      if (await _refreshToken()) {
        j = await _post('$_api$path', body);
      }
    }
    final msg2 = '${j['msg'] ?? ''}';
    if (msg2 != 'success' && ((j['code'] as num?)?.toInt() ?? 0) != 0) {
      throw Exception(_errText(j, '光鸭请求失败'));
    }
    return j;
  }

  static Future<List<GuangyaFile>> list(String parentId) async {
    final out = <GuangyaFile>[];
    for (var page = 0; page < 50; page++) {
      final j = await _apiPost('/userres/v1/file/get_file_list', {
        'parentId': parentId,
        'page': page,
        'pageSize': 200,
        'orderBy': 3,
        'sortType': 1,
      });
      final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
      final list = (data['list'] as List?) ?? [];
      for (final e in list) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(GuangyaFile(
          '${m['fileId'] ?? ''}',
          '${m['fileName'] ?? ''}',
          (m['fileSize'] as num?)?.toInt() ?? 0,
          (m['resType'] as num?)?.toInt() == 2,
          (m['utime'] as num?)?.toInt() ?? 0,
        ));
      }
      final total = (data['total'] as num?)?.toInt() ?? 0;
      if (list.length < 200 || (total > 0 && out.length >= total)) break;
    }
    out.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    return out;
  }

  /// 播放/下载直链（signedURL，有时效，现取现用）。
  static Future<String> directUrl(String fileId) async {
    var j = await _apiPost(
        '/userres/v1/get_res_download_url', {'fileId': fileId});
    var data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
    var url = '${data['signedURL'] ?? data['downloadUrl'] ?? ''}';
    if (url.isEmpty) {
      // 部分账号走 nd.bizuserres.s 命名空间（OpenList 驱动同款）。
      j = await _apiPost(
          '/nd.bizuserres.s/v1/get_res_download_url', {'fileId': fileId});
      data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
      url = '${data['signedURL'] ?? data['downloadUrl'] ?? ''}';
    }
    if (url.isEmpty) throw Exception('没拿到播放直链');
    return url;
  }
}
