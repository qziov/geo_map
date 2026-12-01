# MVT 的 paint / fetch 怎么读、怎么优化

> **背景**：设备上的性能报表显示 `paint 56.8/186.2 ms`、`fetch 79.6/115.7 ms`，且**拖动和静止时都是红色**，FPS 32、jank 55/120。
>
> **结论先行**：那张报表里**至少两行数字是错的**（计时口径问题，已修），"静止也红"是窗口不老化（已修）。修完才谈得上优化——但即使按修正后的量级看，paint 仍是矢量瓦片的第一成本，fetch 的 80 ms 与 SQL 无关（索引健在）。
>
> 代码基准：`geo_map` 0.2.1；对照 `C:\WorkSpace\Flutter\maplibre-gl-js-main`。

---

## 1. 先纠三个读数

### 1.1 `paint 56.8 > build 11.3` 是物理上不可能的

`FrameTiming.buildDuration` 覆盖的正是「build + layout + **paint**」整段 UI 线程工作。子项不可能大于父项。所以 `paint` 的计时器跨帧了。

根因：旧实现用「**静态** `Stopwatch` + 嵌套计数」支持嵌套绘制：

```dart
static int _paintNesting = 0;   // beginPaint 时 ++，endPaint 时 --
```

只要有一次 begin/end 不配对（异常路径、两帧之间的重入），`_paintNesting` 永远回不到 0，计时器就一直跑，之后每次 `endPaint` 记下的都是**跨越若干帧**的墙钟时间。特征很明显：`paint.max`（186.2）≈ `build.max`（185.2）。

**已改**：每次 `paint` 一个局部 `Stopwatch`（`PerfMetrics.start()` + `recordPaint`），配不上对也只污染那一次。

### 1.2 `fetch 79.6 ms` 不是 SQL 慢

先验证了数据本身：

```
CREATE UNIQUE INDEX tile_index on tiles (zoom_level, tile_column, tile_row);
EXPLAIN QUERY PLAN → SEARCH tiles USING INDEX tile_index (zoom_level=? AND tile_column=? AND tile_row=?)
```

索引健在、走的是主键定位，单次查询是微秒级。那 79.6 ms 是什么？

`_ensureTile` 里的计时横跨 `await widget.source.fetch(...)`。`MbtilesTileSource.fetch` 虽是 `async`，但它的同步体（sqlite 读 + gunzip）在前、`await` 的续体要等**当前这一帧剩下的同步工作**做完才轮得到。所以这个数约等于「本帧剩余的 build + paint 时间」——它测的是**排队延迟**，不是 CPU 成本。

**已改**：拆成三行，口径写在脚注里：

| 行 | 含义 | 典型健康值 |
|---|---|---|
| `sqlite` | MBTiles 读一行 + gzip，**主 isolate 同步**，真卡帧 | < 1 ms |
| `fetch` | `await fetch` 往返（含事件循环排队） | < 4 ms |
| `decode` | `Isolate.run` 往返（spawn + 拷贝 + pbf 解析） | < 8 ms |

`sqlite` 的计时放进了 `MbtilesTileSource.fetch` 内部，贴着 `_store.tile()` 与 `_maybeGunzip()`。

### 1.3 「静止也是红的」= 窗口不老化

旧窗口是「最近 120 个样本」。静止时不产生新样本，早期那批 180 ms 的尖峰就永远赖在窗口里 → 无论当前多流畅都是红的。

**已改**：改成**时间窗**（2 s），静止时样本自然过期，报表显示 `—`；同时新增「拖动中 / 静止」标记与 `n=` 计数，避免拿"没有重绘"当成"重绘很慢"。

---

## 2. 修完之后预期看到什么

| 行 | 之前的读数 | 修好后应接近 | 若仍偏高说明 |
|---|---|---|---|
| `paint` | 56.8 / 186.2 | 8~20 / 30~40 ms（z3 国界，35 瓦片） | 真实几何过重 → §3 |
| `sqlite` | —（新增） | 0.3~1 ms | 冷读/无 mmap → 已加 pragma，见 §4.1 |
| `fetch` | 79.6 | 1~4 ms | 主线程被别的活堵住 |
| `decode` | 28.3 | 4~12 ms | isolate 每次 spawn，见 §4.2 |
| `jank` | 55/120 | < 12/120 | 仍有单项超预算 |

**先拿到这组新数字，再决定动哪一刀。** 下面的方案按 ROI 排序，但不建议在没数据前动手。

---

## 3. paint：从「每帧重建 Path」到「保留几何」

### 3.1 现在的每帧成本

`_paintFills` / `_paintLines`（`style/mvt_vector_layer.dart`）每一帧、对每个可见瓦片、逐个多边形/折线：

