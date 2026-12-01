/// 惯性滑行的位移曲线——指数衰减的**解析解**。
///
/// 为什么不用「每 tick 乘一个衰减系数」：那种写法把衰减绑在**帧数**上，掉一帧
/// 曲线形状就变；再叠上 `Timer.periodic` 不受 vsync 约束，就成了松手后的顿挫。
///
/// 这里把位移写成时间的闭式解：
///
/// ```
/// v(t) = v0 · e^(−t/τ)
/// s(t) = v0 · τ · (1 − e^(−t/τ))      累计位移，t→∞ 时收敛到 v0·τ
/// ```
///
/// 帧只负责在某个 `t` 上**采样**，所以与刷新率无关：60/90/120 Hz 拿到的是同一条
/// 曲线，帧晚了只是采样点变稀，不会改变总位移、终速与减速形状。
///
/// 纯数学，不碰 Ticker / 控制器，因此可以单独用单元测试钉住
/// （见 `test/fling_curve_test.dart`）。
library;

import 'dart:math' as math;

class FlingCurve {
  const FlingCurve({
    this.timeConstant = 0.30,
    this.minVelocity = 600,
    this.stopVelocity = 40,
    this.maxVelocity = 4000,
  });

  /// 速度衰减的时间常数（秒）。越大滑得越远；0.30 约等于移动端惯用的 fling 摩擦。
  final double timeConstant;

  /// 起手速度阈值（px/s）：低于它不启动惯性，避免"抖一下就滑走"。
  final double minVelocity;

  /// 终速阈值（px/s）：衰减到此值即结束，避免拖一条看不见的长尾。
  final double stopVelocity;

  /// 起手速度上限（px/s）：一甩跨半球的观感很差，也容易触发大量瓦片请求。
  final double maxVelocity;

  /// 这次抬手是否值得滑行。
  bool shouldStart(double speed) => speed.isFinite && speed >= minVelocity;

  /// 限幅后的起手速度。
  double clampVelocity(double speed) =>
      speed.isFinite ? speed.clamp(0.0, maxVelocity) : 0.0;

  /// 从起手到 [t] 秒时，累计滑行的像素距离（单调递增、上凸）。
  double distanceAt(double v0, double t) {
    if (t <= 0) return 0;
    return v0 * timeConstant * (1 - math.exp(-t / timeConstant));
  }

  /// [t] 秒时的瞬时速度（单调递减）。
  double velocityAt(double v0, double t) =>
      t <= 0 ? v0 : v0 * math.exp(-t / timeConstant);

  /// 理论上限位移（t→∞）。用于估算或断言，不参与逐帧计算。
  double totalDistance(double v0) => v0 * timeConstant;

  /// 速度衰减到 [stopVelocity] 所需的秒数。
  double durationToStop(double v0) {
    if (v0 <= stopVelocity) return 0;
    return timeConstant * math.log(v0 / stopVelocity);
  }
}
