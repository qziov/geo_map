# 鸿蒙（OpenHarmony）端接入与排障

> **写给谁**：把 geo_map 跑到鸿蒙设备上、结果「只有调试底图，卫星图和矢量瓦片全空」的人；或者准备新开一个 OHOS 工程、不想再踩一遍同样坑的人。
>
> **代码基准**：`C:\WorkSpace\Flutter\geo_map` `packages/geo_map` 0.2.1；宿主示例 `globe_lab`；Flutter `3.41.10-ohos-1.0.0`（Dart 3.11.5），`sqlite3` 2.9.4。**行号会漂，函数名不会——按名字找。**
>
> **本文不做什么**：不讲 MVT 解码链路（见 `docs/mbtiles-vector-load-walkthrough.md`），不讲拖动掉帧（见 `docs/perf-drag-framedrop-research.md`）。

---

## 0. 一句话结论

离线底图在 OHOS 上要能画出来，**三个条件缺一不可**：

1. **宿主工程装了 ohos 版插件**（`path_provider` / `sqlite3_flutter_libs`），否则 `GeneratedPluginRegistrant` 是空的；
2. **sqlite3 的 Dart 绑定能加载到库**——它默认不认识 `ohos` 这个平台字符串，必须显式指向系统 `libsqlite3.so`；
3. **打不开时不要删缓存**——否则一个「平台不支持」会被误判成「缓存损坏」，白删几百 MB 再白拷一遍，还把真实原因埋掉。

这三条的报错长得很不一样，但表现完全一样：**画面只剩调试网格**。

---

## 1. 现象与三层根因

| 层 | 症状 | 日志特征 | 真正原因 |
|---|---|---|---|
| ① 插件 | 卫星/国界切了跟没切一样 | 无任何 `[geo_map:mbtiles]` 日志 | `ohos/entry/.../GeneratedPluginRegistrant.ets` 的 `registerWith()` **是空的** → `getApplicationDocumentsDirectory()` 抛 `MissingPluginException` |
| ② 加载器 | 有日志，但打开失败 | `Unsupported operation: Unsupported platform: ohos` | `package:sqlite3` 的 `_defaultOpen()` 只认 android/linux/iOS/macOS/windows |
| ③ 自愈误删 | 失败一次后开始重拷几百 MB | `cache copy corrupt — self-healing` 紧跟 `open failed` | `fromAsset` 把所有 `openFile == null` 都当"文件坏了" |

一条完整的三层叠加日志（真实抓取）：

```
[geo_map:mbtiles] open: assets/tiles/world_borders.mbtiles -> geo_map/
[geo_map:mbtiles] open failed: /data/.../world_borders.mbtiles -> Unsupported operation: Unsupported platform: ohos
[geo_map:mbtiles] cache copy corrupt — self-healing
[geo_map:mbtiles] copied 15470592 bytes                       ← 白拷
[geo_map:mbtiles] open failed: ... Unsupported platform: ohos  ← 还是同一个原因
[basemap] world open failed: Bad state: MBTiles re-copy still has no tiles table
```

注意最后那句：**"re-copy still has no tiles table"** 的潜台词是「重拷也没用」，而真正原因从头到尾都是平台不认识。

---

## 2. 排查路径（按顺序，每步一分钟）

### 2.1 先看插件注册表 —— 最便宜的判定

```bash
cat ohos/entry/src/main/ets/plugins/GeneratedPluginRegistrant.ets
```

健康的样子（有具体插件）：

```ets
flutterEngine.getPlugins()?.add(new Sqlite3FlutterLibsPlugin());
flutterEngine.getPlugins()?.add(new PathProviderPlugin());
```

病的样子（`registerWith` 里什么都没有，只有一个 `try { } catch`）：

```ets
static registerWith(flutterEngine: FlutterEngine) {
  try {
  } catch (e) { ... }
}
```

