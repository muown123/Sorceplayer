import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// 封面图磁盘缓存：Image.network 只有内存缓存，重启/翻页回来
/// 全部重下。落盘到文档目录 cover_cache/，7 天有效，文件数
/// 超 600 时删最旧 100 个。只用于封面/海报，不用于漫画正文页。
/// 本地代理地址（127.0.0.1 加密封面解密）不落盘，走原路径。
class CoverImage extends StatefulWidget {
  final String url;
  final Map<String, String> headers;
  final double? width;
  final double? height;
  final BoxFit fit;

  /// 解码宽度上限（物理像素）：网格封面按显示尺寸解码，
  /// 不把原图整张解进内存，滚动明显更顺。
  final int cacheWidth;
  final Widget placeholder;

  const CoverImage({
    super.key,
    required this.url,
    this.headers = const {},
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.cacheWidth = 360,
    required this.placeholder,
  });

  @override
  State<CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<CoverImage> {
  static final _client = http.Client();
  static final _inflight = <String, Future<File?>>{};
  static bool _pruned = false;

  File? _file;

  bool get _cacheable =>
      widget.url.startsWith('http') &&
      !widget.url.contains('127.0.0.1') &&
      !widget.url.contains('localhost');

  String get _key {
    final h = widget.headers.entries.map((e) => '${e.key}:${e.value}').join('|');
    return sha256.convert('${widget.url}|$h'.codeUnits).toString();
  }

  @override
  void initState() {
    super.initState();
    if (_cacheable) _load();
  }

  @override
  void didUpdateWidget(CoverImage old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      _file = null;
      if (_cacheable) _load();
    }
  }

  Future<void> _load() async {
    final f = await _fetch(_key, widget.url, widget.headers);
    if (!mounted) return;
    setState(() => _file = f);
  }

  static Future<File?> _fetch(
      String key, String url, Map<String, String> headers) {
    return _inflight.putIfAbsent(key, () async {
      try {
        final dir = await getApplicationDocumentsDirectory();
        final cacheDir = Directory('${dir.path}/cover_cache');
        final file = File('${cacheDir.path}/$key.img');
        if (await file.exists()) {
          final age = DateTime.now().difference(await file.lastModified());
          if (age < const Duration(days: 7) && await file.length() > 0) {
            return file;
          }
        }
        final resp = await _client
            .get(Uri.parse(url), headers: {
              'User-Agent':
                  'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 Chrome/130 Mobile Safari/537.36',
              ...headers,
            })
            .timeout(const Duration(seconds: 15));
        final type = resp.headers['content-type'] ?? '';
        // 防把 WAF 的 HTML 拦截页当封面缓存下来。
        if (resp.statusCode != 200 ||
            resp.bodyBytes.isEmpty ||
            resp.bodyBytes.length > 5 * 1024 * 1024 ||
            (type.isNotEmpty && !type.startsWith('image/'))) {
          return null;
        }
        await cacheDir.create(recursive: true);
        await file.writeAsBytes(resp.bodyBytes, flush: false);
        unawaited(_prune(cacheDir));
        return file;
      } catch (_) {
        return null;
      } finally {
        _inflight.remove(key);
      }
    });
  }

  static Future<void> _prune(Directory dir) async {
    if (_pruned) return;
    _pruned = true;
    try {
      final files = await dir.list().where((e) => e is File).cast<File>().toList();
      if (files.length <= 600) return;
      final stats = <(File, DateTime)>[];
      for (final f in files) {
        stats.add((f, await f.lastModified()));
      }
      stats.sort((a, b) => a.$2.compareTo(b.$2));
      for (final (f, _) in stats.take(100)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (!_cacheable) {
      return Image.network(
        widget.url,
        headers: widget.headers.isEmpty ? null : widget.headers,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        cacheWidth: widget.cacheWidth,
        errorBuilder: (_, __, ___) => widget.placeholder,
      );
    }
    final f = _file;
    if (f == null) {
      // 加载中/失败都先占位，避免网格跳动；失败不再重试刷屏。
      return SizedBox(
        width: widget.width,
        height: widget.height,
        child: widget.placeholder,
      );
    }
    return Image.file(
      f,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      cacheWidth: widget.cacheWidth,
      errorBuilder: (_, __, ___) => widget.placeholder,
    );
  }
}
