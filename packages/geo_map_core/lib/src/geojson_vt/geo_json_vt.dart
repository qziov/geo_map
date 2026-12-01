/// **geojson-vt 的 Dart 版**：把一份 GeoJSON 预切成「按 zoom 索引的虚拟瓦片」。
///
/// ## 为什么需要
///
/// `StyleVectorLayer` 每帧遍历 source 的**全部**要素，逐个重建 `Path`、逐条重跑
/// 球面细分与地平线裁剪（见 `style_vector_layer.dart:273`）。成本 =
/// `O(全量顶点) × 帧率`，与「屏幕上看得见多少」无关——所以瓦片底图那套优化
/// （decode pool / unitXYZ / LRU）对它一点帮助都没有。
///
/// 这里按 geojson-vt 的思路把数据预切成瓦片，让渲染器只碰**可见瓦片里的那一小段
/// 几何**：
///
/// 1. **切片**：按 `indexMaxZoom` 逐级四分，每个节点把要素裁到「瓦片 ± buffer」，
///    因此越深的节点持有越少的几何（空间裁剪）；
/// 2. **按需下钻**：`indexMaxZoom` 以下的瓦片由 [`tile`] 从最近的祖先裁出来，
///    只算被请求的那一块（drill-down），并进 LRU；
/// 3. **按 zoom 简化**：输出时用瓦片单位容差做 Douglas–Peucker 并丢掉退化要素
///    （低 zoom 的顶点数因此下降一个数量级）。
///
/// ## 与 geojson-vt 的差别
///
/// * 要素在索引里存的是**归一化墨卡托坐标**（`x,y ∈ [0,1]`，y 向南），不是
///   每层各自的瓦片坐标——这样下钻时只需换裁剪矩形，不必逐点重标定；
/// * **不做经度展开**（与 geojson-vt 相同）：`unwrapLongitudes` 只能按「相邻
///   经度差取最短路径」猜，而 `-170°..170°` 这种**真实横跨 340°** 的面会被猜成
///   日界线旁 20° 宽的细条，属于静默改数据。因此跨 180° 的线/面按契约需要
///   调用方先切开（`splitRingAtSeam` / `unwrapLongitudes` 在
///   `math/antimeridian.dart`）。
///
/// ## 内存
///
/// 每个索引节点各持一份裁剪结果，总量约为原始顶点数的 `indexMaxZoom + 1` 倍
/// （默认 4 倍）。`maxZoom` 只限制下钻深度，不增加常驻内存。
library;

import 'dart:collection';
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../math/geo_geometry.dart' show Vec2;
import '../math/projections.dart' show clampMercatorLat, mercatorTAt;
import '../mvt/mvt.dart' show mvtRingSignedArea;
import '../mvt/mvt_simplify.dart'
    show polylineLength, ringIsTiny, simplifyPolyline, simplifyRing;
import '../style/geojson.dart';
import 'geo_json_vt_clip.dart';

/// 切片参数。默认值与 geojson-vt 对齐（extent 4096 / buffer 64 / tolerance 3）。
class GeoJsonVtOptions {
  const GeoJsonVtOptions({
    this.maxZoom = 14,
    this.indexMaxZoom = 3,
    this.extent = 4096,
    this.buffer = 64,
    this.tolerance = 3,
    this.maxCachedTiles = 512,
  });

  /// 允许请求的最高瓦片层级。超过就返回 `null`（引擎会回退到父级 overzoom）。
  final int maxZoom;

  /// 建索引时**预先**四分到的最深层级。越大首次构建越慢、内存越高，但下钻成本
  /// 越低。3 层 ≈ 85 个节点，前端切一次几十毫秒。
  final int indexMaxZoom;

  /// 瓦片坐标上限（MVT 默认 4096）。
  final int extent;

  /// 瓦片四周的缓冲区（tile units）。裁到 `0..extent` 会把线端圆头、虚线相位
  /// 和 `line-width` 的外扩一刀切断，所以几何必须溢出瓦片边界。
  final int buffer;

