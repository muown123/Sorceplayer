import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 一条弹幕 API（弹弹 Play 兼容接口）。可添加多条：
/// 每条可单独启用/停用；合并查询开时所有启用的并发查询、
/// 结果合并去重，关时按列表顺序依次尝试（前一条无结果
/// 才试下一条）。「单独使用」即只启用这一条。
class DanmakuApi {
String id;
String name;
String baseUrl;
String apiKey;
bool enabled;

DanmakuApi({
required this.id,
required this.name,
required this.baseUrl,
this.apiKey = '',
this.enabled = true,
});

/// 规范化地址：补协议、去尾斜杠；空返回空。
static String normalizeBase(String raw) {
var b = raw.trim();
if (b.isEmpty) return '';
if (!b.startsWith('http://') && !b.startsWith('https://')) {
b = 'https://$b';
}
while (b.endsWith('/')) {
b = b.substring(0, b.length - 1);
}
return b;
}

String get base => normalizeBase(baseUrl);

Map<String, dynamic> toJson() => {
'id': id,
'name': name,
'baseUrl': baseUrl,
'apiKey': apiKey,
'enabled': enabled,
};

factory DanmakuApi.fromJson(Map<String, dynamic> j) => DanmakuApi(
id: '${j['id'] ?? ''}',
name: '${j['name'] ?? ''}',
baseUrl: '${j['baseUrl'] ?? j['apiBase'] ?? ''}',
apiKey: '${j['apiKey'] ?? ''}',
enabled: j['enabled'] != false,
);
}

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
bool antiBlock; // 防挡人：中间人脸带不排弹幕+密度自适应
bool searchRecord; // 弹幕搜索记录：记录匹配历史（设置页可查看/清空）
bool matchWithYear; // 匹配弹幕携带年份：搜索词带年份
bool pipDanmaku; // 画中画弹幕（系统 PiP 小窗无法叠加弹幕层，开关预留）
bool customApiEnabled; // 自定义弹幕 API（关=用默认弹弹play地址）
List<DanmakuApi> apis; // 多条弹幕 API（旧单条 apiBase/apiKey 自动迁入）
bool mergeApis; // 合并查询：启用的 API 并发查询合并；关=按顺序依次尝试
String convertMode; // 简繁转换：none/simplified/traditional
bool fixedToScroll; // 固定弹幕（顶/底）转浮动（滚动）
bool skipShortVideo; // 短视频（<10 分钟）不自动加载弹幕
double delaySec; // 延迟显示（秒，正=晚出，负=提前）
double strokeWidth; // 描边大小 0~3
double spacing; // 间距大小（行距倍率 0.5~2）
String fontFamily; // 弹幕字体：default/monospace/serif
String colorMode; // 弹幕颜色：auto=原色，其余强制单色

DanmakuSettings({
this.enabled = true,
this.apiBase = 'https://api.dandanplay.net',
this.apiKey = '',
this.opacity = 0.95,
this.fontSize = 18,
this.speed = 1.0,
this.area = 0.6,
this.showScroll = true,
this.showTop = true,
this.showBottom = true,
this.blockKeywords = '',
this.antiBlock = true,
this.searchRecord = true,
this.matchWithYear = false,
this.pipDanmaku = true,
this.customApiEnabled = false,
List<DanmakuApi>? apis,
this.mergeApis = true,
this.convertMode = 'simplified',
this.fixedToScroll = false,
this.skipShortVideo = false,
this.delaySec = 0,
this.strokeWidth = 2.0,
this.spacing = 0.95,
this.fontFamily = 'default',
this.colorMode = 'auto',
}) : apis = apis ?? [];

static const _prefix = 'danmaku_';
static const defaultBase = 'https://api.dandanplay.net';

/// 实际参与查询的 API 列表：自定义关/没有启用的自定义
/// API 时只用默认弹弹play 地址（带旧单条 Key 兼容）。
List<DanmakuApi> get activeApis {
if (!customApiEnabled) {
return [
DanmakuApi(
id: 'default', name: '默认（弹弹play）',
baseUrl: defaultBase, apiKey: apiKey)
];
}
final on = apis.where((a) => a.enabled && a.base.isNotEmpty).toList();
if (on.isNotEmpty) return on;
return [
DanmakuApi(
id: 'default', name: '默认（弹弹play）',
baseUrl: defaultBase, apiKey: apiKey)
];
}

