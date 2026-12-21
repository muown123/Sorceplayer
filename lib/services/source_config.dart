import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 每源可配置项（Rex 模块 / Emby / Jellyfin / 通用源共用）。
///
/// 配置键统一用源的 URL（订阅链接 / 模块链接 / 服务器地址），
/// 点播源菜单、站点页、源配置页三处打开的是同一份配置。
/// 账号密码/token 只存本机 SharedPreferences，不进订阅/收藏导出。
class SourceConfig {
  /// 手填 Cookie（整串，如 `a=1; b=2`），注入该源的请求头。
  final String cookie;

  /// Worker 中转地址（可选）：填 `https://xxx.workers.dev/proxy?url=`
  /// 这类前缀时，该源请求改走 `前缀 + encodeURIComponent(原URL)`；
  /// 填裸域名/根地址时按 `地址/?url=` 拼接（见 [relay]）。
  final String workerUrl;

  /// 账号登录（Emby/Jellyfin 及需要账号的源）。
  final String username;
  final String password;

  /// 登录后保存的会话（Emby/Jellyfin AccessToken + UserId）。
  final String token;
  final String userId;

  /// 调试开关：开时记录该源请求/响应日志（见 [SourceDebugLog]）。
  final bool debug;

  /// Emby/Jellyfin 备用线路（主线路连不上时自动切换）。
  final List<String> backupServers;

  const SourceConfig({
    this.cookie = '',
    this.workerUrl = '',
    this.username = '',
    this.password = '',
    this.token = '',
    this.userId = '',
    this.debug = false,
    this.backupServers = const [],
  });

  bool get isEmpty =>
      cookie.isEmpty &&
      workerUrl.isEmpty &&
      username.isEmpty &&
      password.isEmpty &&
      token.isEmpty &&
      backupServers.isEmpty &&
      !debug;

  SourceConfig copyWith({
    String? cookie,
    String? workerUrl,
    String? username,
    String? password,
    String? token,
    String? userId,
    bool? debug,
    List<String>? backupServers,
  }) =>
      SourceConfig(
        cookie: cookie ?? this.cookie,
        workerUrl: workerUrl ?? this.workerUrl,
        username: username ?? this.username,
        password: password ?? this.password,
        token: token ?? this.token,
        userId: userId ?? this.userId,
        debug: debug ?? this.debug,
        backupServers: backupServers ?? this.backupServers,
      );

  Map<String, dynamic> toJson() => {
        'cookie': cookie,
        'workerUrl': workerUrl,
        'username': username,
        'password': password,
        'token': token,
        'userId': userId,
        'debug': debug,
        'backupServers': backupServers,
      };

  factory SourceConfig.fromJson(Map<String, dynamic> j) => SourceConfig(
        cookie: '${j['cookie'] ?? ''}',
        workerUrl: '${j['workerUrl'] ?? ''}',
        username: '${j['username'] ?? ''}',
        password: '${j['password'] ?? ''}',
        token: '${j['token'] ?? ''}',
        userId: '${j['userId'] ?? ''}',
        debug: j['debug'] == true,
        backupServers: [
          for (final e in (j['backupServers'] as List?) ?? []) '$e'
        ],
      );

  /// 把原 URL 改走 Worker 中转；未配置时原样返回。
  /// 已在中转地址上的 URL 不重复套（模块自己拼了代理时）。
  String relay(String url) {
    final w = workerUrl.trim();
    if (w.isEmpty || url.startsWith(w)) return url;
    if (w.endsWith('=') || w.endsWith('/')) {
      return '$w${Uri.encodeComponent(url)}';
    }
    if (w.contains('?')) return '$w&url=${Uri.encodeComponent(url)}';
    return '$w/?url=${Uri.encodeComponent(url)}';
  }
}

/// 该源实际需要哪些配置项（源配置页据此显隐，不再一律全显示）。
///
/// 判定依据：引擎是否真的消费该项 + 源自身声明（ext/模块代码里
/// 出现 cookie/账号等设置）。无需配置的源四项全 false，
/// 配置页只显示说明，不显示 Cookie/账号登录等输入框。
class SourceConfigNeeds {
  final bool cookie;
  final bool worker;
  final bool account;
  final bool debug;

  /// 无需配置/特殊说明（配置页顶部展示，可空）。
  final String note;

  const SourceConfigNeeds({
    this.cookie = false,
    this.worker = false,
    this.account = false,
    this.debug = false,
    this.note = '',
  });

  bool get none => !cookie && !worker && !account && !debug;

  /// Emby/Jellyfin 服务器：账号登录 + 中转/调试，不需要手填 Cookie。
  static const server = SourceConfigNeeds(
      worker: true, account: true, debug: true);

  /// 订阅/直播/媒体源入口本身：配置在单个源上，入口无需配置。
  static const entry = SourceConfigNeeds(
      note: '这是订阅/入口本身，无需在这里配置。'
          '需要 Cookie 或账号的单个源，进该源后点右上角「源配置」设置。');

