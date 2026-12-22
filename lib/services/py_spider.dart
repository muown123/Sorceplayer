import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, Platform, Socket, SocketException;

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:serious_python/serious_python.dart';

import '../models/models.dart';
import 'spider.dart';
import 'local_files.dart';
import 'cover_proxy.dart';

/// py 源执行失败（源加载失败、宿主报错、运行时起不来等）。
/// [message] 为可直接展示给用户的中文说明。
class PySpiderException implements Exception {
  final String message;
  const PySpiderException(this.message);
  @override
  String toString() => message;
}

/// TVBox type=3 py 源（api 以 .py 结尾）的 Dart 侧接入。
///
/// 架构：serious_python 内嵌 CPython 在后台线程跑随包的 app/src/main.py，
/// 它监听 127.0.0.1:18765 提供 JSON 接口；本类负责懒启动运行时、拉取
/// .py 源码并 POST /load，再把 home/category/detail/search/play 转发过去。
///
/// 宿主是单 spider 全局状态：多个 PySpider 实例共享同一个 Python 进程，
/// 因此所有调用都经静态队列串行化，且每次调用前核对当前加载的源标识，
/// 不是本源就重新 /load（源码有静态缓存，切换回来不重新下载）。
class PySpider implements Spider {
  @override
  final String name;

  /// .py 源的绝对 URL（相对路径已由 tvbox 层解析）。
  final String apiUrl;
  String? _ext;

  PySpider({required this.name, required this.apiUrl, String? ext})
      : _ext = ext {
    _ensureLifecycleObserver();
  }

  /// 检测模式：单站全程 15 秒封顶，内层按 probeDeadline
  /// 剩余预算封顶；日常打开列表/详情/搜索 15 秒封顶。
  bool freshProbe = false;
  /// 检测单站总截止（source_check 注入，开始+14 秒）：
  /// 内层每步超时按剩余预算封顶，串行叠加也不破 15 秒。
  DateTime? probeDeadline;
  Duration _probeCap(Duration d) {
    if (!freshProbe || probeDeadline == null) return d;
    final r = probeDeadline!.difference(DateTime.now());
    if (r <= Duration.zero) return const Duration(milliseconds: 1);
    return r < d ? r : d;
  }


  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  /// 本源在宿主里的标识：同 api 不同 ext 视为不同源，需要重新 load。
  String get _key => '$apiUrl\n${_ext ?? ''}';

  // ---------- 静态串行队列（宿主单 spider 状态，必须串行） ----------

  static Future<void> _tail = Future<void>.value();

  /// 在途宿主调用数（排队+执行中）：后台释放内存前先看它，
  /// 有调用在跑绝不卸载源，免得把正在解析/播放代理的源抽掉。
  static int _activeCalls = 0;

