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
                    title: const Text('自定义弹幕 API'),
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

class _DanmakuApiPageState extends State<_DanmakuApiPage> {
  DanmakuSettings? _s;
  final _base = TextEditingController();
  final _key = TextEditingController();
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    DanmakuSettings.load().then((v) {
      if (!mounted) return;
      _base.text = v.apiBase;
      _key.text = v.apiKey;
      setState(() => _s = v);
    });
  }

  @override
  void dispose() {
    _base.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final s = _s;
    if (s == null) return;
    s.apiBase = _base.text.trim().isEmpty
        ? 'https://api.dandanplay.net'
        : _base.text.trim();
    s.apiKey = _key.text.trim();
    await s.save();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    return Scaffold(
      appBar: AppBar(title: const Text('自定义弹幕 API')),
      body: s == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, bottom: 32),
              children: [
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('自定义弹幕 API'),
                        subtitle: const Text(
                            '使用你填写的弹弹 Play 兼容接口拉弹幕，关闭则用默认地址。'),
                        value: s.customApiEnabled,
                        onChanged: (v) {
                          s.customApiEnabled = v;
                          _save();
                        },
                      ),
                      const Divider(height: 1),
                      _fieldRow(
                        label: 'API 地址',
                        ctl: _base,
                        hint: 'https://api.dandanplay.net',
                        onSaved: (_) => _save(),
                      ),
                      const Divider(height: 1),
                      _fieldRow(
                        label: 'API Key',
                        ctl: _key,
                        hint: '请输入 API Key（可选）',
                        obscure: true,
                        onSaved: (_) => _save(),
                      ),
                      const Divider(height: 1),
                      ListTile(
                        title: const Center(child: Text('测试连接并保存')),
                        trailing: _testing
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : null,
                        onTap: _testing
                            ? null
                            : () async {
                                setState(() => _testing = true);
                                await _save();
                                final r =
                                    await DanmakuService.testConnection();
                                if (mounted) {
                                  setState(() => _testing = false);
                                }
                                if (context.mounted) _toast(context, r);
                              },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  '弹弹play 官方接口通常需要 AppId 签名，无 Key 可能拉不到；'
                  '填自建的弹弹 Play 兼容服务地址即可。',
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