static Future<DanmakuSettings> load() async {
try {
final prefs = await SharedPreferences.getInstance();
final s = DanmakuSettings(
enabled: prefs.getBool('${_prefix}enabled')?? true,
apiBase: prefs.getString('${_prefix}apiBase')??
'https://api.dandanplay.net',
apiKey: prefs.getString('${_prefix}apiKey')?? '',
opacity: prefs.getDouble('${_prefix}opacity')?? 0.95,
fontSize: prefs.getDouble('${_prefix}fontSize')?? 18,
speed: prefs.getDouble('${_prefix}speed')?? 1.0,
area: prefs.getDouble('${_prefix}area')?? 0.6,
showScroll: prefs.getBool('${_prefix}showScroll')?? true,
showTop: prefs.getBool('${_prefix}showTop')?? true,
showBottom: prefs.getBool('${_prefix}showBottom')?? true,
blockKeywords: prefs.getString('${_prefix}blockKeywords')?? '',
antiBlock: prefs.getBool('${_prefix}antiBlock')?? true,
searchRecord: prefs.getBool('${_prefix}searchRecord')?? true,
matchWithYear: prefs.getBool('${_prefix}matchWithYear')?? false,
pipDanmaku: prefs.getBool('${_prefix}pipDanmaku')?? true,
customApiEnabled: prefs.getBool('${_prefix}customApiEnabled')?? false,
mergeApis: prefs.getBool('${_prefix}mergeApis')?? true,
convertMode: prefs.getString('${_prefix}convertMode')?? 'simplified',
fixedToScroll: prefs.getBool('${_prefix}fixedToScroll')?? false,
skipShortVideo: prefs.getBool('${_prefix}skipShortVideo')?? false,
delaySec: prefs.getDouble('${_prefix}delaySec')?? 0,
strokeWidth: prefs.getDouble('${_prefix}strokeWidth')?? 2.0,
spacing: prefs.getDouble('${_prefix}spacing')?? 0.95,
fontFamily: prefs.getString('${_prefix}fontFamily')?? 'default',
colorMode: prefs.getString('${_prefix}colorMode')?? 'auto',
);
if (s.apiBase.trim().isEmpty) s.apiBase = 'https://api.dandanplay.net';
// 多条 API 清单；没有时把旧单条（apiBase/apiKey）迁入一条，
// 旧用户填过的地址/Key 不丢。
s.apis = (prefs.getStringList('${_prefix}apis_v1') ?? const [])
.map((raw) {
try {
return DanmakuApi.fromJson(
jsonDecode(raw) as Map<String, dynamic>);
} catch (_) {
return null;
}
})
.whereType<DanmakuApi>()
.where((a) => a.base.isNotEmpty)
.toList();
for (var i = 0; i < s.apis.length; i++) {
if (s.apis[i].id.isEmpty) {
s.apis[i].id = 'api_${s.apis[i].base.hashCode}_$i';
}
if (s.apis[i].name.trim().isEmpty) {
s.apis[i].name =
Uri.tryParse(s.apis[i].base)?.host ?? '弹幕 API ${i + 1}';
}
}
if (s.apis.isEmpty &&
(s.customApiEnabled ||
DanmakuApi.normalizeBase(s.apiBase) != defaultBase ||
s.apiKey.trim().isNotEmpty)) {
s.apis = [
DanmakuApi(
id: 'legacy',
name: Uri.tryParse(DanmakuApi.normalizeBase(s.apiBase))?.host ??
'弹幕 API',
baseUrl: s.apiBase,
apiKey: s.apiKey,
)
];
}
return s;
} catch (_) {
return DanmakuSettings();
}
}

