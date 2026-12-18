# Changelog

## 0.2.1 (unreleased)

### Added — 地理范围掩膜 / 区域过滤（2026-12-18）

新增运行时区域状态与按层语义配置，用于气象图层按航路走廊 / 机场多边形等范围筛选显示：

- `RegionController`：每地图实例一个，`key → ValueNotifier<RegionSnapshot>` 独立 revision；
  `setRegion` / `setRegionAsync`（重环走 `compute` isolate）/ `setEnabled` / `bindSource`。
- `RegionSnapshot` / `RegionInput`：纯 Dart 几何（bbox、rings、跨 ±180°、`pointInPolygon`），
  `RegionScope` / `RegionSelector` 只供业务 UI 读取。
- `RegionPolicy`：每层可配 `featureTest`（none/bounds/contains）、`clipGeometry`、
  `filterSymbols`、`clipSymbols`、`tileRoi`，内置 `standard` / `boundsOnly` /
  `filterOnly` / `clipOnly` / `strict`。
- `StyleVectorLayer`、`MvtVectorLayer`、`GeoJsonLayer`、`GlobeImageLayer`、style `raster`
  支持 `regionNotifier`；`GeoFeatureRegistry` / `MapHandle` 支持 `bindSource` 查询一致性。
- `RegionClipCache`：Flat 世界副本投影 / Globe 地平线裁剪，按 owner 共享缓存。
- `GeoJsonLayer.fastLoad` 透传 `regionNotifier` / `regionPolicy`。
- MVT 三层过滤：瓦片 ROI → 要素 bbox / 符号锚点筛选 → fill/line `regionClip`。
- 修复 `paintImageOverlay` 在 2D + 等经纬度栅格（`mercator-sampling: false`）误走球面投影；
  Flat 非 Mercator 网格补齐可见世界副本。

文档：`docs/geo_map_api.md` §6 F / §11、`docs/REGION_MASK_DESIGN.md`、自动参考 `geo_map_api_zh.*`；
示例：`globe_lab` 可拖动区域 + 全球气象 + 真实 ACHN 雷达 + 风场 fastLoad。

### Added — 视口内源要素查询（MapLibre `querySourceFeatures` 等价物，2026-12-11）

`MvtVectorLayer` 新增 `sourceLayer` + `onFeaturesChanged` 参数，业务层可监听
**当前视口内已解码的点要素**，用于自绘 marker / 信息卡 / 标注（CustomPainter
批量绘制），不用弹窗、不逐点建 widget、不用自己解 PBF。

- 新增公开 `MvtFeatureHit`（`LatLng position` + 原始 `properties` 表 +
  `string()/number()` 便捷取法），由 `package:geo_map/geo_map.dart` 导出。
- 数据源是**已解码缓存**（视口内瓦片），不是整库扫描：查询成本与视口大小
  成正比，与源总数据量无关（251MB MBTiles 航路数据 z7 一屏 ~20-40 块，
  每块 4-34 个点，实测无压力）。
- 反投影走 `mvtTilePointToLatLng`（与渲染同一套公式）：自绘 marker 与图层
  图标位置天然对齐。跨瓦片重复要素按 ~11m（`1e-4` 度量化）去重。
- 推送时机 = build 后（postFrame），且仅在相机变化**或**解码缓存变化时推
  （首屏相机不动、瓦片陆续到也能补全）；source 切换自动重置查询状态。
- **前置条件**：样式需含 symbol 层（解码才保留原始要素，`keepTile` 机制，
  见 `docs/geo_map_api.md` §3.1）；纯 fill/line 样式查询恒返回空。

文档：`docs/geo_map_api.md` 新增 §5.8（与 `GeoFeatureRegistry` 的分工对照表）。
落地参照：app_client 航路图层（VOR/NDB 信息卡 + des 中点标注，zoom≥7 阈值）。

### Added — `MbtilesTileSource.openFile`：直接打开已落盘的 MBTiles（2026-12-17）

网络下载的 MBTiles（不经 asset 打包）之前没有入口：`open` 只接受 assetPath
（会走 `MbtilesStore.fromAsset` 拷贝+比对）。新增 `openFile({id, path})`：

- 直接 `MbtilesStore.openFile(path)` 只读打开，不做任何拷贝；文件不存在 /
  非 SQLite / 无 `tiles` 表（table 或 view）→ 抛 `StateError`；
- 真实层级解析（`tileLevels` 优先、`metadata` 兜底）抽成 `_fromStore`，
  与 `open` 共用；`fetch` / `dispose` 语义完全一致；
- 典型用法：下载完成校验（先 `openFile` 确认真能打开，再原子替换）+ 宿主
  按文件路径直接挂载（app_client 航路图层下载更新）。

文档：`docs/geo_map_api.md` §3.1 新增 `openFile` 小节。

### Fixed — TextPainter 缓存：浮点离散化 + LRU 扩容 + 命中率统计（2026-12-10）

`_LabelCache` 的缓存 Key 直接拼接 `opacity`/`haloWidth` 原始 double——上游样式
经 zoom 插值表达式计算时，`0.8000001 → 0.8000002` 的浮点抖动会让**同一标签每帧
都是新 Key**，缓存完全失效（实测 6 秒 `created=16279` vs 屏内 `live=284`）。

