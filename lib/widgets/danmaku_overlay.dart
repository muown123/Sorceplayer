import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../services/kernel_video_controller.dart';

import '../services/danmaku.dart';

/// 弹幕覆盖层：独立渲染层（RepaintBoundary + CustomPainter），
/// 不进播放器控制栏的 setState，播放优先：
/// - 位置由 controller.position 决定，暂停冻结、seek 重排；
/// - 轨道/文本宽/密度限流全部预计算，绘制只查窗口内条目；
/// - TextPainter 只为同屏条目建并缓存，单阴影；
/// - 缓冲/暂停不重绘，同屏多时自动降帧；
/// - 防挡人：中间人脸带不排弹幕（不靠降透明，免得中间弹幕
///   发灰看不清），轨道只用顶部+底部，密度自适应限流。
class DanmakuOverlay extends StatefulWidget {
  final KernelVideoController controller;
  final List<DanmakuItem> items;
  final DanmakuSettings settings;

  const DanmakuOverlay({
    super.key,
    required this.controller,
    required this.items,
    required this.settings,
  });

  @override
  State<DanmakuOverlay> createState() => _DanmakuOverlayState();
}

class _DanmakuOverlayState extends State<DanmakuOverlay> {
  Timer? _timer;
  double _posSec = 0;
  // 位置变化只通知 CustomPaint 重绘，不 setState 重建整层
  final _posNotifier = ValueNotifier<double>(0);
  DateTime _lastPaint = DateTime.fromMillisecondsSinceEpoch(0);

  String _laneKey = '';
  List<DanmakuItem> _filtered = const [];
  List<int> _lanes = const [];
  List<double> _widths = const [];
  int _laneCount = 1;
  int _onScreen = 0;

  // TextPainter 缓存：key=条目下标+透明档，设置变化随轨道一起清
  final Map<String, (TextPainter, TextPainter?)> _painters = {};

  static const _fixedDuration = 4.0;

  @override
  void initState() {
    super.initState();
    _posSec = _readPos();
    _timer = Timer.periodic(const Duration(milliseconds: 33), (_) {
      if (!mounted) return;
      // 缓冲时播放优先，弹幕不抢帧
      try {
        if (widget.controller.value.isBuffering) return;
      } catch (_) {}
      // 同屏多时降到约 20fps，肉眼仍顺、CPU 让给解码
      final now = DateTime.now();
      final minGap = _onScreen > 45 ? 50 : 30;
      if (now.difference(_lastPaint).inMilliseconds < minGap) return;
      final pos = _readPos();
      if ((pos - _posSec).abs() < 0.01) return;
      _lastPaint = now;
      _posSec = pos;
      _posNotifier.value = pos;
      _prewarm();
    });
  }

  double _readPos() {
    try {
      return widget.controller.value.position.inMilliseconds / 1000.0;
    } catch (_) {
      return 0;
    }
  }