**看到空的就别往下查了**，直接去 §3.1 补 `dependency_overrides`。
这个文件由构建时重新生成，但**只有依赖树里真有 ohos 实现才会填内容**——`flutter pub get` 之后就能看到变化，不必等构建完成。

### 2.2 确认依赖里真的有 ohos 实现

```bash
flutter pub deps --style=compact | grep -E "path_provider|sqlite3"
```

要看到 `path_provider_ohos` 出现在 `path_provider` 的依赖列表里：

```
- path_provider 2.1.5 [flutter path_provider_android path_provider_foundation
                       path_provider_linux path_provider_platform_interface
                       path_provider_windows path_provider_ohos]
```

**关键认知**：pub.dev 上的 `path_provider` 和 `sqlite3_flutter_libs` **都没有 ohos 实现**。
而 ohos 版 `sqlite3_flutter_libs` 打开看过——它**一个 .so 都不带**，只注册一个空 MethodChannel 占位，源码注释写着「OHOS bundles sqlite native libraries」。所以第②层的活必须 Dart 侧自己干。

### 2.3 sqlite3 的加载器认不认 ohos

出错点在 `sqlite3/lib/src/ffi/load_library.dart` 的末尾：

```dart
throw UnsupportedError('Unsupported platform: ${Platform.operatingSystem}');
```

上面那一串 `if` 只覆盖 `android / linux / iOS / macOS / windows`。`Platform.operatingSystem == 'ohos'` 会一路掉到这行。
`Platform.isLinux` 在 OHOS 上是 **false**（它有自己的 OS 字符串），所以不会误入 Linux 分支。

### 2.4 别被 `cache copy corrupt` 骗了

`fromAsset` 的旧逻辑：`openFile` 返回 null → 删 `-wal`/`-shm`/主文件 → 重拷 → 再开。
它假设「打不开 = 文件坏了」，但**加载器失败、权限失败、平台不支持**都会走到同一个 `null`。
后果：587 MB 的卫星包被删掉重拷，日志里还留一句"自我修复"，把排查方向彻底带偏。

---

## 3. 修复

### 3.1 宿主工程：`pubspec.yaml`

```yaml
dependency_overrides:
  # OpenHarmony SIG 适配版（CPF-Flutter 组织维护）
  path_provider:
    git:
      url: "https://gitcode.com/openharmony-tpc/flutter_packages.git"
      path: "packages/path_provider/path_provider"
      ref: "7cc9f4cfbd464943096dc7c87288252c543df5cb"
  # 为 ohos 提供原生支持（注意：它并不带 .so，见 §2.2）
  sqlite3_flutter_libs:
    git:
      url: "https://gitcode.com/CPF-Flutter/fluttertpc_sqlite3_flutter_libs.git"
      path: "legacy/sqlite3_flutter_libs"
      ref: "0.5.41-ohos-1.0.0-beta.2"
```

- `sqlite3` **本体（Dart FFI 绑定）不用覆盖**，pub.dev 官方 2.x 即可。
- `path_provider` 的 git 版仍带 android/windows/linux 实现，**桌面端不受影响**（实测 `flutter analyze` + 桌面运行都正常）。
- 拉 gitcode 的依赖时，`pub get` 调起的 git **不认大写 `HTTPS_PROXY`**，要显式补小写：

  ```bash
  http_proxy="$HTTPS_PROXY" https_proxy="$HTTPS_PROXY" flutter pub get
  ```

  否则报 `schannel: failed to receive handshake, SSL/TLS connection failed`。

### 3.2 SDK 内兜住的两件事

#### (a) 平台闸住的加载器覆盖

`packages/geo_map/lib/src/source/mbtiles_store.dart`：

```dart
void _ensureOhosSqliteOpen() {
  if (_ohosOpenPatched) return;
  _ohosOpenPatched = true;
  if (Platform.operatingSystem != 'ohos') return;   // ⚠️ 必须闸住，见下
  open.overrideForAll(() {
    const candidates = <String>[
      'libsqlite3.so',
      'libsqlite.z.so',
      'libsqlite3.z.so',
      '/data/storage/el1/bundle/libs/arm64/libsqlite3.so',
    ];
    // 逐个打开并用 providesSymbol('sqlite3_open_v2') 验证，第一个真管用的胜出
    ...
  });
}
```