- Key 中 `opacity`/`haloWidth` 统一 `toStringAsFixed(2)` 离散化：视觉语义不变
  （2 位小数以下的透明度差异不可见），但消除了插值抖动带来的无意义 miss。
- LRU 容量 600 → 1200：风场/机场等图层常有数百种「文本 × 颜色 × 字号」组合，
  临界容量会导致刚创建的 painter 被立即淘汰再重建。内存代价约 1~2 MB。
- 新增命中率统计（`_totalQueries/_hits/_misses`，每 3000 次查询打印一行，
  `clear()` 时复位）：调优期可肉眼验证缓存是否真在生效，**发布前应移除打印**。

### Added — `GeoMap` 外层 RepaintBoundary（2026-12-10）

`GeoMap.build` 最外层包一个 `RepaintBoundary`：地图的重绘不再拖累宿主 UI 树
（工具栏、面板等兄弟子树），宿主 UI 变化也不反向触发地图重建。对每个图层单独
包裹无效——地图的 paint 本来就集中在 GeoMap 这一层，包在根部一次即够。

### Fixed — 视锥剔除：globe 平移期跳过屏外要素的球面投影（2026-12-10）

`StyleVectorLayer`（GeoJSON features）每帧对每个特征执行**逐顶点球面三角投影**
+ 大圆细分 + 地平线裁剪，这是 paint 的真正热点。新增「地理包围盒 vs 视锥窗口」
测试，不满足时整条 `continue`，避免昂贵计算。

- 工具函数：
  - `_featureBBoxCache = Expando<_GeoBBox>()`：以 feature 为 key 缓存其经纬 bbox，
    跨 painter 实例复用，feature 被 GC 时条目自动清理。
  - `_lngIntersectsWindow(bbox, view)` / `_insideCullLat/Lng()`：经度侧用"3 个世界
    副本"技术规避 180° 接缝，纬度直接比较。
- 视锥窗口：使用 `projector.approximateVisibleBounds(state, marginPx)`，与
  `TileSelector` 同一套接口（globe 采样视口角点、flat 直接经纬换算），
  **不用** `camera.visibleBounds`——它在 globe delegate 模式返回全地球（显式禁用 culling）。
- 插入点：
  1. symbol 层：在 `projector.project()` 前跳过点要素（跳过投影 + 符号解析 + 碰撞）；
  2. fill/line 层：在 `_pathsFor()` 前跳过多边形/线段（跳过逐顶点投影 + 细分 + 裁剪）。
- 余量：0.5 屏（`max(size.width, size.height) * 0.5`），边缘要素预绘不闪现。
- 成本：窗口每帧重算一次（~10 次三角，可忽略），bbox 查 Expando O(1)。
- OHOS 预期收益：远半球 / 远距离平移期 `symbol_paint` / `fill_path_build` 显著下降，
  fps 提升幅度取决于要素密度（稀疏场景收益小，密集场景收益大）。待实测验证。

### Fixed — 交互期 overzoom：拖动 fps 31→66（2026-12-09）

对齐 MapLibre `overscaledZ`：相机拖动/缩放期间，栅格层与 MVT 层都主动把
`dataZoom` 下压 `TileEngine.interactionZoomBias` 级，停下 120ms 后恢复细节。

- 根因有两处：
  1. `TileScheduler.noteCameraChange/canRequest` 的 120ms 去抖**写了但从未被调用**，
     相机每次移动都立即派发瓦片请求；
  2. `TileLayer.paint` 每帧为每张可见瓦片重算 `projectMesh` 并新建 `ui.Vertices`，
     MVT 层同样在交互期按完整 `desiredZ` 解码/绘制。
- 修法：
  - `GeoMap` 每次相机变化调用 `TileEngine.noteCameraChange(interacting: true)`；
    `_pump()` 在交互期暂停派发，`Timer(debounceMillis)` 到期后统一放行。
  - `TileEngine.cameraInteracting` + `interactionZoomBias`（默认 2）作为跨层开关；
    栅格 `tile_layer.dart` 与 `mvt_vector_layer.dart` 据此下压 `desiredZ`。
  - 配置入口是 `GeoMapOptions.interactionOverzoomBias`（类似 `showFps`），
    库默认 1；App 侧由 `AppConfig.interactionOverzoomBias` 注入 2，支持
    `--dart-define=MAP_INTERACTION_OVERZOOM_BIAS=0|1|2|3`。
    `GeoMap` 在 `initState`/`didUpdateWidget` 把该值同步给
    `TileEngine.interactionZoomBias`，供 MVT 层读取。
- OHOS 实测（1000 点 / 5s 连续平移，profile）：

  | 版本 | fps | jank | buildAvg | mesh | decode |
  | --- | ---: | ---: | ---: | ---: | ---: |
  | 修复前 | 31.3 | 81% | 21.5ms | 11.8ms | 189 |
  | bias=1 | 38.2 | 65% | 14.7ms | 6.5ms | 94 |
  | bias=2（默认） | **66.3** | **32%** | **7.5ms** | **3.4ms** | **57** |

- 视觉代价：拖动过程中地图变糊，松手 120ms 后恢复；`bias=0` 可完全关闭。
- 注意：`subdivMin/subdivPx` 下调对 mesh 无收益，已回退，勿再走这条。

