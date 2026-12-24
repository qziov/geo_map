/// The map host: vendored (fork) camera + the shared tile engine + gestures.
///
/// The rendering stack is the lab-proven one: a single [TileLayer] driven by
/// a [TileEngine]; 2D and 3D differ only in the projection and the geometry
/// backend, so both modes share one tile cache.
library;

import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/widgets.dart';

import 'package:latlong2/latlong.dart';

import '../camera/geo_map_controller.dart';
import '../engine/tile_engine.dart';
import '../engine/tile_layer.dart';
import '../globe/tile_source.dart';
import '../gesture/globe_gesture_overlay.dart';
import '../vendor/flutter_map_camera/flutter_map_camera.dart';
import '../diagnostics/perf_probe.dart';
import 'fps_overlay.dart';
import 'map_handle.dart';
import 'perf_overlay.dart';

class GeoMapOptions {
  const GeoMapOptions({
    this.initialCenter = const LatLng(30, 105),
    this.initialZoom = 4.2,
    this.minZoom = 1,
    this.maxZoom = 8,
    this.useGlobe = true,
    this.background = const Color(0xFF000000),
    this.showFps = false,
    this.showPerfReport = false,
    this.fpsAlignment = Alignment.bottomLeft,
    this.fpsPadding = const EdgeInsets.only(left: 110, bottom: 16),
    this.autoRotate = false,
    this.autoRotateSpeed = 6,
    this.interactionOverzoomBias = 1,
  });

  final LatLng initialCenter;
  final double initialZoom;
  final double minZoom;
  final double maxZoom;

  /// true = 正交球面（3D）；false = Web Mercator 平面（2D）。
  /// 切换时 center/zoom 连续（经 delegate 的 anchorCenter 各自实现）。
  final bool useGlobe;

  final Color background;

  /// 初始化后是否自动旋转（**仅球体模式**；平面模式会忽略）。
  ///
  /// 运行时用 `GeoMapController.startAutoRotate()` / `stopAutoRotate()` /
  /// `setAutoRotateSpeed()` 控制，这里只是初始值。
  final bool autoRotate;

  /// 自动旋转速度（度/秒，正值向东）。6 ≈ 一分钟一圈。
  final double autoRotateSpeed;

  /// 是否在地图组件内显示实时帧率叠加层（调试 / 性能分析用）。
  ///
  /// 默认 false：叠加层不挂载，零开销。开启后由 [FpsOverlay] 用 Ticker 持续
  /// 心跳测帧，关闭时（或被移除时）Ticker 停止，不再产生额外帧。
  final bool showFps;

  /// FPS 叠加层在地图内的对齐位置（仅在 [showFps] 为 true 时生效）。
  ///
  /// 默认左下角：与 app 的缩放条/归属条错开。若宿主在底部铺了自己的面板
  /// （如示例的配置面板），务必改成 [Alignment.topRight] 之类，否则读数会被
  /// 面板挡住，看起来像「开了但没显示」。
  final AlignmentGeometry fpsAlignment;

  /// FPS 叠加层距对齐边的内边距（配合 [fpsAlignment] 避开其它悬浮 UI）。
  final EdgeInsetsGeometry fpsPadding;

  /// 是否显示**性能报表**（比 [showFps] 详细：单帧 build/raster、MVT 绘制、
  /// 瓦片 fetch/decode 耗时、jank 计数、瓦片就绪度）。
  ///
  /// 与 [showFps] 互斥——报表本身已含 FPS，两个都开只会叠两张表、并跑两个
  /// Ticker。位置复用 [fpsAlignment] / [fpsPadding]。
  final bool showPerfReport;

  /// 相机交互期（拖动 / 缩放）数据瓦片下压级数，类似 MapLibre `overscaledZ`。
  ///
  /// - `0`：关闭，始终用当前 zoom 的瓦片（最清晰，最卡）
  /// - `1`：粗一级，瓦片数约 1/4（库默认，保守）
  /// - `2`：粗两级，瓦片数约 1/16（App 默认；OHOS 实测 pan/zoom
  ///   fps 31→66、jank 75%→32%、mesh 13.6ms→3.4ms）
  /// - `3`：更省，但拖动时更糊
  ///
  /// 只影响交互过程；停下 120ms 后自动恢复完整细节。
  final int interactionOverzoomBias;
}

