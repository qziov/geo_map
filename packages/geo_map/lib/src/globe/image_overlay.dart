/// Shared image-overlay rendering for `GlobeImageLayer` and the style-layer
/// renderers (`StyleVectorLayer` / `MvtVectorLayer`).
///
/// The 2D fast path draws an axis-aligned `drawImageRect` quad; the 3D path
/// tessellates the geographic bounds and projects every vertex onto the
/// orthographic sphere. Keeping both here means the widget and the style
/// raster layer paint exactly the same pixels.
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:geo_map_core/geo_map_core.dart' show visibleWorldCopies;
import 'package:latlong2/latlong.dart';

import '../camera/projection_mode.dart' show isFlatProjection;
import '../vendor/flutter_map_camera/flat_projection_delegate.dart'
    show FlatProjectionDelegate;
import '../diagnostics/perf_metrics.dart' show PerfMetrics;
import '../diagnostics/resource_ledger.dart';
import '../vendor/flutter_map_camera/flutter_map_camera.dart'
    show LatLngBounds, MapCamera;

/// Runtime image data behind a `raster` style layer.
///
/// Style documents are pure Dart / JSON-like, so they only carry a source id;
/// the actual `ui.Image` lives in `GeoStyleController`'s image registry and is
/// looked up by `layer.source` at paint time.
class ImageSource {
  const ImageSource({
    required this.image,
    required this.bounds,
    this.subdivisions = 24,
  });

  final ui.Image image;

  /// Geographic coverage: south-west / north-east corners.
  final LatLngBounds bounds;

  /// Mesh resolution for the 3D spherical path.
  final int subdivisions;
}

const double _eps = 0.01;
const double _cutoff = -0.12;

