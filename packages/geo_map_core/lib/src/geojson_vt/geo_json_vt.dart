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
/// * **跨 180° 经线**：按「相邻经度差取最短路径」展开（与 `StyleVectorLayer`
///   的 `unwrapLongitudes` 同口径），展开后越出世界的部分在**投影阶段**就按
///   `[0,1]` 边界切成两片（`_splitToWorld`），索引里不再持有世界副本。于是跨
///   日界线的线/面各留在自己那侧，不会拉出绕球的长弦，也不会在低 zoom 的整世界
///   瓦片里被重复绘制。
///
/// ## 内存
///
/// 每个索引节点各持一份裁剪结果，总量约为原始顶点数的 `indexMaxZoom + 1` 倍
/// （默认 3 倍）。`maxZoom` 只限制下钻深度，不增加常驻内存。
library;

import 'dart:collection';
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../math/geo_geometry.dart' show Vec2;
import '../math/projections.dart'
    show clampMercatorLat, mercatorTAt, wrapLongitude;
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
    this.fillBuffer = 4,
    this.tolerance = 3,
    this.minLength = 0,
    this.minArea = 0,
    this.maxCachedTiles = 512,
  });

  /// 允许请求的最高瓦片层级。超过就返回 `null`（引擎会回退到父级 overzoom）。
  final int maxZoom;

  /// 建索引时**预先**四分到的最深层级。
  ///
  /// 这是「加载成本」与「**平移**成本」之间唯一的旋钮。两块成本必须分开看：
  ///
  /// | indexMaxZoom | 建索引 | 节点 | 平移 200 块合计 | p95 | 单块最差 |
  /// | --- | --- | --- | --- | --- | --- |
  /// | 2 | 41~51ms | 21 | 44.7ms | 538µs | **7.2ms（全在下钻）** |
  /// | 3 | 54~66ms | 69 | 24.5ms | 196µs | 5.4ms |
  /// | 4 | 75~108ms | 234 | 19.8ms | 184µs | 4.5ms |
  /// | 5 | 71~116ms | 855 | 19.8ms | 199µs | 4.0ms |
  ///
  /// 取 3 而不是「建索引更便宜」的 2：2 层时每块新瓦片要从 z2 一路下钻 4 级，
  /// 下钻是**同步跑在 `fetch` 里**的，单块 7.2ms 会直接掉帧（用户实测「平移
  /// 卡顿」）。3 层以上下钻最差只剩 20~50µs，剩下的 4~5ms 是密集瓦片的编码，
  /// 那是另一条路（可挪进 worker）。
  final int indexMaxZoom;

  /// 瓦片坐标上限（MVT 默认 4096）。
  final int extent;

  /// 瓦片四周的缓冲区（tile units）。裁到 `0..extent` 会把线端圆头、虚线相位
  /// 和 `line-width` 的外扩一刀切断，所以线段几何必须溢出瓦片边界。
  final int buffer;

  /// **面**要素的缓冲区（tile units），默认 4。
  ///
  /// 面不能和线共用 [buffer]：填充是半透明叠色，相邻瓦片各自把 buffer 里的
  /// 同一片区域画一遍，重叠带会**混两次 alpha**（0.28 → 约 0.48），在瓦片边界
  /// 现出规则的深色/更艳网格。MapLibre 用模板缓冲保证每像素只画一次，Canvas
  /// 没有 stencil，而 `fillBatcher` 把所有瓦片合成一次 `drawVertices`，也不能
  /// 退化成逐瓦片裁剪。
  ///
  /// 所以把面的 buffer 压到亚像素：4 单位在 4096 的瓦片上是 0.1%（300px 的瓦片
  /// 约 0.3px），既盖住抗锯齿接缝，又让双重混合带落到看不见的尺度。取 4 而不是
  /// 2 是留一倍余量给高倍屏与 overzoom（父瓦片放大绘制时缓冲带同比放大）。
  final int fillBuffer;

  /// 输出时的简化容差（tile units）。瓦片在它自己的 zoom 上大约都是 256~512 px，
  /// 所以这个值在屏幕上是**近似恒定**的亚像素量，不需要随 z 缩放。
  final double tolerance;

  /// 输出时丢弃折线的**最小长度**（tile units）。`0` = 不丢弃。
  ///
  /// 下钻到 z > indexMaxZoom 时几何会被重新裁剪，原来横跨整块瓦片的线可能变成
  /// 只占几个 tile units 的短片段。若不加长度下限，这些片段仍会被保留；但若
  /// 误用 [tolerance]（默认 3）做阈值，正常大小的边界线在深钻后会被误杀。
  /// 建议取与 [tolerance] 同量级但明显更小的值（如 `tolerance * 0.3`），
  /// 或直接设为 `0` 交给 MVT 解码侧的 `minLength` 做 LOD 丢弃。
  final double minLength;

  /// 输出时丢弃环的**最小面积**（tile² units）。`0` = 不丢弃。
  ///
  /// 同理，下钻裁剪后多边形环的面积会缩小。[tolerance] 是**长度**单位
  /// （tile units），不能当面积阈值用（单位是 tile²，差一个数量级）。
  /// 建议取 `tolerance * 0.3` 的平方（≈ `0.9 * tolerance²` 的线性比例），
  /// 或设为 `0` 交给 MVT 解码侧的 `minArea` 做 LOD 丢弃。
  final double minArea;

  /// 生成的下钻瓦片缓存上限。超过按 LRU 淘汰。
  final int maxCachedTiles;

  GeoJsonVtOptions copyWith({
    int? maxZoom,
    int? indexMaxZoom,
    int? extent,
    int? buffer,
    int? fillBuffer,
    double? tolerance,
    double? minLength,
    double? minArea,
    int? maxCachedTiles,
  }) =>
      GeoJsonVtOptions(
        maxZoom: maxZoom ?? this.maxZoom,
        indexMaxZoom: indexMaxZoom ?? this.indexMaxZoom,
        extent: extent ?? this.extent,
        buffer: buffer ?? this.buffer,
        fillBuffer: fillBuffer ?? this.fillBuffer,
        tolerance: tolerance ?? this.tolerance,
        minLength: minLength ?? this.minLength,
        minArea: minArea ?? this.minArea,
        maxCachedTiles: maxCachedTiles ?? this.maxCachedTiles,
      );

  @override
  String toString() => 'GeoJsonVtOptions(index≤$indexMaxZoom, max≤$maxZoom, '
      'extent=$extent, buffer=$buffer/$fillBuffer, tol=$tolerance, '
      'minLen=$minLength, minArea=$minArea)';

  @override
  bool operator ==(Object other) =>
      other is GeoJsonVtOptions &&
      other.maxZoom == maxZoom &&
      other.indexMaxZoom == indexMaxZoom &&
      other.extent == extent &&
      other.buffer == buffer &&
      other.fillBuffer == fillBuffer &&
      other.tolerance == tolerance &&
      other.minLength == minLength &&
      other.minArea == minArea &&
      other.maxCachedTiles == maxCachedTiles;

  @override
  int get hashCode => Object.hash(
        maxZoom,
        indexMaxZoom,
        extent,
        buffer,
        fillBuffer,
        tolerance,
        minLength,
        minArea,
        maxCachedTiles,
      );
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
    final tile = VtBounds(x * size, y * size, (x + 1) * size, (y + 1) * size);
    // 面与线用不同的 buffer —— 面的半透明填充一旦重叠就会混两次 alpha，
    // 见 [GeoJsonVtOptions.fillBuffer]。
    final lineBounds = tile.inflate(options.buffer / options.extent * size);
    final fillBounds = tile.inflate(options.fillBuffer / options.extent * size);

    final out = <_RawFeature>[];
    for (final feature in features) {
      final bounds =
          feature.kind == VtGeomKind.polygon ? fillBounds : lineBounds;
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
  ///
  /// 简化容差用 [GeoJsonVtOptions.tolerance]（长度单位），退化阈值用
  /// [GeoJsonVtOptions.minLength] / [GeoJsonVtOptions.minArea]（独立参数）。
  /// 原先把 [GeoJsonVtOptions.tolerance] 同时当面积阈值用是 bug：单位差一个
  /// 量级（tile units vs tile²），下钻裁剪后的短线/小环会被误杀。
  VtTile _wrap(_Node node) {
    final size = 1.0 / (1 << node.z);
    final k = options.extent / size;
    final tol = options.tolerance;
    final minLength = options.minLength;
    final minArea = options.minArea;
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
            if (minLength > 0 && polylineLength(simplified) < minLength) continue;
            geometry.add(simplified);
          }
        case VtGeomKind.polygon:
          for (final ring in feature.geometry) {
            final mapped = <Vec2>[for (final p in ring) toTile(p)];
            final simplified = simplifyRing(mapped, tol);
            if (simplified.length < 4) continue;
            if (minArea > 0 && ringIsTiny(simplified, minArea)) continue;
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
      final parts = _splitToWorld(_projectLine(points), isRing: false);
      if (parts.isEmpty) return null;
      return _RawFeature(
        id: id,
        properties: properties,
        kind: VtGeomKind.line,
        geometry: parts,
      );
    case MultiLineStringGeometry(:final lines):
      final parts = <List<Vec2>>[];
      for (final line in lines) {
        parts.addAll(_splitToWorld(_projectLine(line), isRing: false));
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

/// 环集合：投影 + 绕向归一化（外环「屏幕上顺时针」= 面积为正，内环相反）+
/// 按世界边界切段。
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
    final oriented = positive == wantPositive ? closed : closed.reversed.toList();
    out.addAll(_splitToWorld(oriented, isRing: true));
  }
  return out;
}

/// 世界矩形（归一化墨卡托，`[0,1]²`）。
const VtBounds _worldRect = VtBounds(0, 0, 1, 1);

/// 把**展开后**的折线/环切进世界矩形，返回落在世界内的若干片。
///
/// 为什么在投影阶段切、而不是在切片阶段给每块瓦片复制 `±1` 平移副本：低 zoom 的
/// 瓦片把整个世界连同 buffer 都罩住，本体和副本会**同时**落进同一块瓦片（重复
/// 绘制），而且副本会沿层级一路级联（父节点里已有两份，子节点再各复制一次）。
/// 先切干净，索引里每条要素就只剩「自己那一段」，切片阶段只做普通矩形裁剪。
///
/// **绝大多数要素不跨日界线**，所以第一件事是判包围盒：完全落在 `[0,1]²` 里就
/// 原样返回，零额外分配、零额外裁剪。只有真正越界的要素才付裁剪的钱，而且最多
/// 只做两次（本体 + 越界那一侧的平移副本）。
List<List<Vec2>> _splitToWorld(List<Vec2> part, {required bool isRing}) {
  if (part.isEmpty) return const [];
  final bounds = boundsOfPoints(part);
  if (bounds == null) return const [];
  if (bounds.minX >= 0 &&
      bounds.maxX <= 1 &&
      bounds.minY >= 0 &&
      bounds.maxY <= 1) {
    return <List<Vec2>>[part];
  }

  final out = <List<Vec2>>[];
  void addShift(double shift) {
    final moved = shift == 0 ? part : _shiftLine(part, shift);
    if (isRing) {
      final clipped = clipRingToBounds(moved, _worldRect);
      if (clipped != null) out.add(clipped);
    } else {
      for (final run in clipLineToBounds(moved, _worldRect)) {
        if (run.length >= 2) out.add(run);
      }
    }
  }

  // 本体只要还有一段在世界里就要留；越界侧再补一份平移副本。
  if (bounds.minX < 1 && bounds.maxX > 0) addShift(0);
  if (bounds.maxX > 1) addShift(-1);
  if (bounds.minX < 0) addShift(1);
  return out;
}

List<Vec2> _shiftLine(List<Vec2> points, double dx) =>
    <Vec2>[for (final p in points) Vec2(p.x + dx, p.y)];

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
      (wrapLongitude(ll.longitude) + 180.0) / 360.0,
      mercatorTAt(clampMercatorLat(ll.latitude)),
    );