  /// 输出时的简化容差（tile units）。瓦片在它自己的 zoom 上大约都是 256~512 px，
  /// 所以这个值在屏幕上是**近似恒定**的亚像素量，不需要随 z 缩放。
  final double tolerance;

  /// 生成的下钻瓦片缓存上限。超过按 LRU 淘汰。
  final int maxCachedTiles;

  GeoJsonVtOptions copyWith({
    int? maxZoom,
    int? indexMaxZoom,
    int? extent,
    int? buffer,
    double? tolerance,
    int? maxCachedTiles,
  }) =>
      GeoJsonVtOptions(
        maxZoom: maxZoom ?? this.maxZoom,
        indexMaxZoom: indexMaxZoom ?? this.indexMaxZoom,
        extent: extent ?? this.extent,
        buffer: buffer ?? this.buffer,
        tolerance: tolerance ?? this.tolerance,
        maxCachedTiles: maxCachedTiles ?? this.maxCachedTiles,
      );

  @override
  String toString() => 'GeoJsonVtOptions(index≤$indexMaxZoom, max≤$maxZoom, '
      'extent=$extent, buffer=$buffer, tol=$tolerance)';
}

/// 瓦片内一条要素的几何类型（与 MVT 的 `GeomType` 一一对应）。
enum VtGeomKind { point, line, polygon }

/// 一块虚拟瓦片里的一条要素，坐标已换算成**瓦片单位**（`0..extent`，y 向下）。
class VtTileFeature {
  const VtTileFeature({
    this.id,
    required this.properties,
    required this.kind,
    required this.geometry,
  });

  /// 数值型要素 id（MVT 的 `id` 是 uint64，字符串 id 不进瓦片）。
  final int? id;
  final Map<String, Object?> properties;
  final VtGeomKind kind;

  /// 点：每个元素是单点数组；线：开放折线；面：闭合环（首尾相同，外环在前）。
  final List<List<Vec2>> geometry;
}

/// 一块虚拟瓦片。
class VtTile {
  const VtTile({
    required this.z,
    required this.x,
    required this.y,
    required this.extent,
    required this.features,
  });

  final int z;
  final int x;
  final int y;
  final int extent;
  final List<VtTileFeature> features;

  bool get isEmpty => features.isEmpty;

  @override
  String toString() => 'VtTile(z$x/$y, ${features.length} features)';
}

/// 建好索引的 GeoJSON 数据集。
class GeoJsonVtIndex {
  GeoJsonVtIndex._(this.options)
      : _nodes = <int, _Node>{},
        _drilled = <int, _Node>{},
        _tiles = LinkedHashMap<int, VtTile>();

  /// 从已解析的要素建索引（纯 CPU，适合放进 isolate）。
  static GeoJsonVtIndex build(
    List<GeoJsonFeature> features, {
    GeoJsonVtOptions options = const GeoJsonVtOptions(),
  }) {
    final index = GeoJsonVtIndex._(options);
    final projected = <_RawFeature>[];
    var vertices = 0;
    for (final feature in features) {
      final raw = _projectFeature(feature);
      if (raw == null) continue;
      projected.add(raw);
      vertices += raw.vertexCount;
    }
    index.sourceFeatureCount = features.length;
    index.sourceVertexCount = vertices;

    final root = index._buildNode(0, 0, 0, projected);
    if (root != null) {
      index._nodes[_key(0, 0, 0)] = root;
      index._splitRecursive(root);
    }
    return index;
  }

  final GeoJsonVtOptions options;

  /// 建索引时的节点（`z ≤ indexMaxZoom`），常驻。
  final Map<int, _Node> _nodes;

  /// 下钻生成的节点，按 LRU 限容——否则平移一圈就把内存吃满。
  final Map<int, _Node> _drilled;

  /// 已输出的瓦片（含「空」标记，避免反复下钻同一块空地）。
  final LinkedHashMap<int, VtTile> _tiles;

  /// 输入要素数（含被跳过的点/几何）。
  int sourceFeatureCount = 0;

