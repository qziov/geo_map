/// geojson-vt 切片索引 + MVT 编码器的硬指标。
///
/// 这条链路的目标是「把每帧 O(全量顶点) 换成 O(可见瓦片顶点)」，所以测试盯的是
/// 三件能被证伪的事：
/// * **空间裁剪**：不在瓦片里的要素不出现，跨界要素被裁到 `±buffer` 内；
/// * **绕向口径**：输出环的有向面积符号与 `classifyMvtPolygonRings` 一致
///   （外环为正），否则填充会翻掉；
/// * **编码合法**：编码后的字节能被自家 `decodeMvtTile` 解回来，且几何、
///   属性、要素类型一一对上。
library;

import 'dart:math' as math;

import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart';
import 'package:test/test.dart';

GeoJsonFeature _polygon(List<(double, double)> latLngs, {String? id}) =>
    GeoJsonFeature(
      id: id,
      geometry: PolygonGeometry([
        [for (final p in latLngs) LatLng(p.$1, p.$2)],
      ]),
      properties: const {'kind': 'zone', 'name': '限制区', 'level': 3},
    );

GeoJsonFeature _line(List<(double, double)> latLngs) => GeoJsonFeature(
      geometry: LineStringGeometry([
        for (final p in latLngs) LatLng(p.$1, p.$2),
      ]),
      properties: const {'kind': 'route'},
    );

GeoJsonFeature _point(double lat, double lng) => GeoJsonFeature(
      geometry: PointGeometry(LatLng(lat, lng)),
      properties: const {'kind': 'city', 'name': '北京'},
    );

/// 一个覆盖 `lat -10..10 / lng -170..170` 的矩形面。
GeoJsonFeature _bigBox() => _polygon(const [
      (-10, -170),
      (-10, 170),
      (10, 170),
      (10, -170),
      (-10, -170),
    ]);

