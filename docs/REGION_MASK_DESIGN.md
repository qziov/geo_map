# 地理范围掩膜 / 区域过滤渲染层设计讨论纪要

- 日期：2026-12-18
- 仓库：`C:\WorkSpace\Flutter\geo_map`
- 状态：**首版已实现于 `feat/region-mask` 分支；本文同时记录实现与验证结果**
- 基线提交：`c382d28`、`b62d2b7`（已推送 `origin/master`）
- 目标：支持“只显示指定地理范围内的气象图”，例如航路范围 / 航路缓冲区内的颠簸、积冰、雷达、闪电等图层。

> 本纪要固化三轮讨论的结论：**现状分析 → 统一 mask 管理类可行性评估 → 进阶补充校准**。本文只记录设计，不包含任何实现代码；文中行号对应基线提交。

---

## 1. 背景与需求

业务侧希望把气象图层限制在指定地理范围内显示：

- 航路走廊 / 航路缓冲区；
- 机场天气的多边形范围；
- 雷达、卫星、WAFS、颠簸、积冰、闪电等不同数据类型的混合图层。

核心矛盾在于：需求同时包含**数据过滤**（矢量要素按区域筛选、瓦片按区域请求）和**视觉裁剪**（栅格像素按区域遮罩）。二者不能简单合并成一个统一的 `mask` 字段，否则会出现语义不一致和性能倒退。

---

## 2. 现状盘点（代码依据）

### 2.1 渲染栈

`GeoMap` 是一个 Stack：背景 → 底图 `TileLayer` → 业务 `children` → 手势层（`packages/geo_map/lib/src/widget/geo_map.dart:246-275`）。

业务气象层**不在本仓库**；文档将其归到 `app_client/lib/features/map/`（`docs/geo_map_api.md:882-895`）。本仓库提供的是 SDK 机制。

### 2.2 图像 / 栅格气象层

- `GlobeImageLayer`：`ImageProvider + LatLngBounds + subdivisions + mercatorSampling`（`globe_image_layer.dart:20-40`）。
- `paintImageOverlay()`：
  - 平面 + Mercator 图像：`drawImageRect` + 世界副本（`image_overlay.dart:95-131`）；
  - 球面：网格细分、逐顶点投影、地平线裁剪、地球圆盘 clip（`image_overlay.dart:134-235`）。
- Style `raster` 层：运行时图像以 `ImageSource(ui.Image, bounds, subdivisions)` 注册在 `GeoStyleController.imageSources`（`style_controller.dart:71-104`），按样式 z-order 绘制（`style_vector_layer.dart:562-585`、`mvt_vector_layer.dart:1224-1252`）。
- paint 属性只有 opacity / `mercator-sampling` / brightness / contrast / saturation（`style_properties.dart:37-54`），**没有地理范围或遮罩属性**。

### 2.3 矢量气象层

- `StyleVectorLayer` 支持 GeoJSON features 或 `GeoFeatureRegistry.sourcesView`；已有视口 bbox 剔除（`style_vector_layer.dart:296-302`、`style_vector_layer.dart:388-399`）。
- `MvtVectorLayer` 走 `TileSelector` 选片 + 解码缓存（`tile_selector.dart:97-124`、`mvt_vector_layer.dart:572-584`）。
- 样式 `filter` 只接收 **properties + zoom**，不接收几何（`style_filter.dart:22-25`、`style_spec.dart:74-84`）。
- `GeoFeatureRegistry` 是“绘制与查询的唯一数据源”（`geo_feature_registry.dart:3-10`）：若只在 painter 里过滤而查询不过滤，会出现“看不见但点得到”。

### 2.4 可复用的几何工具

已有：

- `pointInPolygon` / `pointInMultiPolygon` / `ringSignedArea`（`math/point_in_polygon.dart`）；
- `unwrapLongitudes` / `splitRingAtSeam`（`math/antimeridian.dart:21-40`）；
- `destinationPoint` / `densifyGreatCircle`（`math/geodesy.dart:127-140`）；
- 地平线多边形裁剪 `clipRingToHorizon`（`projection/horizon_clip.dart`）。