### Added — `GeoJsonLayer`：两种预设由调用方选（2026-12-01）

一个枚举切换「完美视觉 / 高速加载」，同一份 `features`、同一套 `StyleSpec`：

| | `visualFidelity` | `fastLoad` |
| --- | --- | --- |
| 几何 | 逐点投影，无裁剪折中 | 预切片 + 按 zoom 简化 |
| 瓦片边界 | 不存在 | 面留 4 tile units 亚像素缓冲 |
| 每帧成本 | `O(全量顶点)` | `O(可见瓦片顶点)` |
| 加载 | 无额外成本 | 建索引一次（worker isolate） |

- 切 preset / 换 `features` 会自动重建并**释放**旧索引；有测试固定「切回直绘、
  再切回瓦片拿到的是新建的一份」，防止泄漏。
- `fastLoad` 要求样式里每个 fill/line/symbol 层带 `source-layer`（默认
  `geojson`）。漏了不会白屏无语——`build` 期直接断言，并提示改用
  `visualFidelity`。
- `GeoJsonVtOptions` 补 `==`/`hashCode`：`GeoJsonLayer` 每帧重建 widget 时
  `tileOptions` 是新实例，值相等就不该重建索引。
- 测试：`geojson_layer_test.dart` 3 条（直绘不建索引 / 瓦片就绪后切换 / 往返释放）。

### Fixed — 面要素在瓦片边界的半透明重叠（2026-12-01）

- 现象：`fill-opacity < 1` 时，瓦片边界出现规则网格状条纹——重叠带把 alpha 混了
  两次（0.28 → 约 0.48），看起来像一圈更艳/更深的细线。
- 根因：`buildMvtFillBucket` **完全不裁几何**，面带着 64 tile units 的 buffer
  参与三角化；相邻瓦片的 buffer 互相重叠 128 units（300px 的瓦片上约 4~5px）。
  线有 `clipMvtPolylineToExtent` 裁到 extent，面没有对应处理。
- 为什么不逐瓦片裁剪：`fillBatcher` 把所有瓦片的填充合成**一次**
  `drawVertices`，按瓦片 `clipRect` 会把批绘制拆散；MapLibre 靠模板缓冲（stencil）
  保证每像素只画一次，Canvas 没有 stencil。
- 修法（数据层）：新增 `GeoJsonVtOptions.fillBuffer`，**面**只保留亚像素缓冲
  （默认 4 tile units ≈ 300px 瓦片上的 0.3px，留一倍余量给高倍屏与 overzoom），
  既盖住抗锯齿接缝，又让双重混合带落到看不见的尺度；线仍然用 64，圆头/虚线
  相位不受影响。
- 回归：新增 2 条断言（面的几何不越出 `±fillBuffer`；线仍溢出到
  `extent + buffer`）。

### Fixed — 平移卡顿：`indexMaxZoom` 回退到 3（2026-12-01）

- 上一版把 `GeoJsonVtOptions.indexMaxZoom` 默认值从 3 调到 2 想省加载时间，
  实测把**平移**打坏：每块新瓦片要从 z2 一路下钻 4 级，而下钻是**同步跑在
  `fetch` 里**的，单块最差 **7.2ms**（全部记在 `tile()` 一次调用里）——连续
  平移就是掉帧。
- 干净口径实测（7.5 万顶点 / 5.1 千要素，z6 平移 200 块，JIT 预热后新建索引）：

  | indexMaxZoom | 建索引 | 平移合计 | p95 | 单块最差 |
  | --- | --- | --- | --- | --- |
  | 2 | 41~51ms | 44.7ms | 538µs | **7.2ms（全在下钻）** |
  | **3（默认）** | 54~66ms | 24.5ms | 196µs | 5.4ms |
  | 4 | 75~108ms | 19.8ms | 184µs | 4.5ms |
  | 5 | 71~116ms | 19.8ms | 199µs | 4.0ms |

- 默认回到 **3**（与第一版一致）。要更顺的平移可显式设 4（合计 −28%），代价是
  建索引多约 40ms；两者都写进选项文档，别再只看「建索引快」就往下调。
- 同口径 A/B 确认：**日界线修复本身没有增加平移成本**——第一版 26.0ms / p95
  415µs vs 修复后 24.7ms / p95 234µs，差异在噪声内。
- 剩下的 4~5ms 峰值是**密集瓦片的 MVT 编码**（两条版本都有），要再往下压只能
  把编码挪进 worker，属于另一件事。

### Performance — 索引加载成本下调（2026-12-01）

- `_splitToWorld` 先判包围盒：绝大多数要素不跨日界线，直接原样返回，不再为每条
  要素白跑 3 次裁剪（同一数据集建索引 63~69ms → 53~59ms）。
- （`indexMaxZoom` 3→2 的那一半已回退，原因见上一条 Fixed——它省的是加载、
  亏的是平移。）
- 日界线修复本身的成本 A/B（同一份数据，`e1bf049` vs `b9029e9`）：建索引
  54~62ms vs 53~59ms、z0 顶点 60795 vs 61309 —— **修复不增加加载成本**；
  之前感知到的变慢来自「每条要素 3 次裁剪」，已由上面的早退消掉。
