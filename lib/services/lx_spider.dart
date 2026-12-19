import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'js_bridge.dart';
import 'plugin_guard.dart';
import 'tvbox.dart';
import 'local_files.dart';

/// LX Music 自定义源引擎。
///
/// 脚本形状（LX 桌面端自定义源规范）：顶层用
/// `globalThis.lx = {EVENT_NAMES, on, send, request, utils, version,
/// env}` 宿主 API，`on(EVENT_NAMES.request, handler)` 注册处理器
/// （action: musicUrl / lyric / pic），`send(EVENT_NAMES.inited,
/// {sources:{kw/kg/tx/wy/mg/local:{name,type,actions,qualitys}}})`
/// 声明支持的平台。脚本头注释带 @name/@version。
///
/// LX 源本身不提供搜索/榜单：search/charts 在 Dart 侧按 inited
/// 声明的平台调各平台公开搜索接口组装 LX 标准 musicInfo
/// （songmid/name/singer/albumName/albumId/interval/img/types/
/// _types，kg 带 hash、tx 带 strMediaMid、mg 带 copyrightId），
/// play/lyrics 再把 musicInfo 原样回传给脚本 handler 取链。
/// charts 无 LX 接口，用热歌关键词搜索兜底（见 _charts）。
///
/// 重放模型注意：插件顶层可能先 request 初始化（取 token 等）
/// 再 send inited。invokeRaw 传给 bridge 的 pluginCode 用
/// try/catch 包裹吞掉 __need（其它错误照抛），bootstrap 的
/// __call 在 handler/inited 未就绪且 __pendingNeed 存在时抛带
/// __need 的错误，让桥层履行宿主调用后整轮重放。
///
/// 未真机验证：无 LX 真源样本实测播放，搜索接口与 musicInfo
/// 字段按 LX 公开规范组装，待真源导入后在设备上核对。
class LxSpider {
  /// 标识：'lx:<源链接或 file:// 路径>'。
  final String id;
  final String name;

  LxSpider({required this.id, required this.name});

  static final _bridges = <String, JsBridge>{};
  JsBridge get _bridge => _bridges.putIfAbsent(id, JsBridge.new);

  /// 代码缓存带 10 分钟 TTL：源更新后不会永久用旧代码。
  static final _codeCache = <String, (String, int)>{};
  static const _codeTtlMs = 10 * 60 * 1000;

  /// meta（inited 声明）缓存，与代码同 TTL；search/charts 靠它
  /// 知道该搜哪些平台，play 靠它把音质夹到声明范围内。
  static final _metaCache = <String, (Map<String, dynamic>, int)>{};

  static void clearCodeCache() {
    _codeCache.clear();
    _metaCache.clear();
  }

  static void seedCode(String id, String code) =>
      _codeCache[id] = (code, DateTime.now().millisecondsSinceEpoch);

