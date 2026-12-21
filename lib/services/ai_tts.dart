import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

/// AI 语音朗读（OpenAI 兼容 TTS 接口）。
///
/// 配置只存本机 SharedPreferences（键 ai_tts_*，不在备份
/// 白名单里，不同步/不导出），API 密钥不写日志、错误信息
/// 里脱敏。请求：POST {base}/audio/speech
/// {model, input, voice}，Authorization: Bearer <key>；
/// base 已以 /audio/speech 结尾时不再拼。
///
/// MiMo / 豆包没有统一的 OpenAI 兼容公开接口时，按兼容
/// 网关预填可改的地址/模型/音色，界面明示「兼容接口」，
/// 不冒充原生协议；用户按服务商文档改成自己的网关即可。

/// 朗读引擎：system = 系统 TTS，ai = AI 语音。
const aiTtsEngineSystem = 'system';
const aiTtsEngineAi = 'ai';

class AiTtsProvider {
  final String id;
  final String label;
  final String defaultBaseUrl;
  final String defaultModel;
  final String defaultVoice;

  /// 界面说明（兼容接口提示等），空 = 不显示。
  final String note;
  const AiTtsProvider({
    required this.id,
    required this.label,
    required this.defaultBaseUrl,
    required this.defaultModel,
    required this.defaultVoice,
    this.note = '',
  });
}

const aiTtsProviders = <AiTtsProvider>[
  AiTtsProvider(
    id: 'mimo',
    label: 'MiMo',
    defaultBaseUrl: 'https://api.xiaomimimo.com/v1',
    defaultModel: 'mimo-v2-tts',
    defaultVoice: 'default',
    note: 'MiMo 按 OpenAI 兼容接口预填：若你的账号/网关地址、'
        '模型或音色不同，按服务商文档改下面三项即可。',
  ),
  AiTtsProvider(
    id: 'doubao',
    label: '豆包',
    defaultBaseUrl: 'https://ark.cn-beijing.volces.com/api/v3',
    defaultModel: '',
    defaultVoice: '',
    note: '豆包按 OpenAI 兼容接口预填地址：模型与音色请按你的'
        '火山/豆包语音开通情况填写；若服务商只给原生接口，'
        '请填一个 OpenAI 兼容网关地址。',
  ),
  AiTtsProvider(
    id: 'openai',
    label: 'OpenAI',
    defaultBaseUrl: 'https://api.openai.com/v1',
    defaultModel: 'tts-1',
    defaultVoice: 'alloy',
  ),
  AiTtsProvider(
    id: 'custom',
    label: '自定义 OpenAI 兼容',
    defaultBaseUrl: '',
    defaultModel: '',
    defaultVoice: '',
    note: '填任意 OpenAI 兼容 TTS 网关：POST {接口地址}/audio/speech。',
  ),
];

AiTtsProvider aiTtsProviderById(String id) => aiTtsProviders.firstWhere(
      (p) => p.id == id,
      orElse: () => aiTtsProviders.first,
    );

class AiTtsConfig {
  final String providerId;
  final String baseUrl;
  final String model;
  final String voice;
  final String apiKey;
  const AiTtsConfig({
    required this.providerId,
    required this.baseUrl,
    required this.model,
    required this.voice,
    required this.apiKey,
  });

  AiTtsProvider get provider => aiTtsProviderById(providerId);

  /// 缺什么（人话），齐全返回空串。密钥允许为空：
  /// 本地/免鉴权兼容网关可能不需要，填了才带 Bearer。
  String get missing {
    final lack = <String>[
      if (baseUrl.trim().isEmpty) '接口地址',
      if (model.trim().isEmpty) '模型',
      if (voice.trim().isEmpty) '音色',
    ];
    return lack.join('、');
  }

  bool get isComplete => missing.isEmpty;

  /// 实际请求地址：base 去尾斜杠，已含 /audio/speech 不重复拼。
  String get endpoint {
    var b = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (!b.endsWith('/audio/speech')) b = '$b/audio/speech';
    return b;
  }

  AiTtsConfig copyWith({
    String? baseUrl,
    String? model,
    String? voice,
    String? apiKey,
  }) =>
      AiTtsConfig(
        providerId: providerId,
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        voice: voice ?? this.voice,
        apiKey: apiKey ?? this.apiKey,
      );
}

/// 配置持久化（仅本机 SharedPreferences）。
class AiTtsStore {
  static const _engineKey = 'ai_tts_engine_v1';
  static const _providerKey = 'ai_tts_provider_v1';
  static const _sysVoiceNameKey = 'ai_tts_system_voice_name_v1';
  static const _sysVoiceLocaleKey = 'ai_tts_system_voice_locale_v1';

  static String _cfgKey(String providerId, String field) =>
      'ai_tts_cfg_${providerId}_$field';