  @override
  void didUpdateWidget(DanmakuOverlay old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) _posSec = _readPos();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _posNotifier.dispose();
    for (final p in _painters.values) {
      p.$1.dispose();
      p.$2?.dispose();
    }
    super.dispose();
  }

  /// 预热未来 2 秒内要上屏条目的 TextPainter（每 tick 最多
  /// 8 个），避免弹幕入场那一帧集中 layout 造成卡顿。
  void _prewarm() {
    if (_filtered.isEmpty) return;
    final pos = _effPos;
    var lo = 0, hi = _filtered.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (_filtered[mid].time < pos) { lo = mid + 1; } else { hi = mid; }
    }
    var made = 0;
    for (var i = lo; i < _filtered.length && made < 8; i++) {
      final it = _filtered[i];
      if (it.time > pos + 2) break;
      if (_lanes[i] < 0) continue;
      if (_painters.containsKey('$i')) continue;
      _painter(i, it, _opacity);
      made++;
    }
  }

  double get _fontSize => widget.settings.fontSize.clamp(10, 36);
  double get _speed => widget.settings.speed.clamp(0.2, 4.0);
  double get _area => widget.settings.area.clamp(0.1, 1.0);
  double get _opacity => widget.settings.opacity.clamp(0.05, 1.0);
  double get _laneHeight =>
      _fontSize * 1.4 * widget.settings.spacing.clamp(0.5, 2.0);
  // 延迟显示：正数晚出、负数提前（按弹幕时间轴平移）
  double get _effPos => _posSec - widget.settings.delaySec.clamp(-30, 30);

  double _textWidth(String text) {
    var w = 0.0;
    for (final rune in text.runes) {
      w += rune > 0x2E7F ? _fontSize : _fontSize * 0.55;
    }
    return w;
  }

  List<DanmakuItem> _applyFilters() {
    final s = widget.settings;
    final blocks = s.blockKeywords
        .split(RegExp(r'[,，;；\n]'))
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();
    final seen = <String>{};
    return widget.items.where((it) {
      if (it.mode == 1 && !s.showScroll) return false;
      if (it.mode == 5 && !s.showTop) return false;
      if (it.mode == 4 && !s.showBottom) return false;
      if (it.text.length > 80) return false; // 超长刷屏丢弃
      // 同秒同文去重（复制粘贴刷屏）
      if (!seen.add('${it.time.round()}|${it.text}')) return false;
      if (blocks.isNotEmpty) {
        final lower = it.text.toLowerCase();
        for (final b in blocks) {
          if (lower.contains(b)) return false;
        }
      }
      return true;
    }).toList()
      ..sort((a, b) => a.time.compareTo(b.time));
  }

  /// 防挡脸：中间人脸带（画面高 30%~70%）整段不排弹幕，
  /// 只用顶部+底部轨道。旧做法中间带降透明到 0.30 再叠
  /// 中央横扫 0.55，中间弹幕只剩约 16% 不透明发灰看不清，
  /// 且弹幕仍压在脸上——两头不讨好，改整段避让。
  /// 可用轨道太少（小窗/区域太小）时退回全轨道不避让，
  /// 免得弹幕全被丢掉。
  List<int> _laneOrder(double height) {
    final lanes = List<int>.generate(_laneCount, (i) => i);
    if (!widget.settings.antiBlock) return lanes;
    bool inFaceBand(int lane) {
      final f = (lane * _laneHeight) / height;
      return f >= 0.30 && f < 0.70;
    }
    final usable = lanes.where((l) => !inFaceBand(l)).toList();
    if (usable.length < 3) return lanes;
    int rank(int lane) {
      final f = (lane * _laneHeight) / height;
      if (f < 0.22) return 0;
      if (f < 0.30) return 1;
      if (f >= 0.70 && f < 0.85) return 2;
      return 3;
    }
    usable.sort((a, b) {
      final r = rank(a).compareTo(rank(b));
      return r != 0 ? r : a.compareTo(b);
    });
    return usable;
  }

  void _assignLanes(double width, double height) {
    final s = widget.settings;
    final key = '${identityHashCode(widget.items)}|${widget.items.length}|'
        '${width.round()}x${height.round()}|$_fontSize|$_speed|$_area|'
        '$_opacity|${s.antiBlock}|${s.strokeWidth}|${s.spacing}|'
        '${s.fontFamily}|${s.colorMode}|'
        '${s.showScroll}${s.showTop}${s.showBottom}|${s.blockKeywords}';
    if (key == _laneKey) return;
    _laneKey = key;
    for (final p in _painters.values) {
      p.$1.dispose();
      p.$2?.dispose();
    }
    _painters.clear();
    _filtered = _applyFilters();
    _lanes = List<int>.filled(_filtered.length, -1);
    _widths = [for (final it in _filtered) _textWidth(it.text)];
    _laneCount = math.max(1, (height * _area / _laneHeight).floor());
    final order = _laneOrder(height);
    final velocity = width / 8 * _speed;
    final scrollFreeAt = List<double>.filled(_laneCount, -1e9);
    final topFreeAt = List<double>.filled(_laneCount, -1e9);
    final bottomFreeAt = List<double>.filled(_laneCount, -1e9);
    // 密度限流：每秒新出发滚动弹幕上限，随轨道数自适应
    final perSecondCap = math.max(6, math.min(16, order.length * 2));
    final startsInSecond = <int, int>{};

    for (var i = 0; i < _filtered.length; i++) {
      final it = _filtered[i];
      if (it.mode == 1) {
        final sec = it.time.floor();
        if ((startsInSecond[sec] ?? 0) >= perSecondCap) continue;
        for (final lane in order) {
          if (scrollFreeAt[lane] <= it.time) {
            _lanes[i] = lane;
            startsInSecond[sec] = (startsInSecond[sec] ?? 0) + 1;
            scrollFreeAt[lane] =
                it.time + (_widths[i] + 24) / velocity;
            break;
          }
        }
      } else {
        final freeAt = it.mode == 5 ? topFreeAt : bottomFreeAt;
        for (final lane in order) {
          if (freeAt[lane] <= it.time) {
            _lanes[i] = lane;
            freeAt[lane] = it.time + _fixedDuration;
            break;
          }
        }
      }
    }
  }

  /// 源自带颜色提亮提饱和（参考图彩色字）：暗色/灰色源色
  /// 在亮背景和暗背景都容易糊，色相保留、明度拉到可读带；
  /// 白色保持白色靠深描边区分；纯黑源色改白色。
  Color _vivid(int rgb, double alpha) {
    final c = Color(0xFF000000 | rgb);
    final hsl = HSLColor.fromColor(c);
    final a = alpha.clamp(0.03, 1.0);
    if (hsl.saturation < 0.12) {
      return (hsl.lightness < 0.35 ? Colors.white : c)
          .withValues(alpha: a);
    }
    return hsl
        .withSaturation(hsl.saturation.clamp(0.55, 1.0))
        .withLightness(hsl.lightness.clamp(0.58, 0.82))
        .toColor()
        .withValues(alpha: a);
  }

  (TextPainter, TextPainter?) _painter(
      int index, DanmakuItem it, double alpha) {
    // alpha 现恒为设置不透明度（不再按轨道降透明），
    // 缓存键只用下标，命中率最高；设置变化随轨道一起清。
    final key = '$index';
    final hit = _painters[key];
    if (hit != null) return hit;
    if (_painters.length > 220) {
      // 只淘汰最旧四分之一，不全清（全清后同屏条目要
      // 重新 layout，卡顿尖峰就是这么来的）
      final evict = _painters.keys.take(55).toList();
      for (final k in evict) {
        final old = _painters.remove(k);
        old?.$1.dispose();
        old?.$2?.dispose();
      }
    }
    final s = widget.settings;
    // 弹幕颜色：自动=保留源自带颜色（提饱和保可读），
    // 其余强制单色
    const forced = <String, int>{
      'white': 0xFFFFFF, 'yellow': 0xFFE45C, 'cyan': 0x5CE1E6,
      'green': 0x7CFC90, 'pink': 0xFF8FB2,
    };
    final forcedRgb = forced[s.colorMode];
    final color = forcedRgb != null
        ? Color(0xFF000000 | forcedRgb)
            .withValues(alpha: alpha.clamp(0.03, 1.0))
        : _vivid(it.color & 0xFFFFFF, alpha);
    final stroke = s.strokeWidth.clamp(0, 3).toDouble();
    final family = switch (s.fontFamily) {
      'monospace' => 'monospace',
      'serif' => 'serif',
      _ => null,
    };
    TextPainter make(TextStyle style) => TextPainter(
          text: TextSpan(text: it.text, style: style),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
    final fill = make(TextStyle(
      color: color,
      fontSize: _fontSize,
      height: 1.2,
      fontWeight: FontWeight.w500,
      fontFamily: family,
    ));
    // 真描边：foreground stroke 先画、填充盖上，外侧露出
    // 约 stroke/2 深色边，亮背景也读得清；只多画一遍，
    // 比四向阴影（画五遍）还省。描边不透明度跟随设置。
    final outline = stroke <= 0
        ? null
        : make(TextStyle(
            fontSize: _fontSize,
            height: 1.2,
            fontWeight: FontWeight.w500,
            fontFamily: family,
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = stroke
              ..strokeJoin = StrokeJoin.round
              ..color = Colors.black
                  .withValues(alpha: alpha.clamp(0.03, 1.0)),
          ));
    final pair = (fill, outline);
    _painters[key] = pair;
    return pair;
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.settings.enabled || widget.items.isEmpty) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (ctx, constraints) {
            final width = constraints.maxWidth;
            final height = constraints.maxHeight;
            if (width <= 0 || height <= 0) return const SizedBox.shrink();
            _assignLanes(width, height);
            return CustomPaint(
              size: Size(width, height),
              painter: _DanmakuPainter(this, width, height),
            );
          },
        ),
      ),
    );
  }
}

