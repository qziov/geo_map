# MapHandle 主线 · API 指南

> 面向 Dart / Flutter 开发者。以 **`MapHandle`** 为唯一主线讲解 geo_map 的用法。
> 一句话:**业务层只 import、持有、`dispose` 一个 `MapHandle`**,相机 / 样式 / 要素 /
> 查询 / 弹窗 / 区域 / 事件 / 2D-3D 全部从它进出。
>
> 方法命名对标 **MapLibre GL JS** 的 `map.*` / `map.style.*`,如果你用过 Mapbox/MapLibre
> Web SDK,这套心智可以直接迁移。
>
> 本指南与 [`geo_map_api.md`](./geo_map_api.md) 并存:后者是**全量 API 手册**(按子系统分章,
> 含符号属性速查、投影真相、踩坑);**本文只讲「怎么用 MapHandle 这一条主线」**,示例更聚焦、
> 更短。两者能力完全等价——`MapHandle` 只是把各子系统的公开 API 收进一个门面。

---

## 目录

- [1. 为什么是 MapHandle](#1-为什么是-maphandle)
- [2. 能力总览](#2-能力总览)
- [3. 快速开始](#3-快速开始)
- [4. 生命周期](#4-生命周期)
- [5. 相机与 2D / 3D](#5-相机与-2d--3d)
- [6. 语义化事件](#6-语义化事件)
- [7. 样式（map.style.*）](#7-样式mapstyle)
- [8. 要素数据（两种 source 别混）](#8-要素数据两种-source-别混)
- [9. 要素状态（feature state）](#9-要素状态feature-state)
- [10. 查询](#10-查询)
- [11. 弹窗](#11-弹窗)
- [12. 区域过滤](#12-区域过滤)
- [13. 从分散式 controller 迁移到 MapHandle](#13-从分散式-controller-迁移到-maphandle)
- [14. 边界：哪些能力不在 MapHandle 里](#14-边界哪些能力不在-maphandle-里)
- [15. 端到端完整示例](#15-端到端完整示例)
- [16. 参考](#16-参考)

---

## 1. 为什么是 MapHandle

`GeoStyleController`、`GeoMapController`、`GeoFeatureRegistry`、`GeoPopupController`、
`RegionController` 五个对象各自成立、各自 `dispose`——这没问题,但**业务层要同时持有 5 个
对象、分别 import、分别释放**,容易漏 dispose、容易把对象传给错误的层。

`MapHandle`（源码 `packages/geo_map/lib/src/widget/map_handle.dart`）把这五者收进**一个对象**:

```
        ┌─────────────────────────────────────────────┐
        │                  MapHandle                   │
        │  （业务层唯一的对话对象，对标 MapLibre map）  │
        └─────────────────────────────────────────────┘
              │      │      │       │       │
        ┌─────┘      │      │       │       └──────┐
        ▼            ▼      ▼       ▼              ▼
    camera       style  features  popups        regions
    GeoMap-      Geo-    Geo-     Geo-          Region-
    Controller   Style   Feature  Popup         Controller
                 Control- Registry Controller   (可选)
                 ler
```

- **相机** → `map.setCenter / flyTo / easeTo / fitBounds / setGlobe`
- **样式** → `map.style.*`（`GeoStyleController` 原样暴露）
- **要素数据** → `map.source(id).setData / map.setData / updateData`
- **查询** → `map.queryRenderedFeatures(at)`
- **弹窗** → `map.onTap(sourceId, binding)`
- **事件** → `map.on(MapEventType.zoomEnd, …)`
- **区域** → 构造时传入，查询/绘制自动过滤

> **纯增量、零破坏**：`MapHandle` 只转发已有 controller 的能力,没有改任何子系统的签名。
> 旧代码继续用分散式 controller 照常运行（`app_client` 当前即此模式）；新代码建议直接走
> `MapHandle`。

---

## 2. 能力总览

| 类别 | `MapHandle` 方法 | 透传到 | 对标 MapLibre |
| --- | --- | --- | --- |
| **相机** | `jumpTo` / `setCenter` / `setZoom` | `camera` | `map.jumpTo` / `setCenter` / `setZoom` |
| **相机动画** | `easeTo` / `flyTo` / `fitBounds` | `camera` | `map.easeTo` / `flyTo` / `fitBounds` |
| **2D/3D** | `setGlobe(bool)` / `isGlobe` | `camera` | —（geo_map 专有） |
| **语义事件** | `on(type, handler)` / `once(…)` → 取消闭包 | `camera` | `map.on('zoomstart'\|'zoomend'\|…)` |
| **样式源定义** | `addSource` / `removeSource` | `style` | `map.addSource` / `removeSource` |
| **图层 / 属性** | `map.style.addLayer` / `moveLayer` / `setPaintProperty` / `setVisibility` / `setFilter` / … | `style` | `map.addLayer` / `setPaintProperty` / … |
| **要素数据** | `source(id)` / `setData` / `updateData` / `getData` / `removeFeatureSource` | `features` | `map.getSource(id).setData` |
| **要素状态** | `setFeatureState` / `getFeatureState` / `removeFeatureState` | `features` | `map.setFeatureState` |
| **查询** | `queryRenderedFeatures(at, …)` | `features` | `map.queryRenderedFeatures` |
| **弹窗** | `onTap(sourceId, binding)` / `offTap(sourceId)` | `popups` | `map.on('click', layerId, …)` |
| **区域过滤** | 构造时 `regions:` + `map.features.attachRegionController`（自动） | `regions` | —（geo_map 专有） |
| **生命周期** | `dispose()`（只释放内部 animator） | — | — |

> 完整字段与方法的逐行注释见源码 `map_handle.dart`;各子系统的全量 API 见
> [`geo_map_api.md`](./geo_map_api.md)。

---

## 3. 快速开始

最小组合:**一个 `MapHandle` + 一张 `GeoMap` + 一个 MVT 矢量层**。

用 **`MapHandle.create`**——它内部替你 new 好 `camera` / `style` / `features`,
你只拿到一个对象,`dispose()` 一次全释放(对比 §4 的两套生命周期):

```dart
import 'package:flutter/material.dart';
import 'package:geo_map/geo_map.dart';
import 'package:latlong2/latlong.dart';

class MyMapPage extends StatefulWidget {
  const MyMapPage({super.key});
  @override
  State<MyMapPage> createState() => _MyMapPageState();
}

class _MyMapPageState extends State<MyMapPage> {
  // ── 主线:一个 MapHandle.create,controller 由门面内部创建并释放 ─────
  late final MapHandle _map = MapHandle.create(
    useGlobe: true,
    initialCenter: const LatLng(35, 105),
    initialZoom: 3,
    minZoom: 1,
    maxZoom: 8,
    style: StyleSpec.parse(_styleJson),
    // popups: GeoPopupController(hostGeoPopup),  // 需要点击弹窗才传
  );

  late GlobeRasterSource _source =
      throw UnimplementedError(); // 栅格底图源（见 geo_map_api.md §3）

  static const Map<String, Object?> _styleJson = {
    'version': 8,
    'sources': {'world': {'type': 'vector'}},
    'layers': [
      {'id': 'land', 'type': 'fill', 'source': 'world', 'source-layer': 'land',
        'paint': {'fill-color': '#15324a'}},
      {'id': 'countries', 'type': 'line', 'source': 'world', 'source-layer': 'countries',
        'paint': {'line-color': '#ffea00', 'line-width': 1}},
    ],
  };

  @override
  void dispose() {
    _map.dispose();   // 门面自管:create 创建的就由门面一次性释放
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 推荐:GeoMap 只「指向」handle + 给渲染管线一个 source。
    // 相机/样式/2D-3D 全从 handle 读,options 可整体省略(全字段有默认值)。
    return GeoMap(
      handle: _map,
      source: _source,
      // options: const GeoMapOptions(showFps: true), // 仅需外观/调试项时才写
      children: [
        MvtVectorLayer(source: _source, controller: _map.style), // 受控矢量层
      ],
    );
  }
}
```

### 两个的关系：大脑 与 显示器

`MapHandle`（`_map`）和 `GeoMap` 不是二选一，是**协作**：

- **`MapHandle` = 大脑 / 状态**。它 new 出 `camera`（相机）+ `style`（样式）+
  `features`（要素）。业务逻辑 `_map.flyTo` / `_map.style.setXxx` / `_map.setData` 全跟它说话。
- **`GeoMap` = 显示器 / 宿主 widget**。负责把瓦片渲染出来、挂手势、摆放 children。它**不拥有
  状态**，只是把大脑接上去画。

一张图永远两者一起用，推荐用 **`handle:`** 把大脑直接指过去：

```dart
GeoMap(
  handle: _map,                 // ← 相机 + 2D/3D 都从 handle 读
  source: _source,              // ← 渲染管线输入(栅格源),必填
  children: [ MvtVectorLayer(source: _source, controller: _map.style) ],
)
```

> 不传 `handle` 也能用（旧写法）：`GeoMap(options: …, source: …, controller: _map.camera, …)`。
> `handle` 是更薄的入口，下面讲它为什么。

#### 配置写在哪（handle 模式 vs 旧模式）

**`handle:` 模式（推荐）**——大脑是唯一事实来源，`options` 可整体省略：

| 配置 | 写在哪 | 说明 |
| --- | --- | --- |
| `initialCenter` / `initialZoom` / `minZoom` / `maxZoom` | **只写 `MapHandle.create`** | 传了 `handle` 后 `options` 里这些被忽略 |
| `useGlobe`（2D/3D） | **只写 `MapHandle.create`**（`_map.setGlobe` 切换） | `GeoMap` 直接读 `handle.camera.isGlobe` 决定球面/平面渲染，**不再双写** |
| `source`（栅格） | **必填在 `GeoMap`** | 渲染引擎输入，不进 handle |
| `background` / `showFps` / `showPerfReport` / `interactionOverzoomBias` | **`GeoMap.options`**（可选） | 纯显示器项，全字段有默认值，多数场景不用写 |

**`controller:` 旧模式**（不传 handle）——`options.useGlobe` 才真正驱动渲染，需与相机 delegate 保持一致（见下方"瑕疵"）。

#### 为什么 handle 模式更干净

`GeoMap` 源码：

```dart
// handle 模式下,2D/3D 唯一来源是相机本身:
bool get _effectiveGlobe =>
    widget.handle != null ? widget.handle!.camera.isGlobe : widget.options.useGlobe;
```

- **旧模式（传 `controller:` 不传 `handle:`）**：`options.useGlobe` 驱动渲染、相机的
  delegate 是另一回事，靠 `didUpdateWidget` 里 `setMode` 同步 → `useGlobe` 要写两遍且必须一致
  （这是历史遗留的小瑕疵）。
- **handle 模式**：`TileLayer` 的渲染模式直接读 `handle.camera.isGlobe`，`setMode` 的
  `notifyListeners` 已触发重建 → **2D/3D 只有一个真源**（`_map.setGlobe()`），瑕疵消失。

要点:

- **`create` 内部 new 了 `camera` / `style` / `features`**，所以 `_map` 是唯一要持有的对象，
  `dispose()` 只写一行。`GeoMap` 用 `handle: _map` 直接指向它，`MvtVectorLayer` 的
  `controller:` 传 `_map.style`——门面没复制状态，只是统一入口。
- 业务逻辑里写 `_map.setCenter(…)`、`_map.style.setPaintProperty(…)`、`_map.source(…).setData(…)`
  时，**不需要再单独 import 那几个 controller 类**。

---

## 4. 生命周期

`MapHandle` 有两种构造,**释放责任不同**——这是"controller 从哪来"的关键:

| 构造 | controller 从哪来 | `dispose()` 释放什么 | 适用 |
| --- | --- | --- | --- |
| `MapHandle.create(…)` | **门面内部 new**(camera/style/features) | 相机动画器 + 全部自建的 controller,**一次全清** | 独立页 / 示例,controller 只服务这一张图 |
| `MapHandle(camera: …, style: …, features: …)` | **宿主 new 后传入** | 只释放相机动画器;**controller 由宿主释放** | controller 被多 widget 复用 / provider 持有 |

### 4.1 推荐:`create`——门面自管自释放

```dart
final _map = MapHandle.create(
  useGlobe: true,
  initialCenter: const LatLng(35, 105),
  initialZoom: 3,
  style: StyleSpec.parse(_styleJson),
  // popups: GeoPopupController(hostGeoPopup),  // 可选
);

@override
void dispose() {
  _offZoomEnd?.call(); // 1) 先取消事件订阅
  _map.dispose();      // 2) 门面自管:create 创建的全由它释放
  super.dispose();
}
```

> **唯一例外是 `popups`**:`GeoPopupController` 要包一个宿主共享的
> `GeoMapPopupController`(通常由 provider 持有),`create` 无法凭空 new,所以它只能
> 由宿主传入。传了的话 `create` 会接管并释放它;不传(默认 `null`)则无。
> `regions` 同理——宿主传入,门面不代管。

### 4.2 进阶:主构造——宿主传入、各自释放

```dart
// controller 由宿主创建(例如跨 widget 复用 / provider 提供)
final _map = MapHandle(
  camera: myCamera,      // 宿主 new
  style: myStyle,
  features: myFeatures,
);

@override
void dispose() {
  _offZoomEnd?.call();
  _map.dispose();          // 只释放门面自持的相机动画器
  myCamera.dispose();      // controller 宿主自己释放
  myFeatures.dispose();
  super.dispose();
}
```

> **为什么主构造下 `_map.dispose()` 不等于「全释放」**:`MapHandle` 只额外 new 了一个
> `CameraAnimator`(相机缓动),`dispose()` 释放的是它。`camera` / `features` 是宿主传入的
> 对象,门面只持引用、不代管,所以宿主必须显式释放——这和 `GeoMapPopupController` 由宿主持有
> 的既有约定一致。**拿不准就用 `create`,把释放责任收拢到一处。**

---

## 5. 相机与 2D / 3D

### 5.1 立即定位

```dart
_map.jumpTo(center: const LatLng(30.58, 114.30), zoom: 8);   // 一步到位
_map.setCenter(const LatLng(35, 139));                       // 只改中心
_map.setZoom(5);                                             // 只改缩放
```

`jumpTo` 会先 `cancel()` 掉正在进行的缓动动画,再立即跳。

### 5.2 平滑动画（带 easing）

三个动画方法都返回 `Future<void>`,**动画结束或被更新的相机命令取代时完成**,可安全 `await`:

```dart
// easeTo:普通缓动,省略的字段保持当前值
await _map.easeTo(center: const LatLng(31, 121), zoom: 6);

// flyTo:长途飞行,中途自动"拉远再推进"(arch)
await _map.flyTo(center: const LatLng(51.5, -0.1), zoom: 7);

// fitBounds:把一组经纬度框进视口
await _map.fitBounds(bounds, padding: const EdgeInsets.all(40), maxZoom: 8);
```

> `bearing` / `pitch` / `padding`（easeTo/flyTo 上的）是**保留参数**——本引擎这一批只动画
> center/zoom,bearing/pitch 暂不生效;`fitBounds` 的 `EdgeInsets padding` 是**视口内边距**,
> 会真正生效。

### 5.3 2D 平面 / 3D 球面切换

`useGlobe` 的切换在 **handle 模式下只有一个真源**——`_map.setGlobe`(center/zoom 切换时连续,delegate 重建但相机状态保留):

```dart
_map.setGlobe(true);    // 3D 球面
_map.setGlobe(false);   // 2D 平面
final is3d = _map.isGlobe;
```

`GeoMap(handle: _map, …)` 的 `TileLayer` 直接读 `handle.camera.isGlobe` 决定球面/平面
渲染,`setMode` 的 `notifyListeners` 已触发重建——**不用再往 options 里写 `useGlobe`**。

**带 UI 开关(按钮)时**:用一个 State 字段驱动,点击调 `setGlobe`:

```dart
bool _globe = true;
// 按钮:
FilledButton(
  onPressed: () => setState(() {
    _globe = !_globe;
    _map.setGlobe(_globe);   // 唯一真源;GeoMap 自动跟随
  }),
  child: Text(_globe ? '3D 球面' : '2D 平面'),
)
```

**多 View、Provider 管理的状态化 App**(如 `app_client`):若 2D/3D 状态本身由 provider
持有,仍走 provider 驱动,避免 UI 与控制器脱节(见 [`geo_map_api.md` §0「2D/3D 的真相」](./geo_map_api.md#0-这是什么))。此时用**旧模式** `GeoMap(options: …, controller: _map.camera)`——`options.useGlobe` 由 provider 值驱动,`didUpdateWidget` 自动 `setMode`。

> 自动旋转是球面相机能力,在 `camera` 上:`_map.camera.startAutoRotate(speed: 6)` /
> `stopAutoRotate()` / `setAutoRotateSpeed(12)`,仅 3D 生效。

---

## 6. 语义化事件

`GeoMapController` 的 `notifyListeners()` 是无差分的泛通知(只驱动 `ListenableBuilder` 重建);
**语义化事件总线**在之上加一层,给业务做「缩放级到 X 才显示某图层」这类监听。

`MapHandle` 透传 `camera` 的事件总线,订阅返回**取消闭包**(比 MapLibre 的 `off(type, handler)`
更不易错——闭包自己记住 handler,不用宿主另存一份):

```dart
// MapEventType:moveStart / move / moveEnd / zoomStart / zoom / zoomEnd / click
void Function()? _off;

void initState() {
  _off = _map.on(MapEventType.zoomEnd, (MapEvent e) {
    // e.zoom / e.center / e.previousZoom …
    print('zoomEnd → ${e.zoom.toStringAsFixed(2)}');
  });
}

void dispose() {
  _off?.call();   // 取消订阅
}
```

事件族:

- **move 族**:`moveStart` → `move`* → `moveEnd`(中心变化)
- **zoom 族**:`zoomStart` → `zoom`* → `zoomEnd`(缩放变化)
- **click**:点击命中,带屏幕坐标 `e.point` 与经纬度 `e.lngLat`

> `start`/`end` 只在真实用户手势的事务边界发;程序调用 `setCenter`/`flyTo` 会产生
> `move`/`zoom`,但**不会**产生 `start`/`end`——与 MapLibre 一致(程序设置相机不产生手势
> 生命周期)。

`once(…)` 是只触发一次的变体,闭包在第一次派发后自动移除。

---

## 7. 样式（map.style.*）

`map.style` 就是那个 `GeoStyleController`,**原样暴露**,所有样式操作走它。静态声明用
`StyleSpec.parse(...)`,运行时改写用下面这些方法(交互式图例/筛选场景):

```dart
final style = _map.style;

// 图层增删与排序
style.addLayer(StyleLayer.parse({…}), before: 'countries');  // before 对标 MapLibre beforeId
style.removeLayer('old-layer');
style.moveLayer('nine-dash', before: null);                  // null = 置顶

// 改 paint / layout 属性
style.setPaintProperty('land', 'fill-color', '#123f33');
style.setLayoutProperty('land', 'visibility', 'none');

// 显隐 / 过滤 / 缩放范围
style.setVisibility('countries', 'visible');
style.setFilter('airways', ['>', ['get', 'class'], 100]);
style.setLayerZoomRange('provinces', 3, 8);
```

样式源定义(注意:这是 **`style.sources` 里的 `{'type':…}` 声明**,不是要素数据):

```dart
style.addSource('world', {'type': 'vector'});
style.removeSource('world');
```

> 完整的 paint / layout 属性、symbol 符号与标注属性速查见
> [`geo_map_api.md` §7](./geo_map_api.md#7-样式系统)。

---

## 8. 要素数据（两种 source 别混）

⚠️ 这是 MapLibre 最容易踩的坑,门面用**命名**替你分清:

| | 管什么 | 门面方法 |
| --- | --- | --- |
| **样式源定义** | `style.sources` 里的 `{'type': 'vector'\|'geojson'}` 声明 | `addSource` / `removeSource` |
| **要素数据** | 实际要绘制/查询的 GeoJSON feature 集合 | `source(id).setData` / `setData` / `updateData` |

删除**要素数据**用 `removeFeatureSource`(因为 `removeSource` 这个名字已被样式源占用)。

### 8.1 写入要素数据

```dart
// 方式 A:命令式(顶层方法)
_map.setData('poi', [
  const GeoJsonFeature(
    id: 'wuh',
    properties: {'name': '武汉天河机场'},
    geometry: PointGeometry(LatLng(30.58, 114.30)),
  ),
], layerId: 'poi', pointRadiusPx: 12);

// 方式 B:句柄式(get-or-create,更接近 MapLibre source.setData)
final src = _map.source('poi');          // 首次调用即创建
src.setData([…]);
src.updateData(const GeoSourceDiff(add: […], remove: ['wuh']));
final data = src.getData();
final empty = src.isEmpty;
```

`setData` 同步、且**未知 id 会自动创建**——没有单独的"add feature source"步骤。
`updateData` 按 feature id 增量更新,返回 `false` 表示无变化(宿主可回退到 `setData`)。

### 8.2 与渲染层的衔接

`GeoFeatureRegistry` 是 `ChangeNotifier`——**把 `registry:` 传给 `StyleVectorLayer`**,
它会在数据或 feature state 变化时自动重建:

```dart
StyleVectorLayer(
  registry: _map.features,     // 注册制,数据驱动
  style: _map.style,
)
```

---

## 9. 要素状态（feature state）

对标 MapLibre `setFeatureState`:**不改 feature 本体、只改一份旁挂状态**(如"这个机场当前
选中高亮"),数据与状态解耦,改状态不必重建 feature 列表。

```dart
_map.setFeatureState(
  sourceId: 'poi', featureId: 'wuh', state: {'highlighted': true},
);
final state = _map.getFeatureState(sourceId: 'poi', featureId: 'wuh');
_map.removeFeatureState(sourceId: 'poi', featureId: 'wuh', key: 'highlighted');
```

句柄式等价写法:`_map.source('poi').setFeatureState('wuh', {'highlighted': true})`。

---

## 10. 查询

「点中了什么」(事件触发的命中判定)走 `queryRenderedFeatures`:

```dart
final hits = _map.queryRenderedFeatures(
  LatLng(30.58, 114.30),       // 屏幕点投影到的经纬度
  pointRadiusPx: 20,           // 点要素命中半径
  sourceIds: {'poi'},          // 只查某些源
  geometries: {GeoGeometryKind.point},  // 只查某些几何类型
  limit: 1,                    // 排序后截断
);
for (final hit in hits) {
  print('${hit.sourceId} → ${hit.feature.id} (${hit.distancePx}px)');
}
```

命中策略按几何类型自动分派:**点要素在屏幕空间**(半径内),**面要素在地理空间**(点在多边形
内)。完整规则见 [`geo_map_api.md` §5](./geo_map_api.md#5-要素查询queryrenderedfeatures)。

---

## 11. 弹窗

对标 MapLibre `map.on('click', layerId, handler)`:**把一张卡片绑到某个 source**,命中该
source 时自动弹出。

```dart
_map.onTap('poi', const GeoPopupBinding(
  cardSize: Size(240, 140),                 // 卡片逻辑最大尺寸(布局用)
  priority: 1,                              // 多源同时命中时的仲裁优先级
  anchor: PopupAnchor.bottom,               // 九宫格锚点
  builder: (context, hit) {
    // hit.feature.id → 映射回业务对象
    return _PoiCard(featureId: hit.feature.id!);
  },
));
_map.offTap('poi');   // 解绑
```

弹窗渲染由宿主的 `GeoMapPopupHost` 承载(三层结构:状态 / 定位 / 绑定),见
[`geo_map_api.md` §10](./geo_map_api.md#10-浮层--弹窗popup)。`GeoPopupController` 是可选
门面字段,传了 `map.onTap` 才生效。

---

## 12. 区域过滤

`RegionController` 是可选门面字段。**传入后,`queryRenderedFeatures` 与绘制层共用同一套
区域绑定**——查询不会命中被区域裁掉的要素(查询与渲染永不矛盾)。

```dart
late final MapHandle _map = MapHandle(
  camera: …, style: …, features: …,
  regions: RegionController(),   // 可选
);

// 构造时门面已自动 features.attachRegionController(regions)
_map.regions!.setRegion('east', input: _eastInput, enabled: true);
_map.regions!.bindSource('poi', 'east');   // poi 源受 east 区域约束
_map.regions!.setEnabled('east', false);   // 运行时开关
```

输入是 `RegionInput`(bounds / 多边形 rings);大输入用 `setRegionAsync`(后台 isolate 处理)。
完整规则见 [`geo_map_api.md` §11](./geo_map_api.md#11-地理范围掩膜--区域过滤)。

---

## 13. 从分散式 controller 迁移到 MapHandle

**迁移是纯增量的**:把"持有 5 个 controller"换成"持有 1 个 MapHandle",调用前缀从
`_controller.` / `_style.` 收敛到 `_map.` / `_map.style.`。最省事的是用 `create`(门面自管
controller),迁移后连"new 三个 controller"这步都省了:

| 迁移前(分散式) | 迁移后(MapHandle `create`) |
| --- | --- |
| `final camera = GeoMapController(…);` | `final map = MapHandle.create(useGlobe:…, initialCenter:…, style: StyleSpec.parse(…));` |
| `final style = GeoStyleController(…);` | (create 内部建,作为 `map.style`) |
| `final features = GeoFeatureRegistry();` | (create 内部建,作为 `map.features`) |
| `GeoMap(controller: camera, …)` | `GeoMap(controller: map.camera, …)` |
| `MvtVectorLayer(controller: style)` | `MvtVectorLayer(controller: map.style)` |
| `style.setPaintProperty(…)` | `map.style.setPaintProperty(…)` |
| `camera.startAutoRotate(…)` | `map.camera.startAutoRotate(…)` |
| `features.setData(…)` | `map.setData(…)` / `map.source(id).setData(…)` |
| `features.queryFeatures(at, controller: camera, …)` | `map.queryRenderedFeatures(at, …)`(controller 门面已替你带上) |
| `dispose()` 三个 controller | `map.dispose()`(create 自管,**一次全清**) |

> 若 controller 需要跨 widget 复用 / provider 持有,才退回**主构造** `MapHandle(camera: …, …)`
> 并各自 dispose(见 §4.2)。

**最直观的体感**:原来 3 个 `final` + 3 处 import + 3 个 `dispose()`,变成 1 个
`final map`(`create`) + 业务里只写 `map.xxx` + 1 个 `map.dispose()`。

> 完整可运行的对照样板见 [`globe_lab` 的 `mvt_example_maphandle.dart`](../globe_lab)
> (与分散式 `mvt_example.dart` 功能等价,逐行可对比)。

---

## 14. 边界：哪些能力不在 MapHandle 里

门面是**命令式**的,以下两类能力刻意**不并入**,各走各的通道:

1. **视口内源要素查询**(`map.querySourceFeatures` 等价物)——走
   `MvtVectorLayer.onFeaturesChanged` **逐帧回调**(数据来自 MVT 瓦片缓存,不是宿主注册的
   GeoJSON)。它与命令式门面不在一个抽象层面。见 [`geo_map_api.md` §5.8](./geo_map_api.md#58-视口内源要素查询querysourcefeatures-等价物)。

2. **多 View 状态化 App 的 2D/3D 切换**——仍走 `useGlobe` options / provider 由状态驱动,
   不用 `setGlobe` 直接切(否则 UI 与 provider 脱节)。见 §5.3。

除此之外,门面通过公开 `camera` / `style` / `features` 字段,底层任何子系统 API 都仍可达。

---

## 15. 端到端完整示例

一个最小可运行页:**MVT 矢量底图 + 离线 POI 要素 + 点击弹窗 + 缩放事件 + 2D/3D 切换**。

```dart
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:geo_map/geo_map.dart';
import 'package:latlong2/latlong.dart';

class MapHandleDemo extends StatefulWidget {
  const MapHandleDemo({super.key});
  @override
  State<MapHandleDemo> createState() => _MapHandleDemoState();
}

class _MapHandleDemoState extends State<MapHandleDemo> {
  // ── 主线:一个 MapHandle.create,controller 门面自管自释放 ─────────
  // 弹窗唯一例外:GeoPopupController 要包一个宿主的 GeoMapPopupController,
  // 这里宿主持有它,create 接管 GeoPopupController 并在 dispose 时释放。
  late final GeoMapPopupController _geoPopup = GeoMapPopupController();
  late final MapHandle _map = MapHandle.create(
    useGlobe: true,
    initialCenter: const LatLng(35, 105),
    initialZoom: 4,
    minZoom: 1,
    maxZoom: 8,
    style: StyleSpec.parse(_styleJson),
    popups: GeoPopupController(_geoPopup),   // 弹窗可选;不传则无
  );

  void Function()? _offZoom;
  GlobeRasterSource? _raster;   // GeoMap 的栅格底图源（GlobeRasterSource）
  GeoTileSource? _vector;       // MVT 矢量源（GeoTileSource，可复用同一份 MBTiles）

  static const _styleJson = <String, Object?>{
    'version': 8,
    'sources': {'world': {'type': 'vector'}},
    'layers': [
      {'id': 'land', 'type': 'fill', 'source': 'world', 'source-layer': 'land',
        'paint': {'fill-color': '#15324a'}},
      {'id': 'countries', 'type': 'line', 'source': 'world', 'source-layer': 'countries',
        'paint': {'line-color': '#ffea00', 'line-width': 1}},
      // POI 点图层(registry 驱动)
      {'id': 'poi', 'type': 'symbol', 'source': 'poi',
        'paint': {'circle-radius': 6, 'circle-color': '#ff3b30'}},
    ],
  };

  @override
  Future<void> initState() async {
    super.initState();
    // 1) 事件订阅（返回取消闭包）
    _offZoom = _map.on(MapEventType.zoomEnd, (e) {
      debugPrint('zoomEnd ${e.zoom.toStringAsFixed(2)}');
    });
    // 2) 写入 POI 要素数据 + 绑定弹窗
    _map.setData('poi', [
      GeoJsonFeature(id: 'wuh', properties: {'name': '武汉天河机场'},
        geometry: PointGeometry(LatLng(30.58, 114.30))),
      GeoJsonFeature(id: 'pek', properties: {'name': '北京首都机场'},
        geometry: PointGeometry(LatLng(40.08, 116.58))),
    ], layerId: 'poi');
    _map.onTap('poi', const GeoPopupBinding(
      cardSize: Size(220, 120),
      builder: (ctx, hit) => _PoiCard(id: hit.feature.id!),
    ));
    // 3) 加载源。MbtilesTileSource 同时实现 GlobeRasterSource(栅格)与
    //    GeoTileSource(MVT 矢量)——同一份 MBTiles 既可当栅格底图,也可当矢量源,
    //    直接复用,无需重复开 sqlite。
    final mbtiles =
        await MbtilesTileSource.open('base', 'assets/base.mbtiles');
    _raster = mbtiles;    // 当栅格底图
    _vector = mbtiles;    // 当 MVT 矢量源(同一份)
    setState(() {});
  }

  @override
  void dispose() {
    _offZoom?.call();
    _map.dispose();      // 门面自管:create 建的 camera/style/features + 接管的 popups 全清
    _geoPopup.dispose(); // 唯一例外:宿主持有的 GeoMapPopupController 自己释放
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      Positioned.fill(
        child: GeoMap(
          handle: _map,                 // 相机 + 2D/3D 都从 handle 读
          source: _raster,              // 渲染管线输入
          // options 可省(全字段默认值);需要 showFps 时:
          // options: const GeoMapOptions(showFps: true),
          children: _raster == null ? const [] : [
            MvtVectorLayer(source: _vector, controller: _map.style), // MVT 矢量
            StyleVectorLayer(registry: _map.features, style: _map.style), // POI 注册制
          ],
        ),
      ),
      // 2D/3D 开关(setGlobe 是唯一真源)+ 一键飞机场
      Positioned(top: 8, right: 8, child: Column(children: [
        FilledButton.tonal(
          onPressed: () => setState(() {
            _map.setGlobe(!_map.isGlobe); // 唯一真源;setState 让本按钮标签重建
          }),
          child: Text(_map.isGlobe ? '3D 球面' : '2D 平面'),
        ),
        const SizedBox(height: 6),
        FilledButton.tonal(
          onPressed: () => _map.flyTo(center: const LatLng(30.58, 114.30), zoom: 7),
          child: const Text('飞到武汉')),
      ])),
    ]);
  }
}

class _PoiCard extends StatelessWidget {
  const _PoiCard({required this.id});
  final String id;
  @override
  Widget build(BuildContext context) =>
      Card(child: Padding(padding: const EdgeInsets.all(12),
        child: Text('POI: $id')));
}
```

跑起来后能验证主线全流程:

- `_map.flyTo(…)` → 相机动画
- 点按钮 `_map.setGlobe(!_map.isGlobe)` → 2D/3D 切换(handle 模式,单一真源,`GeoMap` 自动跟随)
- 点击 POI → `_map.onTap` 绑定的弹窗自动弹
- 松手缩放 → `_map.on(zoomEnd)` 打日志
- `setData` 写入的 POI → `StyleVectorLayer(registry:)` 自动绘制

---

## 16. 参考

- 源码:`packages/geo_map/lib/src/widget/map_handle.dart`(逐行注释,含"两种 source"辨析)
- 全量 API 手册:[`geo_map_api.md`](./geo_map_api.md)
  - §2 `GeoMapController` / §2.4 语义化事件
  - §5 要素查询 / §5.8 视口内源要素查询
  - §7 样式系统(符号属性速查)
  - §10 浮层 / 弹窗
  - §11 地理范围掩膜 / 区域过滤
- 可运行对照样板:`globe_lab/lib/lab/examples/mvt_example_maphandle.dart`
  (MapHandle 主线)vs `mvt_example.dart`(分散式 controller),功能等价、逐行可对比
- MapLibre 对齐背景:[`MAPLIBRE_ALIGNMENT.md`](./MAPLIBRE_ALIGNMENT.md)