/// `GeoMap` — the host widget. Children stack on top of the raster layer.
class GeoMap extends StatefulWidget {
  const GeoMap({
    this.options = const GeoMapOptions(),
    required this.source,
    this.controller,
    this.handle,
    this.children = const [],
    this.onTap,
    super.key,
  });

  /// 显示器配置。可选——全字段有默认值,`MapHandle` 模式下可整体省略(相机项
  /// 被忽略,只剩外观/调试项)。
  final GeoMapOptions options;
  final GlobeRasterSource source;

  /// 显式相机控制器。与 [handle] 二选一;同时传时以 [controller] 为准
  /// (建议只传其一)。
  final GeoMapController? controller;

  /// MapHandle 门面(推荐)。传了它,相机与 2D/3D 一律以 `handle.camera` 为
  /// 唯一来源——[GeoMapOptions] 里的相机参数(initialCenter/zoom/minZoom/
  /// maxZoom/useGlobe)被忽略,从而治好「双写」。[source] 仍必填(引擎输入,
  /// 不进 handle)。
  final MapHandle? handle;

  final List<Widget> children;
  final void Function(LatLng latLng)? onTap;

  @override
  State<GeoMap> createState() => _GeoMapState();
}

class _GeoMapState extends State<GeoMap>
    with SingleTickerProviderStateMixin {
  GeoMapController? _internal;

  /// 自动旋转的帧驱动。
  ///
  /// 旋转必须**逐帧**推进（按 `dt` 算角度，而不是按帧数），所以用 Ticker；
  /// 控制器本身没有 vsync。Ticker 只在开启时运行，静止时不会白占帧。
  late final Ticker _rotateTicker;
  Duration? _lastRotateTick;
  bool _viewportScheduled = false;
  late bool _globe = widget.options.useGlobe;

  /// One engine for both modes: switching between 2D and 3D then reuses the
  /// decoded tiles instead of downloading them again.
  ///
  /// This state owns it, and only this state disposes it. The tile layers are
  /// told to *borrow* it — a layer that disposed it while being unmounted for
  /// the 2D/3D switch would kill every in-flight decode.
  late TileEngine _engine;

  GeoMapController get _controller =>
      widget.controller ??
      widget.handle?.camera ??
      (_internal ??= GeoMapController(
        useGlobe: widget.options.useGlobe,
        initialCenter: widget.options.initialCenter,
        initialZoom: widget.options.initialZoom,
        minZoom: widget.options.minZoom,
        maxZoom: widget.options.maxZoom,
      ));

  /// 生效的 2D/3D 模式。
  ///
  /// 传了 [GeoMap.handle] 时,以 `handle.camera.isGlobe` 为唯一来源(由
  /// `MapHandle.setGlobe` 驱动),`options.useGlobe` 被忽略——治好双写;否则
  /// 回退 [GeoMapOptions.useGlobe](现状)。`setMode` 的 notifyListeners 会让
  /// [ListenableBuilder] 重建,故此处实时取值即可,无需额外同步。
  bool get _effectiveGlobe =>
      widget.handle != null ? widget.handle!.camera.isGlobe : widget.options.useGlobe;

  @override
  void initState() {
    super.initState();
    _engine = TileEngine(source: widget.source);
    TileEngine.interactionZoomBias = widget.options.interactionOverzoomBias;
    _rotateTicker = createTicker(_onRotateTick);
    _controller.addListener(_syncRotateTicker);
    _controller.addListener(_noteCameraChange);
    if (widget.options.autoRotate) {
      _controller.startAutoRotate(speed: widget.options.autoRotateSpeed);
    }
  }

  /// 控制器的"是否自动旋转"变了 → 启停 Ticker。每帧都会收到通知，但只有状态
  /// 真的翻转时才动 Ticker（`isActive` 判断），所以开销是一次布尔比较。
  void _syncRotateTicker() {
    if (_controller.isAutoRotating) {
      if (!_rotateTicker.isActive) {
        _lastRotateTick = null;
        _rotateTicker.start();
      }
    } else if (_rotateTicker.isActive) {
      _rotateTicker.stop();
    }
  }

  /// 相机变化时告诉瓦片引擎「正在交互」——但**只在真实手势事务内**。
  ///
  /// 相机变化 ≠ 用户手势：启动时的 `setViewport`、程序化 move、图层换源都会
  /// 触发相机通知，若一律标成交互态，冷启动首帧就会按"粗一级"选瓦片 →
  /// 源里没有该层级 → 全黑，且之后没有相机变化就再也不会重算。
  /// 判据用 [GeoMapController.isInGesture]（手势事务深度 > 0，含 fling 惯性）。
  void _noteCameraChange() {
    if (!mounted || !_controller.isInGesture) return;
    _engine.noteCameraChange(interacting: true);
  }

  /// 按 `dt` 推进角度。第一帧只记时间（`dt` 未知），避免一次跳一大步。
  void _onRotateTick(Duration elapsed) {
    final last = _lastRotateTick;
    _lastRotateTick = elapsed;
    if (last == null) return;
    final dt = (elapsed - last).inMicroseconds / 1e6;
    if (dt <= 0) return;
    _controller.advanceAutoRotate(dt);
  }

  @override
  void didUpdateWidget(covariant GeoMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.source, widget.source)) {
      // A different source cannot share the cache: retire the old engine after
      // the frame (it may still be listened to while the tree rebuilds).
      final old = _engine;
      _engine = TileEngine(source: widget.source);
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
    if (oldWidget.options.interactionOverzoomBias !=
        widget.options.interactionOverzoomBias) {
      TileEngine.interactionZoomBias = widget.options.interactionOverzoomBias;
    }
    if (widget.controller != null &&
        (widget.options.minZoom != _controller.minZoom ||
            widget.options.maxZoom != _controller.maxZoom)) {
      _controller.applyConstraints(
        minZoom: widget.options.minZoom,
        maxZoom: widget.options.maxZoom,
      );
    }
    // 2D/3D 同步:仅「无 handle」时由 options 驱动(现状)。有 handle 时,2D/3D
    // 以 handle.camera.isGlobe 为准(见 _effectiveGlobe),不在此覆盖。
    if (widget.handle == null && widget.options.useGlobe != _globe) {
      setState(() {
        _globe = widget.options.useGlobe;
        _controller.setMode(_globe);
      });
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_syncRotateTicker);
    _controller.removeListener(_noteCameraChange);
    _rotateTicker.dispose();
    _internal?.dispose();
    _engine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      if (!_viewportScheduled) {
        _viewportScheduled = true;
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _viewportScheduled = false;
          if (mounted) _controller.setViewport(size);
        });
      }

      return RepaintBoundary(
        child: PerfProbe(
          label: 'map',
          child: ClipRect(
            child: ListenableBuilder(
              listenable: _controller,
              builder: (context, _) => MapInheritedModel(
                camera: _controller.camera,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(color: widget.options.background),
                    // One widget type for both modes: switching 2D/3D then updates
                    // this element instead of unmounting it, so the mesh cache and
                    // the decoded tiles survive the switch.
                    PerfProbe(
                      label: 'tiles',
                      child: TileLayer(
                        source: widget.source,
                        engine: _engine,
                        mode: _effectiveGlobe
                            ? TileLayerMode.globe
                            : TileLayerMode.mercator,
                      ),
                    ),
                    ...widget.children,
                    GlobeGestureOverlay(
                      controller: _controller,
                      onTap: widget.onTap,
                    ),
                    // 报表优先：它已含 FPS 一行，两个都挂会叠表 + 跑两个 Ticker。
                    if (widget.options.showPerfReport)
                      PerfReportOverlay(
                        alignment: widget.options.fpsAlignment,
                        padding: widget.options.fpsPadding,
                      )
                    else if (widget.options.showFps)
                      FpsOverlay(
                        alignment: widget.options.fpsAlignment,
                        padding: widget.options.fpsPadding,
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}

/// Read-only camera access for children: `GeoMapScope.of(context).camera`.
class GeoMapScope extends StatelessWidget {
  const GeoMapScope({required this.controller, required this.child, super.key});

  final GeoMapController controller;
  final Widget child;

  @override
  Widget build(BuildContext context) => MapInheritedModel(
        camera: controller.camera,
        child: child,
      );
}
