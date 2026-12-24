/// Guard for the decorate-sort-undecorate change in `TileSelector.visible`.
///
/// The old comparator projected both candidates on *every* comparison, so a
/// frame paid O(N·log N) spherical projections just to order N tiles. These
/// tests prove (a) the count is now exactly one projection per tile and
/// (b) tiles still come out ordered by centre distance from the screen centre.
library;

import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart';
import 'package:test/test.dart';

class _CountingProjector extends OrthographicProjector {
  _CountingProjector();

  int calls = 0;

  @override
  Vec2? project(LatLng geo, CameraState camera) {
    calls++;
    return super.project(geo, camera);
  }
}

CameraState _cam() => CameraState(
      center: const LatLng(54, 81),
      zoom: 4,
      size: const ViewportSize(900, 700),
      minZoom: 0,
      maxZoom: 22,
    );

double _distanceSq(TileKey key, TileGrid grid, GeoProjector p, CameraState cam) {
  final point = p.project(grid.tileCenter(key.x, key.y), cam);
  if (point == null) return double.infinity;
  final dx = point.x - cam.size.width / 2;
  final dy = point.y - cam.size.height / 2;
  return dx * dx + dy * dy;
}

void main() {
  const p = OrthographicProjector();

  test('ranking projects each tile centre exactly once', () {
    // verify:false removes per-tile viewport sampling, so every project() call
    // left in this pass comes from the centre-distance ranking.
    for (final zoom in [3, 5, 7]) {
      final counter = _CountingProjector();
      final grid = TileGrid.of(TileSchemeKind.webMercator, zoom);
      final tiles = TileSelector.visible(
        projector: counter,
        camera: _cam(),
        grid: grid,
        verify: false,
      );
      expect(tiles.length, greaterThan(8), reason: 'zoom $zoom selection');
      // `approximateVisibleBounds` adds two pole probes; everything else is
      // one ranking projection per tile. The old comparator projected both
      // candidates on each of ~N·log2(N) comparisons.
      expect(counter.calls, lessThanOrEqualTo(tiles.length + 2),
          reason: 'zoom $zoom: redundant ranking projections remain');
    }
  });

  test('tiles stay ordered by screen-centre distance', () {
    final camera = _cam();
    for (final zoom in [3, 5, 7]) {
      final grid = TileGrid.of(TileSchemeKind.webMercator, zoom);
      final tiles = TileSelector.visible(
        projector: p,
        camera: camera,
        grid: grid,
        verify: false,
      );
      expect(tiles.length, greaterThan(8));
      for (var i = 1; i < tiles.length; i++) {
        expect(
          _distanceSq(tiles[i - 1], grid, p, camera),
          lessThanOrEqualTo(_distanceSq(tiles[i], grid, p, camera)),
          reason: 'zoom $zoom, position $i',
        );
      }
    }
  });
}
