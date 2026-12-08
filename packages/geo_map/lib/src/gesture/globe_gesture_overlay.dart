/// Gesture overlay for the globe/flat engine — verbatim port of the lab
/// host's interaction logic (tap / double-tap / fling / pan / anchor pinch /
/// wheel zoom), wired to [GeoMapController] instead of Riverpod providers.
///
/// 惯性（fling）的两条纪律：
/// 1. **只有一条来源**——`GestureDetector.onScaleEnd` 的 `details.velocity`。
///    Flutter 的 `VelocityTracker` 是多采样最小二乘估计，比自己拿 8 个点算准；
///    以前 `Listener.onPointerUp` 又补一次自估速度，因为事件由内向外派发，它
///    反而**覆盖**了更准的那个，还让视角在松手瞬间跳一下。
/// 2. **由 vsync [Ticker] 采样一条解析曲线**（[FlingCurve]），不是
///    `Timer.periodic(16ms)` + 每 tick 乘衰减系数：定时器不受 vsync 约束、
///    16ms 在 90/120Hz 屏上不整除、衰减绑在帧数上掉帧就变形。
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart'
    show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/widgets.dart';

import 'package:latlong2/latlong.dart';

import '../camera/geo_map_controller.dart';
import '../diagnostics/perf_metrics.dart' show PerfMetrics;
import 'fling_curve.dart';

class GlobeGestureOverlay extends StatefulWidget {
  const GlobeGestureOverlay({
    required this.controller,
    this.onTap,
    this.minZoom,
    this.maxZoom,
    super.key,
  });

  final GeoMapController controller;
  final void Function(LatLng latLng)? onTap;

  /// Zoom clamps for wheel/double-tap; null = controller's own range.
  final double? minZoom;
  final double? maxZoom;

  @override
  State<GlobeGestureOverlay> createState() => _GlobeGestureOverlayState();
}

