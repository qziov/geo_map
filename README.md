# geo_map

A self-contained 2D/3D Flutter map engine — **zero flutter_map dependency**.

- **2D**：Web Mercator 平面（仿射瓦片）
- **3D**：正交球面（globe），含极帽填充、地平线剔除、父级瓦片回退
- **一键切换**：`GeoMapOptions(useGlobe: false)`，center/zoom 连续，
  且 2D/3D **共用同一份瓦片缓存**（切换零成本）
- **可插拔投影**：所有渲染通过 `MapProjectionDelegate` 接口，新增投影只需一个类
- **MBTiles 离线底图**：WAL 自愈、真实层级探测（不信任 metadata）
- **over/under-zoom**：数据层级不足时自动钳制到最近有瓦层级并缩放绘制
  （MapLibre overscale 语义），缺失瓦片自动回退父级（UV 子矩形）
- **404 不拉黑**：失败分级 + 退避重试，缺瓦只会变模糊，不会变黑
- **矢量瓦片（MVT）**：fill / line / 虚线 / 数据驱动着色 / 世界副本，球面沿剪影封口
- **平面无限滚动**：2D 水平方向可无限平移（相机经度 wrap，不 clamp 到 ±180），
  栅格/矢量按世界副本重复，接缝无缝（等价 MapLibre `worldCopyJump`）
- **GeoJSON 日界线安全**：跨 ±180° 的多边形填充走“解缠连续 x + 世界副本 + 绕向归一化”，
  不再横跨整屏（等价 MapLibre `getVisibleUnwrappedCoordinates`）
- **样式驱动（M1）**：`StyleSpec` + 表达式求值器（含 `["zoom"]` 过滤、算术语义），
  `fill-outline-color` 等按 MapLibre 默认值对齐
- **标注（M3）**：`text-field` / `icon-image`（sprite 图集）/ halo / 25px 碰撞避让，
  语义照 `CollisionIndex` 移植（含 `allow-overlap`、`ignore-placement`、图标与文字成对）
- **要素查询**：`GeoFeatureRegistry` 注册要素 → `queryFeatures` 一次查出全部命中
  （点按屏幕半径、面按地理空间），对标 MapLibre `queryRenderedFeatures`；
  跨 ±180° / 球面遮挡 / 缩放都已处理

## 包结构

| 包 | 内容 |
| --- | --- |
| `packages/geo_map` | Flutter 壳：`GeoMap` widget、统一渲染栈、手势、MBTiles 源、vendored camera |
| `packages/geo_map_core` | 纯 Dart 核心：投影/相机/网格/选片/极帽/请求计划/回退/URL + MVT 解码与分桶 + style spec/表达式/过滤器 + 符号分桶与碰撞放置 + sprite 索引 + 反子午线工具 + **要素命中判定与查询规划**。**460 项测试**，无 `dart:ui` |

`packages/geo_map_core` 里的投影、网格与选片是**唯一的真相源**：2D 与 3D
共用同一条 `TileDraw` 管线，只有"像素落在哪里"由几何后端决定
（`SphericalGeometry` / `AffineGeometry`）—— 一个模式的修复不可能让另一个模式
继续坏着。

`lib/src/vendor/flutter_map_camera/` 内含从 flutter_map（12 补丁 fork）提取的
`MapCamera` + 投影委托层 —— 冻结快照，**零上游依赖**（flutter_map/proj4dart 均
不出现在依赖中）。BSD-3-Clause，上游版权声明保留。

## Quick start

```dart
import 'package:geo_map/geo_map.dart';

final source = await MbtilesTileSource.open(
  id: 'base',
  assetPath: 'assets/tiles/base.mbtiles',
);

GeoMap(
  options: const GeoMapOptions(
    initialCenter: LatLng(30, 105),
    initialZoom: 4.2,
    minZoom: 2,
    maxZoom: 8,
    useGlobe: true,          // false = 2D 平面
  ),
  source: source,
  onTap: (latLng) => debugPrint('$latLng'),
  children: [
    GlobeVectorLayer(lines: buildGraticule()),   // 经纬网
    GlobeVectorLayer(lines: buildTissot()),      // 投影变形指示圈
  ],
)
```

依赖：只有用到 `MbtilesTileSource` 时才需要 `sqlite3_flutter_libs`（原生 SQLite）+
`path_provider`。HTTP 传输是条件实现（io 走 `HttpClient`，web 走 XHR），
所以 `package:geo_map/geo_map.dart` 在浏览器里可直接 import；MBTiles 在 web 上
是 stub，调用即抛 `UnsupportedError`。

完整可运行示例见 [`example/`](example/)：
- `lib/main.dart` —— **web 可运行**的画廊（MVT 矢量 / 样式图层 / 球面叠加 / 投影切换）；
- `lib/native/mbtiles_demo.dart` —— 仅 native 的 MBTiles 离线底图。

## 文档

- [ARCHITECTURE.md](docs/ARCHITECTURE.md) — 分层与数据流
- [MAPLIBRE_ALIGNMENT.md](docs/MAPLIBRE_ALIGNMENT.md) — 与 MapLibre 的接口对齐表与演进路线
- [geo_map_api.md](docs/geo_map_api.md) — 中文 API 手册（用法、图层、样式、要素查询）
- [MAP_HANDLE_GUIDE.md](docs/MAP_HANDLE_GUIDE.md) — **MapHandle 主线**用法指南（业务层只持一个 `MapHandle`，相机/样式/要素/查询/弹窗/事件/2D-3D 全从它进出）
- API 文档（中文入口）：[qziov.github.io/geo_map](https://qziov.github.io/geo_map/)（CI 自动发布，见 `.github/workflows/docs.yml`；API 参考正文与界面为英文）

## 路线图

- [x] 3D globe + 2D mercator + 一键切换
- [x] MBTiles 离线 + over/under-zoom + 父级回退
- [x] Web 可编译（HTTP 传输条件实现；MBTiles 走 stub）
- [x] M1: style spec JSON + 表达式求值器（参照 maplibre-gl-js）
- [x] M2: 矢量瓦片 MVT + fill/line bucket（参照 maplibre-native）
- [x] M2: fill-outline-color / fill-antialias（默认描边取 fill-color，与 MapLibre 一致）
- [x] M3: symbol 分桶 + 碰撞避让 + 文字/图标绘制（25px 网格，照 `CollisionIndex` 移植）
- [x] M3: `icon-image` + sprite 图集（`<sprite>.json` + `.png`）
- [x] M3: `symbol-placement: line`（沿线标注）、`text-anchor`/`text-offset`、图标 SDF 染色、跨 tile 去重
- [x] 平面无限滚动（经度 wrap + 世界副本）
- [x] GeoJSON 跨 ±180° 填充（解缠连续 x + 世界副本 + 绕向归一化）
- [x] 要素查询 API（`GeoFeatureRegistry`：注册 + 查询，对标 `queryRenderedFeatures`）
- [ ] 要素查询后续：选中高亮 / `feature-state` / MVT 瓦片要素查询 / 线要素查询
- [ ] draw plan 抽取（GPU 后端前置）
- [ ] 三端（Android/iOS/鸿蒙）打包验证

## Development

```bash
cd packages/geo_map_core && dart pub get && dart analyze && dart test
cd packages/geo_map      && flutter pub get && flutter analyze lib

# 示例：web 构建同时是“整包能不能在浏览器里编译”的验收
cd example && flutter pub get && flutter build web --release
```

## License

BSD-3-Clause（含 flutter_map 派生代码声明，见 [LICENSE](LICENSE)）。
