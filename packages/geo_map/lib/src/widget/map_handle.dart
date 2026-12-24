/// MapLibre-shaped facade over the geo_map controllers.
///
/// One object owns the camera, one style document, the feature registry and
/// the popup arbiter. Business code should talk to this handle instead of
/// importing each controller separately. Method names mirror MapLibre's
/// `map.*` / `map.style.*`; `before` is equivalent to MapLibre's `beforeId`.
///
/// **Construction**: use [MapHandle.create] to let the facade build the
/// camera / style / feature registry — then a single `dispose()` frees them
/// all (except a host-supplied `popups`, which it only takes ownership of).
/// Use the primary constructor only when controllers are reused across widgets
/// or owned by a provider; then the host disposes them.
///
/// **Two kinds of "source" live here and must not be confused**:
/// * [addSource] / [removeSource] manage **style source definitions**
///   (`StyleDocument.sources`, the `{'type': ...}` declarations).
/// * [setData] / [updateData] / [getSource] manage **feature data**
///   (`GeoFeatureRegistry`, i.e. `map.getSource(id).setData(data)` in MapLibre).
///
/// `removeSource` was already taken by the style document when the data facade
/// was added, so dropping feature data uses [removeFeatureSource]. Both keep
/// their original signatures — this is a purely additive API extension.
library;

import 'dart:ui' show Size;

import 'package:flutter/animation.dart' show Curve, Curves;
import 'package:flutter/painting.dart' show EdgeInsets;
import 'package:geo_map_core/geo_map_core.dart'
    show GeoGeometryKind, GeoJsonFeature, GeoSourceDiff, StyleSpec;
import 'package:latlong2/latlong.dart';

import '../camera/camera_animation.dart'
    show cameraForBounds, flyZoomArc, flyZoomAt;
import '../camera/camera_animator.dart';
import '../camera/geo_map_controller.dart';
import '../camera/map_events.dart' show MapEventHandler, MapEventType;
import '../globe/globe_projection.dart' show GlobeProjectionDelegate;
import '../query/geo_feature_registry.dart';
import '../region/region_controller.dart';
import '../style/style_controller.dart';
import '../vendor/flutter_map_camera/flutter_map_camera.dart' show LatLngBounds;
import 'geo_popup_binding.dart';
import 'geo_popup_controller.dart';

/// Reserved parameter slots (T5c).
///
/// MapLibre's `bearing` / `pitch` and the *camera's own* padding offset would
/// tilt/translate the viewport. This batch animates center / zoom / bounds only
/// (BASELINE §1.3), so these arguments are accepted for API compatibility but
/// intentionally have no effect. `fitBounds`' [EdgeInsets] is different: it is
/// the bounds inset and **is** applied (see [cameraForBounds]).
const _kEaseDuration = Duration(milliseconds: 500);
const _kFlyDuration = Duration(milliseconds: 900);
const _kFallbackViewport = Size(256, 256);

class MapHandle {
  MapHandle({
    required this.camera,
    required this.style,
    required this.features,
    this.popups,
    this.regions,
  }) : _ownsControllers = false {
    if (regions != null) features.attachRegionController(regions);
  }

  /// Host-provided controllers are owned by the host: this handle only holds
  /// references, so [dispose] does NOT free them (the host does).
  MapHandle._owned({
    required this.camera,
    required this.style,
    required this.features,
    required this.popups,
    this.regions,
  }) : _ownsControllers = true {
    features.attachRegionController(regions);
  }

  /// Convenience factory: builds the camera, style and feature registry
  /// internally so business code only ever holds this one object — and
  /// [dispose] releases everything.
  ///
  /// `popups` is **not** built here: a [GeoPopupController] wraps a shared
  /// [GeoMapPopupController] that the host (usually a provider) owns. Pass it in
  /// when you need click-to-popup; `create` then takes ownership and disposes
  /// it too. Leave it `null` (default) for popup-free maps.
  ///
  /// Use the primary [MapHandle] constructor instead when a controller is
  /// reused across widgets or watched by a provider — then the host keeps
  /// owning (and disposing) the controllers.
  ///
  /// ```dart
  /// final map = MapHandle.create(
  ///   useGlobe: true,
  ///   initialCenter: const LatLng(35, 105),
  ///   initialZoom: 3,
  ///   style: StyleSpec.parse(styleJson),
  ///   // popups: GeoPopupController(hostGeoPopup), // optional
  /// );
  /// // ...
  /// map.dispose(); // frees camera + style + features (+ popups if provided)
  /// ```
  factory MapHandle.create({
    bool useGlobe = true,
    GlobeProjectionDelegate? projectionDelegate,
    LatLng initialCenter = const LatLng(30, 105),
    double initialZoom = 4.2,
    double minZoom = 1,
    double maxZoom = 8,
    required StyleSpec style,
    RegionController? regions,
    GeoPopupController? popups,
  }) {
    return MapHandle._owned(
      camera: GeoMapController(
        useGlobe: useGlobe,
        projectionDelegate: projectionDelegate,
        initialCenter: initialCenter,
        initialZoom: initialZoom,
        minZoom: minZoom,
        maxZoom: maxZoom,
      ),
      style: GeoStyleController(style),
      features: GeoFeatureRegistry(),
      popups: popups,
      regions: regions,
    );
  }

