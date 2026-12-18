/// Camera controller for the vendored (fork) `MapCamera` + globe delegate.
///
/// Owns centre/zoom state, keeps the vendored `MapCamera` value object and the
/// `GlobeProjectionDelegate` in sync, and exposes the gesture verbs used by the
/// lab host (pan / anchor zoom / recenter). The math is the lab-verified one —
/// see `globe_projection.dart`.
library;

import 'dart:math' as math;
import 'dart:ui' show Offset, Size;

import 'package:flutter/foundation.dart';
import 'package:geo_map_core/geo_map_core.dart' show wrapLongitude;
import 'package:latlong2/latlong.dart';

import '../globe/globe_projection.dart';
import 'map_events.dart' show MapEvent, MapEventHandler, MapEventType;
import '../vendor/flutter_map_camera/flutter_map_camera.dart'
    show
        Epsg3857,
        FlatProjectionDelegate,
        MapCamera,
        MapOptions,
        MapProjectionDelegate;

class GeoMapController extends ChangeNotifier {
  GeoMapController({
    bool useGlobe = true,
    GlobeProjectionDelegate? projectionDelegate,
    LatLng initialCenter = const LatLng(30, 105),
    double initialZoom = 4.2,
    this.minZoom = 1,
    this.maxZoom = 8,
  })  : _isGlobe = useGlobe,
        delegate = projectionDelegate ??
            (useGlobe
                ? GlobeProjectionDelegate()
                : FlatProjectionDelegate()) {
    _center = initialCenter;
    _zoom = initialZoom.clamp(minZoom, maxZoom);
    delegate.updateCamera(_center, _zoom, Size.zero);
    _camera = MapCamera.initialCamera(MapOptions(
      crs: const Epsg3857(),
      projectionDelegate: delegate,
      minZoom: minZoom,
      maxZoom: maxZoom,
      initialCenter: _center,
      initialZoom: _zoom,
    ));
  }

  MapProjectionDelegate delegate;

  /// Whether the camera is in globe (orthographic) mode.
  ///
  /// Initialised from the constructor argument: a controller built with
  /// `useGlobe: false` used to still report `true`, and the first
  /// `setMode(true)` then returned early (`_isGlobe == globe`), leaving a flat
  /// delegate under a globe `TileLayer` — the map rendered at the wrong scale.
  bool _isGlobe;
  double minZoom;
  double maxZoom;

  bool get isGlobe => _isGlobe;

  /// 外部宿主同步缩放约束（防 options 与 controller 脱节）。
  void applyConstraints({required double minZoom, required double maxZoom}) {
    // `minZoom = minZoom;` used to assign the parameter to itself, so the host's
    // constraints never reached the camera.
    this.minZoom = minZoom;
    this.maxZoom = maxZoom;
    move(_center, _zoom); // 触发 clamp + notify
  }

  /// 2D/3D 切换：替换投影 delegate 并重建 vendored camera（center/zoom 连续）。
  void setMode(bool globe) {
    if (_isGlobe == globe) return;
    _isGlobe = globe;
    delegate = globe
        ? GlobeProjectionDelegate()
        : FlatProjectionDelegate();
    delegate.updateCamera(_center, _zoom, viewport);
    _camera = _camera.withOptions(MapOptions(
      crs: const Epsg3857(),
      projectionDelegate: delegate,
      minZoom: minZoom,
      maxZoom: maxZoom,
    ));
    notifyListeners();
  }

  late MapCamera _camera;
  late LatLng _center;
  late double _zoom;

  MapCamera get camera => _camera;
  LatLng get center => _center;
  double get zoom => _zoom;
  Size get viewport => Size(_camera.size.x, _camera.size.y);

  // --- 语义化事件总线 ------------------------------------------------------
  //
  // 与 `notifyListeners()` 并存：后者驱动 Flutter 重建（ListenableBuilder），
  // 这套事件总线给宿主做业务监听（如「缩放级到 X 才显示某图层」）。互不干扰。

  final Map<MapEventType, Set<MapEventHandler>> _eventHandlers = {};

  /// 手势事务深度。`beginInteraction` 加一，`endInteraction` 减一；>0 表示
  /// 正处于用户手势中（含 fling 惯性延续）。start/end 事件只在 0↔1 边界发。
  int _interactionDepth = 0;

  /// 是否正处于真实用户手势中（含 fling 惯性）。
  ///
  /// 与「相机发生了变化」是两件事：启动时的 `setViewport`、程序化 `moveTo`
  /// 也会触发相机通知，但用户并没有在拖图。瓦片层的交互期降级（overzoom）
  /// 必须用这个判据，否则冷启动首帧会被误判为交互态、只请求粗层级瓦片。
  bool get isInGesture => _interactionDepth > 0;

  /// 本次手势中是否已经发过 `moveStart` / `zoomStart`（懒触发：只有相机真的
  /// 变化了才发 start，纯点击 onScaleStart 不会产生空生命周期）。
  bool _moveStartedInInteraction = false;
  bool _zoomStartedInInteraction = false;

