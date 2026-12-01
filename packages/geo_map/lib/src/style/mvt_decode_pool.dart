/// 矢量瓦片的**持久解码 worker**：pbf 解析 → bucket 构建 → 抽稀 → 三角化，
/// 全部在同一个 isolate 里完成。
///
/// ## 为什么要它
///
/// 原来两步是分开的：
/// 1. `decodeMvtTileAsync` 用 `Isolate.run` 解析 pbf——**每块瓦片 spawn 一个
///    全新的 isolate**（启动 + 字节拷入 + 结果拷回）；
/// 2. 回到主 isolate 再 `_DecodedTile` 构建 bucket、抽稀、三角化——**这些几何活
///    全压在主线程**上，一批瓦片到达时会连着卡几十毫秒（设备实测首次加载
///    `decode 181ms / build 775ms`）。
///
/// 现在一次 spawn、常驻复用，并且把主线程那份活也搬进去了。这正是 MapLibre 的
/// 做法：`util/worker_pool.ts` 维护常驻 worker，bucket（含 earcut）在 worker 里建。
///
/// ## 边界
///
/// * web 没有 isolate（`Isolate.spawn` 抛 `UnsupportedError`），走内联分支；
/// * 用引用计数管生命周期：每个 `MvtVectorLayer` `acquire`/`release`，归零时
///   杀掉 isolate——否则测试进程里会残留一个常驻 isolate。
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:geo_map_core/geo_map_core.dart';

/// 一块瓦片解码后的全部产物（可跨 isolate 传输：都是普通 Dart 对象）。
class MvtDecodedPayload {
  const MvtDecodedPayload({
    required this.tile,
    required this.z,
    required this.x,
    required this.y,
    required this.fills,
    required this.fillMeshes,
    required this.lines,
  });

  /// 原始解码结果，符号层（`symbolsFor`）在首次使用时才从它构建。
  final MvtTile tile;
  final int z;
  final int x;
  final int y;
  final Map<String, List<MvtFillPolygon>> fills;

  /// 与 [fills] 同下标；`null` = 该多边形走 Path 回退。
  final Map<String, List<MvtFillMesh?>> fillMeshes;
  final Map<String, List<MvtPolyline>> lines;
}

/// 同步构建解码产物。worker 里跑的就是它；web 上直接调。
///
/// 抽稀/丢小要素的容差由调用方按屏幕像素换算好传进来（见 `MvtVectorLayer`），
/// 这里只做几何。
MvtDecodedPayload buildMvtDecodedPayload({
  required Uint8List bytes,
  required int z,
  required int x,
  required int y,
  required double simplifyTolerance,
  required double minArea,
  required double minLength,
}) {
  final tile = decodeMvtTile(bytes);
  final lineGranularity = mvtSubdivisionGranularity(z);
  final fillGranularity = mvtSubdivisionGranularity(
    z,
    base: mvtFillBaseGranularity,
    min: mvtFillMinGranularity,
  );

  final fills = <String, List<MvtFillPolygon>>{};
  final fillMeshes = <String, List<MvtFillMesh?>>{};
  final lines = <String, List<MvtPolyline>>{};

  for (final layer in tile.layers) {
    final bucket = buildMvtFillBucket(
      layer,
      granularity: fillGranularity,
      simplifyTolerance: simplifyTolerance,
      minArea: minArea,
    );
    fills[layer.name] = bucket;
    fillMeshes[layer.name] = [
      for (final polygon in bucket) buildMvtFillMesh(polygon.rings),
    ];
    lines[layer.name] = buildMvtLineBucket(
      layer,
      granularity: lineGranularity,
      simplifyTolerance: simplifyTolerance,
      minLength: minLength,
      // 单位球坐标与相机无关，在 worker 里算一次，主线程每帧只做点积。
      tileZ: z,
      tileX: x,
      tileY: y,
    );
  }

  return MvtDecodedPayload(
    tile: tile,
    z: z,
    x: x,
    y: y,
    fills: fills,
    fillMeshes: fillMeshes,
    lines: lines,
  );
}

/// 等待 worker 的一条解码请求。
///
/// [priority] 由调用方给（离屏心的距离平方，越小越急）。worker 串行处理，所以
/// "谁先进队列"直接决定"谁先画出来"——一次涌入几十块瓦片时，屏幕中心那块
/// 必须排在最前面。
class _QueuedDecode {
  _QueuedDecode({
    required this.id,
    required this.bytes,
    required this.z,
    required this.x,
    required this.y,
    required this.tolerance,
    required this.minArea,
    required this.minLength,
    required this.priority,
    required this.completer,
  });

