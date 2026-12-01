/// 性能报表叠加层：FPS + 单帧 build/raster + MVT 绘制 + 瓦片 fetch/decode。
///
/// 与只显示一个数字的 `FpsOverlay` 的关系：那个用来看「整体流不流畅」，这个用来
/// **定位瓶颈在哪一段**。矢量瓦片调优通常关心三件事，这里逐行给出：
///
/// - `build` / `raster`：帧的 Dart 构建与光栅化耗时（引擎 [FrameTiming] 口径）。
///   平台不上报时退化为 `dart ~`（帧内 build+layout+paint 的 Dart 侧估算）。
/// - `paint`：MVT 矢量图层的 `CustomPainter.paint` CPU 耗时——调优主战场。
/// - `fetch` / `decode`：瓦片取字节（sqlite 读 + gzip，**主线程**，会卡帧）与
///   pbf 解析（worker isolate，不卡帧但决定瓦片多久能画出来）。
///
/// 用它自己也会产生帧：内部 Ticker 每帧计一次数（否则空闲时无帧可测）。所以
/// 报表里的 FPS 是「管线当前能跑到的上限」，而不是「用户实际感知的帧率」。
library;

import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../diagnostics/perf_metrics.dart';

class PerfReportOverlay extends StatefulWidget {
  const PerfReportOverlay({
    this.alignment = Alignment.topRight,
    this.padding = const EdgeInsets.all(12),
    this.width = 296,
    super.key,
  });

  /// 报表在地图内的对齐位置。
  final AlignmentGeometry alignment;

  /// 距对齐边的内边距。
  final EdgeInsetsGeometry padding;

  /// 报表宽度（等宽字体下约 40 列）。
  final double width;

  /// 日志出口。默认 `debugPrint`（OHOS 上进 hilog）；测试可替换以断言。
  static void Function(String line)? logSink;

  @override
  State<PerfReportOverlay> createState() => _PerfReportOverlayState();
}

