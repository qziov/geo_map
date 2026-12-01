/// Native resource ledger — 精确回答「哪一类 native 资源没释放、漏在哪」。
///
/// ## 为什么需要它
///
/// 之前的埋点只盯 `ui.Vertices` 与 `ui.ImageShader` 两类，结论是
/// `v=0`、`sh=48` 恒定，看起来"没泄漏"，但 native heap 仍在涨。原因是
/// **漏掉了大半类 native 资源**：
///
/// | 资源 | 有 `dispose()`？ | 释放方式 |
/// |---|---|---|
/// | `ui.Vertices` | 有 | 显式 dispose |
/// | `ui.ImageShader` | 有 | 显式 dispose |
/// | `ui.Image` | 有 | 显式 dispose |
/// | `ui.Picture` | 有 | 显式 dispose |
/// | `ui.Codec` | 有 | 显式 dispose |
/// | `ui.Paragraph` | 有 | 显式 dispose |
/// | `ui.ColorFilter` | **无** | 只能靠 GC finalizer |
/// | `ui.Path` | **无** | 只能靠 GC finalizer |
/// | `TextPainter` | 有（内部含 Paragraph） | 显式 dispose |
///
/// `ui.Path` / `ui.ColorFilter` 这类**没有 dispose()** 的资源，是 Dart GC 的
/// finalizer 负责回收。它们的 native 内存对 Dart GC 不可见 → GC 看不到压力
/// → 不触发回收 → native heap 一路涨。这正是「Dart 堆稳定、native 堆斜坡」
/// 的成因。
///
/// ## 这个账本怎么定位问题
///
/// 每类资源都记三个数：
///
/// * `created`  —— 创建次数
/// * `released` —— 显式 dispose 次数（没有 dispose 的资源恒为 0）
/// * `live`     —— `created - released`，即"还活着"的估算
///
/// 对**有 dispose** 的资源：`live` 单调增长 = 真的漏了 dispose，位置就在埋点处。
///
/// 对**只能靠 GC** 的资源：`live` 增长说明 GC 没跟上。此时看 `created` 的
/// 增速 —— 增速越高，GC finalizer 越来不及回收。
///
/// ## 用法
///
/// ```dart
/// final vertices = ui.Vertices.raw(...);
/// ResourceLedger.created(ResourceKind.vertices, 'tile_geometry.drawTile');
/// // ... 用完
/// vertices.dispose();
/// ResourceLedger.released(ResourceKind.vertices, 'tile_geometry.drawTile');
/// ```
///
/// 打报告：[ResourceLedger.report]，或用 [ResourceLedger.startAutoReport]
/// 每 N 秒自动打一次。
library;

import 'dart:async';
import 'dart:developer' as developer;

/// 一类 native 资源。
enum ResourceKind {
  /// `ui.Vertices` —— 有 dispose。
  vertices('Vertices', true),

  /// `ui.ImageShader` —— 有 dispose。
  imageShader('ImageShader', true),

  /// `ui.Image` —— 有 dispose。
  image('Image', true),

  /// `ui.Picture` —— 有 dispose。
  picture('Picture', true),

  /// `ui.Codec` —— 有 dispose。
  codec('Codec', true),

  /// `ui.Paragraph` —— 有 dispose。
  paragraph('Paragraph', true),

  /// `TextPainter` —— 有 dispose（内部持有 Paragraph）。
  textPainter('TextPainter', true),

  /// `ui.Path` —— **没有 dispose**，只能靠 GC finalizer。
  path('Path', false),

  /// `ui.ColorFilter` —— **没有 dispose**，只能靠 GC finalizer。
  colorFilter('ColorFilter', false);

  const ResourceKind(this.label, this.hasDispose);

  /// 展示用名字。
  final String label;

  /// 该资源是否提供显式 `dispose()`。
  final bool hasDispose;
}

/// 一条「资源 + 埋点位置」的计数。
class _SiteCounter {
  _SiteCounter(this.site);

  /// 埋点位置（哪个文件哪一行创建的资源）。
  final String site;

  int created = 0;
  int released = 0;

  /// GC 回收次数（只对没有 `dispose()` 的资源有意义）。
  ///
  /// 靠 [Finalizer] 观测：对象被 GC 回收、native 内存随之释放时回调一次。
  int gcCollected = 0;

  /// 上一次采样时的 created，用于算增速。
  int lastCreated = 0;

