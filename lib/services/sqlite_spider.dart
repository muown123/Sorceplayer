import 'dart:convert';
import 'dart:io';

import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../models/models.dart';
import 'spider.dart';
import 'tvbox.dart';
import 'local_files.dart';

/// SQLite 本地源库（AiniPlayer 式本地数据库库）：
/// 文件夹/zip 里的 .db 直接作点播源，830 万条级大库靠
/// LIMIT/OFFSET 分页 + 分类计数缓存，不全量载入。
///
/// 表结构自动探测（放宽版）：
/// - 字段别名含中文列名（标题/片名/播放地址/封面/分类…）与
///   常见变体（vod_name/video_title/play_url/stream_url…），
///   再按列名关键词模糊匹配（contains title/play/url/cover…）；
/// - 别名认不出的表抽样 12 行按值识别：含 m3u8/mp4 等直链的
///   列作播放列、图片直链列作封面列、纯文本列作标题列；
/// - url 藏在 JSON 列（data/info/detail/ext 等，对象/数组/
///   线路嵌套都递归提取集名+地址）也能识别；
/// - 主表只有标题、集在子表（外键 vod_id/video_id/pid… +
///   地址列）也能识别，详情时查子表拼选集；
/// - 瑟瑟.db 类（android_metadata + db_* 表、列名非常规/拼音缩写、
///   地址为 // 协议相对/签名无后缀/JSON 裸链接/BLOB 文本/首行占位）
///   靠放宽抽样（头尾各 20 行）+ 任意 URL 列评分 + 子表外键
///   JOIN 实证 + 最大表兜底打开识别；
/// - 真认不出时报错列出库中表名及列名，方便对症。
/// 搜索：有 FTS4/5 虚拟表先 MATCH，零结果/报错回退 LIKE。
/// Site.type=12，Site.api = .db 的 file:// 或本地路径；
/// 文件夹订阅由 TvBox 扫描展开为每库一个站。
/// Windows 无 sqflite 原生实现，走 sqflite_common_ffi。
/// 未真机验证（样本 upload.db 已核对；大库性能按 SQL 形态推断）。
class SqliteSpider implements Spider {
  @override
  final String name;

  /// .db 文件的 file:// URI 或本地绝对路径。
  final String api;

  SqliteSpider({required this.name, required this.api});

  static final _dbs = <String, Future<_Lib>>{};
  static bool _ffiReady = false;

  String get _path => LocalFiles.syncPath(api);

  Future<_Lib> _lib() => _dbs.putIfAbsent(_path, () async {
        // 旧绝对路径迁移/按名找回，拼当前 Documents
        final path = await LocalFiles.resolvePath(api);
        if (!_ffiReady && (Platform.isWindows || Platform.isLinux)) {
          sqfliteFfiInit();
          databaseFactory = databaseFactoryFfi;
          _ffiReady = true;
        }
        final file = File(path);
        if (!await file.exists()) {
          // 失败不缓存，下次打开重试（文件夹权限恢复后可用）
          _dbs.remove(_path);
          throw LocalFileMissingException(
              LocalFiles.missingMessage(api));
        }
        Database? db;
        try {
          db = await openDatabase(path, readOnly: true);
          // 大库只读优化：页缓存 64MB、mmap 256MB、临时表走内存。
          for (final p in [
            'PRAGMA query_only=ON',
            'PRAGMA cache_size=-65536',
            'PRAGMA mmap_size=268435456',
            'PRAGMA temp_store=MEMORY',
          ]) {
            try {
              await db.execute(p);
            } catch (_) {}
          }
          final schema = await _probe(db);
          return _Lib(db, schema, file);
        } catch (e) {
          // 探测/打开失败不缓存，修好文件后可直接重试
          _dbs.remove(_path);
          try {
            await db?.close();
          } catch (_) {}
          if (e is Exception &&
              (e.toString().contains('没有可识别的影视表') ||
                  e.toString().contains('没有任何表'))) {
            rethrow;
          }
          throw Exception('该文件不是有效的 SQLite 数据库'
              '（可能已损坏、加密或不是 .db 源库）：$e');
        }
      });

  // ---------- 字段别名 ----------

  static const _aliases = <String, List<String>>{
    'id': [
      'vod_id', 'id', 'video_id', 'vid', 'vodid', 'movie_id',
      '编号', '影片id', '视频id', '主键', '_id', 'content_id',
      'data_id', 'item_id'
      // cid/mid/tid 不作主表 id：它们多半是分类/外键，
      // 误认会让详情按分类 id 查、选集全错位；无 id 列时用 rowid。
    ],
    'title': [
      'title', 'vod_name', 'name', 'vod_title', 'video_title',
      'video_name', 'movie_name', 'movie_title', 'film_name',
      'vodname', 'caption', 'headline', 'subject',
      '标题', '名称', '片名', '剧名', '视频名称', '影片名',
      '影片名称', '视频标题', '名字', '剧集名称',
      'biaoti', 'bt', 'film_title', 'series_name', 'show_name',
      'vodname_cn', 'content_name', 'item_name'
    ],
    'pic': [
      'vod_pic', 'pic', 'cover', 'poster', 'image', 'thumb',
      'vod_pic_thumb', 'img', 'picture', 'cover_url', 'poster_url',
      'image_url', 'thumb_url', 'thumbnail', 'vod_img',
      '封面', '图片', '海报', '缩略图', '封面图', '封面地址',
      '图片地址', '海报地址', 'tupian', 'tp', 'fengmian', 'fm',
      'cover_img', 'poster_path', 'backdrop', 'still', 'preview',
      'screenshot', 'img_url', 'pic_url'
    ],
    'play': [
      'vod_play_url', 'play_url', 'play_urls', 'vod_url',
      'vod_play', 'playurl', 'playback_url', 'episode_url',
      'episodes_url', '播放地址', '播放链接', '播放源', '播放',
      'bofang', 'bf', 'play_addr', 'video_play_url'
    ],
    'url': [
      'url', 'm3u8', 'link', 'play_link', 'video_url', 'src',
      'stream_url', 'stream', 'source_url', 'file_url',
      'm3u8_url', 'mp4_url', 'download_url', 'address',
      '链接', '地址', '视频地址', '直链', '源地址', '资源地址',
      'dizhi', 'dz', 'lianjie', 'href', 'path', 'file_path',
      'media_url', 'video_src', 'play_src'
    ],
    'content': [
      'vod_content', 'content', 'desc', 'description', 'intro',
      'vod_blurb', 'summary', 'synopsis', 'plot',
      '简介', '描述', '剧情', '内容', '剧情简介', '介绍',
      'jianjie', 'jj', 'detail_content', 'text'
    ],
    'type': [
      'type_name', 'category', 'type', 'genre', 'class', 'vod_class',
      'cate', 'category_name', 'kind', '分类', '类别', '类型',
      '题材', '分类名称', '频道', 'fenlei', 'fl', 'category_id',
      'type_id', 'cate_id', 'cid_type', 'channel', 'cid'
    ],
    'year': ['vod_year', 'year', '年份', '年', '上映年份', '年代'],
    'remarks': [
      'vod_remarks', 'remarks', 'remark', 'note', 'vod_note',
      'status', '备注', '状态', '更新状态', '集数', '清晰度',
      'beizhu', 'bz', 'tag', 'tags', 'label'
    ],
    'actor': [
      'vod_actor', 'actor', 'actors', 'cast', 'starring',
      '演员', '主演', '出演', 'yanyuan', 'yy', 'zhuyan'
    ],
    'director': ['vod_director', 'director', '导演', 'daoyan', 'dy'],
    'area': [
      'vod_area', 'area', 'region', 'country', '地区', '国家',
      '区域', '产地', 'diqu', 'dq'
    ],
  };

