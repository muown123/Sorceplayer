import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart' show FileType;
import 'package:flutter/material.dart';

import '../services/danmaku.dart';
import '../services/file_pick.dart';
import '../services/tmdb.dart';
import '../widgets/confirm_delete.dart';
import '../widgets/responsive.dart';
import 'backup_page.dart';

/// 数据与资源：自定义 TMDB API / 图片服务器、弹幕设置、备份与缓存。
/// key 只存本机 SharedPreferences，不写死、不上传。
class DataResourcesPage extends StatelessWidget {
  const DataResourcesPage({super.key});

  @override
  Widget build(BuildContext context) {
    Widget entry(IconData icon, String title, String sub, Widget page) =>
        Card(
          child: ListTile(
            leading: Icon(icon),
            title: Text(title),
            subtitle: Text(sub),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
                context, MaterialPageRoute(builder: (_) => page)),
          ),
        );
    return Scaffold(
      appBar: AppBar(title: const Text('数据与资源')),
      body: ListView(
        padding: centeredPadding(context, bottom: 32),
        children: [
          entry(Icons.movie_outlined, '自定义 TMDB API',
              'API 地址、Key、图片服务器、图片加载修复', const TmdbSettingsPage()),
          const SizedBox(height: 8),
          entry(Icons.subtitles_outlined, '弹幕设置',
              '启用、自定义弹幕 API、简繁转换、关键词屏蔽、本地弹幕',
              const DanmakuSettingsPage()),
          const SizedBox(height: 8),
          entry(Icons.backup_outlined, '备份与缓存',
              '备份导出/导入（订阅/收藏/历史/设置）、缓存分项清理',
              const BackupPage()),
        ],
      ),
    );
  }
}

void _toast(BuildContext context, String msg) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
}

Widget _sectionTitle(BuildContext context, String text) => Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 8),
      child: Text(text,
          style: Theme.of(context)
              .textTheme
              .titleMedium
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
    );

/// 截图式行：左标签、右输入框（右对齐），改完即存。
Widget _fieldRow({
  required String label,
  required TextEditingController ctl,
  required String hint,
  bool obscure = false,
  required ValueChanged<String> onSaved,
}) {
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    child: Row(
      children: [
        Text(label),
        const SizedBox(width: 16),
        Expanded(
          child: TextField(
            controller: ctl,
            obscureText: obscure,
            autocorrect: false,
            enableSuggestions: false,
            textAlign: TextAlign.right,
            decoration: InputDecoration(
              hintText: hint,
              border: InputBorder.none,
            ),
            onSubmitted: (v) => onSaved(v.trim()),
            onTapOutside: (_) => onSaved(ctl.text.trim()),
          ),
        ),
      ],
    ),
  );
}

// ---------------- 自定义 TMDB API ----------------

class TmdbSettingsPage extends StatefulWidget {
  const TmdbSettingsPage({super.key});

  @override
  State<TmdbSettingsPage> createState() => _TmdbSettingsPageState();
}

class _TmdbSettingsPageState extends State<TmdbSettingsPage> {
  TmdbSettings? _s;
  final _apiBase = TextEditingController();
  final _apiKey = TextEditingController();
  final _imgBase = TextEditingController();
  final _imgKey = TextEditingController();
  final _fixBase = TextEditingController();
  bool _testingApi = false;
  bool _testingImg = false;

  @override
  void initState() {
    super.initState();
    TmdbSettings.load().then((v) {
      if (!mounted) return;
      _apiBase.text = v.apiBase;
      _apiKey.text = v.apiKey;
      _imgBase.text = v.imageServerBase;
      _imgKey.text = v.imageApiKey;
      _fixBase.text = v.imageFixBase;
      setState(() => _s = v);
    });
  }

