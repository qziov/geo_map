/// Vector-tile (MVT) rendering layer.
///
/// Pipeline, mirroring MapLibre but adapted to Canvas:
///
/// 1. **Cover** — `TileSelector.select` picks the tiles the viewport needs,
///    with the source's min/max zoom and overzoom state (same core code the
///    raster layer uses).
/// 2. **Fetch + decode** — the injected [GeoTileSource] returns pbf bytes;
///    `decodeMvtTile` parses them once and the result is cached per tile.
///    Transient failures are retried after a TTL instead of being blacklisted.
/// 3. **Bucket** — each source layer is classified into fill polygons (outer +
///    holes) and polylines at decode time, so painting does no geometry work.
/// 4. **Batch** — all features of one style layer that share a paint value are
///    merged into a single `Path` and drawn with one `drawPath`. That is the
///    Canvas equivalent of MapLibre's "one vertex buffer, one draw call per
///    layer": constant paint collapses to one path, data-driven paint groups
///    by resolved color.
/// 5. **Repeat** — on the flat map a tile is drawn once per world copy that
///    intersects the viewport (`visibleWorldCopies`, mirroring MapLibre's
///    `getVisibleUnwrappedCoordinates`), so panning past ±180° keeps showing
///    data instead of empty space.
///
/// Coordinates: buckets are normalized to the tile's `[0,1]` square. On the
/// flat map a tile is an affine parallelogram, so points are mapped with a
/// per-tile basis built from the NW corner and the constant tile span. On the
/// globe a tile is a curved quad, so points go through
/// `mvtTilePointToLatLng` + the orthographic projector, and the bucket is
/// pre-split on a tile-space grid (`subdivideTilePolyline`) so those points are
/// dense enough for the curvature to show.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:geo_map_core/geo_map_core.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import '../camera/projection_mode.dart' show isFlatProjection;
import '../diagnostics/perf_metrics.dart' show PerfMetrics;
import '../diagnostics/perf_probe.dart' show PerfProbe;
import '../diagnostics/resource_ledger.dart';
import '../engine/tile_engine.dart' show TileEngine;
import 'mvt_decode_pool.dart';
import 'mvt_tile_store.dart';
import '../globe/tile_source.dart' show HttpTileSource;
import '../vendor/flutter_map_camera/flutter_map_camera.dart';
import '../globe/image_overlay.dart' show ImageSource, paintImageOverlay;
import '../region/region_clip.dart' show RegionClipCache;
import '../region/region_policy.dart' show RegionFeatureTest, RegionPolicy;
import 'sprite_atlas.dart';
import 'style_controller.dart';
import 'symbol_painter.dart';
import 'symbol_style.dart';

/// What the layer is currently doing, for a debug HUD.
///
/// [dataZoom] is the level tiles are fetched at (0..source.maxZoom), which is
/// `round(camera zoom)` — not the continuous camera zoom the HUD usually shows.
/// [readyCount] / [tileCount] say how many visible tiles are decoded, and
/// [lastStatusCode] surfaces the transport status when the source is HTTP.
///
/// [firstFailed] names the tile behind [failedCount] (`z/x/y · status`). Without
/// it a "one tile failed" report is not diagnosable — the key is what tells you
/// whether it is an edge tile, an out-of-range coordinate or a rate limit.
class MvtDiagnostics {
  const MvtDiagnostics({
    required this.dataZoom,
    required this.tileCount,
    required this.readyCount,
    required this.failedCount,
    this.lastStatusCode,
    this.firstFailed,
  });

  final int dataZoom;
  final int tileCount;
  final int readyCount;
  final int failedCount;
  final int? lastStatusCode;
  final String? firstFailed;

  @override
  bool operator ==(Object other) =>
      other is MvtDiagnostics &&
      other.dataZoom == dataZoom &&
      other.tileCount == tileCount &&
      other.readyCount == readyCount &&
      other.failedCount == failedCount &&
      other.lastStatusCode == lastStatusCode &&
      other.firstFailed == firstFailed;

  @override
  int get hashCode => Object.hash(dataZoom, tileCount, readyCount, failedCount,
      lastStatusCode, firstFailed);

  @override
  String toString() => 'MvtDiagnostics(z$dataZoom, $readyCount/$tileCount, '
      'failed $failedCount${firstFailed == null ? '' : ' ($firstFailed)'}, '
      'http $lastStatusCode)';
}

/// 一个被查询命中的点要素（对标 MapLibre `querySourceFeatures` 的单条返回）。
///
/// 位置是瓦片坐标反投影出的 [LatLng]（tile→latlng 与渲染走同一套公式，
/// 不会出现"图标画在 A 处、查询命中在 B 处"的偏差）。[properties] 是原始
/// MVT 属性（键值未做类型转换前的 `Object?`），业务侧按自己的字段名取用。
class MvtFeatureHit {
  const MvtFeatureHit({required this.position, required this.properties});

  /// 要素的地理位置（点要素为唯一坐标）。
  final LatLng position;

  /// 原始属性表（MVT 语义：string/number/boolean，缺省即无此键）。
  final Map<String, Object?> properties;

  /// 按名取字符串属性（非字符串值返回 `null`，业务侧不必自己判型）。
  String? string(String key) {
    final value = properties[key];
    return value is String ? value : null;
  }

  /// 按名取数值属性（非数值值返回 `null`）。
  num? number(String key) {
    final value = properties[key];
    return value is num ? value : null;
  }
}

/// Vector tiles rendered through a [StyleSpec].
///
/// Transport is injected as a [GeoTileSource] so the same layer works with
/// HTTP, MBTiles or a test fixture.
class MvtVectorLayer extends StatefulWidget {
  const MvtVectorLayer({
    super.key,
    required this.source,
    this.style,
    this.controller,
    this.opacity = 1.0,
    this.maxCachedTiles = 256,
    this.renderWorldCopies = true,
    this.sprite,
    this.imageSources,
    this.onDiagnostics,
    this.onFeaturesChanged,
    this.sourceLayer,
    this.regionNotifier,
    this.regionPolicy = RegionPolicy.standard,
  }) : assert(style != null || controller != null,
            'provide either style or controller');

  final GeoTileSource source;

  /// A static style. Ignored when [controller] is provided.
  final StyleSpec? style;

  /// A runtime style controller (M1.4); the layer rebuilds on notify.
  final GeoStyleController? controller;

  final double opacity;

  /// 解码缓存上限。
  ///
  /// 高缩放一屏就有 60~90 块，加上平移历史，160 太小——设备实测恒满
  /// （`cache 160/160`）且累计淘汰 818 次，其中 20 次淘汰的是**仍在屏幕上**的
  /// 瓦片，导致反复重取 + 重解（`decode ×1138`）。每块解码后约 30~60KB，
  /// 256 大约是 12MB，手机上可接受。
  final int maxCachedTiles;

  /// Draw the world once per visible copy when panning past ±180°.
  ///
  /// Defaults to `true` (MapLibre's `renderWorldCopies`). Set `false` for a
  /// fixed single-world view: off-screen data is clipped instead of repeated.
  final bool renderWorldCopies;

  /// Runtime images behind `raster` layers (A2). When a controller is used its
  /// registry wins; this field also lets a static style supply images directly.
  final Map<String, ImageSource>? imageSources;

  /// Icons for `icon-image`; without one the labels are still drawn.
  final SpriteAtlas? sprite;

  /// Called after a frame when the diagnostics change (for a debug HUD).
  final ValueChanged<MvtDiagnostics>? onDiagnostics;

  /// 视口内点要素查询（对标 MapLibre `querySourceFeatures`）。
  ///
  /// 每帧解码缓存有变 / 相机平移缩放后，把 [sourceLayer] 的**已解码点要素**
  /// 反投影成 [MvtFeatureHit] 列表（跨瓦片按坐标去重）推给调用方。业务侧
  /// （如 VOR/NDB 信息卡、des 中点标注）据此自绘 marker，不用弹窗。
  ///
  /// 只在图层自身 build（相机变 / 瓦片到）时推送，相机静止且无新瓦片时不重复
  /// 推送，与 `onDiagnostics` 同走 postFrame 语义（不在 build 中改状态）。
  final ValueChanged<List<MvtFeatureHit>>? onFeaturesChanged;

  /// [onFeaturesChanged] 查询的目标 source-layer 名（MVT 里的 `layer.name`，
  /// 如 `'airwayRoutes'`）。未提供 [onFeaturesChanged] 时本字段无意义。
  final String? sourceLayer;

  /// Optional region notifier. Tile selection is restricted to tiles whose
  /// geographic bounds intersect the region bbox; precise per-feature clipping
  /// remains a raster/GeoJSON-level capability.
  final ValueNotifier<RegionSnapshot>? regionNotifier;

  /// Per-layer region semantics (see [RegionPolicy]).
  final RegionPolicy regionPolicy;

  @override
  State<MvtVectorLayer> createState() => _MvtVectorLayerState();
}

class _MvtVectorLayerState extends State<MvtVectorLayer> {
  /// Maximum requests in flight. The public demo tile server rate-limits
  /// bursts, so the edge tiles used to fail and never come back.
  static const int _maxConcurrent = 6;

  /// 解码缓存是**按 source 共享**的（见 [MvtTileStore]）。
  ///
  /// 同一份 MBTiles 上叠两个 `MvtVectorLayer`（国界模式下 underlay + 交互层）
  /// 时，两个图层共用同一份 `decoded` / `pending` / `retryAfter`：解码一次、
  /// 各自按自己的样式画。下面的 getter 只是给它起短名字，调用点不用改。
  late MvtTileStore<_DecodedTile> _store;

  Map<TileKey, _DecodedTile> get _decoded => _store.decoded;
  Set<TileKey> get _pending => _store.pending;
  Map<TileKey, DateTime> get _retryAfter => _store.retryAfter;
  Map<TileKey, int> get _failures => _store.failures;
  Map<TileKey, int?> get _failureStatus => _store.failureStatus;
  Set<TileKey> get _fallback => _store.fallback;
  Set<TileKey> get _knownEmpty => _store.knownEmpty;
  Set<TileKey> get _everDecoded => _store.everDecoded;
  int get _inFlight => _store.inFlight;
  set _inFlight(int value) => _store.inFlight = value;

  /// 填充网格的顶点缓冲池：painter 每帧新建，缓冲必须活在这里才能跨帧复用。
  final _FillMeshBatcher _fillBatcher = _FillMeshBatcher();

  /// 线的顶点批次（与填充分开：线的 AA 设置不同，不能混进同一个 drawVertices）。
  final _FillMeshBatcher _lineBatcher = _FillMeshBatcher();

  /// 选片结果跨帧复用：瓦片到达只 bump `_revision`，相机和源范围都没变时
  /// 没必要重跑整轮 `TileSelector.select`（设备实测 sel 8.2 ms/次）。
  final TileSelectionCache _selectionCache = TileSelectionCache();