class _DanmakuPainter extends CustomPainter {
  final _DanmakuOverlayState s;
  final double width;
  final double height;
  _DanmakuPainter(this.s, this.width, this.height)
      : super(repaint: s._posNotifier);

  @override
  void paint(Canvas canvas, Size size) {
    final velocity = width / 8 * s._speed;
    final window = (width + 800) / velocity;
    final pos = s._effPos;
    final from =
        pos - math.max(window, _DanmakuOverlayState._fixedDuration);
    var lo = 0;
    var hi = s._filtered.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (s._filtered[mid].time < from) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    // 同屏上限随轨道数自适应，硬顶 70 保播放流畅
    final maxOnScreen = math.min(56, math.max(24, s._laneCount * 5));
    var drawn = 0;
    for (var i = lo; i < s._filtered.length && drawn < maxOnScreen; i++) {
      final it = s._filtered[i];
      if (it.time > pos) break;
      final lane = s._lanes[i];
      if (lane < 0) continue;
      final elapsed = pos - it.time;
      final alpha = s._opacity;
      if (it.mode == 1) {
        final x = width - elapsed * velocity;
        if (x < -s._widths[i]) continue;
        final pair = s._painter(i, it, alpha);
        final at = Offset(x, 4 + lane * s._laneHeight);
        pair.$2?.paint(canvas, at);
        pair.$1.paint(canvas, at);
        drawn++;
      } else if (elapsed < _DanmakuOverlayState._fixedDuration) {
        final pair = s._painter(i, it, alpha);
        final tp = pair.$1;
        final top = it.mode == 5
            ? 4 + lane * s._laneHeight
            : height - 4 - (lane + 1) * s._laneHeight;
        final x = math.max(0.0, (width - tp.width) / 2);
        canvas.save();
        canvas.clipRect(Rect.fromLTWH(0, top, width, s._laneHeight + 4));
        pair.$2?.paint(canvas, Offset(x, top));
        tp.paint(canvas, Offset(x, top));
        canvas.restore();
        drawn++;
      }
    }
    s._onScreen = drawn;
  }

  @override
  bool shouldRepaint(_DanmakuPainter old) => true;
}
