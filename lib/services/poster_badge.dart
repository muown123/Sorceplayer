import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 海报卡角标（参考 Rex Badge 规则）：从标题/备注里解析
/// 媒体信息，按分类开关过滤展示（设置→媒体徽章）：
/// - 分辨率：8K/4K/2K/1080P/720P/480P（超高清/高清）
/// - 动态范围：杜比视界/HDR10+/HDR10/HDR/HLG/SDR 不显
/// - 音频：杜比全景声/Atmos/DTS:X/DTS-HD/TrueHD/DTS/5.1/7.1
/// - 帧率：120fps/60fps/50fps/30fps/24fps（60帧/高帧率）
/// - 原盘/REMUX：原盘/REMUX/ISO/BDMV
/// - 视频格式：HEVC/H.265/H.264/AV1/VP9/MKV/MP4
/// 集数角标（更新至X集/全X集/完结）不受分类开关影响，始终显示。
/// 低成本规则化展示，不依赖源给结构化字段。
enum PosterBadgeCategory {
  resolution('分辨率', '8K / 4K / 1080P / 720P'),
  dynamicRange('动态范围', '杜比视界 / HDR10+ / HDR'),
  audio('音频', '杜比全景声 / DTS:X / TrueHD / 5.1'),
  frameRate('帧率', '60fps / 120fps / 高帧率'),
  remux('原盘 / REMUX', '原盘 / REMUX / ISO / BDMV'),
  videoFormat('视频格式', 'HEVC / H.265 / AV1 / MKV');

  final String label;
  final String hint;
  const PosterBadgeCategory(this.label, this.hint);
}

/// 媒体徽章分类开关：默认全开，落盘保存，改动即时通知
/// 已上屏的海报角标重绘（PosterBadges 监听 [notifier]）。
class PosterBadgeSettings {
  static const _keyPrefix = 'poster_badge_';
  static final ValueNotifier<Map<PosterBadgeCategory, bool>> notifier =
      ValueNotifier({for (final c in PosterBadgeCategory.values) c: true});
  static bool _loaded = false;

  static bool enabled(PosterBadgeCategory c) => notifier.value[c] ?? true;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      notifier.value = {
        for (final c in PosterBadgeCategory.values)
          c: prefs.getBool('$_keyPrefix${c.name}') ?? true,
      };
    } catch (_) {
      // 读失败保持默认全开，不拖崩海报网格。
    }
  }

  static Future<void> save(PosterBadgeCategory c, bool v) async {
    notifier.value = {...notifier.value, c: v};
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('$_keyPrefix${c.name}', v);
    } catch (_) {}
  }
}

class PosterBadge {
  /// 按当前分类开关解析角标。settings 未加载时先触发加载，
  /// 加载完成 notifier 变化会让 PosterBadges 自动重绘。
  static List<String> parse(String title, String remarks) {
    PosterBadgeSettings.load();
    return parseWith(title, remarks,
        enabled: PosterBadgeSettings.enabled);
  }

  /// 纯逻辑版（可测）：enabled 决定每个分类是否展示。
  /// 顺序：分辨率+动态范围合并一枚（4K HDR），其后音频、
  /// 帧率、原盘、格式、集数；最多 4 枚媒体徽标 + 集数，
  /// 避免小海报被角标糊满。分辨率/动态范围有一方关掉时
  /// 只显另一方。
  static List<String> parseWith(String title, String remarks,
      {required bool Function(PosterBadgeCategory) enabled}) {
    final text = '$title $remarks';
    final upper = text.toUpperCase();
    final badges = <String>[];

    final resolution = enabled(PosterBadgeCategory.resolution)
        ? _resolution(text, upper)
        : null;
    final range = enabled(PosterBadgeCategory.dynamicRange)
        ? _dynamicRange(text, upper)
        : null;
    if (resolution != null && range != null) {
      badges.add('$resolution $range');
    } else if (resolution != null) {
      badges.add(resolution);
    } else if (range != null) {
      badges.add(range);
    }

    if (enabled(PosterBadgeCategory.audio)) {
      final a = _audio(text, upper);
      if (a != null) badges.add(a);
    }
    if (enabled(PosterBadgeCategory.frameRate)) {
      final f = _frameRate(text, upper);
      if (f != null) badges.add(f);
    }
    if (enabled(PosterBadgeCategory.remux)) {
      final r = _remux(text, upper);
      if (r != null) badges.add(r);
    }
    if (enabled(PosterBadgeCategory.videoFormat)) {
      final v = _videoFormat(upper);
      if (v != null) badges.add(v);
    }

    final media = badges.take(4).toList();
    final ep = _episodeLabel(text);
    if (ep != null) media.add(ep);
    return media;
  }

  static String? _resolution(String text, String upper) {
    if (upper.contains('8K') || upper.contains('4320P')) return '8K';
    if (upper.contains('4K') ||
        upper.contains('2160P') ||
        text.contains('超高清')) {
      return '4K';
    }
    if (upper.contains('2K') || upper.contains('1440P')) return '2K';
    if (upper.contains('1080P') || text.contains('高清')) return '1080P';
    if (upper.contains('720P')) return '720P';
    if (upper.contains('480P')) return '480P';
    return null;
  }

