import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';

import '../models/models.dart';
import '../screens/html_page.dart';
import '../screens/player_page.dart';
import '../screens/site_page.dart';
import 'media_sources.dart';
import 'plugin_guard.dart';
import 'source_detect.dart';
import 'store.dart';
import 'tvbox.dart';
import 'local_files.dart';
import 'link_extract.dart';

/// Sorce 专用链接（深链）：`sorce://` scheme，点链接唤起 App。
///
/// 三个动作（url 参数必须 URL 编码，生成工具在
/// 「更多 → 专用链接」/ 设置页）：
/// - `sorce://add?url=<编码后的源链接>&name=<可选名字>&group=<可选分组>`
///   添加源：弹窗确认后按格式自动分流（点播订阅/直播/音乐/
///   漫画/小说/听书），与「添加链接」同一套识别。
/// - `sorce://play?url=<编码后的直链>&title=<可选标题>&referer=<可选>`
///   直接播放 m3u8/mp4 等直链。
/// - `sorce://open?url=<编码后的订阅链接>&name=<可选名字>`
///   打开订阅：已添加直接进站点列表，未添加先确认添加再打开；
///   网页链接则在 App 内打开网页。
///
/// scheme 注册（iOS CFBundleURLTypes / Android intent-filter /
/// Windows 注册表）见仓库根目录《专用链接注入说明.md》，
/// 由 workflow 在 flutter create 后注入。
class DeepLink {
  DeepLink._();

  static const scheme = 'sorce';

  /// 添加成功后 +1，点播源页监听后刷新列表
  /// （IndexedStack 保活，不刷新看不到新源）。
  static final revision = ValueNotifier<int>(0);

  static StreamSubscription<Uri>? _sub;
  static String _lastUri = '';
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  static bool _handling = false;

  /// 冷启动链接 + 运行中链接都接。重复投递（initial 与 stream
  /// 各来一次）按 3 秒内同链接去重。
  static Future<void> init() async {
    final appLinks = AppLinks();
    _sub ??= appLinks.uriLinkStream.listen(
      (uri) => unawaited(handle(uri)),
      onError: (_) {},
    );
    try {
      final initial = await appLinks.getInitialLink();
      if (initial != null) unawaited(handle(initial));
    } catch (_) {
      // 平台未注册 scheme 时静默，不影响正常启动
    }
  }

  /// 生成专用链接。url/name/group/title/referer 全部编码，
  /// 订阅链接里带 ?ticket= 之类参数也不会串位。
  static String build(String action,
      {required String url,
      String name = '',
      String group = '',
      String title = '',
      String referer = ''}) {
    return Uri(
      scheme: scheme,
      host: action,
      queryParameters: {
        'url': url.trim(),
        if (name.trim().isNotEmpty) 'name': name.trim(),
        if (group.trim().isNotEmpty) 'group': group.trim(),
        if (title.trim().isNotEmpty) 'title': title.trim(),
        if (referer.trim().isNotEmpty) 'referer': referer.trim(),
      },
    ).toString();
  }

  static Future<void> handle(Uri uri) async {
    if (uri.scheme != scheme) return;
    final now = DateTime.now();
    if (uri.toString() == _lastUri &&
        now.difference(_lastAt) < const Duration(seconds: 3)) {
      return;
    }
    _lastUri = uri.toString();
    _lastAt = now;
    if (_handling) return;
    _handling = true;
    try {
      // sorce://add?... 动作在 host；sorce:///add?... 在 path
      final action = uri.host.isNotEmpty
          ? uri.host
          : (uri.pathSegments.isNotEmpty ? uri.pathSegments.first : '');
      final url = (uri.queryParameters['url'] ?? '').trim();
      final name = (uri.queryParameters['name'] ?? '').trim();
      final group = (uri.queryParameters['group'] ?? '').trim();
      if (url.isEmpty) {
        _toast('专用链接缺少 url 参数');
        return;
      }
      switch (action) {
        case 'add':
          await _add(url, name: name, group: group, openAfter: false);
        case 'open':
          await _open(url, name: name, group: group);
        case 'play':
          await _play(url,
              title: (uri.queryParameters['title'] ?? '').trim(),
              referer: (uri.queryParameters['referer'] ?? '').trim());
        default:
          _toast('不认识的专用链接动作：$action（支持 add/play/open）');
      }
    } catch (e) {
      _toast('专用链接处理失败：$e');
    } finally {
      _handling = false;
    }
  }

