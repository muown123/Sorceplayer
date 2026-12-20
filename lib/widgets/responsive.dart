import 'package:flutter/material.dart';

/// iPad / 宽屏适配工具。
///
/// 断点：>=700dp 视为宽屏（iPad 竖屏 768~834、横屏 1024~1366；
/// iPhone 横屏约 800+ 也会进宽屏，海报多列同样受益）。
/// 手机竖屏（<700）所有函数保持原有列数/边距，不改观感。

bool isWide(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= 700;

bool isLandscape(BuildContext context) =>
    MediaQuery.orientationOf(context) == Orientation.landscape;

/// 海报网格列数：按目标海报宽推算，手机保底 3 列。
/// 390dp→3，768→5，834→5，1024→7，1180→7，1366→8。
int posterColumns(BuildContext context, {double tile = 140}) {
  final w = MediaQuery.sizeOf(context).width;
  final n = ((w - 32 + 12) / (tile + 12)).floor();
  return n.clamp(3, 8);
}

/// 海报网格 delegate（替代固定 crossAxisCount: 3）。
SliverGridDelegateWithFixedCrossAxisCount posterDelegate(
  BuildContext context, {
  required double childAspectRatio,
  double mainAxisSpacing = 16,
  double crossAxisSpacing = 12,
}) {
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: posterColumns(context),
    mainAxisSpacing: mainAxisSpacing,
    crossAxisSpacing: crossAxisSpacing,
    childAspectRatio: childAspectRatio,
  );
}

/// 卡片类网格列数（更多页入口卡等）：手机 2，宽屏 3，大宽屏 4。
int cardColumns(BuildContext context) {
  final w = MediaQuery.sizeOf(context).width;
  if (w >= 1100) return 4;
  if (w >= 700) return 3;
  return 2;
}

/// 页面水平边距：手机 16，宽屏 24。
double pagePadding(BuildContext context) => isWide(context) ? 24 : 16;

/// 列表类页面（源列表/设置/插件/离线等）最大宽度居中，
/// 避免 iPad 上一行拉满 1366dp。手机宽度小于上限时无影响。
class CenteredContent extends StatelessWidget {
  final Widget child;
  final double maxWidth;
  const CenteredContent({super.key, required this.child, this.maxWidth = 860});

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: child,
      ),
    );
  }
}

/// 列表限宽边距：宽屏两侧留白把内容收进 maxWidth 居中，
/// 手机保持 16。给 ListView padding 用，免逐页套包裹。
EdgeInsets centeredPadding(
  BuildContext context, {
  double maxWidth = 860,
  double top = 16,
  double bottom = 112,
}) {
  final w = MediaQuery.sizeOf(context).width;
  final side = w > maxWidth + 32 ? (w - maxWidth) / 2 : 16.0;
  return EdgeInsets.fromLTRB(side, top, side, bottom);
}

/// 四个根分区（点播源/资源库/搜索/更多）紧凑总标题：
/// 只吃一次状态栏安全区，标题紧贴其下（上留 2、下留 4），
/// 不用 AppBar（状态栏填充 + 48 工具栏居中，标题上方一大截空白，
/// 用户 2026-12-21 两次指出）。标题 22 粗体，右侧动作 40 高对齐。
class CompactRootHeader extends StatelessWidget {
  final String title;
  final List<Widget> actions;
  const CompactRootHeader({super.key, required this.title, this.actions = const []});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 12, 4),
        child: SizedBox(
          height: 40,
          child: Row(
            children: [
              Expanded(
                child: Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 22, fontWeight: FontWeight.w800, height: 1.1)),
              ),
              ...actions,
            ],
          ),
        ),
      ),
    );
  }
}

/// 阅读类（小说正文）限宽：宽屏居中 760，行长不至于太长。
class ReadingWidth extends StatelessWidget {
  final Widget child;
  const ReadingWidth({super.key, required this.child});

  @override
  Widget build(BuildContext context) =>
      CenteredContent(maxWidth: 760, child: child);
}
