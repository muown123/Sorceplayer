import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 导出订阅时把本地 py/js 与订阅 JSON 上传到用户自己的
/// Cloudflare Pages，生成公开订阅链接。
///
/// 配置（token/account/project）只存本机 SharedPreferences，
/// 键以 cloud_ 开头——备份白名单对 cloud_ 前缀一律剔除，
/// token 永不进备份文件。
///
/// 上传走 Pages direct-upload（与 wrangler pages deploy 同流程，
/// 本项目部署脚本已验证）：upload-token → check-missing →
/// assets/upload（base64）→ upsert-hashes → deployments
/// （multipart manifest）。文件 hash = SHA-256 前 32 位 hex。
///
/// 边界：一次部署的 manifest 就是站点全部文件，会覆盖该
/// Pages 项目原有内容——必须用专用项目（不存在则自动创建），
/// 不要填已有站点项目。上传的文件全网公开，链接即访问权。
class CloudflarePagesConfig {
  final String token;
  final String accountId;
  final String project;

  const CloudflarePagesConfig({
    this.token = '',
    this.accountId = '',
    this.project = 'sorce-subscription',
  });

  bool get isComplete => token.trim().isNotEmpty && project.trim().isNotEmpty;

  static const _kToken = 'cloud_cf_export_token';
  static const _kAccount = 'cloud_cf_export_account';
  static const _kProject = 'cloud_cf_export_project';

  static Future<CloudflarePagesConfig> load() async {
    final p = await SharedPreferences.getInstance();
    return CloudflarePagesConfig(
      token: p.getString(_kToken) ?? '',
      accountId: p.getString(_kAccount) ?? '',
      project: p.getString(_kProject) ?? 'sorce-subscription',
    );
  }

  Future<void> save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kToken, token.trim());
    await p.setString(_kAccount, accountId.trim());
    await p.setString(_kProject, project.trim());
  }
}

class CloudflarePages {
  static const _base = 'https://api.cloudflare.com/client/v4';

  /// 部署一组文件（相对路径 -> 字节）到 Pages 项目，
  /// 返回站点根 URL（https://<project>.pages.dev）。
  /// 项目不存在时自动创建（production_branch=main）。
  static Future<String> deploy(
    CloudflarePagesConfig cfg,
    Map<String, List<int>> files, {
    void Function(String stage)? onStage,
  }) async {
    if (!cfg.isComplete) {
      throw Exception('Cloudflare token 或项目名未填');
    }
    final token = cfg.token.trim();
    final project = cfg.project.trim();
    var account = cfg.accountId.trim();
    if (account.isEmpty) {
      onStage?.call('正在读取 Cloudflare 账户…');
      account = await _resolveAccount(token);
    }

    // 项目不存在先创建（404 才建，其它错误原样抛）。
    onStage?.call('正在确认 Pages 项目 $project…');
    final proj = await _api('GET',
        '/accounts/$account/pages/projects/$project', token: token);
    if (proj.statusCode == 404) {
      final created = await _api(
          'POST', '/accounts/$account/pages/projects',
          token: token,
          body: {'name': project, 'production_branch': 'main'});
      _ensureOk(created, '创建 Pages 项目');
    } else {
      _ensureOk(proj, '读取 Pages 项目');
    }
    // 生产域名以项目 subdomain 为准（可能带随机后缀）。
    var subdomain = project;
    try {
      final r = (jsonDecode(proj.body) as Map)['result'] as Map?;
      final sub = '${r?['subdomain'] ?? ''}'.trim();
      if (sub.isNotEmpty) subdomain = sub;
    } catch (_) {}

    // 1) upload JWT
    onStage?.call('正在获取上传凭证…');
    final tokResp = await _api('GET',
        '/accounts/$account/pages/projects/$project/upload-token',
        token: token);
    _ensureOk(tokResp, '获取上传凭证');
    final jwt =
        '${((jsonDecode(tokResp.body) as Map)['result'] as Map?)?['jwt'] ?? ''}';
    if (jwt.isEmpty) throw Exception('获取上传凭证失败：响应无 jwt');

    // 文件 hash 与内容类型
    final hashes = <String, String>{}; // rel -> hash
    final byHash = <String, (String, List<int>)>{}; // hash -> (rel, bytes)
    for (final e in files.entries) {
      final h = sha256.convert(e.value).toString().substring(0, 32);
      hashes[e.key] = h;
      byHash[h] = (e.key, e.value);
    }

    // 2) check-missing
    onStage?.call('正在检查已上传文件…');
    final missResp = await _api('POST', '/pages/assets/check-missing',
        token: jwt, body: {'hashes': hashes.values.toSet().toList()});
    _ensureOk(missResp, '检查文件');
    final missJson = jsonDecode(missResp.body);
    final missing = <String>{
      for (final h in ((missJson is Map ? missJson['result'] : missJson)
              as List? ??
          const []))
        '$h'
    };

    // 3) upload missing（批 ≤10 个或 base64 约 900KB）
    final todo = [
      for (final h in missing)
        if (byHash[h] != null) h
    ];
    var uploaded = 0;
    var batch = <String>[];
    var batchB64 = 0;
    Future<void> flush() async {
      if (batch.isEmpty) return;
      final payload = [
        for (final h in batch)
          {
            'key': h,
            'value': base64Encode(byHash[h]!.$2),
            'metadata': {'contentType': _contentType(byHash[h]!.$1)},
            'base64': true,
          }
      ];
      final r = await _api('POST', '/pages/assets/upload',
          token: jwt, body: payload);
      _ensureOk(r, '上传文件');
      uploaded += batch.length;
      onStage?.call('正在上传文件 $uploaded/${todo.length}…');
      batch = [];
      batchB64 = 0;
    }

    for (final h in todo) {
      final b64Len = (byHash[h]!.$2.length * 4 + 2) ~/ 3;
      if (batch.isNotEmpty && (batchB64 + b64Len > 900000 || batch.length >= 10)) {
        await flush();
      }
      batch.add(h);
      batchB64 += b64Len;
    }
    await flush();

    // 4) upsert-hashes（失败不致命，与 wrangler 一致）
    try {
      await _api('POST', '/pages/assets/upsert-hashes',
          token: jwt, body: {'hashes': hashes.values.toSet().toList()});
    } catch (_) {}

    // 5) create deployment（multipart manifest）
    onStage?.call('正在发布订阅…');
    final manifest = {
      for (final e in hashes.entries) '/${e.key}': e.value
    };
    final req = http.MultipartRequest(
        'POST',
        Uri.parse(
            '$_base/accounts/$account/pages/projects/$project/deployments'))
      ..headers['Authorization'] = 'Bearer $token'
      ..fields['manifest'] = jsonEncode(manifest);
    final streamed = await req.send().timeout(const Duration(seconds: 60));
    final dep = await http.Response.fromStream(streamed);
    _ensureOk(dep, '发布部署');

    return 'https://$subdomain.pages.dev';
  }

