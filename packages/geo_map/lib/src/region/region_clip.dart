/// Derives a screen-space `ui.Path` from a geographic [RegionSnapshot].
///
/// The snapshot itself stays pure Dart (isolate-friendly). This cache is the
/// UI-thread half: flat maps project rings and repeat them over visible world
/// copies; globe maps use the existing horizon clip so a corridor crossing the
/// limb is sealed along the silhouette instead of chorded through the sphere.
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show Offset;
import 'package:geo_map_core/geo_map_core.dart'
    show
        CameraState,
        RegionSnapshot,
        ViewportSize,
        clipRingToHorizon,
        densifyGreatCircle,
        unwrapLongitudes,
        visibleWorldCopies;
import 'package:latlong2/latlong.dart';

import '../camera/projection_mode.dart' show isFlatProjection;
import '../vendor/flutter_map_camera/flat_projection_delegate.dart'
    show FlatProjectionDelegate;
import '../vendor/flutter_map_camera/flutter_map_camera.dart' show MapCamera;

typedef _ClipKey = ({
  int revision,
  bool enabled,
  bool flat,
  MapCamera camera,
  double width,
  double height,
});

/// Caches one clip path per `region + camera + viewport` combination.
///
/// When [pathFor] receives an `owner` (the per-key `ValueNotifier`), the cache
/// is shared across every painter bound to that notifier via an [Expando], so
/// ten weather layers referencing the same region project the rings once.
class RegionClipCache {
  static final Expando<Map<_ClipKey, ui.Path>> _shared =
      Expando<Map<_ClipKey, ui.Path>>();

  ui.Path? _path;
  _ClipKey? _key;

  ui.Path? pathFor(
    RegionSnapshot? region,
    MapCamera camera,
    ui.Size size, {
    Object? owner,
  }) {
    if (region == null || !region.enabled || !region.hasPolygon) return null;
    if (size.isEmpty) return null;

    final flat = isFlatProjection(camera.projectionDelegate);
    final key = (
      revision: region.revision,
      enabled: region.enabled,
      flat: flat,
      camera: camera,
      width: size.width,
      height: size.height,
    );

    if (owner != null) {
      final cache = _shared[owner] ??= <_ClipKey, ui.Path>{};
      final cached = cache[key];
      if (cached != null) return cached;
      final path = flat
          ? _flatPath(region, camera, size)
          : _globePath(region, camera, size);
      cache[key] = path;
      while (cache.length > 4) {
        cache.remove(cache.keys.first);
      }
      return path;
    }

    if (_key == key && _path != null) return _path;

    final path = flat
        ? _flatPath(region, camera, size)
        : _globePath(region, camera, size);
    _key = key;
    _path = path;
    return path;
  }

  ui.Path _flatPath(RegionSnapshot region, MapCamera camera, ui.Size size) {
    final path = ui.Path()..fillType = ui.PathFillType.evenOdd;
    final worldSize = camera.projectionDelegate is FlatProjectionDelegate
        ? (camera.projectionDelegate as FlatProjectionDelegate).worldSize
        : (256 * math.pow(2, camera.zoom)).toDouble();

    final tl = camera.project(
      LatLng(region.bounds.north, region.bounds.west),
    );
    final br = camera.project(
      LatLng(region.bounds.south, region.bounds.east),
    );
    final (k0, k1) = visibleWorldCopies(
      baseX: tl.x,
      spanPx: (br.x - tl.x).abs(),
      worldSize: worldSize,
      viewportWidth: size.width,
    );

    for (final ring in region.rings) {
      if (ring.length < 3) continue;
      final lons = unwrapLongitudes([for (final p in ring) p.longitude]);
      final pts = <Offset>[];
      for (var i = 0; i < ring.length; i++) {
        final p = camera.project(LatLng(ring[i].latitude, lons[i]));
        pts.add(Offset(p.x, p.y));
      }
      for (var k = k0; k <= k1; k++) {
        _addClosed(path, [for (final p in pts) p.translate(k * worldSize, 0)]);
      }
    }
    return path;
  }

  ui.Path _globePath(RegionSnapshot region, MapCamera camera, ui.Size size) {
    final path = ui.Path()..fillType = ui.PathFillType.evenOdd;
    final state = CameraState(
      center: camera.center,
      zoom: camera.zoom,
      size: ViewportSize(size.width, size.height),
    );
    for (final ring in region.rings) {
      if (ring.length < 3) continue;
      final dense = densifyGreatCircle(ring, stepRad: 0.04, closed: true);
      final clipped = clipRingToHorizon(dense, state);
      if (clipped == null || clipped.isEmpty) continue;
      _addClosed(path, [for (final p in clipped.fill) Offset(p.x, p.y)]);
    }
    return path;
  }

  static void _addClosed(ui.Path path, List<Offset> pts) {
    if (pts.length < 3) return;
    path.moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      path.lineTo(pts[i].dx, pts[i].dy);
    }
    path.close();
  }
}
