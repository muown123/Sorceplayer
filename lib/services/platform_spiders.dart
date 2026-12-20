import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'source_config.dart';
import 'spider.dart';

/// 平台直连源：哔哩哔哩 / 抖音 / 红果短剧。
///
/// 三家免登录能力实测（2026-12-19，助手出口 + 公开接口）：
/// - 哔哩哔哩：热门/分区/搜索/详情/播放全通。播放接口要
///   buvid3/buvid4 设备 cookie（finger/spi 匿名下发）防 412，
///   免登录 durl mp4 最高 720P；源配置粘贴登录 Cookie
///   （含 SESSDATA）后请求 1080P。番剧/大会员内容不在此列。
/// - 抖音：热搜榜免登录可浏览；搜索接口免登录返回
///   status_code=2483「请先登录」，详情接口被 Argus 签名拦截。
///   源配置粘贴 douyin.com 登录 Cookie 后尝试搜索/详情/播放，
///   能否通过以抖音风控为准，不保证。
/// - 红果短剧：短剧搜索/详情/播放要 App 设备签名
///   （x-gorgon/x-medusa 等）+ 播放地址解密，不是账号登录
///   问题，粘贴 Cookie 也解决不了；无签名只有小说发现页。
///   这里保留真实入口并尝试无签名接口，失败给明确说明，
///   短剧请走已有的 iDuanju/HG 红果插件源。
///
/// 配置键 = Site.api（bilibili:// / douyin:// / hongguo://），
/// 站点页「登录」进登录页（扫码/验证码/密码/网页，见
/// platform_login.dart），也可手动粘贴 Cookie，只存本机。

const _desktopUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/130.0 Safari/537.36';

String _stripHtml(String s) =>
    s.replaceAll(RegExp(r'<[^>]+>'), '').trim();

String _fmtCount(num? n) {
  if (n == null || n <= 0) return '';
  if (n >= 100000000) return '${(n / 100000000).toStringAsFixed(1)}亿';
  if (n >= 10000) return '${(n / 10000).toStringAsFixed(1)}万';
  return '$n';
}

