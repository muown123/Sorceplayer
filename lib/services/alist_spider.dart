import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'source_config.dart';
import 'spider.dart';

/// AList v3 网盘源（alistgo/alist 的公开 API）。
///
/// 协议要点：
/// - 登录：POST /api/auth/login {username,password} -> data.token；
///   后续请求头 Authorization: <token>（无 Bearer 前缀）。
/// - 列表：POST /api/fs/list {path,password,page,per_page,refresh}
///   -> data.content[{name,size,is_dir,thumb,sign,type}]，data.total。
/// - 取链：POST /api/fs/get {path,password}
///   -> data{raw_url,sign,...}；raw_url 为空时拼
///   $server/d<path>?sign=<sign> 走 AList 自己的下载代理。
/// - 搜索：POST /api/fs/search {parent,keywords,scope,page,per_page}
///   （scope 0=全部）；站点关了搜索时回退有限深度目录扫描。
/// - 响应信封 {code,message,data}，code!=200 即失败（HTTP 多为 200）。
///
/// 构造 server 为站点根地址；configJson（JSON 字符串或 Map）可带
/// {server/address/url, username, password, token, path/root,
/// dirPassword}，解析出的初始账号存源配置（键=服务器地址，
/// 见 SourceConfigs），源配置里已有账号时以源配置为准（用户改过的）。
/// 无账号时匿名访问（公开站）；token 过期（401）自动用保存的
/// 账号密码重登一次。目录密码（fs/list 的 password 字段）与账号
/// 密码是两回事，只认 configJson 的 dirPassword/pathPassword。
///
/// 首页：根目录子目录作分类 + 根目录视频文件作列表；
/// 分类页：子目录作 Vod（remarks=文件夹，id=dir:<path>，
/// 详情展开为选集）+ 视频文件 Vod（id=file:<path>）；
/// 详情：文件单集（集 id=路径），目录列其视频文件为集；
/// 播放：fs/get 取 raw_url。
/// 未真机验证（无 AList 站点样本），按 AList v3 官方 API 写。
class AListSpider implements Spider {
  @override
  final String name;

  /// 服务器根地址（无尾斜杠）。构造没给时从 configJson 解析，
  /// init(ext) 里的配置也能补，故非 final。
  String server;

  /// 根目录路径（configJson 的 path/root，默认 '/'）。
  String rootPath;

  String _initUsername;
  String _initPassword;
  String _initToken;
  String _dirPassword;

  AListSpider({
    required this.name,
    String server = '',
    dynamic configJson,
  })  : server = _resolveServer(server, configJson),
        rootPath = _normPath('${_cfgMap(configJson)['path'] ?? _cfgMap(configJson)['root'] ?? '/'}'),
        _initUsername = '${_cfgMap(configJson)['username'] ?? _cfgMap(configJson)['user'] ?? ''}',
        _initPassword = '${_cfgMap(configJson)['password'] ?? ''}',
        _initToken = '${_cfgMap(configJson)['token'] ?? ''}',
        _dirPassword =
            '${_cfgMap(configJson)['dirPassword'] ?? _cfgMap(configJson)['pathPassword'] ?? ''}';

  static Map<String, dynamic> _cfgMap(dynamic configJson) {
    if (configJson is Map) return configJson.cast<String, dynamic>();
    if (configJson is String && configJson.trim().isNotEmpty) {
      try {
        final j = jsonDecode(configJson);
        if (j is Map) return j.cast<String, dynamic>();
        // ext 也可能直接是一串服务器地址
        if (j is String) return {'server': j};
      } catch (_) {
        final t = configJson.trim();
        if (t.startsWith('http')) return {'server': t};
      }
    }
    return const {};
  }

  static String _resolveServer(String server, dynamic configJson) {
    var s = server.trim();
    if (s.isEmpty) {
      final m = _cfgMap(configJson);
      s = '${m['server'] ?? m['address'] ?? m['url'] ?? m['host'] ?? ''}'
          .trim();
    }
    if (s.isNotEmpty && !s.startsWith('http')) s = 'https://$s';
    return s.replaceAll(RegExp(r'/+$'), '');
  }

  static String _normPath(String p) {
    var s = p.trim();
    if (s.isEmpty) return '/';
    if (!s.startsWith('/')) s = '/$s';
    s = s.replaceAll(RegExp(r'/+$'), '');
    return s.isEmpty ? '/' : s;
  }

