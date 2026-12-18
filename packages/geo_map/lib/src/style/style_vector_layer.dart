/// A style-driven fill/line layer for the M1 subset.
///
/// Reads a [StyleSpec] + parsed GeoJSON features, evaluates each layer's
/// paint properties (constants or expressions) per feature, projects with the
/// **same** core [GeoProjector] the tile layer uses (so 2D and 3D share the
/// math), and draws with Canvas. It is intentionally a `children` overlay for
/// M1; M1.3/M1.4 move it to a first-class ordered layer stack.
///
/// **A layer only sees the features of its own `source`.** Use
/// [StyleVectorLayer.ofSources] for a multi-source style; the plain constructor
/// takes one feature list and applies it to every layer, which is only correct
/// when the style has a single source (or when the layers carry no `source`).
library;

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../camera/projection_mode.dart' show isFlatProjection;
import '../diagnostics/resource_ledger.dart';
import '../globe/image_overlay.dart' show ImageSource, paintImageOverlay;
import '../region/region_clip.dart' show RegionClipCache;
import '../region/region_policy.dart' show RegionFeatureTest, RegionPolicy;
import '../vendor/flutter_map_camera/flutter_map_camera.dart';
import 'sprite_atlas.dart';
import 'style_controller.dart';
import 'symbol_painter.dart';
import '../query/geo_feature_registry.dart';
import 'symbol_style.dart';

/// Feature 的地理包围盒（经度不 unwrap，保持原始 [-180,180]）。
///
/// 跨 180° 的要素原始经度会接近满圈（min≈-180、max≈180），相交测试时它的
/// 三个世界副本仍正确覆盖其真实张角，只是"永远不被经度剔除"——安全方向
/// （宁可不剔，不可错剔）。绝大多数非跨界要素不受影响。
typedef _GeoBBox = ({double minLat, double maxLat, double minLng, double maxLng});

/// 以 feature 对象为 key 缓存其地理 bbox。
///
/// `_StyleVectorPainter` 每帧重建，但 feature 身份稳定（registry 的
/// `sourcesView` / declarative 的 `features` 都不在相机移动时重建），所以
/// Expando 让 bbox 跨帧复用、跨 painter 实例共享，feature 被 GC 时条目自动
/// 消失，无需手动清理。
final _featureBBoxCache = Expando<_GeoBBox>();

_GeoBBox _geoBBoxOf(GeoJsonFeature feature) {
  final cached = _featureBBoxCache[feature];
  if (cached != null) return cached;

  var minLat = 90.0;
  var maxLat = -90.0;
  var minLng = 180.0;
  var maxLng = -180.0;
  void visit(LatLng p) {
    if (p.latitude < minLat) minLat = p.latitude;
    if (p.latitude > maxLat) maxLat = p.latitude;
    if (p.longitude < minLng) minLng = p.longitude;
    if (p.longitude > maxLng) maxLng = p.longitude;
  }

  final g = feature.geometry;
  if (g is PointGeometry) {
    visit(g.point);
  } else if (g is LineStringGeometry) {
    for (final p in g.points) visit(p);
  } else if (g is PolygonGeometry) {
    for (final ring in g.rings) {
      for (final p in ring) visit(p);
    }
  } else if (g is MultiLineStringGeometry) {
    for (final line in g.lines) {
      for (final p in line) visit(p);
    }
  } else if (g is MultiPolygonGeometry) {
    for (final poly in g.polygons) {
      for (final ring in poly) {
        for (final p in ring) visit(p);
      }
    }
  }

  final bbox = (
    minLat: minLat,
    maxLat: maxLat,
    minLng: minLng,
    maxLng: maxLng,
  );
  _featureBBoxCache[feature] = bbox;
  return bbox;
}

// —— 视锥剔除窗口测试 ------------------------------------------------------
//
// 窗口来自 [GeoProjector.approximateVisibleBounds]：`south`/`north` 是绝对
// 纬度，`west`/`east` 是**以相机中心为基准、未 wrap 的经度**（flat 模式下
// 跨 180° 时 east 可能 >180 / west 可能 < -180，globe 极点情形是 [-180,180]）。
// feature 的原始经纬度是绝对值 [-180,180]，所以经度侧必须做跨接缝的副本测试。

