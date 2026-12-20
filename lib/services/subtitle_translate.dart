import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// 在线字幕翻译（免语言包）：Google gtx 免费端点批量翻译，
/// 源语言自动识别；失败重试后落 MyMemory 单句兜底。
/// 提速/准确率靠三件事：
/// 1. 批量：多条字幕带分隔符一次请求（上下文连贯、请求数少）；
/// 2. 预取：外挂字幕整表解析后按当前位置优先顺序后台翻完；
/// 3. 缓存：译文按 原文+目标语言 落盘，复看/同句零请求。
/// 2026-12-20 实测 gtx 批量分隔符保留、自动识别 en→zh-CN。
class SubtitleCue {
  SubtitleCue(this.startMs, this.endMs, this.text);
  final int startMs;
  final int endMs;
  final String text;
  String translated = '';
}

class SubtitleTranslate {
  static const _cacheKey = 'subtitle_translate_cache_v1';
  static final Map<String, String> _mem = {};
  static bool _cacheLoaded = false;

  static String _key(String text, String lang) => '$lang\u0001$text';

  static Future<void> _loadCache() async {
    if (_cacheLoaded) return;
    _cacheLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw != null) {
        (jsonDecode(raw) as Map).forEach((k, v) => _mem['$k'] = '$v');
      }
    } catch (_) {}
  }

  static Future<void> _saveCache() async {
    try {
      // 上限 4000 条，超了丢最早的（Map 保插入序）
      while (_mem.length > 4000) {
        _mem.remove(_mem.keys.first);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, jsonEncode(_mem));
    } catch (_) {}
  }

  static Future<void> clearCache() async {
    _mem.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_cacheKey);
  }

  static int get cacheCount => _mem.length;

  /// 解析 SRT / WebVTT / ASS 字幕文本成 cue 表。
  static List<SubtitleCue> parse(String content) {
    final cues = <SubtitleCue>[];
    final text = content.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (text.contains('[Events]') || text.contains('Dialogue:')) {
      for (final line in text.split('\n')) {
        if (!line.startsWith('Dialogue:')) continue;
        final parts = line.substring(9).split(',');
        if (parts.length < 10) continue;
        final start = _assTime(parts[1]);
        final end = _assTime(parts[2]);
        final body = parts
            .sublist(9)
            .join(',')
            .replaceAll(RegExp(r'\{[^}]*\}'), '')
            .replaceAll(r'\N', '\n')
            .replaceAll(r'\n', '\n')
            .trim();
        if (body.isNotEmpty && end > start) {
          cues.add(SubtitleCue(start, end, body));
        }
      }
      cues.sort((a, b) => a.startMs.compareTo(b.startMs));
      return cues;
    }
    final timeRe = RegExp(
        r'(\d+):(\d{2}):(\d{2})[.,](\d{3})\s*-->\s*(\d+):(\d{2}):(\d{2})[.,](\d{3})');
    final timeReShort =
        RegExp(r'(\d{2}):(\d{2})[.,](\d{3})\s*-->\s*(\d{2}):(\d{2})[.,](\d{3})');
    for (final block in text.split(RegExp(r'\n\s*\n'))) {
      final lines = block.split('\n');
      var idx = lines.indexWhere(
          (l) => timeRe.hasMatch(l) || timeReShort.hasMatch(l));
      if (idx < 0) continue;
      int start, end;
      final m = timeRe.firstMatch(lines[idx]);
      if (m != null) {
        start = _ms(m[1], m[2], m[3], m[4]);
        end = _ms(m[5], m[6], m[7], m[8]);
      } else {
        final m2 = timeReShort.firstMatch(lines[idx])!;
        start = _ms('0', m2[1], m2[2], m2[3]);
        end = _ms('0', m2[4], m2[5], m2[6]);
      }
      final body = lines
          .sublist(idx + 1)
          .join('\n')
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .trim();
      if (body.isNotEmpty && end > start) {
        cues.add(SubtitleCue(start, end, body));
      }
    }
    cues.sort((a, b) => a.startMs.compareTo(b.startMs));
    return cues;
  }

  static int _ms(String? h, String? m, String? s, String? ms) =>
      (int.parse(h!) * 3600 + int.parse(m!) * 60 + int.parse(s!)) * 1000 +
      int.parse(ms!);

  static int _assTime(String t) {
    final p = t.trim().split(':');
    if (p.length != 3) return 0;
    final sec = double.tryParse(p[2]) ?? 0;
    return ((int.tryParse(p[0]) ?? 0) * 3600 +
                (int.tryParse(p[1]) ?? 0) * 60) *
            1000 +
        (sec * 1000).round();
  }

  /// 单句翻译（内嵌轨实时句用），带缓存。
  static Future<String> translateOne(String text, String lang) async {
    final t = text.trim();
    if (t.isEmpty) return '';
    await _loadCache();
    final hit = _mem[_key(t, lang)];
    if (hit != null) return hit;
    final out = await _batch([t], lang);
    return out.isEmpty ? '' : out.first;
  }

  /// 整表预取翻译：[aroundMs] 附近的先翻（马上要看的），
  /// 再向后、向前补齐；3 路并发批量请求。[onProgress]
  /// 回报 已翻/总数；[cancelled] 返回 true 时停（换集/关开关）。
  /// 返回失败批次数（0=全成功）。
  static Future<int> prefetch(
    List<SubtitleCue> cues,
    String lang, {
    int aroundMs = 0,
    void Function(int done, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    await _loadCache();
    var done = 0;
    final pending = <SubtitleCue>[];
    for (final c in cues) {
      final hit = _mem[_key(c.text, lang)];
      if (hit != null) {
        c.translated = hit;
        done++;
      } else if (c.translated.isEmpty) {
        pending.add(c);
      } else {
        done++;
      }
    }
    onProgress?.call(done, cues.length);
    if (pending.isEmpty) return 0;
    // 排序：当前位置之后最近的优先，其次之前的（回看也命中）
    pending.sort((a, b) {
      final da = a.startMs >= aroundMs ? a.startMs - aroundMs : 1 << 40;
      final db = b.startMs >= aroundMs ? b.startMs - aroundMs : 1 << 40;
      if (da != db) return da.compareTo(db);
      return b.startMs.compareTo(a.startMs);
    });
    // 分批：每批 ≤30 条且原文总长 ≤3200 字（gtx 单请求上限内）
    final batches = <List<SubtitleCue>>[];
    var cur = <SubtitleCue>[];
    var chars = 0;
    for (final c in pending) {
      if (cur.isNotEmpty && (cur.length >= 30 || chars + c.text.length > 3200)) {
        batches.add(cur);
        cur = [];
        chars = 0;
      }
      cur.add(c);
      chars += c.text.length + 6;
    }
    if (cur.isNotEmpty) batches.add(cur);

    var failures = 0;
    var next = 0;
    Future<void> worker() async {
      while (next < batches.length) {
        if (cancelled?.call() ?? false) return;
        final batch = batches[next++];
        try {
          final out = await _batch([for (final c in batch) c.text], lang);
          for (var i = 0; i < batch.length; i++) {
            batch[i].translated = i < out.length ? out[i] : '';
            if (batch[i].translated.isNotEmpty) {
              _mem[_key(batch[i].text, lang)] = batch[i].translated;
              done++;
            }
          }
        } catch (_) {
          failures++;
        }
        onProgress?.call(done, cues.length);
      }
    }

    await Future.wait([worker(), worker(), worker()]);
    unawaited(_saveCache());
    return failures;
  }

  static const _sep = '\n@@@\n';

  /// 一批翻译：分隔符拼接一次请求；拆分对不齐时逐句补翻。
  static Future<List<String>> _batch(List<String> texts, String lang) async {
    if (texts.length == 1) {
      final one = await _gtx(texts.first, lang) ??
          await _myMemory(texts.first, lang);
      if (one == null) throw Exception('翻译服务无响应');
      _mem[_key(texts.first, lang)] = one;
      unawaited(_saveCache());
      return [one];
    }
    final joined = texts.join(_sep);
    final out = await _gtx(joined, lang);
    if (out != null) {
      final parts = out.split(RegExp(r'\s*@@@\s*'));
      if (parts.length == texts.length) {
        return [for (final p in parts) p.trim()];
      }
    }
    // 拆分对不齐/批量失败：逐句（仍带缓存，慢但准）
    final results = <String>[];
    for (final t in texts) {
      results.add(await translateOne(t, lang));
    }
    return results;
  }

  static Future<String?> _gtx(String q, String lang) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final uri = Uri.parse('https://translate.googleapis.com'
            '/translate_a/single?client=gtx&sl=auto&tl=$lang&dt=t'
            '&q=${Uri.encodeQueryComponent(q)}');
        final r = await http
            .get(uri, headers: {'User-Agent': 'Mozilla/5.0'})
            .timeout(const Duration(seconds: 15));
        if (r.statusCode != 200) continue;
        final decoded = jsonDecode(utf8.decode(r.bodyBytes));
        final segments = (decoded as List).first as List;
        final buf = StringBuffer();
        for (final seg in segments) {
          buf.write((seg as List).first ?? '');
        }
        final out = buf.toString().trim();
        if (out.isNotEmpty) return out;
      } catch (_) {
        if (attempt == 0) {
          await Future.delayed(const Duration(milliseconds: 600));
        }
      }
    }
    return null;
  }

  static Future<String?> _myMemory(String q, String lang) async {
    try {
      final uri = Uri.parse('https://api.mymemory.translated.net/get'
          '?q=${Uri.encodeQueryComponent(q)}'
          '&langpair=${Uri.encodeQueryComponent('autodetect|$lang')}');
      final r = await http.get(uri).timeout(const Duration(seconds: 12));
      if (r.statusCode != 200) return null;
      final decoded = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
      final out =
          ((decoded['responseData'] as Map?)?['translatedText'] as String?)
              ?.trim();
      if (out == null || out.isEmpty || out.contains('QUERY LENGTH LIMIT')) {
        return null;
      }
      return out;
    } catch (_) {
      return null;
    }
  }
}