  Future<String> _code() async {
    final cached = _codeCache[id];
    if (cached != null &&
        DateTime.now().millisecondsSinceEpoch - cached.$2 < _codeTtlMs) {
      return cached.$1;
    }
    final origin = id.startsWith('lx:') ? id.substring(3) : id;
    String code;
    if (LocalFiles.isLocalRef(origin)) {
      code = await LocalFiles.readText(origin);
    } else {
      final _u = Uri.parse(origin);
      final resp = await http.get(
          _u.replace(queryParameters: {
            ..._u.queryParameters,
            '_sorce_t': '${DateTime.now().millisecondsSinceEpoch}'
          }),
          headers: const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36'
      }).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw Exception('LX 源下载失败 HTTP ${resp.statusCode}');
      }
      code = utf8.decode(resp.bodyBytes, allowMalformed: true);
    }
    if (code.length > 2 * 1024 * 1024) {
      throw Exception('LX 源代码过大（${code.length ~/ 1024} KB），已中止加载');
    }
    _codeCache[id] = (code, DateTime.now().millisecondsSinceEpoch);
    return code;
  }

  /// 脚本头注释 @name/@version/@description/@author。
  Map<String, String> _scriptInfo(String code) {
    final head = code.length > 8192 ? code.substring(0, 8192) : code;
    String pick(String key) {
      final m = RegExp('@$key\\s+([^\\r\\n*]+)').firstMatch(head);
      return m == null ? '' : m[1]!.trim();
    }

    return {
      'name': pick('name').isEmpty ? name : pick('name'),
      'version': pick('version'),
      'description': pick('description'),
      'author': pick('author'),
      'homepage': pick('homepage'),
      // 部分 LX 源从 rawScript 头注释里读用户配置，必须给原文。
      'rawScript': code,
    };
  }

  Future<dynamic> _invokeBridge(
      String method, Map<String, dynamic> args) async {
    final code = await _code();
    final bootstrap = _bootstrap.replaceFirst(
        '__LX_SCRIPT_INFO_JSON__', jsonEncode(_scriptInfo(code)));
    // 顶层初始化 request 未缓存时抛 __need：吞掉让 __call 检查
    // __pendingNeed 后抛给桥层履行；其它顶层错误照抛进错误页。
    final wrapped = 'try {\n$code\n} catch (__lxTopErr) {\n'
        '  if (!(__lxTopErr && __lxTopErr.__need)) throw __lxTopErr;\n'
        '}\n';
    return _bridge.call(
      bootstrap: bootstrap,
      pluginCode: wrapped,
      method: method,
      args: args,
      guard: PluginGuardContext(key: id, name: name),
      freshRuntimePerRound: true,
      maxRounds: 80,
      timeout: const Duration(seconds: 60),
    );
  }

  /// 输出与 MusicFree 一致形状：search→{items:[track]}，
  /// charts→{charts:[{name,tracks}]}，play→{url,headers,quality}，
  /// lyrics→{lrc,tlyric}，meta→{name,version,sources}。
  /// track 带 lxRaw（完整 musicInfo）+ lxSource（平台）供回传。
  Future<dynamic> invokeRaw(String method, Map<String, dynamic> args) async {
    switch (method) {
      case 'meta':
        return _meta();
      case 'search':
        return _search(
            '${args['keyword'] ?? ''}', (args['page'] as num?)?.toInt() ?? 1);
      case 'charts':
        return _charts();
      case 'play':
        return _play(args);
      case 'lyrics':
      case 'pic':
        return _invokeBridge(method, args);
      default:
        throw Exception('LX 源不支持方法 $method');
    }
  }

  /// 取链：请求音质拿不到时逐档降级（后端常某档无资源/未开通，
  /// 如夜雨解析 master/flac24bit/flac/320k/128k 分档返回）；
  /// 网络类错误不降级重试，避免后端已挂时每档都等一遍。
  Future<dynamic> _play(Map<String, dynamic> args) async {
    final clamped = _clampQuality(args);
    final want = '${clamped['quality'] ?? '320k'}';
    const ladder = ['master', 'flac24bit', 'flac', '320k', '128k'];
    final start = ladder.indexOf(want);
    final tries = start < 0 ? [want] : ladder.sublist(start);
    Object? lastError;
    for (final q in tries) {
      try {
        return await _invokeBridge('play', {...clamped, 'quality': q});
      } catch (e) {
        lastError = e;
        final msg = '$e';
        if (msg.contains('连接被关闭') ||
            msg.contains('请求超时') ||
            msg.contains('无法连接') ||
            msg.contains('Connection closed')) {
          rethrow;
        }
      }
    }
    throw lastError ?? Exception('未获取到播放地址，换个源或音质试试');
  }

  Future<Map<String, dynamic>> _meta() async {
    final cached = _metaCache[id];
    if (cached != null &&
        DateTime.now().millisecondsSinceEpoch - cached.$2 < _codeTtlMs) {
      return cached.$1;
    }
    final r = await _invokeBridge('meta', {});
    final meta = <String, dynamic>{
      'name': (r is Map && '${r['name'] ?? ''}'.isNotEmpty)
          ? '${r['name']}'
          : name,
      'version': r is Map ? '${r['version'] ?? ''}' : '',
      'sources': (r is Map && r['sources'] is Map)
          ? Map<String, dynamic>.from(r['sources'] as Map)
          : <String, dynamic>{},
    };
    _metaCache[id] = (meta, DateTime.now().millisecondsSinceEpoch);
    return meta;
  }

  /// 已缓存 meta 时把音质夹到该平台声明的 qualitys 内（源只声明
  /// 128k 时请求 flac 多半直接报错）；没缓存不为此多跑一轮插件。
  Map<String, dynamic> _clampQuality(Map<String, dynamic> args) {
    final quality = '${args['quality'] ?? '320k'}';
    final cached = _metaCache[id];
    if (cached == null) return args;
    final source = '${args['lxSource'] ?? ''}';
    final sources = cached.$1['sources'];
    final decl = sources is Map ? sources[source] : null;
    final qualitys = decl is Map ? decl['qualitys'] : null;
    if (qualitys is! List || qualitys.isEmpty) return args;
    final declared = qualitys.map((e) => '$e').toList();
    if (declared.contains(quality)) return args;
    const order = ['128k', '320k', 'flac', 'flac24bit', 'master'];
    final want = order.indexOf(quality);
    String? best;
    for (final q in declared) {
      final i = order.indexOf(q);
      if (i >= 0 && i <= want) best = q;
    }
    best ??= declared.first;
    return {...args, 'quality': best};
  }

  // ---------- Dart 侧搜索（LX 源不提供搜索） ----------

  static const _platformNames = {
    'kw': '酷我',
    'kg': '酷狗',
    'tx': 'QQ音乐',
    'wy': '网易云',
    'mg': '咪咕',
  };

  Future<Map<String, dynamic>> _search(String keyword, int page) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return {'items': <dynamic>[]};
    final meta = await _meta();
    final sources = meta['sources'] as Map<String, dynamic>;
    final platforms =
        sources.keys.where(_platformNames.containsKey).toList();
    if (platforms.isEmpty) {
      throw Exception(sources.isEmpty
          ? 'LX 源未声明可用平台（inited 未就绪或初始化失败）'
          : '该 LX 源只声明了 local 等平台，暂不支持搜索');
    }
    // 多平台并行合并：单个平台失败不拖垮全部，全失败才抛错。
    final results = await Future.wait(platforms.map((p) async {
      try {
        return (platform: p, tracks: await _searchPlatform(p, kw, page), error: '');
      } catch (e) {
        return (platform: p, tracks: <Map<String, dynamic>>[], error: '$e');
      }
    }));
    final ok = results.where((r) => r.error.isEmpty).toList();
    if (ok.isEmpty) {
      final detail = results
          .map((r) => '${_platformNames[r.platform]}: ${r.error}')
          .join('；');
      throw Exception('各平台搜索均失败（$detail）');
    }
    // 按平台轮询交错，避免一家结果霸屏；同平台同 songmid 去重。
    final items = <Map<String, dynamic>>[];
    final seen = <String>{};
    final maxLen =
        ok.fold(0, (m, r) => r.tracks.length > m ? r.tracks.length : m);
    for (var i = 0; i < maxLen && items.length < 100; i++) {
      for (final r in ok) {
        if (i >= r.tracks.length) continue;
        final t = r.tracks[i];
        if (seen.add('${t['id']}')) items.add(t);
        if (items.length >= 100) break;
      }
    }
    return {'items': items};
  }

  /// LX 无榜单接口：用热歌关键词搜索兜底，榜单名如实标注。
  Future<Map<String, dynamic>> _charts() async {
    final r = await _search('热门歌曲', 1);
    final tracks = (r['items'] as List).take(50).toList();
    if (tracks.isEmpty) throw Exception('榜单为空（LX 源无榜单接口，热歌搜索无结果）');
    return {
      'charts': [
        {'name': '热歌（搜索兜底）', 'tracks': tracks}
      ]
    };
  }

  Future<List<Map<String, dynamic>>> _searchPlatform(
      String platform, String keyword, int page) {
    return switch (platform) {
      'kw' => _searchKw(keyword, page),
      'wy' => _searchWy(keyword, page),
      'tx' => _searchTx(keyword, page),
      'kg' => _searchKg(keyword, page),
      'mg' => _searchMg(keyword, page),
      _ => Future.value(<Map<String, dynamic>>[]),
    };
  }

  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  Future<dynamic> _getJson(Uri uri,
      {Map<String, String> headers = const {}}) async {
    final resp = await http
        .get(uri, headers: {'User-Agent': _ua, ...headers})
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    return _parseJsonLoose(utf8.decode(resp.bodyBytes, allowMalformed: true));
  }

  /// 容忍 JSONP 包裹与酷我偶发的单引号 JSON。
  dynamic _parseJsonLoose(String text) {
    var t = text.trim();
    if (!t.startsWith('{') && !t.startsWith('[')) {
      final start = t.indexOf('{');
      final end = t.lastIndexOf('}');
      if (start < 0 || end <= start) throw Exception('搜索接口返回非 JSON');
      t = t.substring(start, end + 1);
    }
    try {
      return jsonDecode(t);
    } catch (_) {
      return jsonDecode(t.replaceAll("'", '"'));
    }
  }

  String _s(dynamic v) => v == null ? '' : '$v';
  num _n(dynamic v) => v is num ? v : num.tryParse('${v ?? ''}') ?? 0;

  String _decodeEntities(String s) => s
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .trim();

  String? _interval(num seconds) {
    if (seconds <= 0) return null;
    final s = seconds.round();
    final mm = (s ~/ 60).toString().padLeft(2, '0');
    final ss = (s % 60).toString().padLeft(2, '0');
    return '$mm:$ss';
  }

  String? _sizeStr(num bytes) {
    if (bytes <= 0) return null;
    return '${(bytes / 1024 / 1024).toStringAsFixed(2)}MB';
  }

  /// types/_types 组装：入参按 128k/320k/flac 顺序给 (sizeBytes, hash)。
  ({List<Map<String, dynamic>> types, Map<String, dynamic> map}) _types(
      Map<String, ({num size, String? hash})> byQuality) {
    final types = <Map<String, dynamic>>[];
    final map = <String, dynamic>{};
    for (final q in const ['128k', '320k', 'flac']) {
      final e = byQuality[q];
      if (e == null) continue;
      types.add({'type': q, 'size': _sizeStr(e.size)});
      map[q] = {
        'size': _sizeStr(e.size),
        if (e.hash != null && e.hash!.isNotEmpty) 'hash': e.hash,
      };
    }
    if (types.isEmpty) {
      types.add({'type': '128k', 'size': null});
      map['128k'] = {'size': null};
    }
    return (types: types, map: map);
  }

  Map<String, dynamic> _track({
    required String platform,
    required dynamic songmid,
    required String title,
    required String artist,
    required String album,
    required String cover,
    required num durationSec,
    required Map<String, dynamic> musicInfo,
  }) {
    return {
      'id': '${platform}_$songmid',
      'title': title,
      'artist': artist,
      'album': album,
      'cover': cover,
      'duration': durationSec.round(),
      'lxRaw': musicInfo,
      'lxSource': platform,
    };
  }

  Map<String, dynamic> _musicInfo({
    required String platform,
    required dynamic songmid,
    required String name,
    required String singer,
    required String albumName,
    required dynamic albumId,
    required num durationSec,
    required String img,
    required Map<String, ({num size, String? hash})> qualities,
    Map<String, dynamic> extra = const {},
  }) {
    final t = _types(qualities);
    return {
      'id': '${platform}_$songmid',
      'name': name,
      'singer': singer,
      'source': platform,
      'songmid': songmid,
      'interval': _interval(durationSec),
      'img': img.isEmpty ? null : img,
      'albumName': albumName,
      'albumId': albumId,
      'types': t.types,
      '_types': t.map,
      ...extra,
    };
  }

  // 酷我 search.kuwo.cn/r.s
  Future<List<Map<String, dynamic>>> _searchKw(
      String keyword, int page) async {
    final uri = Uri.https('search.kuwo.cn', '/r.s', {
      'client': 'kt',
      'all': keyword,
      'pn': '${page - 1}',
      'rn': '30',
      'uid': '794762570',
      'ver': 'kwplayer_ar_9.2.2.1',
      'vipver': '1',
      'show_copyright_off': '1',
      'newver': '1',
      'ft': 'music',
      'cluster': '0',
      'strategy': '2012',
      'encoding': 'utf8',
      'rformat': 'json',
      'vermerge': '1',
      'mobi': '1',
      'issubtitle': '1',
    });
    final data = await _getJson(uri);
    final list = (data is Map ? data['abslist'] : null) as List? ?? const [];
    final out = <Map<String, dynamic>>[];
    for (final raw in list.whereType<Map>()) {
      final songmid = _s(raw['MUSICRID']).replaceFirst('MUSIC_', '');
      final name = _decodeEntities(_s(raw['SONGNAME']));
      if (songmid.isEmpty || name.isEmpty) continue;
      final singer = _decodeEntities(_s(raw['ARTIST']));
      final albumName = _decodeEntities(_s(raw['ALBUM']));
      final duration = _n(raw['DURATION']);
      final picShort = _s(raw['web_albumpic_short']);
      final img = picShort.isEmpty
          ? ''
          : 'https://img1.kuwo.cn/star/albumcover/$picShort';
      // N_MINFO: level:ph,bitrate:2000,format:flac,size:...;level:pp,...
      final qualities = <String, ({num size, String? hash})>{};
      for (final seg in _s(raw['N_MINFO']).split(';')) {
        final kv = <String, String>{};
        for (final part in seg.split(',')) {
          final i = part.indexOf(':');
          if (i > 0) kv[part.substring(0, i).trim()] = part.substring(i + 1).trim();
        }
        final size = _n(kv['size']);
        if (kv['format'] == 'flac') {
          qualities['flac'] = (size: size, hash: null);
        } else if ((_n(kv['bitrate'])) >= 320) {
          qualities['320k'] = (size: size, hash: null);
        } else if ((_n(kv['bitrate'])) >= 128) {
          qualities['128k'] = (size: size, hash: null);
        }
      }
      if (qualities.isEmpty) {
        qualities['128k'] = (size: 0, hash: null);
        qualities['320k'] = (size: 0, hash: null);
      }
      final info = _musicInfo(
        platform: 'kw',
        songmid: songmid,
        name: name,
        singer: singer,
        albumName: albumName,
        albumId: _s(raw['ALBUMID']),
        durationSec: duration,
        img: img,
        qualities: qualities,
      );
      out.add(_track(
        platform: 'kw',
        songmid: songmid,
        title: name,
        artist: singer,
        album: albumName,
        cover: img,
        durationSec: duration,
        musicInfo: info,
      ));
    }
    return out;
  }

  // 网易云 music.163.com/api/search/get/web
  Future<List<Map<String, dynamic>>> _searchWy(
      String keyword, int page) async {
    final resp = await http.post(
      Uri.https('music.163.com', '/api/search/get/web', {'csrf_token': ''}),
      headers: const {
        'User-Agent': _ua,
        'Referer': 'https://music.163.com',
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body: {
        'hlpretag': '',
        'hlposttag': '',
        's': keyword,
        'type': '1',
        'offset': '${(page - 1) * 30}',
        'total': 'true',
        'limit': '30',
      },
    ).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
    final data =
        _parseJsonLoose(utf8.decode(resp.bodyBytes, allowMalformed: true));
    final songs =
        (((data as Map?)?['result'] as Map?)?['songs'] as List?) ?? const [];
    final out = <Map<String, dynamic>>[];
    for (final raw in songs.whereType<Map>()) {
      final songmid = raw['id'];
      final name = _s(raw['name']);
      if (songmid == null || name.isEmpty) continue;
      final artists = (raw['artists'] as List? ?? const [])
          .whereType<Map>()
          .map((a) => _s(a['name']))
          .where((e) => e.isNotEmpty)
          .join('、');
      final album = raw['album'] as Map? ?? const {};
      final duration = _n(raw['duration']) / 1000;
      final img = _s(album['picUrl']);
      num sizeOf(String key) =>
          _n((raw[key] as Map?)?['size']);
      final qualities = <String, ({num size, String? hash})>{};
      if (raw['lMusic'] != null) {
        qualities['128k'] = (size: sizeOf('lMusic'), hash: null);
      }
      if (raw['hMusic'] != null) {
        qualities['320k'] = (size: sizeOf('hMusic'), hash: null);
      }
      if (raw['sqMusic'] != null) {
        qualities['flac'] = (size: sizeOf('sqMusic'), hash: null);
      }
      if (qualities.isEmpty) {
        qualities['128k'] = (size: 0, hash: null);
        qualities['320k'] = (size: 0, hash: null);
      }
      final info = _musicInfo(
        platform: 'wy',
        songmid: songmid,
        name: name,
        singer: artists,
        albumName: _s(album['name']),
        albumId: album['id'] ?? '',
        durationSec: duration,
        img: img,
        qualities: qualities,
      );
      out.add(_track(
        platform: 'wy',
        songmid: songmid,
        title: name,
        artist: artists,
        album: _s(album['name']),
        cover: img,
        durationSec: duration,
        musicInfo: info,
      ));
    }
    return out;
  }

  // QQ音乐 c.y.qq.com/soso/fcgi-bin/client_search_cp
  Future<List<Map<String, dynamic>>> _searchTx(
      String keyword, int page) async {
    final uri = Uri.https('c.y.qq.com', '/soso/fcgi-bin/client_search_cp', {
      'ct': '24',
      'qqmusic_ver': '1298',
      'new_json': '1',
      'remoteplace': 'txt.yqq.song',
      'searchid': '${DateTime.now().millisecondsSinceEpoch}',
      't': '0',
      'aggr': '1',
      'cr': '1',
      'catZhida': '1',
      'lossless': '0',
      'flag_qc': '0',
      'p': '$page',
      'n': '30',
      'w': keyword,
      'g_tk_new_20200303': '5381',
      'g_tk': '5381',
      'loginUin': '0',
      'hostUin': '0',
      'format': 'json',
      'inCharset': 'utf8',
      'outCharset': 'utf-8',
      'notice': '0',
      'platform': 'yqq.json',
      'needNewCode': '0',
    });
    final data = await _getJson(uri,
        headers: const {'Referer': 'https://y.qq.com/'});
    final list = ((((data as Map?)?['data'] as Map?)?['song']
            as Map?)?['list'] as List?) ??
        const [];
    final out = <Map<String, dynamic>>[];
    for (final raw in list.whereType<Map>()) {
      final songmid = _s(raw['mid']);
      final name = _s(raw['name']);
      if (songmid.isEmpty || name.isEmpty) continue;
      final singer = (raw['singer'] as List? ?? const [])
          .whereType<Map>()
          .map((a) => _s(a['name']))
          .where((e) => e.isNotEmpty)
          .join('、');
      final album = raw['album'] as Map? ?? const {};
      final albumMid = _s(album['mid']);
      final file = raw['file'] as Map? ?? const {};
      final duration = _n(raw['interval']);
      final img = albumMid.isEmpty
          ? ''
          : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg';
      final qualities = <String, ({num size, String? hash})>{};
      if (_n(file['size_128mp3']) > 0) {
        qualities['128k'] = (size: _n(file['size_128mp3']), hash: null);
      }
      if (_n(file['size_320mp3']) > 0) {
        qualities['320k'] = (size: _n(file['size_320mp3']), hash: null);
      }
      if (_n(file['size_flac']) > 0) {
        qualities['flac'] = (size: _n(file['size_flac']), hash: null);
      }
      if (qualities.isEmpty) {
        qualities['128k'] = (size: 0, hash: null);
        qualities['320k'] = (size: 0, hash: null);
      }
      final info = _musicInfo(
        platform: 'tx',
        songmid: songmid,
        name: name,
        singer: singer,
        albumName: _s(album['name']),
        albumId: albumMid,
        durationSec: duration,
        img: img,
        qualities: qualities,
        extra: {
          'songId': raw['id'],
          'albumMid': albumMid,
          'strMediaMid': _s(file['media_mid']),
        },
      );
      out.add(_track(
        platform: 'tx',
        songmid: songmid,
        title: name,
        artist: singer,
        album: _s(album['name']),
        cover: img,
        durationSec: duration,
        musicInfo: info,
      ));
    }
    return out;
  }

  // 酷狗 mobilecdn.kugou.com/api/v3/search/song
  Future<List<Map<String, dynamic>>> _searchKg(
      String keyword, int page) async {
    final uri = Uri.https('mobilecdn.kugou.com', '/api/v3/search/song', {
      'format': 'json',
      'keyword': keyword,
      'page': '$page',
      'pagesize': '30',
      'showtype': '1',
    });
    final data = await _getJson(uri);
    final list =
        (((data as Map?)?['data'] as Map?)?['info'] as List?) ?? const [];
    final out = <Map<String, dynamic>>[];
    for (final raw in list.whereType<Map>()) {
      final name = _decodeEntities(_s(raw['songname']));
      final hash = _s(raw['hash']);
      if (name.isEmpty || hash.isEmpty) continue;
      final songmid = raw['album_audio_id'] ?? raw['audio_id'] ?? hash;
      final singer = _decodeEntities(_s(raw['singername']));
      final albumName = _decodeEntities(_s(raw['album_name']));
      final duration = _n(raw['duration']);
      final img = _s(raw['imgurl']).replaceAll('{size}', '400');
      final qualities = <String, ({num size, String? hash})>{
        '128k': (size: _n(raw['filesize']), hash: hash),
      };
      if (_s(raw['320hash']).isNotEmpty) {
        qualities['320k'] =
            (size: _n(raw['320filesize']), hash: _s(raw['320hash']));
      }
      if (_s(raw['sqhash']).isNotEmpty) {
        qualities['flac'] =
            (size: _n(raw['sqfilesize']), hash: _s(raw['sqhash']));
      }
      final info = _musicInfo(
        platform: 'kg',
        songmid: songmid,
        name: name,
        singer: singer,
        albumName: albumName,
        albumId: raw['album_id'] ?? '',
        durationSec: duration,
        img: img,
        qualities: qualities,
        extra: {'hash': hash},
      );
      out.add(_track(
        platform: 'kg',
        songmid: songmid,
        title: name,
        artist: singer,
        album: albumName,
        cover: img,
        durationSec: duration,
        musicInfo: info,
      ));
    }
    return out;
  }

  // 咪咕 m.music.migu.cn/migu/remoting/scr_search_tag
  Future<List<Map<String, dynamic>>> _searchMg(
      String keyword, int page) async {
    final uri =
        Uri.https('m.music.migu.cn', '/migu/remoting/scr_search_tag', {
      'rows': '30',
      'type': '2',
      'keyword': keyword,
      'pgc': '$page',
    });
    final data = await _getJson(uri,
        headers: const {'Referer': 'https://m.music.migu.cn/'});
    final list = (data is Map ? data['musics'] : null) as List? ?? const [];
    final out = <Map<String, dynamic>>[];
    for (final raw in list.whereType<Map>()) {
      final copyrightId = _s(raw['copyrightId']);
      final name = _decodeEntities(_s(raw['songName'] ?? raw['name']));
      if (copyrightId.isEmpty || name.isEmpty) continue;
      final singer = _decodeEntities(_s(raw['singerName'] ?? raw['singer']));
      final albumName = _decodeEntities(_s(raw['albumName']));
      var img = _s(raw['picUrl'] ?? raw['img']);
      if (img.isEmpty && raw['imgItems'] is List) {
        for (final item in (raw['imgItems'] as List).whereType<Map>()) {
          img = _s(item['img']);
          if (img.isNotEmpty) break;
        }
      }
      // 咪咕搜索接口不给时长/音质明细，按 LX 惯例声明三档。
      final duration = _n(raw['duration']);
      final info = _musicInfo(
        platform: 'mg',
        songmid: copyrightId,
        name: name,
        singer: singer,
        albumName: albumName,
        albumId: _s(raw['albumId']),
        durationSec: duration,
        img: img,
        qualities: const {
          '128k': (size: 0, hash: null),
          '320k': (size: 0, hash: null),
          'flac': (size: 0, hash: null),
        },
        extra: {
          'copyrightId': copyrightId,
          if (_s(raw['lyricUrl']).isNotEmpty) 'lrcUrl': _s(raw['lyricUrl']),
          if (_s(raw['mrcUrl']).isNotEmpty) 'mrcUrl': _s(raw['mrcUrl']),
        },
      );
      out.add(_track(
        platform: 'mg',
        songmid: copyrightId,
        title: name,
        artist: singer,
        album: albumName,
        cover: img,
        durationSec: duration,
        musicInfo: info,
      ));
    }
    return out;
  }

  // ---------- JS bootstrap：globalThis.lx 宿主 API ----------
  // 只挂 globalThis.lx，不声明 lx/request/utils 等变量名，避免与
  // 插件顶层 const 声明重名抛 SyntaxError；内部名一律 __lx 前缀。
  static const _bootstrap = r'''
var __lxHandler = null;
var __lxInited = null;
var __lxUpdateAlert = null;
var __lxInitError = null;
var __lxScriptInfo = __LX_SCRIPT_INFO_JSON__;
if (typeof globalThis.window === 'undefined') globalThis.window = globalThis;
if (typeof globalThis.self === 'undefined') globalThis.self = globalThis;
if (typeof globalThis.console === 'undefined') {
  globalThis.console = { log: function () {}, info: function () {},
    warn: function () {}, error: function () {}, debug: function () {} };
}
function __lxNeedError() {
  var e = new Error('__need');
  e.__need = __pendingNeed;
  return e;
}
function __lxUtf8Enc(s) {
  return new TextEncoder().encode(String(s));
}
function __lxUtf8Dec(bytes) {
  return new TextDecoder().decode(bytes);
}
var __lxB64C = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
function __lxB64Enc(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i += 3) {
    var a = bytes[i], b = i + 1 < bytes.length ? bytes[i + 1] : 0,
        c = i + 2 < bytes.length ? bytes[i + 2] : 0;
    out += __lxB64C.charAt(a >> 2) + __lxB64C.charAt(((a & 3) << 4) | (b >> 4)) +
      (i + 1 < bytes.length ? __lxB64C.charAt(((b & 15) << 2) | (c >> 6)) : '=') +
      (i + 2 < bytes.length ? __lxB64C.charAt(c & 63) : '=');
  }
  return out;
}
function __lxB64Dec(s) {
  s = String(s).replace(/[^A-Za-z0-9+/=]/g, '');
  var out = [];
  for (var i = 0; i < s.length; i += 4) {
    var a = __lxB64C.indexOf(s.charAt(i)), b = __lxB64C.indexOf(s.charAt(i + 1));
    var c = s.charAt(i + 2) === '=' ? -1 : __lxB64C.indexOf(s.charAt(i + 2));
    var d = s.charAt(i + 3) === '=' ? -1 : __lxB64C.indexOf(s.charAt(i + 3));
    if (a < 0 || b < 0) break;
    out.push((a << 2) | (b >> 4));
    if (c >= 0) out.push(((b & 15) << 4) | (c >> 2));
    if (d >= 0) out.push(((c & 3) << 6) | d);
  }
  return new Uint8Array(out);
}
function __lxHexEnc(bytes) {
  var out = '';
  for (var i = 0; i < bytes.length; i++) {
    var h = bytes[i].toString(16);
    out += h.length < 2 ? '0' + h : h;
  }
  return out;
}
function __lxHexDec(s) {
  s = String(s).replace(/[^0-9a-fA-F]/g, '');
  if (s.length % 2) s = '0' + s;
  var out = new Uint8Array(s.length / 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = parseInt(s.substr(i * 2, 2), 16);
  }
  return out;
}
function __lxBytes(v) {
  if (v == null) return new Uint8Array(0);
  if (typeof v === 'string') return __lxUtf8Enc(v);
  if (v instanceof Uint8Array) return v;
  if (v instanceof ArrayBuffer) return new Uint8Array(v);
  if (ArrayBuffer.isView(v)) {
    return new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
  }
  if (Array.isArray(v)) return Uint8Array.from(v);
  if (v.type === 'Buffer' && Array.isArray(v.data)) {
    return Uint8Array.from(v.data);
  }
  if (typeof v.length === 'number') return Uint8Array.from(v);
  throw new Error('无法转换为 buffer: ' + typeof v);
}
function __lxNormEnc(enc) {
  return String(enc || 'utf8').toLowerCase().replace(/[-_]/g, '');
}
function __lxBufToString(buf, encoding) {
  var bytes = __lxBytes(buf);
  var enc = __lxNormEnc(encoding);
  if (enc === 'base64') return __lxB64Enc(bytes);
  if (enc === 'hex') return __lxHexEnc(bytes);
  if (enc === 'binary' || enc === 'latin1' || enc === 'ascii') {
    var out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }
  return __lxUtf8Dec(bytes);
}
function __lxMakeBuf(bytes) {
  var u = new Uint8Array(bytes);
  try {
    u.toString = function (enc) { return __lxBufToString(u, enc || 'utf8'); };
  } catch (e) {}
  return u;
}
function __lxBufFrom(data, encoding) {
  if (typeof data === 'string') {
    var enc = __lxNormEnc(encoding);
    if (enc === 'base64') return __lxMakeBuf(__lxB64Dec(data));
    if (enc === 'hex') return __lxMakeBuf(__lxHexDec(data));
    if (enc === 'binary' || enc === 'latin1' || enc === 'ascii') {
      var out = new Uint8Array(data.length);
      for (var i = 0; i < data.length; i++) out[i] = data.charCodeAt(i) & 255;
      return __lxMakeBuf(out);
    }
    return __lxMakeBuf(__lxUtf8Enc(data));
  }
  if (typeof data === 'number') return __lxMakeBuf(new Uint8Array(data));
  return __lxMakeBuf(__lxBytes(data));
}
function __lxParseBody(text, headers) {
  if (typeof text !== 'string') return text;
  var ct = '';
  if (headers) {
    for (var k in headers) {
      if (k.toLowerCase() === 'content-type') ct = String(headers[k]);
    }
  }
  var t = text.trim();
  if (ct.indexOf('json') >= 0 || (t && (t[0] === '{' || t[0] === '['))) {
    try { return JSON.parse(t); } catch (e) {}
  }
  return text;
}
function __lxStatusText(code) {
  var map = { 200: 'OK', 201: 'Created', 204: 'No Content',
    301: 'Moved Permanently', 302: 'Found', 304: 'Not Modified',
    400: 'Bad Request', 401: 'Unauthorized', 403: 'Forbidden',
    404: 'Not Found', 500: 'Internal Server Error' };
  return map[code] || '';
}
function __lxQueryEncode(obj) {
  var parts = [];
  for (var k in obj) {
    var v = obj[k];
    if (v === undefined || v === null) continue;
    if (Array.isArray(v)) {
      for (var i = 0; i < v.length; i++) {
        parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v[i])));
      }
    } else {
      parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
    }
  }
  return parts.join('&');
}
function __lxRequest(url, options, callback) {
  if (typeof options === 'function') { callback = options; options = {}; }
  options = options || {};
  var method = String(options.method || 'GET').toUpperCase();
  var headers = {};
  var oh = options.headers || {};
  for (var k in oh) headers[k] = String(oh[k]);
  function hasHeader(name) {
    for (var h in headers) if (h.toLowerCase() === name) return true;
    return false;
  }
  var body = '';
  var bodyType = null;
  if (options.form != null) {
    body = typeof options.form === 'string'
        ? options.form : __lxQueryEncode(options.form);
    if (!hasHeader('content-type')) {
      headers['Content-Type'] = 'application/x-www-form-urlencoded';
    }
  } else if (options.formData != null) {
    var boundary = '----SorceLxFormBoundary7MA4YWxkTrZu0gW';
    var chunks = [];
    function pushBytes(b) { for (var i = 0; i < b.length; i++) chunks.push(b[i]); }
    function pushText(s) { pushBytes(__lxUtf8Enc(s)); }
    var fd = options.formData;
    for (var fk in fd) {
      var fv = fd[fk];
      pushText('--' + boundary + '\r\n');
      if (fv instanceof Uint8Array || ArrayBuffer.isView(fv) ||
          fv instanceof ArrayBuffer) {
        pushText('Content-Disposition: form-data; name="' + fk +
            '"; filename="file"\r\nContent-Type: application/octet-stream\r\n\r\n');
        pushBytes(__lxBytes(fv));
      } else {
        pushText('Content-Disposition: form-data; name="' + fk + '"\r\n\r\n');
        pushText(String(fv == null ? '' : fv));
      }
      pushText('\r\n');
    }
    pushText('--' + boundary + '--\r\n');
    body = __lxB64Enc(new Uint8Array(chunks));
    bodyType = 'base64';
    if (!hasHeader('content-type')) {
      headers['Content-Type'] = 'multipart/form-data; boundary=' + boundary;
    }
  } else if (options.body != null) {
    if (typeof options.body === 'string') {
      body = options.body;
    } else if (options.body instanceof Uint8Array ||
        ArrayBuffer.isView(options.body) || options.body instanceof ArrayBuffer) {
      body = __lxB64Enc(__lxBytes(options.body));
      bodyType = 'base64';
    } else {
      body = JSON.stringify(options.body);
      if (!hasHeader('content-type')) headers['Content-Type'] = 'application/json';
    }
  }
  var hostArgs = {
    method: method, url: String(url), headers: headers, body: body,
    timeoutMs: options.timeout || 20000
  };
  if (bodyType) hostArgs.bodyType = bodyType;
  // 未缓存时 __hostCall 抛 __need，照抛给调用方（顶层被 pluginCode
  // 包裹吞掉、handler 内成为 rejected promise），__pendingNeed 已记录。
  var r;
  try {
    r = __hostCall('idjHttp', hostArgs);
  } catch (__lxReqErr) {
    // __need 是重放信号，照抛；真实网络错误按 LX 规范走
    // callback(err)，源的 reject/降级逻辑才能生效。
    if (__lxReqErr && __lxReqErr.__need) throw __lxReqErr;
    if (typeof callback === 'function') {
      Promise.resolve().then(function () {
        try { callback(__lxReqErr); } catch (e) {
          if (!(e && e.__need) && !__lxInitError) __lxInitError = e;
        }
      });
      return function () {};
    }
    throw __lxReqErr;
  }
  var resp = {
    statusCode: r.status,
    statusMessage: __lxStatusText(r.status),
    headers: r.headers || {},
    body: __lxParseBody(r.body, r.headers),
    raw: r.body
  };
  if (typeof callback === 'function') {
    // 回调走微任务保持 LX 异步语义；回调里再 request 未缓存抛的
    // __need 靠 __pendingNeed 传给桥层，普通错误记 __lxInitError。
    Promise.resolve().then(function () {
      try { callback(null, resp); } catch (e) {
        if (!(e && e.__need) && !__lxInitError) __lxInitError = e;
      }
    });
  }
  return function () {};
}
function __lxPkcs7Pad(bytes) {
  var pad = 16 - (bytes.length % 16);
  var out = new Uint8Array(bytes.length + pad);
  out.set(bytes);
  for (var i = bytes.length; i < out.length; i++) out[i] = pad;
  return out;
}
function __lxPkcs7Unpad(bytes) {
  if (!bytes.length) return bytes;
  var pad = bytes[bytes.length - 1];
  if (pad < 1 || pad > 16 || pad > bytes.length) return bytes;
  for (var i = bytes.length - pad; i < bytes.length; i++) {
    if (bytes[i] !== pad) return bytes;
  }
  return bytes.subarray(0, bytes.length - pad);
}
function __lxAes(data, mode, key, iv, encrypt) {
  var m = String(mode || '').toLowerCase();
  var hostMode = m.indexOf('ecb') >= 0 ? 'ecb'
      : m.indexOf('gcm') >= 0 ? 'gcm' : 'cbc';
  var bytes = __lxBytes(data);
  // LX aesEncrypt 是 Node 默认 PKCS7 填充；宿主 idjAes 无填充，
  // 加密前 JS 侧补齐、解密后 JS 侧剥掉。
  if (encrypt && hostMode !== 'gcm') bytes = __lxPkcs7Pad(bytes);
  var ivBytes = iv == null ? null : __lxBytes(iv);
  var out = __hostCall('idjAes', {
    op: encrypt ? 'encrypt' : 'decrypt',
    mode: hostMode,
    key: __lxB64Enc(__lxBytes(key)),
    iv: ivBytes && ivBytes.length ? __lxB64Enc(ivBytes) : null,
    data: __lxB64Enc(bytes)
  });
  var result = __lxB64Dec(out);
  if (!encrypt && hostMode !== 'gcm') result = __lxPkcs7Unpad(result);
  return __lxMakeBuf(result);
}
globalThis.lx = {
  EVENT_NAMES: { inited: 'inited', request: 'request',
    updateAlert: 'updateAlert' },
  on: function (name, handler) {
    if (name === 'request') __lxHandler = handler;
  },
  send: function (name, data) {
    if (name === 'inited') __lxInited = data || {};
    else if (name === 'updateAlert') __lxUpdateAlert = data;
  },
  request: __lxRequest,
  utils: {
    buffer: {
      from: __lxBufFrom,
      bufToString: __lxBufToString,
      concat: function (list) {
        var total = 0, parts = [];
        for (var i = 0; i < list.length; i++) {
          var b = __lxBytes(list[i]);
          parts.push(b);
          total += b.length;
        }
        var out = new Uint8Array(total), off = 0;
        for (var j = 0; j < parts.length; j++) {
          out.set(parts[j], off);
          off += parts[j].length;
        }
        return __lxMakeBuf(out);
      },
      isBuffer: function (v) { return v instanceof Uint8Array; },
      alloc: function (size) { return __lxMakeBuf(new Uint8Array(size)); }
    },
    crypto: {
      md5: function (str) {
        var s = typeof str === 'string' ? str : __lxBufToString(str, 'utf8');
        return __hostCall('md5', s);
      },
      aesEncrypt: function (buffer, mode, key, iv) {
        return __lxAes(buffer, mode, key, iv, true);
      },
      aesDecrypt: function (buffer, mode, key, iv) {
        return __lxAes(buffer, mode, key, iv, false);
      },
      rsaEncrypt: function (buffer, key) {
        var pem = String(key || '');
        if (pem.indexOf('-----BEGIN') < 0) {
          pem = '-----BEGIN PUBLIC KEY-----\n' + pem +
              '\n-----END PUBLIC KEY-----';
        }
        var out = __hostCall('idjRsa', {
          op: 'encrypt', publicKeyPem: pem,
          data: __lxB64Enc(__lxBytes(buffer))
        });
        return __lxMakeBuf(__lxB64Dec(out));
      }
    },
    zlib: {
      inflate: function (buffer) {
        var out = __hostCall('lxZlib',
            { op: 'inflate', data: __lxB64Enc(__lxBytes(buffer)) });
        return Promise.resolve(__lxMakeBuf(__lxB64Dec(out)));
      },
      deflate: function (buffer) {
        var out = __hostCall('lxZlib',
            { op: 'deflate', data: __lxB64Enc(__lxBytes(buffer)) });
        return Promise.resolve(__lxMakeBuf(__lxB64Dec(out)));
      }
    }
  },
  version: '2.0.0',
  env: 'desktop',
  currentScriptInfo: __lxScriptInfo
};
async function __lxWaitReady(needHandler) {
  // 插件顶层异步初始化（request 回调/async IIFE）靠微任务推进，
  // 等它 send inited / 注册 handler；期间出现未兑现宿主调用就
  // 立刻抛 __need 让桥层履行后重放，不空等。
  for (var i = 0; i < 1000; i++) {
    if (__lxInited && (!needHandler || __lxHandler)) return;
    if (__pendingNeed) throw __lxNeedError();
    if (__lxInitError) throw __lxInitError;
    await Promise.resolve();
  }
  if (__pendingNeed) throw __lxNeedError();
  if (__lxInitError) throw __lxInitError;
}
async function __call(method, args) {
  args = args || {};
  if (method === 'meta') {
    await __lxWaitReady(false);
    var sources = (__lxInited && __lxInited.sources) || {};
    return {
      name: String(__lxScriptInfo.name || ''),
      version: String(__lxScriptInfo.version || ''),
      sources: sources
    };
  }
  if (method === 'play' || method === 'lyrics' || method === 'pic') {
    await __lxWaitReady(true);
    if (!__lxHandler) {
      throw new Error('LX 源未注册 request 处理器（可能初始化失败或脚本不兼容）');
    }
    var musicInfo = args.lxRaw || args.musicInfo || args;
    var source = args.lxSource || musicInfo.source || args.source || '';
    if (method === 'play') {
      var quality = String(args.quality || '320k');
      var qmap = { low: '128k', standard: '320k', high: 'flac',
        lossless: 'flac' };
      var type = qmap[quality] || quality;
      var r = await __lxHandler({
        action: 'musicUrl', source: source,
        info: { type: type, musicInfo: musicInfo }
      });
      var url = typeof r === 'string' ? r : (r && r.url) || '';
      if (!url) throw new Error('未获取到播放地址，换个源或音质试试');
      return {
        url: String(url),
        headers: (r && typeof r === 'object' && r.headers) || {},
        quality: quality
      };
    }
    if (method === 'lyrics') {
      try {
        var ly = await __lxHandler({
          action: 'lyric', source: source, info: { musicInfo: musicInfo }
        });
        if (typeof ly === 'string') return { lrc: ly, tlyric: '' };
        ly = ly || {};
        return {
          lrc: String(ly.lyric || ly.lxlyric || ly.lrc || ''),
          tlyric: String(ly.tlyric || '')
        };
      } catch (e) {
        if (e && e.__need) throw e;
        return { lrc: '', tlyric: '' };
      }
    }
    try {
      var pic = await __lxHandler({
        action: 'pic', source: source, info: { musicInfo: musicInfo }
      });
      return { url: typeof pic === 'string' ? pic : String((pic && pic.url) || '') };
    } catch (e) {
      if (e && e.__need) throw e;
      return { url: '' };
    }
  }
  throw new Error('未知方法 ' + method);
}
''';
}
