import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 115 / 夸克 / UC / 百度 / 天翼 / PikPak / 阿里 / 123 云盘接入。
///
/// 各家均无面向个人的公开开发者 API（123/阿里开放平台不对个人
/// 开放），这里按网页端同款接口实现
/// （与 OpenList 各驱动一致的公开做法）：
/// - 115：App 扫码（qrcodeapi token -> 状态轮询 -> passportapi 换
///   Cookie，app 类型用 alipaymini 尽量不踢手机/网页登录）或粘贴
///   Cookie（UID/CID/SEID）。文件 webapi.115.com/files，
///   直链 files/download?pickcode=。
/// - 夸克：App 扫码（uop.quark.cn CAS token -> service_ticket ->
///   pan.quark.cn/account/info 换 Cookie）或粘贴 Cookie。
///   文件/直链/转码 drive-pc.quark.cn。
/// - UC：与夸克同后端（drive-pc.uc.cn），扫码通道未公开确认，
///   只做粘贴 Cookie。pr 参数未真机验证，失败自动换参数重试。
/// - 百度：只做粘贴 Cookie（BDUSS 等；扫码登录要走 passport
///   加密票据，未接入）。xpan/file 列表、xpan/multimedia dlink。
///   非会员 dlink 限速且大文件可能被拒，属百度侧限制。
/// - 天翼：网页登录（App 内 WebView 打开 cloud.189.cn 官方页，
///   扫码/短信/账号登录后跨域合并抓取登录 Cookie 并验证保存；
///   登录项若为 HttpOnly 抓不到时明示），或粘贴 Cookie
///   （cloud.189.cn 的 COOKIE_LOGIN_USER 等）。
///   api/open/file/listFiles + getFileDownloadUrl。
/// - PikPak：邮箱/手机号+密码登录（shield/captcha/init 取
///   captcha_token，meta 按 Web 客户端签名；触发滑块人机验证时
///   无法在 App 内完成，改粘贴 refresh_token），或直接粘贴
///   refresh_token。文件 api-drive.mypikpak.com/drive/v1/files，
///   播放取原文件直链（links octet-stream），无则转码 medias。
///   密码只用于当次登录请求、绝不落盘，只存 access/refresh token。
/// - 阿里：只做粘贴 refresh_token（网页版 localStorage 的 token
///   里取，或扫码授权工具获取；约 30 天失效需重新获取，刷新时
///   自动轮换保存新 token）。adrive/v3/file/list +
///   v2/file/get_download_url。扫码登录需官方 OAuth 应用，未接入。
/// - 123：账号+密码登录（login.123pan.com sign_in，可能触发
///   验证码风控），或粘贴网页版 access token。文件
///   yun.123pan.com/b/api/file/list/new，播放 download_info。
///   密码不落盘，只存 token。
/// - 迅雷：手机号短信验证码登录（仿截图：输入绑定手机号 ->
///   发送验证码 -> 验证码登录；shield/captcha/init ->
///   auth/verification -> verification/verify -> auth/signin，
///   按迅雷浏览器客户端参数+签名算法，与 OpenList
///   thunder_browser 驱动一致），或账号密码，或粘贴
///   refresh_token。文件 x-api-pan.xunlei.com/drive/v1/files
///   （主空间 + 浏览器空间合并去重），播放取 medias 最高档
///   视频链（非会员不限速）或 web_content_link 原链。
///   触发滑块人机验证时 App 内过不了，明确提示改密码/token。
/// - 移动云盘：网页短信登录（仿截图：App 内 WebView 打开
///   yun.139.com 官方登录页，短信/账号登录后在页内捕获
///   Authorization 授权串保存），或粘贴 Authorization
///   （Basic 后面的内容）。文件 personal-kd-njs.yun.139.com
///   /hcy/file/list，播放 /hcy/file/getDownloadUrl。
///   授权串过期需重新网页登录。
///
/// 安全：Cookie/token 只存本机 SharedPreferences
/// （cloud_<kind>_cookie），绝不写日志；备份白名单不含这些键，
/// 不会随备份导出。播放时凭据只作为请求头直连网盘官方域名，
/// 不经任何中转。
enum CloudKind { pan115, quark, uc, baidu, tianyi, pikpak, ali, pan123, xunlei, yidong }

extension CloudKindX on CloudKind {
  String get id => switch (this) {
        CloudKind.pan115 => '115',
        CloudKind.quark => 'quark',
        CloudKind.uc => 'uc',
        CloudKind.baidu => 'baidu',
        CloudKind.tianyi => 'tianyi',
        CloudKind.pikpak => 'pikpak',
        CloudKind.ali => 'ali',
        CloudKind.pan123 => 'pan123',
        CloudKind.xunlei => 'xunlei',
        CloudKind.yidong => 'yidong',
      };
  String get label => switch (this) {
        CloudKind.pan115 => '115 网盘',
        CloudKind.quark => '夸克网盘',
        CloudKind.uc => 'UC 网盘',
        CloudKind.baidu => '百度网盘',
        CloudKind.tianyi => '天翼云盘',
        CloudKind.pikpak => 'PikPak 网盘',
        CloudKind.ali => '阿里云盘',
        CloudKind.pan123 => '123 云盘',
        CloudKind.xunlei => '迅雷云盘',
        CloudKind.yidong => '移动云盘',
      };
  String get rootId => switch (this) {
        CloudKind.baidu => '/',
        CloudKind.tianyi => '-11',
        CloudKind.pikpak => '',
        CloudKind.ali => 'root',
        CloudKind.xunlei => '',
        CloudKind.yidong => '/',
        _ => '0',
      };
  bool get supportsQr =>
      this == CloudKind.pan115 || this == CloudKind.quark;
  bool get supportsPassword =>
      this == CloudKind.pikpak ||
      this == CloudKind.pan123 ||
      this == CloudKind.xunlei;
  bool get supportsSms => this == CloudKind.xunlei;
  bool get supportsWebLogin =>
      this == CloudKind.yidong || this == CloudKind.tianyi;
  bool get isTokenKind =>
      this == CloudKind.pikpak ||
      this == CloudKind.ali ||
      this == CloudKind.pan123 ||
      this == CloudKind.xunlei;
  String get credentialLabel => switch (this) {
        CloudKind.pikpak => '粘贴 refresh_token（可选）',
        CloudKind.ali => '粘贴 refresh_token',
        CloudKind.pan123 => '粘贴 access token（可选）',
        CloudKind.xunlei => '粘贴 refresh_token（可选）',
        CloudKind.yidong => '粘贴 Authorization（可选）',
        CloudKind.tianyi => '粘贴 Cookie（可选）',
        _ => '粘贴 Cookie',
      };
  String get credentialHelp => switch (this) {
        CloudKind.pikpak =>
          '账号密码触发滑块人机验证时改用 refresh_token：网页版登录后在开发者工具的网络请求/本地存储里找 refresh_token。token 等同登录状态，不要发给任何人。',
        CloudKind.ali =>
          '获取方法：电脑浏览器登录阿里云盘网页版，按 F12 → Application → Local Storage → token，复制其中的 refresh_token（约 30 天失效）。不要发给任何人。',
        CloudKind.pan123 =>
          '账号密码触发验证码时改用 token：网页版登录后在开发者工具网络请求的 Authorization 头里复制 Bearer 后面的 token。不要发给任何人。',
        CloudKind.xunlei =>
          '短信/密码触发滑块人机验证时改用 refresh_token（抓包 xluser-ssl.xunlei.com/v1/auth/token 请求里的 refresh_token）。不要发给任何人。',
        CloudKind.yidong =>
          '网页登录捕获不到时可手动粘贴：电脑浏览器登录 yun.139.com，F12 网络里找 hcy/file/list 请求，复制 Authorization 头 Basic 后面的内容。不要发给任何人。',
        _ =>
          '获取方法：电脑浏览器登录网盘网页版，按 F12 打开开发者工具，在网络请求或 Application → Cookies 里复制整段 Cookie。Cookie 等同登录状态，不要发给任何人。',
      };
  String get loginHint => switch (this) {
        CloudKind.pan115 =>
          '推荐扫码：用 115 App 扫一扫确认。也可粘贴 Cookie（需含 UID、CID、SEID）。',
        CloudKind.quark =>
          '推荐扫码：用夸克 App 扫一扫确认。也可粘贴 Cookie（需含 __pus）。',
        CloudKind.uc => '粘贴 UC 网盘网页版 Cookie（需含 __pus）。',
        CloudKind.baidu =>
          '粘贴百度网盘网页版 Cookie（需含 BDUSS）。非会员播放会被百度限速，大文件可能拒绝直链。',
        CloudKind.tianyi =>
          '推荐网页登录：在官方页面扫码/短信/账号登录，登录后自动抓取 Cookie 保存。也可粘贴 Cookie（cloud.189.cn 整段，含 COOKIE_LOGIN_USER 或 SSON/cookieUserSession）。',
        CloudKind.pikpak =>
          '邮箱/手机号 + 密码登录（密码不保存，只存令牌）；触发滑块验证时改粘贴 refresh_token。',
        CloudKind.ali => '粘贴 refresh_token 登录（约 30 天失效，到期重新粘贴）。',
        CloudKind.pan123 =>
          '账号 + 密码登录（密码不保存，只存令牌）；触发验证码时改粘贴 access token。',
        CloudKind.xunlei =>
          '输入迅雷账号绑定的手机号，迅雷会向它发送验证码；也可账号密码登录（密码不保存）。',
        CloudKind.yidong =>
          '网页短信登录：在官方页面用手机号+验证码登录，登录后自动保存授权。',
      };
  String get cookieHint => switch (this) {
        CloudKind.pan115 => 'UID=...; CID=...; SEID=...',
        CloudKind.quark => '__pus=...; __kp=...; __kps=...',
        CloudKind.uc => '__pus=...',
        CloudKind.baidu => 'BDUSS=...; STOKEN=...',
        CloudKind.tianyi => 'COOKIE_LOGIN_USER=...; SSON=...（整段）',
        CloudKind.pikpak => 'refresh_token',
        CloudKind.ali => 'refresh_token',
        CloudKind.pan123 => 'access token',
        CloudKind.xunlei => 'refresh_token',
        CloudKind.yidong => 'Authorization（Basic 后面的内容）',
      };
}

CloudKind? cloudKindFromId(String s) {
  for (final k in CloudKind.values) {
    if (k.id == s) return k;
  }
  return null;
}

class CloudFile {
  final String id; // 目录 id / 文件 id（百度为路径）
  final String name;
  final int size;
  final bool isDir;
  final String extra; // 115 pickcode / 百度 fs_id，其余为空
  const CloudFile(this.id, this.name, this.size, this.isDir,
      [this.extra = '']);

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

/// 网盘容量（字节）：接口取到才有，取不到为 null 不编造。
class CloudQuota {
  final int used;
  final int total;
  const CloudQuota(this.used, this.total);
}

class CloudPlay {
  final String url;
  final Map<String, String> headers;
  const CloudPlay(this.url, this.headers);
}

/// 网盘登录已过期：list/play 统一抛这个，页面据此显示
/// 「登录已过期」+ 重新登录入口，而不是一串原始报错。
class CloudAuthExpiredException implements Exception {
  final CloudKind kind;
  final String detail;
  const CloudAuthExpiredException(this.kind, [this.detail = '']);
  @override
  String toString() =>
      '${kind.label}登录已过期，请重新登录${detail.isEmpty ? '' : '（$detail）'}';
}

class CloudDrives {
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
  static final Map<CloudKind, String> _cookies = {};

  /// 已确认过期的网盘（凭据还在、但服务端已拒绝）：
  /// 页面进门就显示「登录已过期」，不用等列表再失败一次。
  /// 重新登录成功（_saveCookie/_saveCred）自动清除。
  static final Set<CloudKind> _expired = {};
  static bool _loaded = false;

  /// 资源库卡片用：最近打开时间 / 上次取到的容量（落盘，
  /// 进资源库先显示旧值再后台刷新，不阻塞上屏）。
  static final Map<CloudKind, int> _lastOpened = {};