- 另测过一条看似诱人的数据层改法：只把 JSON 文本送进 isolate、解析+切片都在里面
  做。结果是 **更慢**（129~158ms vs 对象图 80~107ms）——因为 `jsonDecode` 比
  「对象图深拷贝（约 35~55ms）」更贵。除非数据本来就是原始字节且不必在主
  isolate 解析，否则别走这条。

### Fixed — GeoJSON 瓦片在日界线处绕球（2026-12-01）

- 现象：跨 180° 经线的线/面在瓦片路径上被画成绕球一周的长条。
- 根因是两段：
  1. 投影阶段没做经度展开，`179° → -179°` 成了一条横跨 358° 的弦；
  2. 改法一版用了「切片阶段发 `±1` 平移副本」，但低 zoom 的瓦片把整个世界连
     buffer 都罩住，本体与副本会**同时**落进同一块瓦片（重复绘制），而且副本
     沿层级级联复制（父节点两份 → 子节点再各复制一次）。
- 修法：投影阶段按最短路径展开，并按世界边界切段（`_splitToWorld`）；切片阶段
  回到普通矩形裁剪，索引里每条要素只留自己那一段。z0 的整世界瓦片现在是
  「一个要素、左右各一个环」。
- 展开口径与 `StyleVectorLayer` 的 `unwrapLongitudes` 对齐——两条渲染路径必须
  画出同一个形状，否则 A/B 对比本身就失真。
- 回归测试：`geo_json_vt_test.dart` 新增 4 条（面切开 / 线切开 / z0 不重复 /
  不跨日界线不产生副本）。

### Added — GeoJSON 走瓦片索引（`GeoJsonTileSource`，2026-12-01）

针对「大 GeoJSON 加载效率没有优化空间」：`StyleVectorLayer` 每帧遍历 source 的
**全部**要素并重建 `Path`（`style_vector_layer.dart:273`），成本 =
`O(全量顶点) × 帧率`，与屏幕上看得见多少无关——瓦片底图那套优化对它零帮助。
这里改走 geojson-vt 的路子，把 GeoJSON 预切片后**编成 MVT**，让渲染交给
`MvtVectorLayer`，从而白拿已经调优过的管线。

- `geo_map_core/src/geojson_vt/`：geojson-vt 的 Dart 版。按 `indexMaxZoom`
  逐级四分，每级把要素裁到「瓦片 ± buffer」（Sutherland–Hodgman 裁环 /
  Liang–Barsky 裁折线）；`indexMaxZoom` 以下由 `tile(z,x,y)` 从最近祖先下钻并进
  LRU；输出换算到瓦片单位后按容差做 Douglas–Peucker 并丢弃退化要素。
- `geo_map_core/src/mvt/mvt_encode.dart`：MVT 编码器（varint / zigzag 增量几何
  命令 / keys-values 去重 / 环绕向按 `classifyMvtPolygonRings` 口径归一 /
  数值 id 透传）。
- `geo_map/src/style/geojson_tile_source.dart`：`GeoTileSource` 实现。建索引在
  `Isolate.run`（web 内联），编码结果带 LRU；空白瓦片回 `notFound`，让引擎按
  「404 永不拉黑」的语义处理。
- **跨 180° 经线**：按「相邻经度差取最短路径」展开（与 `StyleVectorLayer` 的
  `unwrapLongitudes` 同口径），展开后越出世界的部分在**投影阶段**按 `[0,1]`
  边界切成两片，索引里不持有世界副本（详见下方 Fixed）。
- 测试：`geo_map_core/test/geojson_vt/`（12 条：空间裁剪 / 绕向 / 简化 / 越界 /
  编码往返 / 缓存）与 `geo_map/test/geojson_tile_source_test.dart`（6 条，含
  2D 与球面投影下的真实光栅化像素断言）。

### Reverted — 高 zoom 仿射路径（2026-12-01）

- 回退 `1d3e81b`（`e3d046a`）：z=4.69 时 `coveringZoomLevel` 取整为 **5**，
  触发仿射路径，设备上瓦片边界出现明显错位。
- 性能本身有效（同场景 `paint 20.6 → 1.2ms`、`fps 30 → 52`），问题在判据与
  拟合精度：
  1. 阈值用瓦片 `z` 而非**相机 zoom**，4.69 被 round 成 5；
  2. 仿射只匹配 NW/NE/SW 三角，SE 角与相邻瓦片不闭合，边界出现缝隙/重叠。
- 待修复方向：阈值改 `camera.zoom >= 6`；仿射改四角最小二乘拟合；先在分支
  做 z5/z6 像素对比再合入。

### Diagnostics — 全球视图分层探针（2026-12-01）

- `mvt.lines` 拆成 `ln.<layerId>`：5 个线层的均值会把国界/省界和三条虚线混在
  一起，看不出该修哪一层。`[perf]` 的 `pm=` 只输出 ≥0.2ms 的项，按耗时降序，
  最多 8 条。

### Performance — tech-05 续（2026-12-01）

- `geo_map_core` `TileSelector.visible()`：中心距离改为**先投影一次再排序**，
  消除比较器内 `O(N·log N)` 次重复球面投影；栅格 `TileLayer.paint()` 与矢量
  `MvtVectorLayer.build()` 同时受益，输出顺序不变。