  static String? _dynamicRange(String text, String upper) {
    if (upper.contains('DOLBY VISION') ||
        upper.contains('DOLBYVISION') ||
        upper.contains('DOVI') ||
        text.contains('杜比视界')) {
      return '杜比视界';
    }
    // 杜比全景声是音频，不能因为 DOLBY 就标成杜比视界；
    // 裸 DOLBY（无 ATMOS/全景声）按旧规则算杜比视界。
    if (upper.contains('DOLBY') &&
        !upper.contains('ATMOS') &&
        !text.contains('全景声')) {
      return '杜比视界';
    }
    if (upper.contains('HDR10+') || upper.contains('HDR10PLUS')) {
      return 'HDR10+';
    }
    if (upper.contains('HDR10')) return 'HDR10';
    if (upper.contains('HDR')) return 'HDR';
    if (upper.contains('HLG')) return 'HLG';
    return null;
  }

  static String? _audio(String text, String upper) {
    if (upper.contains('ATMOS') || text.contains('全景声')) {
      return '杜比全景声';
    }
    if (upper.contains('DTS:X') || upper.contains('DTSX')) return 'DTS:X';
    if (upper.contains('DTS-HD') ||
        upper.contains('DTSHD') ||
        upper.contains('DTS HD')) {
      return 'DTS-HD';
    }
    if (upper.contains('TRUEHD') || upper.contains('TRUE HD')) {
      return 'TrueHD';
    }
    if (upper.contains('DTS')) return 'DTS';
    if (upper.contains('7.1')) return '7.1';
    if (upper.contains('5.1')) return '5.1';
    if (upper.contains('AAC')) return 'AAC';
    if (upper.contains('FLAC')) return 'FLAC';
    return null;
  }

  static String? _frameRate(String text, String upper) {
    final m = RegExp(r'(120|60|50|30|25|24)\s*(?:FPS|帧)').firstMatch(upper);
    if (m != null) return '${m.group(1)}fps';
    if (text.contains('高帧率') || upper.contains('HFR')) return '高帧率';
    return null;
  }

  static String? _remux(String text, String upper) {
    if (text.contains('原盘')) return '原盘';
    if (upper.contains('REMUX')) return 'REMUX';
    if (upper.contains('BDMV')) return 'BDMV';
    if (RegExp(r'\bISO\b').hasMatch(upper)) return 'ISO';
    return null;
  }

  static String? _videoFormat(String upper) {
    if (upper.contains('HEVC') ||
        upper.contains('H.265') ||
        upper.contains('H265') ||
        upper.contains('X265')) {
      return 'HEVC';
    }
    if (upper.contains('AV1')) return 'AV1';
    if (upper.contains('VP9')) return 'VP9';
    if (upper.contains('H.264') ||
        upper.contains('H264') ||
        upper.contains('AVC') ||
        upper.contains('X264')) {
      return 'H.264';
    }
    if (upper.contains('MKV')) return 'MKV';
    if (upper.contains('MP4')) return 'MP4';
    return null;
  }

  static String? _episodeLabel(String text) {
    // 更新至12集 / 更新到第12集 / 连载至12集
    var m = RegExp(r'(?:更新至|更新到|连载至|更至)第?(\d+)集').firstMatch(text);
    if (m != null) return '更新至${m.group(1)}集';
    // 全24集 / 24集全 / 共24集
    m = RegExp(r'全(\d+)集').firstMatch(text) ??
        RegExp(r'(\d+)集全').firstMatch(text) ??
        RegExp(r'共(\d+)集').firstMatch(text);
    if (m != null) return '全${m.group(1)}集';
    if (text.contains('已完结') || text.contains('完结')) return '完结';
    return null;
  }
}

/// 角标行：叠在海报左上角用（调用方放进 Stack 的 Positioned）。
/// 无角标时返回零尺寸，不占位、不挡封面。
/// 解析结果按 title+remarks+开关状态缓存：网格滚动回收
/// 重建时不重复跑正则（任务8 滑动不卡）。
class PosterBadges extends StatelessWidget {
  final String title;
  final String remarks;
  const PosterBadges({super.key, required this.title, this.remarks = ''});

  static final _cache = <String, List<String>>{};

  static List<String> _cached(String title, String remarks) {
    final settings = PosterBadgeSettings.notifier.value;
    final key =
        '$title\u0000$remarks\u0000${PosterBadgeCategory.values.map((c) => settings[c] == true ? 1 : 0).join()}';
    final hit = _cache[key];
    if (hit != null) return hit;
    if (_cache.length > 600) _cache.clear();
    return _cache[key] = PosterBadge.parse(title, remarks);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<PosterBadgeCategory, bool>>(
      valueListenable: PosterBadgeSettings.notifier,
      builder: (ctx, _, __) {
        final badges = _cached(title, remarks);
        if (badges.isEmpty) return const SizedBox.shrink();
        return Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            for (final b in badges)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.62),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(b,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        height: 1.1)),
              ),
          ],
        );
      },
    );
  }
}