  /// 输入顶点数。
  int sourceVertexCount = 0;

  /// 建索引留下的节点数（诊断用）。
  int get nodeCount => _nodes.length;

  /// 当前缓存的下钻节点数（诊断用）。
  int get drilledCount => _drilled.length;

  /// 取一块瓦片；`null` 表示这块瓦片里没有要素（或超出 [GeoJsonVtOptions.maxZoom]）。
  VtTile? tile(int z, int x, int y) {
    if (z < 0 || z > options.maxZoom) return null;
    final max = 1 << z;
    if (x < 0 || y < 0 || x >= max || y >= max) return null;

    final key = _key(z, x, y);
    final cached = _tiles.remove(key);
    if (cached != null) {
      _tiles[key] = cached;
      return cached.isEmpty ? null : cached;
    }

    final node = _nodeFor(z, x, y);
    if (node == null) {
      _remember(key, const VtTile(z: 0, x: 0, y: 0, extent: 0, features: []));
      return null;
    }
    final tile = _wrap(node);
    _remember(key, tile);
    return tile.isEmpty ? null : tile;
  }

  /// 找到 `(z,x,y)` 对应的节点：最近的已索引祖先 + 逐级下钻。
  _Node? _nodeFor(int z, int x, int y) {
    _Node? node;
    for (var nz = math.min(z, options.indexMaxZoom); nz >= 0; nz--) {
      final shift = z - nz;
      node = _nodes[_key(nz, x >> shift, y >> shift)] ??
          _drilled[_key(nz, x >> shift, y >> shift)];
      if (node != null) break;
    }
    if (node == null) return null;

    while (node!.z < z) {
      final shift = z - node.z - 1;
      final cx = x >> shift;
      final cy = y >> shift;
      final key = _key(node.z + 1, cx, cy);
      var child = _drilled[key];
      if (child == null) {
        child = _buildNode(node.z + 1, cx, cy, node.features);
        if (child == null) return null;
        _rememberDrilled(key, child);
      }
      node = child;
    }
    return node;
  }

  void _remember(int key, VtTile tile) {
    _tiles[key] = tile;
    while (_tiles.length > options.maxCachedTiles) {
      _tiles.remove(_tiles.keys.first);
    }
  }

  void _rememberDrilled(int key, _Node node) {
    _drilled[key] = node;
    while (_drilled.length > options.maxCachedTiles) {
      _drilled.remove(_drilled.keys.first);
    }
  }

  /// 逐级四分到 [GeoJsonVtOptions.indexMaxZoom]。
  void _splitRecursive(_Node node) {
    if (node.z >= options.indexMaxZoom) return;
    for (var dy = 0; dy < 2; dy++) {
      for (var dx = 0; dx < 2; dx++) {
        final z = node.z + 1;
        final x = node.x * 2 + dx;
        final y = node.y * 2 + dy;
        final child = _buildNode(z, x, y, node.features);
        if (child == null) continue;
        _nodes[_key(z, x, y)] = child;
        _splitRecursive(child);
      }
    }
  }

  /// 把 [features] 裁到 `(z,x,y) ± buffer`；空节点返回 `null`。
  _Node? _buildNode(int z, int x, int y, List<_RawFeature> features) {
    final size = 1.0 / (1 << z);
    final pad = options.buffer / options.extent * size;
    final bounds = VtBounds(
      x * size,
      y * size,
      (x + 1) * size,
      (y + 1) * size,
    ).inflate(pad);

    final out = <_RawFeature>[];
    for (final feature in features) {
      if (!feature.bounds.overlaps(bounds)) continue;
      final clipped = _clipRaw(feature, bounds);
      if (clipped != null) out.add(clipped);
    }
    if (out.isEmpty) return null;
    return _Node(z: z, x: x, y: y, features: out);
  }