/// 绝对纬度与窗口纬度相交（纬度无 wrap，直接比）。
bool _insideCullLat(double lat, GeoBounds view) =>
    lat >= view.south && lat <= view.north;

/// 单个绝对经度是否落入 camera-relative 的 [view.west, view.east]。
///
/// 用"该经度的 3 个世界副本（±360）vs 窗口"规避 180° 接缝：窗口本身在相机
/// 附近、不跨接缝，把点的原始经度平移后逐个测，任一命中即视为可见。
bool _insideCullLng(double lng, GeoBounds view) {
  for (final shift in const [-360.0, 0.0, 360.0]) {
    final x = lng + shift;
    if (x >= view.west && x <= view.east) return true;
  }
  return false;
}

/// feature 的地理 bbox 是否与窗口相交。
///
/// 跨 180° 的要素原始经度接近满圈（min≈-180、max≈180），它的三个世界副本
/// 恒覆盖相机相对窗口，于是"永远不被经度剔除"——安全方向（宁可不剔，不可错
/// 剔），绝大多数非跨界要素不受影响。
bool _lngIntersectsWindow(_GeoBBox bbox, GeoBounds view) {
  final fmin = bbox.minLng;
  final fmax = bbox.maxLng;
  for (final shift in const [-360.0, 0.0, 360.0]) {
    final lo = fmin + shift;
    final hi = fmax + shift;
    if (hi >= view.west && lo <= view.east) return true;
  }
  return false;
}

/// Region filter applied *before* projection. Points get an exact
/// point-in-polygon test; lines/polygons keep bbox overlap so geometry crossing
/// the corridor is never silently dropped.
bool _regionAllows(
  ValueNotifier<RegionSnapshot>? notifier,
  GeoJsonFeature feature,
  RegionPolicy policy, {
  _GeoBBox? bbox,
}) {
  final region = notifier?.value;
  if (region == null ||
      !region.enabled ||
      policy.featureTest == RegionFeatureTest.none) {
    return true;
  }
  if (bbox != null) {
    final bounds = GeoBounds(
      south: bbox.minLat,
      west: bbox.minLng,
      north: bbox.maxLat,
      east: bbox.maxLng,
    );
    if (!region.intersectsBounds(bounds)) return false;
  } else if (policy.featureTest == RegionFeatureTest.bounds) {
    final b = geometryBounds(feature.geometry);
    if (b == null || !region.intersectsBounds(b)) return false;
  }
  if (policy.featureTest == RegionFeatureTest.bounds) return true;
  return region.intersectsGeometry(feature.geometry);
}

class StyleVectorLayer extends StatelessWidget {
  const StyleVectorLayer({
    super.key,
    this.style,
    this.controller,
    required this.features,
    this.opacity = 1.0,
    this.sprite,
    this.imageSources,
    this.registry,
    this.regionNotifier,
    this.regionPolicy = RegionPolicy.standard,
  })  : sources = null,
        assert(style != null || controller != null,
            'provide either style or controller');

  /// Multi-source variant: each style layer draws only `sources[layer.source]`.
  ///
  /// Without this, a style with two sources draws every feature twice — a
  /// `line` layer would happily stroke the polygons that belong to a different
  /// source, which reads as a stray outline in the wrong colour.
  const StyleVectorLayer.ofSources({
    super.key,
    this.style,
    this.controller,
    required Map<String, List<GeoJsonFeature>> this.sources,
    this.opacity = 1.0,
    this.sprite,
    this.imageSources,
    this.registry,
    this.regionNotifier,
    this.regionPolicy = RegionPolicy.standard,
  })  : features = const [],
        assert(style != null || controller != null,
            'provide either style or controller');

  /// A static style. Ignored when [controller] is provided.
  final StyleSpec? style;

  /// A runtime style controller (M1.4); the layer rebuilds on notify.
  final GeoStyleController? controller;

  final List<GeoJsonFeature> features;

  /// Features keyed by style source id (see [StyleVectorLayer.ofSources]).
  final Map<String, List<GeoJsonFeature>>? sources;

