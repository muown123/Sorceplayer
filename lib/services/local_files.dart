import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本地导入源文件引用：只存相对 Documents 的路径
/// （imported_files/文件名、media_sources/<kind>/文件名、
/// imported/<包名>/…），读取时拼当前 Documents。
///
/// 旧版存的是绝对容器路径 file:///var/mobile/Containers/…/
/// Documents/imported_files/%E7%B3%96%E5%BF%83…%20enc.js，
/// 重装/换签后容器 UUID 变了就 PathNotFound。这里统一迁移：
/// percent-decode 后取 imported_files/ 等目录后段拼当前
/// Documents；拼不到再按解码后的文件名在导入目录里找
/// （含空格/中文名、双重编码）。
class LocalFileMissingException implements Exception {
  final String message;
  const LocalFileMissingException(this.message);
  @override
  String toString() => message;
}

class LocalFiles {
  static String? _docsPath;

  /// App 启动时调一次，缓存 Documents 路径供同步 filePath 使用。
  static Future<void> init() async {
    try {
      _docsPath = (await getApplicationDocumentsDirectory()).path;
    } catch (_) {}
  }

  static Future<String> docsPath() async =>
      _docsPath ??= (await getApplicationDocumentsDirectory()).path;

  static const _roots = ['imported_files', 'media_sources', 'imported'];

  /// 相对引用：imported_files/x.js 等（新版存储格式）。
  static bool isRelativeRef(String s) {
    final t = s.trim();
    return _roots.any((r) => t == r || t.startsWith('$r/'));
  }

  /// 本地引用：相对引用 / file:// / 裸绝对路径。
  static bool isLocalRef(String s) {
    final t = s.trim();
    return isRelativeRef(t) ||
        t.startsWith('file://') ||
        t.startsWith('file:') ||
        t.startsWith('/');
  }

  /// 安全 percent-decode：逐级解到稳定（双重编码），
  /// 裸 % / 已解码中文不抛错。注意先解码再找文件：
  /// %E7%B3%96%E5%BF%83Vlog-v1.6.2%20enc.js
  /// -> 糖心Vlog-v1.6.2 enc.js。
  static String decode(String s) {
    var out = s;
    for (var i = 0; i < 3 && out.contains('%'); i++) {
      try {
        final d = Uri.decodeComponent(out);
        if (d == out) break;
        out = d;
      } catch (_) {
        break;
      }
    }
    return out;
  }

  /// 任意本地引用 -> 相对 Documents 的路径；不在导入目录下
  /// （外部文件夹等）返回 null。目录引用保留尾斜杠。
  static String? relativeOf(String ref) {
    var t = decode(ref.trim());
    if (t.startsWith('file://')) {
      t = t.substring('file://'.length);
      // file://host/path 形式 host 一般为空或 localhost
      if (!t.startsWith('/')) {
        final i = t.indexOf('/');
        if (i < 0) return null;
        final host = t.substring(0, i);
        if (host.isNotEmpty && host != 'localhost') {
          // file://imported_files/x.js 这类相对写法
          if (_roots.contains(host)) return t;
          return null;
        }
        t = t.substring(i);
      }
    } else if (t.startsWith('file:')) {
      t = t.substring('file:'.length);
    }
    t = t.replaceAll('\\', '/');
    final trailingSlash = t.endsWith('/');
    // 去掉 ./ 前缀与多余斜杠段
    final segs = t.split('/').where((e) => e.isNotEmpty && e != '.').toList();
    if (segs.isEmpty) return null;
    // 找最后一个导入根目录段（路径里可能多层同名，取最靠后
    // 且其前是 Documents 或为首段的那个）。
    var idx = -1;
    for (var i = segs.length - 1; i >= 0; i--) {
      if (!_roots.contains(segs[i])) continue;
      if (i == 0 || segs[i - 1] == 'Documents') {
        idx = i;
        break;
      }
      idx = i; // 兜底：旧绝对路径无 Documents 段也认
      break;
    }
    if (idx < 0) return null;
    // 相对引用本身（首段即根）或 Documents 下的导入目录才迁移；
    // 外部路径里偶然有 imported_files 段且不在 Documents 下时，
    // 上面兜底仍会认——旧容器路径正是这种，宁可迁移。
    final rel = segs.sublist(idx).join('/');
    return trailingSlash && !rel.endsWith('/') ? '$rel/' : rel;
  }

  /// 存储用引用：导入目录下的文件一律相对路径，其余原样
  /// （外部文件夹/链接不动）。
  static String storedRef(String ref) => relativeOf(ref) ?? ref;

  /// 解码后的文件名（展示/按名找回用）。
  static String fileNameOf(String ref) {
    final t = decode(ref.trim()).replaceAll('\\', '/');
    final segs = t.split('/').where((e) => e.isNotEmpty).toList();
    return segs.isEmpty ? ref : segs.last;
  }

  /// 同步拼路径（docs 已 init 时准确；未 init 时相对引用
  /// 原样返回，异步入口会先 docsPath() 再走 resolvePath）。
  static String syncPath(String ref) {
    final rel = relativeOf(ref);
    if (rel != null) {
      final docs = _docsPath;
      return docs == null ? rel : '$docs/$rel';
    }
    var t = decode(ref.trim());
    if (t.startsWith('file://')) {
      try {
        return Uri.parse(ref.trim()).toFilePath();
      } catch (_) {
        t = t.substring('file://'.length);
      }
    } else if (t.startsWith('file:')) {
      t = t.substring('file:'.length);
    }
    return t;
  }

