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
