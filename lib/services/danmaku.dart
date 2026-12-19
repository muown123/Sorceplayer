import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 弹幕设置（播放器面板与设置页共用，字段名是契约不要改）。
class DanmakuSettings {
bool enabled;
String apiBase;
String apiKey;
double opacity;
double fontSize;
double speed;
double area;
bool showScroll;
bool showTop;
bool showBottom;
String blockKeywords;
bool antiBlock; // 防挡人：中间区域降透明+密度自适应
bool searchRecord; // 弹幕搜索记录：记录匹配历史（设置页可查看/清空）
bool matchWithYear; // 匹配弹幕携带年份：搜索词带年份
bool pipDanmaku; // 画中画弹幕（系统 PiP 小窗无法叠加弹幕层，开关预留）
bool customApiEnabled; // 自定义弹幕 API（关=用默认弹弹play地址）
String convertMode; // 简繁转换：none/simplified/traditional
bool fixedToScroll; // 固定弹幕（顶/底）转浮动（滚动）
bool skipShortVideo; // 短视频（<10 分钟）不自动加载弹幕

DanmakuSettings({
this.enabled = true,
this.apiBase = 'https://api.dandanplay.net',
this.apiKey = '',
this.opacity = 0.9,
this.fontSize = 16,
this.speed = 1.0,
this.area = 0.5,
this.showScroll = true,
this.showTop = true,
this.showBottom = true,
this.blockKeywords = '',
this.antiBlock = true,
this.searchRecord = true,
this.matchWithYear = false,
this.pipDanmaku = true,
this.customApiEnabled = false,
this.convertMode = 'simplified',
this.fixedToScroll = false,
this.skipShortVideo = false,
});

static const _prefix = 'danmaku_';

static Future<DanmakuSettings> load() async {
try {
final prefs = await SharedPreferences.getInstance();
final s = DanmakuSettings(
enabled: prefs.getBool('${_prefix}enabled')?? true,
apiBase: prefs.getString('${_prefix}apiBase')??
'https://api.dandanplay.net',
apiKey: prefs.getString('${_prefix}apiKey')?? '',
opacity: prefs.getDouble('${_prefix}opacity')?? 0.9,
fontSize: prefs.getDouble('${_prefix}fontSize')?? 16,
speed: prefs.getDouble('${_prefix}speed')?? 1.0,
area: prefs.getDouble('${_prefix}area')?? 0.5,
showScroll: prefs.getBool('${_prefix}showScroll')?? true,
showTop: prefs.getBool('${_prefix}showTop')?? true,
showBottom: prefs.getBool('${_prefix}showBottom')?? true,
blockKeywords: prefs.getString('${_prefix}blockKeywords')?? '',
antiBlock: prefs.getBool('${_prefix}antiBlock')?? true,
searchRecord: prefs.getBool('${_prefix}searchRecord')?? true,
matchWithYear: prefs.getBool('${_prefix}matchWithYear')?? false,
pipDanmaku: prefs.getBool('${_prefix}pipDanmaku')?? true,
customApiEnabled: prefs.getBool('${_prefix}customApiEnabled')?? false,
convertMode: prefs.getString('${_prefix}convertMode')?? 'simplified',
fixedToScroll: prefs.getBool('${_prefix}fixedToScroll')?? false,
skipShortVideo: prefs.getBool('${_prefix}skipShortVideo')?? false,
);
if (s.apiBase.trim().isEmpty) s.apiBase = 'https://api.dandanplay.net';
return s;
} catch (_) {
return DanmakuSettings();
}
}

Future<void> save() async {
try {
final prefs = await SharedPreferences.getInstance();
await Future.wait([
prefs.setBool('${_prefix}enabled', enabled),
prefs.setString('${_prefix}apiBase', apiBase),
prefs.setString('${_prefix}apiKey', apiKey),
prefs.setDouble('${_prefix}opacity', opacity),
prefs.setDouble('${_prefix}fontSize', fontSize),
prefs.setDouble('${_prefix}speed', speed),
prefs.setDouble('${_prefix}area', area),
prefs.setBool('${_prefix}showScroll', showScroll),
prefs.setBool('${_prefix}showTop', showTop),
prefs.setBool('${_prefix}showBottom', showBottom),
prefs.setString('${_prefix}blockKeywords', blockKeywords),
prefs.setBool('${_prefix}antiBlock', antiBlock),
prefs.setBool('${_prefix}searchRecord', searchRecord),
prefs.setBool('${_prefix}matchWithYear', matchWithYear),
prefs.setBool('${_prefix}pipDanmaku', pipDanmaku),
prefs.setBool('${_prefix}customApiEnabled', customApiEnabled),
prefs.setString('${_prefix}convertMode', convertMode),
prefs.setBool('${_prefix}fixedToScroll', fixedToScroll),
prefs.setBool('${_prefix}skipShortVideo', skipShortVideo),
]);
} catch (_) {
// 存失败不打扰播放，下次改动再存
    }
  }

/// 恢复默认设置：清掉全部 danmaku_ 配置（含自定义 API 与屏蔽词），
/// 搜索记录/手动映射/本地导入不在此列。
static Future<DanmakuSettings> resetDefaults() async {
try {
final prefs = await SharedPreferences.getInstance();
for (final k in prefs.getKeys().where(
(k) => k.startsWith(_prefix) &&
!k.startsWith('danmaku_manual_') &&
k != 'danmaku_search_records').toList()) {
await prefs.remove(k);
}
} catch (_) {}
final s = DanmakuSettings();
await s.save();
return s;
}
}

