/// `GeoJsonTileSource` 的端到端验证：GeoJSON → 索引 → MVT 编码 → 解码 →
/// bucket → 真实光栅化。
///
/// 这条链路的价值在于「复用已经调优过的 MVT 管线」，所以测试不能只测编码字节
/// （那由 `geo_map_core` 的 `geo_json_vt_test.dart` 覆盖），必须证明它真的能在
/// [MvtVectorLayer] 里画出像素——否则一个绕向错误或 extent 不一致就会静默变成
/// 「什么都没画」。
library;

import 'dart:math' show Point;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';
import 'package:geo_map_core/geo_map_core.dart'
    show MvtGeomType, decodeMvtTile, mercatorTAt;
import 'package:latlong2/latlong.dart' show LatLng;

import 'package:geo_map/src/style/mvt_decode_pool.dart';
import 'test_helpers.dart';

const LatLng _center = LatLng(35.86, 104.19);

GeoJsonFeature _box({
  required double lat,
  required double lng,
  double size = 6,
  String id = 'z1',
}) =>
    GeoJsonFeature(
      id: id,
      geometry: PolygonGeometry([
        [
          LatLng(lat - size, lng - size),
          LatLng(lat - size, lng + size),
          LatLng(lat + size, lng + size),
          LatLng(lat + size, lng - size),
          LatLng(lat - size, lng - size),
        ],
      ]),
      properties: const {'kind': 'zone', 'name': 'Z'},
    );

GeoJsonFeature _line({required double lat, required double lng}) =>
    GeoJsonFeature(
      geometry: LineStringGeometry([
        LatLng(lat - 4, lng - 8),
        LatLng(lat, lng),
        LatLng(lat + 4, lng + 8),
      ]),
      properties: const {'kind': 'route'},
    );

GeoJsonFeature _dot({required double lat, required double lng}) => GeoJsonFeature(
      geometry: PointGeometry(LatLng(lat, lng)),
      properties: const {'kind': 'city', 'name': 'Hi'},
    );

StyleSpec _style() => StyleSpec.parse(<String, Object?>{
      'version': 8,
      'sources': <String, Object?>{
        'geo': <String, Object?>{'type': 'geojson'},
      },
      'layers': <Object?>[
        <String, Object?>{
          'id': 'fill',
          'type': 'fill',
          'source': 'geo',
          'source-layer': 'geojson',
          'paint': <String, Object?>{'fill-color': '#e63946', 'fill-opacity': 0.6},
        },
        <String, Object?>{
          'id': 'line',
          'type': 'line',
          'source': 'geo',
          'source-layer': 'geojson',
          'paint': <String, Object?>{'line-color': '#1d3557', 'line-width': 3},
        },
      ],
    });

MapCamera _camera({MapProjectionDelegate? delegate}) => MapCamera(
      crs: const Epsg3857(),
      center: _center,
      zoom: 4.2,
      rotation: 0,
      nonRotatedSize: const Point<double>(800, 600),
      projectionDelegate: delegate,
    );

Widget _host(Widget child, {MapProjectionDelegate? delegate}) => Directionality(
      textDirection: TextDirection.ltr,
      child: MapInheritedModel(camera: _camera(delegate: delegate), child: child),
    );

Future<void> _pumpUntilReady(
  WidgetTester tester,
  MvtDiagnostics? Function() diag,
) async {
  for (var i = 0; i < 40; i++) {
    if (diag() != null && diag()!.readyCount > 0) return;
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
  }
}

Future<int> _opaquePixelsOf(WidgetTester tester) async {
  final rb = tester.element(find.byType(RepaintBoundary)).renderObject!
      as RenderRepaintBoundary;
  var opaque = 0;
  await tester.runAsync(() async {
    final image = await rb.toImage();
    opaque = await countOpaquePixels(image);
  });
  return opaque;
}