  @override
  void dispose() {
    for (final c in [_apiBase, _apiKey, _imgBase, _imgKey, _fixBase]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final s = _s;
    if (s == null) return;
    s.apiBase =
        _apiBase.text.trim().isEmpty ? 'https://api.themoviedb.org' : _apiBase.text.trim();
    s.apiKey = _apiKey.text.trim();
    s.imageServerBase = _imgBase.text.trim().isEmpty
        ? 'https://image.tmdb.org/t/p'
        : _imgBase.text.trim();
    s.imageApiKey = _imgKey.text.trim();
    s.imageFixBase = _fixBase.text.trim();
    await s.save();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(title: const Text('自定义 TMDB API')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('自定义 TMDB API'),
                        subtitle: const Text(
                            '使用你填写的 API 地址和密钥获取影片信息，替代默认官方地址。'),
                        value: s.customApiEnabled,
                        onChanged: (v) {
                          s.customApiEnabled = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      _fieldRow(
                        label: 'API 地址',
                        ctl: _apiBase,
                        hint: 'https://api.themoviedb.org',
                        onSaved: (_) => _save(),
                      ),
                      const Divider(height: 1),
                      _fieldRow(
                        label: 'API Key',
                        ctl: _apiKey,
                        hint: '请输入 API Key',
                        obscure: true,
                        onSaved: (_) => _save(),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        title: const Center(child: Text('测试连接并保存')),
                        trailing: _testingApi
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : null,
                        onTap: _testingApi
                            ? null
                            : () async {
                                setState(() => _testingApi = true);
                                await _save();
                                final r = await Tmdb.testConnection();
                                if (mounted) {
                                  setState(() => _testingApi = false);
                                }
                                if (context.mounted) _toast(context, r);
                              },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('自定义 TMDB 图片服务器'),
                        subtitle: const Text(
                            '使用你填写的图片服务器加载 TMDB 海报、背景和人物图片，开启后优先于图片加载修复。'),
                        value: s.customImageEnabled,
                        onChanged: (v) {
                          s.customImageEnabled = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      _fieldRow(
                        label: '图片服务器地址',
                        ctl: _imgBase,
                        hint: 'https://image.tmdb.org/t/p',
                        onSaved: (_) => _save(),
                      ),
                      const Divider(height: 1),
                      _fieldRow(
                        label: 'API Key',
                        ctl: _imgKey,
                        hint: '请输入 API Key',
                        obscure: true,
                        onSaved: (_) => _save(),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        title: const Center(child: Text('测试连接并保存')),
                        trailing: _testingImg
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : null,
                        onTap: _testingImg
                            ? null
                            : () async {
                                setState(() => _testingImg = true);
                                await _save();
                                final r = await Tmdb.testImageConnection();
                                if (mounted) {
                                  setState(() => _testingImg = false);
                                }
                                if (context.mounted) _toast(context, r);
                              },
                      ),
                    ],
                  ),
                ),
                _sectionTitle(context, '刮削与图片修复'),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('启用 TMDB 刮削'),
                        subtitle: const Text('详情页自动补全海报、简介、评分、演员与剧照'),
                        value: s.enabled,
                        onChanged: (v) {
                          s.enabled = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        title: const Text('图片加载修复'),
                        subtitle: const Text(
                            '通过备用服务加载 TMDB 图片，海报/剧照加载不出来时开启'),
                        value: s.imageFix,
                        onChanged: (v) {
                          s.imageFix = v;
                          _save();
                        },
                      ),
                      if (s.imageFix) ...[
                        const Divider(height: 1),
                        _fieldRow(
                          label: '备用图片域名',
                          ctl: _fixBase,
                          hint: 'https://www.themoviedb.org/t/p',
                          onSaved: (_) => _save(),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'API Key 支持 v3 Key / v4 Token，只保存在本机。'
                  '没填 Key 时刮削不生效，可去 themoviedb.org 申请。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
    );
  }
}

// ---------------- 弹幕设置 ----------------

class DanmakuSettingsPage extends StatefulWidget {
  const DanmakuSettingsPage({super.key});

  @override
  State<DanmakuSettingsPage> createState() => _DanmakuSettingsPageState();
}

class _DanmakuSettingsPageState extends State<DanmakuSettingsPage> {
  DanmakuSettings? _s;
  final _block = TextEditingController();
  List<({String title, String fileName, int count})> _imported = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final v = await DanmakuSettings.load();
    final imported = await DanmakuLocal.listImported();
    if (!mounted) return;
    _block.text = v.blockKeywords;
    setState(() {
      _s = v;
      _imported = imported;
    });
  }

  @override
  void dispose() {
    _block.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final s = _s;
    if (s == null) return;
    s.blockKeywords = _block.text.trim();
    await s.save();
    if (mounted) setState(() {});
  }

  Future<void> _importLocal() async {
    try {
      final result = await FilePick.pick(
        type: FileType.custom,
        allowedExtensions: const ['xml', 'json', 'ass'],
      );
      final f = result?.files.firstOrNull;
      if (f == null || f.path == null) return;
      final content =
          utf8.decode(await File(f.path!).readAsBytes(), allowMalformed: true);
      if (!mounted) return;
      final stem = f.name.replaceAll(RegExp(r'\.(xml|json|ass)$'), '');
      final ctl = TextEditingController(text: stem);
      final title = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('绑定到哪部片'),
          content: TextField(
            controller: ctl,
            decoration: const InputDecoration(
              labelText: '影片标题（播放同名片时自动加载）',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
                child: const Text('导入')),
          ],
        ),
      );
      if (title == null || title.isEmpty) return;
      final n = await DanmakuLocal.importForTitle(title, f.name, content);
      if (!mounted) return;
      _toast(context,
          n > 0 ? '已导入 $n 条弹幕，播放「$title」时自动加载' : '解析失败：文件里没找到弹幕');
      await _load();
    } catch (e) {
      if (mounted) _toast(context, '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(title: const Text('弹幕设置')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                Card(
                  child: SwitchListTile(
                    title: const Text('启用弹幕'),
                    value: s.enabled,
                    onChanged: (v) {
                      s.enabled = v;
                      _save();
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 16, top: 8),
                  child: Text('关闭后不显示弹幕按钮并且不加载弹幕',
                      style: Theme.of(context).textTheme.bodySmall),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('弹幕搜索记录'),
                        value: s.searchRecord,
                        onChanged: (v) {
                          s.searchRecord = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        title: const Text('匹配弹幕携带年份'),
                        value: s.matchWithYear,
                        onChanged: (v) {
                          s.matchWithYear = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        title: const Text('画中画弹幕'),
                        subtitle: const Text('系统画中画小窗暂无法叠加弹幕层，开关预留'),
                        value: s.pipDanmaku,
                        onChanged: (v) {
                          s.pipDanmaku = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        title: const Text('查看弹幕搜索记录'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const _DanmakuRecordsPage()),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: ListTile(
                    title: const Text('弹幕 API'),
                    subtitle: Text(s.customApiEnabled && s.apis.isNotEmpty
                        ? '已添加 ${s.apis.length} 个 · '
                            '启用 ${s.apis.where((a) => a.enabled).length} 个'
                            '${s.mergeApis ? ' · 合并查询' : ' · 顺序尝试'}'
                        : '可添加多个，播放时自动识别加载'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => const _DanmakuApiPage()),
                      );
                      await _load();
                    },
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        title: const Text('中文简繁转换'),
                        trailing: DropdownButton<String>(
                          value: s.convertMode,
                          underline: const SizedBox.shrink(),
                          items: const [
                            DropdownMenuItem(
                                value: 'simplified', child: Text('转为简体中文')),
                            DropdownMenuItem(
                                value: 'traditional', child: Text('转为繁体中文')),
                            DropdownMenuItem(
                                value: 'none', child: Text('不转换')),
                          ],
                          onChanged: (v) {
                            if (v == null) return;
                            s.convertMode = v;
                            _save();
                          },
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        title: const Text('固定弹幕转浮动弹幕'),
                        value: s.fixedToScroll,
                        onChanged: (v) {
                          s.fixedToScroll = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        title: const Text('短视频不自动加载弹幕'),
                        subtitle: const Text('视频时长低于 10 分钟'),
                        value: s.skipShortVideo,
                        onChanged: (v) {
                          s.skipShortVideo = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        title: Text('恢复默认设置',
                            style: TextStyle(
                                color: Theme.of(context).colorScheme.primary)),
                        onTap: () async {
                          final ok = await confirmDelete(
                            context,
                            title: '恢复默认设置',
                            content:
                                '弹幕的全部设置（含自定义 API 与关键词屏蔽）将恢复默认，搜索记录与本地导入的弹幕不受影响。确定吗？',
                            confirmLabel: '恢复默认',
                          );
                          if (!ok) return;
                          await DanmakuSettings.resetDefaults();
                          await _load();
                          if (context.mounted) {
                            _toast(context, '弹幕设置已恢复默认');
                          }
                        },
                      ),
                    ],
                  ),
                ),
                _sectionTitle(context, '关键词屏蔽'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: TextField(
                      controller: _block,
                      minLines: 3,
                      maxLines: 6,
                      decoration: const InputDecoration(
                        border: InputBorder.none,
                        hintText: '如：广告,剧透',
                      ),
                      onChanged: (_) => _save(),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 16, top: 8),
                  child: Text('使用逗号“,”进行分割',
                      style: Theme.of(context).textTheme.bodySmall),
                ),
                _sectionTitle(context, '本地弹幕'),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.file_upload_outlined),
                        title: const Text('导入弹幕文件'),
                        subtitle: const Text('xml / json / ass，绑定标题后播放自动加载'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _importLocal,
                      ),
                      for (final it in _imported) ...[
                        const Divider(height: 1),
                        ListTile(
                          title: Text(it.title),
                          subtitle: Text('${it.fileName} · ${it.count} 条'),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () async {
                              final ok = await confirmDelete(
                                context,
                                title: '删除本地弹幕',
                                content:
                                    '删除「${it.title}」的本地弹幕（${it.count} 条）？',
                              );
                              if (!ok) return;
                              await DanmakuLocal.deleteImported(it.title);
                              await _load();
                            },
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                _sectionTitle(context, '关于弹幕'),
                const Card(
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: Text(
                      '弹幕 API 协议：\n'
                      '使用兼容弹弹 Play 协议的 API\n\n'
                      '弹幕加载方式：\n'
                      '1.通过本地文件管理器导入\n'
                      '2.自动加载同目录下同名弹幕文件\n'
                      '3.使用 Emby/Jellyfin 弹幕插件\n'
                      '4.通过此页面自定义弹幕 API',
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

class _DanmakuApiPage extends StatefulWidget {
  const _DanmakuApiPage();

  @override
  State<_DanmakuApiPage> createState() => _DanmakuApiPageState();
}

/// 弹幕 API 管理：可添加多条，每条单独启用/停用/测试/
/// 编辑/删除/排序；合并查询开时启用的并发查询合并去重，
/// 关时按顺序依次尝试；「单独使用」只启用这一条（切换）。
/// 设置好后播放时自动识别影片（片名+集数+年份/季严格
/// 匹配）并自动加载弹幕。
class _DanmakuApiPageState extends State<_DanmakuApiPage> {
  DanmakuSettings? _s;
  String? _testingId;

  @override
  void initState() {
    super.initState();
    DanmakuSettings.load().then((v) {
      if (mounted) setState(() => _s = v);
    });
  }

  Future<void> _save() async {
    final s = _s;
    if (s == null) return;
    await s.save();
    if (mounted) setState(() {});
  }

  Future<void> _addOrEdit([DanmakuApi? existing]) async {
    final s = _s;
    if (s == null) return;
    final nameCtl = TextEditingController(text: existing?.name ?? '');
    final baseCtl = TextEditingController(text: existing?.baseUrl ?? '');
    final keyCtl = TextEditingController(text: existing?.apiKey ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '添加弹幕 API' : '编辑弹幕 API'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: nameCtl,
              decoration: const InputDecoration(
                  labelText: '名称（可空，自动用域名）'),
            ),
            TextField(
              controller: baseCtl,
              autofocus: existing == null,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'API 地址',
                hintText: 'https://…（弹弹 Play 兼容接口）',
              ),
            ),
            TextField(
              controller: keyCtl,
              obscureText: true,
              decoration: const InputDecoration(
                  labelText: 'API Key（可选）'),
            ),
          ]),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(existing == null ? '添加' : '保存')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final base = DanmakuApi.normalizeBase(baseCtl.text);
    if (base.isEmpty || Uri.tryParse(base)?.host.isEmpty != false) {
      _toast(context, 'API 地址格式不对');
      return;
    }
    final dup = s.apis.any(
        (a) => a.base == base && a.id != existing?.id);
    if (dup) {
      _toast(context, '这个 API 地址已经添加过了');
      return;
    }
    final name = nameCtl.text.trim().isEmpty
        ? (Uri.tryParse(base)?.host ?? '弹幕 API')
        : nameCtl.text.trim();
    if (existing == null) {
      s.apis.add(DanmakuApi(
        id: 'api_${DateTime.now().millisecondsSinceEpoch}',
        name: name,
        baseUrl: base,
        apiKey: keyCtl.text.trim(),
      ));
      // 添加即启用自定义 API，播放时自动识别加载
      s.customApiEnabled = true;
      _toast(context, '已添加「$name」，播放时自动加载弹幕');
    } else {
      existing.name = name;
      existing.baseUrl = base;
      existing.apiKey = keyCtl.text.trim();
    }
    await _save();
  }

  Future<void> _test(DanmakuApi api) async {
    if (_testingId != null) return;
    setState(() => _testingId = api.id);
    await _save();
    final r = await DanmakuService.testConnection(api);
    if (mounted) setState(() => _testingId = null);
    if (mounted) _toast(context, '「${api.name}」$r');
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(
        title: const Text('弹幕 API'),
        actions: [
          IconButton(
            icon: const Icon(Icons.add),
            tooltip: '添加弹幕 API',
            onPressed: s == null ? null : () => _addOrEdit(),
          ),
        ],
      ),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                Card(
                  child: Column(children: [
                    SwitchListTile(
                      title: const Text('自定义弹幕 API'),
                      subtitle: const Text(
                          '用下面添加的弹弹 Play 兼容接口；关闭则只用默认地址。'
                          '设置好后播放时自动识别影片并加载弹幕（严格匹配，'
                          '不确定时不自动套用）。'),
                      value: s.customApiEnabled,
                      onChanged: (v) {
                        s.customApiEnabled = v;
                        _save();
                      },
                    ),
                    const Divider(height: 1),
                    SwitchListTile(
                      title: const Text('合并查询'),
                      subtitle: const Text(
                          '启用的 API 同时查询，弹幕合并去重；'
                          '关闭则按顺序依次尝试，前一条无结果才试下一条。'),
                      value: s.mergeApis,
                      onChanged: (v) {
                        s.mergeApis = v;
                        _save();
                      },
                    ),
                  ]),
                ),
                const SizedBox(height: 16),
                if (s.apis.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(children: [
                        const Text('还没有添加弹幕 API，当前使用默认地址。'
                            '可以添加多个，合并查询或单独切换使用。'),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: () => _addOrEdit(),
                          icon: const Icon(Icons.add),
                          label: const Text('添加弹幕 API'),
                        ),
                      ]),
                    ),
                  )
                else
                  for (var i = 0; i < s.apis.length; i++) ...[
                    Card(
                      child: Column(children: [
                        ListTile(
                          leading: Icon(
                            s.apis[i].enabled && s.customApiEnabled
                                ? Icons.subtitles
                                : Icons.subtitles_outlined,
                          ),
                          title: Text(s.apis[i].name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            '${s.apis[i].base}'
                            '${s.apis[i].apiKey.isEmpty ? '' : ' · 已填 Key'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Switch(
                            value: s.apis[i].enabled,
                            onChanged: (v) {
                              s.apis[i].enabled = v;
                              if (v) s.customApiEnabled = true;
                              _save();
                            },
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                          child: Wrap(spacing: 4, children: [
                            TextButton(
                              onPressed: () {
                                // 单独使用 = 切换到这一条
                                for (final a in s.apis) {
                                  a.enabled = a.id == s.apis[i].id;
                                }
                                s.customApiEnabled = true;
                                _save();
                                _toast(context,
                                    '已切换为单独使用「${s.apis[i].name}」');
                              },
                              child: const Text('单独使用'),
                            ),
                            TextButton(
                              onPressed: _testingId == null
                                  ? () => _test(s.apis[i])
                                  : null,
                              child: Text(_testingId == s.apis[i].id
                                  ? '测试中…'
                                  : '测试连接'),
                            ),
                            TextButton(
                              onPressed: () => _addOrEdit(s.apis[i]),
                              child: const Text('编辑'),
                            ),
                            if (i > 0)
                              TextButton(
                                onPressed: () {
                                  final a = s.apis.removeAt(i);
                                  s.apis.insert(i - 1, a);
                                  _save();
                                },
                                child: const Text('上移'),
                              ),
                            if (i < s.apis.length - 1)
                              TextButton(
                                onPressed: () {
                                  final a = s.apis.removeAt(i);
                                  s.apis.insert(i + 1, a);
                                  _save();
                                },
                                child: const Text('下移'),
                              ),
                            TextButton(
                              onPressed: () async {
                                final api = s.apis[i];
                                final ok = await confirmDelete(context,
                                    title: '删除弹幕 API',
                                    content: '删除「${api.name}」？');
                                if (!ok) return;
                                s.apis.removeWhere((a) => a.id == api.id);
                                await _save();
                              },
                              child: const Text('删除'),
                            ),
                          ]),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 8),
                  ],
                const SizedBox(height: 8),
                Text(
                  '弹弹play 官方接口通常需要 AppId 签名，无 Key 可能拉不到；'
                  '填自建的弹弹 Play 兼容服务地址即可，可添加多个。'
                  'Key 只存本机，不进备份。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
    );
  }
}

class _DanmakuRecordsPage extends StatefulWidget {
  const _DanmakuRecordsPage();

  @override
  State<_DanmakuRecordsPage> createState() => _DanmakuRecordsPageState();
}

class _DanmakuRecordsPageState extends State<_DanmakuRecordsPage> {
  List<Map<String, dynamic>> _records = const [];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    DanmakuService.searchRecords().then((v) {
      if (mounted) {
        setState(() {
          _records = v;
          _loaded = true;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('弹幕搜索记录'),
        actions: [
          if (_records.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: '清空记录',
              onPressed: () async {
                final ok = await confirmDelete(
                  context,
                  title: '清空弹幕搜索记录',
                  content: '全部 ${_records.length} 条弹幕搜索记录将删除，确定吗？',
                  confirmLabel: '清空',
                );
                if (!ok) return;
                await DanmakuService.clearSearchRecords();
                if (mounted) setState(() => _records = const []);
              },
            ),
        ],
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : _records.isEmpty
              ? const Center(child: Text('暂无记录'))
              : ListView(
                  padding: centeredPadding(context, bottom: 32),
                  children: [
                    Card(
                      child: Column(
                        children: [
                          for (var i = 0; i < _records.length; i++) ...[
                            if (i > 0) const Divider(height: 1),
                            ListTile(
                              title: Text(
                                  '${_records[i]['title'] ?? ''}'
                                  '${'${_records[i]['episode'] ?? ''}'.isEmpty ? '' : ' · ${_records[i]['episode']}'}'),
                              subtitle:
                                  Text('匹配：${_records[i]['matched'] ?? ''}'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
    );
  }
}
