/// 按**瓦片源**共享的解码缓存。
///
/// ## 为什么需要
///
/// 一个页面可以同时挂多个 `MvtVectorLayer` 覆盖同一个 source——最典型的是
/// 「矢量国界底图（underlay）+ 交互式矢量层」：前者给海洋/陆地打底，后者让用户
/// 改样式。两个图层各自持有一份 `_decoded` 时：
///
/// * 同一块瓦片被 **fetch + decode 两遍**（设备实测报表出现 `层2`、
///   `decode ×1138` 而视野只有 82 块）；
/// * 两份缓存互相挤，容量 160/256 恒满，加剧淘汰抖动。
///
/// 这里把「解码结果 + 在途/失败/空瓦片等状态」提到 source 级别，两个图层共享：
/// 解码一次，各自按自己的样式画（样式不影响几何，LOD 参数只与 z 相关）。
///
/// ## 生命周期
///
/// 引用计数：每个图层 `MvtTileStore.acquire(source)`，`dispose` 时 `release`；
/// 归零就从注册表摘掉，缓存随之释放，不会在进程里越积越多。
///
/// ## 淘汰保护
///
/// 每个消费者（图层）把自己的「本帧可见集合」注册进来。淘汰时优先踢
/// **所有消费者都看不见**的瓦片——这正是之前抖动（踢掉可见瓦片 → 重新解码）
/// 的根因。
library;

import 'package:flutter/foundation.dart';
import 'package:geo_map_core/geo_map_core.dart' show TileKey;

/// 一个 source 的共享瓦片状态。
///
/// [T] 是"解码后的瓦片"类型（`_DecodedTile`）。做成泛型是为了让调用方拿到
/// **带类型**的 `decoded` 映射，而不必在每个使用点 cast。
class MvtTileStore<T extends Object> extends ChangeNotifier {
  MvtTileStore._(this.source, this.cap);

  /// 共享缓存的注册表（按 source **身份**）。
  ///
  /// 键类型用 `Object` 而不是 `GeoTileSource`：只为按 `==`/`hashCode` 查表，
  /// 不依赖源的具体类型，测试里可以塞任意哨兵对象。
  static final Map<Object, MvtTileStore<Object>> _stores = {};

  /// 当前注册的 source 数（测试/诊断用）。
  static int get debugStoreCount => _stores.length;

  /// 取用某个 source 的共享缓存，并 +1 引用。
  static MvtTileStore<T> acquire<T extends Object>(
    Object source, {
    required int cap,
  }) {
    final existing = _stores[source];
    if (existing != null) {
      existing._refs++;
      // 容量取所有消费者里最大的：一个图层想留 256，另一个 64，不该被拖小。
      if (cap > existing.cap) existing.cap = cap;
      return existing as MvtTileStore<T>;
    }
    final store = MvtTileStore<T>._(source, cap);
    _stores[source] = store;
    return store;
  }

  static void release(MvtTileStore<Object> store) {
    if (store._refs > 0) store._refs--;
    if (store._refs == 0) {
      _stores.remove(store.source);
      store.dispose();
    }
  }

  final Object source;

  /// 解码缓存上限（消费者里的最大值）。
  int cap;

  int _refs = 1;

  /// 已解码瓦片。
  final Map<TileKey, T> decoded = {};

  /// 在途请求。
  final Set<TileKey> pending = {};

  /// 何时可以重试。
  final Map<TileKey, DateTime> retryAfter = {};

  /// 失败次数（退避曲线用）。
  final Map<TileKey, int> failures = {};

  /// 最近一次失败的状态码（HUD 用）。
  final Map<TileKey, int?> failureStatus = {};

  /// 为补洞而拉取的祖先前代。
  final Set<TileKey> fallback = {};

  /// 源明确回答"不存在"的瓦片（404 / MBTiles 缺行）。
  final Set<TileKey> knownEmpty = {};

  /// 曾经解码成功过的瓦片（永不清理），用于统计"重复解码"。
  final Set<TileKey> everDecoded = {};

  /// 在途请求数（**跨图层共享**，避免两个图层各自压 6 个请求）。
  int inFlight = 0;

  /// 各消费者注册的「本帧可见集合」。
  final Set<Set<TileKey>> visibleSets = {};

  /// 是否被任一消费者看见。
  bool isVisibleAnywhere(TileKey key) {
    for (final set in visibleSets) {
      if (set.contains(key)) return true;
    }
    return false;
  }

  /// 瓦片状态有变（解码完成 / 失败 / 空），通知所有消费者重建。
  void notifyTileChanged() => notifyListeners();
}
