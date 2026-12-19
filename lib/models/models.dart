/// 数据模型：订阅、站点、分类、影片、直播频道。

class Subscription {
  final String name;
  final String url;

  /// 源管理：置顶（排在未置顶之前）/ 启用（禁用后灰显、不可打开）。
  final bool pinned;
  final bool enabled;

  /// 导入时从源文件/链接解析到的版本号（解析不到为空，旧数据无此字段）。
  final String version;

  /// 所属分组名（空 = 未分组，旧数据无此字段）。
  final String group;

  /// 用户备注（空 = 无备注，旧数据无此字段），显示在副标题。
  final String remark;

  /// 名字是用户手填/改的：自动备注名与覆盖更新都不再覆盖它。
  final bool userNamed;
  const Subscription({
    required this.name,
    required this.url,
    this.pinned = false,
    this.enabled = true,
    this.version = '',
    this.group = '',
    this.remark = '',
    this.userNamed = false,
  });

  Subscription copyWith(
          {String? name,
          String? url,
          bool? pinned,
          bool? enabled,
          String? version,
          String? group,
          String? remark,
          bool? userNamed}) =>
      Subscription(
        name: name ?? this.name,
        url: url ?? this.url,
        pinned: pinned ?? this.pinned,
        enabled: enabled ?? this.enabled,
        version: version ?? this.version,
        group: group ?? this.group,
        remark: remark ?? this.remark,
        userNamed: userNamed ?? this.userNamed,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        'pinned': pinned,
        'enabled': enabled,
        'version': version,
        'group': group,
        'remark': remark,
        'userNamed': userNamed,
      };
  factory Subscription.fromJson(Map<String, dynamic> j) => Subscription(
        name: (j['name'] ?? '') as String,
        url: (j['url'] ?? '') as String,
        pinned: j['pinned'] == true,
        enabled: j['enabled'] != false,
        version: '${j['version'] ?? ''}',
        group: '${j['group'] ?? ''}',
        remark: '${j['remark'] ?? ''}',
        userNamed: j['userNamed'] == true,
      );
}

/// Emby/Jellyfin 服务器（独立分类，不进点播源订阅列表）。
/// 账号/token 仍存 SourceConfigs（键=server），这里只存展示信息。
class EmbyServer {
  final String name;
  final String server; // http(s)://host[:port][/path]，无尾斜杠
  final String remark;
  const EmbyServer({required this.name, required this.server, this.remark = ''});
  EmbyServer copyWith({String? name, String? server, String? remark}) =>
      EmbyServer(
          name: name ?? this.name,
          server: server ?? this.server,
          remark: remark ?? this.remark);
  Map<String, dynamic> toJson() =>
      {'name': name, 'server': server, 'remark': remark};
  factory EmbyServer.fromJson(Map<String, dynamic> j) => EmbyServer(
        name: '${j['name'] ?? ''}',
        server: '${j['server'] ?? ''}'.replaceAll(RegExp(r'/+$'), ''),
        remark: '${j['remark'] ?? ''}',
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
  final String version;

  const Site({
    required this.key,
    required this.name,
    required this.type,
    required this.api,
    this.ext,
    this.searchable = true,
    this.quickSearch = false,
    this.version = '',
  });

  factory Site.fromJson(Map<String, dynamic> j) => Site(
        key: (j['key'] ?? '') as String,
        name: (j['name'] ?? '') as String,
        type: (j['type'] as num?)?.toInt() ?? 1,
        api: (j['api'] ?? '') as String,
        ext: j['ext']?.toString(),
        searchable: j['searchable'] != 0 && j['searchable'] != false,
        quickSearch: j['quickSearch'] == 1 || j['quickSearch'] == true,
        version: '${j['version'] ?? ''}',
      );

  /// 收藏里存站点快照，凭它能直接重开详情，不依赖订阅还在。
  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'type': type,
        'api': api,
        'ext': ext,
        'searchable': searchable ? 1 : 0,
        'quickSearch': quickSearch ? 1 : 0,
        'version': version,
      };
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

  /// 封面请求头（部分源封面要 Referer/UA，如红果 pic 域名）。
  final Map<String, String> picHeaders;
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

  /// 剧照/图集（Rex 图集模块 backdropPaths、Emby 背景图），
  /// 详情页底部画廊展示。
  final List<String> backdrops;