1. `mapping.project(Vec2)` —— 每个顶点一次球面三角（`mvtTilePointToLatLng` + 正交投影），**返回一个新建的 `Vec2?`**；
2. `_addPolygon` / `Path.lineTo(Offset)` —— 每个顶点再有 `Offset` 分配；
3. 最后 `canvas.drawPath`。

也就是：**可见顶点数 × 每帧**。z3 国界 35 个瓦片，粗估 1~3 万顶点/帧，每顶点 5~8 次三角 + 2 次分配。这和 `docs/perf-drag-framedrop-research.md` 里"每帧把几何从头重算一遍"的结论是同一件事。

### 3.2 gl-js 是怎么回避的

- `src/data/bucket/fill_bucket.ts`：解码时就把多边形 **earcut 三角化**，存成 `subdivided.indicesTriangles`（索引三角形）。渲染阶段只上传一次 VBO，每帧只变 MVP uniform。
- `src/data/bucket/line_bucket.ts`：折线在 bucket 阶段**展开成三角形带**（含 join/cap 的三角形数按法线夹角决定），同样只建一次。
- 解析全部发生在 `src/util/worker_pool.ts` 的 worker 里，主线程不做几何。

一句话：**几何在 worker 里做一次，主线程每帧只做"变换 + 提交"。**

### 3.3 我们的对应改法（按实施成本排序）

**P0 · 先确认"静止确实不重绘"（10 分钟，零风险）— 已确认**
`_MvtPainter.shouldRepaint` 已按 `revision / style / camera(身份) / opacity / imageSources` 比较，相机不动不重绘。但设备上仍看到 `paint 1 次/秒 × 129ms`，追到 `_ensureRetryTimer` **每秒无条件 `setState(() => _revision++)`**（只要有瓦片在退避，`knownEmpty` 的 TTL 是 30s）。已改为"仅当确有瓦片到期才 bump"。

**P1 · 复用投影缓冲（1 天，低风险）— 部分完成**
填充网格的投影改写成写进一个跨帧复用的 `_fillScratch`，不再每顶点分配 `Vec2`+`Offset`。栅格侧的 `TileMeshBuilder.projectMesh` 仍可传 `positionBuffer`/`depthBuffer` 而调用点没传，留待后续。

**P2 · 填充改 drawVertices（收益最大）— ✅ 已落地（2026-11-26）**

实现分三层：

1. `geo_map_core/lib/src/mvt/mvt_triangulate.dart`：ear clipping 三角化 + `MvtFillMesh`。
   只处理**单环、无洞、≤400 顶点**的多边形；其余返回 `null`。
2. `_DecodedTile`：解码时一次性构建 `fillMeshes`（与 `fills` 同下标一一对应）。
3. `_MvtPainter._paintFills`：改成"每颜色一个批 + 一次 `drawVertices`"。

```dart
// 每帧：投影 → 追加到该颜色批 → 结束一次性提交
for (final argb in fillBatcher.colors) {
  final vertices = fillBatcher[argb].build();   // Vertices.raw，用视图不拷贝
  canvas.drawVertices(vertices, BlendMode.srcOver, Paint()..color = Color(argb));
  vertices.dispose();
}
```

顺带的三个关键决定：

- **`Vertices.raw` 而不是 `Vertices`**：后者收 `List<Offset>`，内部再转 `Float32List`——等于把我们刚写好的缓冲又拷一遍，正是要消掉的开销。索引被引擎转成 **Uint16**，所以一批上限 65000 顶点，超了该多边形回退 Path。
- **`isAntiAlias = false`**：`drawVertices` 逐三角形光栅化，共边的两个三角形各自半覆盖，半透明填充（本例 `fill-opacity: 0.55`）会出现**发丝状接缝**；关掉 AA 时共边覆盖精确、无缝。代价是外轮廓有锯齿，由样式里的 line 层（国界线）覆盖。**这条要在设备上看一眼再决定**，见下面的回滚开关。
- **回退边界**：带洞的多边形、有顶点落到球背的、超顶点上限的、自交的，全部回退到原来的 `Path` 路径（含 1px 描边带）。所以最坏情况是"一部分仍慢"，不会画错。
- **样式常量快路径**：`fill-color`/`fill-opacity`/`fill-outline-color` 都不随要素变化时，每帧只求值一次，不再为每个多边形建 `ExpressionContext` 并解析颜色。

**P3 · LOD：丢小要素 + 抽稀 — ✅ 已落地（2026-11-30）**

先量后做。用 `tool/mvt_lod_probe.dart` 解 3 个 z3 瓦片（最大的 23KB 那个），结果和直觉不同：