  int _revision = 0;
  Timer? _retryTimer;
  MvtDiagnostics? _lastDiag;

  /// 上一次推送 [MvtFeatureHit] 时的相机与解码缓存 revision：两者都没变就不推。
  MapCamera? _featureQueryCamera;
  int? _featureQueryRevision;

  /// 本帧的可见瓦片集合（`selection.tiles` 的镜像）。
  ///
  /// 只用于**诊断**：淘汰缓存时判断"这块瓦片是不是还在屏幕上"，从而区分
  /// "正常淘汰历史"与"踢掉正在用的瓦片"（后者会导致反复重取重解）。
  final Set<TileKey> _visibleNow = <TileKey>{};

  /// 样式里是否还有 symbol 层（决定解码后要不要保留原始要素）。
  bool _needsSymbolTiles = true;

  /// 重新判断"要不要保留原始要素"；由不需要变成需要时，已解码的瓦片里没有
  /// 原始要素了，只能清缓存重解（一次性成本，换来平时的内存减半）。
  void _syncTileRetention(StyleSpec spec) {
    final needs = spec.layers.any((layer) => layer.type == 'symbol');
    if (needs == _needsSymbolTiles) return;
    _needsSymbolTiles = needs;
    if (needs) {
      // 旧瓦片没有 tile，符号永远建不出来 → 清掉重解。
      _decoded.clear();
      _revision++;
    }
  }

  /// LOD 参数（tile 空间），编译期算一次，后续每次解码复用。
  ///
  /// 瓦片按定义始终 256px 宽（球面 `radius = 256·2^z / 2π`），所以"亚像素"
  /// 换算到 tile 空间是**与 z 无关的常数**。overzoom 会把误差按 `2^k` 放大，
  /// 这里按 1× 取值。
  static const double _tilePx = 256.0;
  static final double _minFeature = _kLodMinFeaturePx / _tilePx;
  static final double _minArea = _minFeature * _minFeature;

  /// 抽稀容差（屏幕像素）。**按 z 分档**：z >= 6 放宽到 0.75px。
  ///
  /// 容差换算到 tile 空间是常数（瓦片恒 256px），但"同样的 0.75px"在高 z 下抹掉的
  /// 是更细碎的拐点，观感损失小；低 z 的海岸线本来就被放大展示，0.5px 更稳。
  static double _lodSimplifyPx(int z) => z >= 6 ? 0.75 : _kLodSimplifyPx;

  @override
  void initState() {
    super.initState();
    _attachStore();
    MvtDecodePool.instance.acquire();
  }

  /// 取用（或新建）该 source 的共享缓存，并把本图层的可见集合注册进去。
  void _attachStore() {
    _store = MvtTileStore.acquire<_DecodedTile>(
      widget.source,
      cap: widget.maxCachedTiles,
    );
    _store.visibleSets.add(_visibleNow);
    _store.addListener(_onStoreChanged);
  }

  void _detachStore() {
    _store.removeListener(_onStoreChanged);
    _store.visibleSets.remove(_visibleNow);
    MvtTileStore.release(_store);
  }

  /// 共享缓存有变（任一图层解码完成 / 失败）→ 两个图层都要重建。
  void _onStoreChanged() {
    if (mounted) setState(() => _revision++);
  }

  @override
  void didUpdateWidget(covariant MvtVectorLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      // 只换 store，**不能** clear：那是另一个图层正在用的共享缓存。
      _detachStore();
      _attachStore();
      // 新源的 zoom 范围/方案可能不同，旧选片不能复用。
      _selectionCache.clear();
      _retryTimer?.cancel();
      _retryTimer = null;
      // 换了 source，已推送的要素列表作废：重置记录，下一帧强制重查。
      _featureQueryCamera = null;
      _featureQueryRevision = null;
      _revision++;
    } else if (oldWidget.maxCachedTiles != widget.maxCachedTiles &&
        widget.maxCachedTiles > _store.cap) {
      _store.cap = widget.maxCachedTiles;
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _detachStore();
    _selectionCache.clear();
    MvtDecodePool.instance.release();
    super.dispose();
  }

  /// 祖先/回退瓦片的优先级：比任何真实瓦片都大（越小越急）。
  static const double _kLowPriority = 1e9;

  /// 按「离屏心距离」发请求。
  ///
  /// 解码 worker 是串行的，**谁先进队列谁先画出来**。一次涌入几十块瓦片时若按
  /// `selection.tiles` 的原始顺序发，屏幕正中那块可能排在最后，观感就是"中间的
  /// 洞最后才补上"。
  ///
  /// 距离用**瓦片坐标**算（`(x+0.5, y+0.5)` 与相机瓦片坐标的平方距离），不投影：
  /// 同层瓦片在平面/球面上都与屏幕距离单调相关，而投影每条边要算 4 个顶点。
  void _requestTiles(List<TileKey> tiles, MapCamera camera, int dataZoom) {
    if (tiles.isEmpty) return;
    if (tiles.length == 1) {
      _ensureTile(tiles.first);
      return;
    }
    final n = (1 << dataZoom).toDouble();
    final camX = (camera.center.longitude + 180) / 360 * n;
    final camY = mercatorTAt(camera.center.latitude) * n;
    final prioritized = <(TileKey, double)>[
      for (final key in tiles) (key, _centerDistanceSq(key, camX, camY)),
    ]..sort((a, b) => a.$2.compareTo(b.$2));
    for (final (key, priority) in prioritized) {
      // Fire-and-forget; guards prevent duplicate requests and setState happens
      // when bytes arrive, not during build.
      _ensureTile(key, priority: priority);
    }
  }

  static double _centerDistanceSq(TileKey key, double camX, double camY) {
    final dx = key.x + 0.5 - camX;
    final dy = key.y + 0.5 - camY;
    return dx * dx + dy * dy;
  }

  Future<void> _ensureTile(TileKey key, {double priority = 0}) async {
    if (_decoded.containsKey(key) || _pending.contains(key)) return;

    final now = DateTime.now();
    final until = _retryAfter[key];
    if (until != null) {
      if (now.isBefore(until)) return;
      _retryAfter.remove(key);
    }
    if (_inFlight >= _maxConcurrent) return;

    _pending.add(key);
    _inFlight++;
    try {
      // fetch 与 decode 分开计时：fetch 是**往返延迟**（含事件循环排队），
      // decode 在 worker isolate 上。真正的 CPU 成本（sqlite 读 + gzip）由
      // `MbtilesTileSource.fetch` 内部单独记 `sqlite`——三者口径不同，
      // 混成一个数就看不出该优化哪边。
      final fetchSw = PerfMetrics.start();
      final result = await widget.source.fetch(key.z, key.x, key.y);
      PerfMetrics.recordFetch(fetchSw);
      if (!mounted) return;
      final bytes = result.bytes;
      if (result.isOk && bytes != null) {
        // 解码 + bucket + 抽稀 + 三角化 一起交给常驻 worker：主 isolate 不再
        // 参与几何构建，瓦片成批到达时也不会连着卡几十毫秒（原来每块瓦片
        // 还要单独 spawn 一个 isolate）。
        final decodeSw = PerfMetrics.start();
        final payload = await MvtDecodePool.instance.decode(
          bytes: bytes,
          z: key.z,
          x: key.x,
          y: key.y,
          simplifyTolerance: _lodSimplifyPx(key.z) / _tilePx,
          minArea: _minArea,
          minLength: _minFeature,
          priority: priority,
        );
        PerfMetrics.recordDecode(decodeSw);
        if (!mounted) return;
        // null = 请求在排队时被取消（视野已经转过去了），直接放弃这块。
        if (payload == null) return;
        _decoded[key] = _DecodedTile.fromPayload(
          payload,
          keepTile: _needsSymbolTiles,
        );
        if (!_everDecoded.add(key)) PerfMetrics.recordDecodeRepeat();
        _failures.remove(key);
        _failureStatus.remove(key);
        _fallback.remove(key);
        _knownEmpty.remove(key);
        while (_decoded.length > _store.cap) {
          // 淘汰优先踢**当前不可见**的瓦片（按插入顺序里最早的那个）。
          //
          // 原先是纯 FIFO：设备实测累计淘汰 818 次，其中 20 次踢的是仍在屏幕上
          // 的瓦片 → 下一帧又发现"没加载" → 重新 fetch + decode，形成循环
          // （`decode ×1138` 而视野里只有 82 块）。这里只改"选谁"，不改容量语义。
          TileKey? victim;
          for (final key in _decoded.keys) {
            // 注意是**跨图层**判可见：另一个图层还看着的瓦片同样不能踢。
            if (!_store.isVisibleAnywhere(key)) {
              victim = key;
              break;
            }
          }
          // 全都可见（视野比容量还大）：退让，仍踢最早的那块。
          victim ??= _decoded.keys.first;
          _decoded.remove(victim);
          PerfMetrics.recordCacheEviction(
            stillVisible: _store.isVisibleAnywhere(victim),
          );
        }
        _store.notifyTileChanged();
      } else {
        _recordFailure(key, notFound: result.isNotFound);
      }
    } catch (_) {
      _recordFailure(key, notFound: false);
    } finally {
      _pending.remove(key);
      _inFlight--;
    }
  }

  /// Records a failure and schedules the next attempt on a doubling curve.
  ///
  /// A fixed one-second retry against a rate-limited server is what turned one
  /// bad tile into a permanent hole: every tick re-hit the limit and the tile
  /// never loaded. [tileRetryDelay] backs off instead.
  void _recordFailure(TileKey key, {required bool notFound}) {
    final attempts = (_failures[key] ?? 0) + 1;
    _failures[key] = attempts;
    _failureStatus[key] = widget.source is HttpTileSource
        ? (widget.source as HttpTileSource).lastStatusCode
        : null;
    // notFound（404 / MBTiles 无该行）是**确定性的"不存在"**，不是暂时的失败：
    // 记入 known-empty，分辨率规划把它当作"已解析的空瓦片"（画空），不再用
    // 粗层级祖先占位——矢量线条盖不住占位线，否则海洋瓦片的永久祖先占位会以
    // 简化重影的形式叠在精细海岸线下方。
    if (notFound) _knownEmpty.add(key);
    final delay = tileRetryDelay(
      attempts,
      baseMs: notFound
          ? GeoEngineTuning.notFoundTtlMs
          : GeoEngineTuning.networkFailureTtlMs,
    );
    _retryAfter[key] = DateTime.now().add(delay);
    _ensureRetryTimer();
    // Kick the next queued tile now instead of waiting for the retry tick.
    if (mounted) _store.notifyTileChanged();
  }

  /// `z/x/y · 429 · attempt 3` for the HUD.
  String _describeFailure(TileKey key) {
    final status = _failureStatus[key];
    final attempts = _failures[key] ?? 1;
    final buffer = StringBuffer(key.toString());
    if (status != null) buffer.write(' · $status');
    if (attempts > 1) buffer.write(' · try $attempts');
    return buffer.toString();
  }