String _fmtDuration(num? sec) {
  if (sec == null || sec <= 0) return '';
  final s = sec.toInt();
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, r = s % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = r.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

Map<String, dynamic> _asMap(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

List<dynamic> _asList(Object? v) => v is List ? v : const [];

// ---------------------------------------------------------------- B站

class BilibiliSpider implements Spider {
  @override
  final String name;
  BilibiliSpider({this.name = '哔哩哔哩'});

  static const configKey = 'bilibili://';
  static String? _buvidCookie;

  static const _cats = <(String, String)>[
    ('popular', '热门'),
    ('1', '动画'),
    ('3', '音乐'),
    ('4', '游戏'),
    ('36', '知识'),
    ('188', '科技'),
    ('234', '运动'),
    ('223', '汽车'),
    ('160', '生活'),
    ('211', '美食'),
    ('218', '动物圈'),
    ('119', '鬼畜'),
    ('155', '时尚'),
    ('5', '娱乐'),
    ('181', '影视'),
    ('177', '纪录片'),
    ('23', '电影'),
    ('11', '电视剧'),
  ];

  Future<String> _cookie() async {
    final cfg = await SourceConfigs.load(configKey);
    var user = cfg.cookie.trim();
    if (_buvidCookie == null) {
      try {
        final resp = await http.get(
          Uri.parse('https://api.bilibili.com/x/frontend/finger/spi'),
          headers: {'User-Agent': _desktopUa},
        ).timeout(const Duration(seconds: 10));
        final data = _asMap(jsonDecode(resp.body))['data'];
        final m = _asMap(data);
        if ('${m['b_3'] ?? ''}'.isNotEmpty) {
          _buvidCookie = 'buvid3=${m['b_3']}; buvid4=${m['b_4']}';
        }
      } catch (_) {}
    }
    final parts = <String>[
      if (user.isNotEmpty) user.replaceAll(RegExp(r';\s*$'), ''),
      if (_buvidCookie != null && !user.contains('buvid3=')) _buvidCookie!,
    ];
    return parts.join('; ');
  }

  Future<Map<String, dynamic>> _get(String url, {String? referer}) async {
    final cookie = await _cookie();
    final resp = await http.get(Uri.parse(url), headers: {
      'User-Agent': _desktopUa,
      'Referer': referer ?? 'https://www.bilibili.com/',
      if (cookie.isNotEmpty) 'Cookie': cookie,
    }).timeout(const Duration(seconds: 20));
    if (resp.statusCode == 412) {
      _buvidCookie = null; // 设备 cookie 被风控，下次重新下发
      throw Exception('哔哩哔哩风控拦截（412），稍后重试或换网络节点');
    }
    if (resp.statusCode != 200) {
      throw Exception('哔哩哔哩请求失败 HTTP ${resp.statusCode}');
    }
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    final code = (j['code'] as num?)?.toInt() ?? -1;
    if (code != 0) {
      throw Exception('哔哩哔哩接口返回 $code：${j['message'] ?? ''}');
    }
    return _asMap(j['data']);
  }

  Vod _toVod(Map<String, dynamic> v) {
    var pic = '${v['pic'] ?? ''}';
    if (pic.startsWith('http://')) pic = 'https://${pic.substring(7)}';
    if (pic.startsWith('//')) pic = 'https:$pic';
    // 封面清晰度：要 1600x900 90q webp。实测（2026-12-21
    // 热门同图）：原图 2560x1440 jpg 253KB；1280 档默认
    // 质量 webp 仅 28KB 压缩过重、90q 为 55KB；1600/90q
    // 约 70KB，竖卡裁切后有效约 637x900，够三列 3 倍屏
    // 且详情背景全宽也不糊。已带 @尺寸 的抬到同档。
    if (pic.isNotEmpty) {
      if (pic.contains('@')) {
        pic = pic.replaceAll(
            RegExp(r'@\d+w_\d+h(_\d+[a-z])?(_\d+q)?(\.[A-Za-z0-9]+)?$'),
            '@1600w_900h_1c_90q.webp');
      } else {
        pic = '$pic@1600w_900h_1c_90q.webp';
      }
    }
    final owner = _asMap(v['owner']);
    final stat = _asMap(v['stat']);
    final author = '${owner['name'] ?? v['author'] ?? ''}';
    final play = _fmtCount((stat['view'] as num?) ?? (v['play'] as num?));
    final dur = v['duration'] is num
        ? _fmtDuration(v['duration'] as num)
        : '${v['duration'] ?? ''}';
    return Vod(
      id: '${v['bvid'] ?? ''}',
      name: _stripHtml('${v['title'] ?? ''}'),
      pic: pic,
      picHeaders: const {'Referer': 'https://www.bilibili.com/'},
      remarks: [
        if (author.isNotEmpty) author,
        if (play.isNotEmpty) '$play播放',
        if (dur.isNotEmpty) dur,
      ].join(' · '),
      content: '${v['desc'] ?? v['description'] ?? ''}'.trim().isEmpty
          ? null
          : '${v['desc'] ?? v['description']}',
    );
  }

  @override
  Future<void> init(String? ext) async {}

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final vods = await category('popular', 1);
    return (
      [for (final c in _cats) Category(id: c.$1, name: c.$2)],
      vods,
    );
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    if (typeId == 'popular') {
      final data = await _get(
          'https://api.bilibili.com/x/web-interface/popular?ps=20&pn=$page');
      return [
        for (final v in _asList(data['list']))
          if ('${_asMap(v)['bvid'] ?? ''}'.isNotEmpty) _toVod(_asMap(v)),
      ];
    }
    final data = await _get(
        'https://api.bilibili.com/x/web-interface/newlist?rid=$typeId&ps=20&pn=$page');
    return [
      for (final v in _asList(data['archives']))
        if ('${_asMap(v)['bvid'] ?? ''}'.isNotEmpty) _toVod(_asMap(v)),
    ];
  }

  static String? extractBvid(String text) {
    final m = RegExp(r'BV[0-9A-Za-z]{10}').firstMatch(text);
    return m?[0];
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final bvid = extractBvid(keyword);
    if (bvid != null) {
      final d = await detail(bvid);
      return d == null ? [] : [d];
    }
    final data = await _get(
        'https://api.bilibili.com/x/web-interface/search/type'
        '?search_type=video&page=1&keyword=${Uri.encodeQueryComponent(keyword)}',
        referer: 'https://search.bilibili.com/');
    return [
      for (final v in _asList(data['result']))
        if ('${_asMap(v)['bvid'] ?? ''}'.isNotEmpty) _toVod(_asMap(v)),
    ];
  }

  @override
  Future<Vod?> detail(String id) async {
    final bvid = extractBvid(id) ?? id;
    final data = await _get(
        'https://api.bilibili.com/x/web-interface/view?bvid=$bvid',
        referer: 'https://www.bilibili.com/video/$bvid');
    final pages = _asList(data['pages']);
    final eps = <String>[];
    if (pages.isEmpty) {
      eps.add('播放\$$bvid:${data['cid']}');
    } else {
      for (var i = 0; i < pages.length; i++) {
        final p = _asMap(pages[i]);
        final part = '${p['part'] ?? ''}'
            .replaceAll(RegExp(r'[$#]'), ' ')
            .trim();
        final label = pages.length == 1
            ? '播放'
            : 'P${i + 1}${part.isEmpty ? '' : ' $part'}';
        eps.add('$label\$$bvid:${p['cid']}');
      }
    }
    final base = _toVod(data);
    return Vod(
      id: bvid,
      name: base.name,
      pic: base.pic,
      picHeaders: base.picHeaders,
      remarks: base.remarks,
      content: base.content,
      actor: '${_asMap(data['owner'])['name'] ?? ''}',
      playFrom: '哔哩哔哩',
      playUrl: eps.join('#'),
      backdrops: base.pic.isEmpty ? const [] : [base.pic],
    );
  }

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final parts = id.split(':');
    if (parts.length != 2) throw Exception('哔哩哔哩播放参数无效');
    final bvid = parts[0], cid = parts[1];
    final cfg = await SourceConfigs.load(configKey);
    final loggedIn = cfg.cookie.contains('SESSDATA');
    // fnval=1 要 durl 单文件 mp4（音画合一），免登录最高 720P，
    // 登录后请求 1080P，拿不到自动降档（accept_quality 为准）。
    final qn = loggedIn ? 80 : 64;
    final data = await _get(
        'https://api.bilibili.com/x/player/playurl?bvid=$bvid&cid=$cid'
        '&qn=$qn&fnval=1&fnver=0&fourk=1',
        referer: 'https://www.bilibili.com/video/$bvid');
    final durl = _asList(data['durl']);
    if (durl.isEmpty) {
      throw Exception('哔哩哔哩未返回播放地址（可能需登录/大会员）');
    }
    final url = '${_asMap(durl.first)['url'] ?? ''}';
    if (url.isEmpty) throw Exception('哔哩哔哩播放地址为空');
    return (
      url: url,
      parse: false,
      headers: {
        'User-Agent': _desktopUa,
        'Referer': 'https://www.bilibili.com/video/$bvid',
      },
    );
  }
}

