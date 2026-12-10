/// 帧与瓦片流水线的耗时采集（性能报表的数据源）。
///
/// 为什么需要它：`FpsOverlay` 只给一个「帧率」数——帧率掉的时侯你没法判断是
/// 主线程 build、光栅化（raster）、还是瓦片解码拖的。这里把几条链路分开采：
///
/// 1. **帧**：优先用引擎上报的 [FrameTiming]（`buildDuration` / `rasterDuration`
///    分开，口径与 DevTools 一致）；部分平台（个别桌面 / Web）不上报时，退化
///    为 Dart 侧「帧开始 → postFrame」的估算值，报表里用 `~` 标注。
/// 2. **瓦片流水线**：三条**口径完全不同**的时间，混在一起看必然误判——
///    - `sqlite`：MBTiles 读一行 + gzip 解压，**同步跑在主 isolate**，真卡帧；
///    - `fetch`：`await source.fetch(...)` 的**往返延迟**，含事件循环排队
///      （主线程忙时会被拉长，不代表 CPU 成本）；
///    - `decode`：`Isolate.run` 的往返，含 spawn + 拷贝，同样不等于 CPU 成本。
/// 3. **绘制**：MVT `CustomPainter.paint` 的 CPU 耗时——矢量瓦片调优的真正战场。
///
/// ## 两个曾经把结论带偏的坑（都已修）
///
/// * **窗口按样本数不按时间**：旧实现保留「最近 120 个样本」。画面静止时没有新
///   样本，早期几十个 180ms 的尖峰就永远赖在窗口里，报表一直是红的，跟当前状态
///   无关。现在按**时间窗**（默认 2s）过采样，静止时会自然清空并显示 `—`。
/// * **用静态 Stopwatch + 嵌套计数计时 paint**：一旦 begin/end 不配对，计时器就
///   跨帧不归零，`paint avg` 会大于同一帧的 `build avg`（实测 56.8ms / 11.3ms）
///   ——物理上不可能，这本身就是计时错误的铁证。现在改成每次 paint 一个局部
///   Stopwatch，配不上对也只影响那一次。
///
/// 开销控制：单次记录只有一次 Stopwatch 读数与两次 List 追加，不触发重建。
/// [enabled] 为 false 时所有入口直接返回，`start()` 返回 null，调用点无需分支。
library;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 按**时间**过期的样本窗口：只统计最近 [windowMs] 内的样本。
///
/// 与「最近 N 个样本」相比，关键差别是**静止时也会老化**：没有新样本时窗口会
/// 变空，报表显示 `—`，而不是挂着几分钟前的尖峰一直红。
class _TimeWindow {
  _TimeWindow(this.windowMs);

  final int windowMs;

  /// 兜底上限，避免高刷设备上样本无限增长。
  static const int cap = 900;

  final List<double> _values = <double>[];
  final List<int> _times = <int>[];

  /// 累计次数（不随时间窗清空），用于「×124」这类吞吐计数。
  int total = 0;

  void add(double value, int nowMs) {
    total++;
    _values.add(value);
    _times.add(nowMs);
    final cutoff = nowMs - windowMs;
    var drop = 0;
    while (drop < _times.length &&
        (_times[drop] < cutoff || _times.length - drop > cap)) {
      drop++;
    }
    if (drop > 0) {
      _values.removeRange(0, drop);
      _times.removeRange(0, drop);
    }
  }

  /// 窗口内的样本：从后往前收集，遇到过期即停。
  List<double> _window(int nowMs) {
    final cutoff = nowMs - windowMs;
    final out = <double>[];
    for (var i = _times.length - 1; i >= 0; i--) {
      if (_times[i] < cutoff) break;
      out.add(_values[i]);
    }
    return out;
  }

  double avg(int nowMs) {
    final w = _window(nowMs);
    if (w.isEmpty) return 0;
    var sum = 0.0;
    for (final v in w) {
      sum += v;
    }
    return sum / w.length;
  }

  double max(int nowMs) {
    var m = 0.0;
    for (final v in _window(nowMs)) {
      if (v > m) m = v;
    }
    return m;
  }

  int count(int nowMs) => _window(nowMs).length;

  int overThreshold(double thresholdMs, int nowMs) {
    var n = 0;
    for (final v in _window(nowMs)) {
      if (v > thresholdMs) n++;
    }
    return n;
  }

  void clear() {
    _values.clear();
    _times.clear();
    total = 0;
  }
}

