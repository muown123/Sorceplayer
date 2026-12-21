import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 漫画图片翻译（AI 视觉引擎，OpenAI 兼容接口）。
///
/// 背景：现有字幕翻译（subtitle_translate.dart）是纯文本翻译
/// （Google gtx / MyMemory），漫画页是图片、没有文字层，
/// 无法直接复用——必须先 OCR。项目里没有 OCR 包、也没有
/// 现成的 AI 引擎配置，所以这里新增一个可配置的 AI 视觉
/// 引擎：用户填自己的 OpenAI 兼容端点（baseUrl / apiKey /
/// 模型名，如各类中转或官方 vision 模型），一次请求完成
/// OCR + 翻译 + 文字块定位。没配置时明确提示去配置，
/// 绝不假装翻译成功。
///
/// 调度（ComicTranslateScheduler）：开关打开后提前进行——
/// 当前页优先，其次屏上其他页，再预译接下来 3 页；
/// 已经滑过的页不排队（排队中被滑过也丢弃）；
/// AI 引擎最多 3 路并发；结果按图片 URL 落盘缓存，
/// 重看/重进零请求。

class ComicTranslateSettings {
  bool enabled;
  String baseUrl; // 如 https://api.openai.com/v1
  String apiKey;
  String model; // vision 模型名
  String targetLang; // 目标语言（人话，如 简体中文）

  ComicTranslateSettings({
    this.enabled = false,
    this.baseUrl = '',
    this.apiKey = '',
    this.model = '',
    this.targetLang = '简体中文',
  });

  bool get configured =>
      baseUrl.trim().isNotEmpty &&
      apiKey.trim().isNotEmpty &&
      model.trim().isNotEmpty;

  /// 进度胶囊上显示的引擎名：模型名优先，其次端点域名。
  String get engineLabel {
    if (model.trim().isNotEmpty) return model.trim();
    final host = Uri.tryParse(baseUrl.trim())?.host ?? '';
    return host.isEmpty ? '未配置' : host;
  }

  static const _prefix = 'comic_translate_';

  static Future<ComicTranslateSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    return ComicTranslateSettings(
      enabled: prefs.getBool('${_prefix}enabled') ?? false,
      baseUrl: prefs.getString('${_prefix}baseUrl') ?? '',
      apiKey: prefs.getString('${_prefix}apiKey') ?? '',
      model: prefs.getString('${_prefix}model') ?? '',
      targetLang: prefs.getString('${_prefix}targetLang') ?? '简体中文',
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('${_prefix}enabled', enabled);
    await prefs.setString('${_prefix}baseUrl', baseUrl.trim());
    await prefs.setString('${_prefix}apiKey', apiKey.trim());
    await prefs.setString('${_prefix}model', model.trim());
    await prefs.setString('${_prefix}targetLang', targetLang.trim());
  }
}

/// 一块译文（坐标为相对图片宽高的 0~1 分数）。
class ComicTextBlock {
  final double x;
  final double y;
  final double w;
  final double h;
  final String text;
  final String original;
  const ComicTextBlock({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.text,
    this.original = '',
  });

  Map<String, dynamic> toJson() => {
        'x': x,
        'y': y,
        'w': w,
        'h': h,
        't': text,
        if (original.isNotEmpty) 'o': original,
      };

  factory ComicTextBlock.fromJson(Map j) => ComicTextBlock(
        x: (j['x'] as num?)?.toDouble() ?? 0,
        y: (j['y'] as num?)?.toDouble() ?? 0,
        w: (j['w'] as num?)?.toDouble() ?? 0,
        h: (j['h'] as num?)?.toDouble() ?? 0,
        text: '${j['t'] ?? ''}',
        original: '${j['o'] ?? ''}',
      );
}

/// 一页的翻译结果：有定位块就覆盖原文气泡；引擎没给定位
/// 时退到整页译文文本（阅读器底部面板展示）。
class ComicPageTranslation {
  final List<ComicTextBlock> blocks;
  final String plainText;
  const ComicPageTranslation({this.blocks = const [], this.plainText = ''});
  bool get isEmpty => blocks.isEmpty && plainText.trim().isEmpty;