  _RawFeature? _clipRaw(_RawFeature feature, VtBounds bounds) {
    final geometry = <List<Vec2>>[];
    switch (feature.kind) {
      case VtGeomKind.point:
        for (final ring in feature.geometry) {
          final p = ring.first;
          if (bounds.contains(p)) geometry.add(<Vec2>[p]);
        }
      case VtGeomKind.line:
        for (final line in feature.geometry) {
          geometry.addAll(clipLineToBounds(line, bounds));
        }
      case VtGeomKind.polygon:
        for (final ring in feature.geometry) {
          final clipped = clipRingToBounds(ring, bounds);
          if (clipped != null) geometry.add(clipped);
        }
    }
    if (geometry.isEmpty) return null;
    return feature.withGeometry(geometry);
  }

  /// 节点 → 输出瓦片：换算到瓦片单位、按 zoom 简化、丢掉退化要素。
  VtTile _wrap(_Node node) {
    final size = 1.0 / (1 << node.z);
    final k = options.extent / size;
    final tol = options.tolerance;
    final originX = node.x * size;
    final originY = node.y * size;

    Vec2 toTile(Vec2 p) => Vec2((p.x - originX) * k, (p.y - originY) * k);

    final features = <VtTileFeature>[];
    for (final feature in node.features) {
      final geometry = <List<Vec2>>[];
      switch (feature.kind) {
        case VtGeomKind.point:
          for (final ring in feature.geometry) {
            geometry.add(<Vec2>[toTile(ring.first)]);
          }
        case VtGeomKind.line:
          for (final line in feature.geometry) {
            final mapped = <Vec2>[for (final p in line) toTile(p)];
            final simplified = simplifyPolyline(mapped, tol);
            if (simplified.length < 2) continue;
            if (polylineLength(simplified) < tol) continue;
            geometry.add(simplified);
          }
        case VtGeomKind.polygon:
          for (final ring in feature.geometry) {
            final mapped = <Vec2>[for (final p in ring) toTile(p)];
            final simplified = simplifyRing(mapped, tol);
            if (simplified.length < 4) continue;
            if (ringIsTiny(simplified, tol)) continue;
            geometry.add(simplified);
          }
      }
      if (geometry.isEmpty) continue;
      features.add(
        VtTileFeature(
          id: feature.id,
          properties: feature.properties,
          kind: feature.kind,
          geometry: geometry,
        ),
      );
    }
    return VtTile(
      z: node.z,
      x: node.x,
      y: node.y,
      extent: options.extent,
      features: features,
    );
  }

  @override
  String toString() => 'GeoJsonVtIndex(${_nodes.length} nodes, '
      '$sourceFeatureCount features, $sourceVertexCount vertices)';
}

/// 索引内部：一块瓦片节点持有的要素（归一化墨卡托坐标）。
class _Node {
  _Node({required this.z, required this.x, required this.y, required this.features});
  final int z;
  final int x;
  final int y;
  final List<_RawFeature> features;
}

/// 索引内部：一条投影 + 绕向归一化后的要素。
class _RawFeature {
  _RawFeature({
    required this.id,
    required this.properties,
    required this.kind,
    required this.geometry,
  }) : bounds = _boundsOf(geometry);

  final int? id;
  final Map<String, Object?> properties;
  final VtGeomKind kind;
  final List<List<Vec2>> geometry;
  final VtBounds bounds;

  int get vertexCount {
    var n = 0;
    for (final part in geometry) {
      n += part.length;
    }
    return n;
  }

  _RawFeature withGeometry(List<List<Vec2>> next) => _RawFeature(
        id: id,
        properties: properties,
        kind: kind,
        geometry: next,
      );

  static VtBounds _boundsOf(List<List<Vec2>> geometry) {
    VtBounds? out;
    for (final part in geometry) {
      final b = boundsOfPoints(part);
      if (b == null) continue;
      out = out == null ? b : mergeBounds(out, b);
    }
    return out ?? const VtBounds(0, 0, 0, 0);
  }
}

