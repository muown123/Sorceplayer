import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 115 / 夸克 / UC / 百度 / 天翼云盘接入。
///
/// 五家均无面向个人的公开开发者 API，这里按网页端同款接口实现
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
/// - 天翼：只做粘贴 Cookie（cloud.189.cn 的 COOKIE_LOGIN_USER
///   等；账号密码登录有 RSA+图形验证码风控，未接入）。
///   api/open/file/listFiles + getFileDownloadUrl。
///
/// 安全：Cookie 只存本机 SharedPreferences（cloud_<kind>_cookie），
/// 绝不写日志；备份白名单不含这些键，不会随备份导出。
/// 播放时 Cookie 只作为请求头直连网盘官方域名，不经任何中转。
enum CloudKind { pan115, quark, uc, baidu, tianyi }

extension CloudKindX on CloudKind {
  String get id => switch (this) {
        CloudKind.pan115 => '115',
        CloudKind.quark => 'quark',
        CloudKind.uc => 'uc',
        CloudKind.baidu => 'baidu',
        CloudKind.tianyi => 'tianyi',
      };
  String get label => switch (this) {
        CloudKind.pan115 => '115 网盘',
        CloudKind.quark => '夸克网盘',
        CloudKind.uc => 'UC 网盘',
        CloudKind.baidu => '百度网盘',
        CloudKind.tianyi => '天翼云盘',
      };
  String get rootId => switch (this) {
        CloudKind.baidu => '/',
        CloudKind.tianyi => '-11',
        _ => '0',
      };
  bool get supportsQr =>
      this == CloudKind.pan115 || this == CloudKind.quark;
  String get loginHint => switch (this) {
        CloudKind.pan115 =>
          '推荐扫码：用 115 App 扫一扫确认。也可粘贴 Cookie（需含 UID、CID、SEID）。',
        CloudKind.quark =>
          '推荐扫码：用夸克 App 扫一扫确认。也可粘贴 Cookie（需含 __pus）。',
        CloudKind.uc => '粘贴 UC 网盘网页版 Cookie（需含 __pus）。',
        CloudKind.baidu =>
          '粘贴百度网盘网页版 Cookie（需含 BDUSS）。非会员播放会被百度限速，大文件可能拒绝直链。',
        CloudKind.tianyi =>
          '粘贴天翼云盘网页版 Cookie（cloud.189.cn，需含 COOKIE_LOGIN_USER）。',
      };
  String get cookieHint => switch (this) {
        CloudKind.pan115 => 'UID=...; CID=...; SEID=...',
        CloudKind.quark => '__pus=...; __kp=...; __kps=...',
        CloudKind.uc => '__pus=...',
        CloudKind.baidu => 'BDUSS=...; STOKEN=...',
        CloudKind.tianyi => 'COOKIE_LOGIN_USER=...',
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

class CloudPlay {
  final String url;
  final Map<String, String> headers;
  const CloudPlay(this.url, this.headers);
}

class CloudDrives {
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
  static final Map<CloudKind, String> _cookies = {};
  static bool _loaded = false;

  static String _key(CloudKind k) => 'cloud_${k.id}_cookie';

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final p = await SharedPreferences.getInstance();
    for (final k in CloudKind.values) {
      _cookies[k] = p.getString(_key(k)) ?? '';
    }
  }

  static bool loggedIn(CloudKind k) => (_cookies[k] ?? '').isNotEmpty;

  static Future<void> _saveCookie(CloudKind k, String cookie) async {
    _cookies[k] = cookie;
    final p = await SharedPreferences.getInstance();
    await p.setString(_key(k), cookie);
  }

  static Future<void> logout(CloudKind k) async {
    await load();
    _cookies[k] = '';
    final p = await SharedPreferences.getInstance();
    await p.remove(_key(k));
  }

  /// 粘贴 Cookie 登录：先用它拉一次根目录，成功才保存。
  static Future<void> loginWithCookie(CloudKind k, String raw) async {
    await load();
    final cookie = raw.trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
    if (cookie.isEmpty || !cookie.contains('=')) {
      throw Exception('Cookie 格式不对，应形如 ${k.cookieHint}');
    }
    final prev = _cookies[k] ?? '';
    _cookies[k] = cookie;
    try {
      await list(k, k.rootId);
    } catch (e) {
      _cookies[k] = prev;
      throw Exception('Cookie 无效或已过期：${_clean(e)}');
    }
    await _saveCookie(k, cookie);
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
      if ((_cookies[k] ?? '').isNotEmpty) 'Cookie': _cookies[k]!,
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
        return true;
      default:
        throw Exception('${k.label} 不支持扫码登录');
    }
  }

  // ================= 文件列表 =================

  static Future<List<CloudFile>> list(CloudKind k, String parentId) async {
    await load();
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
    }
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

  static Future<List<CloudFile>> _listTianyi(String folderId) async {
    final out = <CloudFile>[];
    for (var page = 1; page <= 50; page++) {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final j = await _getJson(
          CloudKind.tianyi,
          'https://cloud.189.cn/api/open/file/listFiles.action'
          '?noCache=$ts&pageNum=$page&pageSize=200&mediaType=0'
          '&folderId=$folderId&iconOption=5&orderBy=lastOpTime'
          '&descending=true&recursive=0',
          referer: 'https://cloud.189.cn/');
      final err = '${j['errorCode'] ?? ''}';
      if (err.isNotEmpty && err != '0') {
        throw Exception(err == 'InvalidSessionKey' ||
                err.contains('Session')
            ? '天翼登录已过期，请重新粘贴 Cookie'
            : '天翼列表失败（$err ${j['errorMsg'] ?? ''}）');
      }
      final ao = (j['fileListAO'] as Map?)?.cast<String, dynamic>() ?? {};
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
    }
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
    final ts = DateTime.now().millisecondsSinceEpoch;
    final j = await _getJson(
        CloudKind.tianyi,
        'https://cloud.189.cn/api/open/file/getFileDownloadUrl.action'
        '?fileId=${f.id}&dt=3&flag=1&noCache=$ts',
        referer: 'https://cloud.189.cn/');
    final err = '${j['errorCode'] ?? ''}';
    if (err.isNotEmpty && err != '0') {
      throw Exception('天翼取直链失败（$err ${j['errorMsg'] ?? ''}）');
    }
    var url = '${j['fileDownloadUrl'] ?? ''}';
    if (url.isEmpty) throw Exception('天翼没拿到播放直链');
    url = url.replaceAll('&amp;', '&');
    return CloudPlay(url, _playHeaders(CloudKind.tianyi, 'https://cloud.189.cn/'));
  }
}
