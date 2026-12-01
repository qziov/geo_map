/// `PerfReportOverlay` 与其数据源 `PerfMetrics` 的冒烟测试。
///
/// 只验三件事：① 报表能在固定宽度下渲染出各行（不会 overflow）；
/// ② 各 `record*` 接口确实把 avg/max 算对；③ 关闭采集后 `start()` 返回 null
/// （调用点零分支的前提）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';

Widget _host(Widget child) => Directionality(
      textDirection: TextDirection.ltr,
      child: MaterialApp(home: Scaffold(body: child)),
    );

void main() {
  tearDown(PerfMetrics.reset);

  test('hilog 行是纯 ASCII 且带齐关键字段', () {
    PerfMetrics.reset();
    PerfMetrics.recordSelect(PerfMetrics.start());
    PerfMetrics.recordPaint(PerfMetrics.start());
    PerfMetrics.recordTiles(ready: 3, total: 4);
    PerfMetrics.recordCache(entries: 8, cap: 160);

    final line = PerfMetrics.hilogLine(fps: 58);
    expect(line.codeUnits.every((c) => c < 128), isTrue,
        reason: '中文运行时文案会触发 CJK 字体重复 mmap');
    for (final needle in [
      'fps=58',
      'sel=',
      'paint=',
      'jank=',
      'tiles=3/4',
      'cache=8/160',
      'win=2.0s',
    ]) {
      expect(line, contains(needle), reason: '缺少 $needle: $line');
    }
  });

  testWidgets('HUD 挂载后定时把报表写进日志', (tester) async {
    final logs = <String>[];
    PerfReportOverlay.logSink = logs.add;
    addTearDown(() => PerfReportOverlay.logSink = null);

    await tester.pumpWidget(
      _host(const SizedBox(width: 800, height: 600, child: PerfReportOverlay())),
    );
    expect(logs.where((l) => l.startsWith('[perf]')), isEmpty);
    await tester.pump(const Duration(seconds: 3));

    final perfLogs = logs.where((l) => l.startsWith('[perf]')).toList();
    expect(perfLogs, isNotEmpty, reason: 'HUD 应每 2 秒打一次 [perf]');
    expect(perfLogs.first, contains('fps='));
  });

  testWidgets('报表渲染出 FPS / paint / fetch / decode 各行', (tester) async {
    // 值必须在**第一帧之前**写好：报表的 `draw`/`tiles` 行是在 build 里直接读
    // 静态字段的，只有 FPS 依赖 500ms 结算。之前把它们放在 pumpWidget 之后，
    // 首帧渲染出来的还是 0，断言就找不到「占位 1」。
    PerfMetrics.reset();
    PerfMetrics.recordSqlite(PerfMetrics.start(), bytes: 2048);
    PerfMetrics.recordFetch(PerfMetrics.start());
    PerfMetrics.recordDecode(PerfMetrics.start());
    PerfMetrics.recordPaint(PerfMetrics.start());
    PerfMetrics.recordDraw(tiles: 5, placeholders: 1, vertices: 1200);
    PerfMetrics.recordCacheEviction(stillVisible: true);
    PerfMetrics.recordTiles(ready: 4, total: 6);
    PerfMetrics.recordCache(entries: 12, cap: 160);

    await tester.pumpWidget(
      _host(const SizedBox(width: 800, height: 600, child: PerfReportOverlay())),
    );

    // Ticker 每 500ms 才结算一次 FPS 并 setState。
    await tester.pump(const Duration(milliseconds: 550));

    // 用**补齐后的行标签**断言：光用 'sqlite' 也会命中脚注里的 'sqlite=...'。
    for (final needle in [
      'FPS     ',
      'paint   ',
      'draw    ',
      'sqlite  ',
      'fetch   ',
      'decode  ',
      'jank    ',
      'tiles   ',
    ]) {
      expect(
        find.textContaining(needle, findRichText: true),
        findsOneWidget,
        reason: '报表应含 $needle 一行',
      );
    }
    // 占位瓦片 > 0 时要显式写出来：这是"祖先整块画"的直接证据。
    // ⚠️ 报表里的运行时文案**必须是纯 ASCII**：中文会触发字体回退，引擎每次
    // 排版都重新 mmap CJK 字体文件，设备实测 `.ttf` 驻留页会涨到 22GB。
    expect(find.textContaining('ph=1', findRichText: true), findsOneWidget);
    // 淘汰里有可见瓦片，尾巴上要带 ⚠。
    expect(find.textContaining('⚠ev', findRichText: true), findsOneWidget);
    // 回归护栏：报表里不允许出现中文运行时文案。
    for (final label in ['占位', '帧', '累计', '主线程', '往返', '可见']) {
      expect(
        find.textContaining(label, findRichText: true),
        findsNothing,
        reason: '报表不应含中文运行时文案「$label」',
      );
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('PerfProbe 真的能量到子树 layout（防止探针静默失效）', (tester) async {
    PerfMetrics.reset();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PerfProbe(
          label: 'probe-test',
          child: const SizedBox(width: 10, height: 10),
        ),
      ),
    );
    expect(PerfMetrics.probeLayoutCount('probe-test'), greaterThan(0),
        reason: 'layout 探针必须真的被调用');
    expect(PerfMetrics.probeLayoutMs('probe-test'), greaterThanOrEqualTo(0));
  });

  testWidgets('禁用采集时 start() 返回 null', (tester) async {
    PerfMetrics.enabled = false;
    addTearDown(() => PerfMetrics.enabled = true);
    await tester.pumpWidget(
      _host(const SizedBox(width: 400, height: 300, child: PerfReportOverlay())),
    );
    expect(PerfMetrics.start(), isNull);
    await tester.pump(const Duration(milliseconds: 550));
    expect(tester.takeException(), isNull);
  });

  test('fetch/decode/paint 的 avg 与计数', () {
    PerfMetrics.reset();
    PerfMetrics.recordSqlite(PerfMetrics.start(), bytes: 100);
    PerfMetrics.recordFetch(PerfMetrics.start());
    PerfMetrics.recordDecode(PerfMetrics.start());
    PerfMetrics.recordPaint(PerfMetrics.start());

    expect(PerfMetrics.fetchCount, 1);
    expect(PerfMetrics.decodeCount, 1);
    expect(PerfMetrics.paintCount, 1);
    expect(PerfMetrics.fetchedBytes, 100);
    expect(PerfMetrics.sqliteCount, 1);

    PerfMetrics.recordDraw(tiles: 7, placeholders: 2, vertices: 900);
    expect(PerfMetrics.drawnTiles, 7);
    expect(PerfMetrics.drawnPlaceholders, 2);
    expect(PerfMetrics.drawnVertices, 900);

    PerfMetrics.recordCacheEviction(stillVisible: false);
    PerfMetrics.recordCacheEviction(stillVisible: true);
    expect(PerfMetrics.cacheEvictions, 2);
    expect(PerfMetrics.cacheEvictionsVisible, 1);
    // Stopwatch 实测值必然 >= 0，且 ms 口径下不会到秒级。
    expect(PerfMetrics.avgFetchMs, greaterThanOrEqualTo(0));
    expect(PerfMetrics.avgDecodeMs, lessThan(1000));
  });
}
