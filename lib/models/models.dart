/// 数据模型：订阅、站点、分类、影片、直播频道。

class Subscription {
  final String name;
  final String url;
  const Subscription({required this.name, required this.url});

  Map<String, dynamic> toJson() => {'name': name, 'url': url};
  factory Subscription.fromJson(Map<String, dynamic> j) => Subscription(
        name: (j['name'] ?? '') as String,
        url: (j['url'] ?? '') as String,
      );
}

/// TVBox 订阅 JSON 里的一个站点。
class Site {
  final String key;
  final String name;

  /// 0=XML, 1=JSON CMS, 3=爬虫(py/js), 4=远程
  final int type;
  final String api;
  final String? ext;
  final bool searchable;
  final bool quickSearch;

  const Site({
    required this.key,
    required this.name,
    required this.type,
    required this.api,
    this.ext,
    this.searchable = true,
    this.quickSearch = false,
  });

  factory Site.fromJson(Map<String, dynamic> j) => Site(
        key: (j['key'] ?? '') as String,
        name: (j['name'] ?? '') as String,
        type: (j['type'] as num?)?.toInt() ?? 1,
        api: (j['api'] ?? '') as String,
        ext: j['ext']?.toString(),
        searchable: j['searchable'] != 0 && j['searchable'] != false,
        quickSearch: j['quickSearch'] == 1 || j['quickSearch'] == true,
      );
}

class Category {
  final String id;
  final String name;
  const Category({required this.id, required this.name});
}

class Vod {
  final String id;
  final String name;
  final String pic;
  final String remarks;
  final String? year;
  final String? area;
  final String? director;
  final String? actor;
  final String? content;

  /// 播放线路名，多个用 $$$ 分隔
  final String? playFrom;

  /// 播放地址：集名$url#集名$url，线路间用 $$$ 分隔
  final String? playUrl;

  const Vod({
    required this.id,
    required this.name,
    this.pic = '',
    this.remarks = '',
    this.year,
    this.area,
    this.director,
    this.actor,
    this.content,
    this.playFrom,
    this.playUrl,
  });

  factory Vod.fromJson(Map<String, dynamic> j) => Vod(
        id: '${j['vod_id'] ?? ''}',
        name: (j['vod_name'] ?? '') as String,
        pic: (j['vod_pic'] ?? '') as String,
        remarks: (j['vod_remarks'] ?? '') as String,
        year: j['vod_year']?.toString(),
        area: j['vod_area']?.toString(),
        director: j['vod_director']?.toString(),
        actor: j['vod_actor']?.toString(),
        content: j['vod_content']?.toString(),
        playFrom: j['vod_play_from']?.toString(),
        playUrl: j['vod_play_url']?.toString(),
      );

  /// 解析选集：返回 [(线路名, [(集名, 地址), ...]), ...]
  List<(String, List<(String, String)>)> get episodes {
    final froms = (playFrom ?? '播放').split(r'$$$');
    final groups = (playUrl ?? '').split(r'$$$');
    final result = <(String, List<(String, String)>)>[];
    for (var i = 0; i < groups.length; i++) {
      final eps = <(String, String)>[];
      for (final part in groups[i].split('#')) {
        final seg = part.split(r'$');
        if (seg.length >= 2 && seg[1].trim().isNotEmpty) {
          eps.add((seg[0].trim(), seg[1].trim()));
        }
      }
      if (eps.isNotEmpty) {
        result.add((i < froms.length ? froms[i] : '线路${i + 1}', eps));
      }
    }
    return result;
  }
}

class LiveChannel {
  final String group;
  final String name;
  final String url;
  const LiveChannel({required this.group, required this.name, required this.url});
}

/// 观看历史一条：断点续播靠 url 定位，positionSec 为上次看到的位置。
class WatchHistory {
  final String title;
  final String episode;
  final String url;
  final String pic;
  final int positionSec;
  final int durationSec;
  final int updatedAtMs;

  const WatchHistory({
    required this.title,
    this.episode = '',
    required this.url,
    this.pic = '',
    this.positionSec = 0,
    this.durationSec = 0,
    required this.updatedAtMs,
  });

  double get progress =>
      durationSec <= 0 ? 0 : (positionSec / durationSec).clamp(0.0, 1.0);

  Map<String, dynamic> toJson() => {
        'title': title,
        'episode': episode,
        'url': url,
        'pic': pic,
        'positionSec': positionSec,
        'durationSec': durationSec,
        'updatedAtMs': updatedAtMs,
      };

  factory WatchHistory.fromJson(Map<String, dynamic> j) => WatchHistory(
        title: (j['title'] ?? '') as String,
        episode: (j['episode'] ?? '') as String,
        url: (j['url'] ?? '') as String,
        pic: (j['pic'] ?? '') as String,
        positionSec: (j['positionSec'] as num?)?.toInt() ?? 0,
        durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}
