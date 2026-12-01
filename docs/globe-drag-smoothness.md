# 3D 地球拖动不丝滑：根因分析与优化方案

> **现象**：3D 球面模式下，手指从赤道附近按下并拖动时，视角**逐帧跳变**，没有连续的线性过渡；松手后的惯性也不顺。
>
> **代码基准**：`geo_map` 0.2.1（`packages/geo_map`），对照参考 `C:\WorkSpace\Flutter\maplibre-native`（新布局 `src/mln`，**该 fork 基本没有 globe 投影实现**——全仓只有 `map_options.hpp` / `shaders/mtl/widevector.hpp` 提到 globe，所以只能借鉴手势/相机/动画调度，不能抄投影数学）。
>
> **读法**：§1 结论 → §3 逐条根因（带 file:line 证据）→ §5 方案（按 ROI 排序）→ §6 指标。只想动手的话看 §5.1 和 §5.2，这两条占收益的大头。
>
> **行号会漂，函数名不会**：文中行号基于本文写作时的工作区状态；如果你手上的代码已经改过，按函数名定位。
>
> **与已有文档的分工**：`docs/perf-drag-framedrop-research.md` 回答「拖动**每帧贵**在哪」（矢量几何每帧重算、无保留几何）；本文回答「拖动**节奏不对**、重建范围过大、惯性不连续」，即帧调度与职责分离。两篇的优化项不冲突，但**建议先做本文的 §5.1/§5.3**——它们决定你有没有帧预算去承接那篇文档里的几何优化。

---

## 1. 结论摘要

一句话：**不是投影算错了，是「输入频率 → 相机 → 整棵组件树重建」这条链没有做帧对齐与职责分离**——拖动手势按触摸采样率（90/120 Hz）驱动相机，每次相机变更又触发整张地图子树 rebuild，一帧内做两三次全量构建，帧预算被打爆；松手后的惯性是 16 ms 定时器 + 每 tick 乘 0.94 的离散衰减，天然与 vsync 打架。

按影响排序（置信度是我读代码的判断，§6 给了量化方法去证实）：

| # | 根因 | 置信度 | 一句话 |
|---|---|---|---|
| 1 | **相机更新走 widget rebuild，不是 repaint** | 高 | `ListenableBuilder` 包住整个 `Stack`，每帧重建栅格层 + MVT 层 + HUD |
| 2 | **手势事件未按帧合并** | 高 | 每个 `PointerMove` 都 `move()` → 一帧内多次全量 rebuild |
| 3 | **惯性用 `Timer.periodic(16ms)` + 每 tick 衰减** | 高 | 非 vsync 对齐、与刷新率无关、衰减不按时间 · **已修（§5.3）** |
| 4 | **fling 有两条来源且互相取消** | 高 | `onPointerUp` 与 `onScaleEnd` 都 `_startFling`，后者覆盖前者 → 起手速度跳变 · **已修（§5.3）** |
| 5 | **`panCenter` 是切平面近似** | 中 | 像素增量 → 角度增量，非线性投影下抓取点会漂 |
| 6 | **每帧投影分配** | 中 | 每个可见瓦片每帧 new 两个 `Float32List` + 每个顶点 new `Vec3` |
| 7 | 拖动期无降质策略 | 中 | 子分、符号碰撞、祖先规划照常在拖动时跑 |

---

## 2. 现象 → 专业术语

排查/沟通时用得到（英文是行业惯用词）：

| 现象 | 术语 | 说明 |
|---|---|---|
| 逐帧跳变 | **judder / frame pacing 不稳** | 帧间隔不均匀，即使"帧率够"也会看出顿 |
| 拖一下卡一下 | **frame budget overrun（超预算）** | 一帧内 build+raster > 16.7 ms |
| 手指动两下画面动一下 | **input coalescing / accumulation 缺失** | 触摸事件率 > 帧率时未合并 |
| 抓着的点跑掉了 | **grab-point slip / content-follows-finger 失效** | 投影非线性 + 增量积分导致 |
| 惯性一顿一顿 | **non-vsync-aligned animation** | 定时器驱动而非 vsync/Ticker 驱动 |
| 松手瞬间"窜一下" | **velocity discontinuity** | 两条惯性来源速度不一致 |
| 视角变化要重画整棵树 | **build-vs-paint 未分离 / 无 retained layer** | 相机应只触发 repaint |
| 拖动时画面细节跳变 | **LOD churn / tile reselection thrash** | 拖动中反复改选片层级 |

---

## 3. 当前链路（证据）

### 3.1 事件 → 相机：按事件频率同步推进