  final double opacity;

  /// Icons for `icon-image`; without one the labels are still drawn.
  final SpriteAtlas? sprite;

  /// Runtime images behind `raster` layers (A2). When a controller is used its
  /// registry wins; this field also lets a static style supply images directly.
  final Map<String, ImageSource>? imageSources;

  /// Optional runtime data source.
  ///
  /// When set, feature data comes from [GeoFeatureRegistry.sourcesView] and
  /// per-feature `["feature-state", ...]` expressions read
  /// [GeoFeatureRegistry.getFeatureState]. This makes one `setData` call drive
  /// rendering, hit-testing and repainting together — the renderer can no
  /// longer disagree with `queryFeatures`.
  ///
  /// Leaving it `null` keeps the original declarative behaviour exactly:
  /// [features] / [sources] are used and no notifier is subscribed.
  final GeoFeatureRegistry? registry;

  /// Optional per-key region notifier. The painter subscribes via
  /// `CustomPainter.repaint`, so a region change repaints without rebuilding
  /// this widget subtree.
  final ValueNotifier<RegionSnapshot>? regionNotifier;

  /// Per-layer semantics: feature test, pixel clip, symbol handling.
  final RegionPolicy regionPolicy;

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final c = controller;
    final r = registry;

    Widget paintWith(StyleSpec spec, Map<String, ImageSource>? images) {
      // A registry owns the data. Its `sourcesView` is identity-stable until a
      // real change, so camera-only rebuilds do not defeat `shouldRepaint`'s
      // identity short-circuit.
      final effectiveSources = r != null ? r.sourcesView : sources;
      final effectiveFeatures =
          r != null ? const <GeoJsonFeature>[] : features;
      return RepaintBoundary(
        child: CustomPaint(
          painter: _StyleVectorPainter(
            style: spec,
            features: effectiveFeatures,
            sources: effectiveSources,
            registry: r,
            registryRevision: r?.revision ?? 0,
            sprite: sprite,
            camera: camera,
            opacity: opacity,
            imageSources: images,
            regionNotifier: regionNotifier,
            regionPolicy: regionPolicy,
          ),
          child: const SizedBox.expand(),
        ),
      );
    }

    final listenables = <Listenable>[
      if (c != null) c,
      if (r != null) r,
    ];
    if (listenables.isEmpty) return paintWith(style!, imageSources);

    return AnimatedBuilder(
      animation: listenables.length == 1
          ? listenables.first
          : Listenable.merge(listenables),
      // `c.spec` is cached by revision: an unchanged style keeps the same
      // StyleSpec identity, so `_StyleVectorPainter.shouldRepaint` stays false
      // instead of repainting every frame.
      builder: (_, __) =>
          paintWith(c?.spec ?? style!, c?.imageSources ?? imageSources),
    );
  }
}

class _StyleVectorPainter extends CustomPainter {
  _StyleVectorPainter({
    required this.style,
    required this.features,
    required this.sources,
    required this.registry,
    required this.registryRevision,
    required this.sprite,
    required this.camera,
    required this.opacity,
    required this.imageSources,
    this.regionNotifier,
    this.regionPolicy = RegionPolicy.standard,
  }) : super(repaint: regionNotifier);

  final StyleSpec style;
  final List<GeoJsonFeature> features;
  final Map<String, List<GeoJsonFeature>>? sources;
  final GeoFeatureRegistry? registry;
  final int registryRevision;
  final SpriteAtlas? sprite;
  final MapCamera camera;
  final double opacity;
  final Map<String, ImageSource>? imageSources;
  final ValueNotifier<RegionSnapshot>? regionNotifier;
  final RegionPolicy regionPolicy;
  final RegionClipCache _regionClip = RegionClipCache();