  final int id;
  final Uint8List bytes;
  final int z;
  final int x;
  final int y;
  final double tolerance;
  final double minArea;
  final double minLength;
  final double priority;
  final Completer<MvtDecodedPayload?> completer;
}

/// 一条常驻 worker 的句柄。
class _Worker {
  _Worker(this.index);
  final int index;
  Isolate? isolate;
  SendPort? send;
  int? busyId;

  bool get isIdle => send != null && busyId == null;
}

/// 常驻解码 isolate 池（单例）。
///
/// ## 为什么是"池"而不是一个 isolate
///
/// 解码是纯 CPU 活，单个 isolate 只能用一个核。快速旋转/拖动时前缘会持续露出
/// 新瓦片，单线程的队列会越排越长——表现就是"画面转到哪儿，哪儿半天才补上"，
/// 看起来像一层拖影。两个 worker 直接把吞吐翻倍（`workerCount`，默认 2）。
///
/// 再多通常没意义：手机上解码是内存带宽密集的，3~4 个 worker 会和 UI 线程抢核，
/// 帧率反而掉。
class MvtDecodePool {
  MvtDecodePool._();

  static final MvtDecodePool instance = MvtDecodePool._();

  /// 强制内联解码（测试用）。
  ///
  /// widget 测试跑在 fake-async 里，isolate 的消息回包不会被驱动，常驻 worker
  /// 会一直等不到握手。真正的 worker 路径由 `test/mvt_decode_pool_test.dart`
  /// 用真实异步单独覆盖。
  static bool useInline = false;

  /// worker 数量。必须在第一次 `decode` 之前设置。
  int workerCount = 2;

  int _users = 0;
  int _seq = 0;

  ReceivePort? _fromWorkers;
  StreamSubscription<Object?>? _sub;
  final List<_Worker> _workers = [];

  /// 尚未发出的请求（按 [priority] 取最小者先发）。
  final List<_QueuedDecode> _queue = [];

  /// 请求 id → completer（多个 worker 共用一张表）。
  final Map<int, Completer<MvtDecodedPayload?>> _inflight = {};

  Future<void>? _starting;
  bool _inlineFallback = false;

  /// 是否已经起了 worker（调试 / 报表用）。
  bool get isRunning => _workers.any((w) => w.send != null);

  /// 成功起来的 worker 数。
  int get activeWorkers => _workers.where((w) => w.send != null).length;

  /// 排队 + 正在处理的请求数。
  int get pendingRequests => _queue.length + _inflight.length;

  /// 引用计数 +1。每个用到解码的图层在 `initState` 里调一次。
  void acquire() => _users++;

  /// 引用计数 -1；归零时杀掉全部 worker。
  void release() {
    if (_users > 0) _users--;
    if (_users == 0) _shutdown();
  }

  /// 解码一块瓦片。`bytes` 应已解压。
  ///
  /// 返回 `null` 表示**请求被取消**（瓦片已不在视野里），调用方直接丢掉即可。
  Future<MvtDecodedPayload?> decode({
    required Uint8List bytes,
    required int z,
    required int x,
    required int y,
    required double simplifyTolerance,
    required double minArea,
    required double minLength,
    double priority = 0,
  }) async {
    if (kIsWeb || useInline || _inlineFallback) {
      return buildMvtDecodedPayload(
        bytes: bytes,
        z: z,
        x: x,
        y: y,
        simplifyTolerance: simplifyTolerance,
        minArea: minArea,
        minLength: minLength,
      );
    }

    await _ensureStarted();
    if (!isRunning) {
      // worker 起不来（例如受限环境）：退化为内联，功能不受影响。
      return buildMvtDecodedPayload(
        bytes: bytes,
        z: z,
        x: x,
        y: y,
        simplifyTolerance: simplifyTolerance,
        minArea: minArea,
        minLength: minLength,
      );
    }

    final completer = Completer<MvtDecodedPayload?>();
    _queue.add(_QueuedDecode(
      id: _seq++,
      bytes: bytes,
      z: z,
      x: x,
      y: y,
      tolerance: simplifyTolerance,
      minArea: minArea,
      minLength: minLength,
      priority: priority,
      completer: completer,
    ));
    _pump();
    return completer.future;
  }

  /// 取消排队中、且不再需要的请求（已经发出去的那条无法撤回）。
  ///
  /// 快速旋转时视野会不断变化，队列里堆着的大多是"已经转过去的瓦片"。不取消的话
  /// 它们会把 worker 占满，前缘真正需要的瓦片反而排在后面——这就是"加载帧率低"
  /// 的直接来源。返回被取消的条数。
  int cancelStale(bool Function(int z, int x, int y) keep) {
    if (_queue.isEmpty) return 0;
    var dropped = 0;
    for (var i = _queue.length - 1; i >= 0; i--) {
      final item = _queue[i];
      if (keep(item.z, item.x, item.y)) continue;
      _queue.removeAt(i);
      if (!item.completer.isCompleted) item.completer.complete(null);
      dropped++;
    }
    return dropped;
  }

