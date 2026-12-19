import 'package:flutter/material.dart';

/// 海报卡角标（参考 Rex Badge 规则）：从标题/备注里解析
/// 清晰度（4K/1080P/720P）、HDR/杜比、集数（更新至X集/全X集），
/// 低成本规则化展示，不依赖源给结构化字段。
/// 最多两枚：画质一枚（4K+HDR 合并）、集数一枚。
class PosterBadge {
  static List<String> parse(String title, String remarks) {
    final text = '$title $remarks';
    final upper = text.toUpperCase();
    String? quality;
    if (upper.contains('4K') ||
        upper.contains('2160P') ||
        text.contains('超高清')) {
      quality = '4K';
    } else if (upper.contains('1080P') || text.contains('高清')) {
      quality = '1080P';
    } else if (upper.contains('720P')) {
      quality = '720P';
    }
    final dolbyVision = upper.contains('DOLBY') ||
        upper.contains('DOVI') ||
        text.contains('杜比视界');
    final hdr = upper.contains('HDR') || dolbyVision;
    final badges = <String>[];
    if (quality != null && dolbyVision) {
      badges.add('$quality 杜比视界');
    } else if (quality != null && hdr) {
      badges.add('$quality HDR');
    } else if (quality != null) {
      badges.add(quality);
    } else if (dolbyVision) {
      badges.add('杜比视界');
    } else if (hdr) {
      badges.add('HDR');
    }
    final ep = _episodeLabel(text);
    if (ep != null) badges.add(ep);
    return badges;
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
class PosterBadges extends StatelessWidget {
  final String title;
  final String remarks;
  const PosterBadges({super.key, required this.title, this.remarks = ''});

  @override
  Widget build(BuildContext context) {
    final badges = PosterBadge.parse(title, remarks);
    if (badges.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 4,
      children: [
        for (final b in badges)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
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
  }
}
