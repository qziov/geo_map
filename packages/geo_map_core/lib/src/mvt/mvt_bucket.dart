/// Bucket geometry: turns decoded MVT features into render-ready shapes.
///
/// Two deliberate simplifications vs. maplibre-native, both driven by geo_map
/// rendering with Flutter `Canvas` instead of WebGL:
///
/// * **Fill** — native triangulates every polygon with earcut and writes a
///   vertex buffer (`fill_bucket.cpp`); Canvas fills subpaths directly, so we
///   only need the rings grouped into outer + holes. `classifyMvtPolygonRings`
///   provides that grouping and `PathFillType.evenOdd` handles the holes.
/// * **Line** — native bakes miter/bevel/round joins and caps into an extruded
///   vertex buffer (`line_bucket.cpp`); Canvas `stroke` does joins and caps for
///   free, so we only need the polylines.
///
/// Coordinates are normalized to the tile's `[0,1]` square here. The renderer
/// keeps tile geometry in unit space so the same bucket works for 2D and 3D,
/// where a tile is an arbitrary screen quad rather than an axis-aligned box.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:latlong2/latlong.dart';

import '../camera/camera_state.dart';
import '../math/geo_geometry.dart';
import '../math/geodesy.dart' show Vec3;
import '../projection/geo_projector.dart';
import 'mvt.dart';
import 'mvt_clip.dart';
import 'mvt_simplify.dart';
import 'mvt_subdivide.dart';

/// A fill-ready polygon: `rings.first` is the outer ring, the rest are holes.
///
/// Winding is normalized: the outer ring keeps its own orientation and every
/// hole is wound the opposite way. That lets a renderer merge many polygons
/// into one `Path` and fill with `PathFillType.nonZero` without adjacent
/// polygons eating each other (even-odd would XOR overlaps).
class MvtFillPolygon {
  const MvtFillPolygon(this.rings, {this.properties = const {}});

  final List<List<Vec2>> rings;

  /// The source feature's properties, for data-driven paint evaluation.
  final Map<String, Object?> properties;
}

/// A stroke-ready polyline.
class MvtPolyline {
  const MvtPolyline(this.points, {this.properties = const {}, this.unitXYZ});

  final List<Vec2> points;

  /// 预计算的单位球面坐标，`[x0,y0,z0, x1,y1,z1, ...]`，与 [points] 等长。
  ///
  /// 球面投影每帧都要把瓦片坐标反算成经纬度（`atan/exp`）再转球面
  /// （`sin/cos`）；这些量与相机无关，所以在解码 isolate 里算一次。
  /// 渲染时只做三次点积，省掉每点两组三角函数。
  ///
  /// 平铺（Mercator）模式用 affine 映射，用不上这份数据；但解码时不知道
  /// 投影模式，统一预计算，代价是每点 12 字节。`null` = 未预计算（旧数据
  /// 或调用方没传瓦片坐标），渲染时回退到逐点反算。
  final Float32List? unitXYZ;

  /// The source feature's properties, for data-driven paint evaluation.
  final Map<String, Object?> properties;
}

/// Converts a ring from layer extent units to the `[0,1]` tile square.
List<Vec2> normalizeMvtRing(List<Vec2> ring, double extent) {
  if (extent == 0) return const [];
  return [for (final p in ring) Vec2(p.x / extent, p.y / extent)];
}

