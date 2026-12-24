/// Value-keyed selection reuse: the same camera must not re-run selection
/// when only tile-arrival state changed (the MVT layer's `_revision` path).
library;

import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart';
import 'package:test/test.dart';

CameraState _cam({
  double lat = 54,
  double lng = 81,
  double zoom = 4,
  double width = 900,
  double height = 700,
}) =>
    CameraState(
      center: LatLng(lat, lng),
      zoom: zoom,
      size: ViewportSize(width, height),
      minZoom: 0,
      maxZoom: 22,
    );

TileSelection _select(TileSelectionCache cache, CameraState camera,
        {GeoProjector projector = const OrthographicProjector(),
        int sourceMinZoom = 0,
        int sourceMaxZoom = 14,
        bool verify = false}) =>
    cache.select(
      projector: projector,
      camera: camera,
      desiredZ: 5,
      sourceMinZoom: sourceMinZoom,
      sourceMaxZoom: sourceMaxZoom,
      verify: verify,
    );

void main() {
  test('same values with a new CameraState instance is a hit', () {
    final cache = TileSelectionCache();
    final first = _select(cache, _cam());
    final second = _select(cache, _cam());

    expect(identical(first, second), isTrue);
    expect(cache.hits, 1);
    expect(cache.misses, 1);
  });

  test('camera values, projector and source range all invalidate', () {
    final cache = TileSelectionCache();
    final base = _select(cache, _cam());

    expect(_select(cache, _cam(zoom: 4.5)), isNot(same(base)));
    expect(_select(cache, _cam(lat: 55)), isNot(same(base)));
    expect(_select(cache, _cam(lng: 82)), isNot(same(base)));
    expect(_select(cache, _cam(width: 800)), isNot(same(base)));
    expect(
      _select(cache, _cam(), projector: const MercatorProjector()),
      isNot(same(base)),
    );
    expect(
      _select(cache, _cam(), sourceMaxZoom: 12),
      isNot(same(base)),
    );
    expect(_select(cache, _cam(), verify: true), isNot(same(base)));
    expect(cache.hits, 0);

    // Returning to the original values recomputes (only one entry is kept).
    expect(_select(cache, _cam()), isNot(same(base)));
  });

  test('clear drops the cached selection', () {
    final cache = TileSelectionCache();
    final first = _select(cache, _cam());
    cache.clear();
    expect(_select(cache, _cam()), isNot(same(first)));
  });
}
