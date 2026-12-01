/// 共享瓦片缓存：引用计数、跨图层可见性、容量取最大值。
///
/// 这些是"同一 source 上叠两个 MvtVectorLayer"能共用一份解码结果的前提——
/// 也是最容易写错的地方（踢掉别人正在用的瓦片、容量被小的一方拖小）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/src/style/mvt_tile_store.dart';
import 'package:geo_map_core/geo_map_core.dart' show TileKey;

void main() {
  test('同一 source 两次 acquire 拿到同一实例，release 到 0 后从注册表消失', () {
    final source = Object();
    final a = MvtTileStore.acquire<Object>(source, cap: 64);
    final b = MvtTileStore.acquire<Object>(source, cap: 64);
    expect(identical(a, b), isTrue, reason: '应共享同一个 store');

    MvtTileStore.release(a);
    expect(MvtTileStore.debugStoreCount, greaterThanOrEqualTo(1),
        reason: 'refs 还没归零');

    MvtTileStore.release(b);
    // 归零后注册表里不再有这个 source（可能有别的测试留下的 store，按 key 判断）。
    final again = MvtTileStore.acquire<Object>(source, cap: 64);
    expect(identical(again, a), isFalse, reason: '应新建而非复用已释放的 store');
    MvtTileStore.release(again);
  });

  test('容量取消费者里的最大值', () {
    final source = Object();
    final a = MvtTileStore.acquire<Object>(source, cap: 64);
    final b = MvtTileStore.acquire<Object>(source, cap: 256);
    expect(a.cap, 256, reason: '不应被后注册的小容量拖小');
    expect(identical(a, b), isTrue);
    MvtTileStore.release(b);
    MvtTileStore.release(a);
  });

  test('isVisibleAnywhere 取所有消费者可见集合的并集', () {
    final store = MvtTileStore.acquire<Object>(Object(), cap: 8);
    final layerA = <TileKey>{const TileKey(3, 1, 1)};
    final layerB = <TileKey>{const TileKey(3, 2, 2)};
    store.visibleSets
      ..add(layerA)
      ..add(layerB);

    expect(store.isVisibleAnywhere(const TileKey(3, 1, 1)), isTrue);
    expect(store.isVisibleAnywhere(const TileKey(3, 2, 2)), isTrue);
    expect(store.isVisibleAnywhere(const TileKey(3, 9, 9)), isFalse);

    // 消费者退出后不再保护它的可见瓦片。
    store.visibleSets.remove(layerA);
    expect(store.isVisibleAnywhere(const TileKey(3, 1, 1)), isFalse);

    MvtTileStore.release(store);
  });

  test('notifyTileChanged 通知所有消费者', () {
    final store = MvtTileStore.acquire<Object>(Object(), cap: 8);
    var hits = 0;
    void listener() => hits++;
    store.addListener(listener);
    store.notifyTileChanged();
    expect(hits, 1);
    store.removeListener(listener);
    store.notifyTileChanged();
    expect(hits, 1, reason: '移除后不应再收到');
    MvtTileStore.release(store);
  });
}