  static Future<String> loadEngine() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_engineKey) == aiTtsEngineAi
        ? aiTtsEngineAi
        : aiTtsEngineSystem;
  }

  static Future<void> saveEngine(String engine) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _engineKey, engine == aiTtsEngineAi ? aiTtsEngineAi : aiTtsEngineSystem);
  }

  static Future<String> loadProviderId() async {
    final prefs = await SharedPreferences.getInstance();
    return aiTtsProviderById(prefs.getString(_providerKey) ?? '').id;
  }

  static Future<void> saveProviderId(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_providerKey, aiTtsProviderById(id).id);
  }

  /// 某服务商配置：没存过用预填默认值（密钥默认空）。
  static Future<AiTtsConfig> loadConfig(String providerId) async {
    final p = aiTtsProviderById(providerId);
    final prefs = await SharedPreferences.getInstance();
    return AiTtsConfig(
      providerId: p.id,
      baseUrl: prefs.getString(_cfgKey(p.id, 'base')) ?? p.defaultBaseUrl,
      model: prefs.getString(_cfgKey(p.id, 'model')) ?? p.defaultModel,
      voice: prefs.getString(_cfgKey(p.id, 'voice')) ?? p.defaultVoice,
      apiKey: prefs.getString(_cfgKey(p.id, 'key')) ?? '',
    );
  }

  static Future<void> saveConfig(AiTtsConfig cfg) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_cfgKey(cfg.providerId, 'base'), cfg.baseUrl.trim());
    await prefs.setString(_cfgKey(cfg.providerId, 'model'), cfg.model.trim());
    await prefs.setString(_cfgKey(cfg.providerId, 'voice'), cfg.voice.trim());
    await prefs.setString(_cfgKey(cfg.providerId, 'key'), cfg.apiKey.trim());
  }

  /// 当前选中服务商的配置（朗读页用）。
  static Future<AiTtsConfig> loadCurrentConfig() async =>
      loadConfig(await loadProviderId());

  /// 系统 TTS 选中声音（name/locale），没选返回 null（系统默认）。
  static Future<({String name, String locale})?> loadSystemVoice() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_sysVoiceNameKey) ?? '';
    if (name.isEmpty) return null;
    return (name: name, locale: prefs.getString(_sysVoiceLocaleKey) ?? '');
  }

  static Future<void> saveSystemVoice(String name, String locale) async {
    final prefs = await SharedPreferences.getInstance();
    if (name.isEmpty) {
      await prefs.remove(_sysVoiceNameKey);
      await prefs.remove(_sysVoiceLocaleKey);
      return;
    }
    await prefs.setString(_sysVoiceNameKey, name);
    await prefs.setString(_sysVoiceLocaleKey, locale);
  }
}

/// AI 语音合成 + 本地音频文件播放（与音乐播放同为
/// VideoPlayerController，朗读页逐段调用）。
class AiTts {
  static final _client = http.Client();

  /// 合成一段文本到本地缓存文件并返回（同配置/语速/文本
  /// 命中缓存不重发请求、不重复计费）。失败抛 Exception，
  /// 信息已脱敏（不含密钥）。
  static Future<File> synthesizeToFile(
    AiTtsConfig cfg,
    String text, {
    double speed = 1.0,
  }) async {
    final input = text.trim();
    if (input.isEmpty) throw Exception('没有可合成的文本');
    if (!cfg.isComplete) {
      throw Exception('AI 语音未配置完整：缺${cfg.missing}');
    }
    final uri = Uri.tryParse(cfg.endpoint);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw Exception('AI 语音接口地址不对：${cfg.baseUrl}');
    }
    final cacheDir = await _cacheDir();
    // 缓存键不含密钥；换地址/模型/音色/语速自然换文件。
    final digest = sha256
        .convert(utf8.encode(
            '${cfg.providerId}|${cfg.endpoint}|${cfg.model}|${cfg.voice}|$speed|$input'))
        .toString();
    for (final ext in const ['mp3', 'wav', 'ogg', 'flac', 'm4a']) {
      final hit = File('${cacheDir.path}/$digest.$ext');
      if (await hit.exists() && await hit.length() > 0) return hit;
    }

