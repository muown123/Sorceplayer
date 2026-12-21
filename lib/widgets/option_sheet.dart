import 'package:flutter/material.dart';

/// 半屏弹窗选项卡（2026-12-21 参考映匣分组卡、做得更精致）：
/// 每个选项独立一张圆角卡、卡间留距，图标放彩色底的圆角方块里，
/// 标题/副标题左排、右侧 chevron；选中态描边+浅底。
/// 弹窗本身仍是 showModalBottomSheet（半屏、可下拉拉回关闭），
/// 本组件只管选项排版。用 [OptionSheetBody] 包一列 [OptionTile]。
class OptionSheetBody extends StatelessWidget {
  const OptionSheetBody({super.key, required this.children, this.title});
  final List<Widget> children;
  final String? title;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (title != null) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 12),
                child: Text(title!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w700)),
              ),
            ],
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              children[i],
            ],
          ],
        ),
      ),
    );
  }
}

/// 单个选项卡。iconColor 不给则按标题哈希从一组柔和色里取，
/// 一列选项图标底色各异、好看又不花。
class OptionTile extends StatelessWidget {
  const OptionTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.onTap,
    this.iconColor,
    this.destructive = false,
    this.selected = false,
    this.showChevron = true,
    this.trailing,
  });
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback? onTap;
  final Color? iconColor;
  final bool destructive;
  final bool selected;
  final bool showChevron;
  final Widget? trailing;

  static const _palette = [
    Color(0xFF0A84FF), // 蓝
    Color(0xFF30D158), // 绿
    Color(0xFFFF9F0A), // 橙
    Color(0xFFBF5AF2), // 紫
    Color(0xFFFF375F), // 粉红
    Color(0xFF64D2FF), // 天蓝
    Color(0xFFFFD60A), // 黄
    Color(0xFF5E5CE6), // 靛
  ];

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final accent = destructive
        ? cs.error
        : (iconColor ??
            _palette[title.hashCode.abs() % _palette.length]);
    final radius = BorderRadius.circular(18);
    return Material(
      color: selected
          ? cs.primary.withValues(alpha: dark ? 0.18 : 0.10)
          : (dark ? cs.surfaceContainer : cs.surfaceContainerLowest),
      borderRadius: radius,
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(
              color: selected
                  ? cs.primary.withValues(alpha: 0.55)
                  : cs.outlineVariant.withValues(alpha: dark ? 0.7 : 0.55),
              width: selected ? 1.2 : 0.8,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: dark ? 0.22 : 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, size: 21, color: accent),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: destructive ? cs.error : cs.onSurface)),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(subtitle!,
                          style: TextStyle(
                              fontSize: 13,
                              height: 1.35,
                              color: cs.onSurfaceVariant)),
                    ],
                  ],
                ),
              ),
              if (trailing != null)
                trailing!
              else if (selected)
                Icon(Icons.check_circle, size: 20, color: cs.primary)
              else if (showChevron)
                Icon(Icons.chevron_right,
                    size: 20, color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
            ],
          ),
        ),
      ),
    );
  }
}