  /// Runtime state for one feature, fed into `["feature-state", key]`.
  ///
  /// MapLibre resolves the id from `feature.id` (or `promoteId`); geo_map's
  /// `GeoJsonFeature.id` is the equivalent. A feature without an id, or a
  /// layer without a source id, simply sees an empty state map — no exception.
  Map<String, Object?> _stateFor(GeoJsonFeature feature, String? sourceId) {
    final r = registry;
    final id = feature.id;
    if (r == null || id == null || id.isEmpty || sourceId == null) {
      return const <String, Object?>{};
    }
    return r.getFeatureState(sourceId: sourceId, featureId: id);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final flat = isFlatProjection(camera.projectionDelegate);
    final projector =
        flat ? const MercatorProjector() : const OrthographicProjector();
    final state = CameraState(
      center: camera.center,
      zoom: camera.zoom,
      size: ViewportSize(size.width, size.height),
    );

    // 视锥剔除窗口：与 tile selector 同一套 [GeoProjector.approximateVisibleBounds]
    //（globe 采样视口角点、flat 直接经纬换算），比逐要素投影便宜两个数量级。
    // 留 0.5 屏余量：平移时边缘要素已预绘、不闪现；远半球 / 屏外远处的要素整条
    // 跳过 _pathsFor 的逐顶点 project（globe 每顶点一次球面三角）+ 大圆细分 +
    // 地平线裁剪——globe 路径的真正热点。窗口每帧重算一次（~10 次三角，可忽略）。
    final cullMargin = math.max(size.width, size.height) * 0.5;
    final view = projector.approximateVisibleBounds(state, cullMargin);

    final clip = projector.clipCircle(state);
    if (clip != null) {
      canvas.save();
      canvas.clipPath(Path()
        ..addOval(Rect.fromCircle(
          center: Offset(clip.center.x, clip.center.y),
          radius: clip.radius,
        )));
    }

    // Background layers first, inside the globe clip (same semantics as
    // _MvtPainter: sphere base colour on a globe, full viewport on flat).
    _paintBackgrounds(canvas, size);

    // Labels are collected while walking the layers but painted last: a symbol
    // layer is meant to sit on top of the geometry regardless of where it is in
    // the style, and one placer must see every candidate to arbitrate between
    // them.
    final symbols = <SymbolSpec>[];
    var symbolOrder = 0;
    var collisionGroup = 0;

    for (final layer in style.layers) {
      if (!layer.isVisibleAt(camera.zoom)) continue;
      final layerCtx = ExpressionContext(zoom: camera.zoom);

      if (layer.type == 'symbol') {
        final feats = sources == null
            ? features
            : (sources![layer.source] ?? const <GeoJsonFeature>[]);
        for (final feature in feats) {
          if (!layer.matches(feature.properties, camera.zoom)) continue;
          final geometry = feature.geometry;
          if (geometry is! PointGeometry) continue;
          if (regionPolicy.filterSymbols &&
              !_regionAllows(regionNotifier, feature, regionPolicy)) {
            continue;
          }
          // 视锥剔除：点在视口（含余量）外时整条跳过投影 + 符号解析 + 碰撞，
          // 与 MapLibre `symbol_projection.cpp` 的 isVisible(anchor) 同思路。
          final pt = geometry.point;
          if (!(_insideCullLat(pt.latitude, view) &&
              _insideCullLng(pt.longitude, view))) {
            continue;
          }
          final anchor = projector.project(geometry.point, state);
          if (anchor == null) continue;
          final ctx = ExpressionContext(
            zoom: camera.zoom,
            properties: feature.properties,
            featureState: _stateFor(feature, layer.source),
          );
          symbols.addAll(resolveSymbols(
            layer: layer,
            ctx: ctx,
            anchor: anchor,
            sprite: sprite,
            order: symbolOrder,
            collisionGroup: ++collisionGroup,
            // A GeoJSON source is drawn once per layer, so there is no
            // cross-tile duplicate to suppress; the feature id still seeds the
            // key so two symbol layers over the same source stay distinct, and
            // point features are upright (no local segment to follow).
            lineAngle: 0,
            baseKey: feature.id,
            sourceLayer: layer.source ?? '',
          ));
          symbolOrder += 2;
        }
        continue;
      }

      // Raster has no features — it only needs the runtime ImageSource keyed by
      // `layer.source`. Drawn at its style z-order, in the same clip context as
      // the vector geometry (paintImageOverlay clips itself on the globe).
      if (layer.type == 'raster') {
        _paintRaster(canvas, size, layer);
        continue;
      }

      if (!layer.isSupported) continue;
      if (layer.type == 'background') continue; // painted above, no features

      // A layer draws its own source only. `sources == null` is the
      // single-source shorthand and keeps the old behaviour.
      final layerFeatures = sources == null
          ? features
          : (sources![layer.source] ?? const <GeoJsonFeature>[]);
      for (final feature in layerFeatures) {
        if (!layer.matches(feature.properties, camera.zoom)) continue;
        // 视锥剔除：要素地理 bbox 与窗口（含 0.5 屏余量）不相交时整条跳过
        // _pathsFor——globe 下那是逐顶点球面投影 + 大圆细分 + 地平线裁剪，
        // 是 paint 的真正热点。bbox 由 Expando 跨帧缓存，命中即 O(1)。
        final bbox = _geoBBoxOf(feature);
        if (!(bbox.maxLat >= view.south &&
            bbox.minLat <= view.north &&
            _lngIntersectsWindow(bbox, view))) {
          continue;
        }
        if (!_regionAllows(regionNotifier, feature, regionPolicy, bbox: bbox)) {
          continue;
        }
        final paths = _pathsFor(feature.geometry, projector, state, flat);
        if (paths == null) continue;
        final ctx = ExpressionContext(
          zoom: camera.zoom,
          properties: feature.properties,
          featureState: _stateFor(feature, layer.source),
        );

        if (layer.type == 'fill') {
          final c = layer.color('fill-color', ctx) ??
              layer.color('fill-color', layerCtx);
          final o = (layer.number('fill-opacity', ctx) ?? 1) * opacity;
          if (c == null || o <= 0) continue;
          // `fill_outline`: a 1 px band on every ring edge, coloured by
          // `fill-outline-color`, which **defaults to `fill-color`** rather than
          // to nothing (MapLibre `fill_style_layer.ts:30-32`).
          final antialias =
              layer.valueOf('fill-antialias', layerCtx) != false;
          final outline =
              (antialias && paths.stroke.getBounds().isEmpty == false)
                  ? (layer.color('fill-outline-color', ctx) ?? c)
                  : null;
          void draw() {
            canvas.drawPath(
              paths.fill,
              Paint()
                ..style = PaintingStyle.fill
                ..color = _color(c, o),
            );
            final oc = outline;
            if (oc != null && oc.a > 0) {
              canvas.drawPath(
                // `paths.stroke` holds the real edges only — on the globe it
                // excludes the synthetic limb arc.
                paths.stroke,
                Paint()
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = 1
                  ..color = _color(oc, o),
              );
            }
          }

          _drawWithCopies(draw, paths, flat, state, size, canvas);
        } else if (layer.type == 'line') {
          final c = layer.color('line-color', ctx) ??
              layer.color('line-color', layerCtx);
          final w = layer.number('line-width', ctx) ?? 1;
          final o = (layer.number('line-opacity', ctx) ?? 1) * opacity;
          if (c == null || o <= 0 || w <= 0) continue;

          // `line-dasharray` 用 MapLibre 语义：数值是 line-width 的倍数，
          // 与 MvtVectorLayer._dashPattern / 矢量底图样式保持一致。
          // ctx 是 per-feature 的，因此 ['get', 'dasharray'] 这类数据驱动
          // 写法同样生效。路径只切一次，避免 _drawWithCopies 在多个 world
          // copy 上重复 computeMetrics()。
          final dash = _dashPattern(layer, ctx);
          final ui.Path paintPath = dash == null
              ? paths.stroke
              : _dashedStroke(paths.stroke, [for (final v in dash) v * w]);
          // 圆头会给每个短 dash 两端各外扩半个线宽，几像素级的虚线会粘连
          // 成近实线；虚线统一用 butt（与 line-cap 默认值一致），实线保持
          // 原样以免改变既有图层的观感。
          final cap = dash == null ? StrokeCap.round : StrokeCap.butt;

          void draw() {
            canvas.drawPath(
              paintPath,
              Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = w
                ..strokeCap = cap
                ..strokeJoin = StrokeJoin.round
                ..color = _color(c, o),
            );
          }

          _drawWithCopies(draw, paths, flat, state, size, canvas);
        }
      }
    }

    // Symbols are painted **outside** the disc clip, matching MapLibre: it never
    // clips a label at the horizon, it decides per symbol whether the anchor is
    // on the visible hemisphere (`collision_index.ts:166`: `unplaceable =
    // occluded`) and then draws the whole label, glyphs and all. `project()`
    // already returns null for an anchor behind the globe, so a partly visible
    // label near the limb keeps its full outline instead of being sliced by the
    // silhouette.
    if (clip != null) canvas.restore();

    if (symbols.isNotEmpty) {
      SymbolPainter(viewport: size).paint(canvas, symbols);
    }
  }

