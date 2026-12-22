import 'dart:async';
import 'dart:io';
import '../services/cover_image.dart';

import 'package:flutter/material.dart';
import '../widgets/liquid_capsule.dart';
import '../widgets/responsive.dart';
import 'package:flutter_tts/flutter_tts.dart';

import '../services/ai_tts.dart';
import '../services/media_sources.dart';
import '../services/podcast_store.dart';
import '../services/store.dart';
import '../widgets/glass.dart';
import 'media_pages.dart';

/// 听书：继续听 / 我的书架（小说收藏+阅读历史）/ 听书源，
/// 朗读播放页（TTS）也在本文件。Legado 有声书源走音频播放器。

const _audioProgressKey = 'audiobook_progress';

Future<List<Map<String, dynamic>>> _loadAudioProgress() =>
    Store.loadJsonList(_audioProgressKey);

Future<void> _saveAudioProgress(Map<String, dynamic> entry) async {
  if (await Store.loadIncognito()) return;
  final list = await _loadAudioProgress()
    ..removeWhere((e) => e['key'] == entry['key'])
    ..insert(0, entry);
  await Store.saveJsonList(_audioProgressKey, list.take(20).toList());
}

/// 应用声音列表选的系统声音；没选时显式应用系统默认声音
/// （原生引擎是单例，之前设过的自定义声音不会自动清掉）。
Future<void> _applySystemVoice(FlutterTts tts) async {
  final voice = await AiTtsStore.loadSystemVoice();
  try {
    if (voice != null) {
      await tts.setVoice({'name': voice.name, 'locale': voice.locale});
      return;
    }
    final def = await tts.getDefaultVoice;
    if (def is Map && '${def['name'] ?? ''}'.isNotEmpty) {
      await tts.setVoice({
        'name': '${def['name']}',
        'locale': '${def['locale'] ?? ''}',
      });
    }
  } catch (_) {}
}

Widget _bookCover(String url, {double width = 54, double height = 72}) {
  if (url.isEmpty) {
    return Container(
      width: width,
      height: height,
      color: const Color(0xFF2A2A2E),
      child: const Icon(Icons.book, color: Colors.white38),
    );
  }
  return CoverImage(
    url: url,
    width: width,
    height: height,
    fit: BoxFit.cover,
    cacheWidth: 360,
    placeholder: Container(
      width: width,
      height: height,
      color: const Color(0xFF2A2A2E),
      child: const Icon(Icons.broken_image_outlined, color: Colors.white38),
    ),
  );
}

/// 听书主页（更多 → 听书 / 点播源点听书源）：独立听书页，
/// 继续听 / 我的书架 / 听书源，不经小说页。
class AudiobookPage extends StatefulWidget {
  /// 从点播源点某个听书源进来时带上，该源展开的插件排最前。
  final MediaSourceEntry? initialEntry;
  const AudiobookPage({super.key, this.initialEntry});

  @override
  State<AudiobookPage> createState() => _AudiobookPageState();
}

class _AudiobookPageState extends State<AudiobookPage> {
  bool _loading = true;
  Map<String, dynamic>? _continue;
  List<Map<String, dynamic>> _shelf = [];
  List<MediaPlugin> _plugins = [];
  List<MediaSourceEntry> _entries = [];
  final List<String> _pluginOrigins = [];
  List<MediaSourceEntry> _pluginEntries = [];