  /// 可能藏播放地址的 JSON 列名。
  static const _jsonColNames = [
    'data', 'info', 'detail', 'details', 'ext', 'extra', 'meta',
    'metadata', 'json', 'play_data', 'vod_data', 'sources',
    'episodes', 'play_info', 'vod_info', '详情', '数据', '信息',
    '扩展', '播放数据', '选集'
  ];

  /// 子表（选集表）外键列名。
  static const _fkNames = [
    'vod_id', 'video_id', 'movie_id', 'film_id', 'pid',
    'parent_id', 'vid', 'vodid', '影片id', '视频id', '主表id',
    'content_id', 'data_id', 'item_id', 'ref_id', 'cid', 'mid',
    'tid', 'parent', 'owner_id', 'series_id', 'show_id', 'drama_id'
  ];

  /// 子表集名列名。
  static const _epNameNames = [
    'ep_name', 'episode_name', 'name', 'title', 'episode', 'ep',
    '集名', '集数', '名称', '标题', '集'
  ];

  static String _norm(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[_\-\s]'), '');

  /// 列名关键词模糊匹配（精确别名没命中时）：返回字段名或 null。
  /// 顺序即优先级，防 type_name 被 title 的 name 抢走等误判。
  static String? _fuzzyField(String col) {
    // 中文列名关键词（播放地址1/封面链接/分类名称等带后缀的）
    if (col.contains('播放')) return 'play';
    if (col.contains('封面') || col.contains('海报')) return 'pic';
    if (col.contains('分类') || col.contains('类别')) return 'type';
    if (col.contains('标题') || col.contains('片名')) return 'title';
    if (col.contains('简介') || col.contains('剧情')) return 'content';
    if (col.contains('演员') || col.contains('主演')) return 'actor';
    if (col.contains('导演')) return 'director';
    if (col.contains('年份')) return 'year';
    if (col.contains('地区')) return 'area';
    if (col.contains('备注') || col.contains('状态')) return 'remarks';
    if (col.contains('图片')) return 'pic';
    if (col.contains('地址') || col.contains('链接') || col.contains('直链')) {
      return 'url';
    }
    if (col.contains('名称') || col.contains('名字')) return 'title';
    final n = _norm(col);
    bool has(String k) => n.contains(k);
    if (has('play') && (has('url') || has('link') || has('addr'))) {
      return 'play';
    }
    if (has('m3u8') || has('stream')) return 'url';
    if ((has('url') || has('link')) &&
        !has('pic') &&
        !has('cover') &&
        !has('poster') &&
        !has('image') &&
        !has('thumb') &&
        !has('img')) {
      return 'url';
    }
    if (has('cover') ||
        has('poster') ||
        has('thumb') ||
        has('picture') ||
        has('image') ||
        has('photo') ||
        n == 'pic' ||
        n.endsWith('pic')) {
      return 'pic';
    }
    if (has('title')) return 'title';
    if (has('name') &&
        !has('type') &&
        !has('categor') &&
        !has('class') &&
        !has('actor') &&
        !has('director') &&
        !has('area') &&
        !has('file') &&
        !has('user') &&
        !has('author')) {
      return 'title';
    }
    if (has('categor') || has('genre')) return 'type';
    if (has('actor') || has('cast') || has('starring')) return 'actor';
    if (has('director')) return 'director';
    if (has('desc') || has('intro') || has('synopsis') || has('summary')) {
      return 'content';
    }
    if (has('remark') || has('note')) return 'remarks';
    if (has('year')) return 'year';
    if (has('area') || has('region') || has('country')) return 'area';
    return null;
  }

  // ---------- 值识别 ----------

  static final _urlRe = RegExp(r'https?://[^\s"<>\\]+');
  static final _mediaExtRe =
      RegExp(r'\.(m3u8|mp4|mkv|mov|webm|flv|avi|ts|m4v)(\?|#|$)',
          caseSensitive: false);
  static final _imageExtRe =
      RegExp(r'\.(jpe?g|png|webp|gif|bmp)(\?|#|$)',
          caseSensitive: false);

  /// 任意单元格值转文本：BLOB 存的文本（Uint8List）按 UTF-8 解，
  /// 否则 '${v}' 会变成 [104, 116, ...] 字节列表认不出。
  static String _str(Object? v) {
    if (v == null) return '';
    if (v is List<int>) {
      try {
        return utf8.decode(v, allowMalformed: true);
      } catch (_) {
        return '';
      }
    }
    return '$v';
  }

  static String _unescape(String s) =>
      s.replaceAll(r'\/', '/').replaceAll(r'\u002f', '/');

  static List<String> _urlsIn(String s) => _urlRe
      .allMatches(_unescape(s))
      .map((m) => m.group(0)!)
      .toList();

  /// 整段 base64（解出 http/JSON）时返回解码文本，否则空。
  static String _base64Text(String s) {
    final t = s.trim();
    if (t.length < 24 || t.length % 4 != 0) return '';
    if (!RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(t)) return '';
    try {
      final d = utf8.decode(base64Decode(t), allowMalformed: false);
      if (d.contains('http') || d.trim().startsWith('{') ||
          d.trim().startsWith('[')) {
        return d;
      }
    } catch (_) {}
    return '';
  }

  /// 文本里是否有可播放直链（媒体后缀或 TVBox 集格式）。
  static bool _hasPlayable(String s) {
    final t = _unescape(s);
    if (t.contains(r'$$$') && t.contains('http')) return true;
    if (t.contains(r'$http') || t.contains(r'$//')) return true;
    if (t.contains('magnet:?') || t.contains('ed2k://') ||
        t.contains('thunder://')) {
      return true;
    }
    // 协议相对 //cdn/x.m3u8 与相对路径 /x/y.mp4
    if (RegExp(r'(//|/)[^\s"<>]+\.(m3u8|mp4|mkv|mov|webm|flv|ts)(\?|#|\s|$)',
            caseSensitive: false)
        .hasMatch(t)) {
      return true;
    }
    for (final u in _urlsIn(t)) {
      if (_mediaExtRe.hasMatch(u)) return true;
    }
    final b64 = _base64Text(t);
    if (b64.isNotEmpty && b64 != t) return _hasPlayable(b64);
    return false;
  }

  static bool _hasImage(String s) {
    for (final u in _urlsIn(s)) {
      if (_imageExtRe.hasMatch(u)) return true;
    }
    return false;
  }

  /// JSON 文本里（任意嵌套）是否有可播放直链。
  static bool _jsonHasPlayable(String s) {
    final t = s.trim();
    if (!t.startsWith('{') && !t.startsWith('[')) return false;
    try {
      return _extractEpisodes(jsonDecode(t)).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static String _fixUrl(String u) {
    var s = _unescape(u)
        .replaceAll('&amp;', '&')
        .replaceAll(r'\u0026', '&')
        .trim();
    // 库里地址常带包裹引号/括号/尾随标点，AVPlayer 拿着会连不上
    s = s.replaceAll(RegExp(r'''^[\s"'<(\[]+|[\s"'>)\],;]+$'''), '');
    if (s.startsWith('//')) s = 'https:$s';
    if (s.startsWith('http://') || s.startsWith('https://')) {
      // 空格/中文路径未编码时 Uri.parse/AVPlayer 直接连不上；
      // encodeFull 保留已有 %XX 与 ?&= 等保留字符，不二次编码
      s = Uri.encodeFull(s);
    }
    return s;
  }

  /// 从任意 JSON 结构递归提取 (集名, 地址)：
  /// {url:..} / [{name,url}] / {线路:[{集名:url}]} / {集名:url} /
  /// 纯地址字符串列表都认。按地址去重，上限 2000 集。
  static List<(String, String)> _extractEpisodes(dynamic node,
      [String hint = '']) {
    final out = <(String, String)>[];
    final seen = <String>{};
    void add(String name, String url) {
      final u = _fixUrl(url);
      if (!u.startsWith('http') || seen.contains(u)) return;
      if (_imageExtRe.hasMatch(u)) return;
      // JSON 里出现的 http 链接默认收：签名直链常无媒体后缀，
      // 旧版要求有集名/后缀会把整列 JSON 判成无直链（瑟瑟.db 类）。
      // 封面/官网类键已在 Map 分支按字段名过滤。
      seen.add(u);
      out.add((name.isEmpty ? '播放' : name, u));
    }

    void walk(dynamic n, String nameHint, int depth) {
      if (out.length >= 2000 || depth > 8) return;
      if (n is String) {
        final s = n.trim();
        if (s.startsWith('{') || s.startsWith('[')) {
          try {
            walk(jsonDecode(s), nameHint, depth + 1);
            return;
          } catch (_) {}
        }
        if (s.contains(r'$') || s.contains('#')) {
          for (final part in s.split(RegExp(r'[#\n]'))) {
            final p = part.trim();
            final idx = p.lastIndexOf(r'$');
            if (idx > 0) {
              add(p.substring(0, idx), p.substring(idx + 1));
            } else if (p.startsWith('http') || p.startsWith('//')) {
              add(nameHint, p);
            }
          }
        } else if (s.startsWith('http') || s.startsWith('//')) {
          add(nameHint, s);
        }
        return;
      }
      if (n is List) {
        for (var i = 0; i < n.length; i++) {
          final item = n[i];
          if (item is String) {
            walk(item,
                nameHint.isEmpty ? '第${i + 1}集' : nameHint, depth + 1);
          } else {
            walk(item, nameHint, depth + 1);
          }
        }
        return;
      }
      if (n is Map) {
        String? epName;
        String? epUrl;
        for (final e in n.entries) {
          final k = '${e.key}'.toLowerCase();
          final v = e.value;
          if (v is String &&
              const [
                'url', 'play_url', 'playurl', 'link', 'src', 'm3u8',
                'address', 'href', '地址', '播放地址', '链接', '直链'
              ].contains(k)) {
            epUrl = v;
          } else if (v is String &&
              const [
                'name', 'title', 'episode', 'ep_name', 'label',
                '集名', '名称', '标题', '集数'
              ].contains(k)) {
            epName = v;
          }
        }
        if (epUrl != null) {
          // url 键本身就是强信号，签名直链常无媒体后缀也收
          add(epName ?? (nameHint.isEmpty ? '播放' : nameHint), epUrl);
          return;
        }
        for (final e in n.entries) {
          final k = '${e.key}';
          final v = e.value;
          if (v is String &&
              (v.startsWith('http') || v.startsWith('//'))) {
            // {集名: 地址} 形态；键像字段名（pic/cover 等）跳过
            final lk = k.toLowerCase();
            if (const [
              'pic', 'cover', 'poster', 'image', 'thumb', 'img',
              'vod_pic', '封面', '图片', '海报', '官网', '主页',
              'homepage', 'website', 'site', 'referer', '来源'
            ].contains(lk)) {
              continue;
            }
            add(k, v);
          } else if (v is Map || v is List) {
            walk(v, nameHint, depth + 1);
          } else if (v is String &&
              (v.trim().startsWith('{') || v.trim().startsWith('['))) {
            walk(v, nameHint, depth + 1);
          }
        }
      }
    }

    walk(node, hint, 0);
    return out;
  }

  /// 从 JSON 对象里取元信息（标题/封面/简介等），取不到返回空。
  static String _jsonMeta(String s, List<String> keys) {
    final t = s.trim();
    if (!t.startsWith('{')) return '';
    try {
      final j = jsonDecode(t);
      if (j is! Map) return '';
      for (final k in keys) {
        final v = j[k];
        if (v is String && v.trim().isNotEmpty) return v.trim();
        if (v is num) return '$v';
      }
    } catch (_) {}
    return '';
  }

  // ---------- 表结构探测 ----------

  static String _q(String ident) => '"${ident.replaceAll('"', '""')}"';

  static Future<_Schema> _probe(Database db) async {
    final tables = await db.rawQuery(
        "SELECT name, type, sql FROM sqlite_master "
        "WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' "
        "ORDER BY name");
    final tableNames = [for (final t in tables) '${t['name']}'];
    if (tableNames.isEmpty) {
      throw Exception('该 .db 里没有任何表'
          '（文件可能已损坏，或不是 SQLite 源库）');
    }
    final infos = <_TableInfo>[];
    String? ftsTable;
    // FTS 影子表只按真实 FTS 虚拟表名跳过。旧版按后缀一律跳过，
    // 会把 db_content / xxx_data 这类正常内容主表（瑟瑟.db 的
    // db_c… 表很可能就是 db_content）整张误杀，导致整库认不出。
    final ftsBases = <String>{
      for (final t in tables)
        if ('${t['sql'] ?? ''}'.toLowerCase().contains('using fts'))
          '${t['name']}'
    };
    bool isFtsShadow(String n) {
      for (final b in ftsBases) {
        if (n == b) continue;
        if (n.startsWith('${b}_') &&
            RegExp(r'_(data|idx|content|docsize|config|segdir|segments|stat)$')
                .hasMatch(n)) {
          return true;
        }
      }
      return false;
    }

    for (final t in tables) {
      final tname = '${t['name']}';
      final sql = '${t['sql'] ?? ''}'.toLowerCase();
      final isFts = sql.contains('using fts');
      if (tname == 'android_metadata' ||
          tname == 'room_master_table' ||
          tname == 'sqlite_sequence') {
        continue;
      }
      if (isFtsShadow(tname)) continue;
      List<Map<String, Object?>> cols;
      try {
        cols = await db.rawQuery('PRAGMA table_info(${_q(tname)})');
      } catch (_) {
        continue;
      }
      if (cols.isEmpty) continue;
      final colNames = [for (final c in cols) '${c['name']}'];
      final colTypes = {
        for (final c in cols)
          '${c['name']}': '${c['type'] ?? ''}'.toUpperCase()
      };
      final lower = {for (final c in colNames) c.toLowerCase(): c};
      final fields = <String, String>{};
      final used = <String>{};
      // 1) 精确别名
      for (final e in _aliases.entries) {
        for (final a in e.value) {
          final hit = lower[a.toLowerCase()];
          if (hit != null && !used.contains(hit)) {
            fields[e.key] = hit;
            used.add(hit);
            break;
          }
        }
      }
      // 2) 列名关键词模糊匹配
      for (final c in colNames) {
        if (used.contains(c)) continue;
        final f = _fuzzyField(c);
        if (f != null && !fields.containsKey(f)) {
          fields[f] = c;
          used.add(c);
        }
      }
      // JSON 列候选（名字像 data/info/detail… 且未被占用）
      final jsonCols = <String>[];
      for (final c in colNames) {
        if (used.contains(c)) continue;
        final lc = c.toLowerCase();
        if (_jsonColNames.contains(lc) || _norm(c).contains('json')) {
          jsonCols.add(c);
        }
      }
      if (isFts && _aliases['title']!.any(lower.containsKey)) {
        ftsTable = tname;
      }
      infos.add(_TableInfo(
        name: tname,
        cols: colNames,
        colTypes: colTypes,
        fields: fields,
        jsonCols: jsonCols,
        hasRowid: !sql.contains('without rowid'),
        isView: t['type'] == 'view',
        isFts: isFts,
      ));
    }

    // 3) 抽样按值识别：每张表都抽（子选集/分类表也要靠值认），
    // 头尾各 20 行，首行占位/已删时尾部样本兜底。表太多时
    // 先按已认字段数排序，只抽前 80 张。
    final sorted = [...infos]..sort((a, b) =>
        (b.fields.length + b.jsonCols.length) -
        (a.fields.length + a.jsonCols.length));
    var sampled = 0;
    for (final info in sorted) {
      if (sampled >= 80) break;
      sampled++;
      await _sample(db, info);
      _sniff(info);
    }

    // 4) 选主表：标题 +（播放列 / JSON 列含直链 / 子选集表）
    _Schema? best;
    var bestScore = -1;
    for (final info in infos) {
      if (!info.fields.containsKey('title')) continue;
      final hasPlay = info.fields.containsKey('play') ||
          info.fields.containsKey('url');
      final hasJson = info.jsonPlayCols.isNotEmpty;
      _TableInfo? child;
      String? childFk;
      if (!hasPlay && !hasJson) {
        final found = await _findChild(db, info, infos);
        if (found == null) continue;
        child = found.$1;
        childFk = found.$2;
      }
      var score = info.fields.length * 2;
      if (hasPlay) score += 10;
      if (hasJson) score += 6;
      if (child != null) score += 4;
      final lt = info.name.toLowerCase();
      if (lt == 'videos' || lt == 'vod') score += 20;
      if (lt.contains('video') ||
          lt.contains('vod') ||
          lt.contains('movie') ||
          lt.contains('content') ||
          lt.contains('media') ||
          lt.contains('drama') ||
          lt.contains('series') ||
          lt.contains('film') ||
          info.name.contains('视频') ||
          info.name.contains('影视') ||
          info.name.contains('影片') ||
          info.name.contains('短剧') ||
          info.name.contains('剧集')) {
        score += 10;
      }
      // 行数多的更像内容主表（分类/配置表行数少），封顶防大库压过字段分
      final rc = info.rowCount;
      score += rc >= 10000 ? 8 : rc >= 1000 ? 5 : rc >= 100 ? 3 : 0;
      if (info.isView) score -= 2;
      if (info.isFts) score -= 5;
      if (score > bestScore) {
        bestScore = score;
        best = _Schema(
          table: info.name,
          fields: info.fields,
          jsonCols: info.jsonPlayCols,
          hasRowid: info.hasRowid,
          epTable: child?.name,
          epFk: childFk,
          epFields: child?.fields ?? const {},
          epJsonCols: child?.jsonPlayCols ?? const [],
          epHasRowid: child?.hasRowid ?? false,
        );
      }
    }
    if (best == null) {
      // 兜底打开：用户主动导入的 .db，选行数最多且有标题列的表
      // 先把列表/详情打开（播放地址认不出时详情无选集，检测会
      // 如实标红），总比整库打不开强。子选集表再找一次。
      final cands = infos
          .where((i) => i.fields.containsKey('title') && i.rowCount > 0)
          .toList()
        ..sort((a, b) => b.rowCount - a.rowCount);
      if (cands.isNotEmpty) {
        final info = cands.first;
        final found = await _findChild(db, info, infos);
        best = _Schema(
          table: info.name,
          fields: info.fields,
          jsonCols: info.jsonPlayCols,
          hasRowid: info.hasRowid,
          epTable: found?.$1.name,
          epFk: found?.$2,
          epFields: found?.$1.fields ?? const {},
          epJsonCols: found?.$1.jsonPlayCols ?? const [],
          epHasRowid: found?.$1.hasRowid ?? false,
        );
      }
    }
    if (best == null) {
      final shown = infos
          .take(10)
          .map((i) => '${i.name}(${i.cols.take(12).join('/')})')
          .join('、');
      final more =
          tableNames.length > 10 ? ' 等共 ${tableNames.length} 张' : '';
      throw Exception('该 .db 里没有可识别的影视表'
          '（需要标题+播放地址字段，JSON 列/子选集表也认）。'
          '库中的表：$shown$more');
    }
    // 分类 id -> 名称：type 列是数字 id 且有分类表（id+名称）时解析
    final typeCol = best.fields['type'];
    if (typeCol != null) {
      for (final info in infos) {
        if (info.name == best.table) continue;
        final idC = info.fields['id'];
        final nameC = info.fields['title'];
        if (idC == null || nameC == null) continue;
        final ln = info.name.toLowerCase();
        if (!(ln.contains('categor') ||
            ln.contains('type') ||
            ln.contains('class') ||
            ln.contains('channel') ||
            info.name.contains('分类'))) {
          continue;
        }
        try {
          final rows = await db.rawQuery(
              'SELECT ${_q(idC)} AS i, ${_q(nameC)} AS n '
              'FROM ${_q(info.name)} LIMIT 1000');
          best.typeNames = {
            for (final r in rows)
              if (_str(r['n']).isNotEmpty) _str(r['i']): _str(r['n'])
          };
        } catch (_) {}
        if (best.typeNames.isNotEmpty) break;
      }
    }
    if (ftsTable != null && ftsTable != best.table) {
      best.ftsTable = ftsTable;
    }
    return best;
  }

  /// 抽样头尾各 20 行 + 封顶行数。BLOB 列也抽（substr 截断
  /// 防大图），值在 _sniff 里按 UTF-8 解。
  static Future<void> _sample(Database db, _TableInfo info) async {
    if (info.cols.isEmpty) return;
    final sel = info.cols
        .map((c) => 'substr(${_q(c)}, 1, 4000) AS ${_q(c)}')
        .join(', ');
    final rid = info.hasRowid ? 'rowid AS _rowid, ' : '';
    try {
      final head = await db.rawQuery(
          'SELECT $rid$sel FROM ${_q(info.name)} LIMIT 20');
      var rows = head;
      if (info.hasRowid && head.length >= 20) {
        final tail = await db.rawQuery(
            'SELECT $rid$sel FROM ${_q(info.name)} '
            'ORDER BY rowid DESC LIMIT 20');
        final seen = {for (final r in head) r['_rowid']};
        rows = [
          ...head,
          for (final r in tail)
            if (!seen.contains(r['_rowid'])) r
        ];
      }
      info.sample = rows;
    } catch (_) {
      info.sample = const [];
    }
    try {
      final c = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM '
          '(SELECT 1 FROM ${_q(info.name)} LIMIT 100001)');
      info.rowCount = (c.first['c'] as num?)?.toInt() ?? 0;
    } catch (_) {}
  }

  /// 按抽样值补认字段：播放列 / JSON 列 / 封面列 / 标题列。
  /// URL 列按评分选最优（媒体后缀/播放语义路径优先），不要求
  /// 列名带 url 语义——非常规列名（a/b/c、拼音缩写）也能认。
  static void _sniff(_TableInfo info) {
    if (info.sample.isEmpty) return;
    final used = info.fields.values.toSet();
    String? bestUrlCol;
    var bestUrlScore = 0;
    String? bestPicCol;
    var bestPicScore = 0;
    for (final c in info.cols) {
      final vals = [
        for (final r in info.sample)
          if (_str(r[c]).trim().isNotEmpty) _str(r[c])
      ];
      if (vals.isEmpty) continue;
      final playable = vals.where((v) => _hasPlayable(v)).length;
      final jsonPlayable =
          vals.where((v) => _jsonHasPlayable(_unescape(v))).length;
      final images = vals.where((v) => _hasImage(v)).length;
      if (jsonPlayable > 0 &&
          info.fields['title'] != c &&
          info.fields['pic'] != c) {
        if (!info.jsonPlayCols.contains(c)) info.jsonPlayCols.add(c);
        continue;
      }
      if (used.contains(c)) continue;
      if (playable > 0) {
        final score = playable * 10;
        if (score > bestUrlScore) {
          bestUrlScore = score;
          bestUrlCol = c;
        }
        continue;
      }
      // 任意 URL 列：单直链/含链接，图片链接除外
      final urlVals = vals.where((v) {
        final t = _unescape(v).trim();
        return (t.startsWith('http://') ||
                t.startsWith('https://') ||
                t.startsWith('//')) &&
            !_imageExtRe.hasMatch(t);
      }).length;
      if (urlVals * 2 >= vals.length) {
        var score = urlVals * 3;
        for (final v in vals) {
          final lv = v.toLowerCase();
          if (_mediaExtRe.hasMatch(lv)) score += 5;
          if (lv.contains('play') ||
              lv.contains('video') ||
              lv.contains('stream') ||
              lv.contains('hls')) {
            score += 2;
          }
        }
        final lc = c.toLowerCase();
        if (lc.contains('url') ||
            lc.contains('link') ||
            lc.contains('addr') ||
            lc.contains('play') ||
            c.contains('地址') ||
            c.contains('链接')) {
          score += 4;
        }
        if (score > bestUrlScore) {
          bestUrlScore = score;
          bestUrlCol = c;
        }
        continue;
      }
      if (images > 0 && images > bestPicScore) {
        bestPicScore = images;
        bestPicCol = c;
      }
    }
    if (bestUrlCol != null &&
        !info.fields.containsKey('play') &&
        !info.fields.containsKey('url')) {
      info.fields['play'] = bestUrlCol;
      used.add(bestUrlCol);
    }
    if (bestPicCol != null && !info.fields.containsKey('pic')) {
      info.fields['pic'] = bestPicCol;
      used.add(bestPicCol);
    }
    // 标题列兜底：纯文本、非链接/JSON/纯数字、区分度高；
    // 平均长度太长的是简介，扣分
    if (!info.fields.containsKey('title')) {
      String? bestCol;
      var bestScore = 0;
      for (final c in info.cols) {
        if (used.contains(c) || info.jsonPlayCols.contains(c)) continue;
        final vals = [
          for (final r in info.sample)
            if (_str(r[c]).trim().isNotEmpty) _str(r[c]).trim()
        ];
        if (vals.isEmpty) continue;
        final ok = vals.where((v) =>
            !v.startsWith('http') &&
            !v.startsWith('//') &&
            !v.startsWith('{') &&
            !v.startsWith('[') &&
            v.length >= 2 &&
            v.length <= 200 &&
            !RegExp(r'^\d+(\.\d+)?$').hasMatch(v) &&
            !RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(v));
        if (ok.length * 2 < vals.length) continue;
        final distinct = vals.toSet().length;
        final avgLen =
            vals.fold<int>(0, (a, v) => a + v.length) / vals.length;
        var score = distinct * 2 + ok.length;
        if (avgLen > 80) score -= 20;
        if (avgLen >= 4 && avgLen <= 60) score += 5;
        if (score > bestScore) {
          bestScore = score;
          bestCol = c;
        }
      }
      if (bestCol != null) info.fields['title'] = bestCol;
    }
  }

  /// 主表无播放列时找子选集表：有地址列 + 外键列。
  /// 先用 JOIN 实证外键值真的指向主表（cid/content_id 等
  /// 非常规外键名也认），实证不到再退回强外键名。
  static Future<(_TableInfo, String)?> _findChild(
      Database db, _TableInfo main, List<_TableInfo> infos) async {
    final idCol = main.fields['id'];
    final mainKey = idCol != null ? _q(idCol) : (main.hasRowid ? 'rowid' : null);
    (_TableInfo, String)? strongFallback;
    for (final child in infos) {
      if (child.name == main.name) continue;
      final childHasPlay = child.fields.containsKey('play') ||
          child.fields.containsKey('url') ||
          child.jsonPlayCols.isNotEmpty;
      if (!childHasPlay) continue;
      for (final c in child.cols) {
        final lc = c.toLowerCase();
        final strong = _fkNames.contains(lc) ||
            (idCol != null && lc == idCol.toLowerCase() && lc != 'id');
        final idLike = lc.endsWith('_id') ||
            lc.endsWith('id') && lc.length <= 6 ||
            lc == 'pid' ||
            lc == 'parent';
        if (!strong && !idLike) continue;
        if (mainKey != null) {
          try {
            final hit = await db.rawQuery(
                'SELECT 1 FROM ${_q(child.name)} ch JOIN ${_q(main.name)} m '
                'ON CAST(ch.${_q(c)} AS TEXT) = CAST(m.$mainKey AS TEXT) '
                'LIMIT 1');
            if (hit.isNotEmpty) return (child, c);
          } catch (_) {}
        }
        if (strong && lc != 'id' && strongFallback == null) {
          strongFallback = (child, c);
        }
      }
    }
    return strongFallback;
  }

  // ---------- 查询 ----------

  String _col(_Schema s, String field) {
    final c = s.fields[field];
    return c == null ? "''" : '${_q(c)} AS $field';
  }

  String _listCols(_Schema s) => [
        if (s.hasRowid) 'rowid AS _rowid',
        for (final f in [
          'id', 'title', 'pic', 'year', 'remarks', 'type', 'actor',
          // 列表带首集直链：封面是假地址时截帧兜底（瑟瑟.db
          // 约 95% vod_pic 实测 404，见 video_cover.dart）
          'play', 'url'
        ])
          _col(s, f),
        // 标题/封面可能藏在 JSON 列，列表也带上首个 JSON 列兜底
        if (s.jsonCols.isNotEmpty) '${_q(s.jsonCols.first)} AS _json',
      ].join(', ');

  static String _cleanTitle(String raw, String json) {
    var t = raw.trim();
    if (t.startsWith('{')) {
      t = _jsonMeta(t, ['title', 'name', 'vod_name', '标题', '名称']);
    }
    if (t.isEmpty && json.isNotEmpty) {
      t = _jsonMeta(json, ['title', 'name', 'vod_name', '标题', '名称']);
    }
    if (t.startsWith('http://') || t.startsWith('https://')) return '';
    return t;
  }

  static String _cleanPic(String raw, String json) {
    var p = raw.trim();
    if (p.startsWith('{')) {
      p = _jsonMeta(
          p, ['pic', 'cover', 'poster', 'image', 'vod_pic', '封面']);
    } else if (p.startsWith('[')) {
      try {
        final j = jsonDecode(p);
        if (j is List && j.isNotEmpty) p = '${j.first}';
      } catch (_) {}
    }
    if (p.isEmpty && json.isNotEmpty) {
      p = _jsonMeta(
          json, ['pic', 'cover', 'poster', 'image', 'vod_pic', '封面']);
    }
    return _fixUrl(p);
  }

  /// 播放列文本里第一条媒体直链（列表截帧封面用，见
  /// video_cover.dart）；集名$url / 多集 / JSON 形态都只取
  /// 第一条带媒体后缀的 http 地址，取不到返回空。
  static String _firstDirectUrl(String play, String url) {
    for (final text in [play, url]) {
      for (final u in _urlsIn(text)) {
        final fixed = _fixUrl(u);
        if (_mediaExtRe.hasMatch(fixed)) return fixed;
      }
    }
    return '';
  }

  Vod _vod(Map<String, Object?> r) {
    String v(String k) => _str(r[k]);
    final id = v('id').isNotEmpty ? v('id') : v('_rowid');
    final direct = _firstDirectUrl(v('play'), v('url'));
    return Vod(
      id: id,
      name: _cleanTitle(v('title'), v('_json')),
      pic: _cleanPic(v('pic'), v('_json')),
      remarks: v('remarks'),
      year: v('year').isEmpty ? null : v('year'),
      area: v('type').isEmpty ? null : v('type'),
      actor: v('actor').isEmpty ? null : v('actor'),
      // 列表只带首集直链供封面截帧；详情页会用完整选集覆盖
      playUrl: direct.isEmpty ? null : direct,
    );
  }

  String _order(_Schema s) => s.hasRowid
      ? 'ORDER BY rowid DESC'
      : (s.fields['id'] != null
          ? 'ORDER BY ${_q(s.fields['id']!)} DESC'
          : '');

  @override
  Future<void> init(String? ext) async {
    await _lib();
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final lib = await _lib();
    final cats = await lib.categories();
    final rows = await lib.db.rawQuery(
        'SELECT ${_listCols(lib.schema)} FROM ${_q(lib.schema.table)} '
        '${_order(lib.schema)} LIMIT 60');
    return (cats, rows.map(_vod).where((v) => v.name.isNotEmpty).toList());
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final lib = await _lib();
    final s = lib.schema;
    const limit = 60;
    final typeCol = s.fields['type'];
    final rows = typeCol == null
        ? await lib.db.rawQuery(
            'SELECT ${_listCols(s)} FROM ${_q(s.table)} ${_order(s)} '
            'LIMIT ? OFFSET ?',
            [limit, (page - 1) * limit])
        : await lib.db.rawQuery(
            'SELECT ${_listCols(s)} FROM ${_q(s.table)} '
            'WHERE CAST(${_q(typeCol)} AS TEXT) = ? ${_order(s)} '
            'LIMIT ? OFFSET ?',
            [typeId, limit, (page - 1) * limit]);
    return rows.map(_vod).where((v) => v.name.isNotEmpty).toList();
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final lib = await _lib();
    final s = lib.schema;
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    // FTS 先行：词项加引号防语法注入，中文分词不佳时零结果回退 LIKE。
    if (s.ftsTable != null && s.hasRowid) {
      try {
        final match = kw
            .split(RegExp(r'\s+'))
            .map((w) => '"${w.replaceAll('"', '')}"')
            .join(' ');
        final rows = await lib.db.rawQuery(
            'SELECT ${_listCols(s)} FROM ${_q(s.table)} '
            'WHERE rowid IN (SELECT rowid FROM ${_q(s.ftsTable!)} '
            'WHERE ${_q(s.ftsTable!)} MATCH ? LIMIT 100) ${_order(s)}',
            [match]);
        final out =
            rows.map(_vod).where((v) => v.name.isNotEmpty).toList();
        if (out.isNotEmpty) return out;
      } catch (_) {
        // FTS 结构对不上（external content 等）回退 LIKE
      }
    }
    final esc = kw
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
    final conds = <String>[];
    final args = <Object?>[];
    for (final f in ['title', 'actor', 'type']) {
      final c = s.fields[f];
      if (c != null) {
        conds.add("${_q(c)} LIKE ? ESCAPE '\\'");
        args.add('%$esc%');
      }
    }
    if (conds.isEmpty) return const [];
    final rows = await lib.db.rawQuery(
        'SELECT ${_listCols(s)} FROM ${_q(s.table)} '
        'WHERE ${conds.join(' OR ')} ${_order(s)} LIMIT 100',
        args);
    return rows.map(_vod).where((v) => v.name.isNotEmpty).toList();
  }

  /// 播放地址文本 -> (线路名, 集名$url#…)；认 TVBox 格式、
  /// JSON、多行/多集裸链接、单直链。认不出返回 null。
  static (String, String)? _episodesFromText(String raw) {
    var playUrl = _unescape(raw).trim();
    if (playUrl.isEmpty) return null;
    final b64 = _base64Text(playUrl);
    if (b64.isNotEmpty) playUrl = _unescape(b64).trim();
    if (playUrl.startsWith('{') || playUrl.startsWith('[')) {
      try {
        final eps = _extractEpisodes(jsonDecode(playUrl));
        if (eps.isNotEmpty) {
          return (
            '播放',
            [for (final e in eps) '${e.$1}\$${e.$2}'].join('#')
          );
        }
      } catch (_) {}
      return null;
    }
    // 整段就是一条直链、只是签名 query 里带 $：不是 TVBox 格式，
    // 按集名$url 切会把地址切碎（播出 Could not connect）
    if ((playUrl.startsWith('http://') ||
            playUrl.startsWith('https://') ||
            playUrl.startsWith('//')) &&
        !playUrl.contains('#') &&
        !playUrl.contains('\n')) {
      return ('播放', '播放\$${_fixUrl(playUrl)}');
    }
    if (playUrl.contains(r'$')) {
      // 集名$url#集名$url，线路间 $$$（无线路名时给默认名）。
      // 每集地址逐个规范化（// 补 https、去引号、编码中文/空格），
      // 地址内含 $ 时只按第一个 $ 切集名，其余原样保留。
      final groups = playUrl.split(r'$$$');
      final froms = [
        for (var i = 0; i < groups.length; i++)
          groups.length == 1 ? '播放' : '线路${i + 1}'
      ].join(r'$$$');
      final normGroups = <String>[];
      for (final g in groups) {
        final eps = <String>[];
        for (final part in g.split('#')) {
          final p = part.trim();
          final idx = p.indexOf(r'$');
          if (idx < 0) {
            final u = _fixUrl(p);
            if (u.startsWith('http')) eps.add('播放\$$u');
            continue;
          }
          final epName = p.substring(0, idx).trim();
          final u = _fixUrl(p.substring(idx + 1));
          if (u.startsWith('http') ||
              u.startsWith('magnet:') ||
              u.startsWith('ed2k://') ||
              u.startsWith('thunder://')) {
            eps.add('${epName.isEmpty ? '播放' : epName}\$$u');
          }
        }
        normGroups.add(eps.join('#'));
      }
      final joined = normGroups.where((g) => g.isNotEmpty).join(r'$$$');
      if (joined.isEmpty) return null;
      return (froms, joined);
    }
    // 多集裸链接：# 或换行分隔（磁力/ed2k 也收，播放时给明确提示）
    final parts = playUrl
        .split(RegExp(r'[#\r\n]+'))
        .map((e) => _fixUrl(e.trim()))
        .where((e) =>
            e.startsWith('http') ||
            e.startsWith('magnet:') ||
            e.startsWith('ed2k://') ||
            e.startsWith('thunder://'))
        .toList();
    if (parts.length > 1) {
      return (
        '播放',
        [for (var i = 0; i < parts.length; i++) '第${i + 1}集\$${parts[i]}']
            .join('#')
      );
    }
    if (parts.length == 1) return ('播放', '播放\$${parts.first}');
    return null;
  }

  @override
  Future<Vod?> detail(String id) async {
    final lib = await _lib();
    final s = lib.schema;
    final cols = [
      if (s.hasRowid) 'rowid AS _rowid',
      for (final f in _aliases.keys) _col(s, f),
      for (var i = 0; i < s.jsonCols.length; i++)
        '${_q(s.jsonCols[i])} AS _json$i',
    ].join(', ');
    var rows = const <Map<String, Object?>>[];
    final idCol = s.fields['id'];
    if (idCol != null) {
      rows = await lib.db.rawQuery(
          'SELECT $cols FROM ${_q(s.table)} WHERE ${_q(idCol)} = ? LIMIT 1',
          [id]);
      if (rows.isEmpty) {
        // id 列类型与传参不一致（整数列传字符串等）时按文本比
        rows = await lib.db.rawQuery(
            'SELECT $cols FROM ${_q(s.table)} '
            'WHERE CAST(${_q(idCol)} AS TEXT) = ? LIMIT 1',
            [id]);
      }
    }
    if (rows.isEmpty && s.hasRowid) {
      rows = await lib.db.rawQuery(
          'SELECT $cols FROM ${_q(s.table)} WHERE rowid = ? LIMIT 1',
          [int.tryParse(id) ?? -1]);
    }
    if (rows.isEmpty) return null;
    final r = rows.first;
    String v(String k) => _str(r[k]);
    final jsonVals = [
      for (var i = 0; i < s.jsonCols.length; i++) v('_json$i')
    ];
    final base = _vod({...r, '_json': jsonVals.isEmpty ? '' : jsonVals.first});

    // 选集来源依次：播放列文本 -> JSON 列 -> 子选集表
    (String, String)? eps = _episodesFromText(v('play'));
    eps ??= _episodesFromText(v('url'));
    // content 列也可能藏 JSON 选集（列名就叫 content 时），
    // 只在像 JSON/TVBox 格式时试，免得简介文本误判
    if (eps == null &&
        (v('content').trim().startsWith('{') ||
            v('content').trim().startsWith('[') ||
            v('content').contains(r'$http'))) {
      eps = _episodesFromText(v('content'));
    }
    if (eps == null) {
      for (final j in jsonVals) {
        eps = _episodesFromText(j);
        if (eps != null) break;
      }
    }
    if (eps == null && s.epTable != null && s.epFk != null) {
      eps = await _childEpisodes(lib, s, id, r);
    }

    String meta(List<String> keys) {
      for (final j in jsonVals) {
        final m = _jsonMeta(j, keys);
        if (m.isNotEmpty) return m;
      }
      return '';
    }

    final content = v('content').isNotEmpty
        ? v('content')
        : meta(['content', 'desc', 'description', 'intro', '简介', '剧情']);
    final actor = (base.actor ?? '').isNotEmpty
        ? base.actor!
        : meta(['actor', 'actors', 'cast', '演员', '主演']);
    final director = v('director').isNotEmpty
        ? v('director')
        : meta(['director', '导演']);
    final year = (base.year ?? '').isNotEmpty
        ? base.year!
        : meta(['year', 'vod_year', '年份']);
    return Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      remarks: base.remarks,
      year: year.isEmpty ? null : year,
      area: v('area').isNotEmpty ? v('area') : base.area,
      actor: actor.isEmpty ? null : actor,
      director: director.isEmpty ? null : director,
      content: content,
      playFrom: eps?.$1,
      playUrl: eps?.$2,
    );
  }

  /// 子选集表拼选集：外键 = 主表 id（或 rowid）。
  Future<(String, String)?> _childEpisodes(_Lib lib, _Schema s,
      String id, Map<String, Object?> mainRow) async {
    final fkValues = <Object?>[id];
    final rowid = mainRow['_rowid'];
    if (rowid != null && '$rowid' != id) fkValues.add(rowid);
    final nameCol = _epNameNames
        .map((n) => s.epFields['title'] != null &&
                s.epFields['title']!.toLowerCase() == n
            ? s.epFields['title']
            : null)
        .firstWhere((e) => e != null, orElse: () => s.epFields['title']);
    final urlCol = s.epFields['play'] ?? s.epFields['url'];
    final selectCols = [
      if (nameCol != null) '${_q(nameCol)} AS _ep_name',
      if (urlCol != null) '${_q(urlCol)} AS _ep_url',
      for (var i = 0; i < s.epJsonCols.length; i++)
        '${_q(s.epJsonCols[i])} AS _ep_json$i',
    ];
    if (selectCols.isEmpty) return null;
    for (final fk in fkValues) {
      List<Map<String, Object?>> rows;
      try {
        rows = await lib.db.rawQuery(
            'SELECT ${selectCols.join(', ')} FROM ${_q(s.epTable!)} '
            'WHERE ${_q(s.epFk!)} = ? OR CAST(${_q(s.epFk!)} AS TEXT) = ? '
            '${s.epHasRowid ? 'ORDER BY rowid' : ''} LIMIT 2000',
            [fk, '$fk']);
      } catch (_) {
        continue;
      }
      final eps = <String>[];
      for (var i = 0; i < rows.length; i++) {
        final row = rows[i];
        var epName = _str(row['_ep_name']).trim();
        if (epName.isEmpty) epName = '第${i + 1}集';
        var found = _episodesFromText(_str(row['_ep_url']));
        if (found == null) {
          for (var j = 0; j < s.epJsonCols.length; j++) {
            found = _episodesFromText(_str(row['_ep_json$j']));
            if (found != null) break;
          }
        }
        if (found == null) continue;
        // 子表每行可能本身是多集，展开后集名以行内为准；
        // 单集时用子表集名列覆盖默认名
        final parts = found.$2.split('#');
        if (parts.length == 1) {
          // 只按第一个 $ 切集名：地址签名里带 $ 时取 last 会取碎
          final seg = parts.first;
          final idx = seg.indexOf(r'$');
          final url = idx >= 0 ? seg.substring(idx + 1) : seg;
          eps.add('$epName\$$url');
        } else {
          eps.addAll(parts);
        }
      }
      if (eps.isNotEmpty) return ('播放', eps.join('#'));
    }
    return null;
  }

  /// 集 id 即播放直链（vod_play_url 解析出的 url）。
  /// 库里存的是静态地址：常是 http（iOS ATS/源站只开 https 时
  /// AVPlayer 报 Could not connect）、带未编码中文/空格、或
  /// CDN 拦 AppleCoreMedia UA。这里规范化 + 带浏览器 UA，
  /// 并快速探测连通性：原 scheme 连不上时试另一 scheme，
  /// 哪个通给哪个；都探不通仍给原地址（播放器报错为准，
  /// 探测走 Dart socket 与 AVPlayer 路径不完全一致）。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final url = _fixUrl(id);
    if (url.startsWith('magnet:') ||
        url.startsWith('ed2k://') ||
        url.startsWith('thunder://')) {
      throw Exception('该集是磁力/ed2k 链接，暂不支持直接播放');
    }
    if (!url.startsWith('http')) {
      throw Exception('该集没有可播放直链');
    }
    const headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
              'AppleWebKit/605.1.15 (KHTML, like Gecko) '
              'Version/17.0 Mobile/15E148 Safari/604.1',
      'Accept': '*/*',
    };
    final alt = url.startsWith('http://')
        ? 'https://${url.substring(7)}'
        : 'http://${url.substring(8)}';
    // cdn2020 镜像：瑟瑟.db 实测 t26/t27/t30 同路径清单
    // 404/空回复/超时（占库内约 88%），换 t33 同路径清单与
    // 首分片均 200/206。先探镜像，通就用镜像，免在死主机
    // 上先等满探测超时；镜像不通再回原地址/另一 scheme，
    // 用户网络若镜像被拦仍有原路。
    final uri = Uri.tryParse(url);
    if (uri != null &&
        RegExp(r'^t\d+\.cdn2020\.com$').hasMatch(uri.host) &&
        uri.host != 't33.cdn2020.com') {
      final mirror = uri.replace(host: 't33.cdn2020.com').toString();
      if (await _reachable(mirror, headers)) {
        return (url: mirror, parse: false, headers: headers);
      }
    }
    if (await _reachable(url, headers)) {
      return (url: url, parse: false, headers: headers);
    }
    if (await _reachable(alt, headers)) {
      return (url: alt, parse: false, headers: headers);
    }
    return (url: url, parse: false, headers: headers);
  }