/// 一条弹幕。mode：1=滚动 4=底部 5=顶部（弹弹play/bilibili 口径）。
class DanmakuItem {
double time; // 出现时间（秒）
int mode;
int color; // RGB 整数，如 16777215=白
String text;

DanmakuItem({
required this.time,
required this.mode,
required this.color,
required this.text,
});
}

/// 手动选/低置信候选。
class DanmakuCandidate {
  final Object animeId;
  final String title;
  final double score;
  final int? year;
  final int? episodeCount;
  const DanmakuCandidate({required this.animeId, required this.title,
    required this.score, this.year, this.episodeCount});
}

/// 弹弹play 兼容接口拉弹幕：搜番 → 选集 → 拉评论。
/// 任何失败/无匹配都返回空列表，不抛错、不打扰播放。
class DanmakuService {
static const _timeout = Duration(seconds: 12);

/// 解析集数：第12集 / 第十二集 / E12 / EP12 / Episode 12 /
/// S01E12 / 12集 / 纯数字。解析不出返回 null。
static int? episodeNumber(String ep) {
final s = ep.trim();
if (s.isEmpty) return null;
// 第X集/话/期/回（X 可为中文数字）；第2季第12集只取集
var m = RegExp(r'第\s*([0-9]+|[一二三四五六七八九十百零]+)\s*[集话話期回]')
.firstMatch(s);
if (m!= null) return _parseNum(m.group(1)!);
m = RegExp(r'[Ss][0-9]{1,2}[Ee]([0-9]{1,4})(?![0-9])').firstMatch(s);
if (m != null) return int.tryParse(m.group(1)!);
// EP12 / E12 / Episode 12（E 前不能是字母数字，
// 免得 1080P、H264 之类误判）
m = RegExp(r'(?:^|[^A-Za-z0-9])(?:EP|Episode|E)\s*\.?\s*([0-9]{1,4})(?![0-9])',
caseSensitive: false)
.firstMatch(s);
if (m!= null) return int.tryParse(m.group(1)!);
// 12集 / 12话
m = RegExp(r'(?:^|[^0-9])([0-9]{1,4})\s*[集话話](?![0-9])').firstMatch(s);
if (m!= null) return int.tryParse(m.group(1)!);
// 第12（无后缀）
m = RegExp(r'第\s*([0-9]+|[一二三四五六七八九十百零]+)').firstMatch(s);
if (m!= null) return _parseNum(m.group(1)!);
// 纯数字（短剧集名常见）
m = RegExp(r'^\s*0*([0-9]{1,4})\s*$').firstMatch(s);
if (m!= null) return int.tryParse(m.group(1)!);
return null;
}

static int? _parseNum(String s) {
final n = int.tryParse(s);
if (n!= null) return n;
const digits = {
'零': 0, '一': 1, '二': 2, '三': 3, '四': 4,
'五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
};
var total = 0;
var section = 0;
for (final ch in s.split('')) {
if (digits.containsKey(ch)) {
section = digits[ch]!;
} else if (ch == '十') {
total += (section == 0? 1: section) * 10;
section = 0;
} else if (ch == '百') {
total += (section == 0? 1: section) * 100;
section = 0;
} else {
return null;
}
}
final v = total + section;
return v > 0? v: null;
}

/// 标题清洗（同刮削口径）：去括号内容、季、清晰度/版本标签。
static String cleanTitle(String title) {
var s = title.trim();
s = s.replaceAll(RegExp(r'[\[【(（][^\]】)）]*[\]】)）]'), ' ');
s = s.replaceAll(
RegExp(r'第\s*[0-9一二三四五六七八九十]+\s*季'), ' ');
s = s.replaceAll(RegExp(r'\bSeason\s*[0-9]+\b', caseSensitive: false), ' ');
s = s.replaceAll(RegExp(r'\bS[0-9]{1,2}\b', caseSensitive: false), ' ');
s = s.replaceAll(
RegExp(
r'\b(4K|8K|1080P?|720P?|480P?|HD|UHD|HDR|WEB-?DL|BluRay|BDRip|'
r'H\.?26[45]|HEVC|AVC)\b',
caseSensitive: false),
' ');
s = s.replaceAll(
RegExp(r'(蓝光|高清|超清|国语|粤语|中字|中文|字幕|完结|全集|更新至?\S*|'
r'未删减|删减版|剧场版|特别篇|合集)'),
' ');
s = s.replaceAll(RegExp(r'[\s\-_·:：,，.。!！?？~～|/\\]+'), ' ');
return s.trim();
}

static String _norm(String s) => cleanTitle(s)
.toLowerCase()
.replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff\u3040-\u30ff]'), '');