/// 投影一条折线：按「相邻经度差取最短路径」累积展开后映射到 x。
///
/// 展开口径必须与 `StyleVectorLayer`（`unwrapLongitudes`）**一致**，否则同一份
/// 数据在「直绘」和「瓦片」两条路径上会画出不同的东西。展开后 x 可能落在
/// `[0,1]` 之外，由 [_splitToWorld] 按世界边界切成两片——于是跨日界线的线/面
/// 各留在自己那侧，而不是拉出一条绕球的长弦。
List<Vec2> _projectLine(List<LatLng> points) {
  final out = <Vec2>[];
  double? previousLng;
  var unwrapped = 0.0;
  for (final ll in points) {
    final lng = ll.longitude;
    if (previousLng == null) {
      unwrapped = lng;
    } else {
      unwrapped += wrapLongitude(lng - previousLng);
    }
    previousLng = lng;
    out.add(
      Vec2(
        (unwrapped + 180.0) / 360.0,
        mercatorTAt(clampMercatorLat(ll.latitude)),
      ),
    );
  }
  return out;
}

/// `(z, x, y)` 打包成一个 int 作 Map 键：`z ≤ 20` 时 `x/y < 2^29` 无碰撞。
int _key(int z, int x, int y) => (z << 58) | (x << 29) | y;