  /// True when [MapHandle.create] built the controllers (so [dispose] frees
  /// them); false when the host passed them in via the primary constructor.
  final bool _ownsControllers;

  /// Camera / projection mode / gestures.
  final GeoMapController camera;

  /// The single style document. `map.style.*` operations live here:
  /// `addLayer(layer, before:)`, `moveLayer(id, before:)`,
  /// `setPaintProperty`, `setFilter`, `setVisibility`, …
  final GeoStyleController style;

  /// Registered features for `queryRenderedFeatures`.
  final GeoFeatureRegistry features;

  /// Optional popup arbiter for `map.on('click', layerId, handler)`.
  final GeoPopupController? popups;

  /// Optional per-map region state. When supplied, feature queries are
  /// filtered by the same region bindings used by the render layers.
  final RegionController? regions;

  late final CameraAnimator _animator = CameraAnimator(camera);

  // --- sources (MapLibre `map.addSource` / `removeSource`) ------------------

  void addSource(String id, Map<String, Object?> source) =>
      style.addSource(id, source);

  void removeSource(String id) => style.removeSource(id);

  // --- feature data (MapLibre `map.getSource(id).setData / updateData`) -----
  //
  // These forward to GeoFeatureRegistry, never to StyleDocument. `setData`
  // creates the source when the id is unknown, so there is no separate
  // "add feature source" step. `removeSource` above is already taken by style
  // definitions, hence [removeFeatureSource].

  /// `map.getSource(id)` for feature data; `null` for an unknown id.
  GeoSourceHandle? getSource(String id) => features.getSource(id);

  /// Get-or-create handle, so callers can write
  /// `map.source('poi').setData(points)` without a registration step.
  GeoSourceHandle source(String id) => features.source(id);

  /// `map.getSource(id).setData(data)`: replace (or create) one source's data.
  void setData(
    String sourceId,
    List<GeoJsonFeature> data, {
    bool visible = true,
    String? layerId,
    double? pointRadiusPx,
    GeoPopupBinding? popup,
  }) =>
      features.setData(
        sourceId,
        data,
        visible: visible,
        layerId: layerId,
        pointRadiusPx: pointRadiusPx,
        popup: popup,
      );

  /// `map.getSource(id).updateData(diff)`: incremental update by feature id.
  /// Returns `false` when nothing changed; callers may fall back to [setData].
  bool updateData(String sourceId, GeoSourceDiff diff) =>
      features.updateData(sourceId, diff);

  /// Current data of one source (empty immutable list for an unknown id).
  List<GeoJsonFeature> getData(String sourceId) => features.getData(sourceId);

  /// Drop a feature source. Does **not** touch style source definitions.
  void removeFeatureSource(String sourceId) => features.removeSource(sourceId);

  // --- feature state (MapLibre `map.setFeatureState`) -----------------------

  void setFeatureState({
    required String sourceId,
    required String featureId,
    required Map<String, Object?> state,
  }) =>
      features.setFeatureState(
        sourceId: sourceId,
        featureId: featureId,
        state: state,
      );

  Map<String, Object?> getFeatureState({
    required String sourceId,
    required String featureId,
  }) =>
      features.getFeatureState(
        sourceId: sourceId,
        featureId: featureId,
      );

  void removeFeatureState({
    required String sourceId,
    String? featureId,
    String? key,
  }) =>
      features.removeFeatureState(
        sourceId: sourceId,
        featureId: featureId,
        key: key,
      );

  // --- query (MapLibre `queryRenderedFeatures`) -----------------------------

  List<GeoQueryHit> queryRenderedFeatures(
    LatLng at, {
    double? pointRadiusPx,
    Set<String>? sourceIds,
    Set<GeoGeometryKind>? geometries,
    int? limit,
  }) =>
      features.queryFeatures(
        at,
        controller: camera,
        pointRadiusPx: pointRadiusPx,
        sourceIds: sourceIds,
        geometries: geometries,
        limit: limit,
      );

  // --- events (MapLibre `map.on('click', layerId, handler)`) ----------------

  void onTap(String sourceId, GeoPopupBinding binding) =>
      popups?.registerPopup(sourceId, binding);

  void offTap(String sourceId) => popups?.unregisterPopup(sourceId);

  // --- semantic events (MapLibre `map.on('zoomstart'|'zoomend'|...)`) -------
  //
  // Pure forwarding to [camera]'s event bus. The same closure-return shape is
  // used so callers do not have to juggle a separate `off`: keep the returned
  // closure and call it to unsubscribe.
  //
  // NOTE: `querySourceFeatures` (the per-frame "what point features are on
  // screen" push) is intentionally NOT exposed here — that is the
  // `MvtVectorLayer.onFeaturesChanged` callback (§5.8), a different abstraction
  // from this imperative facade. See the API doc §2 / §5.8.

