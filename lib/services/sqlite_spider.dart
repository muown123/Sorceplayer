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
/// - 真认不出时报错列出库中全部表名，方便对症。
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
      '编号', '影片id', '视频id', '主键'
    ],
    'title': [
      'title', 'vod_name', 'name', 'vod_title', 'video_title',
      'video_name', 'movie_name', 'movie_title', 'film_name',
      'vodname', 'caption', 'headline', 'subject',
      '标题', '名称', '片名', '剧名', '视频名称', '影片名',
      '影片名称', '视频标题', '名字', '剧集名称'
    ],
    'pic': [
      'vod_pic', 'pic', 'cover', 'poster', 'image', 'thumb',
      'vod_pic_thumb', 'img', 'picture', 'cover_url', 'poster_url',
      'image_url', 'thumb_url', 'thumbnail', 'vod_img',
      '封面', '图片', '海报', '缩略图', '封面图', '封面地址',
      '图片地址', '海报地址'
    ],
    'play': [
      'vod_play_url', 'play_url', 'play_urls', 'vod_url',
      'vod_play', 'playurl', 'playback_url', 'episode_url',
      'episodes_url', '播放地址', '播放链接', '播放源', '播放'
    ],
    'url': [
      'url', 'm3u8', 'link', 'play_link', 'video_url', 'src',
      'stream_url', 'stream', 'source_url', 'file_url',
      'm3u8_url', 'mp4_url', 'download_url', 'address',
      '链接', '地址', '视频地址', '直链', '源地址', '资源地址'
    ],
    'content': [
      'vod_content', 'content', 'desc', 'description', 'intro',
      'vod_blurb', 'summary', 'synopsis', 'plot',
      '简介', '描述', '剧情', '内容', '剧情简介', '介绍'
    ],
    'type': [
      'type_name', 'category', 'type', 'genre', 'class', 'vod_class',
      'cate', 'category_name', 'kind', '分类', '类别', '类型',
      '题材', '分类名称', '频道'
    ],
    'year': ['vod_year', 'year', '年份', '年', '上映年份', '年代'],
    'remarks': [
      'vod_remarks', 'remarks', 'remark', 'note', 'vod_note',
      'status', '备注', '状态', '更新状态', '集数', '清晰度'
    ],
    'actor': [
      'vod_actor', 'actor', 'actors', 'cast', 'starring',
      '演员', '主演', '出演'
    ],
    'director': ['vod_director', 'director', '导演'],
    'area': [
      'vod_area', 'area', 'region', 'country', '地区', '国家',
      '区域', '产地'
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
    'parent_id', 'vid', 'vodid', '影片id', '视频id', '主表id'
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

  static List<String> _urlsIn(String s) =>
      _urlRe.allMatches(s).map((m) => m.group(0)!).toList();

  /// 文本里是否有可播放直链（媒体后缀或 TVBox 集格式）。
  static bool _hasPlayable(String s) {
    if (s.contains(r'$$$') && s.contains('http')) return true;
    if (s.contains(r'$http')) return true;
    for (final u in _urlsIn(s)) {
      if (_mediaExtRe.hasMatch(u)) return true;
    }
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
    var s = u.trim();
    if (s.startsWith('//')) s = 'https:$s';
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
      if (!_mediaExtRe.hasMatch(u) &&
          !u.contains('.m3u8') &&
          hint.isEmpty &&
          name.isEmpty) {
        // 无媒体后缀又无集名上下文的裸链接多半不是播放地址
        // （官网/详情页），不收；有集名则收（签名直链常无后缀）
        return;
      }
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
    for (final t in tables) {
      final tname = '${t['name']}';
      final sql = '${t['sql'] ?? ''}'.toLowerCase();
      final isFts = sql.contains('using fts');
      // FTS 影子表跳过
      if (RegExp(r'_(data|idx|content|docsize|config|segdir|segments|stat)$')
          .hasMatch(tname)) {
        continue;
      }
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

    // 3) 抽样按值识别：别名/模糊没认全的表（缺标题/播放/封面，
    // 或有 JSON 列待验证）抽 12 行看值。表太多时先按已认字段数
    // 排序，只抽前 60 张，防大库多表探测拖慢打开。
    final sorted = [...infos]..sort((a, b) =>
        (b.fields.length + b.jsonCols.length) -
        (a.fields.length + a.jsonCols.length));
    var sampled = 0;
    for (final info in sorted) {
      final need = !info.fields.containsKey('title') ||
          !(info.fields.containsKey('play') ||
              info.fields.containsKey('url')) ||
          info.jsonCols.isNotEmpty ||
          !info.fields.containsKey('pic');
      if (!need || sampled >= 60) continue;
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
        final found = _findChild(info, infos);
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
          info.name.contains('视频') ||
          info.name.contains('影视') ||
          info.name.contains('影片')) {
        score += 10;
      }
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
      final shown = tableNames.take(30).join('、');
      final more =
          tableNames.length > 30 ? ' 等共 ${tableNames.length} 张' : '';
      throw Exception('该 .db 里没有可识别的影视表'
          '（需要标题+播放地址字段，JSON 列/子选集表也认）。'
          '库中的表：$shown$more');
    }
    if (ftsTable != null && ftsTable != best.table) {
      best.ftsTable = ftsTable;
    }
    return best;
  }

  /// 抽样 12 行（跳过 BLOB 列，防大图拖慢探测）。
  static Future<void> _sample(Database db, _TableInfo info) async {
    final cols = [
      for (final c in info.cols)
        if (!(info.colTypes[c] ?? '').contains('BLOB')) c
    ];
    if (cols.isEmpty) return;
    try {
      info.sample = await db.rawQuery(
          'SELECT ${info.hasRowid ? 'rowid AS _rowid, ' : ''}'
          '${cols.map(_q).join(', ')} FROM ${_q(info.name)} LIMIT 12');
    } catch (_) {
      info.sample = const [];
    }
  }

  /// 按抽样值补认字段：播放列 / JSON 列 / 封面列 / 标题列。
  static void _sniff(_TableInfo info) {
    if (info.sample.isEmpty) return;
    final used = info.fields.values.toSet();
    for (final c in info.cols) {
      final vals = [
        for (final r in info.sample)
          if (r[c] != null && '${r[c]}'.trim().isNotEmpty) '${r[c]}'
      ];
      if (vals.isEmpty) continue;
      final playable =
          vals.where((v) => _hasPlayable(v)).length;
      final jsonPlayable =
          vals.where((v) => _jsonHasPlayable(v)).length;
      final images = vals.where((v) => _hasImage(v)).length;
      // JSON 列验证：名字像 JSON 列或值本身是含直链的 JSON
      if (jsonPlayable > 0 &&
          (info.jsonCols.contains(c) || jsonPlayable * 2 >= vals.length)) {
        if (!info.jsonPlayCols.contains(c)) info.jsonPlayCols.add(c);
        continue;
      }
      if (used.contains(c)) continue;
      if (playable > 0 &&
          !info.fields.containsKey('play') &&
          !info.fields.containsKey('url')) {
        info.fields['play'] = c;
        used.add(c);
        continue;
      }
      // 单直链列（无媒体后缀的签名地址）：值几乎全是单个 http
      // 链接且列名带 url/link/address 语义时认作播放列
      final singleUrls = vals
          .where((v) =>
              (v.trim().startsWith('http://') ||
                  v.trim().startsWith('https://')) &&
              !v.contains(' ') &&
              !_imageExtRe.hasMatch(v.trim()))
          .length;
      final lc = c.toLowerCase();
      if (singleUrls * 2 >= vals.length &&
          (lc.contains('url') ||
              lc.contains('link') ||
              lc.contains('addr') ||
              lc.contains('play') ||
              c.contains('地址') ||
              c.contains('链接')) &&
          !info.fields.containsKey('play') &&
          !info.fields.containsKey('url')) {
        info.fields['url'] = c;
        used.add(c);
        continue;
      }
      if (images > 0 && !info.fields.containsKey('pic')) {
        info.fields['pic'] = c;
        used.add(c);
        continue;
      }
    }
    // 标题列兜底：纯文本、非链接/JSON/纯数字、长度适中、区分度高
    if (!info.fields.containsKey('title')) {
      String? bestCol;
      var bestScore = 0;
      for (final c in info.cols) {
        if (used.contains(c) || info.jsonPlayCols.contains(c)) continue;
        final vals = [
          for (final r in info.sample)
            if (r[c] != null && '${r[c]}'.trim().isNotEmpty)
              '${r[c]}'.trim()
        ];
        if (vals.length < 2) continue;
        final ok = vals.where((v) =>
            !v.startsWith('http') &&
            !v.startsWith('{') &&
            !v.startsWith('[') &&
            v.length >= 2 &&
            v.length <= 120 &&
            !RegExp(r'^\d+(\.\d+)?$').hasMatch(v) &&
            !RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(v));
        if (ok.length * 2 < vals.length) continue;
        final distinct = vals.toSet().length;
        final score = distinct * 2 + ok.length;
        if (score > bestScore) {
          bestScore = score;
          bestCol = c;
        }
      }
      if (bestCol != null) info.fields['title'] = bestCol;
    }
  }

  /// 主表无播放列时找子选集表：有地址列 + 外键列，
  /// 外键值与主表 id/rowid 抽样有交集，或外键名足够明确。
  static (_TableInfo, String)? _findChild(
      _TableInfo main, List<_TableInfo> infos) {
    final mainIds = <String>{};
    final idCol = main.fields['id'];
    for (final r in main.sample) {
      if (idCol != null && r[idCol] != null) mainIds.add('${r[idCol]}');
      if (r['_rowid'] != null) mainIds.add('${r['_rowid']}');
    }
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
        if (!strong && lc != 'id') continue;
        // 子表自己的 id 主键不是外键（除非值与主表有交集）
        var overlap = false;
        if (mainIds.isNotEmpty && child.sample.isNotEmpty) {
          overlap = child.sample
              .any((r) => r[c] != null && mainIds.contains('${r[c]}'));
        }
        if (strong || overlap) return (child, c);
      }
    }
    return null;
  }

  // ---------- 查询 ----------

  String _col(_Schema s, String field) {
    final c = s.fields[field];
    return c == null ? "''" : '${_q(c)} AS $field';
  }

  String _listCols(_Schema s) => [
        if (s.hasRowid) 'rowid AS _rowid',
        for (final f in [
          'id', 'title', 'pic', 'year', 'remarks', 'type', 'actor'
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

  Vod _vod(Map<String, Object?> r) {
    String v(String k) => '${r[k] ?? ''}';
    final id = v('id').isNotEmpty ? v('id') : v('_rowid');
    return Vod(
      id: id,
      name: _cleanTitle(v('title'), v('_json')),
      pic: _cleanPic(v('pic'), v('_json')),
      remarks: v('remarks'),
      year: v('year').isEmpty ? null : v('year'),
      area: v('type').isEmpty ? null : v('type'),
      actor: v('actor').isEmpty ? null : v('actor'),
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
            'WHERE ${_q(typeCol)} = ? ${_order(s)} LIMIT ? OFFSET ?',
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
    final playUrl = raw.trim();
    if (playUrl.isEmpty) return null;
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
    if (playUrl.contains(r'$')) {
      // 集名$url#集名$url，线路间 $$$（无线路名时给默认名）
      final groups = playUrl.split(r'$$$');
      final froms = [
        for (var i = 0; i < groups.length; i++)
          groups.length == 1 ? '播放' : '线路${i + 1}'
      ].join(r'$$$');
      return (froms, playUrl);
    }
    // 多集裸链接：# 或换行分隔
    final parts = playUrl
        .split(RegExp(r'[#\r\n]+'))
        .map((e) => _fixUrl(e))
        .where((e) => e.startsWith('http'))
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
    String v(String k) => '${r[k] ?? ''}';
    final jsonVals = [
      for (var i = 0; i < s.jsonCols.length; i++) v('_json$i')
    ];
    final base = _vod({...r, '_json': jsonVals.isEmpty ? '' : jsonVals.first});

    // 选集来源依次：播放列文本 -> JSON 列 -> 子选集表
    (String, String)? eps = _episodesFromText(v('play'));
    eps ??= _episodesFromText(v('url'));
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
        var epName = '${row['_ep_name'] ?? ''}'.trim();
        if (epName.isEmpty) epName = '第${i + 1}集';
        var found = _episodesFromText('${row['_ep_url'] ?? ''}');
        if (found == null) {
          for (var j = 0; j < s.epJsonCols.length; j++) {
            found = _episodesFromText('${row['_ep_json$j'] ?? ''}');
            if (found != null) break;
          }
        }
        if (found == null) continue;
        // 子表每行可能本身是多集，展开后集名以行内为准；
        // 单集时用子表集名列覆盖默认名
        final parts = found.$2.split('#');
        if (parts.length == 1) {
          final url = parts.first.split(r'$').last;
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
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final url = _fixUrl(id);
    if (!url.startsWith('http')) {
      throw Exception('该集没有可播放直链');
    }
    return (url: url, parse: false, headers: const <String, String>{});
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
              Category(id: '${e[0]}', name: '${e[0]} (${e[1]})')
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
      for (final p in pairs) Category(id: '${p[0]}', name: '${p[0]} (${p[1]})')
    ];
  }
}
