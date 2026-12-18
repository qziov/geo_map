/// The one raster layer — 2D and 3D share the same code path.
///
/// The layer is a thin shell around three collaborators:
///
/// * [TileEngine] — projection-independent: requests, decode cache, failure
///   grading, fallback resolution (exact → descendants → ancestors).
/// * [GeoProjector] — where a coordinate lands on screen (mercator plane or
///   orthographic globe).
/// * [TileGeometry] — how the pixels are placed (affine rect or spherical
///   mesh).
///
/// Because the *engine* and the *commands* are shared, a bug can no longer be
/// fixed in one mode and stay broken in the other: 2D and 3D consume the very
/// same [TileDraw] list.
///
/// ### Overzoom (MapLibre `OverscaledTileID`)
///
/// The camera asks for a level, the source can only deliver up to
/// `source.maxZoom`. The two are kept apart:
///
/// * **data level** (`dataZoom`) — the level the tiles are *fetched* at and the
///   level whose **geographic footprint** is drawn;
/// * **render level** — the camera's zoom, which sets the *screen size*.
///
/// The magnification is therefore `2^(renderZoom - dataZoom)` — exactly what
/// MapLibre's `calculateTileMatrix` produces (`scale = worldSize /
/// zoomScale(canonical.z)`), with the texture stretched over the enlarged
/// footprint. The texture is **not** cut into sub-cells: MapLibre's
/// `draw_raster.ts` builds the mesh from `coord.canonical` and samples the
/// whole texture over it.
library;

import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../diagnostics/geo_diagnostics.dart';
import '../diagnostics/perf_metrics.dart' show PerfMetrics;
import '../diagnostics/resource_ledger.dart';
import '../globe/tile_source.dart';
import '../vendor/flutter_map_camera/flutter_map_camera.dart';
import 'tile_engine.dart';
import 'tile_geometry.dart';

/// Which projection the layer renders with.
enum TileLayerMode {
  /// Web Mercator plane.
  mercator,

  /// Orthographic globe.
  globe,
}

/// Raster tile layer for both 2D and 3D.
///
/// ### Engine ownership
///
/// The layer accepts an optional [engine]. When one is injected, **it belongs
/// to the host** and the layer must never dispose it: the whole point of the
/// shared engine is that the 2D and 3D layers trade places without dropping
/// the cache, and the layer that is being unmounted has no idea whether a
/// sibling is about to mount with the same engine.
///
/// Getting this backwards is not subtle — disposing the injected engine kills
/// every in-flight decode (`_decode` drops the frame on `_disposed`) and the
/// very next build asserts `A TileEngine was used after being disposed`, which
/// surfaces as "the globe basemap never loads".
class TileLayer extends StatefulWidget {
  const TileLayer({
    required this.source,
    required this.mode,
    this.engine,
    super.key,
  });

  final GlobeRasterSource source;

  /// The shared engine. When `null` the layer creates one and owns it.
  final TileEngine? engine;

  final TileLayerMode mode;

  @override
  State<TileLayer> createState() => _TileLayerState();
}