  Map<String, dynamic> toJson() => {
        'b': [for (final b in blocks) b.toJson()],
        'p': plainText,
      };

  factory ComicPageTranslation.fromJson(Map j) => ComicPageTranslation(
        blocks: [
          for (final b in (j['b'] as List? ?? []))
            if (b is Map) ComicTextBlock.fromJson(b),
        ],
        plainText: '${j['p'] ?? ''}',
      );
}

class ComicTranslateException implements Exception {
  final String message;
  final bool isTimeout;
  const ComicTranslateException(this.message, {this.isTimeout = false});
  @override
  String toString() => message;
}

class ComicTranslateEngine {
  /// 单页总超时：拉图 + AI 请求。超时明确提示关开开关重试
  /// （调度器 toggle off/on 会作废旧队列重新排）。
  static const pageTimeout = Duration(seconds: 60);

  static String _mimeOf(List<int> bytes, String url) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 12 &&
        String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP') {
      return 'image/webp';
    }
    final u = url.toLowerCase();
    if (u.contains('.png')) return 'image/png';
    if (u.contains('.webp')) return 'image/webp';
    return 'image/jpeg';
  }

  static Future<List<int>> _fetchImage(
      String url, Map<String, String> headers) async {
    if (url.startsWith('file://')) {
      return File(Uri.parse(url).toFilePath()).readAsBytes();
    }
    final r = await http
        .get(Uri.parse(url), headers: {
          'User-Agent':
              'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 '
                  'Chrome/130 Mobile Safari/537.36',
          ...headers,
        })
        .timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) {
      throw ComicTranslateException('图片拉取失败 HTTP ${r.statusCode}');
    }
    if (r.bodyBytes.isEmpty) {
      throw const ComicTranslateException('图片拉取为空');
    }
    return r.bodyBytes;
  }

  /// 翻译一页。未配置/超时/引擎报错都抛
  /// [ComicTranslateException]，message 是能直接给用户看的话。
  static Future<ComicPageTranslation> translatePage({
    required String url,
    required Map<String, String> headers,
    required ComicTranslateSettings settings,
  }) async {
    if (!settings.configured) {
      throw const ComicTranslateException(
          '还没配置 AI 翻译引擎：点阅读器顶栏的齿轮，填接口地址 / '
          'API Key / 视觉模型名后再开翻译');
    }
    try {
      return await _translatePageInner(url, headers, settings)
          .timeout(pageTimeout);
    } on TimeoutException {
      throw const ComicTranslateException(
          '翻译超时（60 秒无结果）：网络或引擎太慢，'
          '把翻译开关关掉再打开即可重试',
          isTimeout: true);
    } on ComicTranslateException {
      rethrow;
    } catch (e) {
      throw ComicTranslateException('翻译失败：$e');
    }
  }

  static Future<ComicPageTranslation> _translatePageInner(
    String url,
    Map<String, String> headers,
    ComicTranslateSettings settings,
  ) async {
    final bytes = await _fetchImage(url, headers);
    // 多数 vision 接口单图上限约 10~20MB；超限先明确报错，
    // 不压缩造假（压缩需图片包，项目里没有）。
    if (bytes.length > 15 * 1024 * 1024) {
      throw const ComicTranslateException(
          '这页图片过大（>15MB），AI 引擎收不了，跳过本页');
    }
    final dataUri =
        'data:${_mimeOf(bytes, url)};base64,${base64Encode(bytes)}';
    final base = settings.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final endpoint =
        base.endsWith('/chat/completions') ? base : '$base/chat/completions';
    final lang = settings.targetLang.trim().isEmpty
        ? '简体中文'
        : settings.targetLang.trim();
    final body = jsonEncode({
      'model': settings.model.trim(),
      'temperature': 0,
      'messages': [
        {
          'role': 'system',
          'content': '你是漫画翻译。识别图片中所有文字（对白、旁白、'
              '拟声词、招牌），逐块翻译成$lang。只输出 JSON，'
              '不要解释、不要 markdown 代码块。格式：'
              '{"blocks":[{"x":0,"y":0,"w":0,"h":0,'
              '"original":"原文","text":"译文"}]}。'
              'x/y/w/h 是该文字块在图片中的位置与大小，'
              '用 0~1000 的整数坐标（左上原点）。'
              '没有文字时输出 {"blocks":[]}。',
        },
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '翻译这一页漫画的全部文字。'},
            {
              'type': 'image_url',
              'image_url': {'url': dataUri},
            },
          ],
        },
      ],
    });
    final resp = await http
        .post(
          Uri.parse(endpoint),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer ${settings.apiKey.trim()}',
          },
          body: body,
        )
        .timeout(const Duration(seconds: 55));
    if (resp.statusCode != 200) {
      var detail = '';
      try {
        final j = jsonDecode(utf8.decode(resp.bodyBytes));
        detail = '${(j as Map)['error']?['message'] ?? ''}';
      } catch (_) {}
      throw ComicTranslateException(
          'AI 引擎返回 HTTP ${resp.statusCode}'
          '${detail.isEmpty ? '' : '：$detail'}');
    }
    final decoded = jsonDecode(utf8.decode(resp.bodyBytes)) as Map;
    final choices = decoded['choices'] as List?;
    final content = choices == null || choices.isEmpty
        ? ''
        : '${(choices.first as Map)['message']?['content'] ?? ''}';
    if (content.trim().isEmpty) {
      throw const ComicTranslateException('AI 引擎没有返回内容，关开开关重试');
    }
    return _parseContent(content);
  }

  static ComicPageTranslation _parseContent(String content) {
    var s = content.trim();
    // 去掉 markdown 代码块围栏
    s = s.replaceAll(RegExp(r'^```(?:json)?\s*'), '');
    s = s.replaceAll(RegExp(r'\s*```$'), '');
    final start = s.indexOf('{');
    final end = s.lastIndexOf('}');
    if (start >= 0 && end > start) {
      try {
        final j = jsonDecode(s.substring(start, end + 1));
        final rawBlocks = j is Map
            ? (j['blocks'] as List? ?? const [])
            : const [];
        final blocks = <ComicTextBlock>[];
        for (final b in rawBlocks) {
          if (b is! Map) continue;
          final text = '${b['text'] ?? b['translation'] ?? ''}'.trim();
          if (text.isEmpty) continue;
          double coord(String k) {
            final v = (b[k] as num?)?.toDouble() ?? 0;
            // 提示词要求 0~1000；个别模型回 0~1 分数也兼容
            final f = v > 1.5 ? v / 1000 : v;
            return f.clamp(0.0, 1.0);
          }

          final w = coord('w');
          final h = coord('h');
          blocks.add(ComicTextBlock(
            x: coord('x'),
            y: coord('y'),
            // 宽高缺失/过小时给个能读的最小框
            w: w < 0.08 ? 0.3 : w,
            h: h < 0.03 ? 0.08 : h,
            text: text,
            original: '${b['original'] ?? ''}',
          ));
        }
        if (blocks.isNotEmpty || rawBlocks.isEmpty) {
          return ComicPageTranslation(
            blocks: blocks,
            plainText: blocks.isEmpty ? '（本页没有文字）' : '',
          );
        }
      } catch (_) {
        // JSON 解析失败落到纯文本兜底
      }
    }
    // 引擎没按 JSON 回：整段当译文文本展示，不丢内容
    return ComicPageTranslation(plainText: s);
  }
}

