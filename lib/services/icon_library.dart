import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'cover_image.dart';

/// 自定义图标库：一个 JSON 链接里一组图标（名称+图片地址）。
/// 兼容 Rex 图标库格式（实测 2026-12-19）：
/// {"name":"REX ICON图标","description":"…","icons":[{"name":"迷雾剧场","url":"https://…png"}]}
/// 也容忍：根是数组、icons 是纯 URL 字符串数组、icons 是 {名称:地址} 对象、
/// 条目字段用 icon/image/src 代替 url。相对地址按库链接解析。
class IconLibraryItem {
  final String name;
  final String url;
  const IconLibraryItem({required this.name, required this.url});

  Map<String, dynamic> toJson() => {'name': name, 'url': url};
  factory IconLibraryItem.fromJson(Map<String, dynamic> j) => IconLibraryItem(
        name: '${j['name'] ?? ''}',
        url: '${j['url'] ?? ''}',
      );
}

class IconLibrary {
  final String name;
  final String url; // 图标库 JSON 链接
  final String description;
  final List<IconLibraryItem> icons; // 本地缓存的图标清单
  final int fetchedAtMs;

  const IconLibrary({
    required this.name,
    required this.url,
    this.description = '',
    this.icons = const [],
    this.fetchedAtMs = 0,
  });

  IconLibrary copyWith({
    String? name,
    String? description,
    List<IconLibraryItem>? icons,
    int? fetchedAtMs,
  }) =>
      IconLibrary(
        name: name ?? this.name,
        url: url,
        description: description ?? this.description,
        icons: icons ?? this.icons,
        fetchedAtMs: fetchedAtMs ?? this.fetchedAtMs,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        'description': description,
        'icons': icons.map((e) => e.toJson()).toList(),
        'fetchedAtMs': fetchedAtMs,
      };

  factory IconLibrary.fromJson(Map<String, dynamic> j) => IconLibrary(
        name: '${j['name'] ?? ''}',
        url: '${j['url'] ?? ''}',
        description: '${j['description'] ?? ''}',
        icons: [
          for (final e in (j['icons'] as List? ?? const []))
            if (e is Map)
              IconLibraryItem.fromJson(Map<String, dynamic>.from(e)),
        ].where((e) => e.url.isNotEmpty).toList(),
        fetchedAtMs: (j['fetchedAtMs'] as num?)?.toInt() ?? 0,
      );
}

class IconLibraries {
  static const _key = 'icon_libraries_v1';
  static const _seededKey = 'icon_libraries_seeded_v1';

  /// 用户给的 Rex 图标库，首次打开预置一条（可删，删了不再回来）。
  static const defaultLibraryUrl =
      'https://rexfile.20110827.xyz/files/Rex-icons.json';