  /// 快速连通探测：GET 首字节（Range），6 秒封顶。
  /// 2xx/3xx/206 通；403/405/416 说明服务器在、只是拦探测，
  /// 也算通（不因探测被拦就换 scheme 把好地址换坏）；
  /// 连不上/超时/5xx 算不通，触发另一 scheme 尝试。
  static Future<bool> _reachable(
      String url, Map<String, String> headers) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 6));
      headers.forEach(req.headers.set);
      req.headers.set('Range', 'bytes=0-0');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      // 立刻断开：服务器不认 Range 时 drain 会把整文件下完
      await resp.listen((_) {}).cancel();
      final code = resp.statusCode;
      return code < 400 || code == 403 || code == 405 || code == 416;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}

class _TableInfo {
  final String name;
  final List<String> cols;
  final Map<String, String> colTypes;
  final Map<String, String> fields;
  final List<String> jsonCols;
  final bool hasRowid;
  final bool isView;
  final bool isFts;

  /// 抽样验证含直链的 JSON 列。
  final List<String> jsonPlayCols = [];
  List<Map<String, Object?>> sample = const [];

  /// 封顶 100001 的行数（选主表/兜底用）。
  int rowCount = 0;

  _TableInfo({
    required this.name,
    required this.cols,
    required this.colTypes,
    required this.fields,
    required this.jsonCols,
    required this.hasRowid,
    required this.isView,
    required this.isFts,
  });
}