/// 标题相似度 0~1：完全相等/包含优先，其余用二元组 Dice。
static double _similarity(String a, String b) {
final x = _norm(a);
final y = _norm(b);
if (x.isEmpty || y.isEmpty) return 0;
if (x == y) return 1;
if (x.contains(y) || y.contains(x)) {
final short = x.length < y.length? x.length: y.length;
final long = x.length < y.length? y.length: x.length;
return 0.7 + 0.3 * short / long;
}
Set<String> grams(String s) => s.length < 2
? {s}
: {for (var i = 0; i + 1 < s.length; i++) s.substring(i, i + 2)};
final gx = grams(x);
final gy = grams(y);
final inter = gx.intersection(gy).length;
return 2 * inter / (gx.length + gy.length);
}

static Map<String, String> _headers(DanmakuSettings s) => {
'Accept': 'application/json',
'User-Agent': 'Sorce/1.0 (danmaku)',
if (s.apiKey.trim().isNotEmpty)
'Authorization': 'Bearer ${s.apiKey.trim()}',
};

static String _base(DanmakuSettings s) {
var b = s.customApiEnabled ? s.apiBase.trim() : 'https://api.dandanplay.net';
if (b.isEmpty) b = 'https://api.dandanplay.net';
while (b.endsWith('/')) {
b = b.substring(0, b.length - 1);
}
return b;
}

