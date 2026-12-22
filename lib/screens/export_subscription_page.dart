import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import '../services/cloudflare_pages.dart';
import '../services/local_files.dart';
import '../services/media_sources.dart';
import '../services/source_check.dart';
import '../services/store.dart';
import '../services/subscription_export.dart';
import '../services/tvbox.dart';
import '../widgets/responsive.dart';

/// 一键导出订阅（点播源页右上角 / 设置「缓存与数据」进入）。
/// 勾选源 →（可选先检测可用性）→ 生成 TVBox 订阅 JSON。
/// 填了 Cloudflare token 时本地 py/js 一并上传到自己的
/// Pages 项目并返回订阅链接；没填则回退复制/存文件，
/// 本地文件源跳过并计数明示。
class ExportSubscriptionPage extends StatefulWidget {
  const ExportSubscriptionPage({super.key});

  @override
  State<ExportSubscriptionPage> createState() =>
      _ExportSubscriptionPageState();
}

class _ExportSubscriptionPageState extends State<ExportSubscriptionPage> {
  bool _loading = true;
  bool _busy = false;
  String _progress = '';

  List<Subscription> _subs = [];
  List<Subscription> _lives = [];
  final Map<MediaKind, List<MediaSourceEntry>> _media = {};

  /// 勾选键：sub:<url> / live:<url> / media:<kind>|<origin>
  final Set<String> _selected = {};

  /// true=展开子源合并 sites，false=整订阅链接 urls 多仓。
  bool _expand = true;

  final _nameCtl = TextEditingController(text: 'Sorce-订阅');
  final _tokenCtl = TextEditingController();
  final _accountCtl = TextEditingController();
  final _projectCtl = TextEditingController(text: 'sorce-subscription');
  bool _showToken = false;

  /// 检测后复核：展开出的站点 + 结果 + 勾选（默认只勾可用）。
  List<Site>? _reviewSites;
  Map<int, SourceCheckResult> _reviewResults = {};
  final Set<int> _reviewSelected = {};

  /// 检测后整链接模式：订阅可用性（任一子源可用=可用）。
  Map<String, SourceCheckResult>? _reviewSubs;