- `geo_map_core` 新增 `TileSelector.cacheKey` / `TileSelectionCache`：按相机值与
  源范围缓存选片结果；`MvtVectorLayer` 在瓦片陆续到达的同视角场景下不再重跑选片，
  换源与 dispose 时显式失效。`TileSelector.select` 签名与行为未改。
- `geo_map/lib/src/engine/tile_layer.dart`：移除未使用的 `dart:ui` import。
- `PerfMetrics.hilogLine()` + `PerfReportOverlay` 每 2 秒把 HUD 同口径报表以
  `[perf]` 前缀写进 hilog（纯 ASCII；测试可经 `PerfReportOverlay.logSink` 注入），
  用于真机外部采样；无样本的项显示 `-`。
- `mvt_vector_layer.dart` `_paintFills`：填充颜色常量快路径与 `filter` 解耦。
  旧实现要求 `filter == matchAllFeatures` 才预求值颜色，带 class 过滤的国界样式
  因此每帧给每个多边形重建 `ExpressionContext` 求色；现在颜色只求一次，
  `matches` 仍逐要素判断。
- `mvt_vector_layer.dart` 的 `paint` 增加 `mvt.fills` / `mvt.lines` / `mvt.symbols`
  三个 paint 探针；`PerfMetrics.hilogLine()` 追加 `pm=` 明细，用于定位 32ms 的构成。
- 线几何预算单位球坐标：`MvtPolyline.unitXYZ`（`buildMvtLineBucket` 在
  subdivide/simplify 之后填充），渲染侧 `_mappingFor` 提供 `projectUnit`，
  `_addPolyline` / `_appendLineQuad` 优先走点积路径，省掉每点每帧的
  `atan/exp + sin/cos`。无预算数据或平铺模式自动回退旧路径。
  设备采样显示 5 个 line 层合计约占 paint 的 3/4（fills 8.5 + lines 5.4×5 ≈ 35.5ms）。
- raster 侧：`line-width < 1px` 的线关闭 AA（省覆盖率混合）；球体裁剪圆 Path
  改为静态复用（不缩放时圆心/半径不变，只有缩放/视口变化才重建）。
- 设备 A/B（同 39 块瓦片场景）：fps 19.8 → **29.9**、paint 31.9 → **20.6**、
  mvt.lines 5.4 → **2.48**、raster 27.3 → **20.0**；raster 目标（<27ms）达成。
  详见 `globe_lab/docs/TECH-05-RENDER-PERFORMANCE.md`。
- 新增 `mvt.clip` / `mvt.bg` paint 探针（`pm=` 输出），用于定位 paint 中未被
  分支覆盖的约 9ms；`_mappingFor` 增加帧内缓存，避免每个 style layer 对同一块
  瓦片重复构建 `_TileMapping` 与闭包。
- 四轮采样（n=24）：`mvt.clip=0.00`、`mvt.bg=0.00` 被排除；`paint 23.7 =
  fills 10.2×1 + lines 2.67×5`，线占 57%。目标 60fps 需 build/raster 同时
  砍半（当前 34.0 / 25.1），单点优化上限约 40fps；结论与路线见
  `globe_lab/docs/TECH-05-RENDER-PERFORMANCE.md`。
- 新增测试：`tile_selector_sort_test.dart`（投影计数 + 顺序护栏）、
  `tile_selection_cache_test.dart`（命中/失效语义）、
  `perf_overlay_test.dart` 增加 hilog 行与定时输出护栏。
- 设备采样结论（2026-12-01 13:11）：`sel` 0.74ms（改造前 8.2ms）、
  `paint` 31.9ms / `build` 42.2ms / `raster` 27.3ms / fps 19.8。
  `Failed to SetPresentInfo` 经 `rasterizer.cc:748` 证实是迟到帧的结果而非原因。
- 详见 `globe_lab/docs/TECH-05-RENDER-PERFORMANCE.md`（含宿主侧启动优化与验证结果）。

### Added — 要素查询（对标 `queryRenderedFeatures`）

- core 新增 `lib/src/math/point_in_polygon.dart`：`pointInRing` / `pointInPolygon` /
  `pointInMultiPolygon`（**even-odd** 规则，绕向无关；跨 ±180° 用"落在环解缠窗口内的
  **唯一副本**"锚定查询经度，而非"挪到与首点同一副本" —— 后者在经度跨度 > 180° 的宽环上
  会漏命中）、`ringSignedArea` / `normalizeRingWinding`（绕向归一化从 `StyleVectorLayer`
  下沉到 core，渲染与查询从此共用同一套绕向语义）。
  边界语义：外环边界算命中、**洞的边界不算**（洞优先）；零面积的退化环永不命中。
- core 新增 `lib/src/query/feature_query.dart`：`planFeatureQuery` —— 纯规划器
  （可见性 / source / 几何类型过滤 → 按几何类型分派 → 排序 → limit）。
  排序契约：来源分组（注册序）→ 点要素按屏幕距离升序且**等距"上层优先"**（后注册者在前，
  与绘制顺序一致）→ 面要素按原序。**线要素 v1 不命中**（明确文档化）。