调用点：`openFile()` 和 `_toRollbackJournal()` 的入口各一次（后者在 `openFile` **之前**跑）。

三条设计要点：

1. **必须 `Platform.operatingSystem == 'ohos'` 才覆盖**。`overrideForAll` 是**全局**的：Windows 上强行加载 `libsqlite3.so` 会 `ERROR_MOD_NOT_FOUND(126)`，然后触发 §2.4 的删缓存逻辑——把合法的桌面缓存也删了。
2. **不猜库名，验证符号**。不同 OHOS 版本有 `libsqlite3.so` / `libsqlite.z.so` 两种写法；实测（设备 76U0226515003700）命中的是 **`libsqlite3.so`**。
3. **放在 SDK 而不是各宿主 `main()`**。这是「打开 MBTiles」的前提条件，忘了写就是静默失败；`app_client` 早期是在 `lib/main.dart` 手动做的，现在 SDK 自己兜住，宿主的旧代码留着也无害。

#### (b) 打不开时先验文件头，再决定要不要自愈

```dart
var store = openFile(target.path);
if (store == null) {
  if (_hasSqliteHeader(target)) {          // 魔数 'SQLite format 3\0'
    throw StateError('MBTiles 无法打开，但文件头合法（疑似平台/加载器问题，缓存已保留）');
  }
  // 只有文件真的不是 SQLite，才删三件套重拷
}
```

判断依据很简单：缓存副本在进入这段之前**已经和 asset 逐字节比对过**（`_matchesAsset`），所以「文件坏了」只可能来自中断的拷贝；文件头合法却打不开，只可能是环境问题。**环境问题不该删数据。**

### 3.3 顺带：别让失败静默

`globe_lab/lib/lab/widgets/basemap_switcher.dart` 的 `LabBasemapController` 加了 `isLoading` / `loadErrors`，`BasemapPicker` 会在底图那一行直接显示：

- `离线底图加载中…（首次启动要拷贝 MBTiles，大包可能几秒）`
- `⚠ 离线底图加载失败（源已退回调试网格）：<原因>`

源为 null 时 `rasterSource` 会**静默退化**成 `DebugTilesSource`，界面上看起来像"切过去了"。没有这行提示，上面三层根因全都要靠猜。

**通用原则**：任何「失败后回退到保底实现」的地方，都必须把失败原因暴露到用户能看见的地方，否则排查成本从 5 分钟变成半天。

---

## 4. 构建 / 部署 / 取证

### 4.1 构建：Git Bash 里 PATH 会坑你

```bash
# ❌ 在 Git Bash 里直接 export PATH 后构建
export PATH="/d/Program Files/Huawei/DevEco Studio/tools/ohpm/bin:$PATH"
flutter build hap --debug
# → hvigor ERROR: ohpm install failed
#   ****** B A T C H   R E C U R S I O N  exceeds STACK limits ******

# ✅ 走 cmd.exe + Windows 风格 PATH
cmd //c "set \"PATH=D:\Program Files\Huawei\DevEco Studio\tools\ohpm\bin;D:\Program Files\Huawei\DevEco Studio\tools\node;%PATH%\" && flutter build hap --debug --no-pub"
```

原因是 hvigor 用 cmd 起 `ohpm`，POSIX 风格 PATH（`/d/...`）cmd 解析不了，会退化成自我递归的批处理调用。
产物：`build/ohos/hap/entry-default-signed.hap`（塞了 587 MB 卫星包时约 855 MB）。

### 4.2 部署

```bash
HDC="D:/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe"
"$HDC" list targets                       # 确认设备
"$HDC" install -r build/ohos/hap/entry-default-signed.hap
"$HDC" shell aa start -a EntryAbility -b com.example.app_test
```