static Future<Map<String, dynamic>?> _getJson(
DanmakuSettings s, String path) async {
final resp = await http
.get(Uri.parse('${_base(s)}$path'), headers: _headers(s))
.timeout(_timeout);
if (resp.statusCode!= 200) return null;
final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
return decoded is Map<String, dynamic>? decoded: null;
}

  static final _cache = <String, (DateTime, Map<String, dynamic>?)>{};
  static Future<Map<String, dynamic>?> _cached(
      DanmakuSettings s, String path) async {
    final hit = _cache[path];
    if (hit != null &&
        DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) {
      return hit.$2;
    }
    final v = await _getJson(s, path);
    if (_cache.length > 60) _cache.clear();
    _cache[path] = (DateTime.now(), v);
    return v;
  }

  static int? _yearOf(String s) {
    final m = RegExp(r'(19|20)[0-9]{2}').firstMatch(s);
    return m == null ? null : int.tryParse(m.group(0)!);
  }

  static int? _seasonOf(String s) {
    var m = RegExp(r'第\s*([0-9]+|[一二三四五六七八九十]+)\s*季')
        .firstMatch(s);
    if (m != null) return _parseNum(m.group(1)!);
    m = RegExp(r'\b(?:Season|S)\s*([0-9]{1,2})\b', caseSensitive: false)
        .firstMatch(s);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  static String _manualKey(String title) =>
      'danmaku_manual_${_norm(title)}_s${_seasonOf(title) ?? 0}';

  /// 记住手动选择，下次同名同季直接用，不再猜。
  static Future<void> saveManual(String title, DanmakuCandidate c) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_manualKey(title), '${c.animeId}');
    } catch (_) {}
  }

  static double _score(String rawTitle, String keyword, int? epNum,
      Map<String, dynamic> a, String name) {
    var score = _similarity(keyword, name);
    final wantYear = _yearOf(rawTitle);
    final candYear = _yearOf(
        '${a['startDate'] ?? a['year'] ?? a['animeTitle'] ?? ''}');
    if (wantYear != null && candYear != null) {
      score += wantYear == candYear ? 0.08 : -0.28;
    }
    final wantSeason = _seasonOf(rawTitle);
    final candSeason = _seasonOf(name);
    if (wantSeason != null && candSeason != null) {
      score += wantSeason == candSeason ? 0.08 : -0.32;
    } else if (wantSeason != null && wantSeason > 1 && candSeason == null) {
      score -= 0.10;
    }
    final count = a['episodeCount'] is num
        ? (a['episodeCount'] as num).toInt()
        : int.tryParse('${a['episodeCount'] ?? ''}');
    if (epNum != null && count != null && count > 0) {
      score += count >= epNum ? 0.03 : -0.45;
    }
    return score.clamp(0.0, 1.0);
  }

  /// 从指定番拉某一集；集数对不上/时长明显不符返回空+原因，
  /// 绝不拿最后一集或别的集凑数。
  static Future<({List<DanmakuItem> items, String reason})> _fromAnime(
      DanmakuSettings settings, Object animeId, int? epNum,
      double durationSec) async {
    const fail = (items: <DanmakuItem>[], reason: '集数对不上');
    final detail = await _cached(settings, '/api/v2/bangumi/$animeId');
    final bangumi = detail?['bangumi'];
    final episodes =
        bangumi is Map ? bangumi['episodes'] : detail?['episodes'];
    if (episodes is! List || episodes.isEmpty) return fail;
    Map<String, dynamic>? chosen;
    if (epNum != null) {
      var numbered = 0;
      for (final e in episodes) {
        if (e is! Map) continue;
        final map = e.cast<String, dynamic>();
        final t =
            (map['episodeTitle'] ?? map['title'] ?? map['name'] ?? '')
                .toString();
        final n = episodeNumber(t);
        if (n != null) numbered++;
        if (n == epNum) chosen = map;
      }
      if (chosen == null) {
        // 集名大多无编号时才按序号；超界绝不钳到最后一集
        if (numbered < episodes.length ~/ 2 &&
            epNum >= 1 &&
            epNum <= episodes.length) {
          final e = episodes[epNum - 1];
          if (e is Map) chosen = e.cast<String, dynamic>();
        } else {
          return fail;
        }
      }
    } else {
      // 无集数：单集（电影）才自动用，多集不猜第一集
      if (episodes.length != 1) {
        return (items: const <DanmakuItem>[], reason: '未识别集数');
      }
      final e = episodes.first;
      if (e is Map) chosen = e.cast<String, dynamic>();
    }
    final episodeId = chosen?['episodeId'] ?? chosen?['id'];
    if (episodeId == null) return fail;
    final comment = await _cached(
        settings, '/api/v2/comment/$episodeId?withRelated=true');
    final comments = comment?['comments'];
    if (comments is! List || comments.isEmpty) {
      return (items: const <DanmakuItem>[], reason: '该集暂无弹幕');
    }
    final items = <DanmakuItem>[];
    for (final c in comments) {
      if (c is! Map) continue;
      final text = (c['m'] ?? '').toString().trim();
      if (text.isEmpty) continue;
      final parts = (c['p'] ?? '').toString().split(',');
      if (parts.length < 3) continue;
      final time = double.tryParse(parts[0].trim());
      var mode = int.tryParse(parts[1].trim()) ?? 1;
      final color = int.tryParse(parts[2].trim()) ?? 16777215;
      if (time == null || time < 0) continue;
      if (mode == 6) mode = 1;
      if (mode != 1 && mode != 4 && mode != 5) continue;
      items.add(DanmakuItem(
          time: time, mode: mode,
          color: color == 0 ? 16777215 : color, text: text));
    }
    items.sort((a, b) => a.time.compareTo(b.time));
    // 时长校验：弹幕大量落在视频结束之后 = 匹配错集/错片
    if (durationSec > 60 && items.length >= 20) {
      final beyond =
          items.where((i) => i.time > durationSec + 60).length;
      final maxT = items.last.time;
      if ((beyond / items.length > 0.25 && maxT > durationSec * 1.25) ||
          (durationSec < 900 && maxT > durationSec * 2 + 300)) {
        return (items: const <DanmakuItem>[], reason: '弹幕时长与视频不符');
      }
      items.removeWhere((i) => i.time > durationSec + 120);
    }
    return (items: items, reason: '');
  }

  /// 手动选定候选后拉弹幕，并记住选择。
  static Future<({List<DanmakuItem> items, String matchedTitle,
      double confidence, List<DanmakuCandidate> candidates,
      bool needsManual, String reason})> fetchCandidate({
    required String title,
    String episode = '',
    required DanmakuCandidate candidate,
    double durationSec = 0,
  }) async {
    final settings = await DanmakuSettings.load();
    final r = await _fromAnime(
        settings, candidate.animeId, episodeNumber(episode), durationSec);
    if (r.items.isNotEmpty) {
      await saveManual(title, candidate);
      await recordSearch(title, episode, candidate.title);
    }
    return (
      items: r.items,
      matchedTitle: r.items.isEmpty ? '' : candidate.title,
      confidence: 1.0,
      candidates: [candidate],
      needsManual: false,
      reason: r.reason,
    );
  }

  /// 按片名+集名拉弹幕。高置信才自动套；低置信/候选接近时
  /// needsManual=true 并给候选列表，宁可没弹幕也不串台。
  static Future<({List<DanmakuItem> items, String matchedTitle,
      double confidence, List<DanmakuCandidate> candidates,
      bool needsManual, String reason})> fetch({
    required String title,
    String episode = '',
    double durationSec = 0,
  }) async {
    const empty = (
      items: <DanmakuItem>[], matchedTitle: '', confidence: 0.0,
      candidates: <DanmakuCandidate>[], needsManual: false, reason: ''
    );
    try {
      final settings = await DanmakuSettings.load();
      var keyword = cleanTitle(title);
      if (keyword.isEmpty) return empty;
      // 匹配携带年份：搜索词带上标题里的年份，同名片靠年份区分
      if (settings.matchWithYear) {
        final y = _yearOf(title);
        if (y != null && !keyword.contains('$y')) keyword = '$keyword $y';
      }
      final epNum = episodeNumber(episode);

      // 手动映射优先
      try {
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(_manualKey(title));
        if (saved != null && saved.isNotEmpty) {
          final id = int.tryParse(saved) ?? saved;
          final r = await _fromAnime(settings, id, epNum, durationSec);
          if (r.items.isNotEmpty) {
            return (
              items: r.items, matchedTitle: keyword, confidence: 1.0,
              candidates: const <DanmakuCandidate>[],
              needsManual: false, reason: ''
            );
          }
        }
      } catch (_) {}

      // 搜番：原关键词不行再试去年份的变体
      final variants = <String>{
        keyword,
        keyword.replaceAll(RegExp(r'(19|20)[0-9]{2}'), '').trim(),
      }.where((v) => v.isNotEmpty).toList();
      var candidates = <DanmakuCandidate>[];
      for (final kw in variants) {
        final search = await _cached(settings,
            '/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(kw)}');
        final animes = search?['animes'];
        if (animes is! List) continue;
        final list = <DanmakuCandidate>[];
        for (final a in animes) {
          if (a is! Map) continue;
          final map = a.cast<String, dynamic>();
          final name =
              (map['animeTitle'] ?? map['title'] ?? map['name'] ?? '')
                  .toString();
          final id = map['animeId'] ?? map['id'];
          if (name.isEmpty || id == null) continue;
          list.add(DanmakuCandidate(
            animeId: id as Object,
            title: name,
            score: _score(title, keyword, epNum, map, name),
            year: _yearOf('${map['startDate'] ?? map['year'] ?? name}'),
            episodeCount: map['episodeCount'] is num
                ? (map['episodeCount'] as num).toInt()
                : null,
          ));
        }
        list.sort((a, b) => b.score.compareTo(a.score));
        if (list.isNotEmpty &&
            (candidates.isEmpty || list.first.score > candidates.first.score)) {
          candidates = list;
        }
        if (candidates.isNotEmpty && candidates.first.score >= 0.85) break;
      }
      candidates =
          candidates.where((c) => c.score >= 0.25).take(5).toList();
      if (candidates.isEmpty) return empty;
      final best = candidates.first;
      final margin = candidates.length > 1
          ? best.score - candidates[1].score
          : 1.0;
      final confident =
          best.score >= 0.88 || (best.score >= 0.62 && margin >= 0.08);
      if (!confident) {
        return (
          items: const <DanmakuItem>[], matchedTitle: '',
          confidence: best.score, candidates: candidates,
          needsManual: true, reason: '匹配不确定，请手动选择'
        );
      }
      final r =
          await _fromAnime(settings, best.animeId, epNum, durationSec);
      if (r.items.isEmpty) {
        return (
          items: const <DanmakuItem>[], matchedTitle: '',
          confidence: best.score, candidates: candidates,
          needsManual: true, reason: r.reason
        );
      }
      await recordSearch(title, episode, best.title);
      return (
        items: r.items, matchedTitle: best.title,
        confidence: best.score, candidates: candidates,
        needsManual: false, reason: ''
      );
    } catch (_) {
      return empty;
    }
  }


  /// 按设置变换弹幕：简繁转换 + 固定转浮动。返回新列表不改原数据。
  static List<DanmakuItem> transform(
      List<DanmakuItem> items, DanmakuSettings s) {
    if (s.convertMode == 'none' && !s.fixedToScroll) return items;
    return [
      for (final it in items)
        DanmakuItem(
          time: it.time,
          mode: s.fixedToScroll && it.mode != 1 ? 1 : it.mode,
          color: it.color,
          text: ZhConvert.convert(it.text, s.convertMode),
        )
    ];
  }

  static const _recordsKey = 'danmaku_search_records';

  /// 记录一次弹幕搜索/匹配（搜索记录开时）。最多留 50 条。
  static Future<void> recordSearch(
      String title, String episode, String matched) async {
    try {
      final settings = await DanmakuSettings.load();
      if (!settings.searchRecord) return;
      final prefs = await SharedPreferences.getInstance();
      final list = await searchRecords();
      list.insert(0, {
        'title': title,
        'episode': episode,
        'matched': matched,
        'at': DateTime.now().millisecondsSinceEpoch,
      });
      await prefs.setString(
          _recordsKey, jsonEncode(list.take(50).toList()));
    } catch (_) {}
  }

  static Future<List<Map<String, dynamic>>> searchRecords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_recordsKey);
      if (raw == null) return [];
      return [
        for (final e in jsonDecode(raw) as List)
          if (e is Map) e.cast<String, dynamic>()
      ];
    } catch (_) {
      return [];
    }
  }

  static Future<void> clearSearchRecords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_recordsKey);
    } catch (_) {}
  }