/// Draws [image] over [bounds] on [canvas], in the current style-layer order.
void paintImageOverlay(
  ui.Canvas canvas,
  ui.Size size, {
  required MapCamera camera,
  required ui.Image image,
  required LatLngBounds bounds,
  required double opacity,
  required bool mercatorSampling,
  required int subdivisions,
  double brightnessMin = 0,
  double brightnessMax = 1,
  double contrast = 0,
  double saturation = 0,
  // `ui.Vertices` / `ui.ImageShader` 都是 native 资源，Dart GC 看不见。
  // 调用方如果处在一帧的绘制阶段，应传这两个回调把它们推到帧末统一释放
  // （帧提交之前 dispose 有野指针风险）。不传则立即释放——至少不漏。
  void Function(ui.Vertices)? deferVertices,
  void Function(ui.ImageShader)? deferShader,
  ui.Path? regionClip,
}) {
  if (size.isEmpty) return;

  final colorFilter = _rasterColorFilter(
    brightnessMin: brightnessMin,
    brightnessMax: brightnessMax,
    contrast: contrast,
    saturation: saturation,
  );

  final flat = isFlatProjection(camera.projectionDelegate);
  final lat0 = camera.center.latitude * math.pi / 180;
  final lng0 = camera.center.longitude * math.pi / 180;
  final radius = 256 * math.pow(2, camera.zoom) / (2 * math.pi);
  if (!flat && radius <= 0) return;

  // Plane + Mercator-rendered image: the bounds corners project to an
  // axis-aligned rect, so an affine blit is exact. Use `project()` (not
  // `projectClamped`): the latter unwraps longitudes and collapses a
  // global -180..180 rect to zero width.
  //
  // World copies: `camera.project()` never wraps longitude, so a single blit
  // paints only the copy nearest the camera. Bottom layers (raster tiles via
  // `AffineGeometry.worldCopies`, vectors via `visibleWorldCopies`) repeat on
  // the flat map; images must do the same or a global overlay disappears once
  // the camera pans past the seam. Derive the visible copy range from the
  // projected screen rect, mirroring MapLibre's `renderWorldCopies`.
  if (flat && mercatorSampling) {
    final tl = camera.project(LatLng(bounds.north, bounds.west));
    final br = camera.project(LatLng(bounds.south, bounds.east));
    final dst = ui.Rect.fromPoints(
      ui.Offset(tl.x, tl.y),
      ui.Offset(br.x, br.y),
    );
    final src = ui.Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    final paint = ui.Paint()
      ..filterQuality = ui.FilterQuality.medium
      ..colorFilter = colorFilter
      ..color = ui.Color.fromRGBO(255, 255, 255, opacity);

    final delegate = camera.projectionDelegate;
    final double worldSize = delegate is FlatProjectionDelegate
        ? delegate.worldSize
        : 256 * math.pow(2, camera.zoom) as double;
    final (k0, k1) = visibleWorldCopies(
      baseX: dst.left,
      spanPx: dst.width,
      worldSize: worldSize,
      viewportWidth: size.width,
    );
    if (regionClip != null) {
      canvas.save();
      canvas.clipPath(regionClip);
    }
    for (var k = k0; k <= k1; k++) {
      canvas.drawImageRect(
        image,
        src,
        dst.translate(k * worldSize, 0),
        paint,
      );
    }
    if (regionClip != null) canvas.restore();
    return;
  }

  final center = ui.Offset(size.width / 2, size.height / 2);
  final n = subdivisions.clamp(4, 256);
  final vertexCount = (n + 1) * (n + 1);
  final positions = Float32List(vertexCount * 2);
  final uvs = Float32List(vertexCount * 2);
  final depths = Float32List(vertexCount);

  final west = bounds.west;
  final east = bounds.east;
  final north = bounds.north;
  final south = bounds.south;
  final imageWidth = image.width.toDouble();
  final imageHeight = image.height.toDouble();

  final double northMerc;
  final double mercSpan;
  if (mercatorSampling) {
    northMerc = _mercY(north);
    final southMerc = _mercY(south);
    mercSpan = southMerc - northMerc;
  } else {
    northMerc = 0;
    mercSpan = 0;
  }

  var allFront = true;
  var anyFront = false;

  // Flat non-Mercator meshes still repeat on visible world copies. The mesh
  // itself is projected once; draw copies are translated by worldSize.
  var flatWorldSize = 0.0;
  var flatK0 = 0;
  var flatK1 = 0;
  if (flat) {
    final delegate = camera.projectionDelegate;
    flatWorldSize = delegate is FlatProjectionDelegate
        ? delegate.worldSize
        : (256 * math.pow(2, camera.zoom)).toDouble();
    final tl = camera.project(LatLng(north, west));
    final br = camera.project(LatLng(south, east));
    final (k0, k1) = visibleWorldCopies(
      baseX: tl.x,
      spanPx: (br.x - tl.x).abs(),
      worldSize: flatWorldSize,
      viewportWidth: size.width,
    );
    flatK0 = k0;
    flatK1 = k1;
  }

  for (var j = 0; j <= n; j++) {
    final fy = j / n;
    final lat = mercatorSampling
        ? _inverseMercY(northMerc + mercSpan * fy)
        : north + (south - north) * fy;
    for (var i = 0; i <= n; i++) {
      final fx = i / n;
      final lng = west + (east - west) * fx;
      final index = j * (n + 1) + i;

      if (flat) {
        // 2D + non-Mercator image (Plate-Carrée radar / satellite): keep the
        // image's linear-latitude sampling but project every vertex with the
        // flat projector. Falling through to `_view` would render it with the
        // orthographic globe projection even though the camera is 2D.
        final p = camera.project(LatLng(lat, lng));
        positions[index * 2] = p.x;
        positions[index * 2 + 1] = p.y;
        depths[index] = 1;
        anyFront = true;
      } else {
        final v =
            _view(lng * math.pi / 180, lat * math.pi / 180, lat0, lng0);
        depths[index] = v.$3;
        var vx = v.$1;
        var vy = v.$2;
        if (v.$3 <= _eps) {
          allFront = false;
          final len = math.sqrt(vx * vx + vy * vy);
          if (len < 1e-6) {
            vx = 0;
            vy = 0;
          } else {
            vx /= len;
            vy /= len;
          }
        } else {
          anyFront = true;
        }
        positions[index * 2] = center.dx + vx * radius;
        positions[index * 2 + 1] = center.dy - vy * radius;
      }
      uvs[index * 2] = fx * imageWidth;
      uvs[index * 2 + 1] = fy * imageHeight;
    }
  }

  if (!anyFront) return;

  final indices = allFront ? _staticIndices(n) : _culledIndices(n, depths);
  final vertices = ui.Vertices.raw(
    ui.VertexMode.triangles,
    positions,
    textureCoordinates: uvs,
    indices: indices,
  );
  PerfMetrics.recordVerticesCreate();
  ResourceLedger.created(ResourceKind.vertices, 'image_overlay.paint');

  final shader = ui.ImageShader(
    image,
    ui.TileMode.clamp,
    ui.TileMode.clamp,
    _identity(),
    filterQuality: ui.FilterQuality.medium,
  );
  PerfMetrics.recordShaderCreate();
  ResourceLedger.created(ResourceKind.imageShader, 'image_overlay.paint');
  final paint = ui.Paint()
    ..isAntiAlias = true
    ..color = ui.Color.fromRGBO(255, 255, 255, opacity)
    ..colorFilter = colorFilter
    ..shader = shader;

  canvas.save();
  if (flat) {
    // Flat mesh positions are already in viewport coordinates; just keep the
    // canvas bounded (plus optional region clip) instead of the globe disc.
    canvas.clipRect(ui.Offset.zero & size);
  } else {
    // `ui.Path` 没有 dispose()：native 内存只能等 GC finalizer。
    // 只建一个 Path，既用于裁剪也用于账本观测（不要重复分配）。
    final clipPath = ui.Path()
      ..addOval(ui.Rect.fromCircle(center: center, radius: radius));
    ResourceLedger.created(
      ResourceKind.path,
      'image_overlay.clipCircle',
      clipPath,
    );
    canvas.clipPath(clipPath);
  }
  if (regionClip != null) canvas.clipPath(regionClip);
  if (flat) {
    for (var k = flatK0; k <= flatK1; k++) {
      canvas.save();
      if (k != 0) canvas.translate(k * flatWorldSize, 0);
      canvas.drawVertices(vertices, ui.BlendMode.srcOver, paint);
      canvas.restore();
    }
  } else {
    canvas.drawVertices(vertices, ui.BlendMode.srcOver, paint);
  }
  canvas.restore();

  if (deferVertices != null) {
    deferVertices(vertices);
  } else {
    vertices.dispose();
    PerfMetrics.recordVerticesDispose();
    ResourceLedger.released(ResourceKind.vertices, 'image_overlay.paint');
  }
  // shader 持有图片快照（native），同样必须显式释放——这一处以前每帧漏一个。
  if (deferShader != null) {
    deferShader(shader);
  } else {
    shader.dispose();
    PerfMetrics.recordShaderDispose();
    ResourceLedger.released(ResourceKind.imageShader, 'image_overlay.paint');
  }
}