尚无：航路缓冲区生成器、用户自定义区域遮罩、区域旋转缓存、R-Tree 索引。

---

## 3. 第一轮：可选方案分析

| 方案 | 数据筛选 | 裁剪 / 遮罩 | 渲染控制 | 性能 | 适用 |
|---|---|---|---|---|---|
| **A 源头裁剪 / 烘焙 alpha mask** | 服务端或业务端按 bbox 返回小图；要素在 `setData` 前预过滤 | 矩形裁小 `ImageSource.bounds`；精确走廊用透明蒙版图 | 引擎几乎不改 | **最优**：网络 / 解码 / 纹理 / 网格全降；航路变化需重新裁切 | 静态航路、服务端支持 bbox、弱设备 |
| **B 引擎内地理过滤 + ROI 选片** | bbox 粗筛 + `pointInPolygon` 精筛；MVT 选片与区域 bbox 相交 | 无像素级裁剪；bbox / 要素粒度 | 跳过外部要素 / 瓦片 / raster | 矢量收益大；raster 仍可能整图绘制 | 闪电点、积冰 / 颠簸面、动态航路 |
| **C Widget 级 `ClipPath`** | 不过滤 | 宿主用投影生成屏幕 Path 包裹 children | 只裁最终像素 | 不省网络 / 解码 / 绘制；Path 随相机重建 | 快速原型、小数据量 |
| **D Painter 级 clip / mask** | 可单独用，也可叠加 B | 给 `paintImageOverlay` / painter 传区域 Path，与地球 clip 相交 | 精确边界 | clip 本身不降前期成本；`saveLayer` 较贵 | 精确走廊视觉、混合 raster/vector |
| **E Shader / 逐顶点 / mask texture** | mask 纹理按航路生成并复用 | 顶点 alpha 或离屏 alpha 合成 | GPU 侧逐像素 | 大图动画潜力最好；工程成本最高 | 大规模雷达动画、严格帧预算 |

第一轮推荐组合：**B 为主 + A-lite 快路径 + D 的 `clipPath` 收口**；不推荐一开始做 E。

```mermaid
flowchart LR
A[航路 / 缓冲区 Region] --> B[源头 bbox 裁剪或跳过]
B --> C[瓦片与要素 ROI 过滤]
C --> D[投影后 clipPath 精确裁剪]
D --> E[绘制与命中查询]
```

---

## 4. 第二轮：统一 mask 管理类可行性评估

### 4.1 结论

方向可行，但原方案中“管理类反向同步（Push）到挂载层”的形态不符合 Flutter 声明式范式：

- `GeoMap.children` 是宿主构造的 widget 列表，地图实例没有渲染层注册表（`geo_map.dart:254-272`）；
- `MapHandle` 只聚合 camera / style / features / popups（`map_handle.dart:48-68`），不持有图层 widget；
- 反向写 widget 需要额外维护 id、订阅、卸载，易与 rebuild / dispose 竞争。

改为：**状态订阅与主动读取（Pull）**。

### 4.2 职责边界

| 角色 | 应承担 | 不应承担 |
|---|---|---|
| `RegionController` | 持有 enabled、区域几何、revision、分组绑定；发 immutable snapshot；提供 `intersectsBounds` / `containsPoint` / `toClipPath` | 不解码图片、不直接改 widget、不替图层做绘制 |
| 各渲染层 | 按类型选择 bbox 剔除、要素过滤、瓦片 ROI、clipPath 或源端裁图 | 不各自维护独立的“当前航路”状态 |
| `GeoStyleController` | 管样式文档与 image registry | 不重复存区域几何；样式文档保持 JSON-like |
| `GeoFeatureRegistry` | 继续做绘制与查询的唯一数据源 | 不能只在 painter 过滤而遗留可点击 |
| `TileEngine / TileSelector` | 管请求、解码、缓存、选片 | 不依赖具体业务航路形状 |

