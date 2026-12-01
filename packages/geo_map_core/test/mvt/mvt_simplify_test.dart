/// LOD（P3）的抽稀与小要素丢弃。
///
/// 硬指标：
/// * 抽稀**保留首尾**、容差内的点被删、容差外的点被留；
/// * 闭合环抽稀后仍然闭合，且不会被抽成 <3 点；
/// * `buildMvtFillBucket` 的 `minArea` 真的能丢掉碎屑、留下大面。
library;

import 'package:geo_map_core/geo_map_core.dart';
import 'package:test/test.dart';

List<Vec2> _pts(List<(double, double)> xy) =>
    [for (final p in xy) Vec2(p.$1, p.$2)];

void main() {
  group('simplifyPolyline', () {
    test('容差内的凸起被删掉，首尾保留', () {
      final line = _pts([(0, 0), (0.5, 0.001), (1, 0)]);
      final out = simplifyPolyline(line, 0.01);
      expect(out.length, 2);
      expect(out.first.x, 0);
      expect(out.last.x, 1);
    });

    test('超出容差的凸起被保留', () {
      final line = _pts([(0, 0), (0.5, 0.1), (1, 0)]);
      final out = simplifyPolyline(line, 0.01);
      expect(out.length, 3);
    });

    test('tolerance <= 0 时原样返回', () {
      final line = _pts([(0, 0), (0.5, 0.0001), (1, 0)]);
      expect(identical(simplifyPolyline(line, 0), line), isTrue);
    });
  });

  group('simplifyRing', () {
    test('保留闭合性且不塌缩', () {
      final ring = _pts([
        (0, 0), (1, 0), (1, 1), (0, 1), (0, 0), //
      ]);
      final out = simplifyRing(ring, 0.01);
      expect(out.length, greaterThanOrEqualTo(4));
      expect(out.first.x, out.last.x);
      expect(out.first.y, out.last.y);
      expect(signedRingArea(out).abs(), closeTo(1, 1e-9));
    });

    test('容差大于环尺寸时也不返回退化环', () {
      final ring = _pts([
        (0, 0), (0.01, 0), (0.01, 0.01), (0, 0.01), (0, 0), //
      ]);
      final out = simplifyRing(ring, 10);
      expect(out.length, greaterThanOrEqualTo(3));
    });
  });

  group('ringIsTiny / polylineLength', () {
    test('面积阈值', () {
      final small = _pts([(0, 0), (0.001, 0), (0.001, 0.001), (0, 0.001), (0, 0)]);
      final big = _pts([(0, 0), (0.5, 0), (0.5, 0.5), (0, 0.5), (0, 0)]);
      expect(ringIsTiny(small, 1e-5), isTrue);
      expect(ringIsTiny(big, 1e-5), isFalse);
      expect(ringIsTiny(small, 0), isFalse); // 关掉阈值
    });

    test('长度', () {
      expect(polylineLength(_pts([(0, 0), (0.3, 0.4)])), closeTo(0.5, 1e-12));
    });
  });

  group('buildMvtFillBucket 的 LOD', () {
    MvtLayer layerWith(List<List<Vec2>> polygons) => MvtLayer(
          name: 'land',
          extent: 4096,
          version: 2,
          features: [
            for (final polygon in polygons)
              MvtFeature(
                type: MvtGeomType.polygon,
                properties: const {},
                geometry: [polygon],
              ),
          ],
        );

    // extent = 4096，所以 1 tile 单位 = 4096。
    final big = _pts([(0, 0), (2048, 0), (2048, 2048), (0, 2048), (0, 0)]);
    final sliver = _pts([(10, 10), (20, 10), (20, 20), (10, 20), (10, 10)]);

    test('minArea 丢掉碎屑、留下大面', () {
      final bucket = buildMvtFillBucket(
        layerWith([big, sliver]),
        minArea: 1e-5,
      );
      // sliver 边长 10/4096 ≈ 0.00244 tile，面积 ≈ 6e-6 < 1e-5 → 被丢；
      // big 边长 0.5 tile，面积 0.25 → 保留。
      expect(bucket.length, 1);
    });

    test('minArea = 0 时两块都留', () {
      final bucket = buildMvtFillBucket(layerWith([big, sliver]), minArea: 0);
      expect(bucket.length, 2);
    });

    test('simplifyTolerance 生效但环仍闭合', () {
      final bucket = buildMvtFillBucket(
        layerWith([big]),
        simplifyTolerance: 0.01,
      );
      expect(bucket.length, 1);
      final ring = bucket.first.rings.first;
      expect(ring.length, greaterThanOrEqualTo(4));
      expect(ring.first.x, ring.last.x);
    });
  });
}