/// Emby/Jellyfin 弹幕插件：从播放直链解析服务器+条目 id，
/// 依次试常见插件端点，解析出弹幕才用（没有插件就返回空，
/// 不报错、不挡在线匹配）。api_key 只从直链里取、不落盘。
static Future<List<DanmakuItem>> fromEmbyPlugin(String playUrl) async {
  try {
    final uri = Uri.tryParse(playUrl);
    if (uri == null) return const [];
    final m = RegExp(r'^(.*?)/Videos/([^/]+)/').firstMatch(uri.path);
    if (m == null) return const [];
    final prefix = m.group(1) ?? '';
    final itemId = Uri.decodeComponent(m.group(2)!);
    final key = uri.queryParameters['api_key'] ?? '';
    final origin = '${uri.scheme}://${uri.authority}';
    final paths = [
      '$prefix/Items/$itemId/Danmaku',
      '$prefix/api/danmaku/$itemId',
      '$prefix/Danmaku/$itemId',
      '$prefix/emby/Items/$itemId/Danmaku',
    ];
    for (final path in paths) {
      try {
        final u = Uri.parse('$origin$path').replace(queryParameters: {
          if (key.isNotEmpty) 'api_key': key,
        });
        final resp = await http.get(u, headers: {
          'Accept': 'application/json, text/xml, */*',
          if (key.isNotEmpty) 'X-Emby-Token': key,
        }).timeout(const Duration(seconds: 6));
        if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) continue;
        final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
        final items = DanmakuLocal.parse(body, 'emby.xml');
        if (items.isNotEmpty) return items;
      } catch (_) {}
    }
  } catch (_) {}
  return const [];
}