### 4.3 生命周期与状态同步

- Controller 由宿主持有、每地图实例一个；与 `MapHandle.dispose()` 同级释放（`map_handle.dart:282-283`）。不要全局单例。
- Snapshot immutable + `revision`；仅 enabled / 几何 / 绑定变化才通知。
- 渲染器 `shouldRepaint` 比较 revision 与 identity，避免相机 rebuild 触发无意义重绘（参照 `style_controller.dart:34-45` 的 spec 缓存策略）。
- 2D/3D 切换会替换投影 delegate（`geo_map_controller.dart:75-89`），屏幕 Path 必须按 `region.revision + 投影模式 + 相机 + viewport` 失效。
- 高频航路更新要节流；frame 切换经 `updateImageSource`（`style_controller.dart:93-104`）不应丢失区域状态。

### 4.4 分层处理策略（第二轮）

| 层类型 | 处理策略 |
|---|---|
| GeoJSON / `StyleVectorLayer` | bbox 粗筛 → `pointInPolygon` 精筛，放在投影前；复用 `_geoBBoxOf` Expando（`style_vector_layer.dart:32-45`） |
| `MvtVectorLayer` | ① 选片阶段按区域 bbox 限制 tiles；② 要素阶段精确过滤；`TileSelector.cacheKey` 加入 region revision |
| 底图 `TileLayer` | 默认不裁剪；统一 manager ≠ 所有层默认受控，否则底图会被误隐藏 |
| Raster / `GlobeImageLayer` | bounds 不相交则跳过；否则共享 clipPath 精确裁剪；平面处理世界副本，球面叠加地球圆盘 clip |
| 服务端裁图 | 性能最优快路径；航路变化触发重新裁切 / 解码 |
| Symbol / 标签 | 默认不裁；当前符号层故意画在地平线 clip 外（`mvt_vector_layer.dart:1168-1205`），强行裁会出现半个标签 |

### 4.5 性能与风险

- 真正省成本的是数据端 / 瓦片端过滤；单靠 clipPath 只省最终像素。
- 多图层共享一个 region 时，缓存**一份**屏幕 Path，按 `(region.revision, camera, projectionMode, viewport)` 键复用。
- `ui.Path` 无 dispose；`ui.Vertices` / `ui.ImageShader` 已有帧末释放机制（`image_overlay.dart:63-67`、`mvt_vector_layer.dart:1237-1241`），新增缓存也要纳入账本。
- 风险：跨 ±180°、极点、世界副本、空区域 vs 禁用、查询不一致、通知风暴、多地图实例串扰。

### 4.6 第二轮推荐架构

```mermaid
flowchart TB
Host[业务航路/区域输入] --> C[RegionController 每地图实例]
C --> S[RegionSnapshot immutable + revision]
S --> Scope[RegionScope InheritedNotifier]
Scope --> V[VectorLayer: bbox + PIP]
Scope --> M[MvtLayer: ROI tiles + features]
Scope --> I[Image/Raster: bounds skip + shared clipPath]
S --> Q[FeatureRegistry 查询同步过滤]
```

落地顺序：Core 几何 → Controller/Scope → Vector/Registry → MVT → Raster。

---

## 5. 第三轮：4 个进阶补充的校准

用户补充了 4 个维度；总体质量很高，最终口径如下。

