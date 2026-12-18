import 'dart:io';

import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../models/models.dart';
import 'spider.dart';
import 'tvbox.dart';

/// SQLite 本地源库（.db 文件导入）：读 videos 表作本地点播源。
/// 表结构：vod_id/title/vod_pic/play_url/vod_play_url/vod_content/
/// type_name/vod_year/vod_remarks/content_type（样本 1000 行）。
/// 分类 = type_name，详情选集解析 vod_play_url（集名$url#…，
/// 线路 $$$ 分隔；无 $ 时整串作单集直链，play_url 兜底）。
/// Site.type=12，Site.api = .db 的 file:// 或本地路径。
/// Windows 无 sqflite 原生实现，走 sqflite_common_ffi。
/// 未真机验证（样本已用 sqlite3 核对表结构/行数/分类）。
class SqliteSpider implements Spider {
  @override
  final String name;

  /// .db 文件的 file:// URI 或本地绝对路径。
  final String api;

  SqliteSpider({required this.name, required this.api});

  static final _dbs = <String, Future<Database>>{};
  static bool _ffiReady = false;

  String get _path => api.startsWith('file://') ? TvBox.filePath(api) : api;

  Future<Database> _db() {
    return _dbs.putIfAbsent(_path, () async {
      if (!_ffiReady && (Platform.isWindows || Platform.isLinux)) {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        _ffiReady = true;
      }
      if (!await File(_path).exists()) {
        throw Exception('本地源库文件不存在：$_path');
      }
      final db = await openDatabase(_path, readOnly: true);
      final tables = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='videos'");
      if (tables.isEmpty) {
        throw Exception('该 .db 里没有 videos 表，不是支持的源库格式');
      }
      return db;
    });
  }

  Vod _vod(Map<String, Object?> r) => Vod(
        id: '${r['vod_id'] ?? r['rowid'] ?? ''}',
        name: '${r['title'] ?? ''}',
        pic: '${r['vod_pic'] ?? ''}',
        remarks: '${r['vod_remarks'] ?? ''}',
        year: '${r['vod_year'] ?? ''}'.isEmpty ? null : '${r['vod_year']}',
        area: '${r['type_name'] ?? ''}'.isEmpty
            ? null
            : '${r['type_name']}',
        content: '${r['vod_content'] ?? ''}',
      );

  static const _cols =
      'rowid, vod_id, title, vod_pic, vod_year, vod_remarks, type_name';

  @override
  Future<void> init(String? ext) async {
    await _db();
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final db = await _db();
    final catRows = await db.rawQuery(
        'SELECT type_name, COUNT(*) AS c FROM videos '
        "WHERE type_name IS NOT NULL AND type_name <> '' "
        'GROUP BY type_name ORDER BY c DESC');
    final cats = [
      for (final r in catRows)
        Category(id: '${r['type_name']}', name: '${r['type_name']} (${r['c']})')
    ];
    final rows = await db.rawQuery(
        'SELECT $_cols FROM videos ORDER BY rowid DESC LIMIT 60');
    return (cats, rows.map(_vod).where((v) => v.name.isNotEmpty).toList());
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async {
    final db = await _db();
    const limit = 60;
    final rows = await db.rawQuery(
        'SELECT $_cols FROM videos WHERE type_name = ? '
        'ORDER BY rowid DESC LIMIT ? OFFSET ?',
        [typeId, limit, (page - 1) * limit]);
    return rows.map(_vod).where((v) => v.name.isNotEmpty).toList();
  }

  @override
  Future<List<Vod>> search(String keyword) async {
    final db = await _db();
    final rows = await db.rawQuery(
        'SELECT $_cols FROM videos WHERE title LIKE ? '
        'ORDER BY rowid DESC LIMIT 100',
        ['%$keyword%']);
    return rows.map(_vod).where((v) => v.name.isNotEmpty).toList();
  }

  @override
  Future<Vod?> detail(String id) async {
    final db = await _db();
    var rows = await db.rawQuery(
        'SELECT rowid, * FROM videos WHERE vod_id = ? LIMIT 1', [id]);
    if (rows.isEmpty) {
      rows = await db.rawQuery(
          'SELECT rowid, * FROM videos WHERE rowid = ? LIMIT 1',
          [int.tryParse(id) ?? -1]);
    }
    if (rows.isEmpty) return null;
    final r = rows.first;
    final base = _vod(r);
    var playUrl = '${r['vod_play_url'] ?? ''}'.trim();
    if (playUrl.isEmpty) playUrl = '${r['play_url'] ?? ''}'.trim();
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
      } else {
        froms = '播放';
        urls = '播放\$$playUrl';
      }
    }
    return Vod(
      id: base.id,
      name: base.name,
      pic: base.pic,
      remarks: base.remarks,
      year: base.year,
      area: base.area,
      content: base.content,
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