  /// 音乐>播客节目（OPML 分流/单播客源展开），与听书源分开列，
  /// 每节目可关闭（变暗、不刷新、不进新单集，保留已有单集）。
  List<MediaPlugin> _podcasts = [];
  List<MediaSourceEntry> _podcastEntries = [];
  Set<String> _closedPodcasts = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final prog = await _loadAudioProgress();
      _continue = prog.isEmpty ? null : prog.first;
      // 书架：小说收藏 + 阅读历史，按书去重（收藏在前）
      final favs = (await Store.loadJsonList('media_favorites'))
          .where((e) => e['kind'] == 'novel' || e['kind'] == 'audiobook')
          .toList();
      final hist = (await Store.loadJsonList('media_read_progress'))
          .where((e) => e['kind'] == 'novel' || e['kind'] == 'audiobook')
          .toList();
      final seen = <String>{};
      _shelf = [
        for (final e in [...favs, ...hist])
          if (e['plugin'] is Map && seen.add('${e['key']}')) e
      ];
      // 听书源 = audiobook 条目（ctts 插件）+ novel 条目（Legado
      // 文本源走 TTS、有声源走音频），按 origin 去重。
      final audioEntries = await MediaSources.load(MediaKind.audiobook);
      final novelEntries = await MediaSources.load(MediaKind.novel);
      final seenOrigins = <String>{};
      _entries = [
        for (final e in [...audioEntries, ...novelEntries])
          if (seenOrigins.add(e.origin)) e
      ];
      _plugins = [];
      _pluginOrigins.clear();
      _pluginEntries = [];
      for (final e in _entries.where((e) => e.enabled)) {
        try {
          final expanded = await MediaSources.expand(e);
          _plugins.addAll(expanded);
          _pluginOrigins.addAll(List.filled(expanded.length, e.origin));
          _pluginEntries.addAll(List.filled(expanded.length, e));
        } catch (_) {}
      }
      // 点播源点进来的那个源排最前，方便直接点开。
      final initialOrigin = widget.initialEntry?.origin;
      if (initialOrigin != null && _plugins.length > 1) {
        final order = List.generate(_plugins.length, (i) => i)
          ..sort((a, b) {
            final aHit = _pluginOrigins[a] == initialOrigin ? 0 : 1;
            final bHit = _pluginOrigins[b] == initialOrigin ? 0 : 1;
            return aHit != bHit ? aHit - bHit : a - b;
          });
        _plugins = [for (final i in order) _plugins[i]];
        _pluginEntries = [for (final i in order) _pluginEntries[i]];
      }
      // 音乐>播客：OPML 条目展开成节目、单播客源一个节目。
      _closedPodcasts = await PodcastStore.loadClosed();
      final musicEntries = await MediaSources.load(MediaKind.music);
      _podcasts = [];
      _podcastEntries = [];
      for (final e in musicEntries.where((e) =>
          e.enabled && (e.format == 'podcast' || e.format == 'opml'))) {
        try {
          final expanded = await MediaSources.expand(e);
          _podcasts.addAll(expanded);
          _podcastEntries.addAll(List.filled(expanded.length, e));
        } catch (_) {}
      }
    } catch (_) {}
    if (mounted) setState(() => _loading = false);
  }

  void _openContinue() {
    final e = _continue;
    if (e == null || e['plugin'] is! Map) return;
    final plugin =
        MediaPlugin.fromJson((e['plugin'] as Map).cast<String, dynamic>());
    final chapters = ((e['chapters'] as List?) ?? [])
        .whereType<Map>()
        .map((c) => MediaChapter(id: '${c['id']}', name: '${c['name']}'))
        .toList();
    if (chapters.isEmpty) {
      _openBook(e);
      return;
    }
    var index = chapters.indexWhere((c) => c.id == '${e['chapterId']}');
    if (index < 0) index = 0;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => plugin.audio
            ? MusicPlayerPage(
                plugin: plugin,
                tracks: [
                  for (final c in chapters)
                    {
                      'id': c.id,
                      'bookId': '${e['itemId']}',
                      'title': c.name,
                      'artist': '${e['title']}',
                      'cover': '${e['cover'] ?? ''}',
                    }
                ],
                index: index,
              )
            : TtsPlayerPage(
                plugin: plugin,
                itemId: '${e['itemId']}',
                title: '${e['title']}',
                cover: '${e['cover'] ?? ''}',
                chapters: chapters,
                index: index,
                initialChunk: (e['chunkIndex'] as num?)?.toInt() ?? 0,
              ),
      ),
    ).then((_) => _load());
  }

  void _openBook(Map<String, dynamic> e) {
    if (e['plugin'] is! Map) return;
    final plugin =
        MediaPlugin.fromJson((e['plugin'] as Map).cast<String, dynamic>());
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MediaDetailPage(
          kind: plugin.format == 'ctts'
              ? MediaKind.audiobook
              : MediaKind.novel,
          plugin: plugin,
          item: MediaItem(
            id: '${e['itemId']}',
            title: '${e['title']}',
            cover: '${e['cover'] ?? ''}',
          ),
          audiobook: true,
        ),
      ),
    ).then((_) => _load());
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  /// 关闭/开启一个播客节目。关闭前先确保已有单集快照在
  /// （没快照就拉一次保存），关闭后不刷新、不进新单集，
  /// 已有单集与播放进度保留；开启后恢复刷新。
  Future<void> _togglePodcast(MediaPlugin plugin, bool open) async {
    if (!open) {
      final snap = await PodcastStore.loadSnapshot(plugin.manifestUrl);
      if (snap == null || snap.episodes.isEmpty) {
        _toast('正在保存「${plugin.name}」已有单集…');
        var saved = false;
        try {
          // detail 拉取会顺手写快照（节目尚未关闭）
          final d =
              await IdjMedia(plugin).detail(plugin.manifestUrl);
          saved = d.chapters.isNotEmpty;
        } catch (_) {}
        if (!saved && mounted) {
          final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('关闭节目'),
              content: Text(
                  '「${plugin.name}」暂时拉不到单集，关闭后将没有已有单集可听，仍要关闭吗？'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('仍要关闭')),
              ],
            ),
          );
          if (ok != true) return;
        }
      }
    }
    await PodcastStore.setClosed(plugin.manifestUrl, !open);
    MediaSources.invalidateCaches();
    IdjMedia.clearResultCache();
    _toast(open
        ? '已开启「${plugin.name}」，将恢复刷新新单集'
        : '已关闭「${plugin.name}」：不刷新、不进新单集，已有单集保留');
    await _load();
  }

  /// 播客节目行：关闭时变暗，右侧开关控制关闭/开启。
  Widget _podcastTile(
      MediaPlugin p, MediaSourceEntry entry, MediaKind kind) {
    final closed = _closedPodcasts.contains(p.manifestUrl);
    final cs = Theme.of(context).colorScheme;
    return Opacity(
      opacity: closed ? 0.45 : 1,
      child: ListTile(
        leading: const Icon(Icons.podcasts),
        title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          closed
              ? '已关闭 · 不刷新 · 已有单集保留'
              : (p.description.isEmpty ? '播客' : p.description),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        trailing: Switch(
          value: !closed,
          onChanged: (v) => _togglePodcast(p, v),
        ),
        onTap: () => Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => MediaHomePage(
              kind: kind,
              audiobook: kind == MediaKind.audiobook,
              initialPlugin: p,
              onlyEntry: entry,
            ),
          ),
        ).then((_) => _load()),
      ),
    );
  }

  Widget _sectionTitle(String title, {Widget? trailing}) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 16, 10),
        child: Row(
          children: [
            Text(title,
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
            const Spacer(),
            if (trailing != null) trailing,
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('听书'),
        actions: [
          IconButton(
            icon: const Icon(Icons.record_voice_over_outlined),
            tooltip: '朗读声音（系统 TTS / AI 语音）',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const VoiceSettingsPage()),
            ),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                padding: centeredPadding(context, top: 0, bottom: 32),
                children: [
                  if (_continue != null) ...[
                    _sectionTitle('继续听'),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Card(
                        child: ListTile(
                          contentPadding: const EdgeInsets.all(12),
                          leading: ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: _bookCover('${_continue!['cover'] ?? ''}'),
                          ),
                          title: Text('${_continue!['title']}',
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                            '${_continue!['chapterName'] ?? ''} · 第 ${((_continue!['chunkIndex'] as num?)?.toInt() ?? 0) + 1} 段',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                          trailing: const Icon(Icons.play_circle_filled,
                              size: 40, color: Colors.tealAccent),
                          onTap: _openContinue,
                        ),
                      ),
                    ),
                  ],
                  _sectionTitle('我的书架'),
                  if (_shelf.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text('小说收藏和读过的书会出现在这里',
                          style: TextStyle(color: cs.onSurfaceVariant)),
                    ),
                  for (final e in _shelf)
                    ListTile(
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: _bookCover('${e['cover'] ?? ''}',
                            width: 42, height: 56),
                      ),
                      title: Text('${e['title']}',
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        '${e['chapterName'] ?? e['pluginName'] ?? ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                      trailing: const Icon(Icons.headphones_outlined),
                      onTap: () => _openBook(e),
                    ),
                  if (_podcasts.isNotEmpty) ...[
                    _sectionTitle('播客'),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                      child: Text('音乐 > 播客节目，开关关闭后变暗、不刷新、不进新单集，已有单集保留',
                          style: TextStyle(
                              color: cs.onSurfaceVariant, fontSize: 13)),
                    ),
                    for (var i = 0; i < _podcasts.length; i++)
                      _podcastTile(
                          _podcasts[i], _podcastEntries[i], MediaKind.music),
                  ],
                  _sectionTitle('听书源',
                      trailing: TextButton.icon(
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('添加'),
                        onPressed: () async {
                          if (await addMediaSource(
                              context, MediaKind.novel)) {
                            await _load();
                          }
                        },
                      )),
                  if (_plugins.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(
                          _entries.isEmpty
                              ? '还没有听书源，点右上角添加（听书插件 zip / Legado 书源）'
                              : '已保存 ${_entries.length} 个源，但没有可用的',
                          style: TextStyle(color: cs.onSurfaceVariant)),
                    ),
                  for (var i = 0; i < _plugins.length; i++)
                    if (_plugins[i].format == 'podcast' &&
                        i < _pluginEntries.length)
                      // 存量听书名下的播客节目同样可关闭
                      _podcastTile(_plugins[i], _pluginEntries[i],
                          MediaKind.audiobook)
                    else
                      ListTile(
                        leading: Icon(_plugins[i].audio
                            ? Icons.podcasts
                            : Icons.menu_book_outlined),
                        title: Text(_plugins[i].name,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                          _plugins[i].audio
                              ? '有声书源 · 章节音频播放'
                              : '小说源 · TTS 朗读',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => MediaHomePage(
                              kind: _plugins[i].format == 'ctts'
                                  ? MediaKind.audiobook
                                  : MediaKind.novel,
                              audiobook: true,
                              initialPlugin: _plugins[i],
                            ),
                          ),
                        ).then((_) => _load()),
                      ),
                ],
              ),
            ),
    );
  }
}