(double, double, double) _view(
  double lng,
  double lat,
  double lat0,
  double lng0,
) {
  final dLng = lng - lng0;
  final cosLat = math.cos(lat);
  return (
    cosLat * math.sin(dLng),
    math.cos(lat0) * math.sin(lat) - math.sin(lat0) * cosLat * math.cos(dLng),
    math.sin(lat0) * math.sin(lat) + math.cos(lat0) * cosLat * math.cos(dLng),
  );
}

final Map<int, Uint16List> _indexCache = <int, Uint16List>{};

Uint16List _staticIndices(int n) => _indexCache.putIfAbsent(n, () {
      final out = <int>[];
      for (var j = 0; j < n; j++) {
        for (var i = 0; i < n; i++) {
          final i00 = j * (n + 1) + i;
          final i10 = i00 + 1;
          final i01 = i00 + n + 1;
          final i11 = i01 + 1;
          out.addAll([i00, i10, i11, i00, i11, i01]);
        }
      }
      return Uint16List.fromList(out);
    });

Uint16List _culledIndices(int n, Float32List depths) {
  final out = <int>[];
  for (var j = 0; j < n; j++) {
    for (var i = 0; i < n; i++) {
      final i00 = j * (n + 1) + i;
      final i10 = i00 + 1;
      final i01 = i00 + n + 1;
      final i11 = i01 + 1;

      final z00 = depths[i00];
      final z10 = depths[i10];
      final z01 = depths[i01];
      final z11 = depths[i11];

      if (z00 <= _eps && z10 <= _eps && z01 <= _eps && z11 <= _eps) continue;
      if (z00 < _cutoff || z10 < _cutoff || z01 < _cutoff || z11 < _cutoff) {
        continue;
      }
      out.addAll([i00, i10, i11, i00, i11, i01]);
    }
  }
  return Uint16List.fromList(out);
}