/// 投影一条 GeoJSON 要素；点/线/面之外的类型返回 `null`。
_RawFeature? _projectFeature(GeoJsonFeature feature) {
  final id = int.tryParse(feature.id ?? '');
  final properties = feature.properties;

  switch (feature.geometry) {
    case PointGeometry(:final point):
      final p = _projectLatLng(point);
      return _RawFeature(
        id: id,
        properties: properties,
        kind: VtGeomKind.point,
        geometry: <List<Vec2>>[
          <Vec2>[p],
        ],
      );
    case LineStringGeometry(:final points):
      final line = _projectLine(points);
      if (line.length < 2) return null;
      return _RawFeature(
        id: id,
        properties: properties,
        kind: VtGeomKind.line,
        geometry: <List<Vec2>>[line],
      );
    case MultiLineStringGeometry(:final lines):
      final parts = <List<Vec2>>[];
      for (final line in lines) {
        final projected = _projectLine(line);
        if (projected.length >= 2) parts.add(projected);
      }
      if (parts.isEmpty) return null;
      return _RawFeature(
        id: id,
        properties: properties,
        kind: VtGeomKind.line,
        geometry: parts,
      );
    case PolygonGeometry(:final rings):
      final normalized = _normalizeRingSet(rings);
      if (normalized.isEmpty) return null;
      return _RawFeature(
        id: id,
        properties: properties,
        kind: VtGeomKind.polygon,
        geometry: normalized,
      );
    case MultiPolygonGeometry(:final polygons):
      final all = <List<Vec2>>[];
      for (final polygon in polygons) {
        all.addAll(_normalizeRingSet(polygon));
      }
      if (all.isEmpty) return null;
      return _RawFeature(
        id: id,
        properties: properties,
        kind: VtGeomKind.polygon,
        geometry: all,
      );
  }
}

/// 环集合：投影 + 绕向归一化（外环「屏幕上顺时针」= 面积为正，内环相反）。
///
/// 绕向口径必须与 `mvtRingSignedArea` 一致，否则 `classifyMvtPolygonRings`
/// 会把洞当成新的外环，填充直接翻掉。
List<List<Vec2>> _normalizeRingSet(List<List<LatLng>> rings) {
  final out = <List<Vec2>>[];
  for (var i = 0; i < rings.length; i++) {
    final projected = _projectLine(rings[i]);
    if (projected.length < 3) continue;
    final closed = _closeRing(projected);
    if (closed == null) continue;
    final wantPositive = i == 0;
    final positive = mvtRingSignedArea(closed) > 0;
    out.add(positive == wantPositive ? closed : closed.reversed.toList());
  }
  return out;
}

List<Vec2>? _closeRing(List<Vec2> points) {
  final open = points.length >= 2 &&
          (points.first.x - points.last.x).abs() < 1e-12 &&
          (points.first.y - points.last.y).abs() < 1e-12
      ? points.sublist(0, points.length - 1)
      : points;
  if (open.length < 3) return null;
  return <Vec2>[...open, open.first];
}

Vec2 _projectLatLng(LatLng ll) => Vec2(
      (ll.longitude + 180.0) / 360.0,
      mercatorTAt(clampMercatorLat(ll.latitude)),
    );

/// 投影一条折线：逐点线性映射到 `x ∈ [0,1]`。
///
/// **不做经度展开**——这一点与 geojson-vt 一致，也是刻意的：展开只能按「相邻
/// 经度差取最短路径」来猜，而对 `-170°..170°` 这种**真实横跨 340°** 的面，
/// 猜短路径会把它压成日界线旁 20° 宽的细条，属于静默改数据。代价是跨 180°
/// 的线/面会横贯全球——按契约由调用方（或未来的 `splitAtSeam`）先切开。
List<Vec2> _projectLine(List<LatLng> points) => <Vec2>[
      for (final ll in points)
        Vec2(
          (ll.longitude + 180.0) / 360.0,
          mercatorTAt(clampMercatorLat(ll.latitude)),
        ),
    ];

/// `(z, x, y)` 打包成一个 int 作 Map 键：`z ≤ 20` 时 `x/y < 2^29` 无碰撞。
int _key(int z, int x, int y) => (z << 58) | (x << 29) | y;
