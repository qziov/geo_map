/// 2D raster 覆盖层的世界副本重复绘制探针。
///
/// 病根：`paintImageOverlay` 的 flat+mercator 快路径早年只做一次
/// `drawImageRect`，而 `camera.project()` 不 wrap 经度 —— 全球图只画在相机
/// 所在的那一圈。底图瓦片（`AffineGeometry.worldCopies`）和矢量
/// （`visibleWorldCopies`）都会重复，唯独图片层不会，平移过日界线就断层。
///
/// 本测试显式注入 zoom=1（worldSize=512px < 800px 视口）和相机居中 0°，
/// 让 -180..180 的全球图在屏内本应出现三个副本。采样点选在原始副本
/// dst=[144,656] 之外（x=20 与 x=780）：修复前必为透明，修复后必被左右
/// 两个副本覆盖。不用「不透明像素总数」是因为总数会被单副本的中间区域
/// 灌满，掩盖「只画一圈」的缺陷。
library;

import 'dart:math' show Point;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';
import 'package:geo_map/src/globe/image_overlay.dart' show paintImageOverlay;
import 'package:latlong2/latlong.dart' show LatLng;

const int _width = 800;
const int _height = 600;

/// 一块纯色小图，避免解码依赖；绘制结果只关心 alpha 覆盖。
Future<ui.Image> _solidImage() async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, 32, 32),
    ui.Paint()..color = const ui.Color(0xffff8000),
  );
  return recorder.endRecording().toImage(32, 32);
}

MapCamera _flatCamera() => MapCamera(
      crs: const Epsg3857(),
      center: const LatLng(0, 0),
      zoom: 1, // worldSize = 256·2^1 = 512px
      rotation: 0,
      nonRotatedSize: Point<double>(_width.toDouble(), _height.toDouble()),
      projectionDelegate: FlatProjectionDelegate(),
    );

final LatLngBounds _globalBounds = LatLngBounds(
  const LatLng(-85.0511287798066, -180),
  const LatLng(85.0511287798066, 180),
);

Future<ui.Image> _render() async {
  final img = await _solidImage();
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  paintImageOverlay(
    canvas,
    ui.Size(_width.toDouble(), _height.toDouble()),
    camera: _flatCamera(),
    image: img,
    bounds: _globalBounds,
    opacity: 1.0,
    mercatorSampling: true,
    subdivisions: 24,
  );
  return recorder.endRecording().toImage(_width, _height);
}

/// 显式坐标探针：读出 (x,y) 的 alpha，不依赖总量统计。
Future<int> _alphaAt(ui.Image image, int x, int y) async {
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (data == null) return 0;
  return data.getUint8((y * _width + x) * 4 + 3);
}

void main() {
  testWidgets('2D raster overlay repeats across the antimeridian',
      (WidgetTester tester) async {
    final ui.Image image = (await tester.runAsync(_render))!;

    // zoom=1、center 0°：全球图 base dst=[144,656]，k=-1/0/1 三个副本入屏。
    // x=20 落在左副本 [-368,144]，x=780 落在右副本 [656,1168]。
    // 两者都在原始副本之外 —— 修复前必透明。
    final left = await tester.runAsync(() => _alphaAt(image, 20, 300));
    final right = await tester.runAsync(() => _alphaAt(image, 780, 300));

    expect(left, greaterThan(0),
        reason: 'left world copy (x=20) must be painted on the flat map');
    expect(right, greaterThan(0),
        reason: 'right world copy (x=780) must be painted on the flat map');

    // 基线采样：中心仍须有像素，确认图本身画出来了（排除空图假绿）。
    final center = await tester.runAsync(() => _alphaAt(image, 400, 300));
    expect(center, greaterThan(0),
        reason: 'base copy (x=400) must still be painted');
  });
}