/// 全局性能计数器。报表（`PerfReportOverlay`）读它，地图侧写它。
class PerfMetrics {
  PerfMetrics._();

  /// 采集总开关。关掉后所有 `record*` 立即返回，`start()` 返回 null。
  static bool enabled = true;

  /// 统计窗口（毫秒）。报表脚注会显示它，避免"这数字属于哪段时间"的歧义。
  static const int windowMs = 2000;

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  // --- 帧 ---------------------------------------------------------------

  static final _TimeWindow _buildMs = _TimeWindow(windowMs);
  static final _TimeWindow _rasterMs = _TimeWindow(windowMs);
  static final _TimeWindow _totalMs = _TimeWindow(windowMs);
  static final _TimeWindow _dartFrameMs = _TimeWindow(windowMs);

  static bool _sawPlatformTimings = false;

  /// 平台是否真的上报过 [FrameTiming]（false = 报表用 `~` 兜底口径）。
  static bool get hasPlatformTimings => _sawPlatformTimings;

  static double get avgBuildMs => _buildMs.avg(_now());
  static double get maxBuildMs => _buildMs.max(_now());
  static double get avgRasterMs => _rasterMs.avg(_now());
  static double get maxRasterMs => _rasterMs.max(_now());
  static double get avgTotalMs => _totalMs.avg(_now());

  static double get avgDartFrameMs => _dartFrameMs.avg(_now());
  static double get maxDartFrameMs => _dartFrameMs.max(_now());

  /// 窗口内帧数。
  static int get frameCount =>
      _sawPlatformTimings ? _totalMs.count(_now()) : _dartFrameMs.count(_now());

  /// 窗口内超过 16.7ms（60Hz 预算）的帧数。
  static int get jankFrames => _sawPlatformTimings
      ? _totalMs.overThreshold(16.7, _now())
      : _dartFrameMs.overThreshold(16.7, _now());

  // --- 瓦片流水线 --------------------------------------------------------

  /// MBTiles 同步读 + gzip：**主 isolate**，真正会卡帧的那一段。
  static final _TimeWindow _sqliteMs = _TimeWindow(windowMs);

  /// `await source.fetch(...)` 的往返延迟（含事件循环排队）。
  static final _TimeWindow _fetchMs = _TimeWindow(windowMs);

  /// `await Isolate.run(...)` 的往返（含 spawn + 拷贝）。
  static final _TimeWindow _decodeMs = _TimeWindow(windowMs);

  static int fetchedBytes = 0;

  static double get avgSqliteMs => _sqliteMs.avg(_now());
  static double get maxSqliteMs => _sqliteMs.max(_now());
  static int get sqliteCount => _sqliteMs.total;

  /// **窗口内**样本数（用于判断"该行现在有没有数据"，与累计次数区分）。
  static int get sqliteWindowCount => _sqliteMs.count(_now());

  static double get avgFetchMs => _fetchMs.avg(_now());
  static double get maxFetchMs => _fetchMs.max(_now());
  static int get fetchCount => _fetchMs.total;
  static int get fetchWindowCount => _fetchMs.count(_now());

  static double get avgDecodeMs => _decodeMs.avg(_now());
  static double get maxDecodeMs => _decodeMs.max(_now());
  static int get decodeCount => _decodeMs.total;
  static int get decodeWindowCount => _decodeMs.count(_now());

  // --- 栅格层的 Dart 侧投影 ----------------------------------------------

  /// 栅格瓦片每帧的 Dart 侧成本：把每个可见瓦片的单位网格投影成屏幕顶点
  /// （`TileMeshBuilder.projectMesh`）+ 建 `Vertices` / `ImageShader`。
  ///
  /// 这一块以前**没有计时**：`paint` 只覆盖 MVT 层，于是"每帧都在画栅格"的
  /// 成本在报表里完全隐形（静止时 FPS 只有 37、而 paint 显示 1 次/秒，就是
  /// 这个缺口的典型症状）。
  static final _TimeWindow _meshMs = _TimeWindow(windowMs);

  static double get avgMeshMs => _meshMs.avg(_now());
  static double get maxMeshMs => _meshMs.max(_now());
  static int get meshCount => _meshMs.total;
  static int get meshWindowCount => _meshMs.count(_now());

  // --- 绘制 -------------------------------------------------------------

  static final _TimeWindow _paintMs = _TimeWindow(windowMs);

  /// 本帧到目前为止的绘制次数（每次 `paint` +1）。
  static int _paintsThisFrame = 0;