void main() {
  setUpAll(() => MvtDecodePool.useInline = true);

  group('GeoJsonTileSource.fetch', () {
    test('覆盖瓦片返回可解码的 MVT，空白瓦片返回 notFound', () async {
      final source = GeoJsonTileSource.withIndex(
        GeoJsonVtIndex.build([_box(lat: _center.latitude, lng: _center.longitude)]),
      );

      // z=4 覆盖瓦片：x = floor((lng+180)/360 · 16)，y 由墨卡托 y 求出。
      const z = 4;
      final x = ((_center.longitude + 180) / 360 * (1 << z)).floor();
      final y = (mercatorTAt(_center.latitude) * (1 << z)).floor();

      final hit = await source.fetch(z, x, y);
      expect(hit.isOk, isTrue, reason: '中心所在瓦片必须有数据');
      final decoded = decodeMvtTile(hit.bytes!);
      expect(decoded.layers.single.name, 'geojson');
      expect(decoded.layers.single.version, 2);
      expect(decoded.layers.single.features, isNotEmpty);
      expect(decoded.layers.single.features.first.type, MvtGeomType.polygon);

      // 地球另一侧：没有数据，必须是 notFound（而不是空字节）。
      final miss = await source.fetch(z, (x + 8) % (1 << z), y);
      expect(miss.isOk, isFalse);
      expect(miss.failure, TileFailureKind.notFound);
    });

    test('超出 maxZoom 的请求返回 notFound，不抛异常', () async {
      final source = GeoJsonTileSource.withIndex(
        GeoJsonVtIndex.build(
          [_box(lat: 0, lng: 0)],
          options: const GeoJsonVtOptions(maxZoom: 2),
        ),
      );
      final result = await source.fetch(6, 32, 32);
      expect(result.isOk, isFalse);
      expect(result.failure, TileFailureKind.notFound);
    });
  });

  testWidgets('GeoJSON 经瓦片索引后在 2D 相机下画出像素', (tester) async {
    final source = GeoJsonTileSource.withIndex(
      GeoJsonVtIndex.build([
        _box(lat: _center.latitude, lng: _center.longitude),
        _line(lat: _center.latitude, lng: _center.longitude),
        _dot(lat: _center.latitude, lng: _center.longitude),
      ]),
    );

    MvtDiagnostics? diag;
    await tester.pumpWidget(
      _host(MvtVectorLayer(
        source: source,
        style: _style(),
        onDiagnostics: (d) => diag = d,
      )),
    );
    await _pumpUntilReady(tester, () => diag);

    expect(tester.takeException(), isNull);
    expect(diag!.readyCount, greaterThan(0), reason: '至少一块瓦片解码并建桶');
    expect(await _opaquePixelsOf(tester), greaterThan(0),
        reason: '面/线必须真的落到画布上；0 像素说明几何或绕向被丢掉');

    // 编码确实发生过（否则是 fetch 早退到 notFound）。
    expect(source.encodedTileCount, greaterThan(0));
  });

  testWidgets('同一份 GeoJSON 在球面投影下也画得出来', (tester) async {
    final source = GeoJsonTileSource.withIndex(
      GeoJsonVtIndex.build([
        _box(lat: _center.latitude, lng: _center.longitude, size: 10),
      ]),
    );

    MvtDiagnostics? diag;
    await tester.pumpWidget(
      _host(
        MvtVectorLayer(
          source: source,
          style: _style(),
          onDiagnostics: (d) => diag = d,
        ),
        delegate: GlobeProjectionDelegate(),
      ),
    );
    await _pumpUntilReady(tester, () => diag);

    expect(tester.takeException(), isNull);
    expect(diag!.readyCount, greaterThan(0));
    expect(await _opaquePixelsOf(tester), greaterThan(0));
  });

  test('编码缓存命中后不再自增计数', () async {
    final source = GeoJsonTileSource.withIndex(
      GeoJsonVtIndex.build([_box(lat: 0, lng: 0)]),
    );
    const z = 3;
    final x = (0.5 * (1 << z)).floor();
    final y = (mercatorTAt(0) * (1 << z)).floor();

    await source.fetch(z, x, y);
    final first = source.encodedTileCount;
    await source.fetch(z, x, y);
    expect(source.encodedTileCount, first, reason: '第二次应命中编码缓存');
  });

  // 空瓦片也必须是一个「合法但零要素」的图层，而不是零图层：解码侧按图层名
  // 取 features，缺层和空层对 `MvtTileStore` 的「已知为空」判定是两件事。
  test('空瓦片编码成一个空图层（不是零图层）', () {
    const tile = VtTile(z: 0, x: 0, y: 0, extent: 4096, features: []);
    final decoded = decodeMvtTile(encodeVtTileToMvt(tile));
    expect(decoded.layers.length, 1);
    expect(decoded.layers.single.features, isEmpty);
  });
}