  Future<void> _ensureStarted() {
    if (isRunning) return Future<void>.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final rx = ReceivePort();
    _fromWorkers = rx;
    final handshakes = <Completer<void>>[];
    _sub = rx.listen((message) {
      if (message is (int, SendPort)) {
        final (index, send) = message;
        if (index >= 0 && index < _workers.length) {
          _workers[index].send = send;
        }
        if (index < handshakes.length && !handshakes[index].isCompleted) {
          handshakes[index].complete();
        }
        _pump();
        return;
      }
      _handleReply(message);
    });

    for (var i = 0; i < workerCount; i++) {
      final worker = _Worker(i);
      _workers.add(worker);
      final ready = Completer<void>();
      handshakes.add(ready);
      try {
        worker.isolate = await Isolate.spawn(
          _workerMain,
          (rx.sendPort, i),
          debugName: 'mvt-decode-$i',
          errorsAreFatal: false,
        );
      } catch (e) {
        debugPrint('[geo_map:mvt] worker #$i 启动失败: $e');
      }
    }

    // 至少有一个 worker 可用才算起来（不设 timeout：`Future.timeout` 会留下
    // Timer，widget 测试收尾时会报 "A Timer is still pending"）。
    await Future.any(handshakes.map((c) => c.future));
    if (!isRunning) {
      _inlineFallback = true;
      debugPrint('[geo_map:mvt] 没有可用的解码 worker，改为内联');
      _shutdown();
      return;
    }
    // 这里只等到**第一个** worker 握手（等全部会在某个 isolate 起不来时挂住），
    // 其余 worker 后续在 `_pump` 里自然接活，所以日志报目标数。
    debugPrint('[geo_map:mvt] 解码 worker 池已启动（目标 $workerCount）');
  }

  /// 给空闲的 worker 发请求：队列里 [priority] 最小的先走。
  void _pump() {
    if (_queue.isEmpty) return;
    for (final worker in _workers) {
      if (!worker.isIdle || _queue.isEmpty) continue;
      var best = 0;
      for (var i = 1; i < _queue.length; i++) {
        if (_queue[i].priority < _queue[best].priority) best = i;
      }
      final item = _queue.removeAt(best);
      worker.busyId = item.id;
      _inflight[item.id] = item.completer;
      worker.send!.send((
        item.id,
        item.bytes,
        item.z,
        item.x,
        item.y,
        item.tolerance,
        item.minArea,
        item.minLength,
      ));
    }
  }

  void _handleReply(Object? message) {
    if (message is! (int, Object?, Object?)) return;
    final (id, payload, error) = message;
    for (final worker in _workers) {
      if (worker.busyId == id) worker.busyId = null;
    }
    final completer = _inflight.remove(id);
    if (completer != null && !completer.isCompleted) {
      if (payload is MvtDecodedPayload) {
        completer.complete(payload);
      } else {
        completer.completeError(StateError('decode worker 失败: $error'));
      }
    }
    _pump();
  }

  void _shutdown() {
    for (final item in _queue) {
      if (!item.completer.isCompleted) item.completer.complete(null);
    }
    _queue.clear();
    for (final completer in _inflight.values) {
      if (!completer.isCompleted) completer.complete(null);
    }
    _inflight.clear();
    _sub?.cancel();
    _sub = null;
    _fromWorkers?.close();
    _fromWorkers = null;
    for (final worker in _workers) {
      worker.isolate?.kill(priority: Isolate.beforeNextEvent);
      worker.isolate = null;
      worker.send = null;
      worker.busyId = null;
    }
    _workers.clear();
    _inlineFallback = false;
  }

  /// 测试用：强制回收 worker。
  void debugShutdown() => _shutdown();
}

/// worker 入口：串行处理请求（几何活是 CPU 密集的，并行没有收益）。
void _workerMain((SendPort, int) args) {
  final (toMain, index) = args;
  final rx = ReceivePort();
  toMain.send((index, rx.sendPort));
  rx.listen((message) {
    if (message is! (int, Uint8List, int, int, int, double, double, double)) {
      return;
    }
    final (id, bytes, z, x, y, tolerance, minArea, minLength) = message;
    try {
      final payload = buildMvtDecodedPayload(
        bytes: bytes,
        z: z,
        x: x,
        y: y,
        simplifyTolerance: tolerance,
        minArea: minArea,
        minLength: minLength,
      );
      toMain.send((id, payload, null));
    } catch (e) {
      toMain.send((id, null, e.toString()));
    }
  });
}