  static String _join(String parent, String child) =>
      parent == '/' ? '/$child' : '$parent/$child';

  static const _videoExts = {
    'mp4', 'mkv', 'mov', 'avi', 'flv', 'ts', 'm3u8', 'webm', 'rmvb',
    'rm', 'wmv', 'm4v', 'mpg', 'mpeg', '3gp', 'f4v', 'vob', 'asf',
    'divx', 'ogv', 'm2ts', 'mts',
  };

  static String _ext(String name) {
    final i = name.lastIndexOf('.');
    return i < 0 ? '' : name.substring(i + 1).toLowerCase();
  }

  static bool _isVideo(String name) => _videoExts.contains(_ext(name));

  static String _baseName(String path) =>
      path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? path;

  static String _stripExt(String name) {
    final i = name.lastIndexOf('.');
    return i > 0 ? name.substring(0, i) : name;
  }

  static String _fmtSize(dynamic size) {
    final n = size is num ? size.toDouble() : double.tryParse('$size') ?? 0;
    if (n <= 0) return '';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = n;
    var u = 0;
    while (v >= 1024 && u < units.length - 1) {
      v /= 1024;
      u++;
    }
    return '${v.toStringAsFixed(v >= 100 || u == 0 ? 0 : 1)} ${units[u]}';
  }

  SourceConfig? _cfg;

  /// 读源配置；configJson 带的初始账号在源配置为空时写入，
  /// 之后以源配置为准（用户在源配置页改过的账号不被覆盖）。
  Future<SourceConfig> _config() async {
    if (_cfg != null) return _cfg!;
    if (server.isEmpty) {
      throw Exception('AList 未配置服务器地址：长按该源进「源配置」检查');
    }
    var cfg = await SourceConfigs.load(server);
    if (cfg.username.isEmpty &&
        (_initUsername.isNotEmpty || _initToken.isNotEmpty)) {
      cfg = cfg.copyWith(
        username: _initUsername,
        password: _initPassword,
        token: cfg.token.isEmpty ? _initToken : cfg.token,
      );
      await SourceConfigs.save(server, cfg);
    }
    return _cfg = cfg;
  }

  void _log(SourceConfig cfg, String line) {
    if (cfg.debug) SourceDebugLog.add(server, line);
  }

  /// 登录并保存 token 到源配置。静态方法供添加服务器对话框调用，
  /// 与 EmbySpider.login 同形状。
  static Future<void> login({
    required String server,
    required String username,
    required String password,
  }) async {
    final base = _resolveServer(server, null);
    final resp = await http
        .post(
          Uri.parse('$base/api/auth/login'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({'username': username, 'password': password}),
        )
        .timeout(const Duration(seconds: 20));
    Map<String, dynamic> j;
    try {
      j = _envelope(resp, '登录');
    } on _AListException catch (e) {
      if (e.code == 401 || e.code == 403) {
        throw Exception('账号或密码不正确（${e.message}）');
      }
      throw Exception('AList 登录失败 ${e.code}：${e.message}');
    }
    final token = '${(j['data'] as Map?)?['token'] ?? ''}';
    if (token.isEmpty) throw Exception('AList 登录没有返回 token');
    final old = await SourceConfigs.load(base);
    await SourceConfigs.save(
        base,
        old.copyWith(
            username: username, password: password, token: token));
  }

  /// 解析信封；code!=200 抛带 message 的异常（401 交调用方处理时
  /// 先看 [_isAuthError]，这里统一抛，_post 捕获后重登重试）。
  static Map<String, dynamic> _envelope(http.Response resp, String what) {
    Map<String, dynamic> j;
    try {
      j = (jsonDecode(utf8.decode(resp.bodyBytes)) as Map)
          .cast<String, dynamic>();
    } catch (_) {
      throw Exception(
          'AList $what失败：HTTP ${resp.statusCode}，响应不是 JSON（检查服务器地址）');
    }
    final code = (j['code'] as num?)?.toInt() ?? resp.statusCode;
    if (code != 200) {
      final msg = '${j['message'] ?? ''}'.trim();
      throw _AListException(code, msg.isEmpty ? 'HTTP ${resp.statusCode}' : msg);
    }
    return j;
  }

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body,
      {bool retryLogin = true}) async {
    final cfg = await _config();
    // Worker 中转只套 API 请求；播放直链不套（流量大、要 Range）。
    final url = cfg.relay('$server$path');
    final resp = await http
        .post(
          Uri.parse(url),
          headers: {
            'Content-Type': 'application/json',
            if (cfg.token.isNotEmpty) 'Authorization': cfg.token,
            if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 15));
    _log(cfg, 'POST $path -> HTTP ${resp.statusCode}');
    try {
      return _envelope(resp, path);
    } on _AListException catch (e) {
      if (e.code == 401 && retryLogin && cfg.username.isNotEmpty) {
        // token 过期：用保存的账号密码重登一次
        _log(cfg, 'token 过期，重登');
        await login(
            server: server, username: cfg.username, password: cfg.password);
        _cfg = null;
        return _post(path, body, retryLogin: false);
      }
      if (e.code == 401) {
        throw Exception('AList 需要登录：长按该源进「源配置」填账号密码');
      }
      if (e.code == 403) {
        throw Exception('AList 无权限或目录有密码（${e.message}）');
      }
      throw Exception('AList 返回 ${e.code}：${e.message}');
    }
  }

