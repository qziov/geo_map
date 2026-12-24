import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart';
import 'package:test/test.dart';

RegionSnapshot _snapshot({
  required GeoBounds bounds,
  required List<List<LatLng>> rings,
}) =>
    RegionSnapshot(
      key: 'route',
      revision: 1,
      enabled: true,
      bounds: bounds,
      rings: rings,
    );

void main() {
  group('RegionSnapshot', () {
    test('bounds-only region accepts any point inside its bounds', () {
      final region = RegionSnapshot(
        key: 'route',
        revision: 1,
        enabled: true,
        bounds: const GeoBounds(
          south: 20,
          west: 90,
          north: 40,
          east: 120,
        ),
      );
      expect(region.containsPoint(const LatLng(30, 105)), isTrue);
      expect(region.containsPoint(const LatLng(30, 130)), isFalse);
    });

    test('polygon ring filters points exactly', () {
      final region = _snapshot(
        bounds: const GeoBounds(
          south: 20,
          west: 90,
          north: 40,
          east: 120,
        ),
        rings: [
          [
            const LatLng(25, 95),
            const LatLng(25, 115),
            const LatLng(35, 115),
            const LatLng(35, 95),
            const LatLng(25, 95),
          ],
        ],
      );
      expect(region.containsPoint(const LatLng(30, 100)), isTrue);
      expect(region.containsPoint(const LatLng(30, 118)), isFalse);
    });

    test('ring crossing the antimeridian keeps both sides', () {
      final region = _snapshot(
        bounds: const GeoBounds(
          south: -10,
          west: 170,
          north: 10,
          east: -170,
        ),
        rings: [
          [
            const LatLng(-10, 170),
            const LatLng(-10, -170),
            const LatLng(10, -170),
            const LatLng(10, 170),
            const LatLng(-10, 170),
          ],
        ],
      );
      expect(region.containsPoint(const LatLng(0, 179)), isTrue);
      expect(region.containsPoint(const LatLng(0, -179)), isTrue);
      expect(region.containsPoint(const LatLng(0, 0)), isFalse);
    });

    test('geometry filter is conservative for lines and polygons', () {
      final region = _snapshot(
        bounds: const GeoBounds(
          south: 20,
          west: 90,
          north: 40,
          east: 120,
        ),
        rings: [
          [
            const LatLng(25, 95),
            const LatLng(25, 115),
            const LatLng(35, 115),
            const LatLng(35, 95),
            const LatLng(25, 95),
          ],
        ],
      );
      final inside = LineStringGeometry([
        const LatLng(30, 100),
        const LatLng(31, 101),
      ]);
      final outside = LineStringGeometry([
        const LatLng(-30, -100),
        const LatLng(-31, -101),
      ]);
      expect(region.intersectsGeometry(inside), isTrue);
      expect(region.intersectsGeometry(outside), isFalse);
    });
  });
}