/// 测试接口连通性，返回中文结果串（设置页直接展示）。
static Future<String> testConnection() async {
try {
final settings = await DanmakuSettings.load();
final resp = await http
.get(
Uri.parse(
'${_base(settings)}/api/v2/search/anime?keyword=${Uri.encodeQueryComponent('测试')}'),
headers: _headers(settings),
)
.timeout(_timeout);
if (resp.statusCode == 200) {
try {
final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
if (decoded is Map && decoded['animes'] is List) {
return '连接成功，弹幕接口可用';
}
} catch (_) {}
return '已连通，但返回格式不像弹弹play 接口，请检查接口地址';
}
if (resp.statusCode == 401 || resp.statusCode == 403) {
return '连接失败（HTTP ${resp.statusCode}）：接口需要有效的 API Key';
}
return '连接失败（HTTP ${resp.statusCode}），请检查接口地址';
} catch (e) {
return '连接失败：网络错误或接口无响应，请检查地址与网络';
}
}
}

/// 中文简繁转换（常用字表，弹幕文本够用；生僻字原样保留）。
/// mode: simplified=转简体，traditional=转繁体，其余不转换。
class ZhConvert {
  static const _pairs =
      '們们這这裡里麼么為为與与國国時时會会過过還还來来個个說说對对開开關关門门問问間间聞闻閱阅隊队隨随難难雙双雜杂離离雲云電电風风飛飞馬马魚鱼鳥鸟龍龙龜龟齊齐齒齿齡龄萬万億亿'
      '彈弹劇剧場场觀观眾众歡欢愛爱淚泪驚惊嚇吓實实際际應应該该讓让給给從从進进遠远運运邊边達达選选適适遲迟點点熱热溫温涼凉乾干淨净髒脏亂乱'
      '書书畫画話话語语讀读寫写聽听見见臉脸頭头髮发體体腳脚腦脑臟脏學学師师長长閉闭題题試试驗验證证識识認认講讲論论議议談谈請请謝谢誰谁車车輪轮轉转輸输郵邮鄉乡鄰邻醫医藥药療疗傷伤買买賣卖錢钱銀银鐵铁鋼钢鑰钥鎖锁鐘钟針针紅红綠绿藍蓝黃黄東东西西';
  static final Map<String, String> _t2s = {
    for (var i = 0; i + 1 < _pairs.length; i += 2)
      _pairs[i]: _pairs[i + 1]
  };
  static final Map<String, String> _s2t = {
    for (var i = 0; i + 1 < _pairs.length; i += 2)
      _pairs[i + 1]: _pairs[i]
  };

