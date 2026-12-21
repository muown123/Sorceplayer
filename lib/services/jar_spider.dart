import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../models/models.dart';
import 'jar_hint.dart';
import 'spider.dart';

/// 安卓 Jar 爬虫引擎：下载订阅 spider jar（dex），经
/// MethodChannel 交原生 DexClassLoader 反射
/// com.github.catvod.spider.<类名> 执行，返回 JSON 与
/// CMS 同构，解析与 py 源一致。
/// iOS/Windows 无 JVM/ART，不走这里（JarHint 提示）。
class JarSpider implements Spider {
  JarSpider({required this.name, required this.api, this.ext, this.jar = ''});

  final String name;

  /// csp_类名
  final String api;
  final String? ext;

  /// jar 地址 url 或 url;md5
  final String jar;

  static const _channel = MethodChannel('sorce/jar_spider');
  bool _inited = false;

  /// 检测模式：单站全程 15 秒封顶，内层按 probeDeadline
  /// 剩余预算封顶；日常打开首页/分类/搜索 20 秒封顶。
  bool freshProbe = false;
  /// 检测单站总截止（source_check 注入，开始+14 秒）：
  /// 内层每步超时按剩余预算封顶，串行叠加也不破 15 秒。
  DateTime? probeDeadline;
  Duration _probeCap(Duration d) {
    if (!freshProbe || probeDeadline == null) return d;
    final r = probeDeadline!.difference(DateTime.now());
    if (r <= Duration.zero) return const Duration(milliseconds: 1);
    return r < d ? r : d;
  }


  static bool get supported => Platform.isAndroid;

  String get _className => JarHint.className(api);

  Future<String> _jarPath() async {
    final parts = jar.split(';');
    final url = parts.first.trim();
    final wantMd5 = parts.length > 1 ? parts[1].trim().toLowerCase() : '';
    if (url.isEmpty) {
      throw Exception('「$name」是 jar 爬虫源，但订阅里没有 '
          'spider jar 地址，无法加载。请刷新订阅或换带 jar 的订阅');
    }
    final dir = await getApplicationDocumentsDirectory();
    final jarDir = Directory('${dir.path}/jar_spider');
    await jarDir.create(recursive: true);
    final key = wantMd5.isNotEmpty
        ? wantMd5
        : md5.convert(utf8.encode(url)).toString();
    final f = File('${jarDir.path}/$key.jar');
    if (await f.exists() && await f.length() > 1024) {
      if (wantMd5.isEmpty) return f.path;
      final got = md5.convert(await f.readAsBytes()).toString();
      if (got == wantMd5) return f.path;
    }
    final resp = await http
        .get(Uri.parse(url), headers: {'User-Agent': 'okhttp/4.9.0'})
        .timeout(_probeCap(const Duration(seconds: 60)));
    if (resp.statusCode != 200 || resp.bodyBytes.length < 1024) {
      throw Exception('jar 爬虫包下载失败（HTTP ${resp.statusCode}）：$url');
    }
    if (wantMd5.isNotEmpty &&
        md5.convert(resp.bodyBytes).toString() != wantMd5) {
      throw Exception('jar 爬虫包校验不通过（md5 不符），'
          '订阅可能已更新，刷新订阅后重试');
    }
    // 安卓 14+ 原生加载会把 jar 设只读，更新先删再写
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
    await f.writeAsBytes(resp.bodyBytes, flush: true);
    return f.path;
  }

  Future<Map<String, dynamic>> _call(String method,
      [Map<String, dynamic> args = const {}]) async {
    if (!_inited) {
      final path = await _jarPath();
      try {
        await _channel.invokeMethod('init', {
          'jarPath': path,
          'className': _className,
          'ext': ext ?? '',
        }).timeout(_probeCap(const Duration(seconds: 30)));
      } on MissingPluginException {
        throw Exception('安卓 jar 引擎未注入本包，无法运行 jar 爬虫');
      } on PlatformException catch (e) {
        throw Exception('jar 爬虫「$name」初始化失败：${e.message ?? e.code}');
      }
      _inited = true;
    }
    final String? text;
    try {
      text = await _channel
          .invokeMethod<String>(method, {
            'jarPath': await _jarPath(),
            'className': _className,
            ...args,
          })
          .timeout(_probeCap(Duration(
              seconds: freshProbe
                  ? 15
                  : !const ['home', 'category', 'search'].contains(method)
                      ? 45
                      : 20)));
    } on PlatformException catch (e) {
      throw Exception('jar 爬虫「$name」执行失败：${e.message ?? e.code}');
    }
    if (text == null || text.trim().isEmpty) return {};
    final data = jsonDecode(text);
    return data is Map<String, dynamic> ? data : {};
  }

  static Vod _vod(Map raw) {
    final j = <String, dynamic>{};
    raw.forEach((k, v) {
      j['$k'] = (v == null || v is String) ? v : '$v';
    });
    return Vod.fromJson(j);
  }

  static List<Vod> _vodList(Map<String, dynamic> data) =>
      ((data['list'] as List?) ?? [])
          .whereType<Map>()
          .map(_vod)
          .where((v) => v.id.isNotEmpty || v.name.isNotEmpty)
          .toList();

  @override
  Future<void> init(String? ext) async {
    await _call('home');
  }

  @override
  Future<(List<Category>, List<Vod>)> home() async {
    final data = await _call('home');
    final cats = <Category>[];
    for (final c in (data['class'] as List?) ?? []) {
      if (c is Map) {
        final id = '${c['type_id'] ?? ''}';
        final catName = '${c['type_name'] ?? ''}';
        if (id.isNotEmpty && catName.isNotEmpty) {
          cats.add(Category(id: id, name: catName));
        }
      }
    }
    var list = _vodList(data);
    if (list.isEmpty && cats.isNotEmpty) {
      list = await category(cats.first.id, 1);
    }
    return (cats, list);
  }

  @override
  Future<List<Vod>> category(String typeId, int page) async =>
      _vodList(await _call('category', {'tid': typeId, 'page': page}));

  @override
  Future<Vod?> detail(String id) async {
    final list = _vodList(await _call('detail', {'id': id}));
    return list.isEmpty ? null : list.first;
  }

  @override
  Future<List<Vod>> search(String keyword) async =>
      _vodList(await _call('search', {'key': keyword}));

  @override
  Future<({String url, bool parse, Map<String, String> headers})> play(
      String flag, String id) async {
    final data = await _call('play', {'flag': flag, 'id': id});
    var url = '${data['url'] ?? ''}'.trim();
    if (url.startsWith('[')) {
      try {
        final l = jsonDecode(url) as List;
        url = l.isEmpty ? '' : '${l.first}';
      } catch (_) {}
    }
    if (url.isEmpty) {
      throw Exception('jar 爬虫「$name」没有返回可播放地址');
    }
    final headers = <String, String>{};
    final h = data['header'] ?? data['headers'];
    if (h is Map) {
      h.forEach((k, v) => headers['$k'] = '$v');
    } else if (h is String && h.trim().startsWith('{')) {
      try {
        (jsonDecode(h) as Map).forEach((k, v) => headers['$k'] = '$v');
      } catch (_) {}
    }
    final p = data['parse'];
    return (
      url: url,
      parse: p == 1 || p == '1' || p == true,
      headers: headers,
    );
  }
}