class _Schema {
  final String table;
  final Map<String, String> fields;
  final List<String> jsonCols;
  final bool hasRowid;
  String? ftsTable;

  /// 子选集表（主表无播放列时）。
  final String? epTable;
  final String? epFk;
  final Map<String, String> epFields;
  final List<String> epJsonCols;
  final bool epHasRowid;

  /// 分类 id -> 名称（有分类表时）。
  Map<String, String> typeNames = const {};

  _Schema({
    required this.table,
    required this.fields,
    this.jsonCols = const [],
    required this.hasRowid,
    this.epTable,
    this.epFk,
    this.epFields = const {},
    this.epJsonCols = const [],
    this.epHasRowid = false,
  });
}

class _Lib {
  final Database db;
  final _Schema schema;
  final File file;
  List<Category>? _cats;

  _Lib(this.db, this.schema, this.file);

  /// 分类 + 计数：830 万行 GROUP BY 不便宜，结果按
  /// 文件大小+修改时间缓存到同目录 sidecar json（写不了就只内存）。
  Future<List<Category>> categories() async {
    if (_cats != null) return _cats!;
    final typeCol = schema.fields['type'];
    if (typeCol == null) return _cats = const [];
    final stat = await file.stat();
    final stamp = '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
    final sidecar = File('${file.path}.sorce-cache.json');
    try {
      final cached = jsonDecode(await sidecar.readAsString());
      if (cached is Map && cached['stamp'] == stamp) {
        final cats = [
          for (final e in (cached['cats'] as List? ?? []))
            if (e is List && e.length == 2)
              Category(
                  id: '${e[0]}',
                  name: '${schema.typeNames['${e[0]}'] ?? e[0]} (${e[1]})')
        ];
        if (cats.isNotEmpty) return _cats = cats;
      }
    } catch (_) {}
    final rows = await db.rawQuery(
        'SELECT ${SqliteSpider._q(typeCol)} AS t, COUNT(*) AS c '
        'FROM ${SqliteSpider._q(schema.table)} '
        "WHERE ${SqliteSpider._q(typeCol)} IS NOT NULL "
        "AND ${SqliteSpider._q(typeCol)} <> '' "
        'GROUP BY t ORDER BY c DESC LIMIT 200');
    final pairs = [
      for (final r in rows) ['${r['t']}', (r['c'] as num?)?.toInt() ?? 0]
    ];
    try {
      await sidecar.writeAsString(
          jsonEncode({'stamp': stamp, 'cats': pairs}),
          flush: false);
    } catch (_) {
      // 外部文件夹只读：内存缓存兜底
    }
    return _cats = [
      for (final p in pairs)
        Category(
            id: '${p[0]}',
            name: '${schema.typeNames['${p[0]}'] ?? p[0]} (${p[1]})')
    ];
  }
}