  static String convert(String text, String mode) {
    if (mode != 'simplified' && mode != 'traditional') return text;
    final map = mode == 'simplified' ? _t2s : _s2t;
    final buf = StringBuffer();
    for (final ch in text.split('')) {
      buf.write(map[ch] ?? ch);
    }
    return buf.toString();
  }
}

/// 本地弹幕：文件导入（xml/json/ass）+ 同目录同名自动加载。
/// 导入的按标题存 App 文档目录 danmaku_local/，播放时优先于在线 API。
class DanmakuLocal {
  static Future<Directory> _dir() async {
    final base = await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/danmaku_local');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static String _key(String title) =>
      DanmakuService.cleanTitle(title).replaceAll(RegExp(r'[^\w\u4e00-\u9fff]+'), '_');

  /// 解析弹幕文件内容（B站 xml / 弹弹play json / ass），失败返回空。
  static List<DanmakuItem> parse(String content, String fileName) {
    final lower = fileName.toLowerCase();
    try {
      if (lower.endsWith('.xml') || content.contains('<d p=')) {
        return _parseXml(content);
      }
      if (lower.endsWith('.ass') || content.contains('[Events]')) {
        return _parseAss(content);
      }
      return _parseJson(content);
    } catch (_) {
      return const [];
    }
  }

  static List<DanmakuItem> _parseXml(String xml) {
    final items = <DanmakuItem>[];
    final re = RegExp(r'<d\s+p="([^"]*)"[^>]*>(.*?)</d>', dotAll: true);
    for (final m in re.allMatches(xml)) {
      final parts = m.group(1)!.split(',');
      if (parts.length < 4) continue;
      final time = double.tryParse(parts[0].trim());
      var mode = int.tryParse(parts[1].trim()) ?? 1;
      final color = int.tryParse(parts[3].trim()) ?? 16777215;
      final text = m
          .group(2)!
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&quot;', '"')
          .replaceAll('&amp;', '&')
          .trim();
      if (time == null || text.isEmpty) continue;
      if (mode == 6) mode = 1;
      if (mode != 1 && mode != 4 && mode != 5) continue;
      items.add(DanmakuItem(
          time: time, mode: mode,
          color: color == 0 ? 16777215 : color, text: text));
    }
    items.sort((a, b) => a.time.compareTo(b.time));
    return items;
  }

  static List<DanmakuItem> _parseJson(String content) {
    final decoded = jsonDecode(content);
    final List list;
    if (decoded is Map && decoded['comments'] is List) {
      list = decoded['comments'] as List;
    } else if (decoded is List) {
      list = decoded;
    } else {
      return const [];
    }
    final items = <DanmakuItem>[];
    for (final c in list) {
      if (c is! Map) continue;
      final text = (c['m'] ?? c['text'] ?? '').toString().trim();
      if (text.isEmpty) continue;
      double? time;
      var mode = 1;
      var color = 16777215;
      final p = (c['p'] ?? '').toString().split(',');
      if (p.length >= 3) {
        time = double.tryParse(p[0].trim());
        mode = int.tryParse(p[1].trim()) ?? 1;
        color = int.tryParse(p[2].trim()) ?? 16777215;
      } else {
        time = (c['time'] as num?)?.toDouble() ??
            double.tryParse('${c['time'] ?? ''}');
        mode = (c['mode'] as num?)?.toInt() ?? 1;
        color = (c['color'] as num?)?.toInt() ?? 16777215;
      }
      if (time == null) continue;
      if (mode == 6) mode = 1;
      if (mode != 1 && mode != 4 && mode != 5) continue;
      items.add(DanmakuItem(
          time: time, mode: mode,
          color: color == 0 ? 16777215 : color, text: text));
    }
    items.sort((a, b) => a.time.compareTo(b.time));
    return items;
  }

  static List<DanmakuItem> _parseAss(String ass) {
    final items = <DanmakuItem>[];
    for (final line in ass.split('\n')) {
      if (!line.startsWith('Dialogue:')) continue;
      final fields = line.substring(9).split(',');
      if (fields.length < 10) continue;
      final start = fields[1].trim().split(':');
      if (start.length != 3) continue;
      final time = (int.tryParse(start[0]) ?? 0) * 3600 +
          (int.tryParse(start[1]) ?? 0) * 60 +
          (double.tryParse(start[2]) ?? 0);
      var text = fields.sublist(9).join(',');
      text = text
          .replaceAll(RegExp(r'\{[^}]*\}'), '')
          .replaceAll(r'\N', ' ')
          .trim();
      if (text.isEmpty) continue;
      items.add(DanmakuItem(
          time: time.toDouble(), mode: 1, color: 16777215, text: text));
    }
    items.sort((a, b) => a.time.compareTo(b.time));
    return items;
  }

  /// 导入弹幕文件并绑定标题，返回条数（0=解析失败）。
  static Future<int> importForTitle(
      String title, String fileName, String content) async {
    final items = parse(content, fileName);
    if (items.isEmpty) return 0;
    final d = await _dir();
    final f = File('${d.path}/${_key(title)}.json');
    await f.writeAsString(jsonEncode({
      'title': title,
      'fileName': fileName,
      'items': [
        for (final it in items)
          {'time': it.time, 'mode': it.mode, 'color': it.color, 'text': it.text}
      ],
    }));
    return items.length;
  }

  /// 已导入列表：[(标题, 文件名, 条数)]。
  static Future<List<({String title, String fileName, int count})>>
      listImported() async {
    try {
      final d = await _dir();
      final out = <({String title, String fileName, int count})>[];
      await for (final e in d.list()) {
        if (e is! File || !e.path.endsWith('.json')) continue;
        try {
          final j = jsonDecode(await e.readAsString()) as Map;
          out.add((
            title: '${j['title'] ?? ''}',
            fileName: '${j['fileName'] ?? ''}',
            count: (j['items'] as List?)?.length ?? 0,
          ));
        } catch (_) {}
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static Future<void> deleteImported(String title) async {
    try {
      final d = await _dir();
      final f = File('${d.path}/${_key(title)}.json');
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// 按标题取已导入弹幕，没有返回空。
  static Future<List<DanmakuItem>> forTitle(String title) async {
    try {
      final d = await _dir();
      final f = File('${d.path}/${_key(title)}.json');
      if (!await f.exists()) return const [];
      final j = jsonDecode(await f.readAsString()) as Map;
      return [
        for (final e in (j['items'] as List? ?? const []))
          if (e is Map)
            DanmakuItem(
              time: (e['time'] as num?)?.toDouble() ?? 0,
              mode: (e['mode'] as num?)?.toInt() ?? 1,
              color: (e['color'] as num?)?.toInt() ?? 16777215,
              text: '${e['text'] ?? ''}',
            )
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 同目录同名弹幕：本地视频文件旁的 同名.xml/.json/.ass。
  static Future<List<DanmakuItem>> besideVideo(String videoPath) async {
    try {
      final dot = videoPath.lastIndexOf('.');
      if (dot <= 0) return const [];
      final stem = videoPath.substring(0, dot);
      for (final ext in ['.xml', '.json', '.ass', '.danmaku.xml']) {
        final f = File('$stem$ext');
        if (await f.exists()) {
          final items = parse(await f.readAsString(), '$stem$ext');
          if (items.isNotEmpty) return items;
        }
      }
    } catch (_) {}
    return const [];
  }
}