  /// **上一帧**的绘制次数。1 = 只有一个 MVT 图层在画；2 = 有两个实例各画一遍。
  static int paintsThisFrame = 0;

  static int paintsPerFramePeak = 0;

  /// 帧序号 / 上一次累加绘制量时的帧序号。
  ///
  /// 绘制量在**本帧第一次 `recordDraw`** 时清零，而不是在帧开始清——静止的帧
  /// 没有绘制，若那时清零，报表就会把上一帧的数字抹成 0（看起来像"什么都没画"）。
  static int _frameId = 0;
  static int _drawFrameId = -1;

  /// 重复解码次数：某个瓦片**解码过一次、被淘汰后又被解码**。
  ///
  /// 这是缓存抖动的直接度量：理想情况下应长期为 0；持续增长说明"踢掉正在用
  /// 的瓦片 → 下一帧重新取/解"。
  static int decodeRepeats = 0;

  static void recordDecodeRepeat() {
    if (!enabled) return;
    decodeRepeats++;
  }

  // --- native 资源生命周期（定位长时间旋转后的退出） -----------------------
  //
  // `ui.Vertices` / `ui.ImageShader` 的 native 内存对 Dart GC 不可见，必须显式
  // `dispose()`。长期旋转时如果 create-dispose 的差值单调增长，就是第三处泄漏；
  // 差值稳定则 native heap 增长来自别处（Path/ColorFilter 等靠 finalizer 的对象）。
  static int verticesCreated = 0;
  static int verticesDisposed = 0;
  static int shadersCreated = 0;
  static int shadersDisposed = 0;

  static void recordVerticesCreate() {
    if (enabled) verticesCreated++;
  }

  static void recordVerticesDispose() {
    if (enabled) verticesDisposed++;
  }

  static void recordShaderCreate() {
    if (enabled) shadersCreated++;
  }

  static void recordShaderDispose() {
    if (enabled) shadersDisposed++;
  }

  static double get avgPaintMs => _paintMs.avg(_now());
  static double get maxPaintMs => _paintMs.max(_now());

  /// 窗口内绘制次数（≈ 重绘帧数）。
  static int get paintCount => _paintMs.count(_now());

  /// 窗口内的重绘率（次/秒）。静止时应为 0。
  static double get paintsPerSecond => paintCount * 1000 / windowMs;

  // --- 交互态 ------------------------------------------------------------

  /// 是否正在被用户拖动 / 缩放 / 惯性滑行。报表据此区分「拖动中」与「静止」。
  static bool interacting = false;

  // --- 选片/解析耗时 ------------------------------------------------------
  //
  // `build` 里除了 `paint` 还有一块：`MvtVectorLayer._layerWith` 的
  // 「选片 + 回退解析 + 诊断」。它每帧都跑，且与相机相关，是 build 里
  // "看不见的那部分"。单独计时才能判断该不该把选片挪出 build。
  static final _TimeWindow _selectMs = _TimeWindow(windowMs);

  static double get avgSelectMs => _selectMs.avg(_now());
  static double get maxSelectMs => _selectMs.max(_now());
  static int get selectCount => _selectMs.count(_now());

