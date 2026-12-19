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
/// 表结构自动探测：遍历用户表/视图，按字段别名打分选主表
/// （videos/vod/video/movies 等表名与 vod_id/title/vod_pic/
/// play_url/vod_play_url/type_name 等字段变体都认）。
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
        final db = await openDatabase(path, readOnly: true);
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
        if (schema == null) {
          await db.close();
          _dbs.remove(_path);
          throw Exception('该 .db 里没有可识别的影视表'
              '（需要标题+播放地址字段），不是支持的源库格式');
        }
        return _Lib(db, schema, file);
      });

  // ---------- 表结构探测 ----------

  static const _aliases = <String, List<String>>{
    'id': ['vod_id', 'id', 'video_id', 'vid', 'vodid'],
    'title': ['title', 'vod_name', 'name', 'vod_title'],
    'pic': [
      'vod_pic', 'pic', 'cover', 'poster', 'image', 'thumb',
      'vod_pic_thumb', 'img', 'picture'
    ],
    'play': ['vod_play_url', 'play_url', 'play_urls', 'vod_url'],
    'url': ['url', 'm3u8', 'link', 'play_link', 'video_url', 'src'],
    'content': [
      'vod_content', 'content', 'desc', 'description', 'intro',
      'vod_blurb', 'summary'
    ],
    'type': [
      'type_name', 'category', 'type', 'genre', 'class', 'vod_class',
      'cate', 'category_name'
    ],
    'year': ['vod_year', 'year'],
    'remarks': ['vod_remarks', 'remarks', 'remark', 'note', 'vod_note'],
    'actor': ['vod_actor', 'actor', 'actors', 'cast'],
    'director': ['vod_director', 'director'],
    'area': ['vod_area', 'area', 'region', 'country'],
  };

  static Future<_Schema?> _probe(Database db) async {
    final tables = await db.rawQuery(
        "SELECT name, type, sql FROM sqlite_master "
        "WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%'");
    _Schema? best;
    var bestScore = 0;
    String? ftsTable;
    for (final t in tables) {
      final tname = '${t['name']}';
      final sql = '${t['sql'] ?? ''}'.toLowerCase();
      final isFts = sql.contains('using fts');
      // FTS 影子表（_data/_idx/_content/_docsize/_config）跳过
      if (RegExp(r'_(data|idx|content|docsize|config)$').hasMatch(tname)) {
        continue;
      }
      List<Map<String, Object?>> cols;
      try {
        cols = await db.rawQuery('PRAGMA table_info(${_q(tname)})');
      } catch (_) {
        continue;
      }
      final colNames = [for (final c in cols) '${c['name']}'];
      final lower = {for (final c in colNames) c.toLowerCase(): c};
      if (isFts) {
        // FTS 表留作搜索加速（需含标题类字段）
        if (_aliases['title']!.any(lower.containsKey)) ftsTable = tname;
        continue;
      }
      final fields = <String, String>{};
      for (final e in _aliases.entries) {
        for (final a in e.value) {
          if (lower.containsKey(a)) {
            fields[e.key] = lower[a]!;
            break;
          }
        }
      }
      // 主表必须有标题 + 播放地址（play 或 url 任一）
      if (!fields.containsKey('title') ||
          !(fields.containsKey('play') || fields.containsKey('url'))) {
        continue;
      }
      var score = fields.length * 2;
      final lt = tname.toLowerCase();
      if (lt == 'videos' || lt == 'vod') score += 20;
      if (lt.contains('video') || lt.contains('vod') || lt.contains('movie')) {
        score += 10;
      }
      if (t['type'] == 'view') score -= 2;
      if (score > bestScore) {
        bestScore = score;
        best = _Schema(
          table: tname,
          fields: fields,
          hasRowid: !sql.contains('without rowid'),
        );
      }
    }
    if (best != null && ftsTable != null) best.ftsTable = ftsTable;
    return best;
  }

  static String _q(String ident) => '"${ident.replaceAll('"', '""')}"';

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
      ].join(', ');

  Vod _vod(Map<String, Object?> r) {
    String v(String k) => '${r[k] ?? ''}';
    final id = v('id').isNotEmpty ? v('id') : v('_rowid');
    return Vod(
      id: id,
      name: v('title'),
      pic: v('pic'),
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
    final rows = await lib.db.rawQuery(
        'SELECT ${_listCols(s)} FROM ${_q(s.table)} '
        'WHERE ${conds.join(' OR ')} ${_order(s)} LIMIT 100',
        args);
    return rows.map(_vod).where((v) => v.name.isNotEmpty).toList();
  }

  @override
  Future<Vod?> detail(String id) async {
    final lib = await _lib();
    final s = lib.schema;
    final cols = [
      if (s.hasRowid) 'rowid AS _rowid',
      for (final f in _aliases.keys) _col(s, f),
    ].join(', ');
    var rows = const <Map<String, Object?>>[];
    final idCol = s.fields['id'];
    if (idCol != null) {
      rows = await lib.db.rawQuery(
          'SELECT $cols FROM ${_q(s.table)} WHERE ${_q(idCol)} = ? LIMIT 1',
          [id]);
    }
    if (rows.isEmpty && s.hasRowid) {
      rows = await lib.db.rawQuery(
          'SELECT $cols FROM ${_q(s.table)} WHERE rowid = ? LIMIT 1',
          [int.tryParse(id) ?? -1]);
    }
    if (rows.isEmpty) return null;
    final r = rows.first;
    final base = _vod(r);
    var playUrl = '${r['play'] ?? ''}'.trim();
    if (playUrl.isEmpty) playUrl = '${r['url'] ?? ''}'.trim();
    String? froms;
    String? urls;
    if (playUrl.isNotEmpty) {
      if (playUrl.contains(r'$')) {
        // 集名$url#集名$url，线路间 $$$（无线路名时给默认名）
        final groups = playUrl.split(r'$$$');
        froms = [
          for (var i = 0; i < groups.length; i++)
            groups.length == 1 ? '播放' : '线路${i + 1}'
        ].join(r'$$$');
        urls = playUrl;
      } else if (playUrl.contains('#') && playUrl.contains('http')) {
        // 无 $ 的多集：url#url#… 编号作集名
        final eps = playUrl
            .split('#')
            .map((e) => e.trim())
            .where((e) => e.startsWith('http'))
            .toList();
        if (eps.isNotEmpty) {
          froms = '播放';
          urls = [
            for (var i = 0; i < eps.length; i++) '第${i + 1}集\$${eps[i]}'
          ].join('#');
        }
      } else {
        froms = '播放';
        urls = '播放\$$playUrl';
      }
    }
    String v(String k) => '${r[k] ?? ''}';
    return Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      remarks: base.remarks,
      year: base.year,
      area: v('area').isNotEmpty ? v('area') : base.area,
      actor: base.actor,
      director: v('director').isEmpty ? null : v('director'),
      content: v('content'),
      playFrom: froms,
      playUrl: urls,
    );
  }

  /// 集 id 即播放直链（vod_play_url 解析出的 url）。
  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    if (!id.startsWith('http')) {
      throw Exception('该集没有可播放直链');
    }
    return (url: id, parse: false, headers: const <String, String>{});
  }
}

class _Schema {
  final String table;
  final Map<String, String> fields;
  final bool hasRowid;
  String? ftsTable;
  _Schema({required this.table, required this.fields, required this.hasRowid});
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