// ---------------------------------------------------------------- 抖音

class DouyinSpider implements Spider {
  @override
  final String name;
  DouyinSpider({this.name = '抖音'});

  static const configKey = 'douyin://';
  static const _loginHint =
      '抖音搜索/播放需登录：点右上角「登录」，扫码或网页登录'
      '（也可手动粘贴 Cookie，只存本机）。热搜榜免登录可浏览。';

  Future<Map<String, String>> _headers() async {
    final cfg = await SourceConfigs.load(configKey);
    return {
      'User-Agent': _desktopUa,
      'Referer': 'https://www.douyin.com/',
      if (cfg.cookie.trim().isNotEmpty) 'Cookie': cfg.cookie.trim(),
    };
  }

  Future<bool> get _hasCookie async =>
      (await SourceConfigs.load(configKey)).cookie.trim().isNotEmpty;

  @override
  Future<void> init(String? ext) async {}

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final vods = await category('hot', 1);
    return ([const Category(id: 'hot', name: '热搜榜')], vods);
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    if (page > 1) return [];
    final resp = await http.get(
      Uri.parse('https://www.douyin.com/aweme/v1/web/hot/search/list/'
          '?device_platform=webapp&aid=6383&channel=channel_pc_web&detail_list=1'),
      headers: await _headers(),
    ).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('抖音热搜榜请求失败 HTTP ${resp.statusCode}');
    }
    final j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    final data = _asMap(j['data']);
    final out = <Vod>[];
    for (final w in _asList(data['word_list'])) {
      final m = _asMap(w);
      final cover = _asList(_asMap(m['word_cover'])['url_list']);
      final hot = _fmtCount(m['hot_value'] as num?);
      out.add(Vod(
        id: '${m['group_id'] ?? ''}',
        name: '${m['word'] ?? ''}',
        pic: cover.isEmpty ? '' : '${cover.first}',
        picHeaders: const {'Referer': 'https://www.douyin.com/'},
        remarks: [
          if ('${m['position'] ?? ''}'.isNotEmpty) '第${m['position']}名',
          if (hot.isNotEmpty) '热度$hot',
        ].join(' · '),
      ));
    }
    if (out.isEmpty) throw Exception('抖音热搜榜为空（可能被风控，稍后重试）');
    return out;
  }

  static String? extractAwemeId(String text) {
    final m = RegExp(r'(?:video/|aweme_id=|modal_id=)(\d{15,})')
        .firstMatch(text);
    if (m != null) return m[1];
    final bare = RegExp(r'^\d{15,}$').firstMatch(text.trim());
    return bare?[0];
  }

  /// 抖音封面取高清档：origin_cover 是原图档，cover 常是
  /// 缩略档；三档里按声明宽高取像素最大的一档（同档多
  /// host 取第一个），同步原站清晰度，不拿小图放大。
  String _bestCover(Map<String, dynamic> video) {
    var best = '';
    var bestArea = -1;
    for (final key in ['origin_cover', 'cover', 'dynamic_cover']) {
      final c = _asMap(video[key]);
      final urls = _asList(c['url_list']);
      if (urls.isEmpty) continue;
      final w = (c['width'] as num?)?.toInt() ?? 0;
      final h = (c['height'] as num?)?.toInt() ?? 0;
      // 无尺寸声明时 origin_cover 优先（排在前面且面积同为
      // 0 时不被后面的 cover 顶掉）。
      final area = w * h;
      if (best.isEmpty || area > bestArea) {
        best = '${urls.first}';
        bestArea = area;
      }
    }
    return best;
  }

  Vod _awemeToVod(Map<String, dynamic> a) {
    final video = _asMap(a['video']);
    final author = _asMap(a['author']);
    return Vod(
      id: '${a['aweme_id'] ?? ''}',
      name: '${a['desc'] ?? ''}'.trim().isEmpty
          ? '抖音视频'
          : '${a['desc']}',
      pic: _bestCover(video),
      picHeaders: const {'Referer': 'https://www.douyin.com/'},
      remarks: '${author['nickname'] ?? ''}',
      actor: '${author['nickname'] ?? ''}',
    );
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final awemeId = extractAwemeId(keyword);
    if (awemeId != null) {
      final d = await detail(awemeId);
      return d == null ? [] : [d];
    }
    if (!await _hasCookie) throw Exception(_loginHint);
    final resp = await http.get(
      Uri.parse('https://www.douyin.com/aweme/v1/web/search/item/'
          '?device_platform=webapp&aid=6383&channel=channel_pc_web'
          '&search_channel=aweme_video_web&count=20&offset=0'
          '&keyword=${Uri.encodeQueryComponent(keyword)}'),
      headers: await _headers(),
    ).timeout(const Duration(seconds: 20));
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    Map<String, dynamic> j;
    try {
      j = _asMap(jsonDecode(body));
    } catch (_) {
      throw Exception('抖音搜索被风控拦截（签名校验），Cookie 可能已失效');
    }
    if ((j['status_code'] as num?)?.toInt() == 2483) {
      throw Exception(_loginHint);
    }
    final out = <Vod>[];
    for (final item in _asList(j['data'])) {
      final aweme = _asMap(_asMap(item)['aweme_info']);
      if ('${aweme['aweme_id'] ?? ''}'.isNotEmpty) {
        out.add(_awemeToVod(aweme));
      }
    }
    if (out.isEmpty) {
      throw Exception('抖音搜索无结果或被风控（${j['status_msg'] ?? '空响应'}）');
    }
    return out;
  }

  /// 详情：带 Cookie 尝试 aweme/detail；免登录/被拦时返回
  /// 带说明的详情（无播放线路），不假装能播。
  @override
  Future<Vod?> detail(String id) async {
    final awemeId = extractAwemeId(id) ?? id;
    try {
      final resp = await http.get(
        Uri.parse('https://www.douyin.com/aweme/v1/web/aweme/detail/'
            '?device_platform=webapp&aid=6383&aweme_id=$awemeId'),
        headers: await _headers(),
      ).timeout(const Duration(seconds: 20));
      final j = _asMap(
          jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true)));
      final detail = _asMap(j['aweme_detail']);
      if ('${detail['aweme_id'] ?? ''}'.isEmpty) {
        throw Exception('empty');
      }
      final base = _awemeToVod(detail);
      return Vod(
        id: awemeId,
        name: base.name,
        pic: base.pic,
        picHeaders: base.picHeaders,
        remarks: base.remarks,
        actor: base.actor,
        content: base.name,
        playFrom: '抖音',
        playUrl: '播放\$$awemeId',
      );
    } catch (_) {
      return Vod(
        id: awemeId,
        name: '抖音视频 $awemeId',
        remarks: '需登录',
        content: _loginHint,
      );
    }
  }

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final resp = await http.get(
      Uri.parse('https://www.douyin.com/aweme/v1/web/aweme/detail/'
          '?device_platform=webapp&aid=6383&aweme_id=$id'),
      headers: await _headers(),
    ).timeout(const Duration(seconds: 20));
    Map<String, dynamic> j;
    try {
      j = _asMap(jsonDecode(utf8.decode(resp.bodyBytes)));
    } catch (_) {
      throw Exception(_loginHint);
    }
    final video = _asMap(_asMap(j['aweme_detail'])['video']);
    // 优先最高码率档，其次 play_addr
    var best = '';
    var bestRate = -1;
    for (final b in _asList(video['bit_rate'])) {
      final m = _asMap(b);
      final urls = _asList(_asMap(m['play_addr'])['url_list']);
      final rate = (m['bit_rate'] as num?)?.toInt() ?? 0;
      if (urls.isNotEmpty && rate > bestRate) {
        bestRate = rate;
        best = '${urls.first}';
      }
    }
    if (best.isEmpty) {
      final urls = _asList(_asMap(video['play_addr'])['url_list']);
      if (urls.isNotEmpty) best = '${urls.first}';
    }
    if (best.isEmpty) throw Exception(_loginHint);
    return (
      url: best.replaceAll('playwm', 'play'),
      parse: false,
      headers: {
        'User-Agent': _desktopUa,
        'Referer': 'https://www.douyin.com/',
      },
    );
  }
}