| 维度 | 用户建议 | 校准结论 | 最终口径 |
|---|---|---|---|
| **1 状态订阅粒度** | 用 `Selector` 只听 `revision/enabled`；`RegionScope` 只包受控层，防 rebuild 风暴 | 同意；但更彻底的做法是 `CustomPainter.repaint` | 绘制层优先用 `Listenable? get repaint => regionNotifier`，由 Flutter 标脏 repaint，不走 ancestor rebuild；`shouldRepaint` 仍比 revision。`RegionScope` 只给非绘制 UI 控件。由于 `children` 由宿主构造，引擎层用显式 `regionNotifier:` 参数而非树注入 |
| **2 多 Region** | `Map<String, RegionSnapshot>`，按 `regionKey` 绑定图层 | 同意；建议升级为 per-key notifier | `Map<String, ValueNotifier<RegionSnapshot>>`，每个 key 独立 revision。层只监听自己的 notifier；缺失 key 明确 `showAll` / `showNone`；保留默认 key。查询侧绑定 `sourceId → regionKey` |
| **3 3D Globe fallback** | Globe 下放弃 clipPath，强制降级为 BBox 粗筛 | 部分同意，避免过度降级 | 只禁用**屏幕 clipPath**；地理级过滤（bbox + PIP + ROI tiles）在 Globe 仍保留且正确。Globe 像素级默认关闭，高级可选 `geoMask`（alpha mask 烘焙到图像 UV 或逐顶点 alpha）或基于 `clipRingToHorizon` 的球面 clip。区域 clip 必须与地球圆盘 clip **相交**，不能替换 |
| **4 几何计算 Isolate** | 重量级 Polygon 用 `compute()`，预计算 R-Tree；过渡期用旧 snapshot 或 bbox | 同意；补充隔离边界 | 只把纯 Dart 几何送 isolate：`LatLng` / `LatLngBounds` / rings / features。**不可送** `ui.Path` / `ui.Image` / `MapCamera`；屏幕 Path 仍在主线程生成。加 generation token 丢弃过期结果；R-Tree 可选，先做 bbox + 分段网格，避免重依赖；500 顶点阈值可配置并按真机校准 |

---

## 6. 最终定稿设计

### 6.1 核心原则

1. 统一的是**区域状态与订阅协议**，不是统一的“裁剪执行方式”。
2. Manager 是**每地图实例、每 regionKey 独立 notifier** 的运行时状态注册表。
3. 图层通过 `CustomPainter.repaint` 或显式构造参数**主动 Pull**，不反向写 widget。
4. Flat 可做精确 screen `clipPath`；Globe 默认只做地理级过滤，像素级为 opt-in 高级能力。
5. 绘制与 HitTest 使用同一区域绑定，保证“所见即可点”。

### 6.2 概念模型

```dart
class RegionSnapshot {
  final String key;
  final int revision;
  final bool enabled;
  final LatLngBounds bounds;
  final List<List<LatLng>> rings; // 纯 Dart，可跨 isolate

  bool intersectsBounds(LatLngBounds other);
  bool contains(LatLng p);

  // 屏幕 Path 由主线程按相机派生并缓存；非 snapshot 自身字段。
  // globe 默认返回 null；geoMask opt-in 时另走纹理/顶点方案。
  ui.Path? screenPath(MapCamera camera);
}

class RegionController {
  final Map<String, ValueNotifier<RegionSnapshot>> regions;
  ValueNotifier<RegionSnapshot> operator [](String key);

  void setRegion(String key, RegionInput input); // 重输入走 compute()
  void bindSource(String sourceId, String regionKey); // 查询一致性
}
```

> 样式文档保持纯 JSON-like；样式层最多携带稳定 `regionKey`，几何不进 `StyleDocument`，与 `imageSources` 的处理方式一致（`style_controller.dart:69-104`）。

### 6.3 订阅模型

- 每个受控层的 painter 订阅自己 key 的 `ValueNotifier<RegionSnapshot>`，通过 `repaint` 标脏；`shouldRepaint` 比较 revision。
- `RegionSelector` 只供图例、面板等少量 UI 使用，按 `enabled/revision/key` 比较后再 rebuild。
- `RegionScope` 由宿主包裹需要读取区域的自定义 children，不包裹整张地图。
- 新增 / 删除 region key 走 controller 的全局 registry revision；已绑定层不受其他 key 影响。

### 6.4 分层策略（定稿）