  /// 最近一次登录成功时间（落盘，资源库卡片显示用）。
  /// 只在真登录成功时记；凭据刷新/槽位切换不算登录。
  /// 存量已登录无记录 = 0，卡片不显示时间、不编造。
  static final Map<CloudKind, int> _lastLogin = {};
  static final Map<CloudKind, CloudQuota> _quotaCache = {};
  static final Map<CloudKind, int> _quotaAt = {};

  static String _key(CloudKind k) => 'cloud_${k.id}_cookie';
  static String _expiredKey(CloudKind k) => 'cloud_${k.id}_expired';

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final p = await SharedPreferences.getInstance();
    for (final k in CloudKind.values) {
      _cookies[k] = p.getString(_key(k)) ?? '';
      if (p.getBool(_expiredKey(k)) == true &&
          (_cookies[k] ?? '').isNotEmpty) {
        _expired.add(k);
      }
      _lastOpened[k] = p.getInt('cloud_${k.id}_last_opened') ?? 0;
      _lastLogin[k] = p.getInt('cloud_${k.id}_last_login') ?? 0;
      final qu = p.getInt('cloud_${k.id}_quota_used') ?? 0;
      final qt = p.getInt('cloud_${k.id}_quota_total') ?? 0;
      if (qt > 0) _quotaCache[k] = CloudQuota(qu, qt);
      _quotaAt[k] = p.getInt('cloud_${k.id}_quota_at') ?? 0;
    }
  }

  static bool loggedIn(CloudKind k) => (_cookies[k] ?? '').isNotEmpty;

  /// 登录凭据还在但已被服务端确认过期。
  static bool authExpired(CloudKind k) =>
      loggedIn(k) && _expired.contains(k);

  static int lastOpenedMs(CloudKind k) => _lastOpened[k] ?? 0;

  static int lastLoginMs(CloudKind k) => _lastLogin[k] ?? 0;