// ---------------------------------------------------------------- 红果

class HongguoSpider implements Spider {
  @override
  final String name;
  HongguoSpider({this.name = '红果短剧'});

  static const configKey = 'hongguo://';
  static const _hint =
      '红果可点右上角「登录」扫码保存登录态；但短剧的搜索/详情/'
      '播放还要红果 App 的设备签名（x-gorgon/x-medusa）并解密'
      '播放地址，登录本身解不了播放。Sorce 内请用已有的 '
      'iDuanju/HG 红果插件源看短剧；这里保留入口，接口放开'
      '免签名时会直接可用。';

  static const _ua =
      'com.phoenix.read/73932 (Linux; Android 13; zh_CN) '
      'Cronet/TTNetVersion:4.2.152.11-tiktok';
  static const _query =
      'aid=8662&app_name=novelread&device_platform=android'
      '&version_code=73932&version_name=7.3.9.32'
      '&device_id=1234567890123456&iid=1234567890123456'
      '&channel=xiaomi_8662_64';

  @override
  Future<void> init(String? ext) async {}

  /// 红果封面升档：novel-pic 缩略指令抬到 1080 宽
  /// （tplv-shrink:1080:0），.heic Flutter 解不了换
  /// .image 由 CDN 转码；其余原样（带签名不乱改）。
  static String _hdCover(String raw) {
    var pic = raw.trim();
    if (pic.startsWith('//')) pic = 'https:$pic';
    final m = RegExp(r'novel-pic/([A-Za-z0-9_-]+)').firstMatch(pic);
    if (m != null) {
      return 'https://p3-novel.byteimg.com/novel-pic/${m[1]}'
          '~tplv-shrink:1080:0.image';
    }
    if (pic.contains('.heic')) pic = pic.replaceAll('.heic', '.image');
    return pic;
  }

