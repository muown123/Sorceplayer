import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;

import 'source_config.dart';

/// 平台直连源登录（哔哩哔哩 / 抖音 / 红果），仿截图里的
/// 几种登录方式，能真接的都走官方接口、登录态只存本机
/// SourceConfigs（不进备份，见 backup.dart 黑名单）：
/// - 哔哩扫码：passport qrcode/generate + poll，成功从
///   Set-Cookie（或跨域 ticket 地址的 Set-Cookie）取
///   SESSDATA。2026-12-20 匿名实测 generate 返回 code 0。
/// - 哔哩手机号验证码 / 账号密码：先取极验 captcha
///   （token/gt/challenge），用户在 WebView 滑完拿到
///   validate/seccode 后走 sms/send、login/sms 或
///   web/login（密码用 web/key 的 RSA 公钥加密 hash+密码）。
///   captcha/key 两接口 2026-12-20 匿名实测 code 0。
/// - 抖音扫码：douyin.com passport/web/get_qrcode +
///   check_qrconnect（aid=6383），成功从 Set-Cookie 取
///   sessionid。助手境外出口实测被回 4031 安全拦截，
///   国内网络以真机为准；扫码后可能还要身份验证
///   （error_code 2046，刷脸/短信），那时改网页登录。
/// - 红果扫码：红果 App 设备签名接口（aid=8662）无权限
///   （实测 error_code 16），改走同账号体系的番茄
///   passport（fanqienovel.com aid=2503，2026-12-20
///   实测 get_qrcode error_code 0、check_qrconnect
///   status=new），用抖音/番茄/红果 App 扫。登录态
///   保存下来，但红果短剧播放仍卡 App 设备签名，
///   登录本身解不了播放（见 platform_spiders 说明）。

const _desktopUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/130.0 Safari/537.36';