- 引擎新增 `lib/src/query/`：`GeoFeatureRegistry`（注册 + `queryFeatures`）、`GeoQueryHit`
  （原样带回 `GeoJsonFeature` 的 id 与 properties、像素距离）、
  `projectForPick`（平面折到最近世界副本；球面识别 `(-1e6,-1e6)` 背面哨兵）。
  注册表是**快照而非 observable**，由宿主在数据变化时重建。
- `geo_map` barrel 追加 re-export：`GeoGeometryKind` 与上述地理工具
  （`unwrapLongitudes` / `splitRingAtSeam` 此前需直接 import core）。
- `GeoMap.onTap` 签名与 `GeoMap` / `GeoMapController` 公开 API **零改动**。

### Fixes — 平面模式

- **GeoJSON 多边形填充横跨整屏**：`StyleVectorLayer` 平面分支此前逐顶点投影
  （`MercatorProjector` 逐点 `wrapLongitude`），跨“相机经度 + 180°”剪切线的环被拉出
  满屏长弦、`nonZero` 填成横带。现在先 `unwrapLongitudes` 解缠得到**连续 x**（锚定最近
  世界副本），再按 `visibleWorldCopies` **平移重绘世界副本**，并对多环做绕向归一化
  （`_normalizeRings`）。等价 MapLibre `getVisibleUnwrappedCoordinates`。
- **平面无限水平平移**：`FlatProjectionDelegate.panCenter` / `anchorCenter` 把经度
  **wrap**（此前被 `_inclusiveLng` clamp 到 ±180，平移到边界即卡死）。栅格/矢量的
  世界副本保证接缝无缝。

### Added — 反子午线工具

- `packages/geo_map_core/lib/src/math/antimeridian.dart`：`unwrapLongitudes`（顺序解缠）、
  `splitRingAtSeam`（Sutherland–Hodgman 拆环），由 `geo_map_core.dart` 导出。

### Added — 跟随视角的气泡

- 新增 `GeoAnchoredPopup`（`src/widget/geo_anchored_popup.dart`，由 `geo_map.dart` 导出）：
  锚定一个 `LatLng`、在每次相机变化（平移/缩放/2D↔3D）时重新投影并重定位的纯展示浮层，
  对标 MapLibre `new Popup().setLngLat()`。配套导出 `AnchoredPopupLayout` 与
  `layoutAnchoredPopup`（纯布局：卡片底边中点对准锚点、夹入 `keepOut`、出屏/背半球哨兵判
  `visible:false`）。平面用 `projectForVector`（折回最近世界副本），球面用 `project`（背半球
  哨兵）→ 跨日界线/球面都准。
- 在 `GeoAnchoredPopup` 之上再封一层通用状态 + 接口，进一步解耦业务：
  - `GeoMapPopupController`（`ChangeNotifier`）：只持有**锚点**，`show/hide/toggle/isOpen`，
    对标 MapLibre `Popup` 的 open/close。状态与内容分离，SIGMET / 机场 / POI 等任意图层共用。
  - `GeoMapPopup`：自监听 `GeoMapPopupController`、自动在 `anchor==null` 时折叠，业务内容经
    `builder(context, anchor)` 注入（保留给宿主的"接口"）。
  - 复用时宿主只需：提供 `builder` 卡片、`keepOut`、点空白调 `hide()`、卡片关闭按钮调
    `hide()`；无需自己维护 `ValueNotifier<LatLng?>` 与 `if (anchor!=null) …` 样板。

### Added — 弹窗绑定层（`map.on('click', layerId, handler)` 的等价物）

把"哪个图层被点中、弹哪张卡、多个命中谁优先"从业务代码里收进 SDK：

- 新增 `GeoPopupBinding`（`src/widget/geo_popup_binding.dart`）：**声明式**绑定
  （`priority` / `cardSize` / `anchor` / `anchorOf` / `builder`）。通过
  `GeoFeatureRegistry.setSource(..., popup: binding)` 挂在要素源上，绑定与要素同生命周期，
  源重建/关闭时不会留下悬空绑定；读取用 `registry.popupOf(sourceId)`。
- 新增 `PopupAnchor` 九宫格枚举（`center` / `top` / `bottom` / `left` / `right` / 四角），
  对齐 MapLibre `PositionAnchor`。`layoutAnchoredPopup` 与 `GeoAnchoredPopup` /
  `GeoMapPopup` 均新增可选 `anchorSide`（默认 `bottom`，**旧行为不变**），并抽出纯函数
  `anchorOffsetFor(anchorSide, point, card, tail)` 便于单独断言。
- 新增 `GeoPopupController`（`src/widget/geo_popup_controller.dart`，`ChangeNotifier`）：
  `handleTap(tap, controller:, registry:, hits?, pointRadiusPx?)` 一条链路完成
  查询 → 过滤出注册了弹窗的源 → 按 `priority` 仲裁 → `show/close`（closeOnClick 语义）。
  另有 `registerPopup` / `unregisterPopup`（运行时挂载）与 `close()`。
  **不持有注册表**（每次由宿主传入），因此不会读到旧快照，也不会与宿主的
  Riverpod provider 形成循环依赖。`hits` 参数允许复用宿主已查过的结果，避免二次查询。
- 新增 `GeoMapPopupHost`：渲染侧唯一挂载点，把 `activeBuilder` / `activeCardSize` /
  `activeAnchor` 喂给底层 `GeoMapPopup`，业务层不必再手写 `GeoMapPopup(builder: ...)`。