  /// 列目录一页，返回 (条目, 总数)。
  Future<(List<Map<String, dynamic>>, int)> _list(String path, int page,
      {int perPage = 200}) async {
    final j = await _post('/api/fs/list', {
      'path': _normPath(path),
      'password': _dirPassword,
      'page': page,
      'per_page': perPage,
      'refresh': false,
    });
    final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
    final content = [
      for (final e in (data['content'] as List?) ?? [])
        if (e is Map) e.cast<String, dynamic>(),
    ];
    final total = (data['total'] as num?)?.toInt() ?? content.length;
    return (content, total);
  }

  /// 列目录全部条目（翻页到 total，上限防失控）。
  Future<List<Map<String, dynamic>>> _listAll(String path) async {
    final out = <Map<String, dynamic>>[];
    for (var page = 1; page <= 20; page++) {
      final (items, total) = await _list(path, page, perPage: 500);
      out.addAll(items);
      if (items.isEmpty || out.length >= total) break;
    }
    return out;
  }

  String _thumb(Map<String, dynamic> e) {
    var t = '${e['thumb'] ?? ''}'.trim();
    if (t.isEmpty) return '';
    if (t.startsWith('//')) t = 'https:$t';
    if (t.startsWith('/')) t = '$server$t';
    return t;
  }

  Vod _toVod(Map<String, dynamic> e, String parentPath, SourceConfig cfg) {
    final entryName = '${e['name'] ?? ''}';
    // 搜索结果自带 parent，列表结果用传入的目录
    final parent = '${e['parent'] ?? ''}'.isNotEmpty
        ? _normPath('${e['parent']}')
        : parentPath;
    final path = _join(parent, entryName);
    final isDir = e['is_dir'] == true;
    final size = _fmtSize(e['size']);
    return Vod(
      id: isDir ? 'dir:$path' : 'file:$path',
      name: isDir ? entryName : _stripExt(entryName),
      pic: _thumb(e),
      picHeaders: cfg.cookie.isEmpty ? const {} : {'Cookie': cfg.cookie},
      remarks: isDir
          ? '文件夹'
          : [size, _ext(entryName).toUpperCase()]
              .where((s) => s.isNotEmpty)
              .join(' · '),
    );
  }

  /// 目录条目 -> Vod 列表：文件夹在前，视频文件在后，各按名称
  /// 自然序（数字段按数值比，EP2 在 EP10 前）；非视频文件不展示。
  List<Vod> _entriesToVods(
      List<Map<String, dynamic>> entries, String parentPath, SourceConfig cfg) {
    final dirs = <Map<String, dynamic>>[];
    final files = <Map<String, dynamic>>[];
    for (final e in entries) {
      final n = '${e['name'] ?? ''}';
      if (n.isEmpty || n.startsWith('.')) continue;
      if (e['is_dir'] == true) {
        dirs.add(e);
      } else if (_isVideo(n)) {
        files.add(e);
      }
    }
    int byName(Map a, Map b) =>
        _naturalCompare('${a['name']}', '${b['name']}');
    dirs.sort(byName);
    files.sort(byName);
    return [
      for (final e in dirs) _toVod(e, parentPath, cfg),
      for (final e in files) _toVod(e, parentPath, cfg),
    ];
  }

