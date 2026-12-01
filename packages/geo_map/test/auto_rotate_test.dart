/// 自动旋转的 API 语义。
///
/// 这里只测控制器（不涉及 Ticker）：Ticker 只是把 `dt` 喂给
/// `advanceAutoRotate`，真正的策略都在控制器里，所以这些用例覆盖了
/// 「能不能开」「平面模式是否忽略」「转速与方向」「跨 ±180 归一化」「交互暂停」。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';
import 'package:latlong2/latlong.dart';

GeoMapController _globe() => GeoMapController(
      useGlobe: true,
      initialCenter: const LatLng(10, 170),
      initialZoom: 3,
    );

GeoMapController _flat() => GeoMapController(
      useGlobe: false,
      initialCenter: const LatLng(10, 170),
      initialZoom: 3,
    );

void main() {
  test('球体模式可以开启/关闭', () {
    final c = _globe();
    addTearDown(c.dispose);
    expect(c.isAutoRotating, isFalse);
    c.startAutoRotate();
    expect(c.isAutoRotating, isTrue);
    c.stopAutoRotate();
    expect(c.isAutoRotating, isFalse);
  });

  test('平面模式 startAutoRotate 是 no-op（没有绕轴旋转）', () {
    final c = _flat();
    addTearDown(c.dispose);
    c.startAutoRotate(speed: 20);
    expect(c.isAutoRotating, isFalse);
    expect(c.advanceAutoRotate(1), isFalse);
  });

  test('advance 按 度/秒 × dt 推进经度', () {
    final c = _globe();
    addTearDown(c.dispose);
    c.startAutoRotate(speed: 10);
    final before = c.center.longitude;
    expect(c.advanceAutoRotate(0.1), isTrue);
    expect(c.center.longitude, closeTo(before + 1, 1e-9));
  });

  test('负速度反向，0 速度不动但仍处于开启状态', () {
    final c = _globe();
    addTearDown(c.dispose);
    c.startAutoRotate(speed: -12);
    final before = c.center.longitude;
    c.advanceAutoRotate(0.25);
    expect(c.center.longitude, closeTo(before - 3, 1e-9));

    c.setAutoRotateSpeed(0);
    expect(c.isAutoRotating, isTrue);
    final held = c.center.longitude;
    expect(c.advanceAutoRotate(1), isFalse);
    expect(c.center.longitude, held);
  });

  test('跨 ±180 归一化，不会累加出 190', () {
    final c = _globe(); // 中心 170E
    addTearDown(c.dispose);
    c.startAutoRotate(speed: 60);
    c.advanceAutoRotate(0.25); // +15 → 185 → -175（dt 也会被截断到 0.25）
    expect(c.center.longitude, closeTo(-175, 1e-6));
  });

  test('异常大的 dt 被截断（掉帧后不会一次跳很远）', () {
    // 中心放在 0°，避免 ±180 归一化干扰断言。
    final c = GeoMapController(
      useGlobe: true,
      initialCenter: const LatLng(0, 0),
      initialZoom: 3,
    );
    addTearDown(c.dispose);
    c.startAutoRotate(speed: 60);
    c.advanceAutoRotate(1.0); // 1s × 60°/s = 60°，应被截成 0.25s × 60 = 15°
    expect(c.center.longitude, closeTo(15, 1e-6));
  });

  test('交互后暂停，延迟期内不推进', () {
    final c = _globe();
    addTearDown(c.dispose);
    c.autoRotateResumeDelay = const Duration(hours: 1);
    c.startAutoRotate(speed: 30);
    c.noteUserInteraction();
    expect(c.advanceAutoRotate(1), isFalse, reason: '刚交互过不应抢镜头');
  });

  test('速度按上限截断', () {
    final c = _globe();
    addTearDown(c.dispose);
    c.setAutoRotateSpeed(9999);
    expect(c.autoRotateSpeed, GeoMapController.maxAutoRotateSpeed);
  });
}
