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
/// - 防挡人：轨道优先顶部，中间人脸带降透明，密度自适应限流。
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
  DateTime _lastPaint = DateTime.fromMillisecondsSinceEpoch(0);

  String _laneKey = '';
  List<DanmakuItem> _filtered = const [];
  List<int> _lanes = const [];
  List<double> _widths = const [];
  int _laneCount = 1;
  int _onScreen = 0;

  // TextPainter 缓存：key=条目下标+透明档，设置变化随轨道一起清
  final Map<String, TextPainter> _painters = {};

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
      setState(() => _posSec = pos);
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
    for (final p in _painters.values) {
      p.dispose();
    }
    super.dispose();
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

  /// 轨道优先级：顶部 > 上沿 > 下部 > 中间人脸带（最后才用）。
  List<int> _laneOrder(double height) {
    final lanes = List<int>.generate(_laneCount, (i) => i);
    if (!widget.settings.antiBlock) return lanes;
    int rank(int lane) {
      final f = (lane * _laneHeight) / height;
      if (f < 0.22) return 0;
      if (f < 0.32) return 1;
      if (f >= 0.68 && f < 0.85) return 2;
      if (f >= 0.85) return 3;
      return 4; // 0.32~0.68 人脸/主体带
    }

    lanes.sort((a, b) {
      final r = rank(a).compareTo(rank(b));
      return r != 0 ? r : a.compareTo(b);
    });
    return lanes;
  }

  /// 某轨的透明系数：中间带大幅降透明，不挡人脸。
  double _laneAlpha(int lane, double height) {
    if (!widget.settings.antiBlock) return 1.0;
    final f = (lane * _laneHeight) / height;
    if (f >= 0.32 && f < 0.68) return 0.30;
    if ((f >= 0.22 && f < 0.32) || (f >= 0.68 && f < 0.78)) return 0.62;
    return 1.0;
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
      p.dispose();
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
    final perSecondCap = math.max(6, math.min(18, _laneCount * 2));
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

  TextPainter _painter(int index, DanmakuItem it, double alpha) {
    final bucket = (alpha * 10).round();
    final key = '$index|$bucket';
    final hit = _painters[key];
    if (hit != null) return hit;
    if (_painters.length > 180) {
      for (final p in _painters.values) {
        p.dispose();
      }
      _painters.clear();
    }
    final s = widget.settings;
    // 弹幕颜色：自动=原色，其余强制单色
    const forced = <String, int>{
      'white': 0xFFFFFF, 'yellow': 0xFFE45C, 'cyan': 0x5CE1E6,
      'green': 0x7CFC90, 'pink': 0xFF8FB2,
    };
    final rgb = forced[s.colorMode] ?? (it.color & 0xFFFFFF);
    final color = Color(0xFF000000 | rgb)
        .withValues(alpha: alpha.clamp(0.03, 1.0));
    // 描边：四向阴影模拟，0=无描边
    final stroke = s.strokeWidth.clamp(0, 3).toDouble();
    final shadowColor =
        Colors.black.withValues(alpha: (alpha * 0.9).clamp(0.03, 1.0));
    final tp = TextPainter(
      text: TextSpan(
        text: it.text,
        style: TextStyle(
          color: color,
          fontSize: _fontSize,
          height: 1.2,
          fontFamily: switch (s.fontFamily) {
            'monospace' => 'monospace',
            'serif' => 'serif',
            _ => null,
          },
          shadows: stroke <= 0
              ? null
              : [
                  for (final o in const [
                    Offset(1, 0), Offset(-1, 0),
                    Offset(0, 1), Offset(0, -1),
                    Offset(1, 1),
                  ])
                    Shadow(
                      color: shadowColor,
                      offset: o * (stroke * 0.7),
                      blurRadius: stroke,
                    ),
                ],
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    _painters[key] = tp;
    return tp;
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
  _DanmakuPainter(this.s, this.width, this.height);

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
    final maxOnScreen = math.min(70, math.max(24, s._laneCount * 6));
    var drawn = 0;
    for (var i = lo; i < s._filtered.length && drawn < maxOnScreen; i++) {
      final it = s._filtered[i];
      if (it.time > pos) break;
      final lane = s._lanes[i];
      if (lane < 0) continue;
      final elapsed = pos - it.time;
      final alpha = s._opacity * s._laneAlpha(lane, height);
      if (it.mode == 1) {
        final x = width - elapsed * velocity;
        if (x < -s._widths[i]) continue;
        // 防挡人加强：弹幕扫过画面中央横带时再降一档
        var a = alpha;
        if (s.widget.settings.antiBlock &&
            x < width * 0.72 &&
            x + s._widths[i] > width * 0.28) {
          final f = (lane * s._laneHeight) / height;
          if (f >= 0.22 && f < 0.78) a *= 0.55;
        }
        s._painter(i, it, a).paint(canvas, Offset(x, 4 + lane * s._laneHeight));
        drawn++;
      } else if (elapsed < _DanmakuOverlayState._fixedDuration) {
        final tp = s._painter(i, it, alpha);
        final top = it.mode == 5
            ? 4 + lane * s._laneHeight
            : height - 4 - (lane + 1) * s._laneHeight;
        final x = math.max(0.0, (width - tp.width) / 2);
        canvas.save();
        canvas.clipRect(Rect.fromLTWH(0, top, width, s._laneHeight + 4));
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
