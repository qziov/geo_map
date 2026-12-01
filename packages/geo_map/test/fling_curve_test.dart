/// 惯性曲线 + 手势层 fling 的行为测试。
///
/// 纯数学部分钉住"曲线形状"（单调、收敛、与采样率无关）；
/// widget 部分钉住"抬手后确实还在动、并且会自己停下来"。
library;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';
import 'package:latlong2/latlong.dart';

import 'package:geo_map/src/gesture/fling_curve.dart';

void main() {
  const curve = FlingCurve();

  group('FlingCurve', () {
    test('位移从 0 起、单调递增、收敛到 v0·τ 且不越界', () {
      const v0 = 2000.0;
      var previous = -1.0;
      for (var t = 0.0; t <= 2.0; t += 0.01) {
        final s = curve.distanceAt(v0, t);
        expect(s, greaterThanOrEqualTo(previous), reason: 't=$t 不应回退');
        expect(s, lessThanOrEqualTo(curve.totalDistance(v0) + 1e-9));
        previous = s;
      }
      // t 很大时应逼近理论上限。
      expect(curve.distanceAt(v0, 100), closeTo(curve.totalDistance(v0), 1e-6));
    });

    test('速度单调递减，且位移的数值导数 = 速度', () {
      const v0 = 1500.0;
      var previousV = double.infinity;
      for (var t = 0.0; t <= 1.5; t += 0.05) {
        final v = curve.velocityAt(v0, t);
        expect(v, lessThanOrEqualTo(previousV));
        previousV = v;
      }
      expect(curve.velocityAt(v0, 0), closeTo(v0, 1e-9));

      // d/dt s(t) ≈ v(t)，容差放到 1%：步长 1ms 的中心差分。
      const t = 0.4;
      const h = 0.001;
      final numeric =
          (curve.distanceAt(v0, t + h) - curve.distanceAt(v0, t - h)) / (2 * h);
      expect(numeric, closeTo(curve.velocityAt(v0, t), v0 * 0.01));
    });

    test('与采样率无关：60Hz 与 120Hz 在同一次采样时间上位移相同', () {
      const v0 = 2600.0;
      // 60Hz：第 30 帧 = 0.5s；120Hz：第 60 帧 = 0.5s。
      final at60 = curve.distanceAt(v0, 30 / 60);
      final at120 = curve.distanceAt(v0, 60 / 120);
      expect(at60, closeTo(at120, 1e-9));
    });

    test('起手阈值与限幅', () {
      expect(curve.shouldStart(599), isFalse);
      expect(curve.shouldStart(600), isTrue);
      expect(curve.shouldStart(double.nan), isFalse);
      expect(curve.clampVelocity(9000), curve.maxVelocity);
      expect(curve.clampVelocity(double.nan), 0);
    });

    test('durationToStop 有限且在合理区间', () {
      final d = curve.durationToStop(2000);
      expect(d, greaterThan(0.8));
      expect(d, lessThan(2.0));
      expect(curve.durationToStop(10), 0);
    });
  });

  group('GlobeGestureOverlay fling', () {
    testWidgets('快速拖动抬手后继续滑行，并自行停下', (tester) async {
      final controller = GeoMapController(
        useGlobe: true,
        initialCenter: const LatLng(0, 0),
        initialZoom: 3,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 400,
            height: 400,
            child: GlobeGestureOverlay(controller: controller),
          ),
        ),
      );
      controller.setViewport(const Size(400, 400));

      // 快速往右拖：8ms 一步、每步 24px ≈ 3000px/s。
      //
      // ⚠️ `moveBy` 的 `timeStamp` 默认是 `Duration.zero`，必须显式递增，
      // 否则 `VelocityTracker` 看到的全是同一时刻的事件 → 速度算成 0 →
      // `onScaleEnd` 拿到的 velocity 为 0，fling 根本不会启动。
      var ts = Duration.zero;
      final gesture = await tester.startGesture(const Offset(200, 200));
      for (var i = 0; i < 6; i++) {
        ts += const Duration(milliseconds: 8);
        await gesture.moveBy(const Offset(24, 0), timeStamp: ts);
        await tester.pump(const Duration(milliseconds: 8));
      }
      await gesture.up(timeStamp: ts + const Duration(milliseconds: 8));
      await tester.pump();

      final atRelease = controller.center.longitude;
      await tester.pump(const Duration(milliseconds: 120));
      final afterGlide = controller.center.longitude;
      expect(
        afterGlide,
        isNot(closeTo(atRelease, 1e-9)),
        reason: '抬手后应还有惯性位移',
      );

      // 等足够久，必须停下来（终速阈值）。
      await tester.pump(const Duration(milliseconds: 2000));
      final settled = controller.center.longitude;
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        controller.center.longitude,
        closeTo(settled, 1e-9),
        reason: '惯性应已结束',
      );
    });
  });
}