  /// Subscribe to a camera event ([MapEventType.moveStart/zoomStart/click/…]).
  ///
  /// Returns the **unsubscribe closure**; call it to remove the handler.
  /// Mirrors `GeoMapController.on` — kept identical so the facade adds no
  /// second subscription model.
  void Function() on(MapEventType type, MapEventHandler handler) =>
      camera.on(type, handler);

  /// Subscribe for a single event delivery; the closure self-removes.
  void Function() once(MapEventType type, MapEventHandler handler) =>
      camera.once(type, handler);

  // --- 2D / 3D mode ---------------------------------------------------------
  //
  // `setMode` on the controller is the engine-internal primitive; this facade
  // exposes it as [setGlobe] so business code never has to reach into
  // `camera.setMode` directly. center/zoom are preserved across the switch
  // (the controller rebuilds the delegate with the same camera state).

  /// Switch between flat (2D, `false`) and globe (3D, `true`) projection.
  /// No-op when already in the requested mode.
  void setGlobe(bool globe) => camera.setMode(globe);

  /// Whether the current projection is the 3D globe.
  bool get isGlobe => camera.isGlobe;

  // --- camera ---------------------------------------------------------------

  /// Immediate move. Cancels any running eased animation first.
  void jumpTo({LatLng? center, double? zoom}) {
    _animator.cancel();
    camera.move(center ?? camera.center, zoom ?? camera.zoom);
  }

  void setCenter(LatLng center) => jumpTo(center: center);

  void setZoom(double zoom) => jumpTo(zoom: zoom);

  /// MapLibre `easeTo`: a smooth center/zoom transition with an easing curve.
  ///
  /// Omitted fields keep their current value. [bearing], [pitch] and
  /// [padding] are reserved and ignored (see the library note above).
  /// The returned future completes when the animation ends **or** is replaced
  /// by a newer camera command, so awaiting it is always safe.
  Future<void> easeTo({
    LatLng? center,
    double? zoom,
    Duration duration = _kEaseDuration,
    Curve curve = Curves.easeInOut,
    double? bearing,
    double? pitch,
    EdgeInsets? padding,
  }) {
    final toCenter = center ?? camera.center;
    final toZoom = (zoom ?? camera.zoom).clamp(camera.minZoom, camera.maxZoom);
    return _animator.run(
      toCenter: toCenter,
      toZoom: toZoom,
      duration: duration,
      curve: curve,
    );
  }

  /// MapLibre `flyTo`: like [easeTo] but pulls the camera back in the middle
  /// of a long move ("zoom out, travel, zoom in"). The arch height is derived
  /// from the on-screen travel distance; the endpoint is exact.
  Future<void> flyTo({
    required LatLng center,
    double? zoom,
    Duration? duration,
    Curve curve = Curves.easeInOut,
    double? bearing,
    double? pitch,
    EdgeInsets? padding,
  }) {
    final fromZoom = camera.zoom;
    final toZoom = (zoom ?? fromZoom).clamp(camera.minZoom, camera.maxZoom);
    final viewport =
        camera.viewport.isEmpty ? _kFallbackViewport : camera.viewport;
    final arc = flyZoomArc(
      from: camera.center,
      to: center,
      startZoom: fromZoom,
      viewport: viewport,
    );
    return _animator.run(
      toCenter: center,
      toZoom: toZoom,
      duration: duration ?? _kFlyDuration,
      curve: curve,
      zoomOverride: (eased) => flyZoomAt(
        startZoom: fromZoom,
        targetZoom: toZoom,
        arc: arc,
        t: eased,
      ).clamp(camera.minZoom, camera.maxZoom),
    );
  }

  /// MapLibre `fitBounds`: compute the centre + zoom that fits [bounds] inside
  /// the viewport (minus [padding]) and ease there. [maxZoom] caps the result.
  Future<void> fitBounds(
    LatLngBounds bounds, {
    EdgeInsets padding = EdgeInsets.zero,
    Duration duration = _kEaseDuration,
    Curve curve = Curves.easeInOut,
    double? maxZoom,
    double? bearing,
    double? pitch,
  }) {
    final viewport =
        camera.viewport.isEmpty ? _kFallbackViewport : camera.viewport;
    final target = cameraForBounds(
      bounds,
      viewport: viewport,
      minZoom: camera.minZoom,
      maxZoom: camera.maxZoom,
      padding: padding,
      maxZoomCap: maxZoom,
    );
    return _animator.run(
      toCenter: target.center,
      toZoom: target.zoom,
      duration: duration,
      curve: curve,
    );
  }

  /// Release resources.
  ///
  /// * **`MapHandle.create`** (facade owns the controllers): releases the
  ///   internal animator **and** the camera / style / features / popups it
  ///   built. Call this once; it is the only dispose the business layer needs.
  /// * **Primary constructor** (host owns the controllers): releases **only**
  ///   the internal animator. The host is still responsible for disposing the
  ///   `camera` / `style` / `features` / `popups` it passed in.
  void dispose() {
    _animator.dispose();
    if (_ownsControllers) {
      camera.dispose();
      style.dispose();
      features.dispose();
      popups?.dispose();
      // `regions` is host-provided even in create (an optional binding); leave
      // it to the host, matching the primary constructor's convention.
    }
  }
}