Future<void> save() async {
try {
// 旧单条字段镜像第一条启用的 API，老版本/其它入口读到的
// 仍是当前主 API。
final firstOn = apis.where((a) => a.enabled && a.base.isNotEmpty);
if (firstOn.isNotEmpty) {
apiBase = firstOn.first.base;
apiKey = firstOn.first.apiKey;
}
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
prefs.setBool('${_prefix}mergeApis', mergeApis),
prefs.setStringList('${_prefix}apis_v1',
apis.map((a) => jsonEncode(a.toJson())).toList()),
prefs.setString('${_prefix}convertMode', convertMode),
prefs.setBool('${_prefix}fixedToScroll', fixedToScroll),
prefs.setBool('${_prefix}skipShortVideo', skipShortVideo),
prefs.setDouble('${_prefix}delaySec', delaySec),
prefs.setDouble('${_prefix}strokeWidth', strokeWidth),
prefs.setDouble('${_prefix}spacing', spacing),
prefs.setString('${_prefix}fontFamily', fontFamily),
prefs.setString('${_prefix}colorMode', colorMode),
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
!k.startsWith('danmaku_keyword_') &&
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

  /// 候选来自哪条弹幕 API（多 API 合并时手动选必须回原 API 拉）。
  final String apiId;
  final String apiName;
  const DanmakuCandidate({required this.animeId, required this.title,
    required this.score, this.year, this.episodeCount,
    this.apiId = '', this.apiName = ''});
}

/// 单条弹幕源（API）本次匹配状态，播放页弹幕面板逐条展示。
class DanmakuApiStatus {
  final String apiId;
  final String apiName;
  final String status;
  const DanmakuApiStatus(this.apiId, this.apiName, this.status);
}

typedef _FetchResult = ({List<DanmakuItem> items, String matchedTitle,
    double confidence, List<DanmakuCandidate> candidates,
    bool needsManual, String reason,
    List<DanmakuApiStatus> apiStatuses});

/// 弹弹play 兼容接口拉弹幕：搜番 → 选集 → 拉评论。
/// 任何失败/无匹配都返回空列表，不抛错、不打扰播放。
class DanmakuService {
static const _timeout = Duration(seconds: 9);
// 复用同一 Client 保活连接：搜番→详情→评论三连请求
// 不再每请求新建连接+TLS 握手，识别明显变快
static final _client = http.Client();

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
// 文件名式标题（本地文件/播放链接）：去扩展名、季集标记、
// 发布组/音频编码等标签，只留片名供自动识别匹配。
s = s.replaceAll(
RegExp(r'\.(mkv|mp4|mov|avi|ts|m2ts|flv|webm|rmvb|wmv)$',
caseSensitive: false),
' ');
s = s.replaceAll(RegExp(r'[Ss][0-9]{1,2}[Ee][0-9]{1,4}'), ' ');
s = s.replaceAll(
RegExp(r'第\s*[0-9一二三四五六七八九十百零]+\s*[集话話期回]'), ' ');
s = s.replaceAll(
RegExp(
r'\b(AAC|AC3|EAC3|DTS|TrueHD|Atmos|FLAC|MP3|10bit|8bit|'
r'WEB-?RIP|HDTV|DVDRip|REMUX|PROPER|REPACK|AMZN|NF|DSNP|'
r'HMAX|ATVP|iQIYI|YOUKU|B-Global|Baha)\b',
caseSensitive: false),
' ');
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

static Map<String, String> _headers(DanmakuApi api) => {
'Accept': 'application/json',
'User-Agent': 'Sorce/1.0 (danmaku)',
if (api.apiKey.trim().isNotEmpty)
'Authorization': 'Bearer ${api.apiKey.trim()}',
};

static Future<Map<String, dynamic>?> _getJson(
DanmakuApi api, String path) async {
final resp = await _client
.get(Uri.parse('${api.base}$path'), headers: _headers(api))
.timeout(_timeout);
if (resp.statusCode!= 200) return null;
final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
return decoded is Map<String, dynamic>? decoded: null;
}

  // 缓存键带 API 地址：多 API 同路径（同 animeId）不能串。
  static final _cache = <String, (DateTime, Map<String, dynamic>?)>{};
  static Future<Map<String, dynamic>?> _cached(
      DanmakuApi api, String path) async {
    final key = '${api.base}|$path';
    final hit = _cache[key];
    if (hit != null &&
        DateTime.now().difference(hit.$1) < const Duration(minutes: 10)) {
      return hit.$2;
    }
    final v = await _getJson(api, path);
    if (_cache.length > 120) _cache.clear();
    _cache[key] = (DateTime.now(), v);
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
    // S02E03：季号后紧跟 E，旧正则要求词边界认不出，
    // 集名带季号时整季串到第一季弹幕，必须先认这种。
    m = RegExp(r'(?:^|[^A-Za-z0-9])S([0-9]{1,2})E[0-9]{1,4}(?![0-9])',
            caseSensitive: false)
        .firstMatch(s);
    if (m != null) return int.tryParse(m.group(1)!);
    m = RegExp(r'\b(?:Season|S)\s*([0-9]{1,2})\b', caseSensitive: false)
        .firstMatch(s);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  /// 本集所属季：集名季号优先（第2季第3集/S02E03），
  /// 集名没有再看标题（源把每季列单独作品时标题带季号）。
  /// 匹配/手动映射/搜索词/本地弹幕的键都以它为准，不串季。
  static int? seasonOfTitleEpisode(String title, String episode) =>
      _seasonOf(episode) ?? _seasonOf(title);

  static String _manualKey(String title, [String episode = '']) =>
      'danmaku_manual_${_norm(title)}'
      '_s${seasonOfTitleEpisode(title, episode) ?? 0}';

  /// 记住手动选择，下次同名同季直接用，不再猜。
  /// 季号以标题+集名为准：第2季手动选的不会套到第1季。
  static Future<void> saveManual(String title, DanmakuCandidate c,
      {String episode = ''}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _manualKey(title, episode), '${c.apiId}|${c.animeId}');
    } catch (_) {}
  }

  static double _score(String rawTitle, String keyword, int? epNum,
      Map<String, dynamic> a, String name,
      {int? wantSeason}) {
    var score = _similarity(keyword, name);
    final wantYear = _yearOf(rawTitle);
    final candYear = _yearOf(
        '${a['startDate'] ?? a['year'] ?? a['animeTitle'] ?? ''}');
    if (wantYear != null && candYear != null) {
      score += wantYear == candYear ? 0.08 : -0.28;
    }
    final season = wantSeason ?? _seasonOf(rawTitle);
    final candSeason = _seasonOf(name);
    if (season != null && candSeason != null) {
      // 明确不同季：扣到自动匹配门槛之下，宁可手动选不串季
      // （旧 -0.32 时同名满分仍能过 0.72 自动套错季）。
      score += season == candSeason ? 0.08 : -0.55;
    } else if (season != null && season > 1 && candSeason == null) {
      // 要第2季+、候选没季号：弹弹play 口径多半是第一季，
      // 重扣防自动套上；真只有合集条目时走手动选择。
      score -= 0.30;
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
      DanmakuApi api, Object animeId, int? epNum,
      double durationSec) async {
    const fail = (items: <DanmakuItem>[], reason: '集数对不上');
    final detail = await _cached(api, '/api/v2/bangumi/$animeId');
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
        api, '/api/v2/comment/$episodeId?withRelated=true');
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

  static const _emptyResult = (
    items: <DanmakuItem>[], matchedTitle: '', confidence: 0.0,
    candidates: <DanmakuCandidate>[], needsManual: false, reason: '',
    apiStatuses: <DanmakuApiStatus>[]
  );

  static String _autoKey(String title, int? season) =>
      'danmaku_auto_${_norm(title)}_s${season ?? 0}';

  static void unawaitedSaveAuto(String title, int? season,
      DanmakuApi api, DanmakuCandidate best) {
    () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_autoKey(title, season),
            '${api.id}|${best.animeId}|${best.title}');
      } catch (_) {}
    }();
  }

  static DanmakuApiStatus _status(DanmakuApi api, String status) =>
      DanmakuApiStatus(api.id, api.name, status);

  /// 每部片单独配置的弹幕搜索词（播放页弹幕面板里改，记住）。
  static String _keywordKey(String title, [String episode = '']) =>
      'danmaku_keyword_${_norm(title)}'
      '_s${seasonOfTitleEpisode(title, episode) ?? 0}';

  static Future<String> loadKeyword(String title,
      {String episode = ''}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final hit = prefs.getString(_keywordKey(title, episode));
      if (hit != null && hit.isNotEmpty) return hit;
      // 旧版键只带标题季号：集名带季号时回退读一次旧词，
      // 不让已配好的搜索词凭空消失（新保存写新键）。
      if (episode.isNotEmpty) {
        return prefs.getString(_keywordKey(title)) ?? '';
      }
      return '';
    } catch (_) {
      return '';
    }
  }

  static Future<void> saveKeyword(String title, String keyword,
      {String episode = ''}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final kw = keyword.trim();
      if (kw.isEmpty || kw == cleanTitle(title)) {
        await prefs.remove(_keywordKey(title, episode));
      } else {
        await prefs.setString(_keywordKey(title, episode), kw);
      }
    } catch (_) {}
  }

  /// 按 id 找 API（手动映射/候选回原 API 用）；找不到返回 null。
  static DanmakuApi? _apiById(DanmakuSettings settings, String id) {
    if (id.isEmpty) return null;
    for (final a in settings.apis) {
      if (a.id == id) return a;
    }
    if (id == 'default') return settings.activeApis.first;
    return null;
  }

  /// 手动选定候选后拉弹幕，并记住选择（连同来源 API）。
  static Future<_FetchResult> fetchCandidate({
    required String title,
    String episode = '',
    required DanmakuCandidate candidate,
    double durationSec = 0,
  }) async {
    final settings = await DanmakuSettings.load();
    final api = _apiById(settings, candidate.apiId) ??
        settings.activeApis.first;
    final r = await _fromAnime(
        api, candidate.animeId,
        episodeNumber(episode) ?? episodeNumber(title), durationSec);
    if (r.items.isNotEmpty) {
      await saveManual(title, candidate, episode: episode);
      await recordSearch(title, episode, candidate.title);
    }
    return (
      items: r.items,
      matchedTitle: r.items.isEmpty ? '' : candidate.title,
      confidence: 1.0,
      candidates: [candidate],
      needsManual: false,
      reason: r.reason,
      apiStatuses: [
        _status(api, r.items.isEmpty
            ? '弹幕匹配失败${r.reason.isEmpty ? '' : '：${r.reason}'}'
            : '已匹配 ${r.items.length} 条 · ${candidate.title}'),
      ],
    );
  }

  /// 单条 API 内按片名+集数匹配。严格门槛：高置信才自动套，
  /// 低置信/候选接近 needsManual，宁可没弹幕也不错配串台。
  static Future<_FetchResult> _fetchFromApi(
    DanmakuApi api, {
    required String title,
    required String keyword,
    required int? epNum,
    required double durationSec,
    int? season,
  }) async {
    try {
      // 搜番变体：带季号的先搜（第2季只搜片名，接口常只回
      // 第一季条目，靠扣分防串不如直接把对季搜出来），
      // 再试原关键词、去年份变体。
      final seasonKw = season != null &&
              season > 1 &&
              _seasonOf(keyword) == null
          ? '$keyword 第$season季'
          : '';
      final variants = <String>{
        if (seasonKw.isNotEmpty) seasonKw,
        keyword,
        keyword.replaceAll(RegExp(r'(19|20)[0-9]{2}'), '').trim(),
      }.where((v) => v.isNotEmpty).toList();
      var candidates = <DanmakuCandidate>[];
      var searchOk = false;
      // 变体并发搜（旧串行：带季号→原词→去年份逐个等，
      // 慢接口时识别要等两三轮往返）
      final searches = await Future.wait([
        for (final kw in variants)
          _cached(api,
              '/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(kw)}')
              .catchError((_) => null),
      ]);
      for (final search in searches) {
        final animes = search?['animes'];
        if (animes is! List) continue;
        searchOk = true;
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
            score: _score(title, keyword, epNum, map, name, wantSeason: season),
            year: _yearOf('${map['startDate'] ?? map['year'] ?? name}'),
            episodeCount: map['episodeCount'] is num
                ? (map['episodeCount'] as num).toInt()
                : null,
            apiId: api.id,
            apiName: api.name,
          ));
        }
        list.sort((a, b) => b.score.compareTo(a.score));
        if (list.isNotEmpty &&
            (candidates.isEmpty || list.first.score > candidates.first.score)) {
          candidates = list;
        }
      }
      candidates =
          candidates.where((c) => c.score >= 0.25).take(5).toList();
      if (candidates.isEmpty) {
        return (
          items: const <DanmakuItem>[], matchedTitle: '',
          confidence: 0.0, candidates: const <DanmakuCandidate>[],
          needsManual: false,
          reason: searchOk ? '' : '弹幕匹配失败',
          apiStatuses: [
            _status(api, searchOk ? '未匹配到弹幕' : '弹幕匹配失败')
          ],
        );
      }
      final best = candidates.first;
      final margin = candidates.length > 1
          ? best.score - candidates[1].score
          : 1.0;
      // 严格匹配防错配：同名不同年/不同季靠 _score 已扣分，
      // 这里再要求绝对分与领先幅度都够才自动加载。
      final confident =
          best.score >= 0.90 || (best.score >= 0.72 && margin >= 0.12);
      if (!confident) {
        return (
          items: const <DanmakuItem>[], matchedTitle: '',
          confidence: best.score, candidates: candidates,
          needsManual: true, reason: '匹配不确定，请手动选择',
          apiStatuses: [_status(api, '匹配不确定，请手动选择')],
        );
      }
      final r = await _fromAnime(api, best.animeId, epNum, durationSec);
      if (r.items.isEmpty) {
        return (
          items: const <DanmakuItem>[], matchedTitle: '',
          confidence: best.score, candidates: candidates,
          needsManual: true, reason: r.reason,
          apiStatuses: [
            _status(api, '弹幕匹配失败${r.reason.isEmpty ? '' : '：${r.reason}'}')
          ],
        );
      }
      // 记住自动匹配（片名+季→apiId|animeId|匹配名），
      // 下次同片跳过搜番直拉详情+评论；预拉下一集评论
      // 进缓存，切集弹幕秒出。
      unawaitedSaveAuto(title, season, api, best);
      if (epNum != null) {
        _fromAnime(api, best.animeId, epNum + 1, 0)
            .catchError((_) => (items: <DanmakuItem>[], reason: ''));
      }
      return (
        items: r.items, matchedTitle: best.title,
        confidence: best.score, candidates: candidates,
        needsManual: false, reason: '',
        apiStatuses: [
          _status(api, '已匹配 ${r.items.length} 条 · ${best.title}')
        ],
      );
    } catch (_) {
      return (
        items: const <DanmakuItem>[], matchedTitle: '',
        confidence: 0.0, candidates: const <DanmakuCandidate>[],
        needsManual: false, reason: '弹幕匹配失败',
        apiStatuses: [_status(api, '弹幕匹配失败')],
      );
    }
  }

  /// 按片名+集名自动识别并拉弹幕（播放中自动加载走这里）。
  /// 多 API：合并查询开=启用的并发查、弹幕合并去重（只合并
  /// 匹配到同一部作品的，防不同片混弹幕）；关=按列表顺序
  /// 依次尝试，前一条无结果才试下一条。
  static Future<_FetchResult> fetch({
    required String title,
    String episode = '',
    double durationSec = 0,
    String keywordOverride = '',
  }) async {
    try {
      final settings = await DanmakuSettings.load();
      // 面板里配置的搜索词优先；没配再用记住的/自动清洗标题
      var keyword = keywordOverride.trim();
      if (keyword.isEmpty) {
        keyword = await loadKeyword(title, episode: episode);
      }
      final customKeyword = keyword.isNotEmpty;
      if (keyword.isEmpty) keyword = cleanTitle(title);
      if (keyword.isEmpty) return _emptyResult;
      // 匹配携带年份：搜索词带上标题里的年份，同名片靠年份区分
      // （用户自配搜索词时原样用，不再添年份）
      if (!customKeyword && settings.matchWithYear) {
        final y = _yearOf(title);
        if (y != null && !keyword.contains('$y')) keyword = '$keyword $y';
      }
      // 集数：集名优先，集名没有再从标题里认（文件名式标题）
      final epNum = episodeNumber(episode) ?? episodeNumber(title);
      // 季号：集名优先、标题兜底，匹配全程带季不串季
      final season = seasonOfTitleEpisode(title, episode);
      final apis = settings.activeApis;

      // 手动映射优先（存的是 apiId|animeId；旧版只有 animeId
      // 时逐条 API 试，拉到为止）
      try {
        final prefs = await SharedPreferences.getInstance();
        final saved = customKeyword
            ? null
            : prefs.getString(_manualKey(title, episode)) ??
                // 旧版键只带标题季号，回退读一次
                prefs.getString(_manualKey(title));
        if (saved != null && saved.isNotEmpty) {
          final sep = saved.indexOf('|');
          final savedApiId = sep > 0 ? saved.substring(0, sep) : '';
          final savedIdRaw = sep > 0 ? saved.substring(sep + 1) : saved;
          final id = int.tryParse(savedIdRaw) ?? savedIdRaw;
          final tryApis = <DanmakuApi>[
            if (_apiById(settings, savedApiId) != null)
              _apiById(settings, savedApiId)!,
            ...apis.where((a) => a.id != savedApiId),
          ];
          for (final api in tryApis) {
            final r = await _fromAnime(api, id, epNum, durationSec);
            if (r.items.isNotEmpty) {
              return (
                items: r.items, matchedTitle: keyword, confidence: 1.0,
                candidates: const <DanmakuCandidate>[],
                needsManual: false, reason: '',
                apiStatuses: [
                  _status(api, '已匹配 ${r.items.length} 条（手动选择）'),
                  for (final a in apis)
                    if (a.id != api.id) _status(a, '未尝试'),
                ],
              );
            }
            // 指定了来源 API 就只认它，不拿别的 API 的同 id 凑
            if (savedApiId.isNotEmpty) break;
          }
        }
      } catch (_) {}

      // 自动匹配记忆：上次高置信匹配过的同片同季，跳过
      // 搜番直拉（自定义搜索词时不用，避免盖掉用户词）
      if (!customKeyword) {
        try {
          final prefs = await SharedPreferences.getInstance();
          final savedAuto = prefs.getString(_autoKey(title, season));
          if (savedAuto != null && savedAuto.isNotEmpty) {
            final parts = savedAuto.split('|');
            if (parts.length >= 3) {
              final api = _apiById(settings, parts[0]);
              if (api != null) {
                final id = int.tryParse(parts[1]) ?? parts[1];
                final r = await _fromAnime(api, id, epNum, durationSec);
                if (r.items.isNotEmpty) {
                  if (epNum != null) {
                    _fromAnime(api, id, epNum + 1, 0).catchError(
                        (_) => (items: <DanmakuItem>[], reason: ''));
                  }
                  return (
                    items: r.items, matchedTitle: parts[2],
                    confidence: 1.0,
                    candidates: const <DanmakuCandidate>[],
                    needsManual: false, reason: '',
                    apiStatuses: [
                      _status(api, '已匹配 ${r.items.length} 条 · ${parts[2]}'),
                      for (final a in apis)
                        if (a.id != api.id) _status(a, '未尝试'),
                    ],
                  );
                }
                // 记忆失效（条目被删/集数对不上）：清掉走正常搜
                await prefs.remove(_autoKey(title, season));
              }
            }
          }
        } catch (_) {}
      }

      if (!settings.mergeApis || apis.length == 1) {
        // 顺序尝试（切换模式）：第一条有弹幕就用它
        _FetchResult? fallback;
        final statuses = <DanmakuApiStatus>[];
        for (final api in apis) {
          final r = await _fetchFromApi(api,
              title: title, keyword: keyword,
              epNum: epNum, durationSec: durationSec, season: season);
          statuses.addAll(r.apiStatuses);
          if (r.items.isNotEmpty) {
            await recordSearch(title, episode, r.matchedTitle);
            return (
              items: r.items, matchedTitle: r.matchedTitle,
              confidence: r.confidence, candidates: r.candidates,
              needsManual: r.needsManual, reason: r.reason,
              apiStatuses: [
                ...statuses,
                for (final a in apis.skip(statuses.length))
                  _status(a, '未尝试（顺序模式）'),
              ],
            );
          }
          if (fallback == null ||
              r.candidates.length > fallback.candidates.length) {
            fallback = r;
          }
        }
        final fb = fallback;
        if (fb == null) return _emptyResult;
        return (
          items: fb.items, matchedTitle: fb.matchedTitle,
          confidence: fb.confidence, candidates: fb.candidates,
          needsManual: fb.needsManual, reason: fb.reason,
          apiStatuses: statuses,
        );
      }

      // 合并查询：并发查所有启用的 API
      final results = await Future.wait([
        for (final api in apis)
          _fetchFromApi(api,
              title: title, keyword: keyword,
              epNum: epNum, durationSec: durationSec, season: season),
      ]);
      final hits = results.where((r) => r.items.isNotEmpty).toList()
        ..sort((a, b) => b.confidence.compareTo(a.confidence));
      // 候选合并（按 来源API+animeId 去重，分数排序）
      final candSeen = <String>{};
      final candidates = <DanmakuCandidate>[
        for (final r in results)
          for (final c in r.candidates)
            if (candSeen.add('${c.apiId}|${c.animeId}')) c,
      ]..sort((a, b) => b.score.compareTo(a.score));
      if (hits.isEmpty) {
        final needsManual = results.any((r) => r.needsManual);
        final reasons = <String>{
          for (final r in results)
            if (r.reason.isNotEmpty) r.reason,
        };
        return (
          items: const <DanmakuItem>[],
          matchedTitle: '',
          confidence: candidates.isEmpty ? 0.0 : candidates.first.score,
          candidates: candidates.take(8).toList(),
          needsManual: needsManual && candidates.isNotEmpty,
          reason: reasons.join('；'),
          apiStatuses: [for (final r in results) ...r.apiStatuses],
        );
      }
      // 只合并匹配到同一部作品的 API 结果：以置信最高者为准，
      // 匹配名明显不同的丢弃，防同名不同片弹幕混进来。
      final main = hits.first;
      final merged = <DanmakuItem>[];
      final itemSeen = <String>{};
      final matchedNames = <String>{};
      for (final r in hits) {
        if (r != main &&
            _similarity(main.matchedTitle, r.matchedTitle) < 0.85) {
          continue;
        }
        matchedNames.add(r.matchedTitle);
        for (final it in r.items) {
          // 去重：时间（0.1 秒粒度）+模式+文本相同视为同一条
          final k =
              '${(it.time * 10).round()}|${it.mode}|${it.text.trim()}';
          if (itemSeen.add(k)) merged.add(it);
        }
      }
      merged.sort((a, b) => a.time.compareTo(b.time));
      await recordSearch(title, episode, main.matchedTitle);
      return (
        items: merged,
        matchedTitle: matchedNames.length > 1
            ? '${main.matchedTitle}（${matchedNames.length} 个 API 合并）'
            : main.matchedTitle,
        confidence: main.confidence,
        candidates: candidates.take(8).toList(),
        needsManual: false,
        reason: '',
        apiStatuses: [for (final r in results) ...r.apiStatuses],
      );
    } catch (_) {
      return _emptyResult;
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
    // 四个端点并发试（旧串行：没插件时每个等满 6 秒，
    // 在线匹配被拖到 24 秒后才开始——识别慢的主因之一）
    final results = await Future.wait([
      for (final path in paths)
        () async {
          try {
            final u = Uri.parse('$origin$path').replace(queryParameters: {
              if (key.isNotEmpty) 'api_key': key,
            });
            final resp = await _client.get(u, headers: {
              'Accept': 'application/json, text/xml, */*',
              if (key.isNotEmpty) 'X-Emby-Token': key,
            }).timeout(const Duration(seconds: 3));
            if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) {
              return const <DanmakuItem>[];
            }
            final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
            return DanmakuLocal.parse(body, 'emby.xml');
          } catch (_) {
            return const <DanmakuItem>[];
          }
        }(),
    ]);
    for (final items in results) {
      if (items.isNotEmpty) return items;
    }
  } catch (_) {}
  return const [];
}

