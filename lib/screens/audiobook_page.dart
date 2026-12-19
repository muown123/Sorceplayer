import 'dart:io';
import '../services/cover_image.dart';

import 'package:flutter/material.dart';
import '../widgets/responsive.dart';
import 'package:flutter_tts/flutter_tts.dart';

import '../services/media_sources.dart';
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
    cacheWidth: 216,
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
      for (final e in _entries.where((e) => e.enabled)) {
        try {
          final expanded = await MediaSources.expand(e);
          _plugins.addAll(expanded);
          _pluginOrigins.addAll(List.filled(expanded.length, e.origin));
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
      appBar: AppBar(title: const Text('听书')),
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
                  for (final p in _plugins)
                    ListTile(
                      leading: Icon(
                          p.audio ? Icons.podcasts : Icons.menu_book_outlined),
                      title: Text(p.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        p.audio ? '有声书源 · 章节音频播放' : '小说源 · TTS 朗读',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => MediaHomePage(
                            kind: p.format == 'ctts'
                                ? MediaKind.audiobook
                                : MediaKind.novel,
                            audiobook: true,
                            initialPlugin: p,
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

/// TTS 朗读播放页：当前段落高亮、语速、自动下一章、进度保存。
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

  MediaChapter get _chapter => widget.chapters[_index];

  @override
  void initState() {
    super.initState();
    Store.loadTtsRate().then((r) {
      if (mounted && [0.8, 1.0, 1.2, 1.5].contains(r)) {
        setState(() => _rate = r);
      }
    });
    _loadChapter(autoplay: true, initialChunk: widget.initialChunk);
  }

  @override
  void dispose() {
    _gen++;
    _tts.stop();
    _saveProgress();
    _scrollCtl.dispose();
    super.dispose();
  }

  Future<void> _initTts() async {
    if (_ttsReady) return;
    await _tts.setLanguage('zh-CN');
    await _tts.awaitSpeakCompletion(true);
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
      await _tts.speak(_chunks[_pos].text);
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
    await _tts.stop();
    _saveProgress();
    if (mounted) setState(() => _playing = false);
  }

  Future<void> _cycleRate() async {
    const rates = [0.8, 1.0, 1.2, 1.5];
    final next = rates[(rates.indexOf(_rate) + 1) % rates.length];
    setState(() => _rate = next);
    await Store.saveTtsRate(next);
    if (_playing) {
      _gen++;
      await _tts.stop();
      await _play();
    }
  }

  Future<void> _gotoChapter(int i) async {
    if (i < 0 || i >= widget.chapters.length) return;
    final wasPlaying = _playing;
    _gen++;
    await _tts.stop();
    _index = i;
    await _loadChapter(autoplay: wasPlaying);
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
                                    '第 ${_pos + 1} / ${_chunks.length} 段 · ${_index + 1} / ${widget.chapters.length} 章',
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
                            child: Text('　　${_paragraphs[i]}',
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