| 层 | 多边形 | 其中 <1.5px 的碎屑 | 顶点 | DP(0.4px) 后 |
|---|---|---|---|---|
| `land` | 1754 | **1712（97%）** | 1917 | 71% |
| `countries` | 490 | **377（77%）** | 2410 | 85% |
| `provinces` | 73 | 17 | 994 | 86% |

> 最终取值是 **0.5px**：0.8px 虽然能把顶点砍到 55~70%，但海岸线在低 z 下"发硬"，
> 观感收益不划算。

也就是说：**"丢小岛"才是主力**（多边形数量掉 91%），抽稀只把顶点降到 70~85%。
原因很直接——那些碎屑平均只有 1.1 个顶点/多边形，是瓦片边界或小岛的残渣，
每个却都要走一遍「match → 取色 → 投影 → 三角化/入批」。

容差扫描（最大瓦片，顶点保留比例）：

| 容差 | countries | land |
|---|---|---|
| 0.4px | 85% | 71% |
| 0.8px | **70%** | **55%** |
| 1.2px | 55% | 41% |

取 **0.8px**（MapLibre 自己的默认是 0.375px，这里两倍出头，误差仍在亚像素~1px）。
线要素受益更大：`countries` 的线点从 4032 → 2126（-47%），因为折线上有大量近似共线的点。

参数与实现：

- `mvt_simplify.dart`：`simplifyPolyline` / `simplifyRing`（闭合环先按"离起点最远的点"劈成两条折线，否则首尾弦长为 0 会把整环删光）/ `ringIsTiny` / `polylineLength`。
- `buildMvtFillBucket(layer, {simplifyTolerance, minArea})` / `buildMvtLineBucket(..., {simplifyTolerance, minLength})`：抽稀放在**细分之后**（细分是为了贴合球面，DP 只去掉偏离小于容差的点，不会抹平该有的曲率）。
- `_DecodedTile` 换算：瓦片按定义始终 256px 宽，所以 `0.8px → 0.8/256` 的 tile 空间容差**与 z 无关**；`minArea = (1.5/256)²`。
  ⚠️ overzoom（数据层低于渲染层）会把误差按 `2^k` 放大，这里按 1× 取值——放到 z>数据层时看到的本来就是放大图，可接受。

**P4 · decode 侧持久 worker（见 §4.2）— ✅ 已落地（2026-11-30）**

`geo_map/lib/src/style/mvt_decode_pool.dart`：一个常驻 isolate，串行处理
「pbf 解析 → bucket 构建 → 抽稀 → 三角化」，把结果 `MvtDecodedPayload` 一次传回。

- 原来每块瓦片 `Isolate.run` **单独 spawn**，且 bucket/抽稀/三角化还压在**主 isolate**；
  设备实测首次加载 `decode 181ms / build 775ms`。
- 现在一次 spawn、常驻复用；`_DecodedTile.fromPayload` 只做字段赋值。
- web 没有 isolate（`Isolate.spawn` 抛 `UnsupportedError`）→ 走内联；
  起不来也回退内联，功能不受影响。
- 引用计数据 `MvtVectorLayer.acquire/release`，归零杀 isolate（否则测试进程里残留常驻 isolate）。
- widget 测试跑在 fake-async 里驱动不了 isolate 回包 → `MvtDecodePool.useInline = true`；
  真实 worker 路径由 `test/mvt_decode_pool_test.dart` 用真实异步覆盖。

**请求优先级（离屏心距离）**

worker 串行处理，**进队列的顺序就是画出来的顺序**。所以：

1. `MvtVectorLayer._requestTiles` 把本帧要请求的瓦片按「瓦片坐标到相机瓦片坐标的
   平方距离」升序发出——不投影，同层瓦片在平面/球面上都与屏幕距离单调相关。
2. `MvtDecodePool` 内部维护一个按 `priority` 取最小的队列，同时只让一条在飞；
   新来的近瓦片可以在前一条完成后**插队**。祖先/回退瓦片给 `1e9`，永远垫底。
3. 顺带修掉一个并发漏洞：一批瓦片同时调 `decode` 时，`_ensureStarted` 需要
   `_starting` 单飞 guard，否则 `_toWorker` 还没赋值就会**重复 spawn** 多个 isolate。

测试：`mvt_decode_pool_test` 里用三条不同 priority 的请求断言完成顺序是
`[50, 10, 30]`——第一条即时发出，第三条插到第二条前面。

---

## 4. fetch / decode

### 4.1 sqlite：已加 pragma

`MbtilesStore.openFile` 现在对每个连接设置：

```sql
PRAGMA mmap_size = 67108864;  -- 64MB 映射，减少 read() 系统调用
PRAGMA cache_size = -8192;    -- 8MB 页缓存（默认 2MB）
```