/// 测试接口连通性，返回中文结果串（设置页直接展示）。
static Future<String> testConnection([DanmakuApi? target]) async {
try {
final settings = await DanmakuSettings.load();
final api = target ?? settings.activeApis.first;
final resp = await http
.get(
Uri.parse(
'${api.base}/api/v2/search/anime?keyword=${Uri.encodeQueryComponent('测试')}'),
headers: _headers(api),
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

  /// 本地弹幕键带季号：cleanTitle 会把季号洗掉，旧键各季
  /// 共用一个文件、第2季套第1季导入弹幕。季号取标题+集名。
  static String _key(String title, [String episode = '']) {
    final base = DanmakuService.cleanTitle(title)
        .replaceAll(RegExp(r'[^\w\u4e00-\u9fff]+'), '_');
    final season =
        DanmakuService.seasonOfTitleEpisode(title, episode);
    return season == null ? base : '${base}_s$season';
  }

  /// 旧版无季号键（兼容已导入文件读取）。
  static String _legacyKey(String title) =>
      DanmakuService.cleanTitle(title)
          .replaceAll(RegExp(r'[^\w\u4e00-\u9fff]+'), '_');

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
      String title, String fileName, String content,
      {String episode = ''}) async {
    final items = parse(content, fileName);
    if (items.isEmpty) return 0;
    final d = await _dir();
    final f = File('${d.path}/${_key(title, episode)}.json');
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

  static Future<void> deleteImported(String title,
      {String episode = ''}) async {
    try {
      final d = await _dir();
      // 带季键与旧无季键都删，免得删了又被旧文件读回来
      for (final key in {_key(title, episode), _legacyKey(title)}) {
        final f = File('${d.path}/$key.json');
        if (await f.exists()) await f.delete();
      }
    } catch (_) {}
  }

  /// 按标题取已导入弹幕，没有返回空。
  static Future<List<DanmakuItem>> forTitle(String title,
      {String episode = ''}) async {
    try {
      final d = await _dir();
      var f = File('${d.path}/${_key(title, episode)}.json');
      if (!await f.exists()) {
        // 旧版无季文件只给无季/第一季兜底：第2季+读旧文件
        // 就是串季，宁可没有本地弹幕走在线匹配。
        final season =
            DanmakuService.seasonOfTitleEpisode(title, episode);
        if (season != null && season > 1) return const [];
        f = File('${d.path}/${_legacyKey(title)}.json');
        if (!await f.exists()) return const [];
      }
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