  static ui.Color _color(StyleColor c, double opacity) =>
      ui.Color.fromRGBO(c.r, c.g, c.b, (c.a / 255.0) * opacity);

  /// 解析 `line-dasharray`（line-width 倍数），与 MvtVectorLayer 同规则。
  /// 返回 null 表示画实线：属性缺失或值非法（长度 < 2、负数、非数字、
  /// 总和为 0）。奇数长度合法，末位与首位都是实线并相接。
  static List<double>? _dashPattern(StyleLayer layer, ExpressionContext ctx) {
    final raw = layer.valueOf('line-dasharray', ctx);
    if (raw is! List || raw.length < 2) return null;
    final out = <double>[];
    var sum = 0.0;
    for (final value in raw) {
      if (value is! num || value < 0) return null;
      out.add(value.toDouble());
      sum += value;
    }
    return sum <= 0 ? null : out;
  }

  /// 把 [source] 按屏幕像素 [patternPx] 切成只含实线段的路径。
  ///
  /// 每条 contour 都从 pattern 起点重新起拍（与 GlobeVectorLayer 的
  /// `_drawDashed` 一致）；flat 模式下多个 world copy 复用同一个预计算
  /// 结果，接缝处不续拍是当前的已知限制。
  static ui.Path _dashedStroke(ui.Path source, List<double> patternPx) {
    // `ui.Path` 没有 dispose()：native 内存只能等 GC finalizer。
    final out = ui.Path();
    ResourceLedger.created(ResourceKind.path, 'style.dashedStroke', out);
    for (final metric in source.computeMetrics()) {
      var distance = 0.0;
      var index = 0;
      while (distance < metric.length) {
        final len = patternPx[index % patternPx.length];
        if (index.isEven && len > 0) {
          out.addPath(
            metric.extractPath(
              distance,
              math.min(distance + len, metric.length),
            ),
            ui.Offset.zero,
          );
        }
        distance += len;
        index++;
      }
    }
    return out;
  }