  const Vod({
    required this.id,
    required this.name,
    this.pic = '',
    this.picHeaders = const {},
    this.remarks = '',
    this.year,
    this.area,
    this.director,
    this.actor,
    this.content,
    this.playFrom,
    this.playUrl,
    this.backdrops = const [],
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
  final List<String> urls;
  const LiveChannel({required this.group, required this.name, required this.urls});
  String get url => urls.isEmpty ? '' : urls.first;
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

  /// 条目类型：video / live（旧数据无此字段归影视）。
  final String kind;

  /// 观看时所在的源/站点名（旧数据无此字段为空，列表页
  /// 会尝试用同名收藏补，补不到显示未知源）。
  final String sourceName;

  /// 保存进度时去掉的前置广告秒数：positionSec 是去广告后时间轴，
  /// 下次打开若去广告失败回退直连，续播/跳片头要把这段加回来，
  /// 否则会落回广告段。旧数据无此字段为 -1（未知，不做偏移校正）。
  final int adsStrippedSec;

  const WatchHistory({
    required this.title,
    this.episode = '',
    required this.url,
    this.pic = '',
    this.positionSec = 0,
    this.durationSec = 0,
    required this.updatedAtMs,
    this.kind = 'video',
    this.sourceName = '',
    this.adsStrippedSec = -1,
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
        'kind': kind,
        'sourceName': sourceName,
        'adsStrippedSec': adsStrippedSec,
      };

  factory WatchHistory.fromJson(Map<String, dynamic> j) => WatchHistory(
        title: (j['title'] ?? '') as String,
        episode: (j['episode'] ?? '') as String,
        url: (j['url'] ?? '') as String,
        pic: (j['pic'] ?? '') as String,
        positionSec: (j['positionSec'] as num?)?.toInt() ?? 0,
        durationSec: (j['durationSec'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
        kind: '${j['kind'] ?? 'video'}',
        sourceName: '${j['sourceName'] ?? ''}',
        adsStrippedSec: (j['adsStrippedSec'] as num?)?.toInt() ?? -1,
      );
}

/// 收藏/追剧一条：站点快照 + 影片标识，点开直达详情页。
/// kind 固定 video（旧数据无此字段，读时归影片）；其余类型
/// （音乐/漫画/小说/听书/直播）收藏见 services/favorites.dart。
class Favorite {
  final String kind;
  final Site site;
  final String vodId;
  final String name;
  final String pic;

  /// 封面请求头（部分源封面要 Referer/UA，如红果 pic 域名）。
  final Map<String, String> picHeaders;
  final String remarks;
  final int addedAtMs;

  const Favorite({
    this.kind = 'video',
    required this.site,
    required this.vodId,
    required this.name,
    this.pic = '',
    this.picHeaders = const {},
    this.remarks = '',
    required this.addedAtMs,
  });

  /// 同一站点同一影片视为同一条。
  String get key => '${site.key}|${site.api}|$vodId';

  Vod toVod() => Vod(id: vodId, name: name, pic: pic, remarks: remarks);

  Map<String, dynamic> toJson() => {
        'kind': kind,
        'site': site.toJson(),
        'vodId': vodId,
        'name': name,
        'pic': pic,
        'picHeaders': picHeaders,
        'remarks': remarks,
        'addedAtMs': addedAtMs,
      };

  factory Favorite.fromJson(Map<String, dynamic> j) => Favorite(
        kind: '${j['kind'] ?? 'video'}',
        site: Site.fromJson((j['site'] as Map).cast<String, dynamic>()),
        vodId: '${j['vodId'] ?? ''}',
        name: (j['name'] ?? '') as String,
        pic: (j['pic'] ?? '') as String,
        picHeaders: ((j['picHeaders'] as Map?) ?? {})
            .map((k, v) => MapEntry('$k', '$v')),
        remarks: (j['remarks'] ?? '') as String,
        addedAtMs: (j['addedAtMs'] as num?)?.toInt() ?? 0,
      );
}


/// 源分组（点播/直播/音乐/漫画/小说/听书共用一份分组名单，
/// 条目以 group 字段记分组名，空 = 未分组）。
class SourceGroup {
  final String name;
  const SourceGroup({required this.name});
  Map<String, dynamic> toJson() => {'name': name};
  factory SourceGroup.fromJson(Map<String, dynamic> j) =>
      SourceGroup(name: '${j['name'] ?? ''}');
}
