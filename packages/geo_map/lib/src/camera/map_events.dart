/// MapLibre 风格的语义化地图事件类型与事件对象。
///
/// ## 为什么需要
///
/// [GeoMapController] 是 `ChangeNotifier`，所有相机变化都走 `notifyListeners()`
/// 广播，但那是**无差分的泛通知**：监听者不知道「是 zoom 变了还是 center 变了」，
/// 更拿不到 MapLibre `zoomstart` / `zoomend` 那种手势生命周期。事件层在泛通知之上
/// 加一层语义化分派，两者互不干扰——现有 `ListenableBuilder` 照常工作。
///
/// ## 事件族
///
/// * **move 族**：`moveStart` → `move`* → `moveEnd`（中心变化）
/// * **zoom 族**：`zoomStart` → `zoom`* → `zoomEnd`（缩放级变化）
/// * **click**：点击命中，带屏幕坐标与经纬度
///
/// `start`/`end` 由手势层标记事务边界（见 `GeoMapController.beginInteraction`），
/// `move`/`zoom` 由 controller 的 `move()` 做前后值 diff 自动产生。所以程序调用
/// `move`/`zoomAround` 也会发 `move`/`zoom`，但不会发 `start`/`end`——这与
/// MapLibre 一致（程序设置相机不产生用户手势事件）。
library;

import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart' show immutable;
import 'package:latlong2/latlong.dart';

/// 地图事件类型（对应 MapLibre 的 `map.on('...')` 事件名）。
enum MapEventType {
  /// 中心开始变化（手势事务起点）。
  moveStart,

  /// 中心变化中（每一帧都发，带前后值）。
  move,

  /// 中心停止变化（手势事务终点）。
  moveEnd,

  /// 缩放开始（仅当手势中真的改变了 zoom 才发）。
  zoomStart,

  /// 缩放级变化中（每一帧都发，带前后值）。
  zoom,

  /// 缩放停止。
  zoomEnd,

  /// 点击命中（带屏幕点与经纬度）。
  click,
}

/// 一次地图事件的数据快照。
///
/// 不可变：事件在 `emit` 时构造一次，所有监听器收到同一实例。字段一律 `final`，
/// 不持有任何可变 controller 引用。
@immutable
class MapEvent {
  const MapEvent._({
    required this.type,
    required this.center,
    required this.zoom,
    this.previousCenter,
    this.previousZoom,
    this.point,
    this.lngLat,
    required this.timestamp,
  });

  /// 相机事件（`move`/`zoom`/`moveStart`/... ）：带当前 + 前后值。
  factory MapEvent.camera(
    MapEventType type, {
    required LatLng center,
    required double zoom,
    LatLng? previousCenter,
    double? previousZoom,
  }) {
    return MapEvent._(
      type: type,
      center: center,
      zoom: zoom,
      previousCenter: previousCenter,
      previousZoom: previousZoom,
      timestamp: DateTime.now(),
    );
  }

  /// 点击事件：带屏幕坐标 [point] 与经纬度 [lngLat]。
  factory MapEvent.click({
    required LatLng center,
    required double zoom,
    required Offset point,
    required LatLng lngLat,
  }) {
    return MapEvent._(
      type: MapEventType.click,
      center: center,
      zoom: zoom,
      point: point,
      lngLat: lngLat,
      timestamp: DateTime.now(),
    );
  }

  final MapEventType type;

  /// 事件发出时的相机中心（click 事件里是被点的地图中心状态）。
  final LatLng center;

  /// 事件发出时的缩放级。
  final double zoom;

  /// 变化前的中心——仅 `move` 事件有值，`start`/`end`/`click` 为 null。
  final LatLng? previousCenter;

  /// 变化前的缩放级——仅 `zoom` 事件有值。
  final double? previousZoom;

  /// 屏幕坐标（逻辑像素）——仅 `click` 事件有值。
  final Offset? point;

  /// 命中的经纬度——仅 `click` 事件有值。
  final LatLng? lngLat;

  /// 事件产生时刻。
  final DateTime timestamp;

  @override
  String toString() => 'MapEvent(${type.name}, '
      'center=$center, zoom=${zoom.toStringAsFixed(2)}, '
      'prev=${previousCenter == null ? "-" : "Δc"}, '
      'prevZoom=${previousZoom == null ? "-" : previousZoom!.toStringAsFixed(2)}, '
      'point=$point, lngLat=$lngLat)';
}

/// 事件处理器签名。
typedef MapEventHandler = void Function(MapEvent event);