  static Future<List<IconLibrary>> load() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_seededKey) != true) {
      await prefs.setBool(_seededKey, true);
      if ((prefs.getStringList(_key) ?? const []).isEmpty) {
        final seeded = [
          const IconLibrary(name: 'REX ICON图标', url: defaultLibraryUrl)
        ];
        await save(seeded);
        return seeded;
      }
    }
    return (prefs.getStringList(_key) ?? const [])
        .map((s) {
          try {
            return IconLibrary.fromJson(
                jsonDecode(s) as Map<String, dynamic>);
          } catch (_) {
            return null;
          }
        })
        .whereType<IconLibrary>()
        .where((e) => e.url.isNotEmpty)
        .toList();
  }

  static Future<void> save(List<IconLibrary> libs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        _key, libs.map((e) => jsonEncode(e.toJson())).toList());
  }

  /// 拉取并解析图标库链接。失败抛带中文原因的异常。
  static Future<IconLibrary> fetch(String rawUrl) async {
    var url = rawUrl.trim();
    if (url.isEmpty) throw Exception('链接为空');
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'https://$url';
    }
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) throw Exception('链接格式不对');
    final http.Response resp;
    try {
      resp = await http.get(uri, headers: const {
        'User-Agent':
            'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15',
        'Accept': 'application/json,text/plain,*/*',
      }).timeout(const Duration(seconds: 20));
    } catch (e) {
      throw Exception('拉取失败：$e');
    }
    if (resp.statusCode != 200) {
      throw Exception('拉取失败：HTTP ${resp.statusCode}');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {
      throw Exception('不是 JSON 图标库');
    }
    return parse(decoded, url);
  }

  static IconLibrary parse(dynamic decoded, String url) {
    var name = '';
    var description = '';
    dynamic rawIcons;
    if (decoded is Map) {
      name = '${decoded['name'] ?? decoded['title'] ?? ''}'.trim();
      description = '${decoded['description'] ?? decoded['desc'] ?? ''}'.trim();
      rawIcons = decoded['icons'] ?? decoded['data'] ?? decoded['list'];
    } else if (decoded is List) {
      rawIcons = decoded;
    }
    final base = Uri.parse(url);
    String abs(String u) {
      u = u.trim();
      if (u.isEmpty) return '';
      if (u.startsWith('//')) return '${base.scheme}:$u';
      final p = Uri.tryParse(u);
      if (p == null) return u;
      return p.hasScheme ? u : base.resolveUri(p).toString();
    }

    final icons = <IconLibraryItem>[];
    final seen = <String>{};
    void add(String n, String u) {
      final a = abs(u);
      if (a.isEmpty || !seen.add(a)) return;
      icons.add(IconLibraryItem(
          name: n.trim().isEmpty ? _nameFromUrl(a) : n.trim(), url: a));
    }

    if (rawIcons is List) {
      for (final e in rawIcons) {
        if (e is String) {
          add('', e);
        } else if (e is Map) {
          add('${e['name'] ?? e['title'] ?? ''}',
              '${e['url'] ?? e['icon'] ?? e['image'] ?? e['src'] ?? ''}');
        }
      }
    } else if (rawIcons is Map) {
      rawIcons.forEach((k, v) => add('$k', '$v'));
    }
    if (icons.isEmpty) throw Exception('这个链接里没有解析到图标');
    if (name.isEmpty) name = base.host;
    return IconLibrary(
      name: name,
      url: url,
      description: description,
      icons: icons,
      fetchedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  static String _nameFromUrl(String url) {
    final seg = Uri.tryParse(url)?.pathSegments.lastOrNull ?? '';
    final decoded = Uri.decodeComponent(seg);
    return decoded.replaceAll(RegExp(r'\.(png|jpe?g|webp|gif|svg)$',
        caseSensitive: false), '');
  }
}

/// Emby 服务器图标：自定义图片（http 链接）/ emoji 单字 /
/// 未自定义时默认 Emby 绿色播放标。选择首页源列表与资源库
/// 卡片共用，保证两处一致。图片走 CoverImage 磁盘缓存
/// （icon_cache），字标类宽图 contain 不裁切。
class EmbyServerIcon extends StatelessWidget {
  final EmbyServer server;

  /// 图标盒子高度；图片图标宽度放宽到 1.5 倍容纳字标。
  final double size;

  /// emoji 图标的底色/字色（卡片按色调传，列表用默认）。
  final Color? tint;
  final Color? fg;
  final bool dark;

  const EmbyServerIcon({
    super.key,
    required this.server,
    this.size = 42,
    this.tint,
    this.fg,
    this.dark = false,
  });

  bool get _isImage =>
      server.icon.startsWith('http://') || server.icon.startsWith('https://');
  bool get _isData => server.icon.startsWith('data:image');

  // Emby 绿色菱形播放标（参考图左上绿标）
  Widget _default() => SizedBox(
        width: size,
        height: size,
        child: Stack(alignment: Alignment.center, children: [
          Transform.rotate(
            angle: 0.7853981633974483,
            child: Container(
              width: size * 0.72,
              height: size * 0.72,
              decoration: BoxDecoration(
                color: const Color(0xFF1FA855),
                borderRadius: BorderRadius.circular(size * 0.16),
              ),
            ),
          ),
          Icon(Icons.play_arrow, color: Colors.white, size: size * 0.52),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    if (_isData) {
      try {
        final bytes = base64Decode(server.icon.split(',').last);
        return ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Image.memory(bytes,
              width: size, height: size, fit: BoxFit.cover),
        );
      } catch (_) {
        return _default();
      }
    }
    if (_isImage) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: CoverImage(
          url: server.icon,
          headers: const {
            'User-Agent':
                'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
          },
          hdUpgrade: false,
          width: size * 1.5,
          height: size,
          fit: BoxFit.contain,
          cacheWidth: 240,
          cacheDirName: 'icon_cache',
          maxBytes: 4 * 1024 * 1024,
          placeholder: _default(),
        ),
      );
    }
    if (server.icon.isEmpty) return _default();
    final base = tint ?? Theme.of(context).colorScheme.primary;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: base.withValues(alpha: dark ? 0.85 : 0.25),
      ),
      child: Text(server.icon,
          style: TextStyle(
              fontSize: server.icon.length > 1 ? size * 0.36 : size * 0.48,
              fontWeight: FontWeight.w700,
              color: dark ? Colors.white : fg)),
    );
  }
}