void main() {
  group('GeoJsonVtIndex', () {
    test('z0 拿到全部要素，几何落在 [−buffer, extent+buffer] 内', () {
      final index = GeoJsonVtIndex.build([_bigBox(), _line(const [
        (0, -170),
        (0, 170),
      ])]);
      final tile = index.tile(0, 0, 0);

      expect(tile, isNotNull);
      expect(tile!.features.length, 2);
      expect(tile.extent, 4096);

      for (final feature in tile.features) {
        for (final part in feature.geometry) {
          for (final p in part) {
            expect(p.x, inInclusiveRange(-64, 4096 + 64));
            expect(p.y, inInclusiveRange(-64, 4096 + 64));
          }
        }
      }
    });

    test('空间裁剪：不相交的瓦片返回 null', () {
      // 数据在 (0°N, 0°E) 附近 → 归一化 x/y ≈ 0.5，z3 的西北角瓦片 (0,0) 远在天边。
      final index = GeoJsonVtIndex.build([_polygon(const [
        (-1, -1),
        (-1, 1),
        (1, 1),
        (1, -1),
        (-1, -1),
      ])]);

      expect(index.tile(3, 0, 0), isNull);
      // 同一份数据的正确瓦片存在（x=4、y=4 覆盖 0.5）。
      expect(index.tile(3, 4, 4), isNotNull);
    });

    test('越界与超 maxZoom 的请求返回 null，不抛异常', () {
      final index = GeoJsonVtIndex.build(
        [_bigBox()],
        options: const GeoJsonVtOptions(maxZoom: 2),
      );
      expect(index.tile(3, 0, 0), isNull);
      expect(index.tile(-1, 0, 0), isNull);
      expect(index.tile(1, 2, 0), isNull);
      expect(index.tile(1, 0, 2), isNull);
    });

    test('裁剪后仍闭合，且外环绕向为正（与 classifyMvtPolygonRings 同口径）', () {
      final index = GeoJsonVtIndex.build([_bigBox()]);
      final tile = index.tile(2, 1, 1)!;
      final ring = tile.features.single.geometry.single;

      expect(ring.first.x, closeTo(ring.last.x, 1e-9));
      expect(ring.first.y, closeTo(ring.last.y, 1e-9));
      expect(mvtRingSignedArea(ring), greaterThan(0));
    });

    test('按 zoom 简化：低层级顶点数显著少于原始密集环', () {
      const segments = 720;
      final dense = <(double, double)>[];
      for (var i = 0; i <= segments; i++) {
        final angle = 2 * math.pi * i / segments;
        dense.add((10 * math.sin(angle), 10 * math.cos(angle)));
      }
      final index = GeoJsonVtIndex.build([_polygon(dense)]);

      final z0 = index.tile(0, 0, 0)!.features.single.geometry.single;
      final z3 = index.tile(3, 4, 4)!.features.single.geometry.single;

      expect(z0.length, lessThan(dense.length ~/ 2));
      expect(z3.length, greaterThan(z0.length));
    });

    test('不做经度展开：横跨 340° 的大面不会被压成日界线旁的细条', () {
      // -170°..170° 是**真实** 340° 宽。若按「相邻经度差取最短路径」展开，
      // 它会变成 20° 宽的细条——这是静默改数据，必须挡住。
      final index = GeoJsonVtIndex.build([_bigBox()]);
      final ring = index.tile(0, 0, 0)!.features.single.geometry.single;
      final xs = ring.map((p) => p.x).toList();
      final span = xs.reduce((a, b) => a > b ? a : b) -
          xs.reduce((a, b) => a < b ? a : b);
      expect(span, greaterThan(4096 * 0.8), reason: '340° ≈ 0.94 × extent');
    });

    test('跨 180° 的线按契约横贯全球（调用方负责先切开）', () {
      final index = GeoJsonVtIndex.build([_line(const [
        (10, 170),
        (10, -170),
      ])]);
      final line = index.tile(0, 0, 0)!.features.single.geometry.single;
      final xs = line.map((p) => p.x).toList();
      final span = xs.reduce((a, b) => a > b ? a : b) -
          xs.reduce((a, b) => a < b ? a : b);
      expect(span, greaterThan(4096 * 0.8));
    });

    test('空输入 / 退化几何不崩，也不产出瓦片', () {
      final empty = GeoJsonVtIndex.build(const []);
      expect(empty.tile(0, 0, 0), isNull);

      final degenerate = GeoJsonVtIndex.build([
        _polygon(const [(0, 0), (0, 0), (0, 0)]),
        _line(const [(0, 0), (0, 0)]),
      ]);
      expect(degenerate.tile(0, 0, 0), isNull);
    });

    test('重复取同一块瓦片命中缓存（节点数不再增长）', () {
      final index = GeoJsonVtIndex.build([_bigBox()]);
      final first = index.tile(6, 32, 32);
      expect(first, isNotNull);
      final nodesAfterFirst = index.drilledCount;
      index.tile(6, 32, 32);
      expect(index.drilledCount, nodesAfterFirst);
    });
  });

  group('encodeVtTileToMvt', () {
    test('编码结果能被 decodeMvtTile 解回：图层名 / 版本 / 类型 / 属性', () {
      final index = GeoJsonVtIndex.build([
        _polygon(const [
          (-10, -20),
          (-10, 20),
          (10, 20),
          (10, -20),
          (-10, -20),
        ], id: '7'),
        _line(const [
          (0, -30),
          (0, 30),
        ]),
        _point(20, 30),
      ]);
      final tile = index.tile(0, 0, 0)!;
      final bytes = encodeVtTileToMvt(tile);
      final decoded = decodeMvtTile(bytes);

      expect(decoded.layers.length, 1);
      final layer = decoded.layers.single;
      expect(layer.name, 'geojson');
      expect(layer.version, 2);
      expect(layer.extent, 4096);

      expect(layer.features.length, 3);
      expect(
        layer.features.map((f) => f.type),
        [MvtGeomType.polygon, MvtGeomType.lineString, MvtGeomType.point],
      );

      final polygon = layer.features.first;
      expect(polygon.id, 7);
      expect(polygon.properties['kind'], 'zone');
      expect(polygon.properties['name'], '限制区');
      expect(polygon.properties['level'], 3);
      expect(polygon.geometry.single.length, greaterThanOrEqualTo(4));
      // 绕向：解码后外环仍为正，`classifyMvtPolygonRings` 才会把它当外环。
      expect(mvtRingSignedArea(polygon.geometry.single), greaterThan(0));
      expect(classifyMvtPolygonRings(polygon.geometry).length, 1);

      expect(layer.features[1].properties['kind'], 'route');
      expect(layer.features[2].properties['kind'], 'city');
    });

    test('属性去重：两条要素共用同一 key/value 只进表一次', () {
      final index = GeoJsonVtIndex.build([
        _polygon(const [(-1, -1), (-1, 1), (1, 1), (1, -1), (-1, -1)]),
        _polygon(const [(5, 5), (5, 6), (6, 6), (6, 5), (5, 5)]),
      ]);
      final bytes = encodeVtTileToMvt(index.tile(0, 0, 0)!);
      final layer = decodeMvtTile(bytes).layers.single;
      expect(layer.features.length, 2);
      for (final feature in layer.features) {
        expect(feature.properties.length, 3);
      }
    });

    test('空瓦片编码出零要素图层（不抛异常）', () {
      const tile = VtTile(z: 0, x: 0, y: 0, extent: 4096, features: []);
      final decoded = decodeMvtTile(encodeVtTileToMvt(tile));
      expect(decoded.layers.single.features, isEmpty);
    });
  });
}