  /// Paints visible `background` layers in style order, clipped to the globe
  /// disc when a clip is active (see _MvtPainter._paintBackgrounds). Defaults
  /// are baked at parse time, so a well-formed background layer always yields
  /// a colour here.
  void _paintBackgrounds(Canvas canvas, Size size) {
    final ctx = ExpressionContext(zoom: camera.zoom);
    for (final layer in style.layers) {
      if (layer.type != 'background' || !layer.isVisibleAt(camera.zoom)) {
        continue;
      }
      final c = layer.color('background-color', ctx);
      if (c == null) continue;
      final o = (layer.number('background-opacity', ctx) ?? 1) * opacity;
      if (o <= 0) continue;
      canvas.drawRect(Offset.zero & size, Paint()..color = _color(c, o));
    }
  }

  /// Paints one `raster` overlay layer from the image registry. Raster has no
  /// features, so it never touches [features]/[sources]; it only needs the
  /// runtime [ImageSource] keyed by the layer's `source`.
  void _paintRaster(Canvas canvas, Size size, StyleLayer layer) {
    final img = imageSources?[layer.source];
    if (img == null) return;
    final ctx = ExpressionContext(zoom: camera.zoom);
    final o = (layer.number('raster-opacity', ctx) ?? 1) * opacity;
    if (o <= 0) return;
    paintImageOverlay(
      canvas,
      size,
      camera: camera,
      image: img.image,
      bounds: img.bounds,
      opacity: o,
      mercatorSampling: layer.boolean('mercator-sampling', ctx) ?? false,
      subdivisions: img.subdivisions,
      brightnessMin: layer.number('raster-brightness-min', ctx) ?? 0,
      brightnessMax: layer.number('raster-brightness-max', ctx) ?? 1,
      contrast: layer.number('raster-contrast', ctx) ?? 0,
      saturation: layer.number('raster-saturation', ctx) ?? 0,
      regionClip: regionPolicy.clipGeometry
          ? _regionClip.pathFor(
              regionNotifier?.value,
              camera,
              size,
              owner: regionNotifier,
            )
          : null,
    );
  }

