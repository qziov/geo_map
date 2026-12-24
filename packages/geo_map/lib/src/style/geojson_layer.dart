/// 一份 GeoJSON 的**两种画法**，由调用方按场景自己选：要**完美视觉**，还是要
/// **高速加载**。
///
/// ## 两种预设的取舍
///
/// | | `visualFidelity`（逐帧直绘） | `fastLoad`（瓦片索引） |
/// | --- | --- | --- |
/// | 几何 | 原始经纬度逐点投影，无任何裁剪折中 | 预切成虚拟瓦片，按 zoom 简化 |
/// | 瓦片边界 | 不存在 | 面留 4 tile units 亚像素缓冲（≈0.3px 的双层叠色） |
/// | 每帧成本 | `O(全量顶点)`，与可见范围无关 | `O(可见瓦片顶点)` |
/// | 首帧/加载 | 无额外成本 | 建索引一次（7.5 万顶点约 50ms，在 isolate 上） |
/// | 适合 | 要素少、要求像素级精确、或需要与 `GeoFeatureRegistry` 拾取严格一致 | 要素多、要平移流畅 |
///
/// 两条路用的都是同一套 `StyleSpec`：`fastLoad` 只是把几何换成 MVT 瓦片。
///
/// ## 样式要求（`fastLoad` 唯一需要注意的地方）
///
/// `MvtVectorLayer` 是按 `source-layer` 取图层的，所以切到 `fastLoad` 时样式里的
/// 每个 fill/line/symbol 层都必须带：
///
/// ```json
/// { "id": "zones", "type": "fill", "source": "geo", "source-layer": "geojson" }
/// ```
///
/// 名字要等于 [GeoJsonLayer.sourceLayer]（默认 `geojson`）。漏了不会报错但**什么
/// 都不画**，所以 [build] 里加了断言。
library;

import 'package:flutter/widgets.dart';
import 'package:geo_map_core/geo_map_core.dart';

import '../globe/image_overlay.dart' show ImageSource;
import 'geojson_tile_source.dart';
import '../region/region_policy.dart' show RegionPolicy;
import 'mvt_vector_layer.dart';
import 'sprite_atlas.dart';
import 'style_controller.dart';
import 'style_vector_layer.dart';

/// 渲染策略预设。
enum GeoJsonRenderPreset {
  /// **完美视觉**：逐帧直绘。几何按原始经纬度投影，没有瓦片边界、没有亚像素
  /// 缓冲、没有按 zoom 简化。代价是每帧 `O(全量顶点)`，与可见范围无关。
  visualFidelity,

  /// **高速加载**：瓦片索引。预切片后走 MVT 管线，每帧只碰可见瓦片，
  /// 代价是一次性的建索引与瓦片边界的亚像素折中。
  fastLoad,
}

/// 一份 GeoJSON 数据 + 一套样式，按 [preset] 选渲染策略。
///
/// ```dart
/// GeoJsonLayer(
///   features: sigmetFeatures,
///   controller: styleController,
///   preset: GeoJsonRenderPreset.fastLoad, // 要素多时
/// )
/// ```
///
/// 切 [preset] / 换 `features` 会自动重建索引（旧索引立即释放）；索引构建在
/// worker isolate 上，不阻塞首帧。
class GeoJsonLayer extends StatefulWidget {
  const GeoJsonLayer({
    super.key,
    required this.features,
    this.style,
    this.controller,
    this.preset = GeoJsonRenderPreset.visualFidelity,
    this.tileOptions,
    this.sourceLayer = 'geojson',
    this.maxCachedTiles = 256,
    this.opacity = 1.0,
    this.sprite,
    this.imageSources,
    this.placeholder,
    this.onDiagnostics,
    this.onSourceReady,
    this.regionNotifier,
    this.regionPolicy = RegionPolicy.standard,
  }) : assert(style != null || controller != null,
            'provide either style or controller');

  /// 数据。同一份实例会被复用；换新列表才会重建索引。
  final List<GeoJsonFeature> features;

  /// 静态样式；给了 [controller] 时忽略。
  final StyleSpec? style;

  /// 运行时样式中枢。
  final GeoStyleController? controller;

  final GeoJsonRenderPreset preset;

  /// 瓦片切片参数。只在 [GeoJsonRenderPreset.fastLoad] 下生效。
  ///
  /// 默认值即「安全档」：`indexMaxZoom=3`（平移期下钻最差 20~50µs）、
  /// `fillBuffer=4`（面缓冲压到亚像素）。要更顺的平移可设 `indexMaxZoom: 4`，
  /// 代价是建索引多约 40ms。
  final GeoJsonVtOptions? tileOptions;