class _TileLayerState extends State<TileLayer>
    with SingleTickerProviderStateMixin {
  /// The unit-mesh cache is shared between frames: the unit sphere does not
  /// depend on the projection, so panning does not rebuild geometry.
  final TileMeshBuilder _meshBuilder = TileMeshBuilder();

  /// The engine **this layer** created. Never the injected one.
  TileEngine? _owned;

  TileEngine get _engine => widget.engine ?? _owned!;

  /// The engine we currently hold a `_onEngineChanged` listener on.
  TileEngine? _attachedEngine;

  /// Per-frame driver for the fade-in: while any tile is mid-fade we keep
  /// repainting so the opacity actually animates (MapLibre keeps
  /// `triggerRepaint` alive while `hasRasterTransition`).
  late final Ticker _fadeTicker;

  /// Whether the fade ticker is currently running.
  bool _fadeActive = false;

  /// 上一帧的相机，用来判断"移动得有多快"。
  LatLng? _lastCenter;
  double? _lastZoom;

  @override
  void initState() {
    super.initState();
    if (widget.engine == null) {
      _owned = TileEngine(source: widget.source);
    }
    _attachEngine(_engine);
    _fadeTicker = createTicker(_onFadeTick);
  }

  /// Attach our repaint trigger to [engine], detaching from any previous one.
  void _attachEngine(TileEngine engine) {
    if (_attachedEngine == engine) return;
    _attachedEngine?.removeListener(_onEngineChanged);
    _attachedEngine = engine;
    engine.addListener(_onEngineChanged);
    engine.onCrossFadeStart = _startFade;
  }

  @override
  void didUpdateWidget(TileLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The engine instance may have changed (host injected / withdrew one):
    // re-attach the repaint trigger to whichever engine is now active.
    if (oldWidget.engine != widget.engine) {
      _attachEngine(_engine);
    }
    if (widget.engine != null) {
      // The host took over — retire ours, do not touch theirs.
      _retireOwned();
      return;
    }
    if (oldWidget.source != widget.source ||
        oldWidget.engine != widget.engine) {
      // Either the data changed, or the host withdrew its engine and we have
      // to start owning one again.
      _retireOwned();
      _owned = TileEngine(source: widget.source);
    }
  }

  /// Begin the per-frame repaint loop used by both self-fade and cross-fade.
  void _startFade() {
    if (!_fadeActive) {
      _fadeActive = true;
      _fadeTicker.start();
    }
  }

  /// A tile just decoded (or a transition just started): if anything is still
  /// animating, start the repaint loop. This also covers the stationary-load
  /// case — without a camera move the only thing that changes is the fade clock.
  void _onEngineChanged() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!_fadeActive &&
        (_engine.hasFadingTiles(now) || _engine.isCrossFading(now))) {
      _startFade();
    }
    // A tile that just finished loading must be painted even when its fade
    // window already elapsed (or the ticker missed the notification). Without
    // this the tile stays at its first-frame opacity until the camera moves.
    if (mounted) setState(() {});
  }

  /// One tick of the fade loop: repaint, and stop once everything has settled.
  void _onFadeTick(Duration _) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!_engine.hasFadingTiles(now) && !_engine.isCrossFading(now)) {
      _fadeActive = false;
      _fadeTicker.stop();
      // One last repaint to land every tile at full opacity.
      setState(() {});
      return;
    }
    setState(() {});
  }

  /// Drop the engine we own after the frame: the current `ListenableBuilder`
  /// is still attached to it while the tree rebuilds.
  void _retireOwned() {
    final old = _owned;
    if (old == null) return;
    // The listener was already moved off it by `_attachEngine` if the engine
    // instance changed; remove defensively so a disposed notifier is clean.
    old.removeListener(_onEngineChanged);
    if (_attachedEngine == old) _attachedEngine = null;
    _owned = null;
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  @override
  void dispose() {
    if (_fadeActive) _fadeTicker.stop();
    _fadeTicker.dispose();
    _attachedEngine?.removeListener(_onEngineChanged);
    _attachedEngine = null;
    _owned?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final engine = _engine;
    _updateFadeForMotion(camera);
    return RepaintBoundary(
      child: ListenableBuilder(
        listenable: engine,
        builder: (context, _) => CustomPaint(
          size: Size(camera.size.x, camera.size.y),
          painter: _TilePainter(
            engine: engine,
            // A foreign engine is owned by its caller: don't leave a retry
            // Timer pending on an object this layer must not dispose.
            scheduleRetry: widget.engine == null,
            mode: widget.mode,
            camera: camera,
            meshBuilder: _meshBuilder,
            onFadeNeeded: _startFade,
            // A live clock: changes on every rebuild so `shouldRepaint` keeps
            // redrawing through the fade-in window.
            fadeClock: DateTime.now().microsecondsSinceEpoch,
          ),
        ),
      ),
    );
  }

  /// 运动感知的淡入：每帧按相机位移判断，快就关掉淡入。
  ///
  /// 位移用经纬度差 × 当前每度像素数近似（球面/平面都够用，只为判断数量级）。
  /// 阈值 4px/帧：更慢的移动看不出拖影，保留淡入更柔和。
  void _updateFadeForMotion(MapCamera camera) {
    final last = _lastCenter;
    final lastZoom = _lastZoom;
    _lastCenter = camera.center;
    _lastZoom = camera.zoom;

    if (last == null || lastZoom == null) {
      _engine.fadeDurationOverrideMs = null;
      return;
    }
    final pxPerDeg = math.pow(2, camera.zoom).toDouble() * 256 / 360;
    final dxDeg = (camera.center.longitude - last.longitude).abs();
    final dyDeg = (camera.center.latitude - last.latitude).abs();
    final zoomPx = (camera.zoom - lastZoom).abs() * 256;
    final moved = (dxDeg + dyDeg) * pxPerDeg + zoomPx;
    _engine.fadeDurationOverrideMs = moved > 4 ? 0 : null;
  }
}