  /// Polls once a second while any tile is waiting for its retry window; the
  /// TTL itself decides which tiles actually get re-requested.
  void _ensureRetryTimer() {
    _retryTimer ??= Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_retryAfter.isEmpty) {
        timer.cancel();
        _retryTimer = null;
        return;
      }
      // 只在**确有瓦片到期**时才触发重绘。
      //
      // 旧实现每秒无条件 `setState(() => _revision++)`：只要还有失败瓦片在退避
      // （`knownEmpty` 的 TTL 是 30s，甚至永久），画面静止时也会每秒全量重绘一次。
      // 设备实测每次 129ms、静置 FPS 从 60 掉到 37——纯粹是定时器在自我折腾。
      final now = DateTime.now();
      var due = false;
      for (final until in _retryAfter.values) {
        if (!until.isAfter(now)) {
          due = true;
          break;
        }
      }
      if (!due) return;
      setState(() => _revision++);
    });
  }

  @override
  Widget build(BuildContext context) {
    final camera = MapCamera.of(context);
    final size = camera.nonRotatedSize;
    if (size.x <= 0 || size.y <= 0) return const SizedBox.shrink();

    final controller = widget.controller;
    if (controller == null) {
      return _timedLayerWith(camera, widget.style!);
    }
    return AnimatedBuilder(
      animation: controller,
      // Revision-cached spec: unchanged style keeps its identity, so
      // `_MvtPainter.shouldRepaint` does not repaint on every rebuild.
      builder: (_, __) => _timedLayerWith(camera, controller.spec),
    );
  }

  /// 包一层计时：`build` 里"选片 + 回退解析"占多少，决定要不要把它挪出 build。
  Widget _timedLayerWith(MapCamera camera, StyleSpec spec) {
    final sw = PerfMetrics.start();
    try {
      return _layerWith(camera, spec);
    } finally {
      PerfMetrics.recordSelect(sw);
    }
  }

  Widget _layerWith(MapCamera camera, StyleSpec spec) {
    _syncTileRetention(spec);
    final flat = isFlatProjection(camera.projectionDelegate);
    final projector =
        flat ? const MercatorProjector() : const OrthographicProjector();
    // When a style controller is driving this layer, read the live image
    // registry from it (refreshed on every notify) rather than the parent's
    // static `imageSources` snapshot — otherwise newly registered raster images
    // would not reach the painter.
    final imageSources = widget.controller?.imageSources ?? widget.imageSources;
    final state = CameraState(
      center: camera.center,
      zoom: camera.zoom,
      size: ViewportSize(camera.nonRotatedSize.x, camera.nonRotatedSize.y),
    );

    final rawDesiredZ = TileSelector.coveringZoomLevel(state);
    // 与栅格层同步：交互期降数据层级，减少 MVT 解码/绘制量；停下后自动恢复。
    final desiredZ = TileEngine.cameraInteracting
        ? math.max(
            widget.source.minZoom, rawDesiredZ - TileEngine.interactionZoomBias)
        : rawDesiredZ;
    final selection = _selectionCache.select(
      projector: projector,
      camera: state,
      desiredZ: desiredZ,
      sourceMinZoom: widget.source.minZoom,
      sourceMaxZoom: widget.source.maxZoom,
    );
    // Region ROI: keep only tiles whose geographic bbox intersects the region.
    // This runs *after* the viewport selection cache, so the cache key stays
    // camera-only; a region change simply re-filters the same selection.
    var visibleTiles = selection.tiles;
    final region = widget.regionNotifier?.value;
    if (region != null && region.enabled && widget.regionPolicy.tileRoi) {
      final grid = TileGrid.of(widget.source.scheme, selection.dataZoom);
      visibleTiles = selection.tiles.where((key) {
        final tileBounds = GeoBounds(
          south: grid.south(key.y),
          west: grid.west(key.x),
          north: grid.north(key.y),
          east: grid.east(key.x),
        );
        return region.intersectsBounds(tileBounds);
      }).toList(growable: false);
    }
    final effectiveSelection = TileSelection(
      desiredZ: selection.desiredZ,
      dataZoom: selection.dataZoom,
      renderZoom: selection.renderZoom,
      tiles: visibleTiles,
    );

    _visibleNow
      ..clear()
      ..addAll(effectiveSelection.tiles);
    // 快速旋转/拖动时，队列里堆的多是"已经转过去"的瓦片。不丢的话它们把
    // worker 占满，前缘真正需要的瓦片排在后面——表现就是"转到哪儿，哪儿半天
    // 才补上"。保留：当前视野内 + 补洞用的祖先。
    if (MvtDecodePool.instance.pendingRequests > 6) {
      MvtDecodePool.instance.cancelStale(
        (z, x, y) =>
            _visibleNow.contains(TileKey(z, x, y)) ||
            _fallback.contains(TileKey(z, x, y)),
      );
    }
    _requestTiles(effectiveSelection.tiles, camera, effectiveSelection.dataZoom);

    // What this frame can actually draw. Resolving here (instead of inside the
    // painter) is what lets us answer the follow-up question: for the tiles with
    // nothing at all, should a coarser tile be fetched so the gap gets covered?
    final draw = resolveVectorDrawTiles(
      visible: effectiveSelection.tiles,
      isLoaded: _decoded.containsKey,
      isKnownEmpty: _knownEmpty.contains,
      sourceMinZoom: widget.source.minZoom,
      sourceMaxZoom: widget.source.maxZoom,
      scheme: widget.source.scheme,
    );
    for (final ancestor in planAncestorRequests(
      // Only a tile that was actually requested can be "missing": one still
      // queued behind the concurrency cap is late, not lost (MapLibre's
      // `parentWasRequested`). A fallback ancestor that failed counts as
      // missing too, so the ascent keeps climbing one level per pass.
      missing: [
        ...draw.missing.where(
          (key) => _pending.contains(key) || _retryAfter.containsKey(key),
        ),
        ..._fallback.where(_retryAfter.containsKey),
      ],
      isAvailable: (key) => _decoded.containsKey(key) || _pending.contains(key),
      sourceMinZoom: widget.source.minZoom,
    )) {
      _fallback.add(ancestor);
      // 祖先瓦片只是"补洞"的垫底内容，永远排在真实瓦片后面。
      _ensureTile(ancestor, priority: _kLowPriority);
    }

    _reportDiagnostics(effectiveSelection);
    _pushFeatureHits(camera);

    // 性能报表的就绪度/缓存占用。不挂在 onDiagnostics 上：那个回调是可选的，
    // 而报表要能独立工作（示例里就不传回调）。
    if (PerfMetrics.enabled) {
      var ready = 0;
      for (final key in effectiveSelection.tiles) {
        if (_decoded.containsKey(key)) ready++;
      }
      PerfMetrics.recordTiles(
        ready: ready,
        total: effectiveSelection.tiles.length,
      );
      PerfMetrics.recordCache(
        entries: _decoded.length,
        cap: widget.maxCachedTiles,
      );
    }

    return PerfProbe(
        label: 'mvt',
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _MvtPainter(
              style: spec,
              camera: camera,
              drawTiles: draw,
              decoded: _decoded,
              revision: _revision,
              opacity: widget.opacity,
              sprite: widget.sprite,
              renderWorldCopies: widget.renderWorldCopies,
              sourceMinZoom: widget.source.minZoom,
              sourceMaxZoom: widget.source.maxZoom,
              scheme: widget.source.scheme,
              imageSources: imageSources,
              regionNotifier: widget.regionNotifier,
              regionPolicy: widget.regionPolicy,
              fillBatcher: _fillBatcher,
          lineBatcher: _lineBatcher,
            ),
            child: const SizedBox.expand(),
          ),
        ));
  }

  void _reportDiagnostics(TileSelection selection) {
    final callback = widget.onDiagnostics;
    if (callback == null) return;
    var ready = 0;
    var failed = 0;
    String? firstFailed;
    for (final key in selection.tiles) {
      if (_decoded.containsKey(key)) {
        ready++;
      } else if (_retryAfter.containsKey(key)) {
        failed++;
        firstFailed ??= _describeFailure(key);
      }
    }
    final source = widget.source;
    final diag = MvtDiagnostics(
      dataZoom: selection.dataZoom,
      tileCount: selection.tiles.length,
      readyCount: ready,
      failedCount: failed,
      lastStatusCode: source is HttpTileSource ? source.lastStatusCode : null,
      firstFailed: firstFailed,
    );
    if (diag == _lastDiag) return;
    _lastDiag = diag;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) callback(diag);
    });
  }

  /// 把当前视口内 [MvtFeatureHit] 推给业务层（`querySourceFeatures` 的 Flutter 等价物）。
  ///
  /// 数据源是**已解码缓存**（`_decoded`），不是整库扫描：只有屏幕上（含补洞
  /// 祖先）的瓦片参与，所以查询成本与视口大小成正比，与 251MB 全量无关。
  /// 与渲染同一批瓦片、同一套反投影公式（`mvtTilePointToLatLng`），marker
  /// 位置与图标位置天然对齐。
  ///
  /// 推送时机 = build 后（postFrame），且仅在**相机变化**或**解码缓存变化**
  /// （`_revision`）时推；去重后内容不变的帧不推。
  void _pushFeatureHits(MapCamera camera) {
    final callback = widget.onFeaturesChanged;
    if (callback == null) return;
    final sourceLayer = widget.sourceLayer;
    if (sourceLayer == null) return;

    // 相机变（平移/缩放/旋转）或解码缓存变（新瓦片到）才推；都不变的帧跳过。
    // 两个都要查：首屏相机不动、瓦片陆续解码完成时，marker 也要跟着补全。
    final lastCamera = _featureQueryCamera;
    final cameraChanged = lastCamera == null || lastCamera != camera;
    final revisionChanged = _featureQueryRevision != _revision;
    if (!cameraChanged && !revisionChanged) return;
    _featureQueryCamera = camera;
    _featureQueryRevision = _revision;

    final hits = _collectFeatureHits(sourceLayer);
    // 跨瓦片重复（同一要素在相邻瓦片里都有）：按量化坐标去重。
    final seen = <int>{};
    final unique = <MvtFeatureHit>[];
    for (final hit in hits) {
      // ~1e-4 度 ≈ 11m，远大于双精度反投影误差，又不会把两个不同要素并掉。
      final q = Object.hash(
        (hit.position.latitude * 1e4).round(),
        (hit.position.longitude * 1e4).round(),
      );
      if (seen.add(q)) unique.add(hit);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) callback(unique);
    });
  }

  /// 从已解码瓦片收集 [sourceLayer] 的点要素（tile 空间 → 地理坐标）。
  List<MvtFeatureHit> _collectFeatureHits(String sourceLayer) {
    final out = <MvtFeatureHit>[];
    for (final entry in _decoded.entries) {
      final tile = entry.value.tile;
      if (tile == null) continue; // 无 symbol 层时原始要素不保留
      final layer = tile.layer(sourceLayer);
      if (layer == null || layer.features.isEmpty) continue;
      final extent = layer.extent.toDouble();
      final key = entry.key;
      for (final feature in layer.features) {
        if (feature.type != MvtGeomType.point) continue;
        final rings = feature.geometry;
        if (rings.isEmpty) continue;
        final p = rings.first;
        if (p.isEmpty) continue;
        out.add(
          MvtFeatureHit(
            position: mvtTilePointToLatLng(
              Vec2(p.first.x.toDouble(), p.first.y.toDouble()),
              z: key.z,
              tileX: key.x,
              tileY: key.y,
              extent: extent,
            ),
            properties: feature.properties,
          ),
        );
      }
    }
    return out;
  }
}