  /// 扫码识别后的分流（扫码页调用）：
  /// - `sorce://add|open|play?...` 专用链接：走 [handle] 原流程
  ///   （添加/打开/播放，各自带确认弹窗）。
  /// - 普通 http(s) 链接：直链（m3u8/mp4 等）确认后直接播放；
  ///   其余按订阅/源链接确认后添加（与 add 动作同一套识别分流，
  ///   网页链接 App 内打开）。
  /// - 一段文字里夹着链接：截取其中第一个链接再按上面处理。
  /// - 不是链接：明确提示，不塞进库里。
  static Future<void> handleScanned(String raw) async {
    var text = raw.trim();
    if (text.isEmpty) return;
    // 文字里夹多个链接：全部提取逐个添加，不只取第一个
    if (!text.startsWith('sorce://')) {
      final extracted = LinkExtract.extract(text);
      if (extracted.links.length > 1) {
        await _add(text, openAfter: false);
        return;
      }
      if (extracted.links.length == 1) text = extracted.links.single.url;
    }
    if (text.startsWith('sorce://')) {
      final uri = Uri.tryParse(text);
      if (uri == null) {
        _toast('二维码里的专用链接格式不对');
        return;
      }
      await handle(uri);
      return;
    }
    if (text.startsWith('http://') || text.startsWith('https://')) {
      final path = (Uri.tryParse(text)?.path ?? '').toLowerCase();
      const mediaExts = [
        '.m3u8', '.mp4', '.mkv', '.mov', '.webm', '.flv', '.ts', '.avi'
      ];
      if (mediaExts.any(path.endsWith)) {
        if (await _confirm('播放这个链接？', text, '')) {
          await _play(text);
        }
        return;
      }
      await _add(text, openAfter: false);
      return;
    }
    _toast('二维码里不是链接，无法添加');
  }

  static NavigatorState? get _nav => PluginGuard.navigatorKey.currentState;
  static BuildContext? get _ctx => PluginGuard.navigatorKey.currentContext;