| 层 / 模式 | 默认策略 | 高级 / 可选 |
|---|---|---|
| Vector / GeoJSON（2D+3D） | bbox 粗筛 → `pointInPolygon`；线 / 面默认“bbox 相交即保留”，可选“顶点在内 / 质心在内” | isolate 预筛要素 id |
| MVT（2D+3D） | 选片 bbox ROI + 要素过滤；`TileSelectionCache` key 加 region revision；`_visibleNow` 参与 stale request 取消 | 高级 geoMask |
| Raster / Image — Flat | bounds 不相交跳过；共享 screen `clipPath` 精确裁剪；世界副本逐个裁 | 源端 bbox / alpha 裁图 |
| Raster / Image — Globe | bounds + 地理过滤；**禁用 screen clipPath**；保留地球圆盘 clip | `geoMask`：alpha mask 烘焙到 UV / 逐顶点 alpha，或 `clipRingToHorizon` 球面裁剪 |
| Symbol | 默认不裁剪，保持现有地平线语义 | 显式 opt-in |
| 底图 TileLayer | 默认不掩码 | 显式 opt-in |

### 6.5 缓存与失效

- `screenPath` 缓存键：`(region.revision, projectionMode, camera identity, viewport size)`。
- MVT 选片缓存键追加：region bbox + region revision。
- 源端裁图缓存键：`(sourceId, frameRevision, regionRevision, projection/resolution)`。
- Isolate 结果带 generation token；过期结果丢弃，不回退覆盖新 snapshot。
- `updateImageSource` 切帧不清空 region；只失效图像派生缓存。

### 6.6 定稿架构图

```mermaid
flowchart LR
Input[航路/机场区域] --> C[RegionController: key → notifier]
C -->|compute 预处理| S[RegionSnapshot: bbox/rings/revision]
S --> P[CustomPainter.repaint 直接订阅]
S --> UI[RegionSelector 供少量控件]
P --> F[Flat: 精确 clipPath]
P --> G[Globe: 地理过滤 + 可选 geoMask]
C --> Q[sourceId → regionKey 查询过滤]
```

---

## 7. 落地顺序

1. **Core 几何**：`RegionSnapshot` 与纯 Dart 工具（bbox 相交、point-in-polygon、unwrap/split、简化）；定义 `RegionMode`。
2. **Controller / Notifier / Scope**：per-key notifier、`setRegion`、`bindSource`、generation token、`RegionSelector`；`MapHandle` 仅做门面暴露。
3. **Vector / Registry**：bbox → PIP 过滤；`sourceId → regionKey` 绑定查询；revision 进 `shouldRepaint`。
4. **MVT**：ROI 选片、`TileSelector.cacheKey` 扩展、stale request 取消、要素级过滤。
5. **Raster / Image**：bounds skip、共享 clipPath、与地球 clip 相交；源端裁图作为可选快路径。
6. **文档与回归测试**：明确 Globe 像素级是高级特性，补充迁移动线。

---

## 8. 测试清单

- 跨 ±180° 航路、跨世界副本、多段 MultiPolygon、洞与退化环。
- 高纬 / Mercator ±85.05° 边界。
- 空区域 vs 禁用：`null/disabled = 显示全部`，`enabled + 空 polygon = 不显示`。
- 2D/3D 切换后 clipPath 失效与重建。
- 绘制与 `queryRenderedFeatures` 一致性。
- 多 region key 互不干扰；缺失 key 回退策略。
- 高频航路更新下 isolate 过期结果丢弃、旧 snapshot 过渡。
- `updateImageSource` 动画帧切换不丢区域状态。
- 原生资源账本：Path / Vertices / ImageShader 不泄漏。

---

## 9. 未决项 / 后续取舍

- 航路缓冲区（buffer）生成放在 app 层还是 core：倾向先由业务生成 GeoJSON，core 只消费 rings。
- 500 顶点 isolate 阈值：可配置，按真机数据校准。
- R-Tree：先不上；用 bbox + 分段网格验证瓶颈后再引入。
- Globe `geoMask`：列为高级特性，首版不实现；文档明确 `RegionController` 不负责球面像素兜底。
- Symbol 是否受区域裁剪：默认否，除非业务明确要求。
- 底图是否受控：默认否，避免误隐藏全局底图。