  /// 上一次采样时的 released。
  int lastReleased = 0;

  /// 上一次采样时的 gcCollected。
  int lastGcCollected = 0;
}

/// Native 资源账本。
class ResourceLedger {
  ResourceLedger._();

  /// 全局单例。
  static final ResourceLedger instance = ResourceLedger._();

  /// 总开关。关掉后所有记录方法立刻返回，几乎零开销。
  static bool enabled = true;

  /// 是否把明细打到 `developer.log`（hilog 里可见）。
  static bool verbose = false;

  static final Map<ResourceKind, Map<String, _SiteCounter>> _counters = {};

  /// 观测「没有 dispose() 的资源何时被 GC 回收」。
  ///
  /// [Finalizer] 在对象被回收时回调一次 —— 那一刻 engine 的 native finalizer
  /// 也会释放对应的 native 内存。所以这个计数**就是**真实的回收数：
  ///
  /// * `created - gcCollected` = 仍然可达、native 内存仍然占着的对象数
  ///   → 这就是真正的泄漏量，而且精确到创建点。
  /// * 对有 `dispose()` 的资源，`created - released` 才是真泄漏量。
  static final Finalizer<String> _gcFinalizer = Finalizer<String>(_onGcCollected);

  static Timer? _autoTimer;
  static int _lastReportMs = 0;

  static void _onGcCollected(String token) {
    // token 形如 'path|mvt.fillPath'
    final sep = token.indexOf('|');
    if (sep < 0) return;
    final kindName = token.substring(0, sep);
    final site = token.substring(sep + 1);
    final kind = ResourceKind.values.firstWhere(
      (k) => k.name == kindName,
      orElse: () => ResourceKind.path,
    );
    final bySite = _counters[kind];
    final counter = bySite?[site];
    if (counter != null) counter.gcCollected++;
  }

  /// 记录一次创建。
  ///
  /// [site] 必须能唯一指出创建位置（例如 `'tile_geometry.drawTile'`），
  /// 这样报告能直接告诉你是哪一行在漏。
  ///
  /// 对**没有 dispose()** 的资源（[ResourceKind.path] /
  /// [ResourceKind.colorFilter]），请把创建出来的对象传进 [instance]，
  /// 账本会挂一个 [Finalizer] 观测它何时被 GC 回收 —— 这是唯一能证明
  /// 「native 内存确实还回去了」的证据。
  static void created(
    ResourceKind kind,
    String site, [
    Object? instance,
  ]) {
    if (!enabled) return;
    final bySite = _counters.putIfAbsent(kind, () => <String, _SiteCounter>{});
    final counter = bySite.putIfAbsent(site, () => _SiteCounter(site));
    counter.created++;
    if (!kind.hasDispose && instance != null) {
      try {
        _gcFinalizer.attach(instance, '${kind.name}|$site');
      } catch (_) {
        // 某些平台不支持给该对象挂 finalizer；忽略即可（只是少了回收观测）。
      }
    }
    if (verbose) {
      developer.log('+${kind.label} $site', name: 'geo_map.res');
    }
  }

  /// 记录一次显式释放。
  ///
  /// 对 [ResourceKind.hasDispose] 为 false 的资源调用它没有意义（那些资源
  /// 本来就没有 `dispose()`），但仍然记录，方便看「本来就没有释放路径」。
  static void released(ResourceKind kind, String site) {
    if (!enabled) return;
    final bySite = _counters[kind];
    if (bySite == null) return;
    final counter = bySite[site];
    if (counter == null) return;
    counter.released++;
    if (verbose) {
      developer.log('-${kind.label} $site', name: 'geo_map.res');
    }
  }

  /// 清空所有计数（做 A/B 前先归零）。
  static void reset() {
    for (final bySite in _counters.values) {
      for (final counter in bySite.values) {
        counter.created = 0;
        counter.released = 0;
        counter.gcCollected = 0;
        counter.lastCreated = 0;
        counter.lastReleased = 0;
        counter.lastGcCollected = 0;
      }
    }
    _lastReportMs = 0;
  }