  static void recordSelect(Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _selectMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  // --- 组件构建耗时（build 阶段里"看得见的部分"）--------------------------
  //
  // `buildDuration` 覆盖 build + layout + paint，混在一起看不出该改谁。这里把
  // 两块**组件构建**单独计时：
  //  * `hud` = 状态 HUD 里跟着相机变的那行文本（拆分后只剩 1 行）。
  //
  // 注意：`Text` 的排版（`TextPainter.layout`）发生在 **layout 阶段**，不在 build
  // 里——所以这两个数很小也不能说明文本排版不贵，得靠"少让文本重建"来验证。
  static final _TimeWindow _hudMs = _TimeWindow(windowMs);

  static double get avgHudMs => _hudMs.avg(_now());
  static int get hudCount => _hudMs.count(_now());

  static void recordHudBuild(Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _hudMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  // --- 子树 layout / paint 探针（`PerfProbe`）-----------------------------
  //
  // `buildDuration` = build + layout + paint，而我们的计数器只覆盖 build 与 paint。
  // layout 是**空档**——文本排版（`TextPainter.layout`）正落在那里，所以"build 比
  // 各部分之和大十几毫秒"时，几乎总是 layout 里藏了东西。
  static final Map<String, _TimeWindow> _probeLayout = {};
  static final Map<String, _TimeWindow> _probePaint = {};

  static _TimeWindow _windowFor(Map<String, _TimeWindow> map, String label) =>
      map.putIfAbsent(label, () => _TimeWindow(windowMs));

  static void recordProbeLayout(String label, Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _windowFor(_probeLayout, label).add(sw.elapsedMicroseconds / 1000, _now());
  }

  static void recordProbePaint(String label, Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _windowFor(_probePaint, label).add(sw.elapsedMicroseconds / 1000, _now());
  }

  /// 探针测到的 layout 平均耗时（毫秒）；没有样本返回 0。
  static double probeLayoutMs(String label) {
    final w = _probeLayout[label];
    return w == null ? 0 : w.avg(_now());
  }

  static double probePaintMs(String label) {
    final w = _probePaint[label];
    return w == null ? 0 : w.avg(_now());
  }

  static int probeLayoutCount(String label) {
    final w = _probeLayout[label];
    return w == null ? 0 : w.count(_now());
  }

  /// 探针测到的 paint 样本数（2s 窗口内）；没有样本返回 0。
  static int probePaintCount(String label) {
    final w = _probePaint[label];
    return w == null ? 0 : w.count(_now());
  }

  /// 已注册的探针标签（按插入顺序），报表按它渲染。
  static Iterable<String> get probeLabels => _probeLayout.keys;

  /// layout 与 paint 两个窗口的**标签并集**（按插入顺序、去重）。
  ///
  /// MVT 的 fill / line / symbol / bg / clip 只用 paint 探针
  /// （`recordProbePaint`），从不写 layout 窗口；若报表只读 [probeLabels]
  /// （= layout keys），这些 label 会整个漏掉——那正是"probes 里只有
  /// map/tiles/mvt、却看不到 fill/line/symbol"的原因。报表要按三段拆耗时，
  /// 必须用这个并集。
  static Iterable<String> get allProbeLabels {
    final seen = <String>{};
    final labels = <String>[];
    for (final l in _probeLayout.keys) {
      if (seen.add(l)) labels.add(l);
    }
    for (final l in _probePaint.keys) {
      if (seen.add(l)) labels.add(l);
    }
    return labels;
  }

  // --- 本帧实际绘制量 ----------------------------------------------------
  //
  // 用来回答两个调优问题：
  // 1. **占位祖先有没有在整块画**——高缩放时一个 z-2 的祖先覆盖 16~64 块，
  //    为补一个洞把整块几何全画一遍就是纯浪费。`drawnPlaceholders > 0` 且
  //    `drawnVertices` 明显高于"就绪瓦片之和"即坐实。
  // 2. **有没有画到屏外**——`drawnTiles` 应与 `selection.tiles.length` 相符；
  //    明显偏大说明选片/去重出了问题。

  static int drawnTiles = 0;
  static int drawnPlaceholders = 0;
  static int drawnVertices = 0;

  /// 按**帧**累加，而不是"最后一个 painter 覆盖"。
  ///
  /// 同一帧可能有多个 `MvtVectorLayer` 各画一遍（国界模式下 underlay + 交互层，
  /// 报表里显示 `层2`）。若直接赋值，后画的会覆盖前面的——设备上就出现过
  /// `40 块 · 0 顶点`：最后那个 painter 只画线、不画面，把前一层的顶点数抹成了 0。
  ///
  /// 语义：`tiles` / `placeholders` 取**最大**（代表"最忙的那一层画了多少块"），
  /// `vertices` 取**总和**（代表这一帧真正提交了多少填充顶点）。
  static void recordDraw({
    required int tiles,
    required int placeholders,
    required int vertices,
  }) {
    if (!enabled) return;
    if (_drawFrameId != _frameId) {
      _drawFrameId = _frameId;
      drawnTiles = 0;
      drawnPlaceholders = 0;
      drawnVertices = 0;
    }
    if (tiles > drawnTiles) drawnTiles = tiles;
    if (placeholders > drawnPlaceholders) drawnPlaceholders = placeholders;
    drawnVertices += vertices;
  }

  // --- 解码缓存淘汰 ------------------------------------------------------

  /// 累计淘汰次数。
  static int cacheEvictions = 0;

  /// 其中**仍在当前视野内**的淘汰次数——大于 0 说明缓存策略在踢正在用的瓦片，
  /// 直接表现为"反复重新取瓦片 / ready 追不上"。
  static int cacheEvictionsVisible = 0;

  static void recordCacheEviction({required bool stillVisible}) {
    if (!enabled) return;
    cacheEvictions++;
    if (stillVisible) cacheEvictionsVisible++;
  }

  // --- 瓦片就绪度 --------------------------------------------------------

  static int tilesTotal = 0;
  static int tilesReady = 0;
  static int cacheEntries = 0;
  static int cacheCap = 0;

  // --- 挂载 / 卸载 -------------------------------------------------------

  static int _refs = 0;
  static bool _attached = false;
  static bool _frameCallbackRegistered = false;

  static void attach() {
    _refs++;
    if (_attached) return;
    _attached = true;
    final binding = SchedulerBinding.instance;
    binding.addTimingsCallback(_onTimings);
    // 本 SDK 的 `SchedulerBinding` 只有 `addPersistentFrameCallback`、没有对应的
    // remove，所以只注册一次，靠回调里的 [_attached] 自禁用。
    if (!_frameCallbackRegistered) {
      _frameCallbackRegistered = true;
      binding.addPersistentFrameCallback(_onFrameBegin);
    }
  }

  static void detach() {
    _refs--;
    if (_refs > 0 || !_attached) return;
    _attached = false;
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    if (_frameSw.isRunning) _frameSw.stop();
  }

  static void _onTimings(List<FrameTiming> timings) {
    if (!enabled || timings.isEmpty) return;
    _sawPlatformTimings = true;
    final now = _now();
    for (final t in timings) {
      // totalSpan 含 vsync 等待，比 build+raster 大；jank 判定与 Flutter 官方
      // "frame budget" 口径一致。
      _buildMs.add(t.buildDuration.inMicroseconds / 1000, now);
      _rasterMs.add(t.rasterDuration.inMicroseconds / 1000, now);
      _totalMs.add(t.totalSpan.inMicroseconds / 1000, now);
    }
  }

  static final Stopwatch _frameSw = Stopwatch();

  /// 每帧开始起表，postFrame 收表；只在平台不上报 timings 时作为兜底口径。
  ///
  /// 量到的是「build + layout + paint」的 Dart 侧耗时，不含光栅化。
  static void _onFrameBegin(Duration _) {
    if (!_attached || !enabled) return;
    // 上一帧的绘制次数（paint 发生在本帧的绘制阶段，到这里已经结算完）。
    paintsThisFrame = _paintsThisFrame;
    _paintsThisFrame = 0;
    _frameId++;
    if (paintsThisFrame > paintsPerFramePeak) {
      paintsPerFramePeak = paintsThisFrame;
    }
    _frameSw
      ..reset()
      ..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_frameSw.isRunning) return;
      _frameSw.stop();
      if (_sawPlatformTimings) return;
      _dartFrameMs.add(_frameSw.elapsedMicroseconds / 1000, _now());
    });
  }

  // --- 记录接口（地图侧调用） ---------------------------------------------

  /// 开始一次计时；采集关闭时返回 null，调用点不必分支。
  static Stopwatch? start() {
    if (!enabled) return null;
    return Stopwatch()..start();
  }

  /// 记录 MBTiles 的同步读 + 解压（**主 isolate**，会卡帧）。
  static void recordSqlite(Stopwatch? sw, {int bytes = 0}) {
    if (sw == null) return;
    sw.stop();
    fetchedBytes += bytes;
    _sqliteMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  /// 记录一次 `fetch` 往返延迟（含事件循环排队，不是 CPU 成本）。
  static void recordFetch(Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _fetchMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  /// 记录一次 `decode` 往返延迟（isolate spawn + 拷贝 + 解析）。
  static void recordDecode(Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _decodeMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  /// 记录一次 `paint` 的 CPU 耗时。
  ///
  /// 早先这里用「静态 Stopwatch + 嵌套计数」支持嵌套绘制，但只要 begin/end 有
  /// 一次不配对，计时器就跨帧不归零，`paint avg` 能大于同帧的 `build avg`
  /// （实测 56.8 vs 11.3ms，物理上不可能）。每次一个局部 Stopwatch 更笨，
  /// 但不会串味。
  static void recordPaint(Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _paintsThisFrame++;
    _paintMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  /// 记录一次栅格层的 Dart 侧投影耗时（见 [_meshMs]）。
  static void recordMesh(Stopwatch? sw) {
    if (sw == null) return;
    sw.stop();
    _meshMs.add(sw.elapsedMicroseconds / 1000, _now());
  }

  /// 记录瓦片就绪度（由 `MvtVectorLayer` 每帧布局后上报）。
  static void recordTiles({required int ready, required int total}) {
    if (!enabled) return;
    tilesReady = ready;
    tilesTotal = total;
  }

  /// 记录解码缓存占用。
  static void recordCache({required int entries, required int cap}) {
    if (!enabled) return;
    cacheEntries = entries;
    cacheCap = cap;
  }

  /// 把当前报表压成**一行纯 ASCII**，供 HUD 定时写进 hilog。
  ///
  /// 为什么要落日志：HUD 只画在屏幕上，真机调优时无法从外部采样；而
  /// `[mem]` / `[res]` 那两行不带 `sel` / `paint` / `jank`。这一行与 HUD
  /// 共用同一批 getter，口径不会漂移。
  ///
  /// 纯 ASCII 是硬要求：设备上「中文 + monospace」会触发 CJK 字体回退，
  /// 频繁变化的文本会造成字体文件重复 mmap（见 native-resource-audit.md）。
  /// 无样本的项输出 `—` 的 ASCII 等价 `-`，避免拿陈旧 0.0 冒充当前值。
  static String hilogLine({int fps = -1}) {
    final now = _now();
    String ms(double v) => v.toStringAsFixed(1);
    String pair(_TimeWindow w) =>
        w.count(now) == 0 ? '-' : '${ms(w.avg(now))}/${ms(w.max(now))}';

    final sb = StringBuffer()
      ..write('fps=$fps')
      ..write(interacting ? ' drag' : ' idle')
      ..write(hasPlatformTimings ? ' pt=1' : ' pt=0')
      ..write(' build=${pair(_buildMs)} n=${_buildMs.count(now)}');
    if (_selectMs.count(now) > 0) {
      sb.write(' sel=${ms(_selectMs.avg(now))}');
    }
    sb
      ..write(' raster=${pair(_rasterMs)}')
      ..write(' paint=${pair(_paintMs)} f=${_paintMs.count(now)}')
      ..write(' mesh=${pair(_meshMs)}')
      ..write(' draw=${drawnTiles}t ph=$drawnPlaceholders v=$drawnVertices'
          ' l=$paintsThisFrame')
      ..write(' sqlite=${pair(_sqliteMs)} x=$sqliteCount')
      ..write(' fetch=${pair(_fetchMs)} x=$fetchCount')
      ..write(' decode=${pair(_decodeMs)} x=$decodeCount');
    if (decodeRepeats > 0) sb.write(' dup=$decodeRepeats');
    // paint 内部构成：填充 / 线 / 符号各自耗时。只有确实记录了才输出，
    // 免得给不画矢量的页面加噪声。
    if (_probePaint.isNotEmpty) {
      final entries = <(String, double)>[
        for (final label in _probePaint.keys)
          if (probePaintMs(label) >= 0.2) (label, probePaintMs(label)),
      ]..sort((a, b) => b.$2.compareTo(a.$2));
      if (entries.isNotEmpty) {
        sb.write(' pm=${entries.take(8).map((e) => '${e.$1}=${ms(e.$2)}').join(',')}');
      }
    }
    sb
      ..write(' jank=$jankFrames/$frameCount')
      ..write(' tiles=$tilesReady/$tilesTotal cache=$cacheEntries/$cacheCap'
          ' ev=$cacheEvictions($cacheEvictionsVisible vis)')
      ..write(' win=${(windowMs / 1000).toStringAsFixed(1)}s');
    return sb.toString();
  }

  /// 清空所有窗口与计数（调优时 A/B 前先归零）。
  static void reset() {
    _buildMs.clear();
    _rasterMs.clear();
    _totalMs.clear();
    _dartFrameMs.clear();
    _sqliteMs.clear();
    _fetchMs.clear();
    _decodeMs.clear();
    _paintMs.clear();
    _meshMs.clear();
    _selectMs.clear();
    _hudMs.clear();
    _probeLayout.clear();
    _probePaint.clear();
    fetchedBytes = 0;
    paintsThisFrame = 0;
    paintsPerFramePeak = 0;
    decodeRepeats = 0;
    verticesCreated = 0;
    verticesDisposed = 0;
    shadersCreated = 0;
    shadersDisposed = 0;
    drawnTiles = 0;
    drawnPlaceholders = 0;
    drawnVertices = 0;
    cacheEvictions = 0;
    cacheEvictionsVisible = 0;
    tilesReady = 0;
    tilesTotal = 0;
    cacheEntries = 0;
    cacheCap = 0;
  }
}