/// Builds fill polygons for every feature in [layer].
///
/// Faithful to MapLibre: rings are classified regardless of the feature's
/// declared type, so a `fill` layer pointed at a line source-layer yields
/// degenerate polygons rather than silently dropping them. Callers pick the
/// right source-layer.
///
/// [granularity] pre-splits the rings on a tile-space grid for the globe
/// projector (see `subdivideTilePolyline`); 1 leaves the geometry untouched.
/// [simplifyTolerance] 与 [minArea] 是 LOD 的两个旋钮（单位都是 tile 空间的
/// `[0,1]`，见 `mvt_simplify.dart`）：
///
/// * [simplifyTolerance] —— Douglas-Peucker 容差，去掉亚像素级的拐点；
/// * [minArea] —— 外环面积小于它的多边形**整块丢弃**。
///
/// 设备实测（z3 的世界国界）：`land` 层一个瓦片 1754 个多边形里有 1712 个
/// 面积 < 1.5px²（97%），`countries` 层 490 里有 377 个（77%）。这些碎屑每个
/// 都要走一遍颜色求解 + 投影 + 三角化，丢弃它们比抽稀顶点收益大得多——所以
/// [minArea] 才是 P3 的主力，抽稀只是顺手。
List<MvtFillPolygon> buildMvtFillBucket(
  MvtLayer layer, {
  int granularity = 1,
  double simplifyTolerance = 0,
  double minArea = 0,
}) {
  final extent = layer.extent.toDouble();
  final out = <MvtFillPolygon>[];
  for (final feature in layer.features) {
    for (final polygon in classifyMvtPolygonRings(feature.geometry)) {
      final normalized = _normalizeWinding(polygon);
      final rings = <List<Vec2>>[];
      var skip = false;
      for (var i = 0; i < normalized.length; i++) {
        // 抽稀放在细分**之后**：细分是为了让长边贴合球面，DP 只会去掉那些
        // 偏离小于容差的点，不会把该有的曲率抹平。
        var ring = subdivideTilePolyline(
          normalizeMvtRing(normalized[i], extent),
          granularity: granularity,
          closed: true,
        );
        if (simplifyTolerance > 0) {
          ring = simplifyRing(ring, simplifyTolerance);
        }
        if (i == 0) {
          if (ring.length < 3 || ringIsTiny(ring, minArea)) {
            skip = true;
            break;
          }
        } else if (ring.length < 3) {
          continue; // 退化的洞直接丢掉，不影响外环填充
        }
        rings.add(ring);
      }
      if (skip || rings.isEmpty) continue;
      out.add(MvtFillPolygon(rings, properties: feature.properties));
    }
  }
  return out;
}

/// Builds polylines for every ring in [layer] (>= 2 points).
///
/// [granularity] pre-splits each run on a tile-space grid for the globe
/// projector (see `subdivideTilePolyline`); 1 leaves the geometry untouched.
/// [minLength] 会丢弃总长小于它的折线（同样是 LOD 的一部分）。
List<MvtPolyline> buildMvtLineBucket(
  MvtLayer layer, {
  int granularity = 1,
  double simplifyTolerance = 0,
  double minLength = 0,
  int? tileZ,
  int? tileX,
  int? tileY,
}) {
  final extent = layer.extent.toDouble();
  final out = <MvtPolyline>[];
  for (final feature in layer.features) {
    // Only polygon rings carry synthetic tile-border edges (the encoder
    // clipped them). A real LineString may legitimately run along a border —
    // the International Date Line follows 180° — so its border segments must
    // be kept, otherwise the line breaks into diagonal fragments.
    final dropTileEdges = feature.type == MvtGeomType.polygon;
    for (final ring in feature.geometry) {
      for (final run in clipMvtPolylineToExtent(
        ring,
        extent,
        dropTileEdges: dropTileEdges,
      )) {
        var points = subdivideTilePolyline(
          normalizeMvtRing(run, extent),
          granularity: granularity,
        );
        if (simplifyTolerance > 0) {
          points = simplifyPolyline(points, simplifyTolerance);
        }
        if (points.length < 2) continue;
        if (minLength > 0 && polylineLength(points) < minLength) continue;
        out.add(MvtPolyline(
          points,
          properties: feature.properties,
          unitXYZ: _unitXYZ(points, tileZ, tileX, tileY),
        ));
      }
    }
  }
  return out;
}

/// 把一个瓦片内的折线点预算成单位球坐标；缺瓦片坐标时返回 `null`。
///
/// 必须在 `subdivide` / `simplify` **之后**调用：那两步会改点数，提前算会
/// 与最终 `points` 错位。`extent: 1` 与渲染侧 `_latLng` 的调用完全一致。
Float32List? _unitXYZ(List<Vec2> points, int? z, int? x, int? y) {
  if (z == null || x == null || y == null) return null;
  final out = Float32List(points.length * 3);
  for (var i = 0; i < points.length; i++) {
    final geo = mvtTilePointToLatLng(
      points[i],
      z: z,
      tileX: x,
      tileY: y,
      extent: 1,
    );
    final unit = Vec3.of(geo);
    out[i * 3] = unit.x;
    out[i * 3 + 1] = unit.y;
    out[i * 3 + 2] = unit.z;
  }
  return out;
}