  /// Draw [draw] once per visible world copy when flat.
  ///
  /// The geometry is built with continuous (unwrapped) screen x, so a shape that
  /// extends past one world edge never jumps; repeating it at `k * worldSize`
  /// is exactly MapLibre's `getVisibleUnwrappedCoordinates` behaviour (the tile
  /// path already does this). The globe has a single copy.
  void _drawWithCopies(
    void Function() draw,
    _FeaturePaths paths,
    bool flat,
    CameraState state,
    Size size,
    Canvas canvas,
  ) {
    if (!flat) {
      draw();
      return;
    }
    final b = paths.bounds;
    if (b.isEmpty) {
      draw();
      return;
    }
    final (k0, k1) = visibleWorldCopies(
      baseX: b.left,
      spanPx: b.width,
      worldSize: state.worldSize,
      viewportWidth: size.width,
    );
    for (var k = k0; k <= k1; k++) {
      canvas.save();
      canvas.translate(k * state.worldSize, 0);
      draw();
      canvas.restore();
    }
  }

  /// Normalise ring winding so a `nonZero` fill punches holes correctly.
  ///
  /// The outer ring keeps its orientation; holes are reversed when they share
  /// the outer sign (MapLibre's `fill_bucket` does the same). The algorithm
  /// lives in `geo_map_core` so the renderer and the feature query read the
  /// same winding semantics — signed area is measured on unwrapped longitudes
  /// so rings near ±180° do not flip sign.
  static List<List<LatLng>> _normalizeRings(List<List<LatLng>> rings) =>
      normalizeRingWinding(rings);