`lib/src/gesture/globe_gesture_overlay.dart:193-230`：

```dart
void _onScaleUpdate(ScaleUpdateDetails d) {
  final delta = focal - (_lastFocal ?? focal);        // 每次 pointer move 的增量
  _lastFocal = focal;
  var center = controller.center;
  if (delta != Offset.zero) {
    center = controller.delegate.panCenter(center, delta, controller.zoom);
  }
  ...
  if (center != controller.center || zoom != controller.zoom) {
    controller.move(center, zoom);                    // ← 同步 notifyListeners
  }
}
```

`controller.move()` 直接 `_sync()` → `notifyListeners()`（`camera/geo_map_controller.dart:100-106, 142-146`），**没有任何帧对齐**。触摸采样 120 Hz、屏幕 60 Hz 时，一帧内会跑 2 次。

### 3.2 相机变更 → 整棵子树重建

`lib/src/widget/geo_map.dart:166-196`：

```dart
ListenableBuilder(
  listenable: _controller,                 // 相机
  builder: (context, _) => MapInheritedModel(
    camera: _controller.camera,
    child: Stack(children: [
      ColoredBox(...),
      TileLayer(...),                      // 重建 → 新 painter → 重绘
      ...widget.children,                   // ← MVT 层：选片 + 祖先规划 + 诊断
      GlobeGestureOverlay(...),
      if (showFps) ... / if (showPerfReport) ...,
    ]),
  ),
)
```

MVT 层的 `build` 每次都会跑 `_layerWith()`（`style/mvt_vector_layer.dart:322-418`）：`TileSelector.select` → `resolveVectorDrawTiles` → `planAncestorRequests` → `_reportDiagnostics`。**这是重建里最贵的一段，而它每帧都跑。**

而"画"本身也在每帧重算投影：

- `engine/tile_layer.dart:261-320` 每次 paint 重新选片、重建几何后端；
- `engine/tile_geometry.dart:78-99` 每瓦片调 `projectMesh`；
- `geo_map_core/lib/src/tiles/tile_mesh.dart:112-150` 里 `positions = Float32List(count*2)`、`depths = Float32List(count)`、每顶点 `Vec3(...)` —— **每帧、每瓦片、每顶点都在分配**。

### 3.3 惯性：定时器 + 离散衰减

`globe_gesture_overlay.dart:143-156`：

```dart
const tickMs = 16;
const decay = 0.94;
_fling = Timer.periodic(const Duration(milliseconds: tickMs), (timer) {
  widget.controller.panBy(Offset(vx * tickMs / 1000, vy * tickMs / 1000));
  vx *= decay;  vy *= decay;                 // 按 tick 衰减，不是按 elapsed 衰减
  if (math.sqrt(vx*vx + vy*vy) < 40) timer.cancel();
});
```

三个问题叠在一起：`Timer` 不受 vsync 约束（会被调度延迟拉歪）；固定 16 ms 在 90/120 Hz 屏上不整除；衰减系数按"次"而非"时间"计，掉一帧就等于减速曲线变了。

### 3.4 fling 被触发两次，且生效的是更差的那个速度

`_onPointerUp`（:84-101）在非 tap 时调 `_startFling(_estimateVelocity())`；`onScaleEnd`（:187）又调 `_startFling(details.velocity.pixelsPerSecond)`。两次都会 `_fling?.cancel()` 先停掉上一条，再用新速度重新开始。

而 `Listener` 是 `GestureDetector` 的**父节点**，指针事件沿命中路径**由内向外**派发，所以顺序是 `onScaleEnd` → `Listener.onPointerUp`。也就是说：**Flutter 已经算好的 `details.velocity` 被随后手写的 `_estimateVelocity()` 覆盖掉了**，最终生效的是更粗糙的那个。

更糟的是 `_estimateVelocity`（:130-141）想取"最近 120 ms"，但样本队列只留 8 个（:81 `_samples.length > 8`）。120 Hz 下 8 个样本只有 66 ms，于是**实际窗口被截短**，手指减速时速度被高估 → 松手"窜出去"。

### 3.5 `panCenter` 是切平面近似

`globe/globe_projection.dart:130-140`：

```dart
final dLng = -delta.dx / (r * _cosLatClamped) * 180 / math.pi;
final dLat =  delta.dy / r * 180 / math.pi;
```

像素增量线性换算成角度增量。球面是正交投影，屏幕坐标与纬度是 `sin` 关系（见同文件 `unproject` 的 `asin`/`atan2`）。中心附近误差二阶、可接受；但**远离盘心、或高 zoom 时，抓取点会逐渐跑偏**，手感是"越拖越黏/越拖越滑"。

