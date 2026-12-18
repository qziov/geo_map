/// geo_map — a self-contained 2D/3D Flutter map engine.
///
/// The rendering stack is a single pipeline shared by both modes: the
/// [TileEngine] owns requests, the decode cache and the fallback chain, while
/// the geometry backend ([SphericalGeometry] / [AffineGeometry]) only decides
/// *where the pixels land*. A fix in one mode therefore cannot leave the
/// other broken.
library;

export 'src/camera/geo_map_controller.dart';
// MapLibre-style semantic map events (on/once + zoom/move/click lifecycle).
export 'src/camera/map_events.dart';
// T5d: the single flat/globe predicate + unified overlay projection branch.
export 'src/camera/projection_mode.dart'
    show isFlatProjection, projectMapPoint;
// T5c: pure camera math (centre interpolation, flyTo arch, fitBounds).
// Exposed so hosts/tests can verify the animation rules without a Ticker.
export 'src/camera/camera_animation.dart'
    show
        cameraForBounds,
        flyZoomArc,
        flyZoomAt,
        interpolateCenter,
        shortestLongitudeDelta;
export 'src/diagnostics/geo_diagnostics.dart';
export 'src/engine/tile_engine.dart';
export 'src/engine/tile_geometry.dart';
export 'src/engine/tile_layer.dart';
export 'src/gesture/globe_gesture_overlay.dart';
// Re-export the style-spec API so apps only need `package:geo_map/geo_map.dart`.
export 'package:geo_map_core/geo_map_core.dart'
    show
        StyleSpec,
        StyleDocument,
        StyleLayer,
        StyleColor,
        PropertyValue,
        GeoBounds,
        Expr,
        ExpressionContext,
        FeatureStateExpr,
        GeoSourceDiff,
        GeoSourceUpdate,
        indexFeaturesById,
        applySourceDiff,
        GeoJsonFeature,
        GeoJsonGeometry,
        // Geometry subclasses: needed to build features in code, not only by
        // parsing a FeatureCollection.
        PointGeometry,
        LineStringGeometry,
        PolygonGeometry,
        MultiLineStringGeometry,
        MultiPolygonGeometry,
        parseGeoJsonFeatures,
        // GeoJSON → 虚拟瓦片索引：`GeoJsonTileSource` 的输入与切片参数。
        GeoJsonVtIndex,
        GeoJsonVtOptions,
        VtTile,
        VtTileFeature,
        VtGeomKind,
        encodeVtTileToMvt,
        compileFilter,
        FeaturePredicate,
        // Needed to implement `GeoTileSource` outside this package.
        GeoEngineTuning,
        GeoTileSource,
        TileFetchResult,
        TileFailureKind,
        TileRowOrder,
        TileSchemeKind,
        // Building a sprite atlas in code needs the index types.
        SpriteIndex,
        SpriteIcon,
        // Feature query: the geometry kinds a query can filter on, plus the
        // geographic helpers (antimeridian-safe containment, ring winding).
        GeoGeometryKind,
        pointInRing,
        pointInPolygon,
        pointInMultiPolygon,
        ringSignedArea,
        normalizeRingWinding,
        unwrapLongitudes,
        splitRingAtSeam,
        RegionInput,
        RegionSnapshot,
        prepareRegionInput,
        geometryBounds;
export 'src/region/region_controller.dart';
export 'src/region/region_clip.dart';
export 'src/region/region_policy.dart';
export 'src/style/style_controller.dart';
export 'src/style/sprite_atlas.dart';
export 'src/style/style_vector_layer.dart';
export 'src/style/mvt_vector_layer.dart';
export 'src/style/geojson_tile_source.dart';
export 'src/style/geojson_layer.dart';
// Feature query: register the features you draw, then ask what a tap hit
// (MapLibre `queryRenderedFeatures`).
export 'src/query/geo_feature_registry.dart';
export 'src/query/geo_pick_projection.dart';
export 'src/globe/globe_image_layer.dart';
// Runtime image data behind a `raster` style layer (registered via
// GeoStyleController.addImageSource / updateImageSource).
export 'src/globe/image_overlay.dart' show ImageSource;
// Bridge Flutter ImageProviders (FileImage / MemoryImage / AssetImage) to the
// concrete ui.Image a raster layer needs.
export 'src/style/image_source_decoder.dart';
export 'src/globe/geojson_vector_source.dart';
export 'src/globe/globe_projection.dart';
export 'src/globe/flat_tile_layer.dart';
export 'src/globe/globe_tile_layer.dart';
export 'src/globe/globe_vector_layer.dart'
    show
        GlobeVectorLayer,
        GlobePolyline,
        GlobePolygonShape,
        GlobeLabel,
        buildGraticule,
        buildTissot,
        buildGreatCircle,
        densifyPath;
export 'src/globe/tile_source.dart';
export 'src/source/debug_tiles_source.dart';
// MBTiles needs `dart:io` + sqlite3. On web the stub keeps the name but throws,
// so importing this barrel never drags `dart:io` into a browser build.
export 'src/source/mbtiles_source.dart'
    if (dart.library.js_interop) 'src/source/mbtiles_source_stub.dart';
export 'src/source/mbtiles_store.dart'
    if (dart.library.js_interop) 'src/source/mbtiles_store_stub.dart';
export 'src/vendor/flutter_map_camera/flutter_map_camera.dart'
    hide CrsWithStaticTransformation, Projection;
export 'src/widget/geo_map.dart';
// 实时帧率叠加层（调试 / 性能分析）。
export 'src/widget/fps_overlay.dart';
// 性能报表叠加层：FPS + build/raster + MVT 绘制 + 瓦片 fetch/decode。
export 'src/widget/perf_overlay.dart';
// 报表数据源（可单独读：PerfMetrics.avgDecodeMs 等）。
export 'src/diagnostics/perf_metrics.dart';
export 'src/diagnostics/perf_probe.dart';
// Native 资源账本：按「资源类型 + 创建点」统计创建/释放，定位内存泄漏。
export 'src/diagnostics/resource_ledger.dart';
// 进程内存分解（匿名页 / 文件页 / 共享页）：区分「真占用」与「mmap 文件页」。
export 'src/diagnostics/memory_probe.dart';
// Unified MapLibre-shaped handle: camera + style + query + popups in one object.
export 'src/widget/map_handle.dart';
// Anchor-following popup: re-projects a LatLng on every camera change so a
// business card can ride along with pan/zoom (MapLibre `Popup.setLngLat`).
export 'src/widget/geo_anchored_popup.dart';
// Popup control layer: bind a card to a feature source and let the controller
// arbitrate which one opens on tap (MapLibre `map.on('click', layerId, handler)`
// + a shared `Popup`).
export 'src/widget/geo_popup_binding.dart';
export 'src/widget/geo_popup_card.dart';
export 'src/widget/geo_popup_controller.dart';