class _TilePainter extends CustomPainter {
  _TilePainter({
    required this.engine,
    required this.scheduleRetry,
    required this.mode,
    required this.camera,
    required this.meshBuilder,
    required this.fadeClock,
    this.onFadeNeeded,
  });

  final TileEngine engine;
  final bool scheduleRetry;
  final TileLayerMode mode;
  final MapCamera camera;
  final TileMeshBuilder meshBuilder;

  /// Starts the per-frame fade ticker if it is not already running.
  ///
  /// A tile can finish loading between engine notifications; without this the
  /// layer would paint it once at its initial (near-zero) fade opacity and
  /// never repaint, leaving the tile dark until the camera moves.
  final VoidCallback? onFadeNeeded;

  /// Monotonic clock passed in by the fade ticker. It changes on every
  /// repaint, so the canvas is redrawn (not just relaid out) during the
  /// fade-in window — without it `shouldRepaint` would see an unchanged
  /// camera/engine/mode and skip the frame.
  final int fadeClock;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    // 栅格层每帧的 Dart 侧成本：每个可见瓦片 `projectMesh` + 建 `Vertices` /
    // `ImageShader`。这块以前**没有计时**，报表里只有 MVT 的 `paint`——于是
    // 「静止 FPS 37 但 paint 只有 1 次/秒」这种矛盾就无从解释。
    final sw = PerfMetrics.start();
    try {
      _paintTiles(canvas, size);
    } finally {
      PerfMetrics.recordMesh(sw);
    }
  }

  void _paintTiles(Canvas canvas, Size size) {
    final source = engine.source;
    final scheme = source.scheme;

    // Wall clock for the self-fade-in (MapLibre `fadeDuration`). Computed
    // once per frame so every tile in this frame shares the same opacity
    // progress.
    final now = DateTime.now().millisecondsSinceEpoch;

    // Any tile still inside its fade window? If not, every tile is fully
    // opaque: never leave a loaded tile stuck at its initial ~0 opacity
    // because the ticker did not get started.
    final fading = engine.hasFadingTiles(now) || engine.isCrossFading(now);
    if (fading) onFadeNeeded?.call();

    // ── Camera ──────────────────────────────────────────────────────────────
    // The vendored `MapCamera` speaks in screen space for the globe and in
    // world space for the plane; the core speaks one language: a centre, a
    // zoom and a viewport. Both delegates use `worldSize = 256 · 2^zoom`
    // (the globe's circumference is exactly that), so the zoom maps over
    // unchanged and the magnification factor is identical in both modes.
    final state = CameraState(
      center: camera.center,
      zoom: camera.zoom,
      size: ViewportSize(size.width, size.height),
    );

    // ── Zoom selection (MapLibre `coveringZoomLevel`) ───────────────────────
    // No latitude factor: the globe must not shrink when the camera moves
    // towards the poles, and MapLibre's globe projection uses the same rule.
    final rawDesiredZ = TileSelector.coveringZoomLevel(state);
    // 交互期强制降数据层级（MapLibre overscaledZ）：瓦片数按 4^bias 下降，
    // mesh 投影成本同步下降；相机停下 120ms 后 TileEngine 清标记恢复细节。
    final desiredZ = engine.isInteracting
        ? math.max(source.minZoom, rawDesiredZ - TileEngine.interactionZoomBias)
        : rawDesiredZ;
    // The data level is clamped to what the source can deliver; the render
    // level is not — that gap *is* the overzoom magnification.
    final dataZoom = desiredZ.clamp(source.minZoom, source.maxZoom);

    final projector = mode == TileLayerMode.globe
        ? const OrthographicProjector()
        : const MercatorProjector();
    final geometry = mode == TileLayerMode.globe
        ? SphericalGeometry(
            projector: projector,
            scheme: scheme,
            meshBuilder: meshBuilder,
          )
        : AffineGeometry(scheme: scheme);

    // ── Selection ───────────────────────────────────────────────────────────
    // Window based (`TileSelector.visible`), then per-tile verification
    // against the actual projection — the same discipline as MapLibre's
    // `coveringTiles` + `isTileVisible`.
    final selection = TileSelector.select(
      projector: projector,
      camera: state,
      desiredZ: desiredZ,
      sourceMinZoom: source.minZoom,
      sourceMaxZoom: source.maxZoom,
      scheme: scheme,
    );

    // ── Cross-fade bookkeeping ───────────────────────────────────────────────
    // Record the data level of this frame. When it steps to a new level a
    // cross-fade begins, and the engine asks us (via `onCrossFadeStart`) to
    // keep repainting through the transition.
    engine.noteRenderZoom(camera.zoom, now);
    engine.noteDataZoom(dataZoom, now);
    final crossFading = engine.isCrossFading(now);
    final fromZoom = engine.crossFadeFromZoom;

    // ── Draw ────────────────────────────────────────────────────────────────
    canvas.save();
    if (mode == TileLayerMode.globe) {
      // The globe is a disc: everything outside the silhouette is off-map.
      final clip = projector.clipCircle(state);
      if (clip != null) {
        // `ui.Path` 没有 dispose()：native 内存只能等 GC finalizer。
        // 这里只建一个 Path，既用于裁剪也用于账本观测（不要重复分配）。
        final clipPath = Path()
          ..addOval(
            Rect.fromCircle(
              center: Offset(clip.center.x, clip.center.y),
              radius: clip.radius,
            ),
          );
        ResourceLedger.created(
          ResourceKind.path,
          'tile_layer.clipCircle',
          clipPath,
        );
        canvas.clipPath(clipPath);
      }
    } else {
      canvas.clipRect(Offset.zero & size);
    }

    engine.beginFrame();

    var drawn = 0;
    var missed = 0;
    final missDetails = <String>[];
    final frameDraws = <TileDraw>[];

    if (crossFading &&
        fromZoom != null &&
        fromZoom >= source.minZoom &&
        fromZoom <= source.maxZoom) {
      // ── Cross-fade: old level (parent) under the new level (child) ────────
      // Draw the *previous* data level first at full opacity — it is the
      // settled view the user just saw. Then draw the current level on top,
      // rising 0→1 over the transition, so the parent→child swap blends
      // instead of hard-popping (MapLibre's `u_fade_t`).
      final fromSelection = TileSelector.select(
        projector: projector,
        camera: state,
        desiredZ: fromZoom,
        sourceMinZoom: source.minZoom,
        sourceMaxZoom: source.maxZoom,
        scheme: scheme,
      );
      for (final key in fromSelection.tiles) {
        for (final draw in engine.drawsFor(key, fromZoom)) {
          geometry.drawTile(canvas, draw, camera: state, opacity: 1);
          engine.markRendered(draw.sourceKey);
        }
      }

      final t = engine.crossFadeProgressAt(now);
      for (final key in selection.tiles) {
        final draws = engine.drawsFor(key, dataZoom);
        if (draws.isEmpty) {
          missed++;
          if (missDetails.length < 5) {
            missDetails.add('${key.z}/${key.x}/${key.y}');
          }
          continue;
        }
        for (final draw in draws) {
          // Self fade-in × cross-fade progress.
          final opacity =
              fading ? engine.fadeOpacity(draw.image, now) * t : 1.0;
          geometry.drawTile(canvas, draw, camera: state, opacity: opacity);
          engine.markRendered(draw.sourceKey);
          frameDraws.add(draw);
          drawn++;
        }
      }

      if (mode == TileLayerMode.globe) {
        for (final cap in engine.capDraws(camera: state, dataZoom: dataZoom)) {
          final opacity =
              fading ? engine.fadeOpacity(cap.image, now) * t : 1.0;
          geometry.drawCap(canvas, cap, camera: state, opacity: opacity);
          engine.markRendered(cap.sourceKey);
        }
      }
    } else {
      // ── Same level: previous frame as underlay, current with self-fade ────
      // The previous frame is painted underneath, so a pan never flashes
      // black. Only tiles of the *current* data level are reused: a different
      // level would carry a different magnification. The underlay is kept at
      // full opacity — it is the "previous frame", not a fresh load.
      for (final draw in engine.previousDraws) {
        if (draw.geoKey.z != dataZoom) continue;
        geometry.drawTile(canvas, draw, camera: state, opacity: 1);
      }

      for (final key in selection.tiles) {
        final draws = engine.drawsFor(key, dataZoom);
        if (draws.isEmpty) {
          missed++;
          if (missDetails.length < 5) {
            missDetails.add('${key.z}/${key.x}/${key.y}');
          }
          continue;
        }
        for (final draw in draws) {
          // Self fade-in: a freshly decoded tile rises 0→1 over
          // [TileEngine.fadeDurationMs] while the underlay shows through.
          final opacity = fading ? engine.fadeOpacity(draw.image, now) : 1.0;
          geometry.drawTile(canvas, draw, camera: state, opacity: opacity);
          engine.markRendered(draw.sourceKey);
          frameDraws.add(draw);
          drawn++;
        }
      }

      // ── Polar caps ────────────────────────────────────────────────────────
      // Web Mercator stops at ±85.05°; the cap fills the remaining wedge up to
      // the pole. Only the globe has a pole, and only mercator has a blind spot.
      if (mode == TileLayerMode.globe) {
        for (final cap in engine.capDraws(
          camera: state,
          dataZoom: dataZoom,
        )) {
          final opacity = fading ? engine.fadeOpacity(cap.image, now) : 1.0;
          geometry.drawCap(canvas, cap, camera: state, opacity: opacity);
          // The cap samples a real tile: protect it from eviction like any other
          // tile that was on screen this frame.
          engine.markRendered(cap.sourceKey);
        }
      }
    }

    canvas.restore();

    // 本帧创建的 `Vertices` 到此才释放：帧已提交，引擎已经把它们拷进自己的
    // 显示列表，这时 dispose 既安全又不会拖到 Dart GC（native 内存 GC 看不见）。
    if (geometry.pendingDispose.isNotEmpty) {
      final pending = List.of(geometry.pendingDispose);
      geometry.pendingDispose.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final entry in pending) {
          entry.vertices.dispose();
          PerfMetrics.recordVerticesDispose();
          ResourceLedger.released(ResourceKind.vertices, entry.site);
        }
      });
    }

    // ── Frame bookkeeping ───────────────────────────────────────────────────
    engine.commitFrame(frameDraws);

    // 本帧仍有缺失瓦片 → 安排一次退避重绘自愈：冷启动时源可能还没就绪，
    // 首批请求失败后若不主动触发重绘，就要等用户拖动才会再请求（黑屏）。
    if (scheduleRetry) engine.scheduleRetryIfNeeded(hasMissing: missed > 0);

    GeoDiagnostics.frame(
      '[geo_map:frame] mode=${mode.name} dataZ=$dataZoom '
      'renderZ=$desiredZ visible=${selection.tiles.length} drawn=$drawn '
      'missed=$missed img=${engine.imageCount} pend=${engine.pendingCount} '
      'q=${engine.queuedCount} inflight=${engine.inFlight} '
      'c=${camera.center.latitude.toStringAsFixed(1)},'
      '${camera.center.longitude.toStringAsFixed(1)} '
      'z${camera.zoom.toStringAsFixed(2)}',
    );
    if (missDetails.isNotEmpty) {
      GeoDiagnostics.missDetail('[geo_map:miss] ${missDetails.join(' ')}');
    }
  }

  @override
  bool shouldRepaint(covariant _TilePainter oldDelegate) =>
      oldDelegate.camera != camera ||
      oldDelegate.engine != engine ||
      oldDelegate.scheduleRetry != scheduleRetry ||
      oldDelegate.mode != mode ||
      oldDelegate.fadeClock != fadeClock;
}