/// 朗读声音设置：系统 TTS（可选系统声音）/ AI 语音
/// （MiMo / 豆包 / OpenAI / 自定义 OpenAI 兼容，配置与
/// 密钥只存本机，测试语音真发请求播放）。
class VoiceSettingsPage extends StatefulWidget {
  const VoiceSettingsPage({super.key});

  @override
  State<VoiceSettingsPage> createState() => _VoiceSettingsPageState();
}

class _VoiceSettingsPageState extends State<VoiceSettingsPage> {
  final FlutterTts _tts = FlutterTts();
  final AiTtsPlayer _aiPlayer = AiTtsPlayer();
  final _baseCtl = TextEditingController();
  final _modelCtl = TextEditingController();
  final _voiceCtl = TextEditingController();
  final _keyCtl = TextEditingController();

  bool _loading = true;
  bool _testing = false;
  bool _showKey = false;
  String _engine = aiTtsEngineSystem;
  String _providerId = aiTtsProviders.first.id;
  String? _status;
  List<({String name, String locale})> _systemVoices = [];
  ({String name, String locale})? _selectedVoice;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _tts.stop();
    _aiPlayer.stop();
    _baseCtl.dispose();
    _modelCtl.dispose();
    _voiceCtl.dispose();
    _keyCtl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    _engine = await AiTtsStore.loadEngine();
    _providerId = await AiTtsStore.loadProviderId();
    _selectedVoice = await AiTtsStore.loadSystemVoice();
    await _loadConfigIntoFields(_providerId);
    try {
      final raw = await _tts.getVoices;
      final voices = <({String name, String locale})>[];
      if (raw is List) {
        for (final v in raw) {
          if (v is Map) {
            final name = '${v['name'] ?? ''}'.trim();
            final locale = '${v['locale'] ?? ''}'.trim();
            if (name.isNotEmpty) voices.add((name: name, locale: locale));
          }
        }
      }
      // 中文声音优先展示；没有中文声音时展示全部。
      final zh = voices
          .where((v) =>
              v.locale.toLowerCase().startsWith('zh') ||
              v.locale.toLowerCase().contains('cn') ||
              v.locale.toLowerCase().contains('tw') ||
              v.locale.toLowerCase().contains('hk'))
          .toList();
      _systemVoices = zh.isNotEmpty ? zh : voices;
    } catch (_) {
      _systemVoices = [];
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _loadConfigIntoFields(String providerId) async {
    final cfg = await AiTtsStore.loadConfig(providerId);
    _baseCtl.text = cfg.baseUrl;
    _modelCtl.text = cfg.model;
    _voiceCtl.text = cfg.voice;
    _keyCtl.text = cfg.apiKey;
  }

  AiTtsConfig _configFromFields() => AiTtsConfig(
        providerId: _providerId,
        baseUrl: _baseCtl.text.trim(),
        model: _modelCtl.text.trim(),
        voice: _voiceCtl.text.trim(),
        apiKey: _keyCtl.text.trim(),
      );

  Future<void> _saveAiConfig({bool toast = true}) async {
    await AiTtsStore.saveProviderId(_providerId);
    await AiTtsStore.saveConfig(_configFromFields());
    if (toast && mounted) {
      setState(() => _status = 'AI 语音配置已保存（仅本机）');
    }
  }

  Future<void> _switchProvider(String id) async {
    if (id == _providerId) return;
    await _saveAiConfig(toast: false); // 先存当前服务商的填写
    _providerId = id;
    await AiTtsStore.saveProviderId(id);
    await _loadConfigIntoFields(id);
    if (mounted) setState(() => _status = null);
  }

  Future<void> _testSystemVoice() async {
    if (_testing) return;
    setState(() {
      _testing = true;
      _status = '正在用系统声音测试…';
    });
    try {
      await _tts.stop();
      await _tts.setLanguage('zh-CN');
      await _tts.awaitSpeakCompletion(true);
      await _applySystemVoice(_tts);
      await _tts.speak('你好，这是系统语音测试。');
      if (mounted) setState(() => _status = '系统声音测试完成');
    } catch (e) {
      if (mounted) setState(() => _status = '系统声音测试失败：$e');
    }
    if (mounted) setState(() => _testing = false);
  }

  Future<void> _testAiVoice() async {
    if (_testing) return;
    await _saveAiConfig(toast: false);
    final cfg = _configFromFields();
    if (!cfg.isComplete) {
      setState(() => _status = '请先填完整：缺${cfg.missing}');
      return;
    }
    setState(() {
      _testing = true;
      _status = '正在请求 ${cfg.provider.label} 合成测试语音…';
    });
    try {
      final file = await AiTts.synthesizeToFile(
          cfg, '你好，这是 AI 语音测试，听起来怎么样？');
      if (!mounted) return;
      setState(() => _status = '合成成功，正在播放…');
      await _aiPlayer.playFile(file);
      if (mounted) setState(() => _status = 'AI 语音测试成功');
    } catch (e) {
      if (mounted) {
        setState(() => _status =
            'AI 语音测试失败：${'$e'.replaceFirst('Exception: ', '')}');
      }
    }
    if (mounted) setState(() => _testing = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final provider = aiTtsProviderById(_providerId);
    return Scaffold(
      appBar: AppBar(title: const Text('朗读声音')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: centeredPadding(context, maxWidth: 640, bottom: 32),
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
                  child: Text('声音列表',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                ),
                RadioListTile<String>(
                  value: aiTtsEngineSystem,
                  groupValue: _engine,
                  title: const Text('系统 TTS'),
                  subtitle: Text(_selectedVoice == null
                      ? '系统默认声音'
                      : '${_selectedVoice!.name} · ${_selectedVoice!.locale}'),
                  onChanged: (v) async {
                    if (v == null) return;
                    setState(() => _engine = v);
                    await AiTtsStore.saveEngine(v);
                  },
                ),
                RadioListTile<String>(
                  value: aiTtsEngineAi,
                  groupValue: _engine,
                  title: const Text('AI 语音'),
                  subtitle: Text(
                      '${provider.label}${_modelCtl.text.trim().isEmpty ? '' : ' · ${_modelCtl.text.trim()}'}${_voiceCtl.text.trim().isEmpty ? '' : ' · ${_voiceCtl.text.trim()}'}'),
                  onChanged: (v) async {
                    if (v == null) return;
                    setState(() => _engine = v);
                    await AiTtsStore.saveEngine(v);
                  },
                ),
                const Divider(),
                if (_engine == aiTtsEngineSystem) ...[
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Text('系统声音',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                  RadioListTile<String>(
                    value: '',
                    groupValue: _selectedVoice?.name ?? '',
                    title: const Text('系统默认'),
                    onChanged: (_) async {
                      setState(() => _selectedVoice = null);
                      await AiTtsStore.saveSystemVoice('', '');
                    },
                  ),
                  if (_systemVoices.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text('没有读到系统声音列表，使用系统默认声音朗读',
                          style: TextStyle(color: cs.onSurfaceVariant)),
                    ),
                  for (final v in _systemVoices)
                    RadioListTile<String>(
                      value: v.name,
                      groupValue: _selectedVoice?.name ?? '',
                      title: Text(v.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: v.locale.isEmpty ? null : Text(v.locale),
                      onChanged: (_) async {
                        setState(() => _selectedVoice = v);
                        await AiTtsStore.saveSystemVoice(v.name, v.locale);
                      },
                    ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: FilledButton.icon(
                      onPressed: _testing ? null : _testSystemVoice,
                      icon: const Icon(Icons.play_arrow),
                      label: const Text('测试语音'),
                    ),
                  ),
                ] else ...[
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: Text('AI 语音配置',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        LiquidChipRow(
                          labels: [
                            for (final p in aiTtsProviders) p.label
                          ],
                          selectedIndex: aiTtsProviders
                              .indexWhere((p) => p.id == _providerId),
                          padding: EdgeInsets.zero,
                          onTap: (i) =>
                              _switchProvider(aiTtsProviders[i].id),
                        ),
                      ],
                    ),
                  ),
                  if (provider.note.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                      child: Text(provider.note,
                          style: TextStyle(
                              color: cs.onSurfaceVariant, fontSize: 13)),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                    child: Column(
                      children: [
                        TextField(
                          controller: _baseCtl,
                          decoration: const InputDecoration(
                            labelText: '接口地址',
                            hintText: 'https://api.openai.com/v1',
                            border: OutlineInputBorder(),
                          ),
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _modelCtl,
                          decoration: const InputDecoration(
                            labelText: '模型',
                            border: OutlineInputBorder(),
                          ),
                          autocorrect: false,
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _voiceCtl,
                          decoration: const InputDecoration(
                            labelText: '音色',
                            border: OutlineInputBorder(),
                          ),
                          autocorrect: false,
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _keyCtl,
                          decoration: InputDecoration(
                            labelText: 'API 密钥（仅存本机，不同步）',
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              icon: Icon(_showKey
                                  ? Icons.visibility_off_outlined
                                  : Icons.visibility_outlined),
                              tooltip: _showKey ? '隐藏密钥' : '显示密钥',
                              onPressed: () =>
                                  setState(() => _showKey = !_showKey),
                            ),
                          ),
                          obscureText: !_showKey,
                          autocorrect: false,
                          enableSuggestions: false,
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                    child: Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () => _saveAiConfig(),
                            child: const Text('保存配置'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _testing ? null : _testAiVoice,
                            icon: _testing
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2))
                                : const Icon(Icons.play_arrow),
                            label: const Text('测试语音'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (_status != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                    child: Text(_status!,
                        style: TextStyle(color: cs.onSurfaceVariant)),
                  ),
              ],
            ),
    );
  }
}

/// TTS 朗读播放页：当前段落高亮、语速、自动下一章、进度保存。
/// 声音可选系统 TTS / AI 语音（逐段合成播放，失败回退系统）。
class TtsPlayerPage extends StatefulWidget {
  final MediaPlugin plugin;
  final String itemId;
  final String title;
  final String cover;
  final List<MediaChapter> chapters;
  final int index;
  final int initialChunk;

  /// 离线段落（非空时不走源，仅当前章）。
  final List<String>? localParagraphs;

  const TtsPlayerPage({
    super.key,
    required this.plugin,
    required this.itemId,
    required this.title,
    required this.cover,
    required this.chapters,
    required this.index,
    this.initialChunk = 0,
    this.localParagraphs,
  });

  @override
  State<TtsPlayerPage> createState() => _TtsPlayerPageState();
}

class _TtsPlayerPageState extends State<TtsPlayerPage> {
  final FlutterTts _tts = FlutterTts();
  final AiTtsPlayer _aiPlayer = AiTtsPlayer();
  late int _index = widget.index;
  List<String> _paragraphs = [];
  List<({int para, String text})> _chunks = [];
  int _pos = 0;
  bool _loading = true;
  bool _playing = false;
  bool _ttsReady = false;
  String? _error;
  double _rate = 1.0;
  int _gen = 0;
  final _scrollCtl = ScrollController();
  final Map<int, GlobalKey> _paraKeys = {};

  /// 朗读引擎：system / ai；AI 配置与逐段合成预取。
  String _engine = aiTtsEngineSystem;
  AiTtsConfig? _aiCfg;
  bool _aiFailed = false;
  bool _aiBusy = false;
  final Map<int, Future<File>> _aiPrefetch = {};

  MediaChapter get _chapter => widget.chapters[_index];

  @override
  void initState() {
    super.initState();
    Store.loadTtsRate().then((r) {
      if (mounted && [0.8, 1.0, 1.2, 1.5].contains(r)) {
        setState(() => _rate = r);
      }
    });
    _loadVoiceChoice().then((_) {
      if (mounted) {
        _loadChapter(autoplay: true, initialChunk: widget.initialChunk);
      }
    });
  }

  Future<void> _loadVoiceChoice() async {
    _engine = await AiTtsStore.loadEngine();
    _aiCfg = await AiTtsStore.loadCurrentConfig();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _gen++;
    _tts.stop();
    _aiPlayer.stop();
    _saveProgress();
    _scrollCtl.dispose();
    super.dispose();
  }

  Future<void> _initTts() async {
    if (_ttsReady) return;
    await _tts.setLanguage('zh-CN');
    await _tts.awaitSpeakCompletion(true);
    // 声音列表里选的系统声音（没选显式应用系统默认）
    await _applySystemVoice(_tts);
    if (Platform.isIOS) {
      // 后台/锁屏朗读：playback 类别（另需 Info.plist UIBackgroundModes audio）
      await _tts.setSharedInstance(true);
      await _tts.setIosAudioCategory(
        IosTextToSpeechAudioCategory.playback,
        [
          IosTextToSpeechAudioCategoryOptions.allowBluetooth,
          IosTextToSpeechAudioCategoryOptions.allowBluetoothA2DP,
        ],
        IosTextToSpeechAudioMode.defaultMode,
      );
    }
    _ttsReady = true;
  }

  /// 段落按句切分（长句再切），每段保留所属段落下标供高亮。
  List<({int para, String text})> _splitChunks() {
    final chunks = <({int para, String text})>[];
    if (_chapter.name.trim().isNotEmpty) {
      chunks.add((para: -1, text: _chapter.name.trim()));
    }
    for (var i = 0; i < _paragraphs.length; i++) {
      final sentences = _paragraphs[i]
          .split(RegExp(r'(?<=[。！？；…])'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty);
      for (final sent in sentences) {
        var rest = sent;
        while (rest.length > 120) {
          var cut = rest.lastIndexOf(RegExp(r'[，、：]'), 120);
          if (cut < 40) cut = 120;
          chunks.add((para: i, text: rest.substring(0, cut + 1).trim()));
          rest = rest.substring(cut + 1).trim();
        }
        if (rest.isNotEmpty) chunks.add((para: i, text: rest));
      }
    }
    return chunks.where((c) => c.text.isNotEmpty).toList();
  }

  Future<bool> _loadChapter(
      {bool autoplay = false, int initialChunk = 0}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (widget.localParagraphs != null && _index == widget.index) {
        _paragraphs = widget.localParagraphs!;
      } else {
        final c =
            await IdjMedia(widget.plugin).content(widget.itemId, _chapter.id);
        _paragraphs = c.paragraphs;
      }
      if (_paragraphs.isEmpty) throw Exception('本章没有可朗读的正文');
      _chunks = _splitChunks();
      _pos = initialChunk.clamp(0, _chunks.length - 1);
      _paraKeys.clear();
      _aiPrefetch.clear();
    } catch (e) {
      _error = '$e';
    }
    if (mounted) setState(() => _loading = false);
    if (_error == null && autoplay) await _play();
    return _error == null;
  }

  Future<void> _saveProgress() async {
    if (_chunks.isEmpty) return;
    await _saveAudioProgress({
      'key': 'novel|${widget.plugin.manifestUrl}|${widget.itemId}',
      'itemId': widget.itemId,
      'title': widget.title,
      'cover': widget.cover,
      'chapterId': _chapter.id,
      'chapterName': _chapter.name,
      'chunkIndex': _pos,
      'pluginName': widget.plugin.name,
      'plugin': widget.plugin.toJson(),
      'chapters': [
        for (final c in widget.chapters) {'id': c.id, 'name': c.name}
      ],
      'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _scrollToCurrent() {
    if (_pos >= _chunks.length) return;
    final para = _chunks[_pos].para;
    final key = _paraKeys[para];
    final ctx = key?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx,
          alignment: 0.3, duration: const Duration(milliseconds: 300));
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  /// 第 i 段 AI 合成（预取缓存：播当前段时下一段已在合成，
  /// 段间停顿只剩播放切换）。失败的 Future 挂空处理防
  /// 未等待时报 unhandled，真正 await 时仍抛给朗读循环。
  Future<File> _aiFileFor(int i) {
    return _aiPrefetch.putIfAbsent(i, () {
      final cfg = _aiCfg;
      final Future<File> future = cfg == null
          ? Future.error(Exception('AI 语音未配置'))
          : AiTts.synthesizeToFile(cfg, _chunks[i].text, speed: _rate);
      unawaited(future.catchError((_) => File('')));
      return future;
    });
  }

  Future<void> _stopSpeech() async {
    await _aiPlayer.stop();
    await _tts.stop();
  }

  Future<void> _play() async {
    if (_chunks.isEmpty) return;
    await _initTts();
    final gen = ++_gen;
    // flutter_tts 语速 0~1，0.5 为正常；档位 0.8/1.0/1.2/1.5 映射过去
    await _tts.setSpeechRate((_rate * 0.5).clamp(0.1, 1.0));
    if (mounted) setState(() => _playing = true);
    var lastPara = -2;
    while (_pos < _chunks.length) {
      if (gen != _gen || !mounted) return;
      if (mounted) setState(() {});
      if (_chunks[_pos].para != lastPara) {
        lastPara = _chunks[_pos].para;
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _scrollToCurrent());
      }
      final text = _chunks[_pos].text;
      if (_engine == aiTtsEngineAi && !_aiFailed) {
        // AI 语音：逐段合成播放；失败回退系统 TTS 并提示，
        // 本页不再逐段重试 AI（改配置后重进/换声音再试）。
        try {
          if (mounted) setState(() => _aiBusy = true);
          final file = await _aiFileFor(_pos);
          if (gen != _gen || !mounted) return;
          if (mounted) setState(() => _aiBusy = false);
          if (_pos + 1 < _chunks.length) {
            unawaited(_aiFileFor(_pos + 1).catchError((_) => File('')));
          }
          await _aiPlayer.playFile(file);
        } catch (e) {
          if (gen != _gen || !mounted) return;
          _aiFailed = true;
          if (mounted) setState(() => _aiBusy = false);
          _toast(
              'AI 语音失败，已回退系统 TTS：${'$e'.replaceFirst('Exception: ', '')}');
          await _tts.speak(text);
        }
      } else {
        await _tts.speak(text);
      }
      if (gen != _gen || !mounted) return;
      _pos++;
      if (_pos % 5 == 0) _saveProgress();
    }
    _saveProgress();
    // 读完自动下一章
    if (_index < widget.chapters.length - 1) {
      _index++;
      await _loadChapter(autoplay: true);
    } else if (mounted) {
      setState(() => _playing = false);
    }
  }

  Future<void> _pause() async {
    _gen++;
    await _stopSpeech();
    _saveProgress();
    if (mounted) {
      setState(() {
        _playing = false;
        _aiBusy = false;
      });
    }
  }

  Future<void> _cycleRate() async {
    const rates = [0.8, 1.0, 1.2, 1.5];
    final next = rates[(rates.indexOf(_rate) + 1) % rates.length];
    setState(() => _rate = next);
    await Store.saveTtsRate(next);
    _aiPrefetch.clear(); // AI 语速变了，预取作废重合成
    if (_playing) {
      _gen++;
      await _stopSpeech();
      await _play();
    }
  }

  Future<void> _gotoChapter(int i) async {
    if (i < 0 || i >= widget.chapters.length) return;
    final wasPlaying = _playing;
    _gen++;
    await _stopSpeech();
    _index = i;
    await _loadChapter(autoplay: wasPlaying);
  }

  /// 打开声音列表（系统 TTS / AI 语音）：先暂停，回来按
  /// 新选择继续（点播放），AI 失败标记重置可重试。
  Future<void> _openVoiceSettings() async {
    if (_playing) await _pause();
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const VoiceSettingsPage()),
    );
    _aiFailed = false;
    _aiPrefetch.clear();
    _ttsReady = false; // 系统声音可能换了，下次播放重新应用
    await _loadVoiceChoice();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final currentPara =
        _pos < _chunks.length ? _chunks[_pos].para : -1;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: const Icon(Icons.record_voice_over_outlined),
            tooltip: '声音（系统 TTS / AI 语音）',
            onPressed: _openVoiceSettings,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('加载失败：$_error',
                        style: const TextStyle(color: Colors.orangeAccent)),
                  ),
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                      child: Row(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: _bookCover(widget.cover,
                                width: 48, height: 64),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(_chapter.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.w600)),
                                const SizedBox(height: 4),
                                Text(
                                    '第 ${_pos + 1} / ${_chunks.length} 段 · ${_index + 1} / ${widget.chapters.length} 章 · ${_engine == aiTtsEngineAi ? (_aiFailed ? 'AI 语音失败 · 系统 TTS' : 'AI 语音') : '系统 TTS'}${_aiBusy ? ' · 合成中…' : ''}',
                                    style:
                                        TextStyle(color: cs.onSurfaceVariant)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: LinearProgressIndicator(
                        value: _chunks.isEmpty
                            ? 0
                            : (_pos / _chunks.length).clamp(0.0, 1.0),
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        controller: _scrollCtl,
                        padding: centeredPadding(context, maxWidth: 760, bottom: 24),
                        itemCount: _paragraphs.length,
                        itemBuilder: (ctx, i) {
                          final key = _paraKeys.putIfAbsent(i, GlobalKey.new);
                          final active = i == currentPara;
                          return Container(
                            key: key,
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: active
                                  ? cs.primaryContainer.withValues(alpha: 0.5)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            // 正文两端对齐（滚动阅读左右边缘齐整）
                            child: Text('　　${_paragraphs[i]}',
                                textAlign: TextAlign.justify,
                                style: TextStyle(
                                  fontSize: 17,
                                  height: 1.8,
                                  fontWeight: active
                                      ? FontWeight.w600
                                      : FontWeight.normal,
                                  color: active
                                      ? cs.onSurface
                                      : cs.onSurfaceVariant,
                                )),
                          );
                        },
                      ),
                    ),
                    SafeArea(
                      top: false,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          GlassCircleButton(
                            icon: Icons.skip_previous,
                            size: 46,
                            iconSize: 23,
                            tooltip: '上一章',
                            onPressed: _index > 0
                                ? () => _gotoChapter(_index - 1)
                                : null,
                          ),
                          const SizedBox(width: 18),
                          GlassCircleButton(
                            icon: _playing ? Icons.pause : Icons.play_arrow,
                            size: 66,
                            iconSize: 33,
                            tooltip: _playing ? '暂停' : '播放',
                            onPressed: () => _playing ? _pause() : _play(),
                          ),
                          const SizedBox(width: 18),
                          GlassCircleButton(
                            icon: Icons.skip_next,
                            size: 46,
                            iconSize: 23,
                            tooltip: '下一章',
                            onPressed: _index < widget.chapters.length - 1
                                ? () => _gotoChapter(_index + 1)
                                : null,
                          ),
                          const SizedBox(width: 10),
                          TextButton(
                            onPressed: _cycleRate,
                            child: Text('${_rate}x',
                                style: const TextStyle(fontSize: 16)),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
    );
  }
}
