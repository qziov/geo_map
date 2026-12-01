/// 诊断探针：量某棵子树的 **layout / paint** 耗时。
///
/// ## 为什么需要
///
/// `FrameTiming.buildDuration` 覆盖 build + layout + paint 三段的**总和**，
/// 而我们自己的计数器只覆盖"组件构建"和"绘制"——**layout 是空档**。
/// 偏偏文本是最典型的例子：`TextPainter.layout()` 发生在 `RenderParagraph` 的
/// `performLayout` 里，`build` 阶段完全看不到，一旦某段文字每帧重排，报表上就会
/// 出现"build 比各部分之和还大十几毫秒"的现象。
///
/// 没有 DevTools 时，这个探针就是替代方案：包一层，就能拿到该子树的 layout / paint。
///
/// ## 用法
///
/// ```dart
/// PerfProbe(label: 'map', child: Stack(...))
/// ```
///
/// 报表里按 label 显示：`lay  map 8.2 · hud 0.4`。开销是每帧两次
/// `Stopwatch` 读数，可以常开；不想看时把 [PerfMetrics.enabled] 关掉即可。
library;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'perf_metrics.dart' show PerfMetrics;

/// 给子树套一个 layout / paint 计时探针。
class PerfProbe extends SingleChildRenderObjectWidget {
  const PerfProbe({required this.label, super.child, super.key});

  /// 报表里显示的名字（如 `map` / `hud`）。
  final String label;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPerfProbe(label);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    // 私有类型不能出现在公开 API 的签名里，这里在体内 cast。
    (renderObject as _RenderPerfProbe).label = label;
  }
}

class _RenderPerfProbe extends RenderProxyBox {
  _RenderPerfProbe(this._label);

  String _label;

  set label(String value) {
    if (value == _label) return;
    _label = value;
  }

  @override
  void performLayout() {
    final sw = PerfMetrics.start();
    super.performLayout();
    PerfMetrics.recordProbeLayout(_label, sw);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final sw = PerfMetrics.start();
    super.paint(context, offset);
    PerfMetrics.recordProbePaint(_label, sw);
  }
}