  /// 递归收集响应里带 series_id 的短剧卡片（无签名接口若
  /// 返回短剧数据即可直接展示；目前实测只回小说发现页）。
  List<Vod> _collectSeries(Object? node, Set<String> seen) {
    final out = <Vod>[];
    void walk(Object? o) {
      if (o is Map) {
        final m = o.cast<String, dynamic>();
        final sid = '${m['series_id'] ?? ''}';
        if (sid.isNotEmpty && seen.add(sid)) {
          final title =
              '${m['series_title'] ?? m['title'] ?? ''}'.trim();
          if (title.isNotEmpty) {
            out.add(Vod(
              id: sid,
              name: title,
              pic: _hdCover(
                  '${m['series_cover'] ?? m['series_cover_url'] ?? m['cover'] ?? m['cover_url'] ?? m['thumb_url'] ?? ''}'),
              remarks: '${m['episode_cnt'] ?? ''}'.isEmpty
                  ? ''
                  : '共${m['episode_cnt']}集',
              content: '${m['series_intro'] ?? m['intro'] ?? ''}',
            ));
          }
        }
        for (final v in m.values) {
          walk(v);
        }
      } else if (o is List) {
        for (final v in o) {
          walk(v);
        }
      }
    }

    walk(node);
    return out;
  }

