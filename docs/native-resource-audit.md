# native 资源审计（2026-11-30）

目标：回答「长时间自动旋转后 native heap 持续增长，泄漏在哪」。

## 结论先说

之前的埋点只覆盖 `ui.Vertices` 与 `ui.ImageShader` 两类，结论是 `v=0`、`sh=48` 恒定，
看起来"没泄漏"，但 native heap 仍在以约 1MB/s 上涨。**审计发现埋点漏掉了大半类
native 资源**，尤其是**没有 `dispose()` 的那一类**。

## SDK 里的 native 资源与释放语义

| 资源 | 有 `dispose()`？ | 释放方式 | 之前的埋点 |
|---|---|---|---|
| `ui.Vertices` | 有 | 显式 dispose | ✅ 有 |
| `ui.ImageShader` | 有 | 显式 dispose | ✅ 有 |
| `ui.Image` | 有 | 显式 dispose | ❌ 无 |
| `ui.Picture` | 有 | 显式 dispose | ❌ 无 |
| `ui.Codec` | 有 | 显式 dispose | ❌ 无 |
| `ui.Paragraph` | 有 | 显式 dispose | ❌ 无 |
| `TextPainter` | 有（内含 Paragraph） | 显式 dispose | ❌ 无 |
| **`ui.Path`** | **无** | **只能靠 GC finalizer** | ❌ 无 |
| **`ui.ColorFilter`** | **无** | **只能靠 GC finalizer** | ❌ 无 |

`ui.Path` / `ui.ColorFilter` 这类资源的 native 内存对 Dart GC 不可见 →
GC 看不到压力 → 不触发回收 → native heap 一路涨。这正是"Dart 堆稳定、native 堆斜坡"
的成因。

## 创建点清单（geo_map + globe_lab）

### `ui.Path`（GC-only，重点嫌疑）

每帧创建，量最大：

- `tile_layer.dart` — `tile_layer.clipCircle`：球体裁剪圆，每帧 1 个
- `mvt_vector_layer.dart` — `mvt.clipCircle`：MVT 图层裁剪圆，每帧 1 个
- `mvt_vector_layer.dart` — `mvt.fillPath` / `mvt.outlinePath`：面回退路径，按颜色分组
- `mvt_vector_layer.dart` — `mvt.linePath`：线回退路径
- `image_overlay.dart` — `image_overlay.clipCircle`：影像叠加裁剪圆
- `image_overlay.dart` — `image_overlay.colorFilter`（ColorFilter）：调色矩阵
- `globe_vector_layer.dart` — `globe.clipCircle` / `globe.polygon.*` /
  `globe.polyline` / `globe.polygonPaths.*` / `globe.dashed.*`
- `style_vector_layer.dart` — `style.dashedStroke` / `style.fillPath` / `style.strokePath`

### `ui.Vertices`（有 dispose）

- `tile_geometry.dart` — `tile_geometry.drawTile` / `tile_geometry.drawCap`
- `image_overlay.dart` — `image_overlay.paint`
- `mvt_vector_layer.dart` — `mvt.fillMesh` / `mvt.lineMesh`

### `ui.ImageShader`（有 dispose）

- `tile_engine.dart` — `tile_engine.decode`（每张瓦片解码后建一个，随缓存常驻）
- `image_overlay.dart` — `image_overlay.paint`（每帧建，帧末释放）

### `ui.Image`（有 dispose）

- `tile_engine.dart` — `tile_engine.decode`
- `sprite_atlas.dart` — `sprite.decode`
- `debug_tiles_source.dart` — `debug.numberSheet` / `debug.cropPng` / `debug.labeledPng`

### `ui.Codec` / `ui.Picture`（有 dispose）

- `tile_engine.dart` / `sprite_atlas.dart` / `debug_tiles_source.dart`

### `TextPainter`（有 dispose）

- `symbol_painter.dart` — `symbol.label` / `symbol.halo`（LRU 600，淘汰时 dispose）
- `globe_vector_layer.dart` — `globe.label`（上限 256，清空时 dispose）

## 审计中发现的实际缺陷

1. **`globe_vector_layer._textCache` 的 dispose 位置正确**（超过 256 时逐个 dispose）——
   这一点之前已经修过，没问题。
2. **`symbol_painter._LabelCache`** 同理，LRU 淘汰时 dispose，没问题。
3. **`debug_tiles_source._sheets`** 在 `dispose()` 里释放，没问题。
4. **`sprite_atlas`** 的 `dispose()` 存在，但调用方需要检查是否真的调用。
5. **`ui.Path` / `ui.ColorFilter` 无 dispose 路径** —— 这是本轮新确认的盲区。

## 定位工具：ResourceLedger

`geo_map/lib/src/diagnostics/resource_ledger.dart`，按「资源类型 + 创建点」记账：