---

## 10. 关联提交与文件状态

- 已提交并推送：`c382d28 feat(geo_map): MbtilesTileSource.openFile 直接打开落盘 MBTiles`
- 已提交并推送：`b62d2b7 fix(geo_map): 修复冷启动交互态误判与缺瓦片黑屏`
- 本文档在上述基线推送后创建，随后纳入 `feat/region-mask` 分支实现。

---

## 11. 实现与验证记录（2026-12-18）

### 11.1 分支与改动落点

- 分支：`feat/region-mask`（从 `master` 的 `b62d2b7` 创建）。
- `geo_map_core`：
  - 新增 `lib/src/region/region.dart`：`RegionSnapshot` / `RegionInput` / `prepareRegionInput` / `geometryBounds`；
  - `geo_map_core.dart` 导出新模块；
  - 新增 `test/region/region_test.dart`。
- `geo_map`：
  - 新增 `lib/src/region/region_controller.dart`：`RegionController`（per-key `ValueNotifier`）、`RegionScope`、`RegionSelector`；
  - 新增 `lib/src/region/region_clip.dart`：`RegionClipCache`，Flat 投影世界副本 + Globe 地平线裁剪；
  - `StyleVectorLayer`、`MvtVectorLayer`、`GlobeImageLayer`、`image_overlay.dart` 接入 `regionNotifier` / `regionClip`；
  - `GeoFeatureRegistry` 接入 `sourceId → regionKey` 查询过滤；`MapHandle` 暴露 `regions`；
  - `tile_layer.dart` 修复外部引擎的 retry Timer 生命周期问题（见 11.4）；
  - 新增 `test/region/region_controller_test.dart`。
- `globe_lab`：
  - 新增 `lib/lab/examples/region_mask_example.dart`，在 `lib/lab/registry.dart` 注册；
  - 首版示例已按反馈改为**可拖动区域 + 全球数据 + 一键掩膜开关**：用绿色手柄拖动航路框，全球颠簸/积冰/闪电/雷达影像随掩膜实时显隐；
  - 该仓库工作区原本已有大量未提交改动，示例文件保持未提交，避免与既有改动混杂。

### 11.2 已实现的 API 形态

```dart
final regions = RegionController();
regions.setRegion('route', input: RegionInput(bounds: ..., rings: [...]));
regions.setRegionAsync('route', input: heavyInput); // 顶点超阈值走 compute
regions.setEnabled('route', false);
regions.bindSource('weather', 'route');

StyleVectorLayer(
  controller: style,
  features: const [],
  registry: registry,
  regionNotifier: regions['route'],
);
```

- 绘制层通过 `CustomPainter(repaint: notifier)` 订阅，不经 ancestor rebuild。
- `RegionScope` / `RegionSelector` 只供业务 UI 读取快照。
- 快照每 key 独立 revision；相同输入不触发通知。

### 11.3 验证步骤与结果

| 步骤 | 命令 | 结果 |
|---|---|---|
| Core 静态分析 | `flutter analyze lib` | 通过 |
| geo_map 静态分析 | `flutter analyze lib` | 通过（仅存量 info） |
| Core 单测 | `flutter test` | **541 passed** |
| geo_map 单测 | `flutter test` | **206 passed** |
| globe_lab 示例分析 | `flutter analyze lib` | No issues found |
| globe_lab 构建 | `flutter build windows --debug` | 成功，生成 `build/windows/x64/runner/Debug/globe_lab.exe`（可拖动区域版复验同样成功） |

示例覆盖：航路走廊 / 机场双 Region、矢量面与点筛选、雷达 raster clip、2D/3D 切换、点击查询一致性、640 点缓冲区 `setRegionAsync`。

### 11.4 验证中发现并修复的问题