  /// 按站点类型判定（type 见 source_router）：
  /// 9 Emby、10 AList 要账号；8 Rex、11 RSS、14 哔哩、15 抖音
  /// 用 Cookie（哔哩/抖音只用 Cookie）；5/6/7 插件保留 Cookie
  /// （真人验证过不了时手填）；其余 CMS/drpy/py/SQLite/HTML/
  /// 红果等引擎不消费这些配置，无需配置。
  /// ext 里源自身声明了 cookie/账号/password 时，
  /// 即使类型默认不需要也显示对应项（按源本来的设置）。
  factory SourceConfigNeeds.forSite(int type, {String? ext}) {
    var needs = switch (type) {
      9 || 10 => server,
      8 || 11 =>
        const SourceConfigNeeds(cookie: true, worker: true, debug: true),
      14 => const SourceConfigNeeds(
          cookie: true,
          note: '哔哩哔哩免登录可看（最高 720P）；登录页可扫码/'
              '手机号验证码/账号密码登录，登录后可请求 1080P。'
              '这里也可手动粘贴登录 Cookie（需含 SESSDATA）。'),
      15 => const SourceConfigNeeds(
          cookie: true,
          note: '抖音热搜免登录可看；搜索/详情/播放需登录，'
              '登录页可扫码或网页登录，这里也可手动粘贴 Cookie。'),
      5 || 6 || 7 || 17 => const SourceConfigNeeds(
          cookie: true,
          note: '该插件平时无需配置；只有真人验证过不了时，'
              '才需要手填浏览器里拿到的 Cookie。'),
      16 => const SourceConfigNeeds(
          cookie: true,
          note: '红果可扫码登录保存登录态（登录页）；短剧播放'
              '还卡 App 设备签名，登录本身解不了播放。'),
      _ => const SourceConfigNeeds(note: '此源无需配置，可直接使用。'),
    };
    final e = (ext ?? '').toLowerCase();
    // type=17 的 ext 是 JS 源码，里面出现 cookie/username
    // 字样不代表源需要配置，不按声明扫描。
    if (type != 17 && e.isNotEmpty && e.length <= 200000) {
      final declaresCookie =
          e.contains('cookie') || e.contains('登录态');
      final declaresAccount = e.contains('password') ||
          e.contains('passwd') ||
          e.contains('账号') ||
          e.contains('username');
      if ((declaresCookie && !needs.cookie) ||
          (declaresAccount && !needs.account)) {
        needs = SourceConfigNeeds(
          cookie: needs.cookie || declaresCookie,
          worker: needs.worker,
          account: needs.account || declaresAccount,
          debug: needs.debug,
          note: needs.note,
        );
      }
    }
    return needs;
  }
}

/// 源配置存储：一份 JSON map（键=源 URL），内存缓存一份。
class SourceConfigs {
  static const _key = 'source_configs';
  static Map<String, SourceConfig>? _cache;

  static Future<Map<String, SourceConfig>> _all() async {
    if (_cache != null) return _cache!;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    final out = <String, SourceConfig>{};
    if (raw != null && raw.isNotEmpty) {
      try {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        j.forEach((k, v) {
          if (v is Map) {
            out[k] = SourceConfig.fromJson(v.cast<String, dynamic>());
          }
        });
      } catch (_) {}
    }
    return _cache = out;
  }

  static Future<SourceConfig> load(String configKey) async =>
      (await _all())[configKey] ?? const SourceConfig();

  static Future<int> removeKeys(Set<String> keys) async {
    final all = await _all();
    final before = all.length;
    all.removeWhere((k, _) => keys.contains(k));
    final removed = before - all.length;
    if (removed > 0) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _key, jsonEncode(all.map((k, v) => MapEntry(k, v.toJson()))));
    }
    return removed;
  }

  static Future<void> save(String configKey, SourceConfig cfg) async {
    final all = await _all();
    if (cfg.isEmpty) {
      all.remove(configKey);
    } else {
      all[configKey] = cfg;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _key, jsonEncode(all.map((k, v) => MapEntry(k, v.toJson()))));
  }
}

/// 调试日志：按源分桶的环形缓冲（内存，重启清空）。
/// 只在该源 debug 开关打开时记录，避免常驻开销与敏感信息堆积；
/// 记录前对 Cookie/token 类请求头打码。
class SourceDebugLog {
  static const _capPerKey = 200;
  static final _logs = <String, List<String>>{};

  static void add(String configKey, String line) {
    final list = _logs.putIfAbsent(configKey, () => []);
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    list.add('[$ts] $line');
    if (list.length > _capPerKey) {
      list.removeRange(0, list.length - _capPerKey);
    }
  }

  static List<String> of(String configKey) =>
      List.unmodifiable(_logs[configKey] ?? const []);

  static void clear(String configKey) => _logs.remove(configKey);

  /// 请求头打码：Cookie/Authorization/token 只留前 4 位。
  static Map<String, String> maskHeaders(Map<String, String> headers) {
    return headers.map((k, v) {
      final lk = k.toLowerCase();
      if (lk.contains('cookie') ||
          lk.contains('authorization') ||
          lk.contains('token')) {
        return MapEntry(k, v.length <= 4 ? '****' : '${v.substring(0, 4)}****');
      }
      return MapEntry(k, v);
    });
  }

  static String clip(String s, [int max = 500]) =>
      s.length <= max ? s : '${s.substring(0, max)}…（共 ${s.length} 字）';
}
