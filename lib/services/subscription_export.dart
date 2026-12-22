import 'dart:convert';

import '../models/models.dart';
import 'media_sources.dart';

/// 一键导出订阅：把勾选的源生成标准 TVBox 订阅 JSON，
/// 放到网上（GitHub/Pages）就是一条可导入的订阅链接。
///
/// 两种影视模式二选一（Sorce 解析 sites 非空就不再看 urls，
/// 两段不能混）：
/// - 展开子源：拉每个订阅的站点合并成 sites 数组；
/// - 整订阅链接：urls 多仓数组，原订阅更新自动跟随。
/// 直播进 lives 数组，媒体源（音乐/漫画/小说/听书）进
/// media 数组（kind/name/url/format，Sorce 批量链接导入
/// 可逐条识别；其它 TVBox 不认识 media 段会忽略）。
///
/// 边界：本地文件源没有公开链接，一律跳过并计数，绝不
/// 编造链接；api/ext 里的相对路径在 fetchSites 展开时已
/// 解析为绝对 URL。链接里若带个人 token 会原样导出，
/// UI 必须明示勿外发。
class SubscriptionExport {
  /// 是否公开 http(s) 链接（能进订阅）。
  static bool isPublicUrl(String url) {
    final u = url.trim().toLowerCase();
    return u.startsWith('http://') || u.startsWith('https://');
  }

  /// 上传 Cloudflare 后本地文件改写为相对订阅链接的
  /// ./files/ 路径，导入方按订阅地址解析（Sorce/TVBox 均可）。
  static bool isExportableUrl(String url, {bool allowRelative = false}) =>
      isPublicUrl(url) ||
      (allowRelative && url.trim().startsWith('./'));

  /// 单站点导出 JSON：key/name/type/api/searchable/ext 保留，
  /// quickSearch/jar 非空才带。ext 若是 JSON 对象/数组文本
  /// 还原成对象（与原订阅形态一致），否则原样字符串。
  /// api 不是公开链接返回 null（调用方计数跳过）。
  static Map<String, dynamic>? siteJson(Site s,
      {bool allowRelative = false}) {
    if (!isExportableUrl(s.api, allowRelative: allowRelative)) return null;
    Object? ext = s.ext;
    final e = s.ext?.trim() ?? '';
    if (e.startsWith('{') || e.startsWith('[')) {
      try {
        ext = jsonDecode(e);
      } catch (_) {
        ext = s.ext;
      }
    }
    return {
      'key': s.key.isEmpty ? s.name : s.key,
      'name': s.name,
      'type': s.type,
      'api': s.api,
      if (ext != null && '$ext'.isNotEmpty) 'ext': ext,
      'searchable': s.searchable ? 1 : 0,
      if (s.quickSearch) 'quickSearch': 1,
      if (s.jar.isNotEmpty) 'jar': s.jar,
    };
  }

  /// 组装导出 JSON。sites 与 subUrls 二选一（展开/整链接），
  /// lives/media 可空。返回 (JSON 文本, 统计)。
  static ExportResult build({
    required String name,
    List<Site> sites = const [],
    List<Subscription> subUrls = const [],
    List<Subscription> lives = const [],
    List<MediaSourceEntry> media = const [],
    bool allowRelative = false,
  }) {
    final skipped = <String>[];
    final out = <String, dynamic>{};
    if (name.trim().isNotEmpty) out['name'] = name.trim();

    var siteCount = 0;
    if (subUrls.isNotEmpty) {
      final urls = <Map<String, dynamic>>[];
      for (final s in subUrls) {
        if (!isExportableUrl(s.url, allowRelative: allowRelative)) {
          skipped.add('${s.name}（本地文件，无公开链接）');
          continue;
        }
        urls.add({'name': s.name, 'url': s.url});
      }
      if (urls.isNotEmpty) out['urls'] = urls;
      siteCount = urls.length;
    } else {
      final seen = <String>{};
      final arr = <Map<String, dynamic>>[];
      for (final s in sites) {
        final j = siteJson(s, allowRelative: allowRelative);
        if (j == null) {
          skipped.add('${s.name}（本地文件，无公开链接）');
          continue;
        }
        // 同 key+api 去重（多订阅含同一站只留一份）。
        if (!seen.add('${j['key']}|${j['api']}')) continue;
        arr.add(j);
      }
      if (arr.isNotEmpty) out['sites'] = arr;
      siteCount = arr.length;
    }

    var liveCount = 0;
    if (lives.isNotEmpty) {
      final arr = <Map<String, dynamic>>[];
      for (final s in lives) {
        if (!isExportableUrl(s.url, allowRelative: allowRelative)) {
          skipped.add('${s.name}（本地文件，无公开链接）');
          continue;
        }
        arr.add({'name': s.name, 'type': 0, 'url': s.url});
      }
      if (arr.isNotEmpty) out['lives'] = arr;
      liveCount = arr.length;
    }

    var mediaCount = 0;
    if (media.isNotEmpty) {
      final arr = <Map<String, dynamic>>[];
      for (final e in media) {
        if (!isExportableUrl(e.origin, allowRelative: allowRelative)) {
          skipped.add('${e.name}（本地文件，无公开链接）');
          continue;
        }
        arr.add({
          'kind': e.kind.name,
          'name': e.name,
          'url': e.origin,
          'format': e.format,
        });
      }
      if (arr.isNotEmpty) out['media'] = arr;
      mediaCount = arr.length;
    }

    return ExportResult(
      text: const JsonEncoder.withIndent('  ').convert(out),
      siteCount: siteCount,
      liveCount: liveCount,
      mediaCount: mediaCount,
      skipped: skipped,
    );
  }
}

class ExportResult {
  final String text;

  /// 展开模式=站点数，整链接模式=子订阅数。
  final int siteCount;
  final int liveCount;
  final int mediaCount;

  /// 跳过清单（本地文件等），UI 逐条明示。
  final List<String> skipped;

  const ExportResult({
    required this.text,
    required this.siteCount,
    required this.liveCount,
    required this.mediaCount,
    required this.skipped,
  });

  bool get isEmpty => siteCount == 0 && liveCount == 0 && mediaCount == 0;
}