Map<String, dynamic> _asMap(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

/// 解析 Set-Cookie 头（http 包把多条拼成一串，expires 里
/// 有逗号不能简单 split(',')）：按「, 后跟 名字=」切分，
/// 每段只取第一个 ; 前的 name=value。
Map<String, String> parseSetCookie(String? header) {
  final out = <String, String>{};
  if (header == null || header.isEmpty) return out;
  for (final part
      in header.split(RegExp(r',\s*(?=[A-Za-z0-9_\-\.]+=)'))) {
    final pair = part.split(';').first.trim();
    final eq = pair.indexOf('=');
    if (eq <= 0) continue;
    final name = pair.substring(0, eq).trim();
    final value = pair.substring(eq + 1).trim();
    if (value.isEmpty || value == 'deleted') {
      out.remove(name);
    } else {
      out[name] = value;
    }
  }
  return out;
}

String cookieString(Map<String, String> cookies) =>
    cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

Map<String, String> parseCookieString(String s) {
  final out = <String, String>{};
  for (final part in s.split(';')) {
    final pair = part.trim();
    final eq = pair.indexOf('=');
    if (eq > 0) out[pair.substring(0, eq).trim()] = pair.substring(eq + 1).trim();
  }
  return out;
}

/// 把新登录 Cookie 合并进该源配置（保留其它配置项）。
Future<void> saveLoginCookie(String configKey, Map<String, String> fresh) async {
  final cfg = await SourceConfigs.load(configKey);
  final merged = parseCookieString(cfg.cookie)..addAll(fresh);
  await SourceConfigs.save(configKey, cfg.copyWith(cookie: cookieString(merged)));
}

Future<void> clearLoginCookie(String configKey) async {
  final cfg = await SourceConfigs.load(configKey);
  await SourceConfigs.save(configKey, cfg.copyWith(cookie: ''));
}

// ------------------------------------------------------------ 哔哩

class BiliQr {
  final String url;
  final String key;
  const BiliQr(this.url, this.key);
}

enum BiliQrState { waiting, scanned, expired, success }

class BiliQrResult {
  final BiliQrState state;
  final Map<String, String> cookies;
  const BiliQrResult(this.state, [this.cookies = const {}]);
}

class BiliCaptcha {
  final String token;
  final String gt;
  final String challenge;
  const BiliCaptcha(this.token, this.gt, this.challenge);
}

class PlatformLogin {
  static Future<Map<String, dynamic>> _biliJson(
      Future<http.Response> req) async {
    final resp = await req.timeout(const Duration(seconds: 20));
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    return j;
  }

  static Map<String, String> _biliHeaders([String? cookie]) => {
        'User-Agent': _desktopUa,
        'Referer': 'https://passport.bilibili.com/login',
        if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
      };

  static Future<BiliQr> biliQrGenerate() async {
    final j = await _biliJson(http.get(
      Uri.parse(
          'https://passport.bilibili.com/x/passport-login/web/qrcode/generate'),
      headers: _biliHeaders(),
    ));
    final data = _asMap(j['data']);
    final url = '${data['url'] ?? ''}';
    final key = '${data['qrcode_key'] ?? ''}';
    if (url.isEmpty || key.isEmpty) {
      throw Exception('哔哩哔哩二维码生成失败：${j['message'] ?? j['code']}');
    }
    return BiliQr(url, key);
  }

  /// 轮询扫码：86101 等待扫码 / 86090 已扫待确认 /
  /// 86038 已过期 / 0 成功。成功时登录 Cookie 在响应
  /// Set-Cookie 里；若只有跨域 ticket 地址（新版流程），
  /// 再访问该地址从它的 Set-Cookie 取 SESSDATA。
  static Future<BiliQrResult> biliQrPoll(String key) async {
    final resp = await http
        .get(
          Uri.parse('https://passport.bilibili.com/x/passport-login/web/'
              'qrcode/poll?qrcode_key=${Uri.encodeQueryComponent(key)}'),
          headers: _biliHeaders(),
        )
        .timeout(const Duration(seconds: 20));
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    final data = _asMap(j['data']);
    final code = (data['code'] as num?)?.toInt() ?? -1;
    switch (code) {
      case 86101:
        return const BiliQrResult(BiliQrState.waiting);
      case 86090:
        return const BiliQrResult(BiliQrState.scanned);
      case 86038:
        return const BiliQrResult(BiliQrState.expired);
      case 0:
        var cookies = parseSetCookie(resp.headers['set-cookie']);
        final url = '${data['url'] ?? ''}';
        // 旧版成功 URL 的 query 直接带 SESSDATA 等字段。
        final uri = Uri.tryParse(url);
        if (uri != null) {
          for (final name in [
            'SESSDATA',
            'bili_jct',
            'DedeUserID',
            'DedeUserID__ckMd5'
          ]) {
            final v = uri.queryParameters[name];
            if (v != null && v.isNotEmpty) cookies[name] = v;
          }
        }
        if (!cookies.containsKey('SESSDATA') && url.startsWith('http')) {
          // 新版：url 是带 ticket 的跨域确认地址，访问它
          // 才下发真登录 Cookie（不跟随跳转，逐跳收 cookie）。
          var next = url;
          for (var hop = 0; hop < 5; hop++) {
            final req = http.Request('GET', Uri.parse(next))
              ..followRedirects = false
              ..headers.addAll(_biliHeaders(cookieString(cookies)));
            final streamed =
                await req.send().timeout(const Duration(seconds: 20));
            cookies.addAll(
                parseSetCookie(streamed.headers['set-cookie']));
            await streamed.stream.drain<void>();
            final loc = streamed.headers['location'];
            if (loc == null || loc.isEmpty) break;
            next = Uri.parse(next).resolve(loc).toString();
            if (cookies.containsKey('SESSDATA')) break;
          }
        }
        if (!cookies.containsKey('SESSDATA')) {
          throw Exception('扫码已确认，但没拿到登录 Cookie，请重试扫码');
        }
        return BiliQrResult(BiliQrState.success, cookies);
      default:
        throw Exception('哔哩哔哩扫码状态异常 $code：${data['message'] ?? ''}');
    }
  }

  static Future<BiliCaptcha> biliCaptcha() async {
    final j = await _biliJson(http.get(
      Uri.parse(
          'https://passport.bilibili.com/x/passport-login/captcha?source=main_web'),
      headers: _biliHeaders(),
    ));
    final data = _asMap(j['data']);
    final geetest = _asMap(data['geetest']);
    final token = '${data['token'] ?? ''}';
    final gt = '${geetest['gt'] ?? ''}';
    final challenge = '${geetest['challenge'] ?? ''}';
    if (token.isEmpty || gt.isEmpty || challenge.isEmpty) {
      throw Exception('哔哩哔哩人机验证初始化失败：${j['message'] ?? ''}');
    }
    return BiliCaptcha(token, gt, challenge);
  }

  /// 发送短信验证码，返回 captcha_key（登录时要用）。
  static Future<String> biliSmsSend({
    required String tel,
    required BiliCaptcha captcha,
    required String validate,
    required String seccode,
  }) async {
    final resp = await http
        .post(
          Uri.parse(
              'https://passport.bilibili.com/x/passport-login/web/sms/send'),
          headers: _biliHeaders(),
          body: {
            'cid': '86',
            'tel': tel,
            'source': 'main_web',
            'token': captcha.token,
            'challenge': captcha.challenge,
            'validate': validate,
            'seccode': seccode,
          },
        )
        .timeout(const Duration(seconds: 20));
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    if ((j['code'] as num?)?.toInt() != 0) {
      throw Exception('短信发送失败：${j['message'] ?? j['code']}');
    }
    final key = '${_asMap(j['data'])['captcha_key'] ?? ''}';
    if (key.isEmpty) throw Exception('短信已发送但没拿到 captcha_key');
    return key;
  }

  static Future<Map<String, String>> biliSmsLogin({
    required String tel,
    required String code,
    required String captchaKey,
  }) async {
    final resp = await http
        .post(
          Uri.parse(
              'https://passport.bilibili.com/x/passport-login/web/login/sms'),
          headers: _biliHeaders(),
          body: {
            'cid': '86',
            'tel': tel,
            'code': code,
            'captcha_key': captchaKey,
            'source': 'main_web',
            'go_url': 'https://www.bilibili.com/',
            'keep': 'true',
          },
        )
        .timeout(const Duration(seconds: 20));
    return _biliLoginCookies(resp);
  }

  static Future<Map<String, String>> biliPasswordLogin({
    required String username,
    required String password,
    required BiliCaptcha captcha,
    required String validate,
    required String seccode,
  }) async {
    final keyJson = await _biliJson(http.get(
      Uri.parse('https://passport.bilibili.com/x/passport-login/web/key'),
      headers: _biliHeaders(),
    ));
    final keyData = _asMap(keyJson['data']);
    final hash = '${keyData['hash'] ?? ''}';
    final pem = '${keyData['key'] ?? ''}';
    if (hash.isEmpty || pem.isEmpty) {
      throw Exception('哔哩哔哩登录密钥获取失败');
    }
    final encrypted = _rsaEncryptPem(pem, utf8.encode('$hash$password'));
    final resp = await http
        .post(
          Uri.parse(
              'https://passport.bilibili.com/x/passport-login/web/login'),
          headers: _biliHeaders(),
          body: {
            'username': username,
            'password': encrypted,
            'keep': 'true',
            'token': captcha.token,
            'challenge': captcha.challenge,
            'validate': validate,
            'seccode': seccode,
            'source': 'main_web',
            'go_url': 'https://www.bilibili.com/',
          },
        )
        .timeout(const Duration(seconds: 20));
    return _biliLoginCookies(resp);
  }

  static Map<String, String> _biliLoginCookies(http.Response resp) {
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    final code = (j['code'] as num?)?.toInt() ?? -1;
    if (code != 0) {
      // -105 验证码错误 / -629 账号或密码错误 / 86046 等
      // 需二次验证时 message 会说明，原样透传给用户看。
      throw Exception('登录失败：${j['message'] ?? code}');
    }
    final cookies = parseSetCookie(resp.headers['set-cookie']);
    if (!cookies.containsKey('SESSDATA')) {
      throw Exception('登录接口成功但没拿到 SESSDATA，请改用扫码登录');
    }
    return cookies;
  }

  /// RSA PKCS1 v1.5 公钥加密（PEM 为 SubjectPublicKeyInfo，
  /// 与 js_bridge 的 iDuanju rsa 同一套极简 DER 解析）。
  static String _rsaEncryptPem(String pem, List<int> data) {
    final b64 = pem
        .replaceAll(RegExp(r'-----[^-]+-----'), '')
        .replaceAll(RegExp(r'\s'), '');
    final der = base64.decode(b64);
    var pos = 0;
    (int, Uint8List) readTlv() {
      final tag = der[pos++];
      var len = der[pos++];
      if (len & 0x80 != 0) {
        final n = len & 0x7f;
        len = 0;
        for (var i = 0; i < n; i++) {
          len = (len << 8) | der[pos++];
        }
      }
      final value = Uint8List.sublistView(der, pos, pos + len);
      pos += len;
      return (tag, value);
    }

    BigInt toBig(Uint8List b) {
      var v = BigInt.zero;
      for (final x in b) {
        v = (v << 8) | BigInt.from(x);
      }
      return v;
    }

    pc.RSAPublicKey fromPkcs1(Uint8List seq) {
      var p = 0;
      BigInt readInt() {
        p++;
        var len = seq[p++];
        if (len & 0x80 != 0) {
          final n = len & 0x7f;
          len = 0;
          for (var i = 0; i < n; i++) {
            len = (len << 8) | seq[p++];
          }
        }
        final v = toBig(Uint8List.sublistView(seq, p, p + len));
        p += len;
        return v;
      }

      return pc.RSAPublicKey(readInt(), readInt());
    }

    final (tag, outer) = readTlv();
    if (tag != 0x30) throw Exception('RSA 公钥格式不正确');
    pc.RSAPublicKey key;
    if (outer.isNotEmpty && outer[0] == 0x02) {
      key = fromPkcs1(outer);
    } else {
      pos = der.length - outer.length;
      readTlv(); // 算法 SEQUENCE
      final (bitTag, bitString) = readTlv();
      if (bitTag != 0x03 || bitString.isEmpty) {
        throw Exception('RSA 公钥格式不正确');
      }
      final inner = Uint8List.sublistView(bitString, 1);
      var p = 1;
      final len = inner[p++];
      if (len & 0x80 != 0) p += len & 0x7f;
      key = fromPkcs1(Uint8List.sublistView(inner, p));
    }
    final cipher = pc.PKCS1Encoding(pc.RSAEngine())
      ..init(true, pc.PublicKeyParameter<pc.RSAPublicKey>(key));
    return base64.encode(cipher.process(Uint8List.fromList(data)));
  }

  // ---------------------------------------------------------- 字节系

  /// 抖音（douyin.com aid=6383）/ 红果同账号体系番茄
  /// （fanqienovel.com aid=2503）共用 passport 扫码。
  static Map<String, String> _byteParams(int aid, String host) => {
        'aid': '$aid',
        'app_name': 'douyin_web',
        'device_platform': 'web',
        'cookie_enabled': 'true',
        'screen_width': '1920',
        'screen_height': '1080',
        'browser_language': 'zh-CN',
        'browser_platform': 'Win32',
        'browser_name': 'Chrome',
        'browser_version': '130.0.0.0',
        'browser_online': 'true',
        'timezone_name': 'Asia/Shanghai',
        'next': 'https://$host/',
        'service': 'https://$host/',
      };

  static Map<String, String> _byteHeaders(String host,
          [Map<String, String> cookies = const {}]) =>
      {
        'User-Agent': _desktopUa,
        'Referer': 'https://$host/',
        if (cookies.isNotEmpty) 'Cookie': cookieString(cookies),
      };

  /// 返回 (二维码 PNG bytes, token, 初始 cookie)。
  static Future<({Uint8List png, String token, Map<String, String> cookies})>
      byteQrGenerate({required String host, required int aid}) async {
    final uri = Uri.https(host, '/passport/web/get_qrcode/',
        _byteParams(aid, host));
    final resp = await http
        .get(uri, headers: _byteHeaders(host))
        .timeout(const Duration(seconds: 20));
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    final data = _asMap(j['data']);
    final err = (data['error_code'] as num?)?.toInt() ?? -1;
    if (err != 0) {
      throw Exception(
          '二维码生成失败（$err）：${data['description'] ?? ''}');
    }
    final b64 = '${data['qrcode'] ?? ''}';
    final token = '${data['token'] ?? ''}';
    if (b64.isEmpty || token.isEmpty) {
      throw Exception('二维码生成失败：接口没返回二维码');
    }
    return (
      png: base64.decode(b64),
      token: token,
      cookies: parseSetCookie(resp.headers['set-cookie']),
    );
  }

  /// 轮询扫码状态：new 等待 / scanned 已扫 / confirmed
  /// 成功（Set-Cookie 带 sessionid）/ expired 过期；
  /// error_code 2046 = 还要身份验证（刷脸/短信）。
  static Future<
      ({
        String status,
        int errorCode,
        String description,
        Map<String, String> cookies
      })> byteQrCheck({
    required String host,
    required int aid,
    required String token,
    required Map<String, String> cookies,
  }) async {
    final uri = Uri.https(host, '/passport/web/check_qrconnect/', {
      ..._byteParams(aid, host),
      'token': token,
    });
    final resp = await http
        .get(uri, headers: _byteHeaders(host, cookies))
        .timeout(const Duration(seconds: 20));
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    final data = _asMap(j['data']);
    final merged = {...cookies, ...parseSetCookie(resp.headers['set-cookie'])};
    return (
      status: '${data['status'] ?? ''}',
      errorCode: (data['error_code'] as num?)?.toInt() ?? -1,
      description: '${data['description'] ?? ''}',
      cookies: merged,
    );
  }
}
