import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';

/// TVBox 订阅与 type=1 CMS API 客户端。
class TvBox {
  static const _ua =
      'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36';

  /// 规范化用户粘贴的订阅链接：补 https://，截掉 .json 后粘连的中文注释。
  static String normalizeUrl(String raw) {
    var u = raw.trim();
    final m = RegExp(r"https?://[^\s']+|[^\s']+\.json[^\s']*")
        .firstMatch(u);
    if (m != null) u = m.group(0)!;
    final ji = u.toLowerCase().indexOf('.json');
    if (ji >= 0) {
      final rest = u.substring(ji + 5);
      // .json 后只保留 ?query，其余（中文说明等）截掉
      u = u.substring(0, ji + 5) +
          (rest.startsWith('?')
              ? rest.split(RegExp(r'[^A-Za-z0-9_=&%+./-]')).first
              : '');
    }
    if (!u.startsWith('http://') && !u.startsWith('https://')) {
      u = 'https://$u';
    }
    return Uri.encodeFull(u);
  }

  static Future<dynamic> _getJson(String url) async {
    final resp = await http
        .get(Uri.parse(normalizeUrl(url)), headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) {
      throw Exception('HTTP ${resp.statusCode}');
    }
    var text = utf8.decode(resp.bodyBytes).trim();
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    if (text.startsWith('<')) {
      throw Exception('链接返回的是网页不是 JSON，检查链接是否完整');
    }
    // 去掉 // 行注释（TVBox 订阅常见）
    text = text
        .split('\n')
        .map((l) => l.trimLeft().startsWith('//') ? '' : l)
        .join('\n');
    return jsonDecode(text);
  }