  /// Screen-space paths for one feature.
  ///
  /// Fill and stroke differ on the globe: a fill must close along the limb
  /// (`clipRingToHorizon`) so it never chords through the sphere, while a
  /// stroke follows only the real edges. On the flat map both are the same
  /// path.
  _FeaturePaths? _pathsFor(
    GeoJsonGeometry geometry,
    GeoProjector projector,
    CameraState state,
    bool flat,
  ) {
    final fill = Path();
    final stroke = Path();
    ResourceLedger.created(ResourceKind.path, 'style.fillPath', fill);
    ResourceLedger.created(ResourceKind.path, 'style.strokePath', stroke);
    var any = false;

    // A long edge must be split before projecting or it is drawn as a straight
    // screen chord that cuts through the sphere (a route from Europe to Asia
    // visibly leaves the surface). The split is linear in **Mercator** space,
    // like MapLibre's tile-space subdivision — a great circle would bow a
    // constant-latitude edge towards the pole. Mercator's own projection is
    // affine, so on the flat map the raw vertices are already exact.
    final stepRad = projector.densifyStepRad(state);
    final onSphere = stepRad > 0;

    Offset? projectOrNull(LatLng ll) {
      final v = projector.project(ll, state);
      return v == null ? null : Offset(v.x, v.y);
    }

    /// Flat-only projection with continuous x.
    ///
    /// Unwrap the longitudes, anchor the whole sequence to the world copy
    /// nearest the camera, then map longitude → x linearly. Latitude (y) has no
    /// wrap, so it comes straight from the projector.
    List<Offset?> projectContinuous(List<LatLng> pts) {
      if (pts.isEmpty) return const <Offset?>[];
      final lons = unwrapLongitudes([for (final p in pts) p.longitude]);
      final m = ((lons.first - state.center.longitude) / 360.0).round();
      final world = state.worldSize;
      final cx = state.size.width / 2;
      final out = <Offset?>[];
      for (var i = 0; i < pts.length; i++) {
        final v = projector.project(pts[i], state);
        if (v == null) {
          out.add(null);
          continue;
        }
        final x = cx +
            ((lons[i] - 360.0 * m) - state.center.longitude) / 360.0 * world;
        out.add(Offset(x, v.y));
      }
      return out;
    }

    void addLine(List<LatLng> points, {required bool close}) {
      final dense =
          onSphere ? subdivideSpherePolyline(points, closed: close) : points;
      // Flat: build a continuous screen polyline from unwrapped longitudes
      // instead of trusting the projector's per-vertex world wrap. Otherwise a
      // ring/line whose vertices straddle the camera-relative seam gets a chord
      // spanning a whole world — the "fill across the screen" bug.
      final offsets = onSphere
          ? [for (final ll in dense) projectOrNull(ll)]
          : projectContinuous(dense);
      Offset? previous;
      for (final o in offsets) {
        if (o == null) {
          previous = null;
          continue;
        }
        if (previous == null) {
          fill.moveTo(o.dx, o.dy);
          stroke.moveTo(o.dx, o.dy);
        } else {
          fill.lineTo(o.dx, o.dy);
          stroke.lineTo(o.dx, o.dy);
        }
        previous = o;
        any = true;
      }
      if (close && previous != null) {
        fill.close();
        stroke.close();
      }
    }

    void addRing(List<LatLng> ring) {
      if (flat) {
        addLine(ring, close: true);
        return;
      }
      // The ring is split first: `clipRingToHorizon` walks segment by segment,
      // so a coarse ring chords across the limb instead of following it.
      final dense = subdivideSpherePolyline(ring, closed: true);
      final clipped = clipRingToHorizon(dense, state);
      if (clipped == null) return;
      fill.addPolygon(
        [for (final p in clipped.fill) Offset(p.x, p.y)],
        true,
      );
      for (final run in clipped.strokeRuns) {
        if (run.length < 2) continue;
        stroke.moveTo(run.first.x, run.first.y);
        for (var i = 1; i < run.length; i++) {
          stroke.lineTo(run[i].x, run[i].y);
        }
      }
      any = true;
    }

    switch (geometry) {
      case LineStringGeometry(:final points):
        addLine(points, close: false);
      case PolygonGeometry(:final rings):
        for (final ring in _normalizeRings(rings)) {
          addRing(ring);
        }
      case MultiLineStringGeometry(:final lines):
        for (final line in lines) {
          addLine(line, close: false);
        }
      case MultiPolygonGeometry(:final polygons):
        for (final polygon in polygons) {
          for (final ring in _normalizeRings(polygon)) {
            addRing(ring);
          }
        }
      case PointGeometry():
        return null; // M1 draws fill/line only; points are M3 (symbol).
    }

    return any ? _FeaturePaths(fill, stroke) : null;
  }

  @override
  bool shouldRepaint(covariant _StyleVectorPainter oldDelegate) =>
      oldDelegate.style != style ||
      oldDelegate.camera != camera ||
      oldDelegate.features != features ||
      // 用 ofSources 时要素走 [sources]，[features] 恒为空；漏比 [sources]
      // 会导致图标位置更新（例如选中台风点移动）不触发重绘，看起来像"延迟"。
      oldDelegate.sources != sources ||
      // Feature state changes do not replace `sourcesView`, so the revision
      // is the only signal that a `["feature-state", ...]` value changed.
      oldDelegate.registry != registry ||
      oldDelegate.registryRevision != registryRevision ||
      oldDelegate.sprite != sprite ||
      oldDelegate.opacity != opacity ||
      oldDelegate.imageSources != imageSources ||
      oldDelegate.regionNotifier != regionNotifier ||
      oldDelegate.regionPolicy != regionPolicy;
}

class _FeaturePaths {
  const _FeaturePaths(this.fill, this.stroke);

  final Path fill;
  final Path stroke;

  /// Union of the fill and stroke bounding boxes (used to pick visible world
  /// copies in flat mode).
  Rect get bounds {
    final a = fill.getBounds();
    final b = stroke.getBounds();
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    return a.expandToInclude(b);
  }
}