class _GlobeGestureOverlayState extends State<GlobeGestureOverlay>
    with SingleTickerProviderStateMixin {
  static const _tapSlop = 12.0;
  static const _tapMaxMs = 400;

  /// 惯性曲线参数集中在这里：时间常数 0.30s、起手 ≥600px/s、限幅 4000px/s。
  static const FlingCurve _flingCurve = FlingCurve();

  int? _tapPointer;
  Offset? _tapStart;
  DateTime? _tapStartAt;
  Offset? _lastTapPos;
  DateTime? _lastTapAt;
  Offset? _lastFocal;
  double _lastScale = 1;

  /// 本次手势是否出现过 ≥2 指。双指缩放结束后不该甩惯性。
  bool _multiPointer = false;

  /// 复用的 vsync 计时器（`SingleTickerProviderStateMixin` 只允许建一条）。
  Ticker? _flingTicker;

  /// 惯性方向（单位向量）与起手速度（px/s）。
  Offset _flingDir = Offset.zero;
  double _flingV0 = 0;

  /// 已经应用掉的累计位移（px），用于把解析曲线换成每帧增量。
  double _flingApplied = 0;

  double get _minZoom => widget.minZoom ?? widget.controller.minZoom;
  double get _maxZoom => widget.maxZoom ?? widget.controller.maxZoom;

  @override
  void dispose() {
    if (_gestureOpen) {
      widget.controller.endInteraction();
      _gestureOpen = false;
    }
    _stopFling();
    _flingTicker?.dispose();
    super.dispose();
  }

  /// 手势事务是否由本 overlay 打开（onScaleStart 打开）。
  ///
  /// 关闭时机是 onScaleEnd 之后、且 fling 惯性也停了（见 _closeGestureIfIdle）。
  /// 这样 moveEnd 落在滑行结束那一刻，而不是手指抬起那一刻——与 MapLibre
  /// 的 dragend 语义一致。
  bool _gestureOpen = false;

  /// 惯性是否正在滑行。`_flingTicker` 复用后永不为 null，不能用它判断。
  bool _flinging = false;

  void _closeGestureIfIdle() {
    if (_gestureOpen && !_flinging) {
      widget.controller.endInteraction();
      _gestureOpen = false;
    }
  }

  void _onPointerDown(PointerDownEvent e) {
    // 第二根手指加入 pinch：onScaleStart 不会重发，绝不能在这里关手势，
    // 否则双指缩放中途事件就断了。
    final isSecondFinger = _tapPointer != null;
    _stopFling();
    // 只有「新一轮的第一根手指」才收掉上一轮遗留手势（如惯性中被打断）。
    if (!isSecondFinger && _gestureOpen) {
      widget.controller.endInteraction();
      _gestureOpen = false;
    }
    // 自动旋转要避让手势：按下即暂停，松手后延迟恢复。
    widget.controller.noteUserInteraction();
    if (isSecondFinger) {
      // A second finger means a pinch, not a tap/fling.
      _tapPointer = null;
      _tapStart = null;
      return;
    }
    _tapPointer = e.pointer;
    _tapStart = e.localPosition;
    _tapStartAt = DateTime.now();
  }

  void _onPointerUp(PointerUpEvent e) {
    final start = _tapStart;
    final startedAt = _tapStartAt;
    final isTap = e.pointer == _tapPointer &&
        start != null &&
        startedAt != null &&
        (e.localPosition - start).distance <= _tapSlop &&
        DateTime.now().difference(startedAt).inMilliseconds <= _tapMaxMs;

    _tapPointer = null;
    _tapStart = null;
    _tapStartAt = null;

    // 惯性的唯一入口是 `onScaleEnd`（见它的注释），这里只管点击/双击。
    if (!isTap) return;

    final now = DateTime.now();
    if (_lastTapPos != null &&
        _lastTapAt != null &&
        now.difference(_lastTapAt!).inMilliseconds < 320 &&
        (e.localPosition - _lastTapPos!).distance <= _tapSlop) {
      _lastTapPos = null;
      _lastTapAt = null;
      final nextZoom = (widget.controller.zoom + 1).clamp(_minZoom, _maxZoom);
      // 双击缩放也算一次完整手势生命周期。
      widget.controller.beginInteraction();
      widget.controller.zoomAround(e.localPosition, nextZoom);
      widget.controller.endInteraction();
      return;
    }
    _lastTapAt = now;

    final point = widget.controller.delegate.unproject(e.localPosition);
    if (point != null) {
      widget.onTap?.call(point);
      widget.controller.emitClick(point: e.localPosition, lngLat: point);
    }
  }

  void _onPointerCancel(PointerCancelEvent e) {
    if (e.pointer == _tapPointer) {
      _tapPointer = null;
      _tapStart = null;
      _tapStartAt = null;
    }
  }

  /// 启动惯性：把抬手速度换算成「方向 + 起手速度」，交给 vsync 计时器逐帧采样。
  ///
  /// 每帧位移 = `s(t) − s(t_prev)`，其中 `s` 是 [FlingCurve] 的解析解。这样：
  /// - 方向恒定（用与拖动同一套 `panBy`，松手不会"拐弯"）；
  /// - 步长与帧率无关（90/120Hz 拿到同一条曲线）；
  /// - 掉帧只让采样点变稀，不改变总位移与减速形状。
  void _startFling(Offset velocity) {
    _stopFling();
    final speed = velocity.distance;
    if (!_flingCurve.shouldStart(speed)) return;

    _flingDir = velocity / speed; // 单位向量；speed 已过 shouldStart 保证 > 0
    _flingV0 = _flingCurve.clampVelocity(speed);
    _flingApplied = 0;
    _flinging = true; // 惯性延续手势：moveEnd 等 _stopFling 才发
    PerfMetrics.interacting = true; // 惯性滑行也算"拖动中"
    _flingTicker ??= createTicker(_onFlingTick);
    _flingTicker!.start();
  }

  void _onFlingTick(Duration elapsed) {
    final t = elapsed.inMicroseconds / 1e6;
    final travelled = _flingCurve.distanceAt(_flingV0, t);
    final step = travelled - _flingApplied;
    _flingApplied = travelled;

    if (step > 0) widget.controller.panBy(_flingDir * step);

    if (_flingCurve.velocityAt(_flingV0, t) < _flingCurve.stopVelocity) {
      _stopFling();
      _closeGestureIfIdle(); // 滑行结束 → 收尾 moveEnd
    }
  }

  void _stopFling() {
    final ticker = _flingTicker;
    if (ticker != null && ticker.isActive) ticker.stop();
    _flingApplied = 0;
    _flinging = false;
    PerfMetrics.interacting = false;
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final factor = math.pow(1.0015, -event.scrollDelta.dy).toDouble();
    if (!factor.isFinite || factor <= 0 || factor == 1.0) return;
    _stopFling();
    final next =
        (widget.controller.zoom + math.log(factor) / math.ln2)
            .clamp(_minZoom, _maxZoom);
    // 滚轮缩放：每次滚动视为一次完整缩放生命周期。
    widget.controller.beginInteraction();
    widget.controller.zoomAround(event.localPosition, next);
    widget.controller.endInteraction();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      onPointerSignal: _onPointerSignal,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // 纯指针拦截层，没有可读内容：保留手势，但不进语义树。
        excludeFromSemantics: true,
        onScaleStart: (details) {
          _stopFling();
          PerfMetrics.interacting = true; // 手指按下即进入交互态
          _multiPointer = details.pointerCount >= 2;
          _lastScale = 1;
          _lastFocal = details.localFocalPoint;
          // 打开手势事务；start 事件懒触发（等 move 真改了相机才发）。
          widget.controller.beginInteraction();
          _gestureOpen = true;
        },
        onScaleUpdate: _onScaleUpdate,
        // 惯性的唯一入口。
        onScaleEnd: (details) {
          // 无惯性（双指缩放 / 静止松手）直接收尾；有惯性则等 _stopFling。
          if (_multiPointer) {
            _closeGestureIfIdle();
            return;
          }
          _startFling(details.velocity.pixelsPerSecond);
          _closeGestureIfIdle(); // 惯性没启动 → 立即收尾；启动了 → 留到滑行结束
        },
        child: const SizedBox.expand(),
      ),
    );
  }

  void _onScaleUpdate(ScaleUpdateDetails d) {
    final controller = widget.controller;
    final focal = d.localFocalPoint;
    final delta = focal - (_lastFocal ?? focal);
    _lastFocal = focal;
    if (d.pointerCount >= 2) _multiPointer = true;

    var center = controller.center;
    if (delta != Offset.zero) {
      // Content follows the finger (1/cos compensation inside the delegate).
      center = controller.delegate.panCenter(center, delta, controller.zoom);
    }

    var zoom = controller.zoom;
    // Only pinch changes the zoom level: a single-pointer drag reports
    // `scale == 1`, and finger-count jitter must not alter the level.
    if (d.pointerCount < 2) _lastScale = 1;
    final scaleRatio = d.scale / _lastScale;
    if (d.pointerCount >= 2 &&
        scaleRatio.isFinite &&
        scaleRatio > 0 &&
        scaleRatio != 1) {
      zoom = (controller.zoom + math.log(scaleRatio) / math.ln2)
          .clamp(_minZoom, _maxZoom);
      _lastScale = d.scale;
    }

    if (zoom != controller.zoom) {
      // Anchor the point under the focal point while zooming.
      final anchor = controller.delegate.unproject(focal);
      if (anchor != null) {
        center = controller.delegate.anchorCenter(center, anchor, controller.zoom, zoom);
      }
    }

    if (center != controller.center || zoom != controller.zoom) {
      controller.move(center, zoom);
    }
  }
}
