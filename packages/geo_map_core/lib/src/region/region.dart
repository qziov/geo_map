/// Pure-Dart geographic display region used by the map engine's region filters.
///
/// A [RegionSnapshot] is deliberately free of `dart:ui` objects so it can be
/// produced in an isolate and shared by every render layer. Screen-space clip
/// paths are derived from it on the UI thread by `geo_map`.
library;

import 'package:latlong2/latlong.dart';

import '../math/geo_geometry.dart' show GeoBounds;
import '../math/antimeridian.dart' show unwrapLongitudes;
import '../math/point_in_polygon.dart' show pointInPolygon;
import '../style/geojson.dart'
    show
        GeoJsonGeometry,
        LineStringGeometry,
        MultiLineStringGeometry,
        MultiPolygonGeometry,
        PointGeometry,
        PolygonGeometry;

/// Immutable runtime region state published by `RegionController`.
class RegionSnapshot {
  const RegionSnapshot({
    required this.key,
    required this.revision,
    required this.enabled,
    required this.bounds,
    this.rings = const <List<LatLng>>[],
  });

  final String key;
  final int revision;
  final bool enabled;

  /// Coarse geographic bounds. Always present, even without polygon rings.
  final GeoBounds bounds;

  /// Optional GeoJSON-style rings: first ring is the outer ring, the rest are
  /// holes. Longitudes may be unwrapped by the producer to keep ±180° intact.
  final List<List<LatLng>> rings;

  bool get hasPolygon => rings.isNotEmpty;

  /// Whether [other] overlaps this region (bbox stage).
  bool intersectsBounds(GeoBounds other) =>
      enabled && _boundsOverlap(bounds, other);

  /// Exact point test. Falls back to bbox containment when no rings exist.
  bool containsPoint(LatLng point) {
    if (!enabled) return false;
    if (!_latLngInBounds(bounds, point)) return false;
    if (!hasPolygon) return true;
    return pointInPolygon(rings, point);
  }

  /// Conservative geometry test used by both the painter and hit-testing.
  ///
  /// Points are tested exactly. Lines and polygons use bbox overlap so a
  /// weather polygon crossing the corridor is never dropped just because all
  /// of its vertices lie outside the corridor.
  bool intersectsGeometry(GeoJsonGeometry geometry) {
    if (!enabled) return false;
    final b = geometryBounds(geometry);
    if (b == null || !intersectsBounds(b)) return false;
    if (!hasPolygon) return true;
    final p = geometry is PointGeometry ? geometry.point : null;
    return p != null ? pointInPolygon(rings, p) : true;
  }

  bool sameAs(RegionSnapshot other) =>
      key == other.key &&
      enabled == other.enabled &&
      _boundsSame(bounds, other.bounds) &&
      _ringsSame(rings, other.rings);
}

/// Producer input. Heavy inputs can be normalised in an isolate before the
/// controller creates a [RegionSnapshot].
class RegionInput {
  const RegionInput({
    required this.bounds,
    this.rings = const <List<LatLng>>[],
  });

  final GeoBounds bounds;
  final List<List<LatLng>> rings;
}

/// Geographic bounding box of a GeoJSON geometry, or `null` when empty.
GeoBounds? geometryBounds(GeoJsonGeometry geometry) {
  var minLat = double.infinity;
  var maxLat = -double.infinity;
  var minLng = double.infinity;
  var maxLng = -double.infinity;

  void visit(LatLng p) {
    if (p.latitude < minLat) minLat = p.latitude;
    if (p.latitude > maxLat) maxLat = p.latitude;
    if (p.longitude < minLng) minLng = p.longitude;
    if (p.longitude > maxLng) maxLng = p.longitude;
  }

  switch (geometry) {
    case PointGeometry():
      visit(geometry.point);
    case LineStringGeometry():
      for (final p in geometry.points) {
        visit(p);
      }
    case PolygonGeometry():
      for (final ring in geometry.rings) {
        for (final p in ring) {
          visit(p);
        }
      }
    case MultiLineStringGeometry():
      for (final line in geometry.lines) {
        for (final p in line) {
          visit(p);
        }
      }
    case MultiPolygonGeometry():
      for (final polygon in geometry.polygons) {
        for (final ring in polygon) {
          for (final p in ring) {
            visit(p);
          }
        }
      }
  }

  if (!minLat.isFinite) return null;
  return GeoBounds(
    south: minLat,
    west: minLng,
    north: maxLat,
    east: maxLng,
  );
}

/// Normalise rings in a background isolate: unwrap longitudes so a ring
/// crossing ±180° stays continuous in screen space.
RegionInput prepareRegionInput(RegionInput input) {
  if (input.rings.isEmpty) return input;
  return RegionInput(
    bounds: input.bounds,
    rings: [
      for (final ring in input.rings)
        if (ring.length >= 3)
          [
            for (var i = 0; i < ring.length; i++)
              LatLng(ring[i].latitude, _unwrappedAt(ring, i)),
          ],
    ],
  );
}

double _unwrappedAt(List<LatLng> ring, int index) {
  final lons = unwrapLongitudes([for (final p in ring) p.longitude]);
  return lons[index];
}

bool _latLngInBounds(GeoBounds b, LatLng p) =>
    p.latitude >= b.south &&
    p.latitude <= b.north &&
    _boundsOverlap(
      b,
      GeoBounds(
        south: p.latitude,
        west: p.longitude,
        north: p.latitude,
        east: p.longitude,
      ),
    );

bool _boundsOverlap(GeoBounds a, GeoBounds b) {
  if (a.north < b.south || a.south > b.north) return false;
  for (final ar in _lonRanges(a.west, a.east)) {
    for (final br in _lonRanges(b.west, b.east)) {
      if (ar.$1 <= br.$2 && br.$1 <= ar.$2) return true;
    }
  }
  return false;
}

List<(double, double)> _lonRanges(double west, double east) {
  if (west <= east) {
    return [
      (west, east),
      (west - 360, east - 360),
      (west + 360, east + 360),
    ];
  }
  // A region crossing ±180° is the union of two intervals.
  return [
    (west, 180),
    (-180, east),
    (west - 360, 180 - 360),
    (-180 - 360, east - 360),
    (west + 360, 180 + 360),
    (-180 + 360, east + 360),
  ];
}

bool _boundsSame(GeoBounds a, GeoBounds b) =>
    a.south == b.south &&
    a.west == b.west &&
    a.north == b.north &&
    a.east == b.east;

bool _ringsSame(List<List<LatLng>> a, List<List<LatLng>> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].length != b[i].length) return false;
    for (var j = 0; j < a[i].length; j++) {
      if (a[i][j].latitude != b[i][j].latitude ||
          a[i][j].longitude != b[i][j].longitude) {
        return false;
      }
    }
  }
  return true;
}

/// Number of ring vertices above which callers should prefer
/// `prepareRegionInput` in an isolate.
const int kRegionIsolateVertexThreshold = 500;
