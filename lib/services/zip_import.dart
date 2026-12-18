import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';

/// zip 源包解压与识别：听书插件（ShunSources，manifest.json+scripts）、
/// 猫源（CatVod dist，index.js+index.config.js）、普通源文件打包。
class ZipImport {
  /// 解压目录（App 文档 imported/<包名>/，同名覆盖）。
  final String dir;

  /// ctts / cat / generic
  final String format;
  final String name;
  final String version;

  /// 包内文件相对路径列表。
  final List<String> files;

  const ZipImport({
    required this.dir,
    required this.format,
    required this.name,
    required this.version,
    required this.files,
  });

  String get formatLabel => switch (format) {
        'ctts' => '听书插件',
        'cat' => '猫源',
        _ => 'zip 源包',
      };

  static bool isZip(List<int> bytes) =>
      bytes.length > 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4B &&
      (bytes[2] == 0x03 || bytes[2] == 0x05 || bytes[2] == 0x07);

  /// 解压 zip 字节到 imported/<包名>/ 并识别格式。
  /// 路径穿越（../）条目跳过；单文件上限 64MB 防 zip 炸弹。
  static Future<ZipImport> extract(List<int> bytes, String fileName) async {
    final archive = ZipDecoder().decodeBytes(bytes);
    final base = fileName
        .replaceAll(RegExp(r'\.zip$', caseSensitive: false), '')
        .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/imported/$base');
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    final files = <String>[];
    for (final f in archive.files) {
      var rel = f.name.replaceAll('\\', '/');
      // 去掉顶层同名目录层（dist/index.js -> index.js 视情况保留原样，
      // 识别时按 basename 找，路径不强求）
      if (rel.startsWith('/') || rel.split('/').contains('..')) continue;
      if (!f.isFile) continue;
      if (f.size > 64 * 1024 * 1024) continue;
      final out = File('${dir.path}/$rel');
      await out.parent.create(recursive: true);
      await out.writeAsBytes(f.content as List<int>, flush: true);
      files.add(rel);
    }
    if (files.isEmpty) throw Exception('zip 里没有可解压的文件');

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

    return ZipImport(
        dir: dir.path, format: 'generic', name: base, version: '', files: files);
  }
}