Float64List _identity() {
  final m = Float64List(16);
  m[0] = 1;
  m[5] = 1;
  m[10] = 1;
  m[15] = 1;
  return m;
}

double _mercY(double latDeg) {
  final latRad = latDeg * math.pi / 180;
  return math.log(math.tan(math.pi / 4 + latRad / 2));
}

double _inverseMercY(double mercY) {
  final latRad = 2 * math.atan(math.exp(mercY)) - math.pi / 2;
  return latRad * 180 / math.pi;
}

/// 把 raster 的亮度 / 对比度 / 饱和度合成一个 4×5 颜色矩阵。
///
/// 与 MapLibre 的顺序一致：先亮度重映射，再对比度，最后饱和度。
/// 三步都是线性变换，因此可以合并成一个 [ui.ColorFilter.matrix]：
/// `out = Msat * ((color * (max-min) + min) * (1+contrast) - 0.5*contrast)`。
/// 返回 null 表示全部为默认值，调用方无需设置 colorFilter。
ui.ColorFilter? _rasterColorFilter({
  required double brightnessMin,
  required double brightnessMax,
  required double contrast,
  required double saturation,
}) {
  if (brightnessMin == 0 &&
      brightnessMax == 1 &&
      contrast == 0 &&
      saturation == 0) {
    return null;
  }

  final bMin = brightnessMin.clamp(0.0, 1.0);
  final bMax = brightnessMax.clamp(0.0, 1.0);
  final c = contrast.clamp(-1.0, 1.0);
  final sat = 1 + saturation.clamp(-1.0, 1.0);

  // 亮度 × 对比度：color * scale + offset（color 归一化到 0..1）。
  final scale = (bMax - bMin) * (1 + c);
  final offset = bMin * (1 + c) - 0.5 * c;

  const lr = 0.2126;
  const lg = 0.7152;
  const lb = 0.0722;
  final invSat = 1 - sat;
  // 饱和度矩阵（每行和为 1），先作用在亮度/对比度之后。
  final sr = <double>[lr * invSat + sat, lg * invSat, lb * invSat];
  final sg = <double>[lr * invSat, lg * invSat + sat, lb * invSat];
  final sb = <double>[lr * invSat, lg * invSat, lb * invSat + sat];

  List<double> row(List<double> m) => <double>[
        scale * m[0],
        scale * m[1],
        scale * m[2],
        0,
        // 颜色矩阵的平移列是未归一化的 0..255。
        255 * offset,
      ];

  // `ui.ColorFilter` 没有 dispose()：native 内存只能等 GC finalizer。
  ResourceLedger.created(ResourceKind.colorFilter, 'image_overlay.colorFilter');
  return ui.ColorFilter.matrix(<double>[
    ...row(sr),
    ...row(sg),
    ...row(sb),
    0, 0, 0, 1, 0,
  ]);
}