/// One tile's decoded geometry, bucketed (and triangulated) in the decode worker.
///
/// The globe projector maps vertices one by one, so a sparse segment is a screen
/// chord that cuts across the sphere and steps at tile boundaries. MapLibre
/// fixes this by splitting geometry on a tile-space grid while building the
/// bucket (`render/subdivision.ts:757-868`), with the granularity derived from
/// the tile's zoom — so the work happens once per tile, never per frame. We use
/// the same presets, which is why buckets are built with [z] here.
/// 线走三角带的最小线宽（屏幕像素）。
///
/// 细线**不要**走网格：描边是 Skia 在 raster 线程用 C++ 做的，而网格展开必须在
/// UI 线程逐段算法线。设备实测 line 点数约为 fill 顶点的 1.3 倍，把展开搬到 UI
/// 线程反而更贵；线越粗，Skia 描边的边际成本越高，网格才划算。1.0 只是"允许"，
/// 真的想省得在 3px 以上才明显。
const double _kLineMeshMinWidth = 1.0;

/// LOD 旋钮（单位：屏幕像素）。抽稀容差与"小要素"阈值都以它为准。
///
/// 0.5px 容差：比 MapLibre 的默认 0.375px 稍大，但明显小于 0.8px——
/// 后者在 z3 最大瓦片上能把顶点砍到 55~70%，代价是海岸线在低 z 下会"发硬"。
/// 实测（z3 最大瓦片）：0.4px→85%/71%，0.5px 介于其间，0.8px→70%/55%。
const double _kLodSimplifyPx =1;
const double _kLodMinFeaturePx = 1.5;

class _DecodedTile {
  _DecodedTile.fromPayload(MvtDecodedPayload payload, {required bool keepTile})
      : tile = keepTile ? payload.tile : null,
        z = payload.z,
        x = payload.x,
        y = payload.y,
        fills = payload.fills,
        fillMeshes = payload.fillMeshes,
        lines = payload.lines;

  /// 原始解码结果，**只在样式里存在 symbol 层时才保留**。
  ///
  /// 它带着每个 feature 的 properties（最大的一块内存），而唯一的用途是
  /// `symbolsFor()` 建标注。没有符号层时留着纯属浪费——设备上长时间旋转、
  /// 缓存堆到 256 块时，这部分能占到三分之二。
  final MvtTile? tile;

  /// buckets 与网格都已由解码 worker 建好（含抽稀与三角化）。
  final Map<String, List<MvtFillPolygon>> fills;

  /// 与 [fills] 一一对应的网格（同下标）；`null` = 该多边形走 Path 回退。
  final Map<String, List<MvtFillMesh?>> fillMeshes;
  final Map<String, List<MvtPolyline>> lines;
  final Map<String, List<MvtSymbol>> _symbols = {};

  /// Tile coordinates, kept so symbol buckets can derive stable cross-tile keys.
  final int z;
  final int x;
  final int y;

  /// Label anchors for one source layer, built on first use.
  ///
  /// Symbols are cheap (one `Vec2` + the feature's properties per point) but
  /// most layers never need them, so this stays lazy until the glyph painter
  /// exists. [placement] selects point vs line anchors and is part of the cache
  /// key, because the two share the source layer but produce different anchors.
  List<MvtSymbol> symbolsFor(String sourceLayer, {String placement = 'point'}) {
    final cacheKey = '$sourceLayer|$placement';
    final cached = _symbols[cacheKey];
    if (cached != null) return cached;
    final decoded = tile;
    if (decoded == null) return _symbols[cacheKey] = const [];
    final layer = decoded.layers.where((l) => l.name == sourceLayer).firstOrNull;
    if (layer == null) return _symbols[cacheKey] = const [];
    final bucket = placement == 'line'
        ? buildMvtLineSymbolBucket(layer, z: z, x: x, y: y)
        : buildMvtSymbolBucket(layer, z: z, x: x, y: y);
    return _symbols[cacheKey] = bucket;
  }
}

/// How one tile maps to the screen: a point mapper plus the world copies.
///
/// Geometry curvature on the globe is *not* handled here — sparse segments are
/// split in tile space when the bucket is built (`_DecodedTile`), exactly like
/// MapLibre's `subdivideVertexLine`, so the painter only ever projects vertices.
class _TileMapping {
  const _TileMapping(
    this.project,
    this.copies,
    this.worldSize, {
    this.dashSeed,
    this.clipRing,
    this.projectUnit,
  });

  final Vec2? Function(Vec2) project;

  /// 球面专用：直接投影预算好的单位球坐标（省掉每点 `atan/exp + sin/cos`）。
  /// `null` = 无预算数据或平铺模式，调用方回退到 [project]。
  final Vec2? Function(double x, double y, double z)? projectUnit;

  /// Inclusive copy indices; each copy is offset by `k * worldSize` in x.
  final (int, int) copies;
  final double worldSize;

  /// Dash phase (px) at a tile-space point, anchored to a global origin so a
  /// pattern continues across tile edges instead of restarting. See
  /// `dashPhaseSeed`.
  final double Function(Vec2 start, bool horizontal)? dashSeed;

  /// Globe only: closes a tile-space ring **along the limb**. `null` means the
  /// ring is entirely behind the globe.
  ///
  /// Plain projection is not enough here. A ring that crosses the horizon has
  /// its hidden vertices dropped and each visible run closed with a chord; with
  /// `PathFillType.nonZero` those chords have opposite winding and cancel most
  /// of the polygon — measured on a limb-straddling test ring: 634 px covered
  /// by the chord version vs 2257 px by the clipped version. The visible result
  /// is a straight-edged bite taken out of the fill near the limb.
  final HorizonClippedRing? Function(List<Vec2> ring)? clipRing;
}

/// 单色填充网格的顶点/索引累加器（容量翻倍增长，跨帧复用）。
///
/// `ui.Vertices` 的索引在构造时被转成 **Uint16**（见 `painting.dart` 的
/// `Vertices` 构造），所以一批最多 65535 个顶点；超了就拒收，让调用方回退 Path。
class _MeshBatch {
  static const int maxVertices = 65000;

  Float32List _pos = Float32List(4096);
  Uint16List _idx = Uint16List(6144);
  int _vn = 0;
  int _in = 0;

  int get vertexCount => _vn;
  bool get isEmpty => _in == 0;

  bool canAccept(int vertices) => _vn + vertices <= maxVertices;

  int addVertex(double x, double y) {
    if ((_vn + 1) * 2 > _pos.length) {
      final next = Float32List(_pos.length * 2);
      next.setRange(0, _vn * 2, _pos);
      _pos = next;
    }
    _pos[_vn * 2] = x;
    _pos[_vn * 2 + 1] = y;
    return _vn++;
  }

  void addTriangle(int a, int b, int c) {
    if (_in + 3 > _idx.length) {
      final next = Uint16List(_idx.length * 2);
      next.setRange(0, _in, _idx);
      _idx = next;
    }
    _idx[_in++] = a;
    _idx[_in++] = b;
    _idx[_in++] = c;
  }

  void clear() {
    _vn = 0;
    _in = 0;
  }

  /// 把顶点数回退到 [vertexCount]（**只用于还没有加索引的时候**）。
  ///
  /// 用于"投影到一半发现有顶点在球背"：直接丢掉已写入的顶点，比先写临时数组、
  /// 确认全部可见再拷进来少一次循环 + 一份缓冲。
  void truncate(int vertexCount) {
    if (vertexCount < _vn) _vn = vertexCount;
  }

  /// 生成本帧的 [ui.Vertices]（用视图，不拷贝）。
  ///
  /// 用 `Vertices.raw` 而不是 `Vertices`：后者收 `List<Offset>` 并逐个转成
  /// Float32List，等于把我们刚写好的缓冲再拷一遍——正是这次优化要消掉的开销。
  ui.Vertices? build([String site = 'mvt.fillMesh']) {
    if (_in == 0) return null;
    final vertices = ui.Vertices.raw(
      ui.VertexMode.triangles,
      Float32List.sublistView(_pos, 0, _vn * 2),
      indices: Uint16List.sublistView(_idx, 0, _in),
    );
    PerfMetrics.recordVerticesCreate();
    ResourceLedger.created(ResourceKind.vertices, site);
    return vertices;
  }
}

/// 按颜色分组的网格批次池：一个颜色一批，跨帧复用缓冲。
class _FillMeshBatcher {
  final Map<int, _MeshBatch> _byColor = <int, _MeshBatch>{};

  /// 插入顺序 = 绘制顺序（与旧实现按首次出现顺序分组的语义一致）。
  Iterable<int> get colors => _byColor.keys;

  _MeshBatch operator [](int argb) =>
      _byColor.putIfAbsent(argb, _MeshBatch.new);

  void clear() {
    for (final batch in _byColor.values) {
      batch.clear();
    }
  }
}

final Expando<GeoBounds> _mvtFeatureBoundsCache = Expando<GeoBounds>();

GeoBounds _mvtBounds(Iterable<Vec2> points, TileKey key) {
  var minLat = double.infinity;
  var maxLat = -double.infinity;
  var minLng = double.infinity;
  var maxLng = -double.infinity;
  for (final point in points) {
    final ll = mvtTilePointToLatLng(
      point,
      z: key.z,
      tileX: key.x,
      tileY: key.y,
      extent: 1,
    );
    if (ll.latitude < minLat) minLat = ll.latitude;
    if (ll.latitude > maxLat) maxLat = ll.latitude;
    if (ll.longitude < minLng) minLng = ll.longitude;
    if (ll.longitude > maxLng) maxLng = ll.longitude;
  }
  return GeoBounds(south: minLat, west: minLng, north: maxLat, east: maxLng);
}

bool _mvtRegionAllowsFill(
  RegionSnapshot? region,
  MvtFillPolygon polygon,
  TileKey key,
  RegionPolicy policy,
) {
  if (region == null ||
      !region.enabled ||
      policy.featureTest == RegionFeatureTest.none) {
    return true;
  }
  final bounds = _mvtFeatureBoundsCache[polygon] ??= () {
    final pts = <Vec2>[];
    for (final ring in polygon.rings) {
      pts.addAll(ring);
    }
    return _mvtBounds(pts, key);
  }();
  return region.intersectsBounds(bounds);
}