  static Future<String> _resolveAccount(String token) async {
    final r = await _api('GET', '/accounts', token: token);
    _ensureOk(r, '读取账户列表');
    final result = (jsonDecode(r.body) as Map)['result'] as List?;
    if (result == null || result.isEmpty) {
      throw Exception('token 下没有账户，请手动填 Account ID');
    }
    return '${(result.first as Map)['id']}';
  }

  static Future<http.Response> _api(String method, String path,
      {required String token, Object? body}) async {
    final uri = Uri.parse('$_base$path');
    final headers = {
      'Authorization': 'Bearer $token',
      if (body != null) 'Content-Type': 'application/json',
    };
    final encoded = body == null ? null : jsonEncode(body);
    final resp = switch (method) {
      'POST' => await http
          .post(uri, headers: headers, body: encoded)
          .timeout(const Duration(seconds: 60)),
      _ => await http.get(uri, headers: headers)
          .timeout(const Duration(seconds: 30)),
    };
    return resp;
  }

  static void _ensureOk(http.Response r, String stage) {
    if (r.statusCode >= 200 && r.statusCode < 300) {
      try {
        final j = jsonDecode(r.body);
        if (j is Map && j['success'] == false) {
          throw Exception('$stage 失败：${_errText(j)}');
        }
      } catch (e) {
        if (e is Exception && '$e'.contains('失败')) rethrow;
      }
      return;
    }
    var detail = r.body;
    try {
      detail = _errText(jsonDecode(r.body) as Map);
    } catch (_) {}
    final hint = switch (r.statusCode) {
      401 || 403 => '（token 无效或权限不足，需 Account → Cloudflare Pages → Edit）',
      404 => '（项目名或 Account ID 不对）',
      _ => '',
    };
    throw Exception('$stage 失败 HTTP ${r.statusCode}$hint：$detail');
  }

  static String _errText(Map j) {
    final errs = j['errors'] as List?;
    if (errs == null || errs.isEmpty) return jsonEncode(j);
    return errs
        .map((e) => e is Map ? '${e['code']}: ${e['message']}' : '$e')
        .join('；');
  }

  static String _contentType(String path) {
    final ext = path.contains('.')
        ? path.substring(path.lastIndexOf('.')).toLowerCase()
        : '';
    final t = switch (ext) {
      '.json' => 'application/json',
      '.js' || '.mjs' => 'text/javascript',
      '.py' => 'text/x-python',
      '.txt' || '.m3u' => 'text/plain',
      '.html' || '.htm' => 'text/html',
      '.xml' => 'text/xml',
      _ => 'application/octet-stream',
    };
    return t.startsWith('text/') ? '$t; charset=utf-8' : t;
  }
}