- 有 `dispose()` 的资源：`live = created - released`，涨 = 漏了 dispose。
- 没有 `dispose()` 的资源：挂 [Finalizer] 观测真实 GC 回收，
  `live = created - gcCollected`，涨 = native 内存确实没还回去。

报告按 live 净增长排序，直接点名是哪个创建点在漏。

### 用法

```dart
// 记账：创建点要能唯一定位
ResourceLedger.created(ResourceKind.path, 'mvt.fillPath', path);
// 有 dispose 的资源，释放时记账
ResourceLedger.released(ResourceKind.vertices, 'mvt.fillMesh');
```

设备上：

- 配置项「native 资源账本 → 打印账本」：把完整明细打进 hilog（`[res]` 前缀）。
- `[mem]` 日志每 5 秒附带一行 `[res] ... GROWING: ...`，只打有增长的行。
- 「重置统计 → 归零」同时清空 PerfMetrics 与 ResourceLedger。


---

## 结论（2026-12-01 补）：不是 native 泄漏，是**引擎重复 mmap 字体文件**

### 账本给出的结论

新装的带账本版本跑下来，**所有 native 资源都完全平衡**：

```
Vertices  tile_geometry.drawCap   live=0  created=21479  released=21479
Vertices  tile_geometry.drawTile  live=0  created=2247   released=2247
Vertices  mvt.fillMesh            live=0  created=268    released=268
Image     tile_engine.decode      live=0  created=48     released=48
Codec     tile_engine.decode      live=0  created=48     released=48
Path      mvt.linePath            live=20 created=1180  gc=1160
Path      tile_layer.clipCircle   live=5  created=283   gc=278
```

GC-only 的 `Path` 也跟得上（`live` 只有 5~20）——**geo_map 的 native 资源分配是干净的，
上一轮"`Path` 是嫌疑"的推测被数据否定了**。

### 真正的元凶：`.ttf` 重复映射

按 `/proc/<pid>/status` 分项测量（自动旋转中）：

| 时刻 | 匿名页 RssAnon | 文件页 RssFile | `.ttf` 共享干净页 |
|---|---:|---:|---:|
| 11:08:56 | 1463MB | 17269MB | 19114MB |
| 11:12:01 | 1621MB | 19938MB | 19782MB |

**涨的是文件页，匿名页只涨 158MB。**

决定性证据 —— 同一个进程，`.ttf` 驻留页是**全设备 `.ttf` 总量的 2000 倍**：

```
hidumper --mem <本进程>:   .ttf  Shared Clean = 23668024 kB  (22.6GB)
hidumper --mem （全设备）:  .ttf  合计只有      11269 kB  (11MB)
```

`/system/fonts` 目录总共才 497MB，而本进程映射了 22.6GB —— 映射在**无限重复**。
`VmSize` 一度涨到 **112GB**。

### 因果链（已用开关实验闭环）

1. HUD 的相机行每 250ms 变一次 → 每 250ms 重新排版
2. 该行用 `fontFamily: 'monospace'`，但**含中文**→ 触发字体回退
3. 引擎去找 CJK 字体（`NotoSerifCJK-Regular.ttc` 单个 26MB）并**重新 mmap**
4. 设备只有 12GB 物理内存，映射页换入速度 ~10MB/s
5. 累积到极限 → 进程被系统清理（rss 显示 5 万 MB）

实验证据：

| 操作 | `.ttf` 驻留页 |
|---|---|
| 旋转中 | 22.6GB → 24.8GB，持续增长 |
| 关掉自动旋转 | **24821MB 保持不变**（完全停止增长） |
| 重新开旋转 | 立刻恢复增长 |

### 修复

1. **HUD 相机行改为纯 ASCII**（`globe` / `flat` 代替 `3D 球面（正交）`）。
2. **性能报表全部运行时文案改 ASCII**（`ph=1` / `x57 main` / `win 1.0s` 等），
   并加测试护栏：报表里不允许出现中文运行时文案。
3. `PolarCapBuilder.buildSpanCached`：极冠 mesh 每帧重建（实测 1754 次/秒，
   是 `drawTile` 的 9.5 倍）改为 LRU 缓存，键为 5 个几何参数。
4. 新增 `memory_probe.dart`：读 `/proc/self/status` 把内存拆成 anon/file，
   日志直接输出 `anon=…MB file=…MB`，**一眼区分真占用与文件页换入**。

### 给后续的判据

- `anon` 涨 → 真占用，才可能是泄漏
- `file` 涨 → mmap 的文件页（字体/数据库），内核可随时回收，不是泄漏
- 中文 + `fontFamily: 'monospace'` = 字体回退 = 重复 mmap，**在频繁变化的
  文本上一律避开**；需要中文就单独用不变化的静态行。
