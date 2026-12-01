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

/// 一个覆盖 `lat -10..10 / lng -60..60` 的矩形面（不跨日界线，避免歧义）。
GeoJsonFeature _bigBox() => _polygon(const [
      (-10, -60),
      (-10, 60),
      (10, 60),
      (10, -60),
      (-10, -60),
    ]);

void main() {
  group('GeoJsonVtIndex', () {
    test('z0 拿到全部要素，几何落在 [−buffer, extent+buffer] 内', () {
      final index = GeoJsonVtIndex.build([_bigBox(), _line(const [
        (0, -60),
        (0, 60),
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

    test('面占用的缓冲压到亚像素，避免半透明填充在瓦片边界双重混色', () {
      // 半透明填充在相邻瓦片的重叠带里会混两次 alpha（0.28 → 约 0.48），
      // 边缘现出规则网格。面的 buffer 因此与线分开，默认只留 4 tile units。
      final index = GeoJsonVtIndex.build([_bigBox()]);
      final tile = index.tile(1, 0, 0)!;
      final points = tile.features.single.geometry.expand((ring) => ring);
      for (final p in points) {
        expect(p.x, inInclusiveRange(-4.5, 4096 + 4.5));
        expect(p.y, inInclusiveRange(-4.5, 4096 + 4.5));
      }
    });

    test('线仍保留完整 buffer（圆头、虚线相位不被瓦片边界切断）', () {
      final index = GeoJsonVtIndex.build([_line(const [(10, -60), (10, 60)])]);
      // z1 的 x=0 瓦片覆盖 lng -180..0，这条线一路延伸到 lng 60，
      // 因此必然有顶点被裁在 extent + buffer 上（而不是 extent）。
      final tile = index.tile(1, 0, 0)!;
      final xs = tile.features.single.geometry.expand((run) => run).map((p) => p.x);
      expect(xs.any((x) => x > 4096), isTrue, reason: '线的几何应溢出瓦片右边界');
      expect(xs.every((x) => x <= 4096 + 64 + 0.5), isTrue);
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

    test('跨 180° 的面被切成两片，各留在世界自己那侧', () {
      // 178°E → 178°W，2° 宽的小面横跨日界线。按最短路径展开后 x ∈ [0.994, 1.006]，
      // 世界两侧各一份平移副本——绝不能变成横贯全球的一条带。
      final index = GeoJsonVtIndex.build([_polygon(const [
        (10, 178),
        (10, -178),
        (12, -178),
        (12, 178),
        (10, 178),
      ])]);

      final east = index.tile(1, 1, 0);
      final west = index.tile(1, 0, 0);
      expect(east, isNotNull, reason: '东侧（x→1）应有半片');
      expect(west, isNotNull, reason: '西侧（x→0）应有平移副本');

      final eastRing = east!.features.single.geometry.single;
      final westRing = west!.features.single.geometry.single;

      double span(List<Vec2> ring) =>
          ring.map((p) => p.x).reduce((a, b) => a > b ? a : b) -
          ring.map((p) => p.x).reduce((a, b) => a < b ? a : b);

      expect(span(eastRing), lessThan(4096 * 0.1), reason: '东侧那半片很窄');
      expect(span(westRing), lessThan(4096 * 0.1), reason: '西侧那半片很窄');
      expect(eastRing.map((p) => p.x).reduce((a, b) => a > b ? a : b),
          greaterThan(4096 * 0.9), reason: '东侧应贴着瓦片右边缘');
      expect(westRing.map((p) => p.x).reduce((a, b) => a < b ? a : b),
          lessThan(4096 * 0.1), reason: '西侧应贴着瓦片左边缘');
    });

    test('低 zoom 的整世界瓦片里，跨日界线的面只出现一次（左右各一片）', () {
      // 回归：曾经用「切片阶段发 ±1 平移副本」，z0 瓦片把整个世界连 buffer 一起
      // 罩住，本体和副本同时落进同一块瓦片 → 同一块地理区域被画两遍，且副本沿
      // 层级级联。现在改成投影阶段按世界边界切段，z0 应是**一个要素、两个环**。
      final index = GeoJsonVtIndex.build([_polygon(const [
        (10, 178),
        (10, -178),
        (12, -178),
        (12, 178),
        (10, 178),
      ])]);
      final world = index.tile(0, 0, 0)!;
      expect(world.features.length, 1, reason: '不能重复成两条要素');
      expect(world.features.single.geometry.length, 2, reason: '左右各一片');

      final xs = world.features.single.geometry
          .expand((ring) => ring)
          .map((p) => p.x)
          .toList();
      expect(xs.where((x) => x < 4096 * 0.1).isNotEmpty, isTrue);
      expect(xs.where((x) => x > 4096 * 0.9).isNotEmpty, isTrue);
    });

    test('跨 180° 的线同样被切开，不拉绕球长弦', () {
      final index = GeoJsonVtIndex.build([_line(const [
        (10, 178),
        (10, -178),
      ])]);

      final east = index.tile(1, 1, 0)!;
      final west = index.tile(1, 0, 0)!;
      for (final tile in [east, west]) {
        for (final part in tile.features.single.geometry) {
          final xs = part.map((p) => p.x).toList();
          final span =
              xs.reduce((a, b) => a > b ? a : b) - xs.reduce((a, b) => a < b ? a : b);
          expect(span, lessThan(4096 * 0.1),
              reason: '每片都应很短；横跨整块瓦片说明没切开');
        }
      }
    });

    test('不跨日界线的要素不会凭空多出平移副本', () {
      final index = GeoJsonVtIndex.build([_polygon(const [
        (-1, 99),
        (-1, 101),
        (1, 101),
        (1, 99),
        (-1, 99),
      ])]);
      // lng 100 → x ≈ 0.777，只落在 z1 的东侧瓦片（x=1）。
      expect(index.tile(1, 1, 0), isNotNull);
      expect(index.tile(1, 0, 0), isNull);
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