  static int _naturalCompare(String a, String b) {
    final ra = RegExp(r'\d+|\D+').allMatches(a).map((m) => m[0]!).toList();
    final rb = RegExp(r'\d+|\D+').allMatches(b).map((m) => m[0]!).toList();
    for (var i = 0; i < ra.length && i < rb.length; i++) {
      final na = int.tryParse(ra[i]);
      final nb = int.tryParse(rb[i]);
      final c = (na != null && nb != null)
          ? na.compareTo(nb)
          : ra[i].toLowerCase().compareTo(rb[i].toLowerCase());
      if (c != 0) return c;
    }
    return ra.length.compareTo(rb.length);
  }

  @override
  Future<void> init(String? ext) async {
    // ext 可能是 configJson 文本：补齐构造时没给的字段
    if (ext == null || ext.trim().isEmpty) return;
    final m = _cfgMap(ext);
    if (m.isEmpty) return;
    if (server.isEmpty) server = _resolveServer('', m);
    final p = m['path'] ?? m['root'];
    if (p != null && rootPath == '/') rootPath = _normPath('$p');
    if (_initUsername.isEmpty) {
      _initUsername = '${m['username'] ?? m['user'] ?? ''}';
      _initPassword = '${m['password'] ?? ''}';
    }
    if (_initToken.isEmpty) _initToken = '${m['token'] ?? ''}';
    if (_dirPassword.isEmpty) {
      _dirPassword = '${m['dirPassword'] ?? m['pathPassword'] ?? ''}';
    }
    _cfg = null;
  }

