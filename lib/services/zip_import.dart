import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';
import 'package:path_provider/path_provider.dart';

/// zip 源包解压与识别：听书插件（ShunSources，manifest.json+scripts）、
/// 猫源（CatVod dist，index.js+index.config.js）、普通源文件打包。
class ZipImport {
  /// 解压目录（App 文档 imported/<包名>/，同名覆盖）。
  final String dir;

  /// ctts / cat / sqlite / generic
  final String format;

  /// 包内 .db/.sqlite/.sqlite3 解压后的绝对路径（sqlite 格式时非空）。
  final List<String> dbPaths;
  final String name;
  final String version;

  /// vod 包入口 json 相对路径（format=vod 时非空）。
  final String entry;

  /// 包内文件相对路径列表。
  final List<String> files;

  const ZipImport({
    required this.dir,
    required this.format,
    required this.name,
    required this.version,
    required this.files,
    this.dbPaths = const [],
    this.entry = '',
  });

  String get formatLabel => switch (format) {
        'ctts' => '听书插件',
        'cat' => '猫源',
        'sqlite' => 'SQLite 本地源库',
        'vod' => 'TVBox 源包',
        _ => 'zip 源包',
      };

  static bool isZip(List<int> bytes) =>
      bytes.length > 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4B &&
      (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07);

  /// 解压 zip 字节到 imported/<包名>/ 并识别格式。
  /// 路径穿越（../）条目跳过；普通文件单文件上限 64MB 防 zip 炸弹，
  /// .db 数据库库不限（全球丽影库 1.1GB 级，流式写盘不进内存）。
  static Future<ZipImport> extract(List<int> bytes, String fileName) async {
    final docs = await getApplicationDocumentsDirectory();
    final tmp = File('${docs.path}/imported/.tmp-${DateTime.now().millisecondsSinceEpoch}.zip');
    await tmp.parent.create(recursive: true);
    await tmp.writeAsBytes(bytes, flush: true);
    try {
      return await extractFile(tmp.path, fileName);
    } finally {
      try { await tmp.delete(); } catch (_) {}
    }
  }

  /// 流式解压 zip 文件（大库 zip 不把整包读进内存）：
  /// ZipDecoder.decodeStream + ArchiveFile.writeContent 逐条写盘。
  /// onProgress 收到 (已解压条目数, 总条目数)。
  static Future<ZipImport> extractFile(String zipPath, String fileName,
      {void Function(int done, int total)? onProgress}) async {
    final input = InputFileStream(zipPath);
    final archive = ZipDecoder().decodeStream(input);
    final base = fileName
        .replaceAll(RegExp(r'\.zip$', caseSensitive: false), '')
        .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/imported/$base');
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    final files = <String>[];
    final dbPaths = <String>[];
    var done = 0;
    for (final f in archive.files) {
      done++;
      onProgress?.call(done, archive.files.length);
      var rel = f.name.replaceAll('\\', '/');
      // 部分打包工具把中文文件名写成 #U78c1#U529b 转义，
      // 还原成真名，否则 vod.json 里 ./xx磁力.py 对不上文件。
      rel = rel.replaceAllMapped(RegExp(r'#U([0-9a-fA-F]{4})'),
          (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)));
      if (rel.startsWith('/') || rel.split('/').contains('..')) continue;
      if (!f.isFile) continue;
      final isDb = RegExp(r'\.(db|sqlite3?)$', caseSensitive: false)
          .hasMatch(rel);
      if (!isDb && f.size > 64 * 1024 * 1024) continue;
      final out = File('${dir.path}/$rel');
      await out.parent.create(recursive: true);
      final output = OutputFileStream(out.path);
      f.writeContent(output);
      await output.close();
      files.add(rel);
      if (isDb) dbPaths.add(out.path);
    }
    await input.close();
    if (files.isEmpty) throw Exception('zip 里没有可解压的文件');
    if (dbPaths.isNotEmpty) {
      return ZipImport(
          dir: dir.path,
          format: 'sqlite',
          name: base,
          version: '',
          files: files,
          dbPaths: dbPaths);
    }

    String? find(String basename) {
      for (final f in files) {
        if (f.split('/').last == basename) return f;
      }
      return null;
    }

    Future<String> readRel(String rel) =>
        File('${dir.path}/$rel').readAsString();

    // 听书插件：manifest.json {name,version,scripts[]} + registerSource
    final manifestRel = find('manifest.json');
    if (manifestRel != null) {
      try {
        final m = jsonDecode(await readRel(manifestRel));
        if (m is Map && m['scripts'] is List) {
          final scripts = m['scripts'] as List;
          final first = scripts.isEmpty ? null : scripts.first;
          final scriptRel = first == null ? null : find('$first');
          final code =
              scriptRel == null ? '' : await readRel(scriptRel);
          final all = StringBuffer(code);
          for (final s in (m['scripts'] as List).take(3)) {
            final r = find('$s');
            if (r != null && r != scriptRel) all.write(await readRel(r));
          }
          if (all.toString().contains('registerSource')) {
            return ZipImport(
              dir: dir.path,
              format: 'ctts',
              name: '${m['name'] ?? base}',
              version: '${m['version'] ?? ''}',
              files: files,
            );
          }
        }
      } catch (_) {}
    }

    // 猫源：index.js（CatVod bundle，含 catServerFactory）+ index.config.js
    final indexRel = find('index.js');
    if (indexRel != null && find('index.config.js') != null) {
      final head = await File('${dir.path}/$indexRel')
          .openRead(0, 2 * 1024 * 1024)
          .transform(utf8.decoder)
          .join()
          .catchError((_) => '');
      // catServerFactory 在 bundle 后部，前 2MB 可能没有；全文件查一次
      final isCat = head.contains('catServerFactory') ||
          (await readRel(indexRel)).contains('catServerFactory');
      if (isCat) {
        return ZipImport(
          dir: dir.path,
          format: 'cat',
          name: base,
          version: '',
          files: files,
        );
      }
    }

    // TVBox 源包：包内 json 含 sites[]（如 vod.json + 同目录
    // 相对路径 py/js 爬虫）。整包保留，入口 json 作订阅，
    // 相对 api 按包目录解析；只取单个文件会丢同目录爬虫。
    for (final rel in files.where(
        (e) => e.toLowerCase().endsWith('.json'))) {
      try {
        final j = jsonDecode(await readRel(rel));
        if (j is Map && j['sites'] is List && (j['sites'] as List).isNotEmpty) {
          return ZipImport(
              dir: dir.path,
              format: 'vod',
              name: base,
              version: '',
              files: files,
              entry: rel);
        }
      } catch (_) {}
    }

    return ZipImport(
        dir: dir.path, format: 'generic', name: base, version: '', files: files);
  }
}