  /// 拉取订阅 JSON，返回站点列表。支持单仓 {sites:[]} 与多仓 {urls:[{name,url}]}。
  static Future<List<Site>> fetchSites(String subscriptionUrl,
      {int depth = 0}) async {
    // HGhubX 插件 / WeBox 明文源：先拉原文识别，不是 TVBox 订阅结构。
    final rawResp = await http
        .get(Uri.parse(normalizeUrl(subscriptionUrl)),
            headers: {'User-Agent': _ua})
        .timeout(const Duration(seconds: 20));
    if (rawResp.statusCode != 200) {
      throw Exception('HTTP ${rawResp.statusCode}');
    }
    final rawText = utf8.decode(rawResp.bodyBytes).trim();
    if (rawText.startsWith('WBXJS1.')) {
      throw Exception('这是 WeBox 加密源（WBXJS1），解密方式未知，暂不支持，请用明文版');
    }
    if (rawText.contains('WeBox.define')) {
      final nameM = RegExp(r"name\s*:\s*'([^']+)'").firstMatch(rawText);
      final idM = RegExp(r"id\s*:\s*'([^']+)'").firstMatch(rawText);
      return [
        Site(
            key: idM?.group(1) ?? 'webox',
            name: nameM?.group(1) ?? 'WeBox源',
            type: 6,
            api: subscriptionUrl,
            ext: rawText)
      ];
    }
    final data = await _getJson(subscriptionUrl);
    // HGhubX 插件格式 {manifest, code}：作为一个站点加入，ext 存原文。
    if (data is Map<String, dynamic> &&
        data['manifest'] is Map &&
        data['code'] is String) {
      final m = data['manifest'] as Map;
      return [
        Site(
            key: '${m['id'] ?? 'hg'}',
            name: '${m['name'] ?? 'HG插件'}',
            type: 5,
            api: subscriptionUrl,
            ext: rawText)
      ];
    }
    if (data is List) {
      return data
          .whereType<Map<String, dynamic>>()
          .map(Site.fromJson)
          .where((s) => s.api.isNotEmpty)
          .map((s) => _resolveSite(s, subscriptionUrl))
          .toList();
    }
    if (data is! Map<String, dynamic>) throw Exception('订阅格式不正确');
    final sites = ((data['sites'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Site.fromJson)
        .where((s) => s.api.isNotEmpty)
        .map((s) => _resolveSite(s, subscriptionUrl))
        .toList();
    if (sites.isNotEmpty) return sites;
    // 多仓：逐个拉 urls 里的子订阅合并
    final urls = (data['urls'] as List?) ?? [];
    if (urls.isNotEmpty && depth < 2) {
      final all = <Site>[];
      for (final u in urls) {
        final sub = u is Map ? '${u['url'] ?? ''}' : '$u';
        if (sub.isEmpty) continue;
        try {
          all.addAll(await fetchSites(sub, depth: depth + 1));
        } catch (_) {}
      }
      if (all.isNotEmpty) return all;
      throw Exception('多仓订阅的子链接都拉取失败');
    }
    return sites;
  }


  /// 把站点 api/ext 里的相对路径（./dr/lib/drpy2.min.js、./dr/js/xx.js、
  /// ./xx.py 等）按订阅链接所在目录解析为绝对 URL；已是绝对 URL、
  /// csp_ jar 名、或 ext 为 JSON/代码字符串时原样保留。
  static Site _resolveSite(Site s, String subscriptionUrl) {
    final base = Uri.parse(normalizeUrl(subscriptionUrl));
    String resolve(String v) {
      final t = v.trim();
      if (t.isEmpty ||
          t.startsWith('http://') ||
          t.startsWith('https://') ||
          t.startsWith('csp_')) {
        return v;
      }
      if (t.startsWith('./') || t.startsWith('../') || t.startsWith('/')) {
        return base.resolve(t).toString();
      }
      return v;
    }

    final ext = s.ext;
    return Site(
      key: s.key,
      name: s.name,
      type: s.type,
      api: resolve(s.api),
      // ext 只有长得像路径时才解析，避免误伤 JSON 参数/规则代码
      ext: ext == null
          ? null
          : (ext.trim().startsWith('./') ||
                  ext.trim().startsWith('../') ||
                  ext.trim().startsWith('/'))
              ? resolve(ext)
              : ext,
      searchable: s.searchable,
      quickSearch: s.quickSearch,
    );
  }

  static String _api(Site site, Map<String, String> params) {
    final base = Uri.parse(site.api);
    final merged = Map<String, String>.from(base.queryParameters)
      ..addAll(params);
    return base.replace(queryParameters: merged).toString();
  }

  /// 首页：分类 + 最新列表。CMS: ?ac=list
  static Future<(List<Category>, List<Vod>)> home(Site site) async {
    final data = await _getJson(_api(site, {'ac': 'list'}));
    final cats = <Category>[];
    for (final c in (data['class'] as List?) ?? []) {
      if (c is Map<String, dynamic>) {
        cats.add(Category(
            id: '${c['type_id']}', name: (c['type_name'] ?? '') as String));
      }
    }
    final vods = ((data['list'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Vod.fromJson)
        .toList();
    return (cats, vods);
  }

  /// 分类列表。CMS: ?ac=videolist&t=<分类>&pg=<页>
  static Future<List<Vod>> category(Site site, String typeId, int page) async {
    final data = await _getJson(
        _api(site, {'ac': 'videolist', 't': typeId, 'pg': '$page'}));
    return ((data['list'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Vod.fromJson)
        .toList();
  }

  /// 详情（含选集）。CMS: ?ac=detail&ids=<id>，部分站用 ac=videolist。
  static Future<Vod?> detail(Site site, String id) async {
    for (final ac in ['detail', 'videolist']) {
      try {
        final data = await _getJson(_api(site, {'ac': ac, 'ids': id}));
        final list = ((data['list'] as List?) ?? [])
            .whereType<Map<String, dynamic>>()
            .map(Vod.fromJson)
            .toList();
        if (list.isNotEmpty && (list.first.playUrl ?? '').isNotEmpty) {
          return list.first;
        }
        if (list.isNotEmpty && ac == 'videolist') return list.first;
      } catch (_) {
        // 换下一种 ac 重试
      }
    }
    return null;
  }

  /// 搜索。CMS: ?ac=videolist&wd=<关键词>
  static Future<List<Vod>> search(Site site, String keyword) async {
    final data = await _getJson(_api(site, {'ac': 'videolist', 'wd': keyword}));
    return ((data['list'] as List?) ?? [])
        .whereType<Map<String, dynamic>>()
        .map(Vod.fromJson)
        .toList();
  }
}
