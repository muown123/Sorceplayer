/// 数据模型：订阅、站点、分类、影片、直播频道。

import '../services/ad_block.dart';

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

  /// 添加时间（毫秒），0=旧数据无记录，首次读到时按首次
  /// 见到时间补记（Store.loadSubscriptions），不编造历史。
  final int addedAtMs;

  /// 内容更新时间（毫秒）：重新导入覆盖、或订阅刷新拉到
  /// 新内容时记；0=从未更新，列表显示添加时间。
  final int updatedAtMs;
  const Subscription({
    required this.name,
    required this.url,
    this.pinned = false,
    this.enabled = true,
    this.version = '',
    this.group = '',
    this.remark = '',
    this.userNamed = false,
    this.addedAtMs = 0,
    this.updatedAtMs = 0,
  });

  Subscription copyWith(
          {String? name,
          String? url,
          bool? pinned,
          bool? enabled,
          String? version,
          String? group,
          String? remark,
          bool? userNamed,
          int? addedAtMs,
          int? updatedAtMs}) =>
      Subscription(
        name: name ?? this.name,
        url: url ?? this.url,
        pinned: pinned ?? this.pinned,
        enabled: enabled ?? this.enabled,
        version: version ?? this.version,
        group: group ?? this.group,
        remark: remark ?? this.remark,
        userNamed: userNamed ?? this.userNamed,
        addedAtMs: addedAtMs ?? this.addedAtMs,
        updatedAtMs: updatedAtMs ?? this.updatedAtMs,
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
        'addedAtMs': addedAtMs,
        'updatedAtMs': updatedAtMs,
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
        addedAtMs: (j['addedAtMs'] as num?)?.toInt() ?? 0,
        updatedAtMs: (j['updatedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// Emby/Jellyfin 服务器（独立分类，不进点播源订阅列表）。
/// 账号/token 仍存 SourceConfigs（键=server），这里只存展示信息。
class EmbyServer {
  final String name;
  final String server; // http(s)://host[:port][/path]，无尾斜杠
  final String remark;

  /// 图标：图片链接（图标库选的）/emoji/单字，空=默认 Emby 绿标。
  final String icon;

  /// 卡片色调 ARGB，0=按服务器地址自动配色。
  final int color;

  /// 本地锁 PIN 的 sha256（带服务器地址作盐），空=未加密。
  final String lockHash;

  /// 上次在本机播放该服内容的时间（毫秒），0=没播过。
  final int lastPlayedAtMs;

  /// 电影/节目总数缓存（真实统计），-1=还没拉到。
  final int movieCount;
  final int seriesCount;
  final int countsAtMs;

  /// 上次打开该服务器的时间（毫秒），0=没打开过。
  final int lastOpenedAtMs;

  /// 添加/登录该服务器的时间（毫秒），0=存量无记录不编造。
  final int addedAtMs;

  const EmbyServer({
    required this.name,
    required this.server,
    this.remark = '',
    this.icon = '',
    this.color = 0,
    this.lockHash = '',
    this.lastPlayedAtMs = 0,
    this.movieCount = -1,
    this.seriesCount = -1,
    this.countsAtMs = 0,
    this.lastOpenedAtMs = 0,
    this.addedAtMs = 0,
  });

  bool get locked => lockHash.isNotEmpty;

  EmbyServer copyWith({
    String? name,
    String? server,
    String? remark,
    String? icon,
    int? color,
    String? lockHash,
    int? lastPlayedAtMs,
    int? movieCount,
    int? seriesCount,
    int? countsAtMs,
    int? lastOpenedAtMs,
    int? addedAtMs,
  }) =>
      EmbyServer(
        name: name ?? this.name,
        server: server ?? this.server,
        remark: remark ?? this.remark,
        icon: icon ?? this.icon,
        color: color ?? this.color,
        lockHash: lockHash ?? this.lockHash,
        lastPlayedAtMs: lastPlayedAtMs ?? this.lastPlayedAtMs,
        movieCount: movieCount ?? this.movieCount,
        seriesCount: seriesCount ?? this.seriesCount,
        countsAtMs: countsAtMs ?? this.countsAtMs,
        lastOpenedAtMs: lastOpenedAtMs ?? this.lastOpenedAtMs,
        addedAtMs: addedAtMs ?? this.addedAtMs,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'server': server,
        'remark': remark,
        'icon': icon,
        'color': color,
        'lockHash': lockHash,
        'lastPlayedAtMs': lastPlayedAtMs,
        'movieCount': movieCount,
        'seriesCount': seriesCount,
        'countsAtMs': countsAtMs,
        'lastOpenedAtMs': lastOpenedAtMs,
        'addedAtMs': addedAtMs,
      };

  factory EmbyServer.fromJson(Map<String, dynamic> j) => EmbyServer(
        name: '${j['name'] ?? ''}',
        server: '${j['server'] ?? ''}'.replaceAll(RegExp(r'/+$'), ''),
        remark: '${j['remark'] ?? ''}',
        icon: '${j['icon'] ?? ''}',
        color: (j['color'] as num?)?.toInt() ?? 0,
        lockHash: '${j['lockHash'] ?? ''}',
        lastPlayedAtMs: (j['lastPlayedAtMs'] as num?)?.toInt() ?? 0,
        movieCount: (j['movieCount'] as num?)?.toInt() ?? -1,
        seriesCount: (j['seriesCount'] as num?)?.toInt() ?? -1,
        countsAtMs: (j['countsAtMs'] as num?)?.toInt() ?? 0,
        lastOpenedAtMs: (j['lastOpenedAtMs'] as num?)?.toInt() ?? 0,
        addedAtMs: (j['addedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// 旧名兼容（build 57 Windows 报 EmbySource.fromJson 未定义：
/// 仓库旧版 media_pages 仍引用旧类名，别名保留 fromJson 等构造）。
typedef EmbySource = EmbyServer;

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

  /// Jar 爬虫包地址（订阅顶层 spider 或站点 jar 字段，
  /// 格式 url 或 url;md5）。仅安卓 jar 引擎用，空=无。
  final String jar;

  const Site({
    required this.key,
    required this.name,
    required this.type,
    required this.api,
    this.ext,
    this.searchable = true,
    this.quickSearch = false,
    this.version = '',
    this.jar = '',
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
        jar: '${j['jar'] ?? ''}',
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
        'jar': jar,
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
        name: '${j['vod_name'] ?? ''}',
        pic: '${j['vod_pic'] ?? j['vod_pic_thumb'] ?? j['pic'] ?? ''}'.trim(),
        remarks: '${j['vod_remarks'] ?? ''}',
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
        // 只按第一个 $ 切集名：签名直链 query 里带 $ 时
        // split 全切会把地址截碎（播放 Could not connect）
        final idx = part.indexOf(r'$');
        if (idx > 0 && part.substring(idx + 1).trim().isNotEmpty) {
          eps.add(
              (part.substring(0, idx).trim(), part.substring(idx + 1).trim()));
        }
      }
      if (eps.isNotEmpty) {
        result.add((i < froms.length ? froms[i] : '线路${i + 1}', eps));
      }
    }
    // 插件/CMS 返回的广告线路与广告集过滤（开关默认开，
    // 过滤后为空时 AdBlock 内部原样返回，不删空正片）
    final lines = AdBlock.filterLines(result);
    // 集名归一化：不少源把集名写成「立即播放/播放/点击播放」
    // 这类占位词（如第 1 集叫立即播放、第 2 集叫第2集），
    // 按所在线路的序号显示为第 N 集，详情选集/播放页/历史一致。
    // 有实际含义的集名（第2集、预告、番外、日期等）原样保留。
    const generic = {
      '',
      '立即播放',
      '点击播放',
      '开始播放',
      '在线播放',
      '播放视频',
      '视频播放',
      '播放地址',
      '播放',
      '立即观看',
      '点击观看',
      '观看',
      'play',
    };
    // 多集时才算占位的词：单集电影叫「正片/全集」有含义，不动。
    const genericMulti = {'正片', '全集', '完整版'};
    String normalize(String name, int index, int total) {
      var core = name.trim();
      // 去掉首尾装饰符号/emoji 与尾部括号备注再判定，
      // 如「🦋立即播放」「立即播放（高清）」。
      core = core
          .replaceAll(RegExp(r'^[\s\p{P}\p{S}]+', unicode: true), '')
          .replaceAll(RegExp(r'[（(][^）)]*[）)]\s*$'), '')
          .replaceAll(RegExp(r'[\s\p{P}\p{S}]+$', unicode: true), '')
          .trim()
          .toLowerCase();
      // 「播放1/立即播放2」这类带尾号的占位也归一化；
      // 纯数字集名（日期/期号）不动，剥完为空的不算占位。
      final stripped = core.replaceAll(RegExp(r'\d+$'), '').trim();
      if (stripped.isNotEmpty) core = stripped;
      if (generic.contains(core) ||
          (total > 1 && genericMulti.contains(core))) {
        return '第${index + 1}集';
      }
      return name.trim().isEmpty ? '第${index + 1}集' : name;
    }

    return [
      for (final (line, eps) in lines)
        (
          line,
          [
            for (var i = 0; i < eps.length; i++)
              (normalize(eps[i].$1, i, eps.length), eps[i].$2),
          ],
        ),
    ];
  }

  /// 封面截帧用的首集直链：列表形态 playUrl 本身就是单条
  /// 直链（sqlite 源），详情形态取第一线路第一集；无直链
  /// （解析页/磁力）返回空，CoverImage 内部再校验后缀。
  String get coverVideoUrl {
    final raw = (playUrl ?? '').trim();
    if (raw.startsWith('http') &&
        !raw.contains(r'$') &&
        !raw.contains('#')) {
      return raw;
    }
    final eps = episodes;
    if (eps.isNotEmpty && eps.first.$2.isNotEmpty) {
      return eps.first.$2.first.$2;
    }
    return '';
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