enum ComicTranslatePageState { idle, queued, running, done, error }

/// 一章的翻译调度器。
///
/// 视口（当前页 + 屏上其他页）由阅读器滚动时喂进来；
/// 窗口 = 屏上页 ∪ 当前页之后 3 页。排队顺序：
/// 当前页 → 屏上其他页（离当前页近的先）→ 接下来 3 页。
/// 窗口外的排队页直接丢弃（已滑过的页不翻，滑回来再排）；
/// 正在跑的最多 3 路，不强杀（HTTP 无取消），
/// 关开关后结果按代次作废、不上屏。
class ComicTranslateScheduler {
  ComicTranslateScheduler({required this.onChanged});

  final void Function() onChanged;

  static const maxConcurrent = 3;
  static const lookAhead = 3;
  static const _cacheKey = 'comic_translate_cache_v1';
  static const _cacheCap = 300;

  ComicTranslateSettings settings = ComicTranslateSettings();
  List<({String url, Map<String, String> headers})> _images = const [];
  final Map<int, ComicPageTranslation> results = {};
  final Map<int, ComicTranslatePageState> states = {};
  final Map<int, String> errors = {};

  int currentPage = 0;
  Set<int> _visible = const {};
  final List<int> _queue = [];
  int _running = 0;
  int _generation = 0;
  bool enabled = false;