  Future<List<Vod>> _tryUnsigned(String url) async {
    try {
      final cfg = await SourceConfigs.load(configKey);
      final resp = await http.get(Uri.parse(url), headers: {
        'User-Agent': _ua,
        if (cfg.cookie.trim().isNotEmpty) 'Cookie': cfg.cookie.trim(),
      }).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) return [];
      return _collectSeries(
          jsonDecode(utf8.decode(resp.bodyBytes)), <String>{});
    } catch (_) {
      return [];
    }
  }

  Vod get _explainVod => const Vod(
        id: 'hongguo-explain',
        name: '红果短剧（需 App 设备签名）',
        remarks: '看说明',
        content: _hint,
      );

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final vods = await _tryUnsigned(
        'https://api5-normal-sinfonlinea.fqnovel.com'
        '/reading/bookapi/bookmall/tab/v?$_query');
    return (
      [const Category(id: 'discover', name: '发现')],
      vods.isEmpty ? [_explainVod] : vods,
    );
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    if (page > 1) return [];
    final vods = await _tryUnsigned(
        'https://api5-normal-sinfonlinea.fqnovel.com'
        '/reading/bookapi/bookmall/tab/v?$_query');
    return vods.isEmpty ? [_explainVod] : vods;
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final vods = await _tryUnsigned(
        'https://api5-normal-sinfonlinea.fqnovel.com'
        '/reading/bookapi/search/tab/v?$_query'
        '&query=${Uri.encodeQueryComponent(keyword)}'
        '&tab_type=11&search_source=1&count=20&offset=0');
    if (vods.isEmpty) throw Exception(_hint);
    return vods;
  }

  @override
  Future<Vod?> detail(String id) async {
    if (id == 'hongguo-explain') return _explainVod;
    return Vod(id: id, name: '红果短剧', content: _hint, remarks: '需签名');
  }

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    throw Exception(_hint);
  }
}