### 4.3 取证

```bash
# 日志：flutter 的 debugPrint 会落到 XComFlutterOHOS_Native 这个 tag
"$HDC" shell hilog | grep -E "geo_map|basemap"

# 截屏（Git Bash 里必须禁用路径转换）
export MSYS_NO_PATHCONV=1
"$HDC" shell "snapshot_display -f /data/local/tmp/shot.jpeg"
"$HDC" file recv /data/local/tmp/shot.jpeg shot.jpeg   # 本地路径要用相对路径
```

> `hdc file recv` 的本地路径如果不是相对路径，会被拼到当前工作目录后面，报 `invalid path`。

---

## 5. 健康日志对照表

修好之后，一次冷启动应该是这样：

```
[geo_map:mbtiles] open: assets/tiles/esri_satellite_z1-8.mbtiles -> geo_map/
[geo_map:mbtiles] cache missing/stale — re-copying      ← 首次；次次出现说明校验没命中
[geo_map:mbtiles] ohos sqlite3 -> libsqlite3.so         ← ★ 加载器补丁命中
[geo_map:mbtiles] copied 587472896 bytes
[geo_map:mbtiles] real tile levels: z1..8 (8 levels)
[geo_map:mbtiles] ready z1-8
[geo_map:mbtiles] ready z0-8
[geo_map:frame] ... visible=38 drawn=38 missed=0 img=38
```

| 日志 | 含义 | 不对时查 |
|---|---|---|
| `ohos sqlite3 -> libsqlite3.so` | 加载器指向成功 | 没这行 → §3.2(a) 没生效 |
| `cache matches asset` | 缓存命中，跳过拷贝 | 每次都是 `re-copying` → 校验逻辑或存储权限 |
| `real tile levels: z1..8` | 数据真在这几级 | 和样式里的 sourceMaxZoom 对不上会整层空白 |
| `copied <bytes>` | 拷贝成功 | 数字为 0 或抛错 → 存储空间 |
| `drawn=38 missed=0` | 栅格瓦片画出来了 | 只覆盖**栅格层**，MVT 不看这个 |

**注意**：`[geo_map:frame]` 是栅格层的诊断，**MVT 矢量层是独立 CustomPainter，没有对应日志**。矢量没画出来时看性能报表里的 `tiles ready/total`，或者直接看屏幕。

---

## 6. 新项目接入 OHOS 的 checklist

- [ ] `pubspec.yaml` 加 §3.1 的 `dependency_overrides`，`pub get` 带小写代理变量
- [ ] `flutter pub deps` 里能看到 `path_provider_ohos`
- [ ] `ohos/entry/src/main/ets/plugins/GeneratedPluginRegistrant.ets` 不是空的
- [ ] 构建走 cmd.exe 的 Windows PATH（§4.1）
- [ ] 首启日志里有 `ohos sqlite3 -> libsqlite3.so`
- [ ] 任何「回退到保底实现」的分支都有可见的失败提示（§3.3）

---

## 7. 已知遗留

1. **每次 open 都整文件校验**：`_matchesAsset` 按 1 MB 分块逐字节比对，587 MB 的包在手机上约 1 秒。
   而**每个示例页都会新建一个 `LabBasemapController` 并重新 open**，也就是每进一页付一次。
   可改成抽样校验（size + 首/中/尾若干块），在 `packages/geo_map/lib/src/source/mbtiles_store.dart`。

2. **MVT 矢量层没有帧级日志**：混入问题（几何算错 vs 数据没到）时只能靠报表的 `tiles ready/total` 和肉眼。
   加一个 `[geo_map:mvt] drawn=<n> buckets=<n> z=<z>` 的限速日志会好很多。

3. **hap 体积**：587 MB 卫星包直接进 asset，hap 855 MB。
   真要发版应该改成按需下载或降低层级（现在只到 z1-8）。