---

## 4. MapLibre 是怎么做的（可借鉴的四点）

该 fork 没有 globe 投影，但手势/相机/调度的架构是干净的：

### 4.1 平移是「反投影目标点」，不是「增量换角度」

`src/mln/map/transform.cpp:407-429`：

```cpp
ScreenCoordinate pointOnScreen = center_of_screen - centerOffset;
easeTo(CameraOptions().withCenter(
    screenCoordinateToLatLng(pointOnScreen, LatLng::Unwrapped)), animation);
```

每次移动都把**目标屏幕点**反投影成地理坐标再设中心。好处是：投影再怎么非线性，目标点都是精确解，天然"内容跟手"，不会累积漂移。

Android 端的 `onMove` 也是这个语义、并且**零时长**（`MapGestureDetector.java:497-510`）：

```java
transform.moveBy(-distanceX, -distanceY, 0 /*no duration*/);
```

### 4.2 惯性是「一次 transition」，不是「一串 tick」

`MapGestureDetector.java:416-463`：

```java
long animationTime = (long)(velocityXY / 7 / tiltFactor + flingAnimationBaseTime);
transform.moveBy(offsetX, offsetY, animationTime);   // 一次带时长的过渡
```

`moveBy(..., duration)` 内部走 `easeTo` → `startTransition`（`transform.cpp:588-635`）：保存 `transitionStart`，**每帧**用 `now - transitionStart` 求 `t`，再经 `util::UnitBezier` 求得缓动后的进度，最后 `frame(easedT)`。速度曲线与帧率解耦。

### 4.3 插值发生在「投影空间」

`easeTo` 的帧函数（`transform.cpp:179-205`）：

```cpp
Point<double> framePoint = util::interpolate(startPoint, endPoint, t);
LatLng frameLatLng = Projection::unproject(framePoint, state.zoomScale(startZoom));
```

先在**投影平面**插值再反投影 —— 于是屏幕上的位移速率是均匀的，这正是"线性、平滑"的观感来源。若直接在 lat/lng 上插值，球面上会变成角速度均匀、屏幕速度不均。

### 4.4 帧驱动与状态通知

- `src/mln/map/map_impl.cpp:116`：每帧 `transform.updateTransitions(timePoint)` —— 动画由渲染循环推进，而不是定时器；
- `Transform::startTransition` 会发 `onCameraWillChange` / `onCameraIsChanging` / `onCameraDidChange`（`transform.cpp:597, 629, 644`），并带 `withPanningInProgress(true)` 之类的状态位（`transform.cpp:637-640`）。上层据此在交互期降质。

---

## 5. 优化方案（按 ROI 排序）

### 5.1 P0：把相机更新从 rebuild 降级为 repaint

**问题**：`ListenableBuilder(listenable: _controller)` 包住整个 `Stack`。

**改法**（`widget/geo_map.dart`）：

1. `Stack` 的静态部分移出 `ListenableBuilder`，只让「依赖相机的那一层」订阅；
2. 栅格层：`TileLayer` 内部已有 `RepaintBoundary`，把它的 painter 改成**从 controller 读相机**并在 `paint()` 内投影，`build()` 不再因相机变化而重建（即可 `const` 化）；
3. MVT 层：把「选片」从 `build` 移到 `paint`（或 `CustomPainter.paint` 内部），只让 `shouldRepaint` 看见 `revision`/相机；`TileSelector.select` 结果按 `(center 量化, zoom 量化)` 缓存一帧；
4. `DemoHud` / 诊断文本降频（≥100 ms 或仅相机静止时刷新）。

**预期**：拖动中 build 阶段从"重建三层 + 全树 layout"降到"几乎为 0"，帧预算全部留给 raster。**这是收益最大的一条。**

### 5.2 P0：手势事件按帧合并（coalescing）

**改法**（`gesture/globe_gesture_overlay.dart`）：

```dart
// 累积而非直接应用
Offset _pendingDelta = Offset.zero;
double _pendingZoom = 1;

void _onScaleUpdate(ScaleUpdateDetails d) {
  _pendingDelta += focal - _lastFocal!;
  ...
  _scheduleApply();          // 只置脏 + 请求一帧
}

void _scheduleApply() {
  if (_applyScheduled) return;
  _applyScheduled = true;
  SchedulerBinding.instance.addPostFrameCallback((_) { ... });  // 或 Ticker
}
```

要点：**一帧最多提交一次相机状态**，且提交时用「本帧起点 → 本帧终点」的整体增量，而不是逐事件增量。这样 120 Hz 采样也不会放大工作量。

