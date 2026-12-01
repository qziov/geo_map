/// 解码 worker 的往返测试（真实异步，不走 fake-async）。
///
/// 这里只验「常驻 isolate 能起来、能把 payload 传回来、能复用、能回收」——
/// 几何正确性由 `mvt_vector_layer_test`（内联路径）与 core 的 bucket 测试覆盖，
/// 两条路径调的是同一个 `buildMvtDecodedPayload`。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/src/style/mvt_decode_pool.dart';

void main() {
  test('worker 往返解码：payload 可跨 isolate 传输，且 worker 复用', () async {
    final pool = MvtDecodePool.instance;
    pool.acquire();
    addTearDown(pool.release);

    // 空字节解码出空瓦片：够验证通道，不依赖任何 fixture。
    final first = await pool.decode(
      bytes: Uint8List(0),
      z: 3,
      x: 1,
      y: 2,
      simplifyTolerance: 0,
      minArea: 0,
      minLength: 0,
    );
    expect(first, isNotNull);
    expect(first!.z, 3);
    expect(first.x, 1);
    expect(first.y, 2);
    expect(first.fills, isEmpty);
    expect(first.lines, isEmpty);
    expect(pool.isRunning, isTrue, reason: '第一次解码应把 worker 拉起来');

    final second = await pool.decode(
      bytes: Uint8List(0),
      z: 4,
      x: 2,
      y: 3,
      simplifyTolerance: 0,
      minArea: 0,
      minLength: 0,
    );
    expect(second?.z, 4);
    expect(pool.isRunning, isTrue, reason: '第二次应复用同一个 worker');
    expect(pool.pendingRequests, 0);
  });

  test('引用计数归零后 worker 被回收', () async {
    final pool = MvtDecodePool.instance;
    pool.acquire();
    await pool.decode(
      bytes: Uint8List(0),
      z: 1,
      x: 0,
      y: 0,
      simplifyTolerance: 0,
      minArea: 0,
      minLength: 0,
    );
    expect(pool.isRunning, isTrue);
    pool.release();
    expect(pool.isRunning, isFalse, reason: 'release 到 0 应杀掉 isolate');
  });

  test('排队时按 priority 取最小者（离屏心近的插队）', () async {
    final pool = MvtDecodePool.instance;
    pool.acquire();
    addTearDown(pool.release);

    // 优先级只决定**派发**顺序；多 worker 会并行完成，所以这里锁到 1 个 worker。
    final previousWorkers = pool.workerCount;
    pool.workerCount = 1;
    addTearDown(() => pool.workerCount = previousWorkers);

    // 第一条会立刻发出（worker 空闲），后面两条必须排队；第三条优先级更高，
    // 应该在第一条完成后**插到**第二条前面。
    final order = <int>[];
    final futures = <Future<void>>[
      pool
          .decode(bytes: Uint8List(0), z: 50, x: 0, y: 0,
              simplifyTolerance: 0, minArea: 0, minLength: 0, priority: 5)
          .then((_) => order.add(50)),
      pool
          .decode(bytes: Uint8List(0), z: 30, x: 0, y: 0,
              simplifyTolerance: 0, minArea: 0, minLength: 0, priority: 3)
          .then((_) => order.add(30)),
      pool
          .decode(bytes: Uint8List(0), z: 10, x: 0, y: 0,
              simplifyTolerance: 0, minArea: 0, minLength: 0, priority: 0)
          .then((_) => order.add(10)),
    ];
    await Future.wait(futures);
    expect(order, [50, 10, 30], reason: '第一条先发；之后 priority 小的插队');
  });

  test('cancelStale 丢弃不在视野里的排队请求（返回 null）', () async {
    final pool = MvtDecodePool.instance;
    pool.acquire();
    addTearDown(pool.release);
    final previousWorkers = pool.workerCount;
    pool.workerCount = 1;
    addTearDown(() => pool.workerCount = previousWorkers);

    // 先预热：`decode` 是 async 的，入队发生在 `await _ensureStarted()` 之后，
    // 所以要先把 worker 拉起来，后面的请求才会立刻进队列。
    await pool.decode(
      bytes: Uint8List(0),
      z: 1,
      x: 0,
      y: 0,
      simplifyTolerance: 0,
      minArea: 0,
      minLength: 0,
    );

    // 一次塞 40 条：1 条在飞，其余排队（单 worker 串行，一次消息往返至少一个事件循环）。
    final futures = <Future<MvtDecodedPayload?>>[
      for (var i = 0; i < 40; i++)
        pool.decode(
          bytes: Uint8List(0),
          z: 100 + i,
          x: 0,
          y: 0,
          simplifyTolerance: 0,
          minArea: 0,
          minLength: 0,
        ),
    ];
    // 排空微任务，让 `decode` 里的 await 全部走到入队。
    await Future<void>.value();

    // 只留 z == 100（第一条），其余应被取消。
    final dropped = pool.cancelStale((z, x, y) => z == 100);
    expect(dropped, greaterThan(0), reason: '应取消排队中的请求');

    final results = await Future.wait(futures);
    expect(results.where((r) => r == null).length, dropped,
        reason: '被取消的请求应以 null 完成');
  });

  test('workerCount 生效：多 worker 一起接活', () async {
    final pool = MvtDecodePool.instance;
    pool.acquire();
    addTearDown(pool.release);
    final previousWorkers = pool.workerCount;
    pool.workerCount = 3;
    addTearDown(() => pool.workerCount = previousWorkers);

    await Future.wait([
      for (var i = 0; i < 3; i++)
        pool.decode(
          bytes: Uint8List(0),
          z: i + 1,
          x: 0,
          y: 0,
          simplifyTolerance: 0,
          minArea: 0,
          minLength: 0,
        ),
    ]);
    expect(pool.activeWorkers, greaterThanOrEqualTo(2),
        reason: '默认应起多个 worker；只有 1 个说明 spawn 失败退化了');
  });

  test('useInline 时不启 worker', () async {
    final pool = MvtDecodePool.instance;
    MvtDecodePool.useInline = true;
    addTearDown(() => MvtDecodePool.useInline = false);

    final payload = await pool.decode(
      bytes: Uint8List(0),
      z: 2,
      x: 0,
      y: 1,
      simplifyTolerance: 0,
      minArea: 0,
      minLength: 0,
    );
    expect(payload?.z, 2);
    expect(pool.isRunning, isFalse);
  });
}
