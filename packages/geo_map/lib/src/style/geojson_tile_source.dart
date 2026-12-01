/// 把一份 GeoJSON 包成**瓦片源**，从而直接复用 MVT 那条已经调优过的渲染管线。
///
/// ## 为什么这么做
///
/// `MvtVectorLayer` 的传输层是抽象的（`GeoTileSource.fetch(z,x,y) → MVT 字节`），
/// 所以 GeoJSON 只需要「把自己切成瓦片并编码成 MVT」，就能白拿：
/// 解码池（worker isolate）、`unitXYZ` 预烘焙、瓦片级 LRU 共享缓存、体裁剪、
/// `ln.<layer>` 分层探针、符号碰撞——全部不用改一行。
///
/// 与之相对的是 `StyleVectorLayer`：它每帧遍历全量要素、逐条重建 `Path`，
/// 成本与「看得见多少」无关，大 GeoJSON 上去就是线性的帧时间。
///
/// ## 生命周期
///
/// 建索引是纯 CPU（`GeoJsonVtIndex.build`），走 [build] 时放进 `Isolate.run`，
/// 不阻塞首帧；web 没有 isolate，退化为内联（与 `mvt_async.dart` 同策略）。
///
/// ## 线程
///
/// 编码（`encodeVtTileToMvt`）发生在主 isolate 的 `fetch` 里。单块瓦片通常只有
/// 几十条要素、几百个顶点，实测在 0.1~0.5 ms 量级；解码仍然在 worker 上。
/// 若日后 `pm=decode` 证明编码是瓶颈，可以改成在 worker 里直接产出 `MvtTile`
/// 结构，省掉这趟序列化。
library;

import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:geo_map_core/geo_map_core.dart';

/// 编译目标是浏览器时为 true（与 `mvt_async.dart` 同一判据）。
const bool _isWeb = bool.fromEnvironment('dart.library.js_interop');

/// 一份 GeoJSON 数据集的瓦片源。
class GeoJsonTileSource implements GeoTileSource {
  GeoJsonTileSource.withIndex(
    this.index, {
    this.layerName = 'geojson',
    this.attribution = 'GeoJSON',
    this.maxCachedEncodes = 256,
  });

  /// 建索引（可能耗时）后构造。放进 `Isolate.run`，因此大文件也不卡首帧。
  static Future<GeoJsonTileSource> build(
    List<GeoJsonFeature> features, {
    GeoJsonVtOptions options = const GeoJsonVtOptions(),
    String layerName = 'geojson',
    String attribution = 'GeoJSON',
    int maxCachedEncodes = 256,
  }) async {
    final index = _isWeb
        ? GeoJsonVtIndex.build(features, options: options)
        : await Isolate.run(
            () => GeoJsonVtIndex.build(features, options: options),
          );
    return GeoJsonTileSource.withIndex(
      index,
      layerName: layerName,
      attribution: attribution,
      maxCachedEncodes: maxCachedEncodes,
    );
  }

  /// 切片索引。样式里的 `source-layer` 必须是 [layerName]。
  final GeoJsonVtIndex index;

  /// 整份数据只产出一个 MVT 图层，要素靠属性 + `filter` 区分。
  final String layerName;

  @override
  final String attribution;

  /// 编码结果缓存上限：同一块瓦片被 `MvtTileStore` 淘汰后重新请求时不必再编码。
  final int maxCachedEncodes;

  final LinkedHashMap<int, Uint8List> _encoded = LinkedHashMap<int, Uint8List>();

  /// 编码次数 / 最近一次编码耗时（诊断用）。
  int encodedTileCount = 0;
  int encodeMicros = 0;

  @override
  int get minZoom => 0;

  @override
  int get maxZoom => index.options.maxZoom;

  @override
  TileSchemeKind get scheme => TileSchemeKind.webMercator;

  @override
  TileRowOrder get rowOrder => TileRowOrder.xyzTopDown;

  /// 本地 CPU 切片，没有网络带宽问题；与默认并发一致即可。
  @override
  int get maxConcurrentRequests => GeoEngineTuning.maxParallelRequests;

  @override
  Future<TileFetchResult> fetch(int z, int x, int y) async {
    final key = (z << 58) | (x << 29) | y;
    final cached = _encoded.remove(key);
    if (cached != null) {
      _encoded[key] = cached;
      return TileFetchResult.ok(cached);
    }

    final tile = index.tile(z, x, y);
    if (tile == null) return const TileFetchResult.failed(TileFailureKind.notFound);

    final watch = Stopwatch()..start();
    final bytes = encodeVtTileToMvt(tile, layerName: layerName);
    watch.stop();
    encodedTileCount++;
    encodeMicros = watch.elapsedMicroseconds;

    _encoded[key] = bytes;
    while (_encoded.length > maxCachedEncodes) {
      _encoded.remove(_encoded.keys.first);
    }
    return TileFetchResult.ok(bytes);
  }

  @override
  void dispose() {
    _encoded.clear();
  }

  @override
  String toString() => 'GeoJsonTileSource(${index.sourceFeatureCount} features, '
      '${index.sourceVertexCount} vertices, node ${index.nodeCount})';
}