  /// 生成一份人类可读的报告。
  ///
  /// 报告按「疑似泄漏」排序：**live 增长最快**的排最前。每一行给出
  /// 创建点、创建次数、释放次数、存活数与增速。
  static String report({bool resetAfter = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed =
        _lastReportMs == 0 ? 0 : (now - _lastReportMs) / 1000.0;
    _lastReportMs = now;

    final rows = <_Row>[];
    for (final kind in ResourceKind.values) {
      final bySite = _counters[kind];
      if (bySite == null) continue;
      for (final counter in bySite.values) {
        if (counter.created == 0 && counter.released == 0) continue;

        // 「存活」= 有 dispose 的算 created-released；没有 dispose 的算
        // created-gcCollected（GC 回收时 finalizer 已经把 native 内存还回去了）。
        final live = kind.hasDispose
            ? counter.created - counter.released
            : counter.created - counter.gcCollected;

        final dCreated = counter.created - counter.lastCreated;
        final dReleased = counter.released - counter.lastReleased;
        final dCollected = counter.gcCollected - counter.lastGcCollected;
        counter.lastCreated = counter.created;
        counter.lastReleased = counter.released;
        counter.lastGcCollected = counter.gcCollected;

        rows.add(_Row(
          kind: kind,
          site: counter.site,
          created: counter.created,
          released: counter.released,
          gcCollected: counter.gcCollected,
          live: live,
          rate: elapsed <= 0 ? 0 : dCreated / elapsed,
          deltaLive: kind.hasDispose
              ? dCreated - dReleased
              : dCreated - dCollected,
        ));
      }
    }

    rows.sort((a, b) {
      final byDelta = b.deltaLive.compareTo(a.deltaLive);
      if (byDelta != 0) return byDelta;
      return b.live.compareTo(a.live);
    });

    final sb = StringBuffer();
    sb.writeln('── native resource ledger '
        '(${elapsed <= 0 ? 'first' : '${elapsed.toStringAsFixed(1)}s'}) ──');
    if (rows.isEmpty) {
      sb.writeln('  (no records)');
    } else {
      for (final row in rows.take(24)) {
        final tag = row.kind.hasDispose ? '' : ' [GC-only]';
        final freed = row.kind.hasDispose
            ? 'released=${row.released.toString().padLeft(9)}'
            : 'gc=${row.gcCollected.toString().padLeft(9)}';
        sb.writeln('  ${row.kind.label.padRight(12)} '
            '${row.site.padRight(34)} '
            'live=${row.live.toString().padLeft(8)} '
            'created=${row.created.toString().padLeft(9)} '
            '$freed '
            '${row.rate.toStringAsFixed(1)}/s$tag');
      }
      // 汇总：疑似泄漏的类别。
      final suspects = <String>[];
      for (final row in rows) {
        if (row.deltaLive > 0) {
          suspects.add('${row.kind.label}@${row.site}(+${row.deltaLive})');
        }
      }
      if (suspects.isEmpty) {
        sb.writeln('  => no resource class is growing');
      } else {
        sb.writeln('  => GROWING: ${suspects.take(6).join(', ')}');
      }
      // GC-only 类别额外提示：它们只能靠 finalizer 回收。
      final gcOnly = rows.where((r) => !r.kind.hasDispose && r.live > 0);
      if (gcOnly.isNotEmpty) {
        final top = gcOnly.take(3).map(
              (r) => '${r.site}(live=${r.live}, ${r.rate.toStringAsFixed(0)}/s)',
            );
        sb.writeln('  => GC-only outstanding: ${top.join(', ')}');
      }
    }
    if (resetAfter) reset();
    return sb.toString();
  }

  /// 每 [interval] 秒自动打一次报告。
  static void startAutoReport({
    Duration interval = const Duration(seconds: 5),
    void Function(String)? sink,
  }) {
    _autoTimer?.cancel();
    _autoTimer = Timer.periodic(interval, (_) {
      final text = report();
      if (sink != null) {
        sink(text);
      } else {
        developer.log(text, name: 'geo_map.ledger');
      }
    });
  }

  /// 停止自动报告。
  static void stopAutoReport() {
    _autoTimer?.cancel();
    _autoTimer = null;
  }
}

class _Row {
  _Row({
    required this.kind,
    required this.site,
    required this.created,
    required this.released,
    required this.gcCollected,
    required this.live,
    required this.rate,
    required this.deltaLive,
  });

  final ResourceKind kind;
  final String site;
  final int created;
  final int released;
  final int gcCollected;
  final int live;
  final double rate;

  /// 本采样窗口内 live 的净增长。
  final int deltaLive;
}