class _PerfReportOverlayState extends State<PerfReportOverlay>
    with SingleTickerProviderStateMixin {
  static const Color _dim = Color(0xFF8B949E);
  static const Color _ok = Color(0xFF3FB950);
  static const Color _warn = Color(0xFFD29922);
  static const Color _bad = Color(0xFFF85149);
  static const Color _key = Color(0xFF79C0FF);

  /// 把 HUD 同口径的报表定时写进 hilog，供真机外部采样。
  ///
  /// HUD 只画在屏幕上，自动化采样拿不到；2 秒一次足够做 A/B，开销可忽略。
  /// 日志前缀 `[perf]` 与示例里的 `[mem]` / `[res]` 分开，便于过滤。
  static const Duration _logInterval = Duration(seconds: 2);

  late final Ticker _ticker;
  Timer? _logTimer;
  int _frames = 0;
  int _fps = 0;
  late DateTime _windowStart;

  @override
  void initState() {
    super.initState();
    PerfMetrics.attach();
    _windowStart = DateTime.now();
    _ticker = createTicker(_onTick)..start();
    _logTimer = Timer.periodic(_logInterval, (_) {
      final line = '[perf] ${PerfMetrics.hilogLine(fps: _fps)}';
      final sink = PerfReportOverlay.logSink;
      if (sink != null) {
        sink(line);
      } else {
        debugPrint(line);
      }
    });
  }

  void _onTick(Duration _) {
    _frames++;
    final elapsedMs = DateTime.now().difference(_windowStart).inMilliseconds;
    if (elapsedMs >= 500) {
      _fps = (_frames * 1000 / elapsedMs).round();
      _frames = 0;
      _windowStart = DateTime.now();
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _logTimer?.cancel();
    _ticker.dispose();
    PerfMetrics.detach();
    super.dispose();
  }

  /// 按「占帧预算多少」上色：低于 [goodMs] 算好，超过 [badMs] 算坏。
  ///
  /// 各段的预算不同，不能用一套阈值：一帧 16.7ms 里，build + raster 就该占掉
  /// 大半，而一次 fetch/decode 只允许占几毫秒（它和帧不是一对一关系）。
  Color _byBudget(double ms, {double goodMs = 8, double badMs = 16.7}) {
    if (ms <= goodMs) return _ok;
    if (ms <= badMs) return _warn;
    return _bad;
  }

  Color get _fpsColor {
    if (_fps >= 55) return _ok;
    if (_fps >= 30) return _warn;
    return _bad;
  }

  @override
  Widget build(BuildContext context) {
    final platform = PerfMetrics.hasPlatformTimings;
    final frames = PerfMetrics.frameCount;
    final rows = <Widget>[];

    void row(String label, String value, Color valueColor, {String? tail}) {
      rows.add(Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Text.rich(
          TextSpan(children: [
            TextSpan(
              text: label.padRight(8),
              style: const TextStyle(color: _key),
            ),
            TextSpan(
              text: value,
              style: TextStyle(color: valueColor, fontWeight: FontWeight.w600),
            ),
            if (tail != null)
              TextSpan(text: tail, style: const TextStyle(color: _dim)),
          ]),
          style: const TextStyle(
            fontSize: 11,
            height: 1.35,
            fontFamily: 'monospace',
            color: Color(0xFFE6EDF3),
          ),
        ),
      ));
    }

    String ms(double v) => v.toStringAsFixed(1);

    /// 窗口内没样本时显示 `—`，不要让一个陈旧的 0.0 冒充"当前"。
    ///
    /// [count] 必须是**窗口内**样本数：传累计次数的话，样本早已过期的空窗口会
    /// 显示成 `0.0 / 0.0`（设备上就出现过 `sqlite 0.0/0.0 ×75` 这种鬼数）。
    String pair(double avg, double max, int count) =>
        count == 0 ? '—' : '${ms(avg)} / ${ms(max)} ms';

    // 第 1 行：帧率 + 整帧耗时 + 交互态。
    final frameMs = platform
        ? PerfMetrics.avgTotalMs
        : PerfMetrics.avgDartFrameMs;
    row(
      'FPS',
      '$_fps'.padRight(5),
      _fpsColor,
      tail: '  ${ms(frameMs)}ms  ${PerfMetrics.interacting ? 'drag' : 'idle'}',
    );

    if (platform) {
      row('build', pair(PerfMetrics.avgBuildMs, PerfMetrics.maxBuildMs,
          PerfMetrics.frameCount), _byBudget(PerfMetrics.avgBuildMs),
          // sel = 选片 + 回退解析的耗时，是 build 里除 paint 之外的那块。
          tail: '  n=${PerfMetrics.frameCount}'
              '${PerfMetrics.selectCount > 0 ? ' · sel ${ms(PerfMetrics.avgSelectMs)}' : ''}');
      row('raster', pair(PerfMetrics.avgRasterMs, PerfMetrics.maxRasterMs,
          PerfMetrics.frameCount), _byBudget(PerfMetrics.avgRasterMs),
          tail: '  avg/max');
    } else {
      row('dart ~', pair(PerfMetrics.avgDartFrameMs,
          PerfMetrics.maxDartFrameMs, PerfMetrics.frameCount),
          _byBudget(PerfMetrics.avgDartFrameMs),
          tail: '  build+layout+paint');
    }

    // layout 探针：每棵被 `PerfProbe` 包住的子树的 layout 耗时。
    //
    // 这是**没有 DevTools 时定位"看不见的十几毫秒"的主力**——`build` 减掉
    // build/paint/mesh 之后剩下的，绝大多数都在这里（典型是文本排版）。
    //
    // ⚠️ 这些探针是**嵌套**的（`page` ⊃ `map` ⊃ `tiles`/`mvt`），数字不能相加，
    // 要按包含关系看：外层大 → 继续往里看哪个内层占了大头。
    final probes = PerfMetrics.probeLabels.toList();
    if (probes.isNotEmpty) {
      final text = probes
          .map((l) => '$l ${ms(PerfMetrics.probeLayoutMs(l))}')
          .join(' · ');
      row('lay', text, _byBudget(
        PerfMetrics.probeLayoutMs(probes.first),
        goodMs: 2,
        badMs: 6,
      ));
    }

    // HUD 里"跟着相机变"的那行文本的构建耗时。
    //
    // 拆分前 HUD 把整段配置说明（几十行 CJK）和相机行放在同一个 `Text.rich` 里，
    // 每帧相机一变就整段重排；现在只剩 1 行跟着变，这个数应该很小。
    if (PerfMetrics.hudCount > 0) {
      row(' hud', ms(PerfMetrics.avgHudMs),
          _byBudget(PerfMetrics.avgHudMs, goodMs: 0.5, badMs: 2),
          tail: '  camera line only');
    }

    // paint：窗口内没重绘就是 `—`（画布没动，谈"每次 paint 多贵"没有意义）。
    row(
      'paint',
      pair(PerfMetrics.avgPaintMs, PerfMetrics.maxPaintMs,
          PerfMetrics.paintCount),
      _byBudget(PerfMetrics.avgPaintMs, goodMs: 4, badMs: 10),
      tail: '  ${PerfMetrics.paintCount}f '
          '${PerfMetrics.paintsPerSecond.toStringAsFixed(0)}/s',
    );

    // mesh：栅格层的 Dart 侧投影（每瓦片 projectMesh + Vertices）。
    row(
      'mesh',
      pair(PerfMetrics.avgMeshMs, PerfMetrics.maxMeshMs,
          PerfMetrics.meshWindowCount),
      _byBudget(PerfMetrics.avgMeshMs, goodMs: 3, badMs: 8),
      tail: '  ${PerfMetrics.meshWindowCount}f mesh',
    );

    // draw：本帧实际画了多少块、其中多少块是"占位祖先"、多少填充顶点。
    //
    // 三个数一起看才能定位问题：
    //  * `块` 明显大于就绪瓦片数 → 选片/去重有问题（画到屏外）；
    //  * `占位 > 0` 且顶点数暴涨 → 祖先在**整块**画，只为补几个洞（主要浪费）；
    //  * 顶点数应当与「就绪瓦片数」大致成正比，偏离就是线索。
    final kVertices = PerfMetrics.drawnVertices >= 1000
        ? '${(PerfMetrics.drawnVertices / 1000).toStringAsFixed(1)}k'
        : '${PerfMetrics.drawnVertices}';
    row(
      'draw',
      '${PerfMetrics.drawnTiles}t'.padRight(7),
      PerfMetrics.drawnPlaceholders > 0 ? _warn : _ok,
      // `层` = 本帧 MVT 绘制次数。>1 说明挂了多个 MvtVectorLayer（例如国界模式
      // 下 underlay + 交互层），两份缓存、两次解码、两次绘制。
      tail: '  ph=${PerfMetrics.drawnPlaceholders} $kVertices v'
          ' l=${PerfMetrics.paintsThisFrame}',
    );

    // sqlite：主线程同步成本（真卡帧）；fetch：await 往返（含排队）。
    // 注意传的是**窗口内**样本数——用累计次数会让空窗口显示成 "0.0/0.0"。
    row(
      'sqlite',
      pair(PerfMetrics.avgSqliteMs, PerfMetrics.maxSqliteMs,
          PerfMetrics.sqliteWindowCount),
      _byBudget(PerfMetrics.avgSqliteMs, goodMs: 1, badMs: 4),
      tail: '  x${PerfMetrics.sqliteCount} main',
    );

    row(
      'fetch',
      pair(PerfMetrics.avgFetchMs, PerfMetrics.maxFetchMs,
          PerfMetrics.fetchWindowCount),
      _byBudget(PerfMetrics.avgFetchMs, goodMs: 2, badMs: 6),
      tail: '  x${PerfMetrics.fetchCount} rt',
    );

    row(
      'decode',
      pair(PerfMetrics.avgDecodeMs, PerfMetrics.maxDecodeMs,
          PerfMetrics.decodeWindowCount),
      _byBudget(PerfMetrics.avgDecodeMs, goodMs: 8, badMs: 25),
      tail: '  x${PerfMetrics.decodeCount} iso'
          '${PerfMetrics.decodeRepeats > 0 ? ' dup${PerfMetrics.decodeRepeats}' : ''}',
    );

    row(
      'jank',
      '${PerfMetrics.jankFrames}/$frames',
      PerfMetrics.jankFrames == 0 ? _ok : _warn,
      tail: '  >16.7ms',
    );

    final mb = PerfMetrics.fetchedBytes / (1024 * 1024);
    row(
      'tiles',
      '${PerfMetrics.tilesReady}/${PerfMetrics.tilesTotal}',
      PerfMetrics.tilesReady == PerfMetrics.tilesTotal ? _ok : _warn,
      tail: '  cache ${PerfMetrics.cacheEntries}/${PerfMetrics.cacheCap}'
          '  ${mb.toStringAsFixed(1)}MB'
          // 淘汰里有"仍在屏幕内"的，说明缓存在踢正在用的瓦片。
          '${PerfMetrics.cacheEvictionsVisible > 0 ? '  ⚠ev ${PerfMetrics.cacheEvictions}'
              '(${PerfMetrics.cacheEvictionsVisible}vis)' : ''}',
    );

    return IgnorePointer(
      child: Align(
        alignment: widget.alignment,
        child: Padding(
          padding: widget.padding,
          child: Container(
            width: widget.width,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xC8000000),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: const Color(0x33FFFFFF)),
            ),
            // 行数随诊断项增加，小屏（或测试里的 300px 高度）会溢出
            // RenderFlex；HUD 不需要严格布局，能滚动即可。
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ...rows,
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      // 窗口与口径必须写在脸上：这三个数（sqlite / fetch /
                      // decode）看着都是"毫秒"，含义完全不同。
                      'win ${(PerfMetrics.windowMs / 1000).toStringAsFixed(1)}s '
                      'sqlite=main fetch=rt decode=iso'
                      '${platform ? '' : '\n~ no FrameTiming, dart estimate'}',
                      style: const TextStyle(
                        fontSize: 9.5,
                        height: 1.3,
                        fontFamily: 'monospace',
                        color: _dim,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