bool _mvtRegionAllowsLine(
  RegionSnapshot? region,
  MvtPolyline line,
  TileKey key,
  RegionPolicy policy,
) {
  if (region == null ||
      !region.enabled ||
      policy.featureTest == RegionFeatureTest.none) {
    return true;
  }
  final bounds = _mvtFeatureBoundsCache[line] ??= _mvtBounds(line.points, key);
  return region.intersectsBounds(bounds);
}

bool _mvtRegionAllowsSymbol(
  RegionSnapshot? region,
  MvtSymbol symbol,
  TileKey key,
  RegionPolicy policy,
) {
  if (region == null ||
      !region.enabled ||
      policy.featureTest == RegionFeatureTest.none) {
    return true;
  }
  final ll = mvtTilePointToLatLng(
    symbol.anchor,
    z: key.z,
    tileX: key.x,
    tileY: key.y,
    extent: 1,
  );
  if (policy.featureTest == RegionFeatureTest.bounds) {
    return region.intersectsBounds(
      GeoBounds(
        south: ll.latitude,
        west: ll.longitude,
        north: ll.latitude,
        east: ll.longitude,
      ),
    );
  }
  return region.containsPoint(ll);
}

class _MvtPainter extends CustomPainter {
  _MvtPainter({
    required this.style,
    required this.camera,
    required this.drawTiles,
    required this.decoded,
    required this.revision,
    required this.opacity,
    required this.sprite,
    required this.renderWorldCopies,
    required this.sourceMinZoom,
    required this.sourceMaxZoom,
    required this.scheme,
    required this.imageSources,
    this.regionNotifier,
    this.regionPolicy = RegionPolicy.standard,
    required this.fillBatcher,
    required this.lineBatcher,
  }) : super(repaint: regionNotifier);

  final StyleSpec style;
  final MapCamera camera;

  /// Resolved by the layer so the same pass can drive fallback requests.
  final VectorDrawTiles drawTiles;
  final Map<TileKey, _DecodedTile> decoded;
  final int revision;
  final double opacity;
  final SpriteAtlas? sprite;
  final bool renderWorldCopies;
  final int sourceMinZoom;
  final int sourceMaxZoom;
  final TileSchemeKind scheme;
  final Map<String, ImageSource>? imageSources;
  final ValueNotifier<RegionSnapshot>? regionNotifier;
  final RegionPolicy regionPolicy;
  final RegionClipCache _regionClip = RegionClipCache();

  /// 填充网格的顶点缓冲池（由 State 持有，跨帧复用，避免每帧重新分配）。
  final _FillMeshBatcher fillBatcher;

  /// 线的顶点缓冲池。
  final _FillMeshBatcher lineBatcher;

  /// 本帧创建、待帧末释放的 `Vertices`（带创建点，便于账本对账）。
  ///
  /// **不能**在 `drawVertices` 之后立刻 dispose：此时这一帧的 `Picture` 还没被
  /// 光栅化，提前释放原生资源有变成野指针的风险（长时间运行才暴露，表现为
  /// 进程直接消失）。统一推到 `addPostFrameCallback` 里释放，帧已经提交完，
  /// 既安全又不会拖到 GC。
  final List<({ui.Vertices vertices, String site})> _pendingDispose = [];

  /// 本帧创建、待帧末释放的 `ImageShader`（图像叠加层每帧都会建一个）。
  final List<ui.ImageShader> _pendingShaders = [];