- `GeoQueryHit` 抽到叶子文件 `src/query/geo_query_hit.dart`（仍由 `geo_feature_registry.dart`
  re-export），解除 `registry ↔ binding` 的循环导入。

### Fixes — 弹窗 dispose 安全

- `GeoPopupController` / `GeoMapPopupController` 现在 **dispose 后安全**：新增
  `isDisposed`，`dispose()` 置位后 `handleTap` / `close` / `show` / `hide` / `toggle`
  一律安静返回，`notifyListeners` 走内部 `_safeNotify()`。
  起因是一个真实崩溃：hot reload 改到 provider 源码时，Riverpod 的
  `ProviderElementBase.invalidateSelf()` 会**先 `runOnDispose()`（即 `notifier.dispose()`）
  再在下一帧重建**，这段"僵尸期"内点地图仍会把事件送到旧实例，`notifyListeners()`
  直接抛 `A GeoPopupController was used after being disposed` 打断整条手势链路。
  同样覆盖业务侧 `ref.invalidate(xxxPopupControllerProvider)` 的场景。
- 回归测试：`geo_popup_controller_test.dart` 新增 disposed-safety 组（2 例）。

### Fixes — 球面面要素封口走向（整球被涂满）

- **回归修复**：`db6d631` 把 limb 封口弧从"永远短弧"改成"按隐藏顶点的角度均值
  在长短弧之间选"。隐藏顶点在正交投影下落在**圆盘内部**，其角度与 limb 方位无关，
  一旦均值落到短弧区间之外就会选成长弧 —— 而"可见段 + 长弧"围出的正是
  *整个圆盘减去这块区域*，表现为 3D 球面被某块 SIGMET 颜色涂满。
  实测：10° 小矩形、相机 (30°, -12°)、z4 时填充覆盖 **99%** 圆盘（真值 <1%）。
- 改为**恒走短弧**：简单环的可见部分永远不会超过半个 limb，长弧没有正确场景。
  `clipRingToHorizon` 与 `GlobeVectorLayer._polygonPaths` 两处同步修正。
- 顺带补上"无旋转"带来的另一个缺口：可见段跨数组首尾时（首、末顶点都可见），
  原先被切成两个 run、中间被补一条 limb 弧。现在先合并成一段再封口 ——
  实测多个机位的 run 数从 2 降到 1，填充与真值一致。
- 新增 `core/test/projection/horizon_clip_cover_test.dart`：用"圆盘采样 + 球面
  point-in-ring"做**独立真值**，断言填充覆盖率与真值偏差 < max(5%, 30%)，
  并锁定"整球被填"的具体机位（覆盖率必须 < 10%）。原有 flicker 测试（连续性）
  全部保留且通过。

### Tests

- 新增 `geo_map_core/test/math/antimeridian_test.dart`、`geo_map/test/flat_infinite_pan_test.dart`
- 新增 `geo_map/test/geo_anchored_popup_test.dart`：`layoutAnchoredPopup` 纯函数 6 例 +
  `GeoAnchoredPopup` 控件 2 例 + `GeoMapPopupController` 4 例 + `GeoMapPopup` 控件 2 例
- 修正 `style_vector_layer_test.dart`：2D 组此前 `projectionDelegate` 为 null（实际跑的是
  球面投影），现显式 `FlatProjectionDelegate`；新增跨缝回归（跨 ±180° 的环不再填满屏幕中心、
  左右两侧各一段）
- 新增 `geo_map_core/test/math/point_in_polygon_test.dart`（几何判定：日界线、宽环、洞、
  边界、退化环、绕向）与 `geo_map_core/test/query/feature_query_test.dart`（规划器：半径
  闭区间、平局上层优先、过滤、排序契约、limit）——共 45 例
- 新增 `geo_map/test/geo_feature_registry_test.dart`（17 例：点命中、**球面背面哨兵**、
  **平面跨缝命中**、面命中、过滤、要素 id/properties 回传）
- 新增 `geo_map/test/geo_popup_anchor_test.dart`（九宫格九档未夹取偏移、`tail` 只作用于
  四边、出屏/非有限/背半球哨兵判 `visible:false`、`keepOut` 夹取）
- 新增 `geo_map/test/geo_popup_controller_test.dart`（命中开、无命中关=closeOnClick、
  `priority` 仲裁、`anchorOf` 覆盖锚点 / 默认用点击点、未绑定弹窗的源不触发、
  `registerPopup` 命令式绑定与 `unregisterPopup` 关闭当前卡片）
- `geo_map_core` 398 → **460**；`geo_map` 27 → **41** 项（本轮另新增引擎测试 17 例，
  需在可运行 `flutter test` 的环境执行；上述弹窗测试已实跑通过，见 0.2.1 弹窗绑定层）

## 0.2.0 (2026-10-27)

### M1 — style spec + 表达式

- `StyleSpec` / `StyleLayer` / `StyleDocument`：v8 子集解析（paint/layout 默认值、
  `source` / `source-layer` / `filter` / min-max zoom / visibility）
- 表达式求值器：`get`/`has`/`zoom`/比较/`all|any|!`/`interpolate`/`step`/`case`/
  `coalesce`/`let|var`/`match`/`in`/`to-*`，以及算术 `+ - * / %`