> 注意：合并后总位移必须守恒（把 delta 累加），否则会出现"少走一截"。

### 5.3 P0：重写惯性 —— 已落地（2026-11-26）

**做了什么**（`lib/src/gesture/fling_curve.dart` + `globe_gesture_overlay.dart`）：

1. **删掉 `Timer.periodic(16ms)` + `*= 0.94`**，改成 vsync `Ticker` 采样一条**解析曲线**：
   `v(t) = v0·e^(−t/τ)`、`s(t) = v0·τ·(1 − e^(−t/τ))`，每帧位移 = `s(t) − s(t_prev)`。
2. **只留一条速度来源**：保留 `onScaleEnd` 的 `details.velocity`（Flutter 的 `VelocityTracker` 是多采样最小二乘），删掉 `Listener.onPointerUp` 里那套 8 样本自估（它反而覆盖了更准的那个）。`_samples` / `_estimateVelocity` 一并删除。
3. **双指缩放收尾不甩惯性**：`_multiPointer` 标记，避免捏合松手后地球滑走。
4. 参数集中在 `FlingCurve`：τ=0.30 s、起手 ≥600 px/s、限幅 4000 px/s、终速 40 px/s。

**为什么不用 `CameraAnimator` 的「一次 transition 到目标点」**：
控制器只暴露 `move` / `panBy`。若先算出目标中心再在 lat/lng 上插值（slerp），轨迹会变成**大圆弧**，与手指方向不再一致，长距离甩动时会"拐弯"；而逐帧 `panBy` 用的是**与拖动完全相同的那套映射**，方向恒定，松手瞬间不会有方向跳变。这也正是 MapLibre 能在投影空间插值、而我们暂时只能在映射层积分的原因——差别在 `panCenter` 还是切平面近似（见 §5.4）。

**剩余差距**：仍是逐帧积分。等 §5.4 的反投影落地后，可以改成「锁存起点 + 每帧从起点重算」，彻底消除累积误差，届时也就能对齐 MapLibre 的投影空间插值。

**手感调节表**（改 `FlingCurve` 的构造参数即可，不用碰手势代码）：

| 参数 | 值 | 调大 | 调小 |
|---|---|---|---|
| `timeConstant` | 0.30 s | 滑得更远更久 | 更"刹得住" |
| `minVelocity` | 600 px/s | 轻甩不动 | 容易误触发 |
| `maxVelocity` | 4000 px/s | 大力甩更远 | 大甩行程更收敛 |
| `stopVelocity` | 40 px/s | 尾巴更长 | 停得更干脆 |

**测试**：`test/fling_curve_test.dart` —— 纯数学 5 例（单调、收敛、数值导数=速度、与采样率无关、阈值）+ 手势 1 例（快速拖动抬手后仍在动、且会自行停下）。

> 写测试时踩到的坑值得记下来：`TestGesture.moveBy` 的 `timeStamp` 默认是 `Duration.zero`，必须显式递增，否则 `VelocityTracker` 看到的事件全在同一时刻，速度算成 0，`onScaleEnd` 拿到 0 → fling 根本不启动，测试假绿。

### 5.4 P1：`panCenter` 改成反投影目标点

**改法**（`globe/globe_projection.dart`）：

```dart
LatLng panCenter(LatLng from, Offset delta, double zoom) {
  // 内容跟手的正确语义：把"屏幕中心 - 手指位移"反投影成新的中心
  final target = _screenCenter - delta;
  final solved = unproject(target);          // 已有实现，含 asin/atan2 与越界返回 null
  if (solved != null) return solved;
  // 极点/盘外兜底：退回现有切平面近似
  ...
}
```

注意 `unproject` 是相对于**当前** `_center` 的，所以每次提交都要用同一帧的相机状态；这也正是它自校正的原因（一次误差不会累积）。

> 若要做"手指下的点绝对不漂"（高级手感），需解旋转：让 `unproject(focal_start)` 在旋转后仍落在 `focal_now`。这是 2 次迭代的定点问题，§5.4 的目标点法已能吃掉大部分偏差，先不要上迭代。

### 5.5 P1：拖动期降质（gesture-in-progress quality）

对齐 MapLibre 的 `withPanningInProgress`：在 `GeoMapController` 上加 `bool panning`，拖动期间：

- 球面网格子分降一档（`_subdivFor` 的 `subdivPx` 放大）；
- 跳过 MVT 的 `planAncestorRequests` 与符号碰撞；
- 关闭瓦片 fade 的逐帧重绘（`fadeClock` 在拖动中冻结，松手再走）；
- 拖动中不触发 `desiredZ` 变更（hysteresis：`±0.15` zoom 的滞回带，避免 LOD churn）。