  void _flushPendingVertices() {
    if (_pendingDispose.isEmpty && _pendingShaders.isEmpty) return;
    final verticesBatch = List.of(_pendingDispose);
    final shaderBatch = List<ui.ImageShader>.of(_pendingShaders);
    _pendingDispose.clear();
    _pendingShaders.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final entry in verticesBatch) {
        entry.vertices.dispose();
        PerfMetrics.recordVerticesDispose();
        ResourceLedger.released(ResourceKind.vertices, entry.site);
      }
      for (final shader in shaderBatch) {
        shader.dispose();
        PerfMetrics.recordShaderDispose();
        ResourceLedger.released(ResourceKind.imageShader, 'image_overlay.paint');
      }
    });
  }

  // --- 本帧绘制量（诊断用，见 `PerfMetrics.drawnTiles`） ---
  int _frameTiles = 0;
  int _framePlaceholders = 0;
  int _frameFillVertices = 0;

  /// 本帧的相机基（球面）：单位球点积要用，每帧只算一次。
  ///
  /// 以前 `projectUnit` 不传 basis 时每次调用都会重算 `cameraBasis`
  /// （含 `sin/cos`）——那正是预算单位向量要省掉的东西。
  ({Vec3 east, Vec3 north, Vec3 forward})? _basis;

  /// 一帧内共享的瓦片映射。
  ///
  /// `_paintFills` / `_paintLines` 的**每个 style layer** 都会对同一块瓦片调用
  /// `_mappingFor`，7 层 × N 块瓦片里其实只有 N 个不同结果。缓存后省掉重复的
  /// 闭包/对象分配（每帧新建 painter，所以这份缓存天然只活一帧）。
  final Map<TileKey, _TileMapping?> _mappingCache = {};

  /// 球体裁剪圆的 Path 复用。
  ///
  /// `_MvtPainter` 每帧重建，实例字段存不住；而裁剪圆在**不缩放**时完全不变
  /// （圆心=屏幕中心、半径=radiusPx，旋转不改它）。每帧新建 `Path + addOval`
  /// 除了分配，还让 Impeller 看不到"同一个 clip"，难以复用裁剪状态。
  static Path? _cachedClipPath;
  static Offset? _cachedClipCenter;
  static double _cachedClipRadius = -1;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    // 只计 MVT 这一层：`PerfMetrics.avgPaintMs` 就是矢量瓦片每帧的 CPU 绘制
    // 成本（不含栅格底图与光栅化）。每次一个局部 Stopwatch，避免静态计时器
    // 跨帧串味（详见 `PerfMetrics.recordPaint` 的注释）。
    final sw = PerfMetrics.start();
    try {
      _paintBody(canvas, size);
    } finally {
      _flushPendingVertices();
      PerfMetrics.recordPaint(sw);
      PerfMetrics.recordDraw(
        tiles: _frameTiles,
        placeholders: _framePlaceholders,
        vertices: _frameFillVertices,
      );
    }
  }

  /// [paint] 的实际绘制体（拆出来只是为了让计时用 try/finally 完整覆盖）。
  void _paintBody(Canvas canvas, Size size) {
    final flat = isFlatProjection(camera.projectionDelegate);
    final projector =
        flat ? const MercatorProjector() : const OrthographicProjector();
    final state = CameraState(
      center: camera.center,
      zoom: camera.zoom,
      size: ViewportSize(size.width, size.height),
    );
    _basis = flat
        ? null
        : cameraBasis(
            LatLng(state.clampedLatitude, state.center.longitude),
          );

    final clipSw = PerfMetrics.start();
    final clip = projector.clipCircle(state);
    final regionClip = _regionClip.pathFor(
      regionNotifier?.value,
      camera,
      size,
      owner: regionNotifier,
    );
    final geometryClip = regionPolicy.clipGeometry ? regionClip : null;
    final clipped = clip != null || geometryClip != null;
    if (clipped) {
      canvas.save();
      if (clip != null) {
        // `ui.Path` 没有 dispose()：native 内存只能等 GC finalizer。
        // 圆不变时复用同一个 Path（自动旋转不改 center/radius），只有缩放/
        // 视口变化才重建。
        final center = Offset(clip.center.x, clip.center.y);
        var clipPath = _cachedClipPath;
        if (clipPath == null ||
            _cachedClipCenter != center ||
            _cachedClipRadius != clip.radius) {
          clipPath = Path()
            ..addOval(Rect.fromCircle(center: center, radius: clip.radius));
          _cachedClipPath = clipPath;
          _cachedClipCenter = center;
          _cachedClipRadius = clip.radius;
          ResourceLedger.created(
            ResourceKind.path,
            'mvt.clipCircle',
            clipPath,
          );
        }
        canvas.clipPath(clipPath);
      }
      if (geometryClip != null) canvas.clipPath(geometryClip);
    }
    PerfMetrics.recordProbePaint('mvt.clip', clipSw);

    // Background layers: the style's bottom-most paint, drawn first so every
    // later layer composites over it. Painted *inside* the globe clip — on a
    // globe the background is the sphere's base colour (MapLibre renders it as
    // the globe cover, disc only); the space outside the disc stays with the
    // GeoMapOptions.background ColoredBox sitting below this canvas in the
    // stack. On a flat map the clip is null and the paint covers the viewport,
    // matching MapLibre's 2D behaviour.
    //
    // NOTE: this canvas sits ABOVE the raster TileLayer in the GeoMap stack, so
    // an opaque background (opacity 1) hides raster imagery beneath. Styles
    // paired with a raster basemap must not carry a background layer — use
    // GeoMapOptions.background for the layout colour instead. The two colours
    // are independent knobs: the style background covers this canvas once
    // loaded; GeoMapOptions.background shows while loading, outside the globe
    // disc, and under raster-only setups.
    final bgSw = PerfMetrics.start();
    _paintBackgrounds(canvas, size);
    PerfMetrics.recordProbePaint('mvt.bg', bgSw);

    // Placeholders (loaded ancestors) first, then exact tiles / child
    // generations, so a loaded tile always wins over its coarse stand-in.
    final drawOrder = drawTiles.drawOrder;
    // 诊断：本帧要画多少块、其中多少块是占位祖先。
    // `drawOrder` 已经去重（placeholder / ready 各自 dedupe），所以这里就是
    // "实际进入绘制循环的瓦片数"。
    _frameTiles = drawOrder.length;
    _framePlaceholders = drawTiles.placeholders.length;

    // Symbol layers are deferred: they must be painted outside the disc clip.
    // MapLibre does not clip a label at the horizon — it decides per symbol
    // whether the anchor is on the visible hemisphere
    // (`collision_index.ts:166`, `unplaceable = occluded`) and then draws the
    // whole label. `project()` already returns null behind the globe, so
    // deferring gives the same result instead of a label sliced by the limb.
    final symbolLayers = <StyleLayer>[];

    for (final layer in style.layers) {
      if (!layer.isSupported || !layer.isVisibleAt(camera.zoom)) continue;

      // Raster overlays are image-backed (no tile features): draw them from the
      // image registry at their style z-order, then skip the tile path below.
      if (layer.type == 'raster') {
        _paintRaster(canvas, size, layer);
        continue;
      }

      final sourceLayer = layer.sourceLayer;
      if (sourceLayer == null) continue;
      if (layer.type == 'fill') {
        final sw = PerfMetrics.start();
        _paintFills(
            canvas, layer, sourceLayer, projector, state, flat, drawOrder);
        PerfMetrics.recordProbePaint('mvt.fills', sw);
      } else if (layer.type == 'line') {
        final sw = PerfMetrics.start();
        _paintLines(
            canvas, layer, sourceLayer, projector, state, flat, drawOrder);
        // 按图层拆开：5 个 line 层的均值会把"国界/省界"和三条虚线混在一起，
        // 看不出该修哪一层。label 用 layer.id（ASCII）。
        PerfMetrics.recordProbePaint('ln.${layer.id}', sw);
      } else if (layer.type == 'symbol') {
        symbolLayers.add(layer);
      }
    }

    if (clipped) canvas.restore();

    for (final layer in symbolLayers) {
      final sw = PerfMetrics.start();
      _paintSymbols(
        canvas,
        layer,
        layer.sourceLayer!,
        projector,
        state,
        flat,
        drawOrder,
        regionPolicy.clipSymbols ? regionClip : null,
      );
      PerfMetrics.recordProbePaint('mvt.symbols', sw);
    }
  }

  // --- raster overlay --------------------------------------------------------

  /// Paints one `raster` overlay layer from the image registry. Raster has no
  /// tile features, so it only needs the runtime [ImageSource] keyed by the
  /// layer's `source`. Shares `paintImageOverlay` with `GlobeImageLayer` and
  /// `StyleVectorLayer`, so all three render identical pixels.
  void _paintRaster(Canvas canvas, Size size, StyleLayer layer) {
    final img = imageSources?[layer.source];
    if (img == null) return;
    final ctx = ExpressionContext(zoom: camera.zoom);
    final o = (layer.number('raster-opacity', ctx) ?? 1) * opacity;
    if (o <= 0) return;
    paintImageOverlay(
      canvas,
      size,
      // 图像叠加层每帧都会新建 Vertices + ImageShader：都推到帧末释放，
      // 否则 native 堆会以每帧「图片快照」的量级泄漏。
      deferVertices: (v) =>
          _pendingDispose.add((vertices: v, site: 'image_overlay.paint')),
      deferShader: _pendingShaders.add,
      regionClip: regionPolicy.clipGeometry
          ? _regionClip.pathFor(
              regionNotifier?.value,
              camera,
              size,
              owner: regionNotifier,
            )
          : null,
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
    );
  }

  // --- background ------------------------------------------------------------

  /// Paints every visible `background` layer in style order (later layers
  /// composite over earlier ones) as a full-canvas rect — already clipped to
  /// the globe disc when a clip is active.
  ///
  /// Defaults are baked at parse time (`StyleLayer.parseProps`), so an
  /// unspecified `background-color`/`background-opacity` resolves to
  /// `#000000` / 1 — no null fallback is needed for well-formed layers.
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
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = Color(_argb(c, o)),
      );
    }
  }

  // --- fill ------------------------------------------------------------------

  void _paintFills(
    Canvas canvas,
    StyleLayer layer,
    String sourceLayer,
    GeoProjector projector,
    CameraState state,
    bool flat,
    List<TileKey> drawTiles,
  ) {
    final ctx0 = ExpressionContext(zoom: camera.zoom);
    // MapLibre draws a fill as two programs: the fill itself, and `fill_outline`,
    // a 1 px antialiased band along every ring edge. Canvas 没有顶点着色器可用，
    // 旧实现把这条带子画成同一批 ring 的 1px stroke（与填充同色）。
    //
    // 现在填充主体走 `drawVertices`（网格），只有**回退**的多边形（带洞 / 球背 /
    // 超顶点上限 / 自交）才会建 Path 并画这条带子。
    final antialias = layer.valueOf('fill-antialias', ctx0) != false;

    // 颜色常量快路径：`fill-color` / `fill-opacity` / `fill-outline-color` 都不随
    // 要素变化时，每帧只求值一次。世界国界有上万个多边形，逐多边形建
    // `ExpressionContext` + 解析颜色曾经是 paint 的主要成本之一。
    //
    // **不能把 `filter` 也算进这个条件**：filter 是独立编译的谓词，paint 属性
    // 常量只说明"每个要素同色"，不代表"每个要素都画"。旧实现要求
    // `identical(layer.filter, matchAllFeatures)` 才走快路径，结果国界样式
    // （按 class 过滤）全部退回慢路径，又变成逐多边形建上下文求颜色。
    // 正确做法：颜色常量与 filter 解耦——循环里仍然 `matches`，只是不再求值颜色。
    final colorConstant = (layer.paint['fill-color']?.isFeatureConstant ?? true) &&
        (layer.paint['fill-opacity']?.isFeatureConstant ?? true) &&
        (layer.paint['fill-outline-color']?.isFeatureConstant ?? true);

    var constantFill = 0;
    var constantOutline = 0;
    if (colorConstant) {
      final color = layer.color('fill-color', ctx0);
      final alpha = (layer.number('fill-opacity', ctx0) ?? 1) * opacity;
      if (color == null || alpha <= 0) return;
      constantFill = _argb(color, alpha);
      constantOutline =
          _argb(layer.color('fill-outline-color', ctx0) ?? color, alpha);
    }

    fillBatcher.clear();
    // 回退路径按 (fill, outline) 分组，与旧行为一致。
    final fills = <(int, int), Path>{};
    final outlines = <(int, int), Path>{};
    final order = <(int, int)>[];

    final region = regionNotifier?.value;
    for (final key in drawTiles) {
      final tile = decoded[key];
      final buckets = tile?.fills[sourceLayer];
      if (tile == null || buckets == null) continue;
      final meshes = tile.fillMeshes[sourceLayer];
      final mapping = _mappingFor(key, projector, state, flat);
      if (mapping == null) continue;

      for (var i = 0; i < buckets.length; i++) {
        final polygon = buckets[i];
        if (!_mvtRegionAllowsFill(region, polygon, key, regionPolicy)) continue;
        final int fillArgb;
        final int outlineArgb;
        if (colorConstant) {
          // 颜色已预求值，但 filter 仍要逐要素判断（paint 常量 ≠ 全画）。
          if (!layer.matches(polygon.properties, camera.zoom)) continue;
          fillArgb = constantFill;
          outlineArgb = constantOutline;
        } else {
          if (!layer.matches(polygon.properties, camera.zoom)) continue;
          final ctx = ExpressionContext(
            zoom: camera.zoom,
            properties: polygon.properties,
          );
          final color = layer.color('fill-color', ctx);
          final alpha = (layer.number('fill-opacity', ctx) ?? 1) * opacity;
          if (color == null || alpha <= 0) continue;
          fillArgb = _argb(color, alpha);
          outlineArgb =
              _argb(layer.color('fill-outline-color', ctx) ?? color, alpha);
        }

        final mesh = meshes != null && i < meshes.length ? meshes[i] : null;
        if (mesh != null && _appendFillMesh(fillArgb, mesh, mapping)) {
          _frameFillVertices += mesh.vertexCount;
          continue;
        }
        // 回退路径：按环的点数估算"实际喂给 Path 的顶点"。
        for (final ring in polygon.rings) {
          _frameFillVertices += ring.length;
        }

        final group = (fillArgb, outlineArgb);
        var fillPath = fills[group];
        if (fillPath == null) {
          fillPath = fills[group] = Path()..fillType = PathFillType.nonZero;
          ResourceLedger.created(
            ResourceKind.path,
            'mvt.fillPath',
            fillPath,
          );
          if (antialias) {
            outlines[group] = Path()..fillType = PathFillType.nonZero;
            ResourceLedger.created(
              ResourceKind.path,
              'mvt.outlinePath',
              outlines[group],
            );
          }
          order.add(group);
        }
        _addPolygon(fillPath, outlines[group], polygon, mapping);
      }
    }

    // 网格：每个颜色一次 drawVertices，不再有逐顶点的 Path 命令与 Offset 分配。
    for (final argb in fillBatcher.colors) {
      final vertices = fillBatcher[argb].build();
      if (vertices == null) continue;
      canvas.drawVertices(
        vertices,
        BlendMode.srcOver,
        Paint()
          ..color = ui.Color(argb)
          // 关掉 AA：`drawVertices` 逐三角形光栅化，共边的两个三角形各自半覆盖，
          // 半透明填充会显出"发丝接缝"；关掉时共边覆盖精确、无缝。代价是外轮廓
          // 有锯齿——由样式里的 line 层（国界线）覆盖。
          ..isAntiAlias = false,
      );
      _pendingDispose.add((vertices: vertices, site: 'mvt.fillMesh'));
    }

    for (final group in order) {
      canvas.drawPath(
        fills[group]!,
        Paint()
          ..style = PaintingStyle.fill
          ..color = ui.Color(group.$1),
      );
      final outline = outlines[group];
      // Alpha 0 means "no visible band"; skip the draw call entirely.
      if (outline != null && (group.$2 >>> 24) != 0) {
        canvas.drawPath(
          outline,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = ui.Color(group.$2),
        );
      }
    }
  }

  /// 把一个多边形的网格追加进 [_fillBatcher]。
  ///
  /// 返回 `false` 表示"这条几何不能走网格"：有顶点在球背（需要按地平线裁剪，
  /// 只有 `clipRing` 会做）或超出单批容量。调用方随后回退到 Path 路径。
  bool _appendFillMesh(int argb, MvtFillMesh mesh, _TileMapping mapping) {
    final n = mesh.vertexCount;
    final batch = fillBatcher[argb];
    if (!batch.canAccept(n)) return false;

    // 直接写进目标批，不再走"临时数组 → 再拷一遍"：逐顶点少一次读+写，
    // 也省掉一块每帧都要检查长度的 scratch 缓冲。
    //
    // 代价是不能"预先知道有没有顶点在球背"。那就先写，遇到隐藏顶点再
    // `truncate` 回滚——索引还没加，回滚只看顶点计数，没有副作用。
    final base = batch.vertexCount;
    final project = mapping.project;
    for (var i = 0; i < n; i++) {
      final p = project(Vec2(mesh.positions[i * 2], mesh.positions[i * 2 + 1]));
      if (p == null) {
        batch.truncate(base);
        return false;
      }
      batch.addVertex(p.x, p.y);
    }
    final indices = mesh.indices;
    for (var t = 0; t < indices.length; t += 3) {
      batch.addTriangle(
        base + indices[t],
        base + indices[t + 1],
        base + indices[t + 2],
      );
    }
    return true;
  }

  // --- symbol ----------------------------------------------------------------

  /// Labels from every drawn tile through one placer.
  ///
  /// One placer per layer per frame is the point: a label in tile A has to be
  /// able to hide a label in tile B, and only a grid shared by all of them can
  /// arbitrate that.
  void _paintSymbols(
    Canvas canvas,
    StyleLayer layer,
    String sourceLayer,
    GeoProjector projector,
    CameraState state,
    bool flat,
    List<TileKey> drawTiles,
    Path? symbolClip,
  ) {
    // `symbol-placement` depends only on zoom, so read it once per layer and let
    // `_DecodedTile` pick the matching sampler (point vs. line midpoints).
    final placement = layer.string(
            'symbol-placement', ExpressionContext(zoom: camera.zoom)) ??
        'point';
    final symbols = <SymbolSpec>[];
    var order = 0;
    var collisionGroup = 0;
    for (final key in drawTiles) {
      final decodedTile = decoded[key];
      if (decodedTile == null) continue;
      final mapping = _mappingFor(key, projector, state, flat);
      if (mapping == null) continue;
      for (final symbol
          in decodedTile.symbolsFor(sourceLayer, placement: placement)) {
        if (!layer.matches(symbol.properties, camera.zoom)) continue;
        if (regionPolicy.filterSymbols &&
            !_mvtRegionAllowsSymbol(
              regionNotifier?.value,
              symbol,
              key,
              regionPolicy,
            )) {
          continue;
        }
        final anchor = mapping.project(symbol.anchor);
        if (anchor == null) continue; // behind the globe
        final ctx = ExpressionContext(
          zoom: camera.zoom,
          properties: symbol.properties,
        );
        symbols.addAll(resolveSymbols(
          layer: layer,
          ctx: ctx,
          anchor: anchor,
          sprite: sprite,
          order: order,
          collisionGroup: ++collisionGroup,
          // `symbol-placement: line` rotates the label to the segment; the
          // world key seeds cross-tile dedup for point features.
          lineAngle: symbol.angle,
          baseKey: symbol.crossTileKey,
          sourceLayer: sourceLayer,
        ));
        order += 2;
      }
    }
    if (symbols.isEmpty) return;
    if (symbolClip != null) {
      canvas.save();
      canvas.clipPath(symbolClip);
    }
    SymbolPainter(viewport: Size(state.size.width, state.size.height))
        .paint(canvas, symbols);
    if (symbolClip != null) canvas.restore();
  }

  // --- line ------------------------------------------------------------------

  void _paintLines(
    Canvas canvas,
    StyleLayer layer,
    String sourceLayer,
    GeoProjector projector,
    CameraState state,
    bool flat,
    List<TileKey> drawTiles,
  ) {
    final ctx = ExpressionContext(zoom: camera.zoom);
    final region = regionNotifier?.value;
    final cap = _strokeCap(layer.string('line-cap', ctx));
    final join = _strokeJoin(layer.string('line-join', ctx));

    final colorProp = layer.paint['line-color'];
    final widthProp = layer.paint['line-width'];
    final opacityProp = layer.paint['line-opacity'];
    final constant = (colorProp?.isFeatureConstant ?? true) &&
        (widthProp?.isFeatureConstant ?? true) &&
        (opacityProp?.isFeatureConstant ?? true);

    if (constant) {
      final color = layer.color('line-color', ctx);
      final width = layer.number('line-width', ctx) ?? 1;
      final alpha = (layer.number('line-opacity', ctx) ?? 1) * opacity;
      if (color == null || alpha <= 0 || width <= 0) return;
      final dash = _dashPattern(layer, ctx);
      final patternPx = dash == null ? null : [for (final v in dash) v * width];

      // === 三角带路径（实线 + 够宽 + 常量样式）===
      //
      // 注意这**不是**把 fill 那套 earcut 搬过来：线要按"屏幕空间宽度"向两侧
      // 挤出，所以每个顶点的偏移必须每帧现算（相机一变，方向就变）。
      //
      // 虚线不走网格：dash 的相位是沿弧长算的，展开等于自己重做一遍 dash 切分，
      // 收益抵不过复杂度，直接留给 Skia 描边。
      if (dash == null &&
          width >= _kLineMeshMinWidth &&
          _tryPaintLineMesh(canvas, layer, sourceLayer, projector, state, flat,
              drawTiles, _argb(color, alpha), width)) {
        return;
      }

      final path = Path();
      ResourceLedger.created(ResourceKind.path, 'mvt.linePath', path);
      var any = false;
      for (final key in drawTiles) {
        final buckets = decoded[key]?.lines[sourceLayer];
        if (buckets == null) continue;
        final mapping = _mappingFor(key, projector, state, flat);
        if (mapping == null) continue;
        for (final line in buckets) {
          if (!layer.matches(line.properties, camera.zoom)) continue;
          if (!_mvtRegionAllowsLine(region, line, key, regionPolicy)) continue;
          any = _addPolyline(path, line, mapping, patternPx) || any;
        }
      }
      if (!any) return;
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = cap
          ..strokeJoin = join
          // 亚像素线关 AA：`provinces`(0.4px)/虚线(0.6px) 在 3x DPR 下仍覆盖
          // 1~2 个物理像素，AA 的覆盖率计算换不来可见收益，却是 raster 的
          // 实打实成本（每段 2 个三角形 + 覆盖率混合）。
          ..isAntiAlias = width >= 1.0
          ..color = ui.Color(_argb(color, alpha)),
      );
      return;
    }

    // Data-driven stroke: batch by (color, width, dash pattern).
    final groups = <(int, double, String), Path>{};
    for (final key in drawTiles) {
      final buckets = decoded[key]?.lines[sourceLayer];
      if (buckets == null) continue;
      final mapping = _mappingFor(key, projector, state, flat);
      if (mapping == null) continue;
      for (final line in buckets) {
        if (!layer.matches(line.properties, camera.zoom)) continue;
        if (!_mvtRegionAllowsLine(region, line, key, regionPolicy)) continue;
        final fctx = ExpressionContext(
          zoom: camera.zoom,
          properties: line.properties,
        );
        final color = layer.color('line-color', fctx);
        final width = layer.number('line-width', fctx) ?? 1;
        final alpha = (layer.number('line-opacity', fctx) ?? 1) * opacity;
        if (color == null || alpha <= 0 || width <= 0) continue;
        final dash = _dashPattern(layer, fctx);
        final patternPx =
            dash == null ? null : [for (final v in dash) v * width];
        final groupKey = (
          _argb(color, alpha),
          width,
          patternPx?.join(',') ?? '',
        );
        final path = groups.putIfAbsent(groupKey, Path.new);
        _addPolyline(path, line, mapping, patternPx);
      }
    }
    groups.forEach((group, path) {
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = group.$2
          ..strokeCap = cap
          ..strokeJoin = join
          // 与常量分支同理：只有 >=1px 的线值得付 AA 的光栅化成本。
          ..isAntiAlias = group.$2 >= 1.0
          ..color = ui.Color(group.$1),
      );
    });
  }

  // --- geometry --------------------------------------------------------------

  /// How a tile maps to the screen, or `null` when it cannot be projected.
  ///
  /// Flat: one affine basis per tile plus the world-copy range. Globe: a point
  /// mapper through lat/lng and exactly one copy (the sphere has no seam).
  _TileMapping? _mappingFor(
    TileKey key,
    GeoProjector projector,
    CameraState state,
    bool flat,
  ) {
    if (_mappingCache.containsKey(key)) return _mappingCache[key];
    final result = _buildMapping(key, projector, state, flat);
    _mappingCache[key] = result;
    return result;
  }

  _TileMapping? _buildMapping(
    TileKey key,
    GeoProjector projector,
    CameraState state,
    bool flat,
  ) {
    if (!flat) {
      LatLng toLatLng(Vec2 p) => _latLng(key, key.x, p.x, p.y);
      Vec2? project(Vec2 p) => projector.project(toLatLng(p), state);
      return _TileMapping(
        project,
        (0, 0),
        state.worldSize,
        projectUnit: (x, y, z) =>
            projector.projectUnit(Vec3(x, y, z), state, basis: _basis),
        clipRing: (ring) => clipRingToHorizon(
          [for (final p in ring) toLatLng(p)],
          state,
        ),
        dashSeed: (start, horizontal) => dashPhaseSeed(
          start,
          z: key.z,
          tileX: key.x,
          tileY: key.y,
          horizontal: horizontal,
          sphere: true,
          worldSize: state.worldSize,
          radiusPx: state.radiusPx,
        ),
      );
    }
    final affine = tileAffine(projector, state, z: key.z, x: key.x, y: key.y);
    if (affine == null) return null;
    final copies = renderWorldCopies
        ? visibleWorldCopies(
            baseX: affine.origin.x,
            spanPx: affine.ux,
            worldSize: state.worldSize,
            viewportWidth: state.size.width,
          )
        : (0, 0);
    return _TileMapping(
      affine.map,
      copies,
      state.worldSize,
      dashSeed: (start, horizontal) => dashPhaseSeed(
        start,
        z: key.z,
        tileX: key.x,
        tileY: key.y,
        horizontal: horizontal,
        sphere: false,
        worldSize: state.worldSize,
        radiusPx: state.radiusPx,
      ),
    );
  }

  LatLng _latLng(TileKey key, int x, double u, double v) =>
      mvtTilePointToLatLng(
        Vec2(u, v),
        z: key.z,
        tileX: x,
        tileY: key.y,
        extent: 1,
      );

  // --- line mesh -------------------------------------------------------------

  /// 投影缓冲（线的展开逐帧要做，复用避免每帧分配）。
  Float32List _lineScratch = Float32List(0);
  Float32List _lineOffset = Float32List(0);
  Uint8List _lineValid = Uint8List(0);

  /// 尝试把一层的线全部展开成三角带并绘制。
  ///
  /// 返回 `false` 表示"这一层不适合网格"（有顶点落在球背、或超出批次容量），
  /// 调用方会退回原来的 `drawPath` 描边——**整层一起退**，避免同一层里一半网格
  /// 一半描边导致线宽/接缝不一致。
  bool _tryPaintLineMesh(
    Canvas canvas,
    StyleLayer layer,
    String sourceLayer,
    GeoProjector projector,
    CameraState state,
    bool flat,
    List<TileKey> drawTiles,
    int argb,
    double width,
  ) {
    lineBatcher.clear();
    final batch = lineBatcher[argb];
    final region = regionNotifier?.value;
    var count = 0;
    for (final key in drawTiles) {
      final buckets = decoded[key]?.lines[sourceLayer];
      if (buckets == null) continue;
      final mapping = _mappingFor(key, projector, state, flat);
      if (mapping == null) continue;
      for (final line in buckets) {
        if (!layer.matches(line.properties, camera.zoom)) continue;
        if (!_mvtRegionAllowsLine(region, line, key, regionPolicy)) continue;
        if (!_appendLineQuad(
            batch, line.points, line.unitXYZ, mapping, width * 0.5)) {
          lineBatcher.clear();
          return false; // 整层回退
        }
        count++;
      }
    }
    if (count == 0) return false;

    final vertices = batch.build('mvt.lineMesh');
    if (vertices == null) return false;
    canvas.drawVertices(
      vertices,
      BlendMode.srcOver,
      Paint()
        ..color = ui.Color(argb)
        // 线比面更需要抗锯齿；连续带上的接缝比面里那些三角形接缝不明显。
        ..isAntiAlias = true,
    );
    _pendingDispose.add((vertices: vertices, site: 'mvt.lineMesh'));
    return true;
  }

  /// 把一条折线展开成三角带（每段 4 顶点 2 三角形，顶点处用 miter 角相连）。
  ///
  /// 宽度是**屏幕像素**，所以偏移在投影之后按屏幕方向算：`normal = (-dy, dx)`。
  /// 顶点处取前后两段法线的角平分方向、长度 `halfWidth / cos(θ/2)`，并把过长的
  /// miter 尖角截断（等价于 Skia 的 miterLimit）。
  bool _appendLineQuad(
    _MeshBatch batch,
    List<Vec2> points,
    Float32List? unitXYZ,
    _TileMapping mapping,
    double halfWidth,
  ) {
    final n = points.length;
    if (n < 2) return false;
    if (_lineScratch.length < n * 2) {
      _lineScratch = Float32List(n * 2);
      _lineOffset = Float32List(n * 2);
      _lineValid = Uint8List(n);
    }

    final project = mapping.project;
    final projectUnit = mapping.projectUnit;
    final useUnits = unitXYZ != null && projectUnit != null;
    var validCount = 0;
    for (var i = 0; i < n; i++) {
      final p = useUnits
          ? projectUnit(
              unitXYZ[i * 3], unitXYZ[i * 3 + 1], unitXYZ[i * 3 + 2])
          : project(points[i]);
      if (p == null) {
        _lineValid[i] = 0;
        continue;
      }
      _lineValid[i] = 1;
      _lineScratch[i * 2] = p.x;
      _lineScratch[i * 2 + 1] = p.y;
      validCount++;
    }
    if (validCount < 2) return false;
    if (!batch.canAccept((validCount - 1) * 4)) return false;

    // 每个顶点的偏移向量。
    for (var i = 0; i < n; i++) {
      if (_lineValid[i] == 0) continue;
      final hasPrev = i > 0 && _lineValid[i - 1] == 1;
      final hasNext = i + 1 < n && _lineValid[i + 1] == 1;
      final x = _lineScratch[i * 2];
      final y = _lineScratch[i * 2 + 1];

      var nx1 = 0.0, ny1 = 0.0, nx2 = 0.0, ny2 = 0.0;
      if (hasPrev) {
        final dx = x - _lineScratch[(i - 1) * 2];
        final dy = y - _lineScratch[(i - 1) * 2 + 1];
        final len = math.sqrt(dx * dx + dy * dy);
        if (len > 1e-9) {
          nx1 = -dy / len;
          ny1 = dx / len;
        }
      }
      if (hasNext) {
        final dx = _lineScratch[(i + 1) * 2] - x;
        final dy = _lineScratch[(i + 1) * 2 + 1] - y;
        final len = math.sqrt(dx * dx + dy * dy);
        if (len > 1e-9) {
          nx2 = -dy / len;
          ny2 = dx / len;
        }
      }
      if (!hasPrev) {
        nx1 = nx2;
        ny1 = ny2;
      }
      if (!hasNext) {
        nx2 = nx1;
        ny2 = ny1;
      }

      var mx = nx1 + nx2;
      var my = ny1 + ny2;
      final ml = math.sqrt(mx * mx + my * my);
      if (ml < 1e-6) {
        mx = nx1;
        my = ny1;
      } else {
        mx /= ml;
        my /= ml;
      }
      var scale = halfWidth;
      final cosHalf = mx * nx1 + my * ny1;
      if (cosHalf > 0.25) scale = halfWidth / cosHalf;
      const miterLimit = 4.0;
      if (scale > halfWidth * miterLimit) scale = halfWidth * miterLimit;

      _lineOffset[i * 2] = mx * scale;
      _lineOffset[i * 2 + 1] = my * scale;
    }

    // 逐段发射。
    var any = false;
    for (var i = 0; i + 1 < n; i++) {
      if (_lineValid[i] == 0 || _lineValid[i + 1] == 0) continue;
      final i0 = i * 2;
      final i1 = (i + 1) * 2;
      final ax = _lineScratch[i0] + _lineOffset[i0];
      final ay = _lineScratch[i0 + 1] + _lineOffset[i0 + 1];
      final bx = _lineScratch[i0] - _lineOffset[i0];
      final by = _lineScratch[i0 + 1] - _lineOffset[i0 + 1];
      final cx = _lineScratch[i1] + _lineOffset[i1];
      final cy = _lineScratch[i1 + 1] + _lineOffset[i1 + 1];
      final dx = _lineScratch[i1] - _lineOffset[i1];
      final dy = _lineScratch[i1 + 1] - _lineOffset[i1 + 1];

      final va = batch.addVertex(ax, ay);
      final vb = batch.addVertex(bx, by);
      final vc = batch.addVertex(cx, cy);
      final vd = batch.addVertex(dx, dy);
      batch.addTriangle(va, vb, vd);
      batch.addTriangle(va, vd, vc);
      any = true;
    }
    return any;
  }

  /// Adds one polygon to [fill] and, when [outline] is given, its edges to
  /// [outline] as well.
  ///
  /// The two paths differ on the globe: the fill closes along the limb, while the
  /// outline must follow only the real edges — a stroke along the limb would draw
  /// a rim around the planet that MapLibre never shows.
  bool _addPolygon(
    Path fill,
    Path? outline,
    MvtFillPolygon polygon,
    _TileMapping mapping,
  ) {
    var any = false;
    final clipRing = mapping.clipRing;
    if (clipRing != null) {
      for (final ring in polygon.rings) {
        final clipped = clipRing(ring);
        if (clipped == null || clipped.fill.length < 3) continue;
        fill.addPolygon([for (final p in clipped.fill) Offset(p.x, p.y)], true);
        if (outline != null) {
          for (final run in clipped.strokeRuns) {
            if (run.length < 2) continue;
            outline.moveTo(run.first.x, run.first.y);
            for (var i = 1; i < run.length; i++) {
              outline.lineTo(run[i].x, run[i].y);
            }
          }
        }
        any = true;
      }
      return any;
    }

    for (var k = mapping.copies.$1; k <= mapping.copies.$2; k++) {
      final dx = k * mapping.worldSize;
      for (final ring in polygon.rings) {
        any = _addRing(fill, outline, ring, mapping.project, dx) || any;
      }
    }
    return any;
  }

  bool _addRing(
    Path fill,
    Path? outline,
    List<Vec2> ring,
    Vec2? Function(Vec2) project,
    double dx,
  ) {
    var started = false;
    for (final p in ring) {
      final s = project(p);
      if (s == null) {
        started = false;
        continue;
      }
      if (!started) {
        fill.moveTo(s.x + dx, s.y);
        outline?.moveTo(s.x + dx, s.y);
        started = true;
      } else {
        fill.lineTo(s.x + dx, s.y);
        outline?.lineTo(s.x + dx, s.y);
      }
    }
    if (started) {
      fill.close();
      outline?.close();
    }
    return started;
  }

  bool _addPolyline(
    Path path,
    MvtPolyline line,
    _TileMapping mapping, [
    List<double>? dashPx,
  ]) {
    var any = false;
    for (var k = mapping.copies.$1; k <= mapping.copies.$2; k++) {
      final dx = k * mapping.worldSize;
      final run = <Vec2>[];
      // Tile-space ends of the current run, needed for the dash phase anchor.
      Vec2? runStart;
      Vec2? runLast;

      void flush() {
        if (run.length < 2) {
          run.clear();
          runStart = null;
          runLast = null;
          return;
        }
        if (dashPx == null) {
          path.moveTo(run.first.x + dx, run.first.y);
          for (var i = 1; i < run.length; i++) {
            path.lineTo(run[i].x + dx, run[i].y);
          }
          any = true;
        } else {
          // Without a global anchor the pattern would restart at 0 for every
          // tile, putting a visible step in the dashes at each tile edge.
          final seed = mapping.dashSeed;
          final double phase;
          if (seed == null || runStart == null || runLast == null) {
            phase = 0;
          } else {
            phase = seed(
              runStart!,
              (runLast!.x - runStart!.x).abs() >=
                  (runLast!.y - runStart!.y).abs(),
            );
          }
          for (final dash in dashPolyline(run, dashPx, phase: phase)) {
            path.moveTo(dash.first.x + dx, dash.first.y);
            for (var i = 1; i < dash.length; i++) {
              path.lineTo(dash[i].x + dx, dash[i].y);
            }
            any = true;
          }
        }
        run.clear();
        runStart = null;
        runLast = null;
      }

      // Points are already subdivided in tile space (see `_DecodedTile`), so
      // projecting them one by one follows the sphere on both projections.
      // When the decoder pre-baked unit-sphere coordinates, use those instead:
      // the per-point `atan/exp + sin/cos` was the hot part of this loop.
      final points = line.points;
      final units = line.unitXYZ;
      final projectUnit = mapping.projectUnit;
      final useUnits = units != null && projectUnit != null;
      for (var i = 0; i < points.length; i++) {
        final p = points[i];
        final s = useUnits
            ? projectUnit(units[i * 3], units[i * 3 + 1], units[i * 3 + 2])
            : mapping.project(p);
        if (s == null) {
          flush();
          continue;
        }
        runStart ??= p;
        runLast = p;
        run.add(s);
      }
      flush();
    }
    return any;
  }

  /// Resolves `line-dasharray` (line-width multiples) to a validated list.
  List<double>? _dashPattern(StyleLayer layer, ExpressionContext ctx) {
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

  static int _argb(StyleColor color, double opacity) {
    final a = (color.a * opacity).round().clamp(0, 255);
    return (a << 24) |
        ((color.r & 0xff) << 16) |
        ((color.g & 0xff) << 8) |
        (color.b & 0xff);
  }

  static StrokeCap _strokeCap(String? value) => switch (value) {
        'round' => StrokeCap.round,
        'square' => StrokeCap.square,
        _ => StrokeCap.butt,
      };

  static StrokeJoin _strokeJoin(String? value) => switch (value) {
        'round' => StrokeJoin.round,
        'bevel' => StrokeJoin.bevel,
        _ => StrokeJoin.miter,
      };

  @override
  bool shouldRepaint(covariant _MvtPainter oldDelegate) =>
      oldDelegate.revision != revision ||
      oldDelegate.style != style ||
      oldDelegate.camera != camera ||
      oldDelegate.opacity != opacity ||
      oldDelegate.renderWorldCopies != renderWorldCopies ||
      // 图片组（radar / satellite / WAFS）经 `updateImageSource` 注册：它只
      // `notifyListeners`、**不** bump revision。若 camera 身份稳定，仅靠上面的
      // 比较不会触发重绘，导致新图片不出现。这里补上 imageSources 的身份比较
      // （每次注册都重建不可变 map），让控制器驱动的 raster 层及时刷新。
      oldDelegate.imageSources != imageSources ||
      oldDelegate.regionNotifier != regionNotifier ||
      oldDelegate.regionPolicy != regionPolicy;
}