/// Outer ring keeps its orientation; holes are reversed to the opposite one.
List<List<Vec2>> _normalizeWinding(List<List<Vec2>> polygon) {
  if (polygon.isEmpty) return polygon;
  final outerSign = mvtRingSignedArea(polygon.first) < 0 ? -1 : 1;
  final out = <List<Vec2>>[polygon.first];
  for (var i = 1; i < polygon.length; i++) {
    final ring = polygon[i];
    final sign = mvtRingSignedArea(ring) < 0 ? -1 : 1;
    out.add(sign == outerSign ? ring.reversed.toList(growable: false) : ring);
  }
  return out;
}

/// Maps a tile-space point (in `extent` units) to geographic coordinates.
///
/// Direct port of maplibre-native `convertGeometry`
/// (`geometry_tile_data.cpp:129-140`):
///   size = EXTENT * 2^z ; x0 = EXTENT * tileX ; y0 = EXTENT * tileY
///   lon  = (px + x0) * 360 / size - 180
///   y2   = 180 - (py + y0) * 360 / size
///   lat  = atan(exp(y2 * pi / 180)) * 360 / pi - 90
///
/// The formula is scale-invariant in `extent`, so passing the layer's own
/// extent (4096 by default) gives the same result as native's normalized 8192.
LatLng mvtTilePointToLatLng(
  Vec2 point, {
  required int z,
  required int tileX,
  required int tileY,
  required double extent,
}) {
  final size = extent * (1 << z);
  final x0 = extent * tileX;
  final y0 = extent * tileY;
  final lon = (point.x + x0) * 360.0 / size - 180.0;
  final y2 = 180.0 - (point.y + y0) * 360.0 / size;
  final lat = math.atan(math.exp(y2 * math.pi / 180.0)) * 360.0 / math.pi - 90.0;
  return LatLng(lat, lon);
}

/// Screen-space affine map for one tile, used by the flat (Mercator) renderer.
///
/// Web Mercator is linear in tile space, so a tile's `[0,1]` square maps to a
/// parallelogram on screen. Keeping the three corner vectors avoids a
/// projection (and trig) call per vertex; because the basis comes from the
/// projected corners it also handles camera rotation.
class TileAffine {
  const TileAffine({
    required this.origin,
    required this.ux,
    required this.uy,
    required this.vx,
    required this.vy,
  });

  /// Screen position of the tile's top-left corner (tile space 0,0).
  final Vec2 origin;
  final double ux;
  final double uy;
  final double vx;
  final double vy;

  Vec2 map(Vec2 point) => Vec2(
        origin.x + point.x * ux + point.y * vx,
        origin.y + point.x * uy + point.y * vy,
      );

  /// Basis for an axis-aligned tile: [spanPx] to the east and to the south.
  factory TileAffine.fromOrigin(Vec2 origin, double spanPx) => TileAffine(
        origin: origin,
        ux: spanPx,
        uy: 0,
        vx: 0,
        vy: spanPx,
      );
}

/// Builds the flat affine map for tile ([z], [x], [y]).
///
/// Only the north-west corner goes through [GeoProjector.project]. The east and
/// south edges are the **constant** on-screen span `worldSize / 2^z` (Mercator
/// tiles are square in world-t space).
///
/// Projecting the other corners independently is what used to break at the
/// antimeridian: `project` wraps longitude relative to the camera, so a tile
/// whose NW corner lands at +170° and NE at −170° produced a basis a whole
/// world wide and stretched the tile across the screen. A constant span cannot
/// cross the seam.
///
/// Returns `null` when the origin does not project (only possible on a
/// non-affine projector; Mercator always succeeds).
TileAffine? tileAffine(
  GeoProjector projector,
  CameraState camera, {
  required int z,
  required int x,
  required int y,
}) {
  final nw = projector.project(
    mvtTilePointToLatLng(
      const Vec2(0, 0),
      z: z,
      tileX: x,
      tileY: y,
      extent: 1,
    ),
    camera,
  );
  if (nw == null) return null;
  return TileAffine.fromOrigin(nw, camera.worldSize / (1 << z));
}