### 5.6 P2：消除每帧分配

`geo_map_core/lib/src/tiles/tile_mesh.dart:112-150`：

- `projectMesh` 已支持传入 `positionBuffer` / `depthBuffer`，但 `tile_geometry.dart:92` 没传 → 每帧每瓦片新建；改为按 `vertexCount` 复用池；
- 循环里的 `Vec3(...)` 改成从 `Float32List` 直接取 `x/y/z` 三个 `double`，不建对象；
- `draw.image.shader`（每瓦片每帧）按 image 缓存。

**预期**：paint 段 GC 压力下降，抖动（尤其是长拖动后期）减少。

### 5.7 P2：输入预测（可选）

Flutter 无内置触摸 resampling；若要进一步压延迟，可在 `PointerMoveEvent` 上做 1 帧外推（只用于渲染，不写回真实状态），参考 Android `MotionEventPredictor` 的用法。**风险高、收益小，最后做。**

---

## 6. 验证指标与采集方法

### 6.1 先量后改（用现成设施）

仓库里已有 `PerfMetrics`（`lib/src/diagnostics/perf_metrics.dart`）和报表叠加层，直接开 `showPerfReport` 就能拿到 build / raster / paint / fetch / decode 五段。**建议的第一个动作不是改代码，是录一段 10 秒的赤道拖动，记下 `build` 与 `paint` 的 avg/max**——它决定 §5.1 和 §5.6 哪个先做。

### 6.2 指标体系

| 维度 | 指标 | 采集方式 | 目标 |
|---|---|---|---|
| 帧率 | 拖动中 FPS P50 / P5 | `PerfMetrics` FPS 行 | P50 ≥ 刷新率×0.95，P5 ≥ 刷新率×0.6 |
| 掉帧 | jank 帧占比（>16.7 ms） | `PerfMetrics.jankFrames/frameCount` | < 5%（拖动期间） |
| 帧预算 | build / raster / paint 的 P95 | 报表 avg/max | 每段 < 预算的 60% |
| **连续性** | **逐帧位移方差 σ**（拖动等速段，光栅像素位移的标准差/均值） | 在路点埋点：每帧记录 `unproject(focal)` 的世界坐标位移 | σ/μ < 0.15 |
| **跟手性** | **抓取点漂移** grab-slip（手指下地理点与屏幕点的偏差，px） | 拖动中每帧计算 `project(unproject(downPoint))` 与当前焦点的距离 | < 4 px，且不随时间单调增长 |
| 响应延迟 | down → 首帧更新（输入到成像） | 记录 `event.timeStamp` 与首帧 `rasterEnd` 差 | ≤ 2 帧（33 ms @60Hz） |
| 惯性平滑 | fling 速度曲线一阶差分的负号单调性（应单调衰减、不反跳） | 记录每帧相机角速度 | 相邻帧速度比 ∈ (0.85, 1.0)，无突增 |
| 惯性时长 | fling 总时长与总位移 | 同上 | 时长 300~1200 ms，位移单调 |

### 6.3 三个"提前失败"的信号

- 拖动中 `build` 的 max > 8 ms → 说明 §5.1 没做干净（还在重建）；
- `paint` 随可见瓦片数线性上升且 GC 计数同步上升 → §5.6 的分配问题；
- fling 起手第一帧位移明显大于后续 → §3.4 的双 fling 还没删干净。

---

## 7. 落地顺序建议

| 序 | 动作 | 状态 |
|---|---|---|
| 1 | **删双 fling**（只留 `onScaleEnd` 的 velocity） | ✅ 2026-11-26 |
| 2 | **fling 换 Ticker + 解析曲线**（`FlingCurve`） | ✅ 2026-11-26 |
| 3 | **手势 coalescing**（§5.2） | 待做 |
| 4 | **相机 rebuild → repaint**（§5.1，收益最大、动的地方最多） | 待做 |
| 5 | **`panCenter` 反投影**（§5.4，可用 grab-slip 指标独立验证） | 待做 |
| 6 | 降质与去分配（§5.5 / §5.6） | 待做，视 §6.1 测量结果 |

1、2 已落地且互相关联：现在"松手不窜"和"惯性连续"是同一段代码保证的。**3 与 4 才是拖动中帧率的大头**——如果设备上拖动仍然有跳变，先测 `PerfMetrics` 的 `build` 段是否在 8ms 以上，是的话直接上 §5.1。

每条都单独量化验证，用 §6.2 的同一套指标对比，避免多条一起改分不清谁的功劳。