    final http.Response resp;
    try {
      resp = await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'Accept': 'audio/mpeg, audio/*, application/json',
              if (cfg.apiKey.trim().isNotEmpty)
                'Authorization': 'Bearer ${cfg.apiKey.trim()}',
            },
            body: jsonEncode({
              'model': cfg.model.trim(),
              'input': input,
              'voice': cfg.voice.trim(),
              'response_format': 'mp3',
              if (speed != 1.0) 'speed': speed,
            }),
          )
          .timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw Exception('AI 语音合成超时（60 秒）');
    } catch (e) {
      throw Exception('AI 语音请求失败：${_sanitize('$e', cfg)}');
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception(
          'AI 语音接口返回 HTTP ${resp.statusCode}${_bodyHint(resp, cfg)}');
    }
    final (bytes, ext) = _audioBytes(resp, cfg);
    if (bytes.isEmpty) throw Exception('AI 语音接口没有返回音频');
    final file = File('${cacheDir.path}/$digest.$ext');
    await file.writeAsBytes(bytes, flush: true);
    unawaited(_trimCache(cacheDir));
    return file;
  }

  /// 响应体 -> (音频字节, 扩展名)：标准接口直接回音频流；
  /// 个别兼容网关回 JSON base64（audio/data 字段）也认。
  static (List<int>, String) _audioBytes(http.Response resp, AiTtsConfig cfg) {
    final type = (resp.headers['content-type'] ?? '').toLowerCase();
    final body = resp.bodyBytes;
    final looksJson = type.contains('json') ||
        (body.isNotEmpty && body.first == 0x7B); // '{'
    if (looksJson) {
      try {
        final data = jsonDecode(utf8.decode(body, allowMalformed: true));
        if (data is Map) {
          for (final k in const ['audio', 'data', 'base64', 'audio_base64']) {
            final v = data[k];
            if (v is String && v.length > 64) {
              final b64 = v.contains(',') ? v.split(',').last : v;
              return (base64Decode(b64), 'mp3');
            }
          }
          final msg = '${data['error'] ?? data['message'] ?? ''}'.trim();
          if (msg.isNotEmpty) {
            throw Exception('AI 语音接口报错：${_sanitize(msg, cfg)}');
          }
        }
      } on FormatException {
        // 不是 JSON 就按音频流处理，下面统一校验
      }
      throw Exception('AI 语音接口返回了非音频内容${_bodyHint(resp, cfg)}');
    }
    final ext = type.contains('wav')
        ? 'wav'
        : type.contains('ogg')
            ? 'ogg'
            : type.contains('flac')
                ? 'flac'
                : (type.contains('mp4') || type.contains('m4a'))
                    ? 'm4a'
                    : 'mp3';
    return (body, ext);
  }

  static String _bodyHint(http.Response resp, AiTtsConfig cfg) {
    var s = utf8.decode(resp.bodyBytes, allowMalformed: true).trim();
    if (s.isEmpty) return '';
    s = _sanitize(s.replaceAll(RegExp(r'\s+'), ' '), cfg);
    if (s.length > 200) s = '${s.substring(0, 200)}…';
    return '：$s';
  }

  /// 脱敏：密钥原文、Bearer、URL 查询串都不进提示/日志。
  static String _sanitize(String s, AiTtsConfig cfg) {
    var out = s;
    final key = cfg.apiKey.trim();
    if (key.isNotEmpty) out = out.replaceAll(key, '***');
    out = out.replaceAll(
        RegExp(r'Bearer\s+[A-Za-z0-9._\-]+', caseSensitive: false),
        'Bearer ***');
    out = out.replaceAll(RegExp(r'(https?://[^\s?]+)\?[^\s]*'), r'$1');
    return out.replaceFirst(RegExp(r'^Exception:\s*'), '');
  }

  static Future<Directory> _cacheDir() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/ai_tts_cache');
    await dir.create(recursive: true);
    return dir;
  }

  /// 缓存上限：超过 80 个文件删最旧的（临时目录系统也会清）。
  static Future<void> _trimCache(Directory dir) async {
    try {
      final files = <File>[];
      await for (final e in dir.list()) {
        if (e is File) files.add(e);
      }
      if (files.length <= 80) return;
      final stats = <(File, DateTime)>[];
      for (final f in files) {
        stats.add((f, (await f.stat()).modified));
      }
      stats.sort((a, b) => a.$2.compareTo(b.$2));
      for (final (f, _) in stats.take(files.length - 80)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }
}

/// 单段 AI 音频播放器：播完 Future 才完成；stop() 立即
/// 完成等待中的 Future（暂停/切章不卡住朗读循环）。
class AiTtsPlayer {
  VideoPlayerController? _controller;
  Completer<void>? _done;

  /// 代次：stop/新播后旧 playFile 的迟到 initialize 不再出声。
  int _gen = 0;

  bool get isPlaying => _controller?.value.isPlaying ?? false;

  Future<void> playFile(File file) async {
    await stop();
    final gen = ++_gen;
    final controller = VideoPlayerController.file(file);
    _controller = controller;
    final done = Completer<void>();
    _done = done;
    void onTick() {
      final v = controller.value;
      if (v.hasError || v.isCompleted) {
        if (!done.isCompleted) done.complete();
      }
    }

    controller.addListener(onTick);
    try {
      await controller.initialize();
      if (gen != _gen) return;
      await controller.play();
      await done.future;
      if (controller.value.hasError && gen == _gen) {
        throw Exception(
            'AI 语音播放失败：${controller.value.errorDescription ?? '未知错误'}');
      }
    } finally {
      controller.removeListener(onTick);
      if (identical(_controller, controller)) _controller = null;
      if (identical(_done, done)) _done = null;
      await controller.dispose();
    }
  }

  Future<void> stop() async {
    _gen++;
    final done = _done;
    if (done != null && !done.isCompleted) done.complete();
    final controller = _controller;
    if (controller != null) {
      try {
        await controller.pause();
      } catch (_) {}
    }
  }
}