  /// 首页：根目录子目录作分类 + 根目录视频文件作列表。
  /// 根目录没有视频时拿第一个子目录的视频垫首页，不留空页。
  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final cfg = await _config();
    // 首页只取第一页 500 条（根目录再大也不全量拉）
    final (entries, _) = await _list(rootPath, 1, perPage: 500);
    final cats = <Category>[
      for (final e in entries)
        if (e['is_dir'] == true && '${e['name'] ?? ''}'.isNotEmpty)
          Category(
            id: _join(rootPath, '${e['name']}'),
            name: '${e['name']}',
          ),
    ];
    if (cats.isEmpty) cats.add(Category(id: rootPath, name: '全部'));
    var list = _entriesToVods(entries, rootPath, cfg)
        .where((v) => v.id.startsWith('file:'))
        .toList();
    if (list.isEmpty && cats.first.id != rootPath) {
      try {
        list = await category(cats.first.id, 1);
      } catch (_) {}
    }
    return (cats, list);
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final cfg = await _config();
    final dir = _normPath(typeId.isEmpty ? rootPath : typeId);
    // 一页 200 条过滤后可能不足一屏；条目全是视频/目录的常见
    // 网盘目录一页够用，翻页由界面按 page 继续要。
    final (entries, _) = await _list(dir, page, perPage: 200);
    return _entriesToVods(entries, dir, cfg);
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final cfg = await _config();
    try {
      final j = await _post('/api/fs/search', {
        'parent': rootPath,
        'keywords': keyword,
        'scope': 0,
        'page': 1,
        'per_page': 100,
        'password': _dirPassword,
      });
      final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
      final content = [
        for (final e in (data['content'] as List?) ?? [])
          if (e is Map) e.cast<String, dynamic>(),
      ];
      return _entriesToVods(content, rootPath, cfg);
    } catch (e) {
      // 站点关了搜索（部分 AList 需先建索引）：有限深度扫描回退，
      // 深度 3、最多看 30 个目录，找不到就把原错误抛回去。
      _log(cfg, 'fs/search 失败，回退目录扫描：$e');
      final found = await _scanSearch(keyword, cfg);
      if (found.isEmpty) rethrow;
      return found;
    }
  }

  Future<List<Vod>> _scanSearch(String keyword, SourceConfig cfg) async {
    final kw = keyword.toLowerCase();
    final out = <Vod>[];
    var queue = <(String, int)>[(rootPath, 0)];
    var visited = 0;
    while (queue.isNotEmpty && visited < 30 && out.length < 100) {
      final next = <(String, int)>[];
      for (final (dir, depth) in queue) {
        if (visited >= 30) break;
        visited++;
        List<Map<String, dynamic>> entries;
        try {
          entries = await _listAll(dir);
        } catch (_) {
          continue;
        }
        for (final e in entries) {
          final n = '${e['name'] ?? ''}';
          if (n.isEmpty) continue;
          final hit = n.toLowerCase().contains(kw);
          if (e['is_dir'] == true) {
            if (hit) out.add(_toVod(e, dir, cfg));
            if (depth < 3) next.add((_join(dir, n), depth + 1));
          } else if (hit && _isVideo(n)) {
            out.add(_toVod(e, dir, cfg));
          }
        }
      }
      queue = next;
    }
    return out;
  }

  /// 集 id 编码：路径含 $/# 会被 playUrl 分隔符切碎时整串编码，
  /// play() 见 %2F 开头再解码；普通路径原样（集 id=路径）。
  static String _epId(String path) =>
      (path.contains(r'$') || path.contains('#'))
          ? Uri.encodeComponent(path)
          : path;

  static String _epName(String fileName) =>
      _stripExt(fileName).replaceAll(RegExp(r'[$#]'), ' ').trim();

  @override
  Future<Vod?> detail(String id) async {
    final cfg = await _config();
    var path = id;
    var isDir = false;
    if (id.startsWith('dir:')) {
      isDir = true;
      path = id.substring(4);
    } else if (id.startsWith('file:')) {
      path = id.substring(5);
    } else {
      // 裸路径：有视频后缀当文件，否则当目录
      isDir = !_isVideo(_baseName(id));
    }
    path = _normPath(path);

    if (!isDir) {
      var pic = '';
      var remarks = '';
      try {
        final j = await _post('/api/fs/get',
            {'path': path, 'password': _dirPassword});
        final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
        pic = _thumb(data);
        remarks = _fmtSize(data['size']);
      } catch (_) {
        // 取不到元信息不挡详情，播放时再取链
      }
      return Vod(
        id: id,
        name: _stripExt(_baseName(path)),
        pic: pic,
        picHeaders: cfg.cookie.isEmpty ? const {} : {'Cookie': cfg.cookie},
        remarks: remarks,
        playFrom: '播放',
        playUrl: '播放\$${_epId(path)}',
      );
    }

    final entries = await _listAll(path);
    final files = entries
        .where((e) =>
            e['is_dir'] != true && _isVideo('${e['name'] ?? ''}'))
        .toList()
      ..sort((a, b) => _naturalCompare('${a['name']}', '${b['name']}'));
    final eps = <String>[
      for (final e in files)
        '${_epName('${e['name']}')}\$${_epId(_join(path, '${e['name']}'))}',
    ];
    final pic = files.isEmpty ? '' : _thumb(files.first);
    return Vod(
      id: id,
      name: path == rootPath ? name : _baseName(path),
      pic: pic,
      picHeaders: cfg.cookie.isEmpty ? const {} : {'Cookie': cfg.cookie},
      remarks: eps.isEmpty ? '文件夹（无视频文件）' : '共 ${eps.length} 个视频',
      content: eps.isEmpty
          ? '该目录下没有可播放的视频文件（子目录请回列表页逐层打开）。'
          : null,
      playFrom: eps.isEmpty ? null : '播放',
      playUrl: eps.isEmpty ? null : eps.join('#'),
    );
  }

  /// 播放：fs/get 取 raw_url；为空拼 $server/d<path>?sign=。
  /// headers 只带 Cookie（raw_url 常是外部 CDN，不外泄 token）。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final cfg = await _config();
    var path = id;
    if (path.startsWith('file:')) path = path.substring(5);
    if (path.startsWith('%2F')) {
      try {
        path = Uri.decodeComponent(path);
      } catch (_) {}
    }
    path = _normPath(path);
    final j = await _post('/api/fs/get',
        {'path': path, 'password': _dirPassword});
    final data = (j['data'] as Map?)?.cast<String, dynamic>() ?? {};
    var url = '${data['raw_url'] ?? ''}'.trim();
    if (url.isEmpty) {
      final encoded =
          path.split('/').map(Uri.encodeComponent).join('/');
      final sign = '${data['sign'] ?? ''}';
      url = '$server/d$encoded${sign.isEmpty ? '' : '?sign=${Uri.encodeComponent(sign)}'}';
    }
    _log(cfg, 'play $path -> ${url.split('?').first}');
    return (
      url: url,
      parse: false,
      headers: {
        if (cfg.cookie.isNotEmpty) 'Cookie': cfg.cookie,
      },
    );
  }
}

class _AListException implements Exception {
  final int code;
  final String message;
  const _AListException(this.code, this.message);
  @override
  String toString() => 'AList $code: $message';
}