  /// 订阅事件，返回**取消订阅闭包**（比 MapLibre `off(type, handler)` 更不易错：
  /// 闭包自己记住 handler，不用宿主另存一份）。
  ///
  /// 同一 handler 重复订阅同一 type 只生效一次（Set 去重）。
  void Function() on(MapEventType type, MapEventHandler handler) {
    final set = _eventHandlers.putIfAbsent(type, () => <MapEventHandler>{});
    set.add(handler);
    return () => set.remove(handler);
  }

  /// 只触发一次的订阅，返回取消订阅闭包。
  void Function() once(MapEventType type, MapEventHandler handler) {
    late final void Function() off;
    off = on(type, (event) {
      off();
      handler(event);
    });
    return off;
  }

  /// 分派事件给订阅者。单个 handler 抛异常不影响其他 handler 与地图主流程。
  void _emit(MapEvent event) {
    final set = _eventHandlers[event.type];
    if (set == null || set.isEmpty) return;
    // 复制一份再遍历：handler 里可能 on/off，直接迭代原 Set 会 concurrent modification。
    for (final handler in set.toList(growable: false)) {
      try {
        handler(event);
      } catch (error, stack) {
        FlutterError.reportError(FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'geo_map',
          context: ErrorDescription('handler for ${event.type} threw'),
        ));
      }
    }
  }

  /// 手势层在事务开始时调用（onScaleStart / 双击 / 滚轮前）。
  ///
  /// 只标记「进入手势」，**不发事件**——`moveStart`/`zoomStart` 都是懒触发：
  /// 等 `move()` 真的改了中心/缩放才发。这样纯点击（Flutter 也会调 onScaleStart）
  /// 不会产生一对空的 start/end。可嵌套（fling 延续手势），只在 0→1 时重置标志。
  void beginInteraction() {
    if (_interactionDepth == 0) {
      _moveStartedInInteraction = false;
      _zoomStartedInInteraction = false;
    }
    _interactionDepth++;
  }

  /// 手势层在事务结束时调用（onScaleEnd / fling 停止 / 滚轮后）。
  ///
  /// 只在 1→0 时收尾：期间发过哪个 start 才补对应的 end，没发过就静默。
  void endInteraction() {
    if (_interactionDepth == 0) return;
    _interactionDepth--;
    if (_interactionDepth == 0) {
      if (_zoomStartedInInteraction) {
        _emit(MapEvent.camera(MapEventType.zoomEnd,
            center: _center, zoom: _zoom));
        _zoomStartedInInteraction = false;
      }
      if (_moveStartedInInteraction) {
        _emit(MapEvent.camera(MapEventType.moveEnd,
            center: _center, zoom: _zoom));
        _moveStartedInInteraction = false;
      }
    }
  }

  /// 手势层在点击命中时调用，派发 `click` 事件。
  void emitClick({required Offset point, required LatLng lngLat}) {
    _emit(MapEvent.click(
      center: _center,
      zoom: _zoom,
      point: point,
      lngLat: lngLat,
    ));
  }

  /// Move the camera; syncs the projection delegate and notifies listeners.
  ///
  /// 同时按前后值 diff 派发语义化事件：中心变→`move`，缩放变→`zoom`
  /// （手势中首次缩放先补 `zoomStart`）。程序调用与手势走同一条路径，
  /// 所以两种来源都能被监听到。
  void move(LatLng center, double zoom) {
    final z = zoom.clamp(minZoom, maxZoom);
    if (center == _center && z == _zoom) return;
    final previousCenter = _center;
    final previousZoom = _zoom;
    final centerChanged = center != previousCenter;
    final zoomChanged = z != previousZoom;

    _center = center;
    _zoom = z;

    // 懒触发 start：手势中 + 本次确实改变了对应量 + 该 start 还没发过。
    final inGesture = _interactionDepth > 0;
    if (zoomChanged && inGesture && !_zoomStartedInInteraction) {
      _emit(MapEvent.camera(MapEventType.zoomStart,
          center: _center, zoom: _zoom));
      _zoomStartedInInteraction = true;
    }
    if (centerChanged && inGesture && !_moveStartedInInteraction) {
      _emit(MapEvent.camera(MapEventType.moveStart,
          center: _center, zoom: _zoom));
      _moveStartedInInteraction = true;
    }
    if (centerChanged) {
      _emit(MapEvent.camera(MapEventType.move,
          center: _center,
          zoom: _zoom,
          previousCenter: previousCenter,
          previousZoom: zoomChanged ? previousZoom : null));
    }
    if (zoomChanged) {
      _emit(MapEvent.camera(MapEventType.zoom,
          center: _center,
          zoom: _zoom,
          previousCenter: centerChanged ? previousCenter : null,
          previousZoom: previousZoom));
    }

    _sync();
  }

  /// Content follows the finger: delegate handles the 1/cos(lat) compensation.
  void panBy(Offset pixelDelta) =>
      move(delegate.panBy(pixelDelta), _zoom);

  // --- 自动旋转（仅球体模式） ----------------------------------------------
  //
  // 球面绕地轴转 = 中心经度平移，所以不需要额外的旋转状态：改经度即可。
  // 平面模式没有"绕轴旋转"这回事（那会变成 bearing 旋转，本投影不支持），
  // 所以 `startAutoRotate` 在平面下是 **no-op**。

  /// 自动旋转速度上限（度/秒）。120 ≈ 3 秒一圈，再快就只是闪屏了。
  static const double maxAutoRotateSpeed = 120;

  bool _autoRotate = false;
  double _autoRotateSpeed = 6;

  /// 用户交互后暂停多久自动恢复。拖动时不该跟手指抢。
  Duration autoRotateResumeDelay = const Duration(milliseconds: 1200);
  DateTime _autoRotatePausedUntil = DateTime.fromMillisecondsSinceEpoch(0);

  bool get isAutoRotating => _autoRotate;
  double get autoRotateSpeed => _autoRotateSpeed;

  /// 开启自动旋转（可顺带改速度）。平面模式下无效。
  void startAutoRotate({double? speed}) {
    if (!isGlobe) return;
    if (speed != null) {
      // 负值 = 反向旋转，别用 abs() 抹掉方向。
      _autoRotateSpeed = speed.clamp(-maxAutoRotateSpeed, maxAutoRotateSpeed);
    }
    if (_autoRotate) {
      notifyListeners();
      return;
    }
    _autoRotate = true;
    _autoRotatePausedUntil = DateTime.fromMillisecondsSinceEpoch(0);
    notifyListeners(); // 让 GeoMap 那边把 Ticker 启动起来
  }

  void stopAutoRotate() {
    if (!_autoRotate) return;
    _autoRotate = false;
    notifyListeners();
  }

  /// 调速（度/秒，负值反向）。0 等于停住但仍是"开启"状态。
  void setAutoRotateSpeed(double degreesPerSecond) {
    final v = degreesPerSecond.clamp(-maxAutoRotateSpeed, maxAutoRotateSpeed);
    if (v == _autoRotateSpeed) return;
    _autoRotateSpeed = v;
    notifyListeners();
  }

  /// 手势层在用户按下/缩放时调用：暂停一会再自动恢复。
  void noteUserInteraction() {
    if (!_autoRotate) return;
    _autoRotatePausedUntil = DateTime.now().add(autoRotateResumeDelay);
  }

  /// 推进 [dtSeconds] 的旋转，返回是否真的转了（由 `GeoMap` 的 Ticker 驱动）。
  bool advanceAutoRotate(double dtSeconds) {
    if (!_autoRotate || !isGlobe || dtSeconds <= 0) return false;
    if (DateTime.now().isBefore(_autoRotatePausedUntil)) return false;
    // 掉帧保护：一次卡顿（比如切前后台、GC）之后不要一次跳很远。
    // 超过 250ms 的 dt 按 250ms 算——宁可"慢一拍"，也不要"闪一下"。
    final dt = dtSeconds > 0.25 ? 0.25 : dtSeconds;
    final delta = _autoRotateSpeed * dt;
    if (delta == 0) return false;
    move(
      LatLng(_center.latitude, wrapLongitude(_center.longitude + delta)),
      _zoom,
    );
    return true;
  }

  /// Pinch: multiply zoom by [factor], keeping [anchor] (screen px) fixed.
  void zoomBy(double factor, Offset anchor) {
    final next = (_zoom + math.log(factor) / math.ln2).clamp(minZoom, maxZoom);
    zoomAround(anchor, next);
  }

  /// Lab-verified anchor zoom (`_zoomAround` + `_anchorCenter`): first-order
  /// correction for the radius change, then `panCenter` with the view direction.
  void zoomAround(Offset focal, double newZoom) {
    final toZoom = newZoom.clamp(minZoom, maxZoom);
    if (toZoom == _zoom) return;
    final anchor = delegate.unproject(focal);
    var center = _center;
    if (anchor != null) {
      center = delegate.anchorCenter(center, anchor, _zoom, toZoom);
    }
    move(center, toZoom);
  }

  void recenter(LatLng target) => move(target, _zoom);

  /// Viewport size changed (layout pass).
  void setViewport(Size size) {
    if (_camera.size.x == size.width && _camera.size.y == size.height) return;
    _camera =
        _camera.withNonRotatedSize(math.Point(size.width, size.height));
    delegate.updateCamera(_center, _zoom, size);
    notifyListeners();
  }

  void _sync() {
    delegate.updateCamera(_center, _zoom, viewport);
    _camera = _camera.withPosition(center: _center, zoom: _zoom);
    notifyListeners();
  }

}