`geo_map/test/engine_lifecycle_test.dart` 初次运行失败：

- 现象：`A Timer is still pending even after the widget tree was disposed`。
- 根因：基线提交 `b62d2b7` 新增的 `TileEngine.scheduleRetryIfNeeded` 会在 `TileLayer.paint` 中创建退避 Timer；当 `TileEngine` 由外部注入时，图层按测试约定不能 dispose 它，Timer 就留在外部引擎上。
- 修复：`TileLayer` 向 painter 传 `scheduleRetry: widget.engine == null`，只有图层自持引擎时才安排自愈重绘；外部引擎由宿主负责生命周期。
- 复验：`geo_map` 全量测试 206 passed。

另修复栅格投影问题：`paintImageOverlay` 原先快路径条件为 `flat && mercatorSampling`，等经纬度/雷达图（`mercator-sampling: false`）在 2D 下会落入球面 `_view` 网格，看起来仍按 3D 屏幕坐标渲染。现改为 Flat 非 Mercator 走 `camera.project` 的平面网格 + 视口裁剪；新增 `raster_layer_test` 回归用例（geo_map 全量 207 passed）。

### 11.5 已知限制 / 后续项

1. **MVT 区域过滤已补三层**：瓦片 bbox ROI + 要素 bbox 跳过（面/线）/锚点精确判断（符号）+ fill/line 绘制 `regionClip`。要素级仍是 bbox 保守筛选，不做任意多边形与线/面的精确几何求交（跨边界部分靠 clipPath 裁掉）。
2. **clipPath 缓存仍是 painter 局部**：同一 region 被多个图层使用时，各 painter 各自派生一次 Path；设计中的“跨层共享一份屏幕 Path”尚未实现。
3. **Globe 像素级裁剪采用地平线裁剪 Path**：不是 Stencil Buffer / mask texture；极端跨地平线形态建议继续用视觉回归测试覆盖。
4. **Isolate 只做环归一化**：未建 R-Tree；500 顶点阈值可配置。
5. **符号层**：按 region 过滤可见要素，但不做像素级裁切，避免出现半个标签。

### 11.6 风场数据验证（GeoJsonLayer.fastLoad）

`globe_lab/assets/vector/wind_streamlines.geojson`（23.5MB，2873 条 LineString + 2873 个箭头 Point，约 28.7 万顶点）验证：

- 解析：`rootBundle.loadString` 后用 `compute()` 执行 `jsonDecode + parseGeoJsonFeatures`，不阻塞 UI；
- 渲染：`GeoJsonLayer(preset: GeoJsonRenderPreset.fastLoad, sourceLayer: 'wind', regionNotifier: ...)`，
  索引在 `Isolate.run` 内构建，MvtVectorLayer 只绘制可见瓦片；
- 本机 `tool/wind_bench.dart` 基准：read 30ms / jsonDecode 101ms / parse 27ms / index 135ms（合计 293ms，worker 侧）；
- 这样 `fastLoad` 解决“每帧 O(全量顶点)”问题，`compute` 解决“主线程 JSON 解析”问题，两者配合使用。

### 11.7 语义配置与边界增强（后续补强）

- `RegionPolicy`：每层可配 `featureTest`（`none` / `bounds` / `contains`）、`clipGeometry`、`filterSymbols`、`clipSymbols`、`tileRoi`；内置 `standard` / `boundsOnly` / `filterOnly` / `clipOnly` / `strict`，示例配置面板可直接切换验证。
- `RegionClipCache` 支持按 `owner`（per-key notifier）通过 `Expando` 共享缓存：同一 region 被多个 painter 使用时只投影一次，最多保留 4 个相机/视口条目。
- Flat 非 Mercator 栅格网格按 `visibleWorldCopies` 重复绘制世界副本，跨 ±180° 平移不再缺图。
- MVT 符号层支持 `clipSymbols` 选项（默认关闭，避免半个标签）；标准模式为锚点过滤。