  /// 整份数据在 MVT 里对应的图层名，要等于样式里的 `source-layer`。
  final String sourceLayer;

  /// 瓦片解码缓存上限（透传给 [MvtVectorLayer]）。
  final int maxCachedTiles;

  final double opacity;
  final SpriteAtlas? sprite;
  final Map<String, ImageSource>? imageSources;

  /// 索引构建期间显示的内容（默认什么都不画）。
  final Widget? placeholder;

  /// 瓦片路径的逐帧诊断回调。
  final ValueChanged<MvtDiagnostics>? onDiagnostics;

  /// 索引就绪：可以拿 `source.index` 读要素数/顶点数/节点数，或统计耗时。
  final ValueChanged<GeoJsonTileSource>? onSourceReady;

  /// Optional region filter forwarded to the active renderer
  /// (`StyleVectorLayer` or `MvtVectorLayer`).
  final ValueNotifier<RegionSnapshot>? regionNotifier;

  /// Per-layer region semantics forwarded with [regionNotifier].
  final RegionPolicy regionPolicy;

  @override
  State<GeoJsonLayer> createState() => _GeoJsonLayerState();
}

class _GeoJsonLayerState extends State<GeoJsonLayer> {
  GeoJsonTileSource? _source;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant GeoJsonLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final dataChanged = !identical(oldWidget.features, widget.features);
    final presetChanged = oldWidget.preset != widget.preset;
    final optionsChanged = oldWidget.tileOptions != widget.tileOptions;
    final layerChanged = oldWidget.sourceLayer != widget.sourceLayer;
    if (dataChanged || presetChanged || optionsChanged || layerChanged) {
      _syncSource();
    }
  }

  @override
  void dispose() {
    _source?.dispose();
    super.dispose();
  }

  /// 只在需要瓦片时建索引；切回直绘会立刻释放它。
  Future<void> _syncSource() async {
    if (widget.preset != GeoJsonRenderPreset.fastLoad) {
      _dropSource();
      return;
    }
    final generation = ++_generation;
    final source = await GeoJsonTileSource.build(
      widget.features,
      options: widget.tileOptions ?? const GeoJsonVtOptions(),
      layerName: widget.sourceLayer,
    );
    if (!mounted || generation != _generation) {
      source.dispose();
      return;
    }
    final previous = _source;
    setState(() => _source = source);
    previous?.dispose();
    widget.onSourceReady?.call(source);
  }

  void _dropSource() {
    _generation++;
    final previous = _source;
    if (previous == null) return;
    setState(() => _source = null);
    previous.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.preset == GeoJsonRenderPreset.visualFidelity) {
      return StyleVectorLayer(
        style: widget.style,
        controller: widget.controller,
        features: widget.features,
        opacity: widget.opacity,
        sprite: widget.sprite,
        imageSources: widget.imageSources,
        regionNotifier: widget.regionNotifier,
        regionPolicy: widget.regionPolicy,
      );
    }

    final source = _source;
    if (source == null) return widget.placeholder ?? const SizedBox.shrink();

    assert(
      _styleHasSourceLayer(),
      'GeoJsonRenderPreset.fastLoad 要求样式里每个 fill/line/symbol 层都带 '
      "`source-layer`（值为 '${widget.sourceLayer}'），否则 MvtVectorLayer 取不到"
      '几何、什么都不画。不想改样式请用 GeoJsonRenderPreset.visualFidelity。',
    );

    return MvtVectorLayer(
      key: ValueKey(source),
      source: source,
      style: widget.style,
      controller: widget.controller,
      opacity: widget.opacity,
      maxCachedTiles: widget.maxCachedTiles,
      sprite: widget.sprite,
      imageSources: widget.imageSources,
      regionNotifier: widget.regionNotifier,
      regionPolicy: widget.regionPolicy,
      onDiagnostics: widget.onDiagnostics,
    );
  }

  /// 调试期校验：至少有一个绘制层声明了 `source-layer`。
  bool _styleHasSourceLayer() {
    final spec = widget.controller?.spec ?? widget.style;
    if (spec == null) return true;
    for (final layer in spec.layers) {
      if (!layer.isSupported) continue;
      if (layer.type == 'background' || layer.type == 'raster') continue;
      if (layer.sourceLayer == null) return false;
    }
    return true;
  }
}