  static void _toast(String msg) {
    final ctx = _ctx;
    if (ctx == null) return;
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(msg)));
  }

  /// 外部链接进来先确认：防网页/聊天里点一下就往库里塞源。
  static Future<bool> _confirm(String title, String url, String name) async {
    final ctx = _ctx;
    if (ctx == null) return false;
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (dctx) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (name.isNotEmpty) Text('名称：$name'),
            const SizedBox(height: 6),
            SelectableText(url,
                style: const TextStyle(fontSize: 13)),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dctx, true),
              child: const Text('确定')),
        ],
      ),
    );
    return ok == true;
  }

  static String _normKey(String url) => LocalFiles.isLocalRef(url)
      ? LocalFiles.storedRef(url).trim().toLowerCase()
      : TvBox.normalizeUrl(url).trim().toLowerCase();

  /// 添加源：与点播源「添加链接」同一套识别分流。
  /// 返回添加好的点播订阅（媒体/直播类返回 null）。
  static Future<Subscription?> _add(String url,
      {String name = '', String group = '', bool openAfter = false}) async {
    // url 参数/扫码文本里夹多个链接：确认一次，逐个添加并汇总
    final extracted = LinkExtract.extract(url);
    if (extracted.links.length > 1) {
      if (!await _confirm(
          '添加这 ${extracted.links.length} 个源？',
          extracted.links.map((l) => l.url).join('\n'),
          name)) {
        return null;
      }
      var added = 0, updated = 0, skipped = 0, failed = 0;
      final failures = <String>[];
      for (final link in extracted.links) {
        final r = await _addOne(link.url,
            name: link.name.isNotEmpty ? link.name : name,
            group: group,
            confirm: false);
        switch (r.$2) {
          case 'added':
            added++;
          case 'updated':
            updated++;
          case 'skipped':
            skipped++;
          default:
            failed++;
            failures.add('${link.url}：${r.$3}');
        }
      }
      skipped += extracted.duplicateCount;
      _toast('批量导入完成：新增 $added'
          '${updated > 0 ? '，覆盖更新 $updated' : ''}'
          '${skipped > 0 ? '，跳过 $skipped' : ''}'
          '${failed > 0 ? '，失败 $failed（${failures.join('；')}）' : ''}');
      return null;
    }
    final single = extracted.links.isEmpty ? url : extracted.links.single.url;
    final singleName = name.isNotEmpty
        ? name
        : (extracted.links.isEmpty ? '' : extracted.links.single.name);
    final r = await _addOne(single,
        name: singleName, group: group, openAfter: openAfter);
    return r.$1;
  }

  /// 添加单个源，返回 (订阅或 null, 状态, 说明)。
  static Future<(Subscription?, String, String)> _addOne(String url,
      {String name = '',
      String group = '',
      bool openAfter = false,
      bool confirm = true}) async {
    if (confirm &&
        !await _confirm(
        openAfter ? '打开并添加这个源？' : '添加这个源？', url, name)) {
      return (null, 'skipped', '已取消');
    }
    final asked = Subscription(
      name: name.isEmpty ? url : name,
      url: url,
      group: group,
      userNamed: name.isNotEmpty,
    );
    String? fetchedText;
    try {
      final text = await MediaSources.fetchText(url);
      fetchedText = text;
      final detected = SourceDetect.detect(text, fileName: url);
      final mediaKind = switch (detected.target) {
        'music' => MediaKind.music,
        'comic' => MediaKind.comic,
        'novel' => MediaKind.novel,
        'audiobook' => MediaKind.audiobook,
        _ => null,
      };
      if (mediaKind != null && detected.format != 'unknown') {
        final entry = MediaSourceEntry(
          kind: mediaKind,
          name: asked.userNamed
              ? asked.name
              : MediaSources.suggestName(url, text, detected.format),
          origin: url,
          format: detected.format,
          addedAtMs: DateTime.now().millisecondsSinceEpoch,
          group: group,
          userNamed: asked.userNamed,
        );
        final entries = await MediaSources.load(mediaKind);
        final oldIdx = entries.indexWhere((e) => e.origin == entry.origin);
        if (oldIdx >= 0) {
          final ctx = _ctx;
          final overwrite = ctx == null
              ? false
              : await showDialog<bool>(
                  context: ctx,
                  builder: (dctx) => AlertDialog(
                    title: const Text('该源已存在'),
                    content: Text(
                        '「${entries[oldIdx].name}」已经添加过了，链接相同。是否覆盖更新？'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(dctx, false),
                          child: const Text('取消')),
                      FilledButton(
                          onPressed: () => Navigator.pop(dctx, true),
                          child: const Text('覆盖')),
                    ],
                  ),
                );
          if (overwrite != true) return (null, 'skipped', '已存在，未覆盖');
        }
        if (oldIdx >= 0) {
          final old = entries[oldIdx];
          entries[oldIdx] = entry.copyWith(
              group: old.group,
              remark: old.remark,
              name: old.userNamed ? old.name : entry.name,
              userNamed: old.userNamed,
              pinned: old.pinned,
              enabled: old.enabled,
              addedAtMs: old.addedAtMs,
              updatedAtMs: DateTime.now().millisecondsSinceEpoch);
        } else {
          entries.add(entry);
        }
        await MediaSources.save(mediaKind, entries);
        MediaSources.invalidateCaches();
        revision.value++;
        _toast('已导入${detected.label}「${entry.name}」，到「${mediaKind.label}」页使用');
        return (null, oldIdx >= 0 ? 'updated' : 'added', '');
      }
      if (detected.isEncrypted) {
        _toast(detected.encryptedMessage);
        return (null, 'failed', detected.encryptedMessage);
      }
      if (detected.target == 'live') {
        final status = await _saveLive(asked.copyWith(
            name: asked.userNamed
                ? asked.name
                : TvBox.nameFromText(asked.url, text),
            version: TvBox.parseVersion(text) ?? asked.version));
        revision.value++;
        _toast('已导入${detected.label}，到直播源打开');
        return (null, status, status == 'skipped' ? '已存在，未覆盖' : '');
      }
      if (detected.format == 'html' || detected.format == 'webhome') {
        // 网页链接：不存成订阅，直接 App 内打开
        _nav?.push(MaterialPageRoute(
            builder: (_) => HtmlPage(
                title: name.isEmpty ? '网页' : name,
                url: TvBox.normalizeUrl(url))));
        return (null, 'added', '网页链接已在 App 内打开');
      }
    } catch (_) {
      // 拉取/识别失败按后缀兜底，再不行走订阅流程不阻断
      final lowerPath =
          (Uri.tryParse(TvBox.normalizeUrl(url))?.path ?? '').toLowerCase();
      if (lowerPath.endsWith('.m3u')) {
        final status = await _saveLive(asked);
        revision.value++;
        _toast('已导入直播源，到直播源打开');
        return (null, status, status == 'skipped' ? '已存在，未覆盖' : '');
      }
    }
    var sub = asked;
    // 名字/版本复用已拉原文同步解析，不再各拉一次同一链接；
    // 原文没拉到时取名与取版本并行。
    if (fetchedText != null) {
      if (!sub.userNamed && sub.name == sub.url) {
        sub = sub.copyWith(name: TvBox.nameFromText(sub.url, fetchedText));
      }
      if (sub.version.isEmpty) {
        final v = TvBox.parseVersion(fetchedText);
        if (v != null) sub = sub.copyWith(version: v);
      }
    } else {
      final needName = !sub.userNamed && sub.name == sub.url;
      final results = await Future.wait<dynamic>([
        needName
            ? TvBox.suggestName(sub.url)
            : Future<String>.value(sub.name),
        sub.version.isEmpty
            ? TvBox.fetchVersion(sub.url)
            : Future<String?>.value(sub.version),
      ]);
      sub = sub.copyWith(
          name: results[0] as String,
          version: (results[1] as String?) ?? sub.version);
    }
    final subs = await Store.loadSubscriptions();
    final idx = subs.indexWhere((s) => _normKey(s.url) == _normKey(sub.url));
    if (idx >= 0) {
      final ctx = _ctx;
      if (ctx == null) return (null, 'failed', '页面未就绪');
      final overwrite = await showDialog<bool>(
        context: ctx,
        builder: (dctx) => AlertDialog(
          title: const Text('该订阅已存在'),
          content: Text('「${subs[idx].name}」已经导入过了，链接相同。是否覆盖更新？'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dctx, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(dctx, true),
                child: const Text('覆盖')),
          ],
        ),
      );
      if (overwrite != true) return (subs[idx], 'skipped', '已存在，未覆盖');
      sub = sub.copyWith(
          pinned: subs[idx].pinned,
          enabled: subs[idx].enabled,
          group: subs[idx].group,
          remark: subs[idx].remark,
          name: subs[idx].userNamed ? subs[idx].name : sub.name,
          userNamed: subs[idx].userNamed || sub.userNamed,
          addedAtMs: subs[idx].addedAtMs,
          updatedAtMs: DateTime.now().millisecondsSinceEpoch);
      subs[idx] = sub;
      await Store.saveSubscriptions(subs);
      await TvBox.invalidateCache(sub.url);
    } else {
      subs.add(sub);
      await Store.saveSubscriptions(subs);
    }
    revision.value++;
    _toast('已添加订阅「${sub.name}」');
    return (sub, idx >= 0 ? 'updated' : 'added', '');
  }

  static Future<String> _saveLive(Subscription live) async {
    final lives = await Store.loadLiveSources();
    final idx = lives.indexWhere((s) => _normKey(s.url) == _normKey(live.url));
    if (idx >= 0) {
      final ctx = _ctx;
      final overwrite = ctx == null
          ? false
          : await showDialog<bool>(
              context: ctx,
              builder: (dctx) => AlertDialog(
                title: const Text('该直播源已存在'),
                content: Text(
                    '「${lives[idx].name}」已经添加过了，链接相同。是否覆盖更新？'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(dctx, false),
                      child: const Text('取消')),
                  FilledButton(
                      onPressed: () => Navigator.pop(dctx, true),
                      child: const Text('覆盖')),
                ],
              ),
            );
      if (overwrite != true) return 'skipped';
      lives[idx] = live.copyWith(
          pinned: lives[idx].pinned,
          enabled: lives[idx].enabled,
          group: lives[idx].group,
          remark: lives[idx].remark,
          name: lives[idx].userNamed ? lives[idx].name : live.name,
          userNamed: lives[idx].userNamed || live.userNamed,
          addedAtMs: lives[idx].addedAtMs,
          updatedAtMs: DateTime.now().millisecondsSinceEpoch);
      await Store.saveLiveSources(lives);
      return 'updated';
    }
    lives.add(live);
    await Store.saveLiveSources(lives);
    return 'added';
  }

  /// 打开订阅：已添加直接进站点列表；未添加先确认添加再打开。
  static Future<void> _open(String url,
      {String name = '', String group = ''}) async {
    final subs = await Store.loadSubscriptions();
    final idx = subs.indexWhere((s) => _normKey(s.url) == _normKey(url));
    final sub = idx >= 0
        ? subs[idx]
        : await _add(url, name: name, group: group, openAfter: true);
    if (sub == null) return; // 媒体/直播/网页类已在 _add 里处理完
    final ctx = _ctx;
    if (ctx == null) return;
    showDialog<void>(
      context: ctx,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      final sites = await TvBox.fetchSites(sub.url);
      _nav?.pop();
      if (sites.isEmpty) {
        _toast('订阅里没有可用站点');
        return;
      }
      if (sites.length == 1) {
        _nav?.push(
            MaterialPageRoute(builder: (_) => SitePage(site: sites.first)));
      } else {
        _nav?.push(MaterialPageRoute(
            builder: (_) => _DeepLinkSiteListPage(sub: sub, sites: sites)));
      }
    } catch (e) {
      _nav?.pop();
      _toast('订阅加载失败：$e');
    }
  }

  /// 直接播放直链。
  static Future<void> _play(String url,
      {String title = '', String referer = ''}) async {
    final playUrl = TvBox.normalizeUrl(url);
    _nav?.push(MaterialPageRoute(
      builder: (_) => PlayerPage(
        title: title.isEmpty ? '专用链接播放' : title,
        url: playUrl,
        headers: referer.isEmpty ? const {} : {'Referer': referer},
      ),
    ));
  }
}

/// open 动作的站点列表（点播源页那份是私有的，这里一份简版）。
class _DeepLinkSiteListPage extends StatelessWidget {
  final Subscription sub;
  final List<Site> sites;
  const _DeepLinkSiteListPage({required this.sub, required this.sites});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(sub.name)),
      body: ListView.separated(
        itemCount: sites.length,
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (ctx, i) => ListTile(
          leading: const Icon(Icons.dns_outlined),
          title: Text(sites[i].name),
          onTap: () => Navigator.push(ctx,
              MaterialPageRoute(builder: (_) => SitePage(site: sites[i]))),
        ),
      ),
    );
  }
}