MBTiles 是"每帧几十次按主键取一行"的模式，默认页缓存太小会导致反复读页。这是零风险改动，若 `sqlite` 行仍高，再考虑把 gzip 解压挪到 worker。

### 4.2 decode：`Isolate.run` 每次 spawn

当前 `decodeMvtTileAsync` 是 `Isolate.run(() => decodeMvtTile(bytes))`——**每个瓦片一次 spawn**，含 isolate 启动、字节拷入、结果拷回。gl-js 用的是常驻 worker 池（`util/worker_pool.ts` + `util/global_worker_pool.ts`，按 `hardwareConcurrency` 起）。

改法：起一个常驻 worker（`Isolate.spawn` + `SendPort` 协议），主 isolate 只发 `(z,x,y,bytes)`、收回 `MvtTile`。预期把 `decode` 从 28 ms 压到个位数，并顺带减少主线程 GC。

---

## 4.5 怎么定位"高缩放加载不齐 / 白画"（2026-11-30 埋点）

报表新增两处，专门回答"是不是在画看不见的东西"：

**`draw` 行**（每帧）：

```
draw   38 块      占位 2 · 4.3k 顶点
```

- `块` = 本帧进入绘制循环的瓦片数（`drawOrder.length`，已去重）；
- `占位` = 其中"祖先占位"的块数；
- `顶点` = 实际喂给网格/Path 的填充顶点总数。

判读表：

| 看到 | 说明 | 下一步 |
|---|---|---|
| `块` 明显 > `tiles ready` + margin | 选片/去重有问题（画到屏外或重复） | 查 `TileSelector.visible` 的 `verify` / `drawOrder` |
| `占位 > 0` 且**顶点数随 z 暴涨** | **祖先在整块画**：一个 z-2 祖先覆盖 16~64 块，为补 1 个洞把整块几何全画了 | 给占位加裁剪（只画缺失子矩形） |
| `占位 = 0` 但 FPS 仍低 | 不是占位问题 | 回到 `paint` / `mesh` 两行 |

**`tiles` 行尾巴**：

```
tiles  36/38  cache 160/160  0.9MB  ⚠ev 24(7可见)
```

`⚠ev 总数(可见数)` 只在出现"踢掉仍在屏幕内的瓦片"时显示。大于 0 就说明缓存
淘汰策略（FIFO，按插入顺序）在踢正在用的瓦片——表现是**反复重新取/解同一块，
`ready` 永远追不上**，很容易被误当成"加载慢"。

> 这两项最初只是**观测**。实测结果（z8、拖动）：

```
draw  62 块   占位 0 · 13.1k 顶点      ← 祖先整块画的假设被否证
tiles 44/62  cache 160/160  ⚠ev 345(2可见)
```

**占位恒为 0**，说明"祖先整块画"不是当前瓶颈；但 `cache` 恒满、累计淘汰 818 次
（20 次踢的是**仍在屏幕上**的瓦片），`decode ×1138` 而视野只有 82 块——真正的浪费
在**缓存抖动**：踢掉可见瓦片 → 下一帧重新 fetch + decode。

已改（2026-11-30）：
- 淘汰优先踢**当前不可见**的瓦片（仍按插入顺序挑最早的），只有全都可见才退让；
- `maxCachedTiles` 默认 160 → **256**（每块解码后 30~60KB，约 12MB）。

同时给 build 加了 `sel` 拆分：`build` 行现在显示 `n=65 · sel 8.2`，
`sel` = `_layerWith` 里"选片 + 回退解析"的耗时。设备实测 build 25.5ms 中
paint 4.3 + mesh 5.7，其余 ~15ms 就是这块——下一步要不要把选片挪出 build，
就看 `sel` 有没有到 8ms 以上。

## 5. 验证指标

重测时固定这三组，别混着改：

| 场景 | 看什么 | 目标 |
|---|---|---|
| 静止 | `paint` 应为 `—`（不重绘）；`jank` 接近 0 | FPS = 刷新率 |
| 拖动（30 s） | `paint` avg / `build` avg / `raster` avg；`jank` 占比 | paint < 6 ms，jank < 10% |
| 首次进入 | `sqlite`、`decode`、`tiles ready/total` 的收敛时间 | 首屏 < 1.5 s |

改一条测一条，并先按「归零」按钮清窗口——否则旧样本会污染对比。

---

## 6. 一句话总结

报表先修准（已做），再按 `paint → decode → sqlite` 的顺序压；`paint` 的根因和 `docs/perf-drag-framedrop-research.md` 说的一样——**每帧重建几何**，而 gl-js 的做法是**几何在 worker 里建一次，主线程每帧只变换与提交**。