  // 译文落盘缓存：图片 URL 哈希 → 结果（跨章/跨次打开命中）
  static Map<String, dynamic>? _diskCache;
  static Future<Map<String, dynamic>> _loadDiskCache() async {
    if (_diskCache != null) return _diskCache!;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      _diskCache =
          raw == null ? {} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      _diskCache = {};
    }
    return _diskCache!;
  }

  static String _urlKey(String url) =>
      sha256.convert(utf8.encode(url)).toString().substring(0, 24);

  Future<void> _saveDiskCache() async {
    final cache = _diskCache;
    if (cache == null) return;
    while (cache.length > _cacheCap) {
      cache.remove(cache.keys.first);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, jsonEncode(cache));
    } catch (_) {}
  }

  int get waiting =>
      _queue.length +
      states.values
          .where((s) => s == ComicTranslatePageState.running)
          .length;

  /// 当前窗口里已译完的页数 / 窗口总页数（胶囊小圆环进度）。
  ({int done, int total}) get windowProgress {
    final window = _window();
    var done = 0;
    for (final i in window) {
      if (states[i] == ComicTranslatePageState.done) done++;
    }
    return (done: done, total: window.length);
  }

  String? get currentError => errors[currentPage];
  bool get currentIsTimeout =>
      (errors[currentPage] ?? '').contains('超时');

  Set<int> _window() {
    final w = <int>{..._visible, currentPage};
    for (var i = 1; i <= lookAhead; i++) {
      if (currentPage + i < _images.length) w.add(currentPage + i);
    }
    return w.where((i) => i >= 0 && i < _images.length).toSet();
  }

  /// 换章/图片列表就绪时调用：重置本章状态，命中落盘缓存的
  /// 页直接 done。开关开着则立即按当前视口排队。
  Future<void> attach(
      List<({String url, Map<String, String> headers})> images) async {
    _generation++;
    _images = images;
    results.clear();
    states.clear();
    errors.clear();
    _queue.clear();
    currentPage = 0;
    _visible = images.isEmpty ? const {} : const {0};
    final cache = await _loadDiskCache();
    for (var i = 0; i < images.length; i++) {
      final hit = cache[_urlKey(images[i].url)];
      if (hit is Map) {
        try {
          results[i] =
              ComicPageTranslation.fromJson(Map<String, dynamic>.from(hit));
          states[i] = ComicTranslatePageState.done;
        } catch (_) {}
      }
    }
    _requeue();
    onChanged();
  }

  /// 开/关开关。关：作废在途结果、清队列与错误；
  /// 开：错误页重新排队（超时提示说的「关开重试」就是这条路）。
  void setEnabled(bool v) {
    enabled = v;
    _generation++;
    _queue.clear();
    if (!v) {
      states.removeWhere(
          (_, s) => s != ComicTranslatePageState.done);
      errors.clear();
    } else {
      // 重开时清错误，让失败/超时页重新进队列
      for (final i in errors.keys.toList()) {
        if (states[i] == ComicTranslatePageState.error) {
          states.remove(i);
        }
      }
      errors.clear();
    }
    _requeue();
    onChanged();
  }

  /// 阅读器滚动时喂视口：当前页 + 屏上可见页集合。
  void updateViewport(int current, Set<int> visible) {
    if (current == currentPage &&
        visible.length == _visible.length &&
        visible.containsAll(_visible)) {
      return;
    }
    currentPage = current;
    _visible = visible;
    _requeue();
    onChanged();
  }

  /// 单页重试（胶囊上的重试按钮）。
  void retryPage(int i) {
    errors.remove(i);
    if (states[i] == ComicTranslatePageState.error) states.remove(i);
    _requeue(force: {i});
    onChanged();
  }

  void _requeue({Set<int> force = const {}}) {
    if (!enabled || _images.isEmpty) return;
    final window = _window();
    // 已滑过/滑出窗口的排队页丢弃，不浪费引擎并发
    final dropped = _queue
        .where((i) => !window.contains(i) && !force.contains(i))
        .toList();
    _queue.removeWhere(dropped.contains);
    for (final i in dropped) {
      if (states[i] == ComicTranslatePageState.queued) states.remove(i);
    }
    // 优先级：当前页 → 屏上其他页（近先）→ 接下来 3 页
    final ordered = window.toList()
      ..sort((a, b) {
        int rank(int i) => i == currentPage
            ? 0
            : _visible.contains(i)
                ? 1
                : 2;
        final ra = rank(a);
        final rb = rank(b);
        if (ra != rb) return ra.compareTo(rb);
        return (a - currentPage).abs().compareTo((b - currentPage).abs());
      });
    for (final i in ordered) {
      final s = states[i];
      if (s == ComicTranslatePageState.done ||
          s == ComicTranslatePageState.running ||
          s == ComicTranslatePageState.queued) {
        continue;
      }
      if (s == ComicTranslatePageState.error && !force.contains(i)) {
        continue; // 错误页不自动重排，等关开开关/点重试
      }
      states[i] = ComicTranslatePageState.queued;
      if (!_queue.contains(i)) _queue.add(i);
    }
    for (final i in force) {
      if (i >= 0 &&
          i < _images.length &&
          states[i] != ComicTranslatePageState.done &&
          states[i] != ComicTranslatePageState.running &&
          !_queue.contains(i)) {
        states[i] = ComicTranslatePageState.queued;
        _queue.insert(0, i);
      }
    }
    // 队列按同一优先级重排（新当前页插到最前）
    _queue.sort((a, b) => ordered.indexOf(a).compareTo(ordered.indexOf(b)));
    _pump();
  }

  void _pump() {
    while (enabled && _running < maxConcurrent && _queue.isNotEmpty) {
      final i = _queue.removeAt(0);
      if (states[i] != ComicTranslatePageState.queued) continue;
      states[i] = ComicTranslatePageState.running;
      _running++;
      final gen = _generation;
      final img = _images[i];
      ComicTranslateEngine.translatePage(
        url: img.url,
        headers: img.headers,
        settings: settings,
      ).then((r) async {
        if (gen == _generation && enabled) {
          results[i] = r;
          states[i] = ComicTranslatePageState.done;
          errors.remove(i);
          final cache = await _loadDiskCache();
          cache[_urlKey(img.url)] = r.toJson();
          unawaited(_saveDiskCache());
        }
      }).catchError((Object e) {
        if (gen == _generation && enabled) {
          states[i] = ComicTranslatePageState.error;
          errors[i] = e is ComicTranslateException ? e.message : '$e';
        }
      }).whenComplete(() {
        _running--;
        if (gen == _generation) {
          _requeue();
          onChanged();
        }
      });
    }
  }

  void dispose() {
    _generation++;
    enabled = false;
    _queue.clear();
  }
}