  static Future<T> _serialized<T>(Future<T> Function() task,
      {bool countActive = true}) {
    if (countActive) _activeCalls++;
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await task());
      } catch (e, s) {
        completer.completeError(e, s);
      } finally {
        if (countActive) _activeCalls--;
      }
    });
    return completer.future;
  }

  // ---------- 后台闲置释放（离开 App 约 10 秒且未播放） ----------

  /// 播放页维护：正在播放（含 PiP 小窗）时为 true。
  /// py 源可能正给播放器供 localProxy 解密流，播放中绝不释放。
  static bool playbackActive = false;

  static bool _appInBackground = false;
  static Timer? _releaseTimer;
  static _PyLifecycleObserver? _lifecycleObserver;

  /// 生命周期监听自注册（首次建 PySpider 或 prewarm 时），
  /// 不依赖任何页面记得挂监听；全程只注册一次。
  static void _ensureLifecycleObserver() {
    if (_lifecycleObserver != null) return;
    final observer = _PyLifecycleObserver();
    _lifecycleObserver = observer;
    try {
      WidgetsBinding.instance.addObserver(observer);
    } catch (_) {
      // 绑定尚未初始化（极早期构造）：下次构造/prewarm 再注册
      _lifecycleObserver = null;
    }
  }

  static void _onAppBackground() {
    _appInBackground = true;
    _scheduleRelease();
  }

  static void _onAppForeground() {
    _appInBackground = false;
    _releaseTimer?.cancel();
    _releaseTimer = null;
  }

  static void _scheduleRelease() {
    _releaseTimer?.cancel();
    _releaseTimer = Timer(const Duration(seconds: 10), () {
      // 异步释放，不阻塞 UI；失败静默，下次进后台再试。
      releaseIdleMemory().then((_) {}, onError: (_) {});
    });
  }

  /// 卸载当前 py 源释放内存：清 Dart 侧源码缓存，并往宿主
  /// /load 一个空壳 Spider 顶掉当前源实例（宿主无 shutdown
  /// 接口、main.py 不在本组可改范围，换空壳后旧源对象及其
  /// 缓存失去引用可被 GC；Python 解释器与本地服务本身仍在，
  /// 下次用 py 源重新 /load 真源即可，不用重启运行时）。
  /// 正在播放或有调用在途时顺延 10 秒再看；已回前台直接放弃。
  static Future<void> releaseIdleMemory() async {
    if (!_appInBackground) return;
    if (playbackActive || _activeCalls > 0) {
      _scheduleRelease();
      return;
    }
    if (_loadedKey == null && _codeCache.isEmpty) return;
    await _serialized(() async {
      // 排队期间回了前台或开始播放：放弃释放，不抽正在用的源。
      if (!_appInBackground || playbackActive) return;
      _codeCache.clear();
      _loadedKey = null;
      if (!_runtimeReady) return;
      try {
        await _rawHttp(
          'POST',
          '/load',
          jsonEncode({'name': '', 'code': _stubCode, 'ext': '', 'key': ''}),
          timeout: const Duration(seconds: 3),
        );
      } catch (_) {
        // 宿主无响应（已被系统回收等）：Dart 侧已清缓存，
        // 下次调用走 _ensureRuntime 重新拉起/重新 load。
      }
    }, countActive: false);
  }

  /// 空壳源：只满足宿主 load 的 init/getName 约定。
  static const _stubCode = 'class Spider:\n'
      '    def init(self, ext=""):\n'
      '        pass\n'
      '    def getName(self):\n'
      '        return ""\n';

  // ---------- Python 运行时懒启动（单例） ----------

  static bool _runtimeReady = false;
  static Future<void>? _runtimeStarting;
  static Object? _runError;
  static bool _runExited = false;

  /// 可选预热：在 main 里首帧后调用可让首次打开 py 源少等几秒。
  /// 失败静默（真正使用 py 源时还会再试并给出明确报错）。
  static void prewarm() {
    _ensureLifecycleObserver();
    _ensureRuntime().then((_) {}, onError: (_) {});
  }

  static Future<void> _ensureRuntime() {
    if (_runtimeReady) return Future<void>.value();
    // 并发调用共用同一次启动；失败后清空，下次调用可重试。
    return _runtimeStarting ??=
        _startRuntime().whenComplete(() => _runtimeStarting = null);
  }

  static Future<void> _startRuntime() async {
    if (await _healthOk()) {
      _runtimeReady = true;
      return;
    }
    _runError = null;
    _runExited = false;
    try {
      // run() 在后台线程跑 app/src/main.py（阻塞的 HTTP 服务），
      // 返回的 Future 要等 Python 程序退出才完成，绝不能 await。
      // run() 返回 Future<String?>：null=正常，字符串="Python exited
      // with code N"。之前把返回值丢了，退出原因完全看不到。
      SeriousPython.run(
        environmentVariables: const {'SORCE_PY_PORT': '18765'},
      ).then((String? result) {
        if (result != null && result.isNotEmpty) _runError = result;
        _runExited = true;
      }, onError: (Object e) {
        _runError = e;
        _runExited = true;
      });
    } catch (e) {
      throw PySpiderException('Python 运行时启动失败：$e');
    }
    // 注意：serious_python 的 run() Future 在 iOS 上可能在
    // 服务刚监听（甚至刚启动）时就先返回，返回 != 程序退出
    // （现场：日志已 listening、Dart 却判「程序已退出」）。
    // 所以绝不能因 _runExited 提前放弃：以端口探活为准，
    // 轮询满时限，listening 即成功。
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline)) {
      if (await _healthOk()) {
        _runtimeReady = true;
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (await _healthOk()) {
      _runtimeReady = true;
      return;
    }
    final detail = _runError != null
        ? '（$_runError）'
        : (_runExited ? '（20 秒内端口无响应）' : '（20 秒内无响应）');
    throw PySpiderException(
        'Python 运行时启动失败$detail。可能是安装包里 Python 框架签名/完整性有问题，请重新安装最新版再试。${_bundleDiag()}${await _pyLog()}');
  }

  /// 读 main.py 写在数据目录的启动日志（阶段 + traceback）。
  /// run() 把 cwd 切到 <application-support>/data。
  static Future<String> _pyLog() async {
    try {
      final support = await getApplicationSupportDirectory();
      final f = File('${support.path}/data/py_error.log');
      if (!f.existsSync()) return '\n[py日志] 无（main.py 没跑起来）';
      var text = f.readAsStringSync();
      if (text.length > 1500) text = text.substring(text.length - 1500);
      return '\n[py日志]\n$text';
    } catch (e) {
      return '\n[py日志] 读取失败: $e';
    }
  }

  /// 启动失败诊断：递归列 bundle 里所有 .framework。
  /// serious_python iOS 每个 C 扩展（_socket/_ssl/...）是独立
  /// .framework，正常应有几十个；只有 Python/dart_bridge 几个 =
  /// 扩展没嵌进包；扩展在嵌套目录里 = 全能签大概率没深签到。
  static String _bundleDiag() {
    try {
      final exe = Platform.resolvedExecutable;
      final appDir = exe.substring(0, exe.lastIndexOf('/'));
      final all = <String>[];
      var fwork = 0;
      for (final e in Directory(appDir).listSync(recursive: true)) {
        final rel = e.path.substring(appDir.length + 1);
        if (rel.endsWith('.framework')) all.add(rel);
        if (rel.endsWith('.fwork')) fwork++;
      }
      all.sort();
      final ext = all.where((p) => p.split('/').last.startsWith('_')).length;
      final shown = all.length <= 12
          ? all.join(', ')
          : '${all.take(12).join(', ')} …共 ${all.length} 个';
      return '\n[诊断] frameworks 共 ${all.length} 个（扩展 $ext 个，'
          '.fwork 标记 $fwork 个）: $shown';
    } catch (e) {
      return '\n[诊断] 读取 bundle 失败: $e';
    }
  }

  /// 裸 socket HTTP（绕系统代理/ATS）：用户开着小火箭等代理时
  /// dart:io HttpClient 可能把 127.0.0.1 也送进代理，健康检查
  /// 永远失败、误判运行时没起来。宿主只回 Content-Length +
  /// Connection: close，读到关闭即可。
  static Future<({int status, String body})> _rawHttp(
      String method, String path, String? body,
      {required Duration timeout}) async {
    final socket =
        await Socket.connect('127.0.0.1', 18765, timeout: timeout);
    try {
      final payload = body == null ? <int>[] : utf8.encode(body);
      final head = '$method $path HTTP/1.1\r\n'
          'Host: 127.0.0.1:18765\r\n'
          'Content-Type: application/json; charset=utf-8\r\n'
          'Content-Length: ${payload.length}\r\n'
          'Connection: close\r\n\r\n';
      socket.add(utf8.encode(head));
      if (payload.isNotEmpty) socket.add(payload);
      await socket.flush();
      final chunks = <int>[];
      await for (final chunk in socket.timeout(timeout)) {
        chunks.addAll(chunk);
      }
      final text = utf8.decode(chunks, allowMalformed: true);
      final split = text.indexOf('\r\n\r\n');
      if (split < 0) throw const SocketException('宿主响应不完整');
      final statusLine = text.substring(0, text.indexOf('\r\n'));
      final parts = statusLine.split(' ');
      final status = parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0;
      return (status: status, body: text.substring(split + 4));
    } finally {
      socket.destroy();
    }
  }

  static Future<bool> _healthOk() async {
    try {
      final resp = await _rawHttp('GET', '/health', null,
          timeout: const Duration(milliseconds: 800));
      if (resp.status != 200) return false;
      final data = jsonDecode(resp.body);
      return data is Map && data['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  // ---------- 源加载（同源跳过，切换源重新 load） ----------

  static String? _loadedKey;
  static final Map<String, String> _codeCache = {};

  Future<void> _ensureLoaded() async {
    await _ensureRuntime();
    if (_loadedKey == _key) return;
    final code = _codeCache[apiUrl] ??= await _fetchCode();
    // py 请求经 Dart 转发端点（CoverProxy /pyfetch）：每次 load
    // 把当前随机端口告诉宿主，宿主写进 SORCE_PY_FETCH 环境变量，
    // 插件与 requests 顶替层优先走它，绕开 urllib TLS 被掐。
    try {
      await CoverProxy.ensureStarted();
    } catch (_) {}
    await _post(
      '/load',
      {
        'name': name,
        'code': code,
        'ext': _ext ?? '',
        'key': _key,
        'fetch_base': CoverProxy.baseUrl,
      },
      timeout: _probeCap(const Duration(seconds: 30)),
      what: '加载 py 源「$name」',
    );
    _loadedKey = _key;
  }

  Future<String> _fetchCode() async {
    final String code;
    final lower = apiUrl.trim().toLowerCase();
    if (LocalFiles.isLocalRef(apiUrl)) {
      // 本地导入的 py 源：api 是相对路径 imported_files/x.py
      // （旧版绝对 file:// 百分号编码在此迁移），直接读当前
      // Documents 里的文件；丢了给重新导入提示，不抛原文。
      try {
        code = await LocalFiles.readText(apiUrl.trim());
      } on LocalFileMissingException catch (e) {
        throw PySpiderException(e.message);
      }
    } else {
      http.Response resp;
      try {
        resp = await http
            .get(Uri.parse(apiUrl), headers: {'User-Agent': _ua})
            .timeout(_probeCap(const Duration(seconds: 15)));
      } on TimeoutException {
        throw PySpiderException('下载 py 源「$name」超时：脚本源响应太慢，请检查网络/代理后重试。');
      } catch (e) {
        throw PySpiderException('下载 py 源「$name」失败：$e');
      }
      if (resp.statusCode != 200) {
        throw PySpiderException(
            '下载 py 源「$name」失败：HTTP ${resp.statusCode}（$apiUrl）');
      }
      code = utf8.decode(resp.bodyBytes, allowMalformed: true);
    }
    if (!code.contains('class Spider')) {
      throw PySpiderException('py 源「$name」内容异常：文件里没有 Spider 类，可能链接已失效。');
    }
    return code;
  }


  // ---------- 宿主接口调用 ----------

  /// 串行执行一次宿主调用；若宿主报「尚未加载」（运行时重启过），
  /// 清除已加载标记、重新 load 后自动重试一次。
  Future<Map<String, dynamic>> _call(
    String path,
    Map<String, dynamic> body, {
    required String what,
    Duration timeout = const Duration(seconds: 30),
  }) {
    return _serialized(() async {
      await _ensureLoaded();
      try {
        return await _post(path, body, timeout: _probeCap(timeout), what: what);
      } on PySpiderException catch (e) {
        if (!e.message.contains('尚未加载')) rethrow;
        _loadedKey = null;
        await _ensureLoaded();
        return _post(path, body, timeout: _probeCap(timeout), what: what);
      }
    });
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    required Duration timeout,
    required String what,
  }) async {
    ({int status, String body}) resp;
    try {
      resp = await _rawHttp('POST', path, jsonEncode(body), timeout: timeout);
    } on TimeoutException {
      throw PySpiderException('$what超时（${timeout.inSeconds} 秒）：脚本源响应太慢（源站慢/需要代理/源本身卡住），请稍后重试或换一个源。');
    } on SocketException {
      // 运行时进程没了（被系统回收/崩溃），下次调用重新拉起
      _runtimeReady = false;
      _loadedKey = null;
      throw PySpiderException('$what失败：Python 运行时无响应，请重试一次。');
    }
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(resp.body);
      data = decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } catch (_) {
      throw PySpiderException('$what失败：宿主返回了无法解析的内容（HTTP ${resp.status}）。');
    }
    if (resp.status != 200 || data['error'] != null) {
      // 宿主 error 透传（含原生库缺失等明确提示）
      throw PySpiderException('$what失败：${data['error'] ?? 'HTTP ${resp.status}'}');
    }
    return data;
  }

  // ---------- 模型映射 ----------

  static Vod _vod(Map raw) {
    final j = <String, dynamic>{};
    raw.forEach((k, v) {
      // 部分源把 vod_id/vod_year 等写成数字，统一转字符串再进 Vod.fromJson
      j['$k'] = (v == null || v is String) ? v : '$v';
    });
    return Vod.fromJson(j);
  }

  static List<Vod> _vodList(Map<String, dynamic> data) =>
      ((data['list'] as List?) ?? [])
          .whereType<Map>()
          .map(_vod)
          .where((v) => v.id.isNotEmpty || v.name.isNotEmpty)
          .toList();

  // ---------- Spider 接口 ----------

  @override
  Future<void> init(String? ext) async {
    if (ext != null && ext.isNotEmpty) _ext = ext;
    await _serialized(_ensureLoaded);
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final data = await _call('/home', {},
        what: 'py 源「$name」加载首页',
        timeout: const Duration(seconds: 15));
    final cats = <Category>[];
    for (final c in (data['class'] as List?) ?? []) {
      if (c is Map) {
        final id = '${c['type_id'] ?? ''}';
        final catName = '${c['type_name'] ?? ''}';
        if (id.isNotEmpty && catName.isNotEmpty) {
          cats.add(Category(id: id, name: catName));
        }
      }
    }
    return (cats, _vodList(data));
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final data = await _call(
      '/category',
      {'tid': typeId, 'pg': page},
      what: 'py 源「$name」加载分类',
      timeout: const Duration(seconds: 15),
    );
    return _vodList(data);
  }

  @override
  Future<Vod?> detail(String id) async {
    final data = await _call('/detail', {'id': id},
        what: 'py 源「$name」加载详情', timeout: const Duration(seconds: 15));
    final list = _vodList(data);
    return list.isEmpty ? null : list.first;
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final data = await _call(
      '/search',
      {'key': keyword, 'pg': 1},
      what: 'py 源「$name」搜索',
      timeout: const Duration(seconds: 15),
    );
    return _vodList(data);
  }

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final data = await _call(
      '/play',
      {'flag': flag, 'id': id},
      what: 'py 源「$name」解析播放地址',
    );
    final url = _playUrl(data['url']);
    if (url.startsWith('magnet:') ||
        url.startsWith('ed2k://') ||
        url.startsWith('thunder://')) {
      // 磁力线路（如 POMO4K 的 4K磁力）需要 BT 边下边播引擎，
      // 当前版本没有；明确提示换直链线路，不让播放器报连接失败。
      throw PySpiderException(
          '该集是磁力链接，当前版本不支持磁力边下边播，请换一条直链线路播放。');
    }
    if (url.isEmpty) {
      throw PySpiderException('py 源「$name」没有返回可播放地址。');
    }
    return (
      url: url,
      parse: _playParse(data['parse']),
      headers: _playHeaders(data['header'] ?? data['headers']),
    );
  }

  /// parse 可能是 0/1、bool 或 "0"/"1"/"true"。
  static bool _playParse(dynamic v) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final s = v.trim().toLowerCase();
      return s == '1' || s == 'true';
    }
    return false;
  }

  /// 蜂蜜/FongMi 的 py 源把播放地址包成本地代理
  /// http://127.0.0.1:9978/proxy?do=py&url=...，指望宿主在 9978
  /// 转给源的 localProxy 解密 m3u8。Sorce 的 Python 宿主在 18765
  /// 且已实现 /proxy 路由，这里把 9978 改写过去；不改写播放器
  /// 直连无人监听的 9978 就是 Could not connect（草莓视频现场）。
  static String _rewriteLocalProxy(String url) {
    return url.replaceFirstMapped(
      RegExp(r'^https?://(?:127\.0\.0\.1|localhost):9978(/proxy(?:\?|$))'),
      (m) => 'http://127.0.0.1:18765${m.group(1)}',
    );
  }

  /// url 可能是字符串，或列表（[url] 或 [名称, url] 交替形式）。
  static String _playUrl(dynamic v) {
    if (v is String) return _rewriteLocalProxy(v.trim());
    if (v is List) {
      final strs = v.map((e) => '$e'.trim()).where((e) => e.isNotEmpty).toList();
      for (final s in strs) {
        if (s.startsWith('http://') || s.startsWith('https://')) {
          return _rewriteLocalProxy(s);
        }
      }
      return strs.isEmpty ? '' : _rewriteLocalProxy(strs.first);
    }
    return v == null ? '' : _rewriteLocalProxy('$v'.trim());
  }

  /// header 可能是 Map、JSON 字符串，或 "K: V" 多行文本。
  static Map<String, String> _playHeaders(dynamic v) {
    if (v is Map) {
      return v.map((k, val) => MapEntry('$k', '$val'));
    }
    if (v is String && v.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(v);
        if (decoded is Map) {
          return decoded.map((k, val) => MapEntry('$k', '$val'));
        }
      } catch (_) {
        // 不是 JSON，按多行 K: V 解析
      }
      final headers = <String, String>{};
      for (final line in v.split(RegExp(r'[\r\n]+'))) {
        final idx = line.indexOf(':');
        if (idx > 0) {
          headers[line.substring(0, idx).trim()] =
              line.substring(idx + 1).trim();
        }
      }
      return headers;
    }
    return const {};
  }
}

/// py 宿主生命周期监听：切后台（paused/hidden）起 10 秒
/// 计时释放闲置源内存，回前台取消。inactive（控制中心/
/// 来电/PiP 过渡）不算离开 App，不触发。
class _PyLifecycleObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        PySpider._onAppBackground();
      case AppLifecycleState.resumed:
        PySpider._onAppForeground();
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }
}