  /// 登录成功后记时间（各登录入口验证通过后调用）。
  static Future<void> _markLoggedIn(CloudKind k) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    _lastLogin[k] = now;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt('cloud_${k.id}_last_login', now);
    } catch (_) {}
  }

  /// 多账号槽位切换时恢复该账号自己的登录时间
  /// （不算新登录，只是把记录换回对应账号）。
  static Future<void> setLastLoginMs(CloudKind k, int ms) async {
    await load();
    _lastLogin[k] = ms;
    try {
      final p = await SharedPreferences.getInstance();
      if (ms > 0) {
        await p.setInt('cloud_${k.id}_last_login', ms);
      } else {
        await p.remove('cloud_${k.id}_last_login');
      }
    } catch (_) {}
  }

  static Future<void> markOpened(CloudKind k) async {
    await load();
    final now = DateTime.now().millisecondsSinceEpoch;
    _lastOpened[k] = now;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt('cloud_${k.id}_last_opened', now);
    } catch (_) {}
  }

  /// 上次取到的容量（可能为旧值），无则 null。
  static CloudQuota? cachedQuota(CloudKind k) =>
      loggedIn(k) ? _quotaCache[k] : null;

  static int _num(Object? v) =>
      v is num ? v.toInt() : int.tryParse('${v ?? ''}') ?? 0;

  static Map<String, dynamic> _map(Object? v) =>
      v is Map ? v.cast<String, dynamic>() : const {};

  /// 拉容量：能取的家走各自网页端同款接口（115 index_info、
  /// 夸克/UC member、百度 api/quota、天翼 getUserSizeInfo、
  /// PikPak/迅雷 drive about、阿里 getSpaceInfo、123 user/info）；
  /// 移动无已确认接口返回 null。失败不抛（卡片保留旧值），
  /// 过期类失败标记过期让卡片亮红点。10 分钟内不重复拉。
  static Future<CloudQuota?> quota(CloudKind k,
      {bool force = false}) async {
    await load();
    if (!loggedIn(k)) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force &&
        _quotaCache.containsKey(k) &&
        now - (_quotaAt[k] ?? 0) < 10 * 60 * 1000) {
      return _quotaCache[k];
    }
    try {
      final q = await _fetchQuota(k);
      if (q != null && q.total > 0) {
        _quotaCache[k] = q;
        _quotaAt[k] = now;
        if (_expired.contains(k)) await _setExpired(k, false);
        try {
          final p = await SharedPreferences.getInstance();
          await p.setInt('cloud_${k.id}_quota_used', q.used);
          await p.setInt('cloud_${k.id}_quota_total', q.total);
          await p.setInt('cloud_${k.id}_quota_at', now);
        } catch (_) {}
        return q;
      }
    } catch (e) {
      if (isAuthExpiredError(e)) await _setExpired(k, true);
    }
    return _quotaCache[k];
  }

  static Future<CloudQuota?> _fetchQuota(CloudKind k) async {
    switch (k) {
      case CloudKind.pan115:
        final j = await _getJson(
            k, 'https://webapi.115.com/files/index_info');
        if (j['state'] != true) {
          throw Exception('${j['error'] ?? '115 登录已过期，请重新登录'}');
        }
        final space = _map(_map(j['data'])['space_info']);
        return CloudQuota(_num(_map(space['all_use'])['size']),
            _num(_map(space['all_total'])['size']));
      case CloudKind.quark:
      case CloudKind.uc:
        Object? lastErr;
        for (final pr in _prVariants(k)) {
          try {
            final j = await _getJson(
                k,
                'https://${_quarkHost(k)}/1/clouddrive/member'
                '?pr=$pr&fr=pc&uc_param_str=&fetch_subscribe=true'
                '&fetch_identity=true&_ch=home',
                referer: _quarkReferer(k));
            if ((j['code'] as num?)?.toInt() != 0) {
              throw Exception('${j['message'] ?? '${k.label} 登录已过期'}');
            }
            final d = _map(j['data']);
            return CloudQuota(
                _num(d['use_capacity']), _num(d['total_capacity']));
          } catch (e) {
            lastErr = e;
          }
        }
        throw Exception(_clean(lastErr ?? '${k.label} 容量失败'));
      case CloudKind.baidu:
        final j = await _getJson(
            k,
            'https://pan.baidu.com/api/quota?checkfree=1&checkexpire=1',
            referer: 'https://pan.baidu.com/');
        if ((j['errno'] as num?)?.toInt() != 0) {
          throw Exception('百度登录已过期，请重新粘贴 Cookie');
        }
        return CloudQuota(_num(j['used']), _num(j['total']));
      case CloudKind.tianyi:
        final j = await _getJson(
            k,
            'https://cloud.189.cn/api/portal/getUserSizeInfo.action',
            referer: 'https://cloud.189.cn/web/main/file/folder/-11');
        final cap = _map(j['cloudCapacityInfo']);
        if (cap.isEmpty) {
          throw Exception('天翼登录已过期，请重新登录');
        }
        return CloudQuota(_num(cap['usedSize']), _num(cap['totalSize']));
      case CloudKind.pikpak:
        final j =
            await _ppRequest('https://api-drive.mypikpak.com/drive/v1/about');
        final q = _map(j['quota']);
        return CloudQuota(_num(q['usage']), _num(q['limit']));
      case CloudKind.ali:
        if ('${_cred(k)['access_token'] ?? ''}'.isEmpty) {
          await _aliRefresh();
        }
        final j = await _aliRequest(
            'https://api.aliyundrive.com/adrive/v1/user/getSpaceInfo',
            const {});
        final info = _map(j['personal_space_info']);
        return CloudQuota(_num(info['used_size']), _num(info['total_size']));
      case CloudKind.pan123:
        final resp = await http
            .get(Uri.parse('https://yun.123pan.com/b/api/user/info'),
                headers: _pan123Headers())
            .timeout(const Duration(seconds: 20));
        final d = _pan123Data(_decode(resp, '123 云盘'));
        final total = _num(d['SpacePermanent']) + _num(d['SpaceTemp']);
        return CloudQuota(_num(d['SpaceUsed']),
            total > 0 ? total : _num(d['SpaceAll']));
      case CloudKind.xunlei:
        final j =
            await _xlRequest('https://x-api-pan.xunlei.com/drive/v1/about');
        final q = _map(j['quota']);
        return CloudQuota(_num(q['usage']), _num(q['limit']));
      case CloudKind.yidong:
        return null;
    }
  }

  static Future<void> _setExpired(CloudKind k, bool v) async {
    if (v) {
      _expired.add(k);
    } else {
      _expired.remove(k);
    }
    try {
      final p = await SharedPreferences.getInstance();
      if (v) {
        await p.setBool(_expiredKey(k), true);
      } else {
        await p.remove(_expiredKey(k));
      }
    } catch (_) {}
  }

  /// 报错是否属于「登录过期」：各家文案不一，统一判定。
  /// 网络失败、风控/验证码/滑块不算过期（重新登录也解不了，
  /// 不能误报）；「可能过期或被风控」的含糊文案只有带
  /// 401/403 时才算。
  static bool isAuthExpiredError(Object e) {
    if (e is CloudAuthExpiredException) return true;
    final s = '$e';
    final lower = s.toLowerCase();
    if (lower.contains('timeout') ||
        lower.contains('socketexception') ||
        lower.contains('handshake') ||
        s.contains('网络')) {
      return false;
    }
    if (s.contains('验证码') || s.contains('滑块') || s.contains('人机')) {
      return false;
    }
    if (s.contains('可能') && s.contains('风控')) {
      return s.contains('401') || s.contains('403');
    }
    return s.contains('登录已过期') ||
        s.contains('已过期') ||
        s.contains('过期，请重新') ||
        s.contains('请重新登录') ||
        s.contains('请重新粘贴') ||
        s.contains('无效或已过期') ||
        s.contains('refresh_token 无效') ||
        s.contains('未登录') ||
        lower.contains('http 401') ||
        lower.contains('http 403') ||
        lower.contains('unauthorized') ||
        lower.contains('invalidsession') ||
        lower.contains('session expired') ||
        lower.contains('token expired') ||
        lower.contains('accesstokenexpired');
  }

  /// list/play 失败统一出口：过期类报错标记过期并转
  /// CloudAuthExpiredException，其余原样抛。
  static Future<T> _guard<T>(CloudKind k, Future<T> Function() run) async {
    try {
      final r = await run();
      if (_expired.contains(k)) await _setExpired(k, false);
      return r;
    } catch (e) {
      if (isAuthExpiredError(e)) {
        await _setExpired(k, true);
        throw CloudAuthExpiredException(k, _clean(e));
      }
      rethrow;
    }
  }

  static Future<void> _saveCookie(CloudKind k, String cookie) async {
    _cookies[k] = cookie;
    final p = await SharedPreferences.getInstance();
    await p.setString(_key(k), cookie);
    if (cookie.isNotEmpty) await _setExpired(k, false);
  }

  static Future<void> logout(CloudKind k) async {
    await load();
    _cookies[k] = '';
    _expired.remove(k);
    final p = await SharedPreferences.getInstance();
    await p.remove(_key(k));
    await p.remove(_expiredKey(k));
    _quotaCache.remove(k);
    _quotaAt.remove(k);
    _lastLogin.remove(k);
    await p.remove('cloud_${k.id}_quota_used');
    await p.remove('cloud_${k.id}_quota_total');
    await p.remove('cloud_${k.id}_quota_at');
    await p.remove('cloud_${k.id}_last_login');
  }

  /// 多账号实例凭据槽位切换用（library_instances.dart）：
  /// 导出/换入当前单例凭据。凭据只在本机槽位间移动，
  /// 不写日志、不进备份。换入空凭据 = 该账号未登录状态。
  static String exportCredential(CloudKind k) => _cookies[k] ?? '';

  static Future<void> importCredential(CloudKind k, String cred) async {
    await load();
    if (cred.isEmpty) {
      await logout(k);
      return;
    }
    // 换账号后旧容量缓存作废，避免卡片串账号显示
    _quotaCache.remove(k);
    _quotaAt.remove(k);
    final p = await SharedPreferences.getInstance();
    await p.remove('cloud_${k.id}_quota_used');
    await p.remove('cloud_${k.id}_quota_total');
    await p.remove('cloud_${k.id}_quota_at');
    await _saveCookie(k, cred);
  }

  /// 规范化粘贴的 Cookie：容忍整段请求头、Cookie: 前缀、JSON、
  /// Set-Cookie 属性项、换行分隔与重复项（保留最后一项）。
  /// 天翼新网页登录常只给 SSON/LT/cookieUserSession、没有
  /// COOKIE_LOGIN_USER，整段保留，靠会话刷新换取云盘会话。
  static String _normalizePastedCookie(String raw) {
    var s = raw.trim();
    if (s.startsWith('{')) {
      try {
        final j = (jsonDecode(s) as Map).cast<String, dynamic>();
        final v = j['cookie'] ?? j['Cookie'] ?? j['cookies'];
        if (v is String && v.isNotEmpty) {
          s = v.trim();
        } else if (v is Map && v.isNotEmpty) {
          s = v.entries.map((e) => '${e.key}=${e.value}').join('; ');
        }
      } catch (_) {}
    }
    // 粘了整段请求头时只取 Cookie 那一行。
    for (final line in s.split(RegExp(r'[\r\n]+'))) {
      final m = RegExp(r'^\s*cookie\s*:\s*(.+)$', caseSensitive: false)
          .firstMatch(line.trim());
      if (m != null) {
        s = m.group(1)!.trim();
        break;
      }
    }
    s = s
        .replaceFirst(RegExp(r'^cookie\s*:\s*', caseSensitive: false), '')
        .replaceAll(RegExp(r'[\r\n\t]+'), '; ')
        .trim()
        .replaceAll(RegExp(r'''^["']|["']$'''), '');
    const attrs = {
      'expires', 'path', 'domain', 'max-age', 'secure', 'httponly',
      'samesite', 'priority', 'partitioned'
    };
    final out = <String, String>{};
    for (final part in s.split(';')) {
      final p = part.trim();
      final eq = p.indexOf('=');
      if (eq <= 0) continue;
      final name = p.substring(0, eq).trim();
      if (!RegExp(r'^[A-Za-z0-9_.\-]+$').hasMatch(name)) continue;
      if (attrs.contains(name.toLowerCase())) continue;
      var value = p.substring(eq + 1).trim();
      value = value.replaceAll(RegExp(r'''^["']|["']$'''), '');
      out[name] = value;
    }
    if (out.isEmpty) return s;
    return out.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// 把响应 Set-Cookie 合并进现有 Cookie 串（空值视为删除）。
  static String _mergeSetCookie(String current, String? setCookie) {
    if (setCookie == null || setCookie.isEmpty) return current;
    final out = <String, String>{};
    for (final part in current.split(';')) {
      final p = part.trim();
      final eq = p.indexOf('=');
      if (eq > 0) out[p.substring(0, eq).trim()] = p.substring(eq + 1).trim();
    }
    const attrs = {
      'expires', 'path', 'domain', 'max-age', 'secure', 'httponly',
      'samesite', 'priority', 'partitioned'
    };
    for (final m in RegExp(r'(?:^|, )([A-Za-z0-9_.\-]+)=([^;,]*)')
        .allMatches(setCookie)) {
      final name = m.group(1)!;
      if (attrs.contains(name.toLowerCase())) continue;
      final value = m.group(2)!.trim();
      if (value.isEmpty) {
        out.remove(name);
      } else {
        out[name] = value;
      }
    }
    return out.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// 粘贴 Cookie/token 登录：先用它拉一次根目录，成功才保存。
  static Future<void> loginWithCookie(CloudKind k, String raw) async {
    await load();
    var cookie = raw.trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
    if (!k.isTokenKind && k != CloudKind.yidong) {
      cookie = _normalizePastedCookie(raw);
    }
    if (k.isTokenKind) {
      // 容忍整段 JSON / Bearer 前缀粘贴，只取 token 本身。
      cookie = cookie.replaceFirst(RegExp(r'^Bearer\s+', caseSensitive: false), '');
      if (cookie.startsWith('{')) {
        try {
          final j = (jsonDecode(cookie) as Map).cast<String, dynamic>();
          cookie = '${j['refresh_token'] ?? j['access_token'] ?? j['token'] ?? ''}';
        } catch (_) {}
      }
      cookie = cookie.trim().replaceAll(RegExp(r'''^["']|["']$'''), '');
      if (cookie.isEmpty) throw Exception('先粘贴 ${k.cookieHint}');
    } else if (cookie.isEmpty ||
        (k != CloudKind.yidong && !cookie.contains('='))) {
      throw Exception('Cookie 格式不对，应形如 ${k.cookieHint}');
    }
    final prev = _cookies[k] ?? '';
    final prevExpired = _expired.contains(k);
    try {
      switch (k) {
        case CloudKind.ali:
          _cookies[k] = jsonEncode({'refresh_token': cookie});
          await _aliRefresh();
        case CloudKind.pikpak:
          _cookies[k] = jsonEncode({'refresh_token': cookie});
          await _pikpakRefresh();
        case CloudKind.pan123:
          _cookies[k] = jsonEncode({'access_token': cookie});
        case CloudKind.xunlei:
          _cookies[k] = jsonEncode({'refresh_token': cookie});
          await _xunleiRefresh();
        case CloudKind.yidong:
          _cookies[k] = cookie.replaceFirst(
              RegExp(r'^Basic\s+', caseSensitive: false), '');
        default:
          _cookies[k] = cookie;
      }
      await list(k, k.rootId);
    } catch (e) {
      _cookies[k] = prev;
      // 失败的是新粘贴的凭据，旧凭据的过期标记恢复原状。
      await _setExpired(k, prevExpired && prev.isNotEmpty);
      final msg = _clean(e);
      // 已带确切原因的（天翼会话未建立、缺登录项等）原样透传，
      // 网络失败也不误报成 Cookie 过期。
      if (msg.contains('会话未建立') ||
          msg.contains('没有天翼登录项') ||
          msg.contains('TimeoutException') ||
          msg.contains('SocketException') ||
          msg.contains('HandshakeException')) {
        throw Exception(msg.contains('Exception')
            ? '网络请求失败，未能验证 Cookie（不是过期结论）：$msg'
            : msg);
      }
      throw Exception(
          '${k.isTokenKind ? k.cookieHint : 'Cookie'} 无效或已过期：$msg');
    }
    await _saveCookie(k, _cookies[k]!);
    await _markLoggedIn(k);
  }

  /// 账号密码登录（PikPak / 123）。密码只用于当次请求，不落盘。
  static Future<void> loginWithPassword(
      CloudKind k, String username, String password) async {
    await load();
    if (username.trim().isEmpty || password.isEmpty) {
      throw Exception('先填账号和密码');
    }
    final prev = _cookies[k] ?? '';
    final prevExpired = _expired.contains(k);
    try {
      switch (k) {
        case CloudKind.pikpak:
          await _pikpakSignIn(username.trim(), password);
        case CloudKind.pan123:
          await _pan123SignIn(username.trim(), password);
        case CloudKind.xunlei:
          await _xunleiSignIn(username.trim(), password);
        default:
          throw Exception('${k.label} 不支持账号密码登录');
      }
      await list(k, k.rootId);
    } catch (e) {
      _cookies[k] = prev;
      await _setExpired(k, prevExpired && prev.isNotEmpty);
      rethrow;
    }
    await _saveCookie(k, _cookies[k]!);
    await _markLoggedIn(k);
  }

  /// token 类网盘的凭据 JSON（access/refresh token 等）。
  static Map<String, dynamic> _cred(CloudKind k) {
    try {
      final v = jsonDecode(_cookies[k] ?? '');
      if (v is Map) return v.cast<String, dynamic>();
    } catch (_) {}
    return {};
  }

  static Future<void> _saveCred(
      CloudKind k, Map<String, dynamic> cred) async {
    _cookies[k] = jsonEncode(cred);
    final p = await SharedPreferences.getInstance();
    await p.setString(_key(k), _cookies[k]!);
    await _setExpired(k, false);
  }

  static String _clean(Object e) =>
      '$e'.replaceFirst('Exception: ', '');

  static Map<String, String> _headers(CloudKind k,
      {bool json = false, String? referer}) {
    return {
      'User-Agent': _ua,
      'Accept': 'application/json, text/plain, */*',
      if (json) 'Content-Type': 'application/json',
      if (referer != null) 'Referer': referer,
      if (!k.isTokenKind && (_cookies[k] ?? '').isNotEmpty)
        'Cookie': _cookies[k]!,
    };
  }

  static Future<Map<String, dynamic>> _getJson(
      CloudKind k, String url,
      {String? referer, Map<String, String>? extraHeaders}) async {
    final resp = await http
        .get(Uri.parse(url),
            headers: {..._headers(k, referer: referer), ...?extraHeaders})
        .timeout(const Duration(seconds: 30));
    return _decode(resp, k.label);
  }

  static Future<Map<String, dynamic>> _postJson(
      CloudKind k, String url, Object body,
      {String? referer}) async {
    final resp = await http
        .post(Uri.parse(url),
            headers: _headers(k, json: true, referer: referer),
            body: jsonEncode(body))
        .timeout(const Duration(seconds: 30));
    return _decode(resp, k.label);
  }

  static Map<String, dynamic> _decode(http.Response resp, String label) {
    try {
      final v = jsonDecode(utf8.decode(resp.bodyBytes));
      if (v is Map) return v.cast<String, dynamic>();
    } catch (_) {}
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw Exception('$label 登录已过期（HTTP ${resp.statusCode}），请重新登录');
    }
    throw Exception('$label 返回异常（HTTP ${resp.statusCode}），'
        '可能登录已过期或被风控');
  }

  /// 从 Set-Cookie 头提取 name=value 对（跳过属性项）。
  static String _cookiesFrom(http.Response resp) {
    final raw = resp.headers['set-cookie'] ?? '';
    const attrs = {
      'expires', 'path', 'domain', 'max-age', 'secure', 'httponly',
      'samesite'
    };
    final out = <String, String>{};
    for (final m in RegExp(r'(?:^|, )([A-Za-z0-9_\-]+)=([^;,]*)')
        .allMatches(raw)) {
      final name = m.group(1)!;
      if (attrs.contains(name.toLowerCase())) continue;
      out[name] = m.group(2)!;
    }
    return out.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  static List<CloudFile> _sorted(List<CloudFile> l) {
    l.sort((a, b) {
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    return l;
  }

  // ================= 扫码登录（115 / 夸克） =================

  /// 返回 (二维码内容, 轮询凭据)。凭据只在内存里用，不落盘。
  static Future<(String, String)> qrCode(CloudKind k) async {
    await load();
    switch (k) {
      case CloudKind.pan115:
        final ts = DateTime.now().millisecondsSinceEpoch;
        final j = await _getJson(k,
            'https://qrcodeapi.115.com/api/1.0/alipaymini/1.0/token/?_=$ts');
        final d = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
        final uid = '${d['uid'] ?? ''}';
        if (uid.isEmpty) throw Exception('获取 115 登录二维码失败');
        // 轮询凭据打包 uid|time|sign
        return (
          '${d['qrcode'] ?? 'https://115.com/scan/dg-$uid'}',
          '$uid|${d['time'] ?? ''}|${d['sign'] ?? ''}'
        );
      case CloudKind.quark:
        final reqId =
            'sorce${DateTime.now().millisecondsSinceEpoch}';
        final j = await _getJson(
            k,
            'https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin'
            '?client_id=532&v=1.2&request_id=$reqId');
        final members =
            ((j['data'] as Map?)?['members'] as Map?)
                    ?.cast<String, dynamic>() ??
                {};
        final token = '${members['token'] ?? ''}';
        if (token.isEmpty) throw Exception('获取夸克登录二维码失败');
        return ('https://su.quark.cn/4_eMHBJ?token=$token', token);
      default:
        throw Exception('${k.label} 不支持扫码登录');
    }
  }

  /// 轮询一次：true=已登录并保存 Cookie，false=等待扫码/确认。
  static Future<bool> pollQr(CloudKind k, String cred) async {
    switch (k) {
      case CloudKind.pan115:
        final parts = cred.split('|');
        if (parts.length != 3) throw Exception('二维码凭据失效，请刷新');
        final ts = DateTime.now().millisecondsSinceEpoch;
        final j = await _getJson(
            k,
            'https://qrcodeapi.115.com/get/status/?uid=${parts[0]}'
            '&time=${parts[1]}&sign=${parts[2]}&_=$ts');
        final d = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
        final status = (d['status'] as num?)?.toInt() ?? 0;
        if (status == 0 || status == 1) return false; // 等待/已扫待确认
        if (status != 2) throw Exception('二维码已失效，请刷新');
        final resp = await http.post(
          Uri.parse(
              'https://passportapi.115.com/app/1.0/alipaymini/1.0/login/qrcode/'),
          headers: {
            'User-Agent': _ua,
            'Content-Type': 'application/x-www-form-urlencoded',
          },
          body: {'account': parts[0], 'app': 'alipaymini'},
        ).timeout(const Duration(seconds: 30));
        final lj = _decode(resp, '115');
        final ld = (lj['data'] as Map?)?.cast<String, dynamic>() ?? {};
        final ck = (ld['cookie'] as Map?)?.cast<String, dynamic>() ?? {};
        final cookie = [
          for (final name in ['UID', 'CID', 'SEID', 'KID'])
            if ('${ck[name] ?? ''}'.isNotEmpty) '$name=${ck[name]}'
        ].join('; ');
        if (!cookie.contains('UID=')) {
          throw Exception('${lj['error'] ?? '115 扫码登录失败'}');
        }
        await _saveCookie(k, cookie);
        await _markLoggedIn(k);
        return true;
      case CloudKind.quark:
        final reqId =
            'sorce${DateTime.now().millisecondsSinceEpoch}';
        final j = await _getJson(
            k,
            'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken'
            '?client_id=532&v=1.2&request_id=$reqId&token=$cred');
        final members =
            ((j['data'] as Map?)?['members'] as Map?)
                    ?.cast<String, dynamic>() ??
                {};
        final ticket = '${members['service_ticket'] ?? ''}';
        if (ticket.isEmpty) {
          final msg = '${members['message'] ?? j['message'] ?? ''}';
          if (msg.contains('expire') || msg.contains('过期')) {
            throw Exception('二维码已失效，请刷新');
          }
          return false;
        }
        final resp = await http.get(
          Uri.parse(
              'https://pan.quark.cn/account/info?st=$ticket&lw=scan'),
          headers: {'User-Agent': _ua},
        ).timeout(const Duration(seconds: 30));
        final cookie = _cookiesFrom(resp);
        if (!cookie.contains('__pus=')) {
          throw Exception('夸克扫码登录失败，未拿到登录 Cookie');
        }
        await _saveCookie(k, cookie);
        await _markLoggedIn(k);
        return true;
      default:
        throw Exception('${k.label} 不支持扫码登录');
    }
  }

  // ================= 文件列表 =================

  static Future<List<CloudFile>> list(CloudKind k, String parentId) async {
    await load();
    return _guard(k, () async {
    switch (k) {
      case CloudKind.pan115:
        return _list115(parentId);
      case CloudKind.quark:
      case CloudKind.uc:
        return _listQuarkUc(k, parentId);
      case CloudKind.baidu:
        return _listBaidu(parentId);
      case CloudKind.tianyi:
        return _listTianyi(parentId);
      case CloudKind.pikpak:
        return _listPikpak(parentId);
      case CloudKind.ali:
        return _listAli(parentId);
      case CloudKind.pan123:
        return _listPan123(parentId);
      case CloudKind.xunlei:
        return _listXunlei(parentId);
      case CloudKind.yidong:
        return _listYidong(parentId);
    }
    });
  }

  static Future<List<CloudFile>> _list115(String cid) async {
    final out = <CloudFile>[];
    for (var offset = 0; offset < 10000; offset += 500) {
      final j = await _getJson(
          CloudKind.pan115,
          'https://webapi.115.com/files?aid=1&cid=$cid&o=user_ptime'
          '&asc=0&offset=$offset&show_dir=1&limit=500&code=&scid='
          '&snap=0&natsort=1&record_open_time=1&format=json');
      if (j['state'] != true) {
        throw Exception('${j['error'] ?? '115 登录已过期，请重新登录'}');
      }
      final data = (j['data'] as List?) ?? [];
      for (final e in data) {
        final m = (e as Map).cast<String, dynamic>();
        final fid = '${m['fid'] ?? ''}';
        final isDir = fid.isEmpty;
        out.add(CloudFile(
          isDir ? '${m['cid'] ?? ''}' : fid,
          '${m['n'] ?? ''}',
          (m['s'] as num?)?.toInt() ?? 0,
          isDir,
          '${m['pc'] ?? ''}',
        ));
      }
      final count = (j['count'] as num?)?.toInt() ?? out.length;
      if (data.length < 500 || out.length >= count) break;
    }
    return _sorted(out);
  }

  static String _quarkHost(CloudKind k) =>
      k == CloudKind.quark ? 'drive-pc.quark.cn' : 'drive-pc.uc.cn';
  static String _quarkReferer(CloudKind k) =>
      k == CloudKind.quark ? 'https://pan.quark.cn/' : 'https://drive.uc.cn/';

  /// 夸克 pr=ucpro 已确认；UC 的 pr 未真机验证，逐个试。
  static List<String> _prVariants(CloudKind k) =>
      k == CloudKind.quark ? ['ucpro'] : ['ucpro', 'UCBrowser'];

  static Future<List<CloudFile>> _listQuarkUc(
      CloudKind k, String fid) async {
    Object? lastErr;
    for (final pr in _prVariants(k)) {
      try {
        final out = <CloudFile>[];
        for (var page = 1; page <= 50; page++) {
          final j = await _getJson(
              k,
              'https://${_quarkHost(k)}/1/clouddrive/file/sort'
              '?pr=$pr&fr=pc&uc_param_str=&pdir_fid=$fid'
              '&_page=$page&_size=200&_fetch_total=1&_fetch_sub_dirs=0'
              '&_sort=file_type:asc,updated_at:desc',
              referer: _quarkReferer(k));
          if ((j['code'] as num?)?.toInt() != 0) {
            throw Exception('${j['message'] ?? '${k.label} 登录已过期'}');
          }
          final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
          final list = (data['list'] as List?) ?? [];
          for (final e in list) {
            final m = (e as Map).cast<String, dynamic>();
            out.add(CloudFile(
              '${m['fid'] ?? ''}',
              '${m['file_name'] ?? ''}',
              (m['size'] as num?)?.toInt() ?? 0,
              m['dir'] == true,
            ));
          }
          final total =
              ((j['metadata'] as Map?)?['_total'] as num?)?.toInt() ??
                  out.length;
          if (list.length < 200 || out.length >= total) break;
        }
        return _sorted(out);
      } catch (e) {
        lastErr = e;
      }
    }
    throw Exception(_clean(lastErr ?? '${k.label} 列表失败'));
  }

  static Future<List<CloudFile>> _listBaidu(String dir) async {
    final out = <CloudFile>[];
    for (var start = 0; start < 10000; start += 1000) {
      final j = await _getJson(
          CloudKind.baidu,
          'https://pan.baidu.com/rest/2.0/xpan/file?method=list'
          '&dir=${Uri.encodeQueryComponent(dir)}&order=name&desc=0'
          '&start=$start&limit=1000&web=1&channel=chunlei'
          '&app_id=250528&clienttype=0',
          referer: 'https://pan.baidu.com/');
      final errno = (j['errno'] as num?)?.toInt() ?? -1;
      if (errno != 0) {
        throw Exception(errno == -6 || errno == 111
            ? '百度登录已过期，请重新粘贴 Cookie'
            : '百度列表失败（errno $errno）');
      }
      final list = (j['list'] as List?) ?? [];
      for (final e in list) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile(
          '${m['path'] ?? ''}',
          '${m['server_filename'] ?? ''}',
          (m['size'] as num?)?.toInt() ?? 0,
          (m['isdir'] as num?)?.toInt() == 1,
          '${m['fs_id'] ?? ''}',
        ));
      }
      if (list.length < 1000) break;
    }
    return _sorted(out);
  }

  static bool _tianyiSessionError(Object e) {
    final s = '$e';
    return s.contains('InvalidSessionKey') ||
        s.contains('Session') ||
        s.contains('登录已过期') ||
        s.contains('HTTP 401') ||
        s.contains('HTTP 302');
  }

  static String _tianyiSessionHint(Object e) =>
      '天翼会话未建立（${_clean(e)}）：这段 Cookie 没被 cloud.189.cn 认下，'
      '多半复制不完整、只复制了 www.189.cn 的，或网页端已退出。'
      '请退出后用「网页登录」重新登录，或重新登录 cloud.189.cn 后'
      '立刻复制该站请求头里整段 Cookie'
      '（含 COOKIE_LOGIN_USER 或 SSON/cookieUserSession）再粘贴。';

  /// 用现有 Cookie 走一遍 cloud.189.cn 登录重定向链换取云盘会话。
  /// 新网页登录常只有 SSON/LT 等 .e.189.cn 登录项、没有
  /// COOKIE_LOGIN_USER，直接调 listFiles 会报 InvalidSessionKey，
  /// 看起来像“新 Cookie 过期”；经 loginUrl 跳转后服务器会
  /// Set-Cookie 下发 COOKIE_LOGIN_USER/cookieUserSession。
  /// 只改内存中的 Cookie，成功后由调用方决定是否落盘。
  static Future<void> _tianyiRefreshSession() async {
    final cookie = _cookies[CloudKind.tianyi] ?? '';
    if (!cookie.contains('COOKIE_LOGIN_USER=') &&
        !cookie.contains('SSON=') &&
        !cookie.contains('cookieUserSession=')) {
      throw Exception('这段 Cookie 里没有天翼登录项'
          '（COOKIE_LOGIN_USER/SSON/cookieUserSession），多半复制错站点了：'
          '推荐改用「网页登录」自动抓取；或在 cloud.189.cn 登录后'
          '复制该站请求头里整段 Cookie，不要只复制 www.189.cn 的。');
    }
    final r = Random.secure();
    final browserId =
        List.generate(32, (_) => '0123456789abcdef'[r.nextInt(16)]).join();
    var url = Uri.parse('https://cloud.189.cn/api/portal/loginUrl.action'
        '?redirectURL=https%3A%2F%2Fcloud.189.cn%2Fweb%2Fredirect.html'
        '%3FreturnURL%3D%2Fmain.action'
        '&defaultSaveName=3&defaultSaveNameCheck=uncheck'
        '&browserId=$browserId');
    final client = http.Client();
    try {
      for (var i = 0; i < 12; i++) {
        final req = http.Request('GET', url)
          ..followRedirects = false
          ..headers.addAll({
            'User-Agent': _ua,
            'Accept':
                'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8',
            'Referer': 'https://cloud.189.cn/',
            if ((_cookies[CloudKind.tianyi] ?? '').isNotEmpty)
              'Cookie': _cookies[CloudKind.tianyi]!,
          });
        final resp =
            await client.send(req).timeout(const Duration(seconds: 20));
        await resp.stream.drain<void>();
        _cookies[CloudKind.tianyi] = _mergeSetCookie(
            _cookies[CloudKind.tianyi] ?? '', resp.headers['set-cookie']);
        final loc = resp.headers['location'] ?? '';
        if (resp.statusCode < 300 || resp.statusCode >= 400 || loc.isEmpty) {
          break;
        }
        url = url.resolve(loc);
      }
    } finally {
      client.close();
    }
  }

  static Future<List<CloudFile>> _listTianyi(String folderId) async {
    try {
      return await _listTianyiOnce(folderId);
    } catch (e) {
      if (!_tianyiSessionError(e)) rethrow;
      await _tianyiRefreshSession();
      try {
        final out = await _listTianyiOnce(folderId);
        await _saveCookie(
            CloudKind.tianyi, _cookies[CloudKind.tianyi] ?? '');
        return out;
      } catch (e2) {
        if (_tianyiSessionError(e2)) {
          throw Exception(_tianyiSessionHint(e2));
        }
        rethrow;
      }
    }
  }

  static Future<List<CloudFile>> _listTianyiOnce(String folderId) async {
    final out = <CloudFile>[];
    for (var page = 1; page <= 50; page++) {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final j = await _getJson(
          CloudKind.tianyi,
          'https://cloud.189.cn/api/open/file/listFiles.action'
          '?noCache=$ts&pageNum=$page&pageSize=200&mediaType=0'
          '&folderId=$folderId&iconOption=5&orderBy=lastOpTime'
          '&descending=true&recursive=0',
          referer: 'https://cloud.189.cn/web/main/file/folder/-11',
          extraHeaders: const {
            'Accept': 'application/json;charset=UTF-8',
            'X-Requested-With': 'XMLHttpRequest',
          });
      final err =
          '${j['errorCode'] ?? j['errorcode'] ?? j['res_code'] ?? ''}';
      final msg =
          '${j['errorMsg'] ?? j['errorMessage'] ?? j['res_message'] ?? j['message'] ?? ''}';
      if (j['fileListAO'] == null && err.isNotEmpty && err != '0') {
        throw Exception(err == 'InvalidSessionKey' || err.contains('Session')
            ? '天翼登录已过期（$err）'
            : '天翼列表失败（$err $msg）');
      }
      if (j['fileListAO'] == null) {
        throw Exception('天翼列表返回异常（没有 fileListAO'
            '${err.isEmpty ? '' : '，$err $msg'}），可能被风控或接口变化');
      }
      final ao = (j['fileListAO'] as Map).cast<String, dynamic>();
      final folders = (ao['folderList'] as List?) ?? [];
      final files = (ao['fileList'] as List?) ?? [];
      for (final e in folders) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile('${m['id'] ?? ''}', '${m['name'] ?? ''}', 0, true));
      }
      for (final e in files) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile('${m['id'] ?? ''}', '${m['name'] ?? ''}',
            (m['size'] as num?)?.toInt() ?? 0, false));
      }
      final count = (ao['count'] as num?)?.toInt() ?? out.length;
      if (folders.length + files.length < 200 || out.length >= count) {
        break;
      }
    }
    return _sorted(out);
  }

  // ================= 播放直链 =================

  /// 现取现用（直链有时效）。headers 只含直连官方域名所需项。
  static Future<CloudPlay> play(CloudKind k, CloudFile f) async {
    await load();
    return _guard(k, () async {
    switch (k) {
      case CloudKind.pan115:
        return _play115(f);
      case CloudKind.quark:
      case CloudKind.uc:
        return _playQuarkUc(k, f);
      case CloudKind.baidu:
        return _playBaidu(f);
      case CloudKind.tianyi:
        return _playTianyi(f);
      case CloudKind.pikpak:
        return _playPikpak(f);
      case CloudKind.ali:
        return _playAli(f);
      case CloudKind.pan123:
        return _playPan123(f);
      case CloudKind.xunlei:
        return _playXunlei(f);
      case CloudKind.yidong:
        return _playYidong(f);
    }
    });
  }

  static Map<String, String> _playHeaders(CloudKind k, String referer) => {
        'User-Agent': _ua,
        'Referer': referer,
        if ((_cookies[k] ?? '').isNotEmpty) 'Cookie': _cookies[k]!,
      };

  static Future<CloudPlay> _play115(CloudFile f) async {
    if (f.extra.isEmpty) throw Exception('115 文件缺少 pickcode，无法取直链');
    final j = await _getJson(CloudKind.pan115,
        'https://webapi.115.com/files/download?pickcode=${f.extra}');
    final url = '${j['file_url'] ?? ''}';
    if (j['state'] == true && url.isNotEmpty) {
      return CloudPlay(url, _playHeaders(CloudKind.pan115, 'https://115.com/'));
    }
    // 大文件网页直链常被拒，退到视频转码接口找 m3u8（格式未真机验证）。
    try {
      final v = await _getJson(CloudKind.pan115,
          'https://webapi.115.com/files/video?pickcode=${f.extra}');
      final m3u8 = _findUrl(v, '.m3u8');
      if (m3u8.isNotEmpty) {
        return CloudPlay(
            m3u8, _playHeaders(CloudKind.pan115, 'https://115.com/'));
      }
    } catch (_) {}
    throw Exception('${j['error'] ?? '115 没拿到播放直链（大文件可能需会员）'}');
  }

  static String _findUrl(Object? v, String needle) {
    if (v is String) return v.contains(needle) ? v : '';
    if (v is Map) {
      for (final e in v.values) {
        final r = _findUrl(e, needle);
        if (r.isNotEmpty) return r;
      }
    }
    if (v is List) {
      for (final e in v) {
        final r = _findUrl(e, needle);
        if (r.isNotEmpty) return r;
      }
    }
    return '';
  }

  static Future<CloudPlay> _playQuarkUc(CloudKind k, CloudFile f) async {
    Object? lastErr;
    for (final pr in _prVariants(k)) {
      // 先试官方转码 m3u8（起播快、不吃直链限速），失败退直链。
      try {
        final j = await _postJson(
            k,
            'https://${_quarkHost(k)}/1/clouddrive/file/v2/play'
            '?pr=$pr&fr=pc&uc_param_str=',
            {
              'fid': f.id,
              'resolutions': 'normal,low,high,super,2k,4k',
              'supports': 'fmp4',
            },
            referer: _quarkReferer(k));
        final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
        final videos = (data['video_list'] as List?) ?? [];
        String best = '';
        var bestH = -1;
        for (final e in videos) {
          final m = (e as Map).cast<String, dynamic>();
          final info =
              (m['video_info'] as Map?)?.cast<String, dynamic>() ?? {};
          final url = '${info['url'] ?? ''}';
          final h = (info['height'] as num?)?.toInt() ?? 0;
          if (url.isNotEmpty && h >= bestH) {
            best = url;
            bestH = h;
          }
        }
        if (best.isNotEmpty) {
          return CloudPlay(best, _playHeaders(k, _quarkReferer(k)));
        }
      } catch (e) {
        lastErr = e;
      }
      try {
        final j = await _postJson(
            k,
            'https://${_quarkHost(k)}/1/clouddrive/file/download'
            '?pr=$pr&fr=pc&uc_param_str=',
            {
              'fids': [f.id]
            },
            referer: _quarkReferer(k));
        if ((j['code'] as num?)?.toInt() != 0) {
          throw Exception('${j['message'] ?? '${k.label} 取直链失败'}');
        }
        final data = (j['data'] as List?) ?? [];
        final url = data.isEmpty
            ? ''
            : '${(data.first as Map)['download_url'] ?? ''}';
        if (url.isNotEmpty) {
          return CloudPlay(url, _playHeaders(k, _quarkReferer(k)));
        }
        throw Exception('${k.label} 没拿到播放直链');
      } catch (e) {
        lastErr = e;
      }
    }
    throw Exception(_clean(lastErr ?? '${k.label} 取直链失败'));
  }

  static Future<CloudPlay> _playBaidu(CloudFile f) async {
    if (f.extra.isEmpty) throw Exception('百度文件缺少 fs_id，无法取直链');
    final j = await _getJson(
        CloudKind.baidu,
        'https://pan.baidu.com/rest/2.0/xpan/multimedia'
        '?method=filemetas&fsids=${Uri.encodeQueryComponent('[${f.extra}]')}'
        '&dlink=1&web=1&channel=chunlei&app_id=250528&clienttype=0',
        referer: 'https://pan.baidu.com/');
    final errno = (j['errno'] as num?)?.toInt() ?? -1;
    if (errno != 0) {
      throw Exception(errno == -6 || errno == 111
          ? '百度登录已过期，请重新粘贴 Cookie'
          : '百度取直链失败（errno $errno，非会员大文件常被拒）');
    }
    final list = (j['list'] as List?) ?? [];
    final dlink =
        list.isEmpty ? '' : '${(list.first as Map)['dlink'] ?? ''}';
    if (dlink.isEmpty) throw Exception('百度没拿到播放直链');
    // dlink 校验 UA 必须含 pan.baidu.com。
    return CloudPlay(dlink, {
      'User-Agent': 'pan.baidu.com',
      if ((_cookies[CloudKind.baidu] ?? '').isNotEmpty)
        'Cookie': _cookies[CloudKind.baidu]!,
    });
  }

  static Future<CloudPlay> _playTianyi(CloudFile f) async {
    try {
      return await _playTianyiOnce(f);
    } catch (e) {
      if (!_tianyiSessionError(e)) rethrow;
      await _tianyiRefreshSession();
      try {
        final out = await _playTianyiOnce(f);
        await _saveCookie(
            CloudKind.tianyi, _cookies[CloudKind.tianyi] ?? '');
        return out;
      } catch (e2) {
        if (_tianyiSessionError(e2)) {
          throw Exception(_tianyiSessionHint(e2));
        }
        rethrow;
      }
    }
  }

  static Future<CloudPlay> _playTianyiOnce(CloudFile f) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final j = await _getJson(
        CloudKind.tianyi,
        'https://cloud.189.cn/api/open/file/getFileDownloadUrl.action'
        '?fileId=${f.id}&dt=3&flag=1&noCache=$ts',
        referer: 'https://cloud.189.cn/web/main/file/folder/-11',
        extraHeaders: const {
          'Accept': 'application/json;charset=UTF-8',
          'X-Requested-With': 'XMLHttpRequest',
        });
    final err =
        '${j['errorCode'] ?? j['errorcode'] ?? j['res_code'] ?? ''}';
    final msg =
        '${j['errorMsg'] ?? j['errorMessage'] ?? j['res_message'] ?? j['message'] ?? ''}';
    if (err.isNotEmpty && err != '0') {
      throw Exception(err == 'InvalidSessionKey' || err.contains('Session')
          ? '天翼登录已过期（$err）'
          : '天翼取直链失败（$err $msg）');
    }
    var url = '${j['fileDownloadUrl'] ?? ''}';
    if (url.isEmpty) throw Exception('天翼没拿到播放直链');
    url = url.replaceAll('&amp;', '&');
    return CloudPlay(url, _playHeaders(CloudKind.tianyi, 'https://cloud.189.cn/'));
  }

  // ================= PikPak =================

  // Web 客户端参数（与 OpenList/rclone PikPak 驱动一致）。
  static const _ppClientId = 'YUMx5nI8ZU8Ap8pm';
  static const _ppClientSecret = 'dbw2OtmVEeuUvIptb1Coyg';
  static const _ppVersion = '2.0.0';
  static const _ppPackage = 'mypikpak.com';
  static const _ppSalts = [
    'C9qPpZLN8ucRTaTiUMWYS9cQvWOE',
    '+r6CQVxjzJV6LCV',
    'F',
    'pFJRC',
    '9WXYIDGrwTCz2OiVlgZa90qpECPD6olt',
    '/750aCr4lm/Sly/c',
    'RB+DT/gZCrbV',
    '',
    'CyLsf7hdkIRxRm215hl',
    '7xHvLi2tOYP0Y92b',
    'ZGTXXxu8E/MIWaEDB+Sm/',
    '1UI3',
    'E7fP5Pfijd+7K+t6Tg/NhuLq0eEUVChpJSkrKxpO',
    'ihtqpG6FMt65+Xk+tWUH2',
    'NhXXU9rg4XXdzo7u5o',
  ];
  static String _ppCaptcha = '';
  static int _ppCaptchaExp = 0;

  static Future<String> _ppDeviceId() async {
    final p = await SharedPreferences.getInstance();
    var id = p.getString('cloud_pikpak_device') ?? '';
    if (id.isEmpty) {
      final r = Random.secure();
      id = List.generate(
              32, (_) => '0123456789abcdef'[r.nextInt(16)])
          .join();
      await p.setString('cloud_pikpak_device', id);
    }
    return id;
  }

  static Map<String, String> _ppHeaders(String deviceId,
          {String access = '', String captcha = ''}) =>
      {
        'User-Agent': _ua,
        'Accept': 'application/json, text/plain, */*',
        'Content-Type': 'application/json',
        'Referer': 'https://mypikpak.com/',
        'x-client-id': _ppClientId,
        'x-client-version': _ppVersion,
        'x-device-id': deviceId,
        if (access.isNotEmpty) 'Authorization': 'Bearer $access',
        if (captcha.isNotEmpty) 'x-captcha-token': captcha,
      };

  static String _ppErr(Map<String, dynamic> j, String fallback) {
    final d = '${j['error_description'] ?? j['error'] ?? ''}';
    return d.isEmpty ? fallback : 'PikPak：$d';
  }

  /// 取 captcha_token。登录动作 meta 只带 username，其余动作带签名。
  static Future<String> _ppCaptchaToken(String action,
      {String username = '', bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && _ppCaptcha.isNotEmpty && now < _ppCaptchaExp) {
      return _ppCaptcha;
    }
    final deviceId = await _ppDeviceId();
    final Map<String, String> meta;
    if (action == 'POST:/v1/auth/signin') {
      meta = {'username': username};
    } else {
      final ts = '$now';
      var s = '$_ppClientId$_ppVersion$_ppPackage$deviceId$ts';
      for (final salt in _ppSalts) {
        s = md5.convert(utf8.encode(s + salt)).toString();
      }
      meta = {
        'captcha_sign': '1.$s',
        'client_version': _ppVersion,
        'package_name': _ppPackage,
        'timestamp': ts,
        'user_id': '${_cred(CloudKind.pikpak)['user_id'] ?? ''}',
      };
    }
    final resp = await http
        .post(Uri.parse('https://user.mypikpak.com/v1/shield/captcha/init'),
            headers: _ppHeaders(deviceId),
            body: jsonEncode({
              'action': action,
              'captcha_token': _ppCaptcha,
              'client_id': _ppClientId,
              'device_id': deviceId,
              'meta': meta,
            }))
        .timeout(const Duration(seconds: 30));
    final j = _decode(resp, 'PikPak');
    final token = '${j['captcha_token'] ?? ''}';
    if (token.isEmpty) throw Exception(_ppErr(j, 'PikPak 验证初始化失败'));
    if ('${j['url'] ?? ''}'.isNotEmpty) {
      // 触发滑块人机验证，App 内无法完成。
      throw Exception(
          'PikPak 触发滑块人机验证，App 内过不了。请先在网页版登录一次后改粘贴 refresh_token，或稍后再试账号密码登录');
    }
    _ppCaptcha = token;
    final exp = (j['expires_in'] as num?)?.toInt() ?? 300;
    _ppCaptchaExp = now + (exp - 30) * 1000;
    return token;
  }

  static Future<void> _ppSaveTokens(Map<String, dynamic> j) async {
    final access = '${j['access_token'] ?? ''}';
    if (access.isEmpty) throw Exception(_ppErr(j, 'PikPak 登录失败，未拿到令牌'));
    final old = _cred(CloudKind.pikpak);
    await _saveCred(CloudKind.pikpak, {
      'access_token': access,
      'refresh_token': '${j['refresh_token'] ?? old['refresh_token'] ?? ''}',
      'user_id': '${j['sub'] ?? old['user_id'] ?? ''}',
    });
  }

  static Future<void> _pikpakSignIn(String username, String password) async {
    final deviceId = await _ppDeviceId();
    final captcha =
        await _ppCaptchaToken('POST:/v1/auth/signin', username: username);
    final resp = await http
        .post(Uri.parse('https://user.mypikpak.com/v1/auth/signin'),
            headers: _ppHeaders(deviceId, captcha: captcha),
            body: jsonEncode({
              'captcha_token': captcha,
              'client_id': _ppClientId,
              'client_secret': _ppClientSecret,
              'username': username,
              'password': password,
            }))
        .timeout(const Duration(seconds: 30));
    await _ppSaveTokens(_decode(resp, 'PikPak'));
  }

  static Future<void> _pikpakRefresh() async {
    final refresh = '${_cred(CloudKind.pikpak)['refresh_token'] ?? ''}';
    if (refresh.isEmpty) throw Exception('PikPak 登录已过期，请重新登录');
    final deviceId = await _ppDeviceId();
    final resp = await http
        .post(Uri.parse('https://user.mypikpak.com/v1/auth/token'),
            headers: _ppHeaders(deviceId),
            body: jsonEncode({
              'client_id': _ppClientId,
              'client_secret': _ppClientSecret,
              'grant_type': 'refresh_token',
              'refresh_token': refresh,
            }))
        .timeout(const Duration(seconds: 30));
    await _ppSaveTokens(_decode(resp, 'PikPak'));
  }

  /// PikPak API 请求：captcha 失效（error_code 9）刷新重试一次，
  /// access 失效刷新令牌重试一次。
  static Future<Map<String, dynamic>> _ppRequest(String url) async {
    final deviceId = await _ppDeviceId();
    final action = 'GET:${Uri.parse(url).path}';
    for (var attempt = 0; attempt < 3; attempt++) {
      final access = '${_cred(CloudKind.pikpak)['access_token'] ?? ''}';
      final captcha = await _ppCaptchaToken(action);
      final resp = await http
          .get(Uri.parse(url),
              headers: _ppHeaders(deviceId, access: access, captcha: captcha))
          .timeout(const Duration(seconds: 30));
      final j = _decode(resp, 'PikPak');
      final code = (j['error_code'] as num?)?.toInt() ?? 0;
      if (code == 0) return j;
      if (code == 9 && attempt < 2) {
        await _ppCaptchaToken(action, force: true);
        continue;
      }
      if ((code == 16 || resp.statusCode == 401) && attempt < 2) {
        await _pikpakRefresh();
        continue;
      }
      throw Exception(_ppErr(j, 'PikPak 请求失败（$code）'));
    }
    throw Exception('PikPak 请求失败');
  }

  static Future<List<CloudFile>> _listPikpak(String parentId) async {
    final out = <CloudFile>[];
    var pageToken = '';
    for (var page = 0; page < 50; page++) {
      final filters = Uri.encodeQueryComponent(jsonEncode({
        'phase': {'eq': 'PHASE_TYPE_COMPLETE'},
        'trashed': {'eq': false},
      }));
      final j = await _ppRequest(
          'https://api-drive.mypikpak.com/drive/v1/files'
          '?parent_id=${Uri.encodeQueryComponent(parentId)}'
          '&thumbnail_size=SIZE_LARGE&with_audit=true&limit=500'
          '&filters=$filters'
          '${pageToken.isEmpty ? '' : '&page_token=${Uri.encodeQueryComponent(pageToken)}'}');
      final files = (j['files'] as List?) ?? [];
      for (final e in files) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile(
          '${m['id'] ?? ''}',
          '${m['name'] ?? ''}',
          int.tryParse('${m['size'] ?? 0}') ?? 0,
          '${m['kind'] ?? ''}'.contains('folder'),
        ));
      }
      pageToken = '${j['next_page_token'] ?? ''}';
      if (pageToken.isEmpty || files.isEmpty) break;
    }
    return _sorted(out);
  }

  static Future<CloudPlay> _playPikpak(CloudFile f) async {
    final j = await _ppRequest(
        'https://api-drive.mypikpak.com/drive/v1/files/${f.id}'
        '?_magic=2021&thumbnail_size=SIZE_LARGE');
    // 优先原文件直链（最高画质）；没有再用转码 medias 里最高一档。
    final links = (j['links'] as Map?)?.cast<String, dynamic>() ?? {};
    final octet = (links['application/octet-stream'] as Map?)
            ?.cast<String, dynamic>() ??
        {};
    var url = '${octet['url'] ?? j['web_content_link'] ?? ''}';
    if (url.isEmpty) {
      var bestH = -1;
      for (final e in (j['medias'] as List?) ?? []) {
        final m = (e as Map).cast<String, dynamic>();
        final link = (m['link'] as Map?)?.cast<String, dynamic>() ?? {};
        final res =
            (m['resolution'] as Map?)?.cast<String, dynamic>() ?? {};
        final h = (res['height'] as num?)?.toInt() ?? 0;
        if ('${link['url'] ?? ''}'.isNotEmpty && h >= bestH) {
          url = '${link['url']}';
          bestH = h;
        }
      }
    }
    if (url.isEmpty) throw Exception('PikPak 没拿到播放直链（文件可能还在转码/审核）');
    return CloudPlay(url, {'User-Agent': _ua});
  }

  // ================= 阿里云盘 =================

  static Future<void> _aliRefresh() async {
    final refresh = '${_cred(CloudKind.ali)['refresh_token'] ?? ''}';
    if (refresh.isEmpty) throw Exception('阿里登录已过期，请重新粘贴 refresh_token');
    final resp = await http
        .post(Uri.parse('https://auth.aliyundrive.com/v2/account/token'),
            headers: _headers(CloudKind.ali, json: true),
            body: jsonEncode({
              'grant_type': 'refresh_token',
              'refresh_token': refresh,
            }))
        .timeout(const Duration(seconds: 30));
    final j = _decode(resp, '阿里云盘');
    final access = '${j['access_token'] ?? ''}';
    if (access.isEmpty) {
      throw Exception('${j['message'] ?? 'refresh_token 无效或已过期'}');
    }
    await _saveCred(CloudKind.ali, {
      'access_token': access,
      'refresh_token': '${j['refresh_token'] ?? refresh}',
      'drive_id': '${j['default_drive_id'] ?? j['resource_drive_id'] ?? ''}',
    });
  }

  static Future<Map<String, dynamic>> _aliRequest(
      String url, Map<String, dynamic> body) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final access = '${_cred(CloudKind.ali)['access_token'] ?? ''}';
      final resp = await http
          .post(Uri.parse(url),
              headers: {
                ..._headers(CloudKind.ali,
                    json: true, referer: 'https://www.aliyundrive.com/'),
                if (access.isNotEmpty) 'Authorization': 'Bearer $access',
              },
              body: jsonEncode(body))
          .timeout(const Duration(seconds: 30));
      final j = _decode(resp, '阿里云盘');
      final code = '${j['code'] ?? ''}';
      if (code.isEmpty) return j;
      if (attempt == 0 &&
          (code.contains('AccessToken') || resp.statusCode == 401)) {
        await _aliRefresh();
        continue;
      }
      throw Exception('阿里云盘：${j['message'] ?? code}');
    }
    throw Exception('阿里云盘请求失败');
  }

  static Future<List<CloudFile>> _listAli(String parentId) async {
    if ('${_cred(CloudKind.ali)['access_token'] ?? ''}'.isEmpty) {
      await _aliRefresh();
    }
    final driveId = '${_cred(CloudKind.ali)['drive_id'] ?? ''}';
    final out = <CloudFile>[];
    var marker = '';
    for (var page = 0; page < 50; page++) {
      final j = await _aliRequest(
          'https://api.aliyundrive.com/adrive/v3/file/list', {
        'drive_id': driveId,
        'parent_file_id': parentId,
        'limit': 200,
        'order_by': 'name',
        'order_direction': 'ASC',
        'fields': '*',
        if (marker.isNotEmpty) 'marker': marker,
      });
      final items = (j['items'] as List?) ?? [];
      for (final e in items) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile(
          '${m['file_id'] ?? ''}',
          '${m['name'] ?? ''}',
          (m['size'] as num?)?.toInt() ?? 0,
          '${m['type'] ?? ''}' == 'folder',
        ));
      }
      marker = '${j['next_marker'] ?? ''}';
      if (marker.isEmpty || items.isEmpty) break;
    }
    return _sorted(out);
  }

  static Future<CloudPlay> _playAli(CloudFile f) async {
    final j = await _aliRequest(
        'https://api.aliyundrive.com/v2/file/get_download_url', {
      'drive_id': '${_cred(CloudKind.ali)['drive_id'] ?? ''}',
      'file_id': f.id,
      'expire_sec': 14400,
    });
    final url = '${j['url'] ?? ''}';
    if (url.isEmpty) throw Exception('阿里云盘没拿到播放直链');
    return CloudPlay(url, {
      'User-Agent': _ua,
      'Referer': 'https://www.aliyundrive.com/',
    });
  }

  // ================= 123 云盘 =================

  static Map<String, String> _pan123Headers({bool json = false}) {
    final access = '${_cred(CloudKind.pan123)['access_token'] ?? ''}';
    return {
      'User-Agent': _ua,
      'Accept': 'application/json, text/plain, */*',
      if (json) 'Content-Type': 'application/json',
      'Referer': 'https://yun.123pan.com/',
      'platform': 'web',
      if (access.isNotEmpty) 'Authorization': 'Bearer $access',
    };
  }

  static Future<void> _pan123SignIn(String username, String password) async {
    final resp = await http
        .post(Uri.parse('https://login.123pan.com/api/user/sign_in'),
            headers: _pan123Headers(json: true),
            body: jsonEncode({
              'passport': username,
              'password': password,
              'remember': true,
            }))
        .timeout(const Duration(seconds: 30));
    final j = _decode(resp, '123 云盘');
    final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
    final token = '${data['token'] ?? ''}';
    if ((j['code'] as num?)?.toInt() != 0 || token.isEmpty) {
      throw Exception(
          '123 云盘登录失败：${j['message'] ?? '账号或密码不对，或触发了验证码风控，可改粘贴 access token'}');
    }
    await _saveCred(CloudKind.pan123, {'access_token': token});
  }

  static Map<String, dynamic> _pan123Data(Map<String, dynamic> j) {
    if ((j['code'] as num?)?.toInt() != 0) {
      throw Exception('123 云盘：${j['message'] ?? '登录已过期，请重新登录'}');
    }
    return (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
  }

  static Future<List<CloudFile>> _listPan123(String parentId) async {
    final out = <CloudFile>[];
    for (var page = 1; page <= 50; page++) {
      final resp = await http
          .get(
              Uri.parse('https://yun.123pan.com/b/api/file/list/new'
                  '?driveId=0&limit=100&next=0&orderBy=file_name'
                  '&orderDirection=asc&parentFileId=$parentId'
                  '&trashed=false&SearchData=&Page=$page'
                  '&OnlyLookAbnormalFile=0'),
              headers: _pan123Headers())
          .timeout(const Duration(seconds: 30));
      final data = _pan123Data(_decode(resp, '123 云盘'));
      final list = (data['InfoList'] as List?) ?? [];
      for (final e in list) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile(
          '${m['FileId'] ?? ''}',
          '${m['FileName'] ?? ''}',
          (m['Size'] as num?)?.toInt() ?? 0,
          (m['Type'] as num?)?.toInt() == 1,
          '${m['Etag'] ?? ''}',
        ));
      }
      final total = (data['Total'] as num?)?.toInt() ?? out.length;
      if (list.length < 100 || out.length >= total) break;
    }
    return _sorted(out);
  }

  static Future<CloudPlay> _playPan123(CloudFile f) async {
    final resp = await http
        .post(Uri.parse('https://yun.123pan.com/b/api/file/download_info'),
            headers: _pan123Headers(json: true),
            body: jsonEncode({
              'driveId': 0,
              'fileId': int.tryParse(f.id) ?? f.id,
              'etag': f.extra,
              's3keyFlag': '',
            }))
        .timeout(const Duration(seconds: 30));
    final data = _pan123Data(_decode(resp, '123 云盘'));
    var url = '${data['DownloadUrl'] ?? ''}';
    if (url.isEmpty) throw Exception('123 云盘没拿到播放直链');
    // DownloadUrl 常是 123 域名中转，手动跟一跳拿签名直链。
    try {
      final client = http.Client();
      final req = http.Request('GET', Uri.parse(url))
        ..followRedirects = false
        ..headers.addAll(_pan123Headers());
      final r = await client.send(req).timeout(const Duration(seconds: 30));
      final loc = r.headers['location'] ?? '';
      if (loc.isNotEmpty) url = loc;
      client.close();
    } catch (_) {}
    return CloudPlay(url, {'User-Agent': _ua});
  }
  // ================= 迅雷 =================

  // 迅雷浏览器客户端参数（与 OpenList thunder_browser 驱动一致）。
  static const _xlClientId = 'ZUBzD9J_XPXfn7f7';
  static const _xlClientSecret = 'yESVmHecEe6F0aou69vl-g';
  static const _xlVersion = '1.10.0.2633';
  static const _xlPackage = 'com.xunlei.browser';
  static const _xlSalts = [
    'uWRwO7gPfdPB/0NfPtfQO+71',
    'F93x+qPluYy6jdgNpq+lwdH1ap6WOM+nfz8/V',
    '0HbpxvpXFsBK5CoTKam',
    'dQhzbhzFRcawnsZqRETT9AuPAJ+wTQso82mRv',
    'SAH98AmLZLRa6DB2u68sGhyiDh15guJpXhBzI',
    'unqfo7Z64Rie9RNHMOB',
    '7yxUdFADp3DOBvXdz0DPuKNVT35wqa5z0DEyEvf',
    'RBG',
    'ThTWPG5eC0UBqlbQ+04nZAptqGCdpv9o55A',
  ];
  static String _xlCaptcha = '';
  static int _xlCaptchaExp = 0;

  static Future<String> _xlDeviceId() async {
    final p = await SharedPreferences.getInstance();
    var id = p.getString('cloud_xunlei_device') ?? '';
    if (id.isEmpty) {
      final r = Random.secure();
      id = List.generate(32, (_) => '0123456789abcdef'[r.nextInt(16)])
          .join();
      await p.setString('cloud_xunlei_device', id);
    }
    return id;
  }

  static Map<String, String> _xlHeaders(String deviceId,
          {String access = '', String captcha = ''}) =>
      {
        'User-Agent': 'ANDROID-$_xlPackage/$_xlVersion networkType/WIFI '
            'appid/22062 deviceName/Xiaomi_M2004j7ac '
            'deviceModel/M2004J7AC OSVersion/13 protocolVersion/301 '
            'platformversion/10 sdkVersion/233100 '
            'Oauth2Client/0.9 (Linux 4_9_337-perf-sn-uotan-gd9d488809c3d) '
            '(JAVA 0)',
        'Accept': 'application/json;charset=UTF-8',
        'Content-Type': 'application/json',
        'x-device-id': deviceId,
        'x-client-id': _xlClientId,
        'x-client-version': _xlVersion,
        if (access.isNotEmpty) 'Authorization': 'Bearer $access',
        if (captcha.isNotEmpty) 'x-captcha-token': captcha,
      };

  static String _xlErr(Map<String, dynamic> j, String fallback) {
    final d = '${j['error_description'] ?? j['error'] ?? ''}'.trim();
    if (d == 'review_panel') {
      return '迅雷要求额外安全验证（review_panel），请稍后再试或改用账号密码/refresh_token 登录';
    }
    return d.isEmpty ? fallback : '迅雷：$d';
  }

  /// captcha_token：登录时 meta 只带手机号/邮箱/用户名；
  /// 登录后 meta 带签名（client_version/package/user_id/
  /// timestamp/captcha_sign，md5 链同 OpenList 驱动）。
  static Future<String> _xlCaptchaToken(String action,
      {String username = '', bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!force && _xlCaptcha.isNotEmpty && now < _xlCaptchaExp) {
      return _xlCaptcha;
    }
    final deviceId = await _xlDeviceId();
    final Map<String, String> meta;
    if (username.isNotEmpty) {
      meta = username.contains('@')
          ? {'email': username}
          : (username.replaceAll(RegExp(r'\D'), '').length >= 11
              ? {'phone_number': username}
              : {'username': username});
    } else {
      final ts = '$now';
      var s = '$_xlClientId$_xlVersion$_xlPackage$deviceId$ts';
      for (final salt in _xlSalts) {
        s = md5.convert(utf8.encode(s + salt)).toString();
      }
      meta = {
        'captcha_sign': '1.$s',
        'client_version': _xlVersion,
        'package_name': _xlPackage,
        'timestamp': ts,
        'user_id': '${_cred(CloudKind.xunlei)['user_id'] ?? ''}',
      };
    }
    final resp = await http
        .post(
            Uri.parse(
                'https://xluser-ssl.xunlei.com/v1/shield/captcha/init'),
            headers: _xlHeaders(deviceId),
            body: jsonEncode({
              'action': action,
              'captcha_token': _xlCaptcha,
              'client_id': _xlClientId,
              'device_id': deviceId,
              'meta': meta,
              'redirect_uri':
                  'xlaccsdk01://xunlei.com/callback?state=harbor',
            }))
        .timeout(const Duration(seconds: 30));
    final j = _decode(resp, '迅雷');
    final token = '${j['captcha_token'] ?? ''}';
    if (token.isEmpty) throw Exception(_xlErr(j, '迅雷验证初始化失败'));
    if ('${j['url'] ?? ''}'.isNotEmpty) {
      throw Exception(
          '迅雷触发滑块人机验证，App 内过不了。请稍后再试，或改用账号密码/粘贴 refresh_token 登录');
    }
    _xlCaptcha = token;
    final exp = (j['expires_in'] as num?)?.toInt() ?? 300;
    _xlCaptchaExp = now + (exp - 30) * 1000;
    return token;
  }

  static String _xlPhone(String raw) {
    var s = raw.replaceAll(RegExp(r'[\s-]'), '');
    if (s.startsWith('+86')) return '+86 ${s.substring(3)}';
    if (RegExp(r'^1\d{10}$').hasMatch(s)) return '+86 $s';
    return raw.trim();
  }

  /// 发送短信验证码（仿截图第一步），返回 verification_id。
  static Future<String> sendXunleiSms(String phoneRaw) async {
    await load();
    final phone = _xlPhone(phoneRaw);
    if (!RegExp(r'^\+86 1\d{10}$').hasMatch(phone)) {
      throw Exception('填迅雷账号绑定的 11 位手机号');
    }
    final deviceId = await _xlDeviceId();
    final captcha = await _xlCaptchaToken('POST:/v1/auth/verification',
        username: phone, force: true);
    final resp = await http
        .post(Uri.parse('https://xluser-ssl.xunlei.com/v1/auth/verification'),
            headers: _xlHeaders(deviceId, captcha: captcha),
            body: jsonEncode({
              'client_id': _xlClientId,
              'target': 'ANY',
              'phone_number': phone,
              'captcha_token': captcha,
            }))
        .timeout(const Duration(seconds: 30));
    final j = _decode(resp, '迅雷');
    final vid = '${j['verification_id'] ?? ''}';
    if (vid.isEmpty) throw Exception(_xlErr(j, '发送验证码失败'));
    return vid;
  }

  /// 短信验证码登录（仿截图第二步）。
  static Future<void> loginXunleiSms(
      String phoneRaw, String verificationId, String code) async {
    await load();
    final phone = _xlPhone(phoneRaw);
    final deviceId = await _xlDeviceId();
    final prev = _cookies[CloudKind.xunlei] ?? '';
    try {
      final vResp = await http
          .post(
              Uri.parse(
                  'https://xluser-ssl.xunlei.com/v1/auth/verification/verify'),
              headers: _xlHeaders(deviceId),
              body: jsonEncode({
                'client_id': _xlClientId,
                'verification_id': verificationId,
                'verification_code': code.trim(),
              }))
          .timeout(const Duration(seconds: 30));
      final v = _decode(vResp, '迅雷');
      final vtoken = '${v['verification_token'] ?? ''}';
      if (vtoken.isEmpty) {
        throw Exception(_xlErr(v, '验证码不正确或已过期，重新获取'));
      }
      final sResp = await http
          .post(Uri.parse('https://xluser-ssl.xunlei.com/v1/auth/signin'),
              headers: _xlHeaders(deviceId),
              body: jsonEncode({
                'client_id': _xlClientId,
                'client_secret': _xlClientSecret,
                'verification_code': code.trim(),
                'verification_token': vtoken,
                'username': phone,
              }))
          .timeout(const Duration(seconds: 30));
      await _xlSaveTokens(_decode(sResp, '迅雷'));
      await list(CloudKind.xunlei, '');
    } catch (e) {
      _cookies[CloudKind.xunlei] = prev;
      rethrow;
    }
    await _saveCookie(CloudKind.xunlei, _cookies[CloudKind.xunlei]!);
    await _markLoggedIn(CloudKind.xunlei);
  }

  static Future<void> _xlSaveTokens(Map<String, dynamic> j) async {
    final access = '${j['access_token'] ?? ''}';
    if (access.isEmpty) {
      throw Exception(_xlErr(j, '迅雷登录失败，未拿到令牌'));
    }
    final old = _cred(CloudKind.xunlei);
    await _saveCred(CloudKind.xunlei, {
      'access_token': access,
      'refresh_token': '${j['refresh_token'] ?? old['refresh_token'] ?? ''}',
      'user_id': '${j['sub'] ?? j['user_id'] ?? old['user_id'] ?? ''}',
    });
  }

  static Future<void> _xunleiSignIn(
      String username, String password) async {
    final user = RegExp(r'^1\d{10}$')
            .hasMatch(username.replaceAll(RegExp(r'[\s-]'), ''))
        ? _xlPhone(username)
        : username;
    final deviceId = await _xlDeviceId();
    final captcha = await _xlCaptchaToken('POST:/v1/auth/signin',
        username: user, force: true);
    final resp = await http
        .post(Uri.parse('https://xluser-ssl.xunlei.com/v1/auth/signin'),
            headers: _xlHeaders(deviceId, captcha: captcha),
            body: jsonEncode({
              'captcha_token': captcha,
              'client_id': _xlClientId,
              'client_secret': _xlClientSecret,
              'username': user,
              'password': password,
            }))
        .timeout(const Duration(seconds: 30));
    await _xlSaveTokens(_decode(resp, '迅雷'));
  }

  static Future<void> _xunleiRefresh() async {
    final refresh = '${_cred(CloudKind.xunlei)['refresh_token'] ?? ''}';
    if (refresh.isEmpty) throw Exception('迅雷登录已过期，请重新登录');
    final deviceId = await _xlDeviceId();
    final resp = await http
        .post(Uri.parse('https://xluser-ssl.xunlei.com/v1/auth/token'),
            headers: _xlHeaders(deviceId),
            body: jsonEncode({
              'client_id': _xlClientId,
              'client_secret': _xlClientSecret,
              'grant_type': 'refresh_token',
              'refresh_token': refresh,
            }))
        .timeout(const Duration(seconds: 30));
    await _xlSaveTokens(_decode(resp, '迅雷'));
  }

  /// 迅雷 drive 请求：captcha 失效刷新重试，access 失效刷新令牌重试。
  static Future<Map<String, dynamic>> _xlRequest(String url) async {
    final deviceId = await _xlDeviceId();
    final action = 'GET:${Uri.parse(url).path}';
    for (var attempt = 0; attempt < 3; attempt++) {
      final access = '${_cred(CloudKind.xunlei)['access_token'] ?? ''}';
      final captcha = await _xlCaptchaToken(action);
      final resp = await http
          .get(Uri.parse(url),
              headers:
                  _xlHeaders(deviceId, access: access, captcha: captcha))
          .timeout(const Duration(seconds: 30));
      final j = _decode(resp, '迅雷');
      final code = (j['error_code'] as num?)?.toInt() ?? 0;
      if (code == 0 && '${j['error'] ?? ''}'.isEmpty) return j;
      if (code == 9 && attempt < 2) {
        await _xlCaptchaToken(action, force: true);
        continue;
      }
      if ((code == 16 || resp.statusCode == 401) && attempt < 2) {
        await _xunleiRefresh();
        continue;
      }
      throw Exception(_xlErr(j, '迅雷请求失败（$code）'));
    }
    throw Exception('迅雷请求失败');
  }

  static Future<List<CloudFile>> _listXunleiSpace(
      String parentId, String space) async {
    final out = <CloudFile>[];
    var pageToken = '';
    for (var page = 0; page < 50; page++) {
      final filters = Uri.encodeQueryComponent(jsonEncode({
        'phase': {'eq': 'PHASE_TYPE_COMPLETE'},
        'trashed': {'eq': false},
      }));
      final j = await _xlRequest(
          'https://x-api-pan.xunlei.com/drive/v1/files'
          '?parent_id=${Uri.encodeQueryComponent(parentId)}'
          '&page_token=${Uri.encodeQueryComponent(pageToken)}'
          '&filters=$filters&limit=500&space=$space');
      final files = (j['files'] as List?) ?? [];
      for (final e in files) {
        final m = (e as Map).cast<String, dynamic>();
        out.add(CloudFile(
          '${m['id'] ?? ''}',
          '${m['name'] ?? ''}',
          int.tryParse('${m['size'] ?? 0}') ?? 0,
          '${m['kind'] ?? ''}'.contains('folder'),
          space,
        ));
      }
      pageToken = '${j['next_page_token'] ?? ''}';
      if (pageToken.isEmpty || files.isEmpty) break;
    }
    return out;
  }

  static Future<List<CloudFile>> _listXunlei(String parentId) async {
    if (parentId.isNotEmpty) {
      // 子目录空间由根目录条目 extra 决定，默认主空间；
      // extra 已编码进 id 前缀时在下方解析。
      final sep = parentId.indexOf('|');
      if (sep >= 0) {
        return _sorted(await _listXunleiSpace(
            parentId.substring(sep + 1), parentId.substring(0, sep)));
      }
      return _sorted(await _listXunleiSpace(parentId, ''));
    }
    // 根目录合并主空间（我的云盘等）与浏览器空间（来自分享等），
    // 任一失败不挡另一个；都失败才报错。
    final out = <CloudFile>[];
    final seen = <String>{};
    Object? lastErr;
    for (final space in ['', 'SPACE_BROWSER']) {
      try {
        for (final f in await _listXunleiSpace('', space)) {
          if (seen.add(f.id)) {
            out.add(CloudFile(
                f.isDir ? '$space|${f.id}' : f.id, f.name, f.size,
                f.isDir, space));
          }
        }
      } catch (e) {
        lastErr = e;
      }
    }
    if (out.isEmpty && lastErr != null) {
      throw Exception(_clean(lastErr));
    }
    return _sorted(out);
  }

  static Future<CloudPlay> _playXunlei(CloudFile f) async {
    final id = f.id.contains('|') ? f.id.split('|').last : f.id;
    final j = await _xlRequest(
        'https://x-api-pan.xunlei.com/drive/v1/files/$id'
        '?space=${Uri.encodeQueryComponent(f.extra)}');
    // 优先 medias 视频链（非会员不限速），取最高一档；
    // 没有再用 web_content_link 原文件直链。
    var url = '';
    var bestH = -1;
    for (final e in (j['medias'] as List?) ?? []) {
      final m = (e as Map).cast<String, dynamic>();
      final link = (m['link'] as Map?)?.cast<String, dynamic>() ?? {};
      final res = (m['resolution'] as Map?)?.cast<String, dynamic>() ?? {};
      final h = (res['height'] as num?)?.toInt() ?? 0;
      if ('${link['url'] ?? ''}'.isNotEmpty && h >= bestH) {
        url = '${link['url']}';
        bestH = h;
      }
    }
    if (url.isEmpty) url = '${j['web_content_link'] ?? ''}';
    if (url.isEmpty) throw Exception('迅雷没拿到播放直链（文件可能还在转码）');
    return CloudPlay(url, {
      'User-Agent':
          'AndroidDownloadManager/13 (Linux; U; Android 13; '
              'M2004J7AC Build/SP1A.210812.016)',
    });
  }

  // ================= 移动云盘 =================

  static Map<String, String> _yidongHeaders(String body) {
    final ts = '${DateTime.now().millisecondsSinceEpoch}';
    final rand = '${Random().nextInt(900000) + 100000}';
    // mcloud-sign 与网页端同款：md5(encodeURIComponent(body)+ts+rand)
    final sign = md5
        .convert(utf8.encode('${Uri.encodeComponent(body)}$ts$rand'))
        .toString();
    return {
      'User-Agent': _ua,
      'Accept': 'application/json, text/plain, */*',
      'Content-Type': 'application/json;charset=UTF-8',
      'Referer': 'https://yun.139.com/',
      'Authorization': 'Basic ${_cookies[CloudKind.yidong] ?? ''}',
      'mcloud-channel': '1000101',
      'mcloud-client': '10701',
      'mcloud-version': '7.14.0',
      'mcloud-sign': '$ts,$rand,$sign',
      'x-DeviceInfo':
          '||9|7.14.0|chrome|147.0.0.0|sorce|||||windows 10||zh-CN||',
    };
  }

  static Future<Map<String, dynamic>> _yidongPost(
      String path, Map<String, dynamic> bodyMap) async {
    final body = jsonEncode(bodyMap);
    final resp = await http
        .post(Uri.parse('https://personal-kd-njs.yun.139.com$path'),
            headers: _yidongHeaders(body), body: body)
        .timeout(const Duration(seconds: 30));
    final j = _decode(resp, '移动云盘');
    final success = j['success'] == true ||
        '${j['code'] ?? ''}' == '0' ||
        '${j['resultCode'] ?? ''}' == '0';
    if (!success) {
      final msg = '${j['message'] ?? j['msg'] ?? j['code'] ?? ''}';
      throw Exception(msg.contains('token') ||
              msg.contains('auth') ||
              resp.statusCode == 401
          ? '移动云盘授权已过期，请重新网页登录'
          : '移动云盘：${msg.isEmpty ? '请求失败（HTTP ${resp.statusCode}）' : msg}');
    }
    return j;
  }

  /// 网页登录捕获到 Authorization 后保存并验证（拉根目录）。
  static Future<void> loginYidongWithAuth(String raw) async {
    await load();
    final auth = raw
        .trim()
        .replaceFirst(RegExp(r'^Basic\s+', caseSensitive: false), '');
    if (auth.isEmpty) throw Exception('没捕获到移动云盘授权，请登录后重试');
    final prev = _cookies[CloudKind.yidong] ?? '';
    _cookies[CloudKind.yidong] = auth;
    try {
      await list(CloudKind.yidong, '/');
    } catch (e) {
      _cookies[CloudKind.yidong] = prev;
      rethrow;
    }
    await _saveCookie(CloudKind.yidong, auth);
    await _markLoggedIn(CloudKind.yidong);
  }

  static Future<List<CloudFile>> _listYidong(String parentId) async {
    final out = <CloudFile>[];
    var cursor = '';
    for (var page = 0; page < 50; page++) {
      final j = await _yidongPost('/hcy/file/list', {
        'parentFileId': parentId,
        'pageInfo': {'pageCursor': cursor, 'pageSize': 100},
        'orderBy': 'updated_at',
        'orderDirection': 'DESC',
        'imageThumbnailStyleList': ['Small', 'Large'],
      });
      final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
      final items = (data['items'] as List?) ??
          (data['fileList'] as List?) ??
          (data['list'] as List?) ??
          [];
      for (final e in items) {
        final m = (e as Map).cast<String, dynamic>();
        final type = '${m['type'] ?? m['fileType'] ?? ''}';
        out.add(CloudFile(
          '${m['fileId'] ?? m['id'] ?? ''}',
          '${m['name'] ?? m['fileName'] ?? ''}',
          (m['size'] as num?)?.toInt() ??
              int.tryParse('${m['fileSize'] ?? 0}') ??
              0,
          type == 'folder' || m['isFolder'] == true,
        ));
      }
      cursor = '${data['nextPageCursor'] ?? data['pageCursor'] ?? ''}';
      if (cursor.isEmpty || items.isEmpty) break;
    }
    return _sorted(out);
  }

  static Future<CloudPlay> _playYidong(CloudFile f) async {
    Object? lastErr;
    for (final path in [
      '/hcy/file/getDownloadUrl',
      '/hcy/file/download',
    ]) {
      try {
        final j = await _yidongPost(path, {'fileId': f.id});
        final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
        var url = '${data['downloadUrl'] ?? data['cdnUrl'] ?? data['url'] ?? ''}';
        if (url.isEmpty) url = _findUrl(j, 'http');
        if (url.isNotEmpty) {
          return CloudPlay(url, {
            'User-Agent': _ua,
            'Referer': 'https://yun.139.com/',
          });
        }
      } catch (e) {
        lastErr = e;
      }
    }
    throw Exception(_clean(lastErr ?? '移动云盘没拿到播放直链'));
  }

}