  bool get _cfReady =>
      _tokenCtl.text.trim().isNotEmpty &&
      _projectCtl.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _nameCtl.dispose();
    _tokenCtl.dispose();
    _accountCtl.dispose();
    _projectCtl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final subs = await Store.loadSubscriptions();
    final lives = await Store.loadLiveSources();
    final media = <MediaKind, List<MediaSourceEntry>>{};
    for (final k in MediaKind.values) {
      media[k] = await MediaSources.load(k);
    }
    final cfg = await CloudflarePagesConfig.load();
    if (!mounted) return;
    setState(() {
      _subs = subs;
      _lives = lives;
      _media.addAll(media);
      _tokenCtl.text = cfg.token;
      _accountCtl.text = cfg.accountId;
      _projectCtl.text = cfg.project;
      _loading = false;
      // 默认全选启用源（含本地文件：填 token 后自动上传，
      // 没填导出时跳过计数）。
      for (final s in subs) {
        if (s.enabled) _selected.add('sub:${s.url}');
      }
      for (final s in lives) {
        if (s.enabled) _selected.add('live:${s.url}');
      }
      for (final k in MediaKind.values) {
        for (final e in media[k] ?? const <MediaSourceEntry>[]) {
          if (e.enabled) _selected.add('media:${k.name}|${e.origin}');
        }
      }
    });
  }

  Future<void> _saveCfg() => CloudflarePagesConfig(
        token: _tokenCtl.text,
        accountId: _accountCtl.text,
        project: _projectCtl.text,
      ).save();

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  List<Subscription> get _pickedSubs => [
        for (final s in _subs)
          if (_selected.contains('sub:${s.url}')) s
      ];
  List<Subscription> get _pickedLives => [
        for (final s in _lives)
          if (_selected.contains('live:${s.url}')) s
      ];
  List<MediaSourceEntry> get _pickedMedia => [
        for (final k in MediaKind.values)
          for (final e in _media[k] ?? const <MediaSourceEntry>[])
            if (_selected.contains('media:${k.name}|${e.origin}')) e
      ];

  /// 展开勾选订阅的站点（4 路并发用缓存），失败计入清单。
  /// 返回与勾选订阅同序的每订阅站点表（检测聚合用）。
  Future<(List<List<Site>>, List<String>)> _expandPickedPerSub() async {
    final picked = _pickedSubs;
    final parts = List<List<Site>?>.filled(picked.length, null);
    final failed = <String>[];
    var next = 0;
    var done = 0;
    Future<void> worker() async {
      while (next < picked.length) {
        final i = next++;
        try {
          parts[i] = await TvBox.fetchSites(picked[i].url);
        } catch (e) {
          failed.add('${picked[i].name}（展开失败：$e）');
        }
        done++;
        if (mounted) {
          setState(() => _progress = '正在展开子源 $done/${picked.length}…');
        }
      }
    }

    if (picked.isNotEmpty) {
      await Future.wait(
          List.generate(picked.length.clamp(1, 4), (_) => worker()));
    }
    return ([for (final p in parts) p ?? const <Site>[]], failed);
  }

  Future<(List<Site>, List<String>)> _expandPicked() async {
    final (perSub, failed) = await _expandPickedPerSub();
    return ([for (final l in perSub) ...l], failed);
  }

  // ---------- 导出前检测 ----------

  Future<void> _onGenerateTap() async {
    if (_busy) return;
    if (_reviewSites != null) {
      await _export();
      return;
    }
    if (_selected.isEmpty) {
      _toast('先勾选要导出的源');
      return;
    }
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导出前检测源可用性？'),
        content: const Text('先检测会逐个测勾选订阅的子源（单站最多 15 秒，'
            '多线程），测完默认只勾可用的，不可用的不勾、也可手动改。'
            '直播与媒体源不检测，保持勾选。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, 'direct'),
              child: const Text('直接导出')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, 'check'),
              child: const Text('先检测')),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'direct') {
      await _export();
    } else {
      await _checkThenReview();
    }
  }

  Future<void> _checkThenReview() async {
    setState(() => _busy = true);
    var cancelled = false;
    var dialogOpen = false;
    try {
      final (perSub, failed) = await _expandPickedPerSub();
      final sites = [for (final l in perSub) ...l];
      if (!mounted) return;
      if (sites.isEmpty) {
        _toast(failed.isEmpty ? '没有可检测的子源' : '子源展开失败，无法检测');
        return;
      }
      final results = <int, SourceCheckResult>{};
      setState(() => _progress = '正在检测 0/${sites.length}…');
      // 进度弹窗可取消：已测结果保留，未测的不勾。
      dialogOpen = true;
      final dialogFuture = showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('正在检测源可用性'),
          content: StatefulBuilder(
            builder: (ctx, setLocal) {
              // 借 _progress 变化重建由外层 setState 触发不到弹窗，
              // 用定时刷新显示最新进度。
              return StreamBuilder<int>(
                stream: Stream.periodic(
                    const Duration(milliseconds: 500), (i) => i),
                builder: (_, __) => Text(
                    '$_progress\n单站最多 15 秒，多线程检测中…'),
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: () {
                cancelled = true;
                dialogOpen = false;
                Navigator.pop(ctx);
              },
              child: const Text('取消检测'),
            ),
          ],
        ),
      );
      await SourceChecker.checkAll(
        sites,
        enabledOf: (_) => true,
        onProgress: (done, index, r) {
          results[index] = r;
          if (mounted) {
            setState(() => _progress = '正在检测 $done/${sites.length}…');
          }
        },
        isCancelled: () => cancelled,
      );
      if (mounted && dialogOpen) Navigator.of(context).pop();
      dialogOpen = false;
      await dialogFuture;
      if (!mounted) return;
      setState(() {
        _progress = '';
        if (_expand) {
          _reviewSites = sites;
          _reviewResults = results;
          _reviewSelected
            ..clear()
            ..addAll([
              for (var i = 0; i < sites.length; i++)
                if (results[i]?.ok == true) i
            ]);
          _reviewSubs = null;
        } else {
          // 整链接模式：按订阅聚合，任一子源可用即默认勾选，
          // 全部不可用默认取消勾选（可手动改回）。
          _reviewSites = null;
          _reviewSubs = {};
          var offset = 0;
          final picked = _pickedSubs;
          for (var si = 0; si < picked.length; si++) {
            final list = si < perSub.length ? perSub[si] : const <Site>[];
            var ok = 0;
            for (var j = 0; j < list.length; j++) {
              if (results[offset + j]?.ok == true) ok++;
            }
            offset += list.length;
            final key = 'sub:${picked[si].url}';
            _reviewSubs![key] = SourceCheckResult(
              ok > 0 ? SourceCheckStatus.ok : SourceCheckStatus.failed,
              list.isEmpty
                  ? '展开失败，无子源'
                  : '子源可用 $ok/${list.length}',
            );
            if (ok == 0) _selected.remove(key);
          }
        }
      });
      if (failed.isNotEmpty) _toast('展开失败 ${failed.length} 个订阅');
    } catch (e) {
      if (mounted && dialogOpen) Navigator.of(context).pop();
      _toast('检测失败：$e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = '';
        });
      }
    }
  }

  // ---------- 生成与上传 ----------

  /// 本地文件收集：ref -> ./files/<名>，字节进 files 表。
  /// 同名不同内容加序号。读不到返回 null（调用方跳过计数）。
  Future<String?> _collectLocal(
      String ref, Map<String, List<int>> files) async {
    try {
      final f = await LocalFiles.requireFile(ref);
      final bytes = await f.readAsBytes();
      var name = LocalFiles.fileNameOf(ref);
      if (name.isEmpty) name = 'file';
      var rel = 'files/$name';
      var n = 2;
      while (files.containsKey(rel) &&
          files[rel]!.length != bytes.length) {
        final dot = name.lastIndexOf('.');
        rel = dot > 0
            ? 'files/${name.substring(0, dot)}-$n${name.substring(dot)}'
            : 'files/$name-$n';
        n++;
      }
      files[rel] = bytes;
      return './$rel';
    } catch (_) {
      return null;
    }
  }

  Future<void> _export() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _saveCfg();
      final upload = _cfReady;
      final files = <String, List<int>>{};
      final skippedExtra = <String>[];

      // 影视站点：复核勾选优先，否则展开勾选订阅。
      var sites = <Site>[];
      var subUrls = <Subscription>[];
      if (_expand) {
        if (_reviewSites != null) {
          sites = [
            for (final i in _reviewSelected.toList()..sort())
              _reviewSites![i]
          ];
        } else {
          final (expanded, failed) = await _expandPicked();
          sites = expanded;
          skippedExtra.addAll(failed);
        }
        if (upload) {
          final rewritten = <Site>[];
          for (final s in sites) {
            var api = s.api;
            var ext = s.ext;
            if (!SubscriptionExport.isPublicUrl(api)) {
              final rel = await _collectLocal(api, files);
              if (rel == null) {
                skippedExtra.add('${s.name}（本地文件读取失败）');
                continue;
              }
              api = rel;
            }
            if (ext != null &&
                ext.isNotEmpty &&
                !SubscriptionExport.isPublicUrl(ext) &&
                LocalFiles.isLocalRef(ext)) {
              ext = await _collectLocal(ext, files) ?? ext;
            }
            rewritten.add(Site(
              key: s.key,
              name: s.name,
              type: s.type,
              api: api,
              ext: ext,
              searchable: s.searchable,
              quickSearch: s.quickSearch,
              version: s.version,
              jar: s.jar,
            ));
          }
          sites = rewritten;
        }
      } else {
        subUrls = _pickedSubs;
        if (upload) {
          final rewritten = <Subscription>[];
          for (final s in subUrls) {
            if (SubscriptionExport.isPublicUrl(s.url)) {
              rewritten.add(s);
            } else {
              final rel = await _collectLocal(s.url, files);
              if (rel == null) {
                skippedExtra.add('${s.name}（本地文件读取失败）');
              } else {
                rewritten.add(s.copyWith(url: rel));
              }
            }
          }
          subUrls = rewritten;
        }
      }

      // 直播 / 媒体本地文件同理改写。
      var lives = _pickedLives;
      var media = _pickedMedia;
      if (upload) {
        final rl = <Subscription>[];
        for (final s in lives) {
          if (SubscriptionExport.isPublicUrl(s.url)) {
            rl.add(s);
          } else {
            final rel = await _collectLocal(s.url, files);
            if (rel == null) {
              skippedExtra.add('${s.name}（本地文件读取失败）');
            } else {
              rl.add(s.copyWith(url: rel));
            }
          }
        }
        lives = rl;
        final rm = <MediaSourceEntry>[];
        for (final e in media) {
          if (SubscriptionExport.isPublicUrl(e.origin)) {
            rm.add(e);
          } else {
            final rel = await _collectLocal(e.origin, files);
            if (rel == null) {
              skippedExtra.add('${e.name}（本地文件读取失败）');
            } else {
              rm.add(e.copyWith(origin: rel));
            }
          }
        }
        media = rm;
      }

      final result = SubscriptionExport.build(
        name: _nameCtl.text,
        sites: sites,
        subUrls: subUrls,
        lives: lives,
        media: media,
        allowRelative: upload,
      );
      final skipped = [...skippedExtra, ...result.skipped];
      if (result.isEmpty) {
        _toast(upload
            ? '没有可导出的源'
            : '没有可导出的源（本地文件源需填 Cloudflare token 才能上传）');
        return;
      }

      if (!upload) {
        await _showResult(result, skipped,
            note: '未填 Cloudflare token，已回退复制/存文件；'
                '本地文件源无法进订阅，已跳过。');
        return;
      }

      files['subscription.json'] = utf8.encode(result.text);
      setState(() => _progress = '正在上传到 Cloudflare…');
      try {
        final base = await CloudflarePages.deploy(
          CloudflarePagesConfig(
            token: _tokenCtl.text,
            accountId: _accountCtl.text,
            project: _projectCtl.text,
          ),
          files,
          onStage: (s) {
            if (mounted) setState(() => _progress = s);
          },
        );
        if (!mounted) return;
        await _showResult(result, skipped,
            subscriptionUrl: '$base/subscription.json',
            note: '已上传 ${files.length} 个文件到 Pages 项目 '
                '${_projectCtl.text.trim()}，全网公开；'
                '刚发布可能要等约 1 分钟生效。');
      } catch (e) {
        if (!mounted) return;
        await _showResult(result, skipped,
            note: '上传 Cloudflare 失败：$e\n已回退复制/存文件。');
      }
    } catch (e) {
      _toast('导出失败：$e');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = '';
        });
      }
    }
  }

  String _summary(ExportResult r) {
    final parts = <String>[
      if (r.siteCount > 0)
        _expand ? '${r.siteCount} 个站点' : '${r.siteCount} 条子订阅',
      if (r.liveCount > 0) '${r.liveCount} 个直播源',
      if (r.mediaCount > 0) '${r.mediaCount} 个媒体源',
    ];
    return parts.isEmpty ? '没有可导出的源' : '已生成：${parts.join('、')}';
  }

  Future<void> _showResult(ExportResult r, List<String> skipped,
      {String? subscriptionUrl, String? note}) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('订阅已生成'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('${_summary(r)}'
                  '（${(r.text.length / 1024).toStringAsFixed(1)} KB）'),
              if (subscriptionUrl != null) ...[
                const SizedBox(height: 12),
                const Text('订阅链接（粘贴到添加来源即可导入）：',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                SelectableText(subscriptionUrl),
              ],
              if (skipped.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('跳过 ${skipped.length} 个：',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                for (final s in skipped) Text('· $s'),
              ],
              if (note != null) ...[
                const SizedBox(height: 12),
                Text(note),
              ],
              const SizedBox(height: 12),
              const Text('链接里若带个人 token，不要发给他人。'),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          if (subscriptionUrl != null)
            FilledButton.icon(
              onPressed: () async {
                await Clipboard.setData(
                    ClipboardData(text: subscriptionUrl));
                if (ctx.mounted) Navigator.pop(ctx);
                _toast('订阅链接已复制');
              },
              icon: const Icon(Icons.link),
              label: const Text('复制链接'),
            ),
          OutlinedButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: r.text));
              if (ctx.mounted) Navigator.pop(ctx);
              _toast('订阅 JSON 已复制');
            },
            icon: const Icon(Icons.copy_outlined),
            label: const Text('复制 JSON'),
          ),
          OutlinedButton.icon(
            onPressed: () async {
              Navigator.pop(ctx);
              await _saveToFile(r.text);
            },
            icon: const Icon(Icons.save_alt_outlined),
            label: const Text('存文件'),
          ),
        ],
      ),
    );
  }

  Future<void> _saveToFile(String text) async {
    final now = DateTime.now();
    String p2(int n) => n.toString().padLeft(2, '0');
    final name = 'sorce-subscription-${now.year}${p2(now.month)}'
        '${p2(now.day)}-${p2(now.hour)}${p2(now.minute)}.json';
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: '保存订阅 JSON',
        fileName: name,
        type: FileType.custom,
        allowedExtensions: ['json'],
        bytes: Uint8List.fromList(utf8.encode(text)),
      );
      if (path != null) {
        _toast('订阅已保存：$name');
        return;
      }
      if (!mounted) return;
      final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('保存到 App 文档目录？'),
              content: const Text('没有选保存位置。可以先存到 App 文档目录，'
                  '之后用文件管理器取走；或取消后改用复制。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('保存')),
              ],
            ),
          ) ??
          false;
      if (!ok) return;
      final docs = await getApplicationDocumentsDirectory();
      final file = File('${docs.path}/$name');
      await file.writeAsString(text, flush: true);
      _toast('订阅已保存到 ${file.path}');
    } catch (e) {
      _toast('保存失败：$e');
    }
  }

  // ---------- UI ----------

  Widget _sectionTitle(String text) => Padding(
        padding: const EdgeInsets.only(top: 24, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );

  Widget _checkTile({
    required String key,
    required String title,
    required String subtitle,
    required bool public,
    required bool enabled,
  }) {
    final review = _reviewSubs?[key];
    return CheckboxListTile(
      title: Text(title),
      subtitle: Text([
        if (!public)
          _cfReady ? '本地文件，导出时上传到 Cloudflare' : '本地文件（填 token 后自动上传，否则跳过）'
        else
          subtitle,
        if (!enabled) '已禁用',
        if (review != null) review.msg,
      ].join(' · ')),
      secondary: review == null
          ? null
          : Icon(
              review.ok ? Icons.check_circle : Icons.error_outline,
              color: review.ok ? Colors.green : Colors.red,
            ),
      value: _selected.contains(key),
      onChanged: (v) => setState(
          () => v == true ? _selected.add(key) : _selected.remove(key)),
    );
  }

  Widget _cfSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle('上传到 Cloudflare（可选）'),
        Text(
          '填了 token，导出时本地 py/js 和订阅 JSON 自动上传到你的 '
          'Pages 项目，直接给你订阅链接；不填则复制/存文件自己放网上。\n'
          'token 创建：Cloudflare 控制台 → 右上角头像 → My Profile → '
          'API Tokens → Create Token → Create Custom Token，权限只加 '
          'Account → Cloudflare Pages → Edit，Account Resources 选你的账户。\n'
          '项目名用专用项目（不存在自动创建）：每次导出会覆盖该项目全部文件，'
          '不要填已有站点。上传内容全网公开。token 只存本机，不进备份。',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _tokenCtl,
          obscureText: !_showToken,
          decoration: InputDecoration(
            labelText: 'Cloudflare API token',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              icon: Icon(
                  _showToken ? Icons.visibility_off : Icons.visibility),
              onPressed: () => setState(() => _showToken = !_showToken),
            ),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _projectCtl,
          decoration: const InputDecoration(
            labelText: 'Pages 项目名（专用）',
            helperText: '项目名只能小写字母、数字和连字符，'
                '所以默认 sorce-subscription，订阅名称仍是「Sorce-订阅」',
            border: OutlineInputBorder(),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _accountCtl,
          decoration: const InputDecoration(
            labelText: 'Account ID（可空，自动读取）',
            border: OutlineInputBorder(),
          ),
        ),
      ],
    );
  }

  Widget _reviewSection() {
    final sites = _reviewSites!;
    final okCount = _reviewResults.values.where((r) => r.ok).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionTitle('检测结果（可用 $okCount/${sites.length}）'),
        Text('默认只勾可用源，不可用不勾，可手动改。直播与媒体源保持原勾选。',
            style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 8),
        Row(children: [
          TextButton(
            onPressed: () => setState(() {
              _reviewSelected
                ..clear()
                ..addAll([
                  for (var i = 0; i < sites.length; i++)
                    if (_reviewResults[i]?.ok == true) i
                ]);
            }),
            child: const Text('只勾可用'),
          ),
          TextButton(
            onPressed: () => setState(() => _reviewSelected
              ..clear()
              ..addAll(List.generate(sites.length, (i) => i))),
            child: const Text('全选'),
          ),
          TextButton(
            onPressed: () => setState(() => _reviewSelected.clear()),
            child: const Text('全不选'),
          ),
          const Spacer(),
          TextButton(
            onPressed: () => setState(() {
              _reviewSites = null;
              _reviewResults = {};
              _reviewSelected.clear();
            }),
            child: const Text('返回修改'),
          ),
        ]),
        Card(
          child: Column(children: [
            for (var i = 0; i < sites.length; i++)
              CheckboxListTile(
                title: Text(sites[i].name),
                subtitle: Text(_reviewResults[i]?.msg ?? '未检测（已取消）'),
                secondary: Icon(
                  switch (_reviewResults[i]?.status) {
                    SourceCheckStatus.ok => Icons.check_circle,
                    SourceCheckStatus.needAction => Icons.warning_amber,
                    SourceCheckStatus.skipped => Icons.remove_circle_outline,
                    _ => Icons.error_outline,
                  },
                  color: switch (_reviewResults[i]?.status) {
                    SourceCheckStatus.ok => Colors.green,
                    SourceCheckStatus.needAction => Colors.orange,
                    SourceCheckStatus.skipped => Colors.grey,
                    _ => Colors.red,
                  },
                ),
                value: _reviewSelected.contains(i),
                onChanged: (v) => setState(() => v == true
                    ? _reviewSelected.add(i)
                    : _reviewSelected.remove(i)),
              ),
          ]),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('导出订阅')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                const SizedBox(height: 8),
                Text(
                  '勾选源生成订阅 JSON，放到网上就是一条订阅链接，'
                  '别人粘贴链接即可导入。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                _sectionTitle('订阅名称'),
                TextField(
                  controller: _nameCtl,
                  decoration: const InputDecoration(
                    hintText: 'Sorce-订阅',
                    border: OutlineInputBorder(),
                  ),
                ),
                _sectionTitle('影视源导出方式'),
                LiquidSegmented<bool>(
                  values: const [true, false],
                  labels: const ['展开子源', '整订阅链接'],
                  icons: const [Icons.unfold_more, Icons.link],
                  selected: _expand,
                  onChanged: (v) => setState(() {
                    _expand = v;
                    _reviewSites = null;
                    _reviewSubs = null;
                  }),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _expand
                        ? '把每个订阅的站点合并成一份 sites 清单，导入即用；'
                            '原订阅更新后需重新导出。'
                        : '只放各订阅链接（多仓），原订阅更新自动跟随；'
                            '导入方需支持多仓（Sorce 支持）。',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                _cfSection(),
                if (_reviewSites != null)
                  _reviewSection()
                else ...[
                  if (_subs.isNotEmpty) ...[
                    _sectionTitle('订阅（${_subs.length}）'),
                    Card(
                      child: Column(children: [
                        for (final s in _subs)
                          _checkTile(
                            key: 'sub:${s.url}',
                            title: s.name,
                            subtitle: s.url,
                            public: SubscriptionExport.isPublicUrl(s.url),
                            enabled: s.enabled,
                          ),
                      ]),
                    ),
                  ],
                  if (_lives.isNotEmpty) ...[
                    _sectionTitle('直播（${_lives.length}）'),
                    Card(
                      child: Column(children: [
                        for (final s in _lives)
                          _checkTile(
                            key: 'live:${s.url}',
                            title: s.name,
                            subtitle: s.url,
                            public: SubscriptionExport.isPublicUrl(s.url),
                            enabled: s.enabled,
                          ),
                      ]),
                    ),
                  ],
                  for (final k in MediaKind.values)
                    if ((_media[k] ?? const []).isNotEmpty) ...[
                      _sectionTitle('${k.label}（${_media[k]!.length}）'),
                      Card(
                        child: Column(children: [
                          for (final e in _media[k]!)
                            _checkTile(
                              key: 'media:${k.name}|${e.origin}',
                              title: e.name,
                              subtitle: e.origin,
                              public:
                                  SubscriptionExport.isPublicUrl(e.origin),
                              enabled: e.enabled,
                            ),
                        ]),
                      ),
                    ],
                  if (_subs.isEmpty &&
                      _lives.isEmpty &&
                      _media.values.every((l) => l.isEmpty))
                    const Padding(
                      padding: EdgeInsets.all(24),
                      child: Text('还没有源，先去点播源页添加',
                          textAlign: TextAlign.center),
                    ),
                ],
                const SizedBox(height: 24),
                if (_progress.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(children: [
                      const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 12),
                      Expanded(child: Text(_progress)),
                    ]),
                  ),
                FilledButton.icon(
                  onPressed: _busy ? null : _onGenerateTap,
                  icon: const Icon(Icons.ios_share_outlined),
                  label: Text(_reviewSites != null
                      ? '导出所选（${_reviewSelected.length} 个站点）'
                      : '生成订阅（已选 ${_selected.length} 个）'),
                ),
                const SizedBox(height: 12),
                Text(
                  '导出内容含源链接本身，链接里若带个人 token 会原样带出，'
                  '不要发给他人。源配置里的 Cookie/账号/密码不导出。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
    );
  }
}