- **filter 可以读 `["zoom"]`** —— MapLibre 用 `EvaluationParameters(zoom)` 求值
  （`data/feature_index.ts:235`）；此前恒按 z0 求值，zoom 相关过滤静默失效
- `StyleVectorLayer`：GeoJSON 要素 → 样式驱动的 fill/line；新增 `.ofSources`
  多源变体（一个图层只看自己 `source` 的要素，此前会串源画）

### M2 — MVT 矢量瓦片

- MVT 解码（protobuf/zlib）+ `classifyRings` 绕向分组 + tile 空间细分
  （粒度照 MapLibre：line 512 / fill 128·min 2）
- `MvtVectorLayer`：fill / line / 虚线（`line-dasharray`，相位锚定全局量）/ 世界副本 /
  数据驱动着色按颜色分组合批
- 球面填充沿剪影封口（`clipRingToHorizon`），修复跨地平线的环被 `close()` 弦抵消
- **`fill-outline-color` / `fill-antialias`**：未设置描边色时取 `fill-color`
  （MapLibre `properties.ts:616-620` + `fill_style_layer.ts:30-32`）；球面描边只走真实边，
  不描剪影弧

### M3 — 符号与标注

- `buildMvtSymbolBucket`：点要素 → 归一化锚点 + properties + 稳定 `tilePriority`
- `GridIndex` + `SymbolPlacer`：25px 碰撞网格（`collision_index.ts:87`）的移植，
  `text-allow-overlap` / `text-ignore-placement` / 同 `collisionGroup` 互不遮挡的语义与
  MapLibre 一致（放置期只查阻断网格，`collision_index.ts:173`）
- `SymbolPainter`：`TextPainter` 量盒 → 放置 → 绘制，halo 用描边实现；
  布局缓存按 **字体 epoch** 失效（`PaintingBinding.systemFonts`），否则 web 上
  CJK 回退字体到达前的豆腐块会被永久缓存
- **`icon-image`**：`SpriteIndex` + `SpriteAtlas`（`<sprite>.json` + `.png` 语义），
  绘制尺寸 = 像素 ÷ `pixelRatio`（`quads.ts:133-134`）；图标与文字作为一对参与碰撞
- **标注不参与地平线裁剪**：与 MapLibre 一致，按符号判遮挡（`collision_index.ts:166`），
  放下的标签整条画完，不会被剪影切半

### M3 — 符号收尾（标注几何与着色）

- **`symbol-placement: line`**：线要素逐段取中点、`atan2` 求段方向，标注沿线旋转
  （`buildMvtLineSymbolBucket`）；MVT 路径完整可用，`symbol-spacing` 仅预留参数
- **`text-anchor` / `icon-anchor` 九宫格** + **`text-offset` / `icon-offset`**：
  由 `anchorBoxOffset` 解出盒子相对锚点的位移；`text-offset` 单位是 **em**（乘
  `text-size`），`icon-offset` 是**像素** —— 同名不同义
- **`icon-color` 染 SDF 图标**：仅对 `sdf: true` 的精灵生效，走
  `ColorFilter.mode(color, BlendMode.srcIn)`；普通图标保持原样（对齐 MapLibre）
- **跨瓦片去重**：世界经纬度键（量化 1e-5°≈1m，`mvtTilePointToLatLng` 口径），同键只保留
  先放置者、其余标记 `SymbolPlacementResult.duplicate` 且**不占**碰撞网格
- **`text-rotate` / `icon-rotate`**：度 → 弧度，叠加在线段方向之上；旋转后的碰撞盒取
  轴对齐外接矩形（AABB），与 MapLibre 同一近似
- **`text-opacity`**：同时乘进文字填充与 halo 的 alpha，并参与布局缓存 key

### Web

- HTTP 传输拆成条件实现（io 共享 `HttpClient` / web XHR），三处调用点不再 import `dart:io`
- `MbtilesTileSource` 走条件导出 + web stub（浏览器里调用即抛），整包可在 web 编译

### Fixes

- `GeoMapController`：`_isGlobe` 由构造参数初始化（此前硬编码 true，2D 启动切 3D 会早退 →
  delegate 与瓦片几何不一致）；`applyConstraints` 自赋值导致缩放范围永远不生效
- `decodeMvtTileAsync`：web 无 isolate，改为内联解码（否则 HTTP 200 的瓦片全被记成失败）

### Tests

- `geo_map_core`：82 → **398** 项（MVT、style、表达式、过滤器、符号分桶/放置、sprite、投影）
- 新增 `example/` 画廊：4 个 web 可运行页面 + 1 个 native-only MBTiles 示例

## 0.1.0 (2026-10-23)

- Initial release: 2D (Web Mercator) / 3D (orthographic globe) map engine
- Vendored flutter_map camera layer (12-patch fork extraction), zero
  flutter_map / proj4dart dependency
- Lab-proven globe layers: tiles (over/under-zoom, parent-tile fallback,
  polar caps, render-set underlay), vectors, images
- MapProjectionDelegate: pluggable projections behind one interface
- MBTiles raster source (WAL self-heal, real zoom-level detection)
- Gestures: pan / anchor pinch / double-tap / fling / wheel zoom
- `geo_map_core`: pure-Dart math + 82 tests