  /// 解析到当前容器里的实际路径：先拼相对路径，文件不在
  /// 再按解码文件名在导入目录（imported_files/media_sources/
  /// imported）递归找同名文件。找不到返回拼好的候选路径
  /// （不存在），由 requireFile/readText 给明确提示。
  static Future<String> resolvePath(String ref) async {
    final docs = await docsPath();
    final rel = relativeOf(ref);
    if (rel != null) {
      final candidate = '$docs/$rel';
      if (await File(candidate).exists() ||
          await Directory(candidate).exists()) {
        return candidate;
      }
      final found = await _findByName(docs, fileNameOf(ref),
          preferRoot: rel.split('/').first);
      return found ?? candidate;
    }
    final p = syncPath(ref);
    if (await File(p).exists() || await Directory(p).exists()) return p;
    // 旧绝对路径（容器已变）：按文件名去导入目录里找
    final found = await _findByName(docs, fileNameOf(ref));
    return found ?? p;
  }

  static Future<String?> _findByName(String docs, String name,
      {String? preferRoot}) async {
    if (name.isEmpty) return null;
    final roots = [
      if (preferRoot != null) preferRoot,
      ..._roots.where((r) => r != preferRoot),
    ];
    for (final root in roots) {
      final dir = Directory('$docs/$root');
      if (!await dir.exists()) continue;
      try {
        await for (final e
            in dir.list(recursive: true, followLinks: false)) {
          if (e is! File) continue;
          final base = e.path.replaceAll('\\', '/').split('/').last;
          // 磁盘名可能是编码态，解码后比对（含空格/中文）
          if (base == name || decode(base) == name) return e.path;
        }
      } catch (_) {}
    }
    return null;
  }

  /// enc 加密版文件名标记：… enc.js / …-enc.js / ….enc.js。
  static bool hasEncName(String ref) {
    final name = fileNameOf(ref).toLowerCase();
    return RegExp(r'(^|[\s._-])enc(\.|$|[\s._-])').hasMatch(name) ||
        name.contains('.enc.');
  }

  static String encryptedMessage(String ref) =>
      '「${fileNameOf(ref)}」是 Rex 加密模块，Sorce 无法解密，'
      '请在 Rex 中使用或导入明文版';

  static String missingMessage(String ref) {
    final base = '本地源文件「${fileNameOf(ref)}」已不存在'
        '（重装/换签后 App 文件可能已丢失），请重新导入该文件';
    return hasEncName(ref)
        ? '$base；另外该文件是 Rex 加密模块，Sorce 无法解密，'
            '请在 Rex 中使用或导入明文版'
        : base;
  }

  // ---------- 内嵌副本（防 Documents 文件丢失） ----------
  // 导入的文本源（尤其 .py）把源码全文再存一份到
  // SharedPreferences（键 local_source_embedded_v1，已进备份
  // 白名单）：换签/覆盖安装后条目还在、Documents 文件没了时
  // 自动写回恢复；真删 App 全部数据则靠备份文件恢复。
  static const embeddedKey = 'local_source_embedded_v1';
  static const _embeddedExts = {'.py', '.js', '.json', '.txt', '.m3u', '.xml'};
  static const _embeddedCap = 2 * 1024 * 1024;

  static bool _embeddable(String ref, String text) {
    final name = fileNameOf(ref).toLowerCase();
    return _embeddedExts.any(name.endsWith) &&
        text.length <= _embeddedCap &&
        !hasEncName(ref);
  }

  /// 保存内嵌副本（导入时与每次成功读到本地源时调用）。
  static Future<void> saveEmbedded(String ref, String text) async {
    if (!_embeddable(ref, text)) return;
    final rel = relativeOf(ref);
    if (rel == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(embeddedKey);
      final map = raw == null
          ? <String, dynamic>{}
          : (jsonDecode(raw) as Map).cast<String, dynamic>();
      if (map[rel] == text) return;
      map[rel] = text;
      await prefs.setString(embeddedKey, jsonEncode(map));
    } catch (_) {}
  }

  static Future<String?> _embeddedText(String ref) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(embeddedKey);
      if (raw == null) return null;
      final map = (jsonDecode(raw) as Map).cast<String, dynamic>();
      final rel = relativeOf(ref);
      if (rel != null && map[rel] is String) return map[rel] as String;
      // 按文件名兜底（旧条目路径形态不同）
      final name = fileNameOf(ref);
      for (final e in map.entries) {
        if (fileNameOf(e.key) == name && e.value is String) {
          return e.value as String;
        }
      }
    } catch (_) {}
    return null;
  }

  /// 文件丢了但有内嵌副本：写回原相对路径并返回文件。
  static Future<File?> _restoreEmbedded(String ref) async {
    final text = await _embeddedText(ref);
    if (text == null) return null;
    final rel = relativeOf(ref) ?? 'imported_files/${fileNameOf(ref)}';
    try {
      final docs = await docsPath();
      final f = File('$docs/$rel');
      await f.parent.create(recursive: true);
      await f.writeAsString(text, flush: true);
      return f;
    } catch (_) {
      return null;
    }
  }

  /// 取文件，不存在先试内嵌副本恢复，仍无抛明确提示
  /// （不抛 PathNotFound 原文）。
  static Future<File> requireFile(String ref) async {
    final path = await resolvePath(ref);
    final f = File(path);
    if (await f.exists()) return f;
    final restored = await _restoreEmbedded(ref);
    if (restored != null) return restored;
    throw LocalFileMissingException(missingMessage(ref));
  }

  /// 读本地源文本：缺失先内嵌恢复，仍无转明确提示；
  /// 成功读到顺手存内嵌副本（旧导入文件也补上保险）。
  static Future<String> readText(String ref) async {
    final f = await requireFile(ref);
    try {
      final text = await f.readAsString();
      await saveEmbedded(ref, text);
      return text;
    } on FileSystemException {
      throw LocalFileMissingException(missingMessage(ref));
    }
  }
}
