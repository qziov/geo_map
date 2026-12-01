/// 线/环的**几何抽稀**（Douglas-Peucker）与"小要素"判定，供 LOD 用。
///
/// 为什么放在解码路径：bucket 构建是每瓦片一次的，抽稀放在这里等于"一次成本"；
/// 放在绘制里就是"每帧成本"。这正是 MapLibre 在 bucket 阶段做简化的原因
/// （`subdivision` 与 `line_bucket` 都在 worker 里一次性完成）。
///
/// **容差的单位是 tile 空间的 `[0,1]`**。瓦片按定义总是 256 px 宽（球面上
/// `radius = 256·2^z/2π` 正好给出 256 px 的瓦片），所以 `0.4 / 256 ≈ 0.0016`
/// 就是"亚像素"级别——与 z 无关。overzoom（数据层级低于渲染层级）会把瓦片放大，
/// 调用方需要按 `2^(renderZ-dataZ)` 把容差相应缩小，见 `_DecodedTile`。
library;

import 'dart:math' as math;

import '../math/geo_geometry.dart' show Vec2;

/// Douglas-Peucker，返回**新列表**（首尾一定保留）。
List<Vec2> simplifyPolyline(List<Vec2> points, double tolerance) {
  final n = points.length;
  if (tolerance <= 0 || n < 3) return points;

  final keep = List<bool>.filled(n, false);
  keep[0] = true;
  keep[n - 1] = true;
  final tolSq = tolerance * tolerance;

  final stack = <(int, int)>[(0, n - 1)];
  while (stack.isNotEmpty) {
    final (a, b) = stack.removeLast();
    if (b - a < 2) continue;

    final ax = points[a].x, ay = points[a].y;
    final dx = points[b].x - ax, dy = points[b].y - ay;
    final lenSq = dx * dx + dy * dy;

    var worst = -1.0;
    var worstIndex = -1;
    for (var i = a + 1; i < b; i++) {
      final px = points[i].x - ax, py = points[i].y - ay;
      double d;
      if (lenSq <= 1e-18) {
        d = px * px + py * py;
      } else {
        final t = (px * dx + py * dy) / lenSq;
        final cx = px - t * dx, cy = py - t * dy;
        d = cx * cx + cy * cy;
      }
      if (d > worst) {
        worst = d;
        worstIndex = i;
      }
    }
    if (worst > tolSq && worstIndex > a) {
      keep[worstIndex] = true;
      stack
        ..add((a, worstIndex))
        ..add((worstIndex, b));
    }
  }

  final out = <Vec2>[];
  for (var i = 0; i < n; i++) {
    if (keep[i]) out.add(points[i]);
  }
  // 开折线允许被抽成 2 点（一条直线就是这样）；退化保护由 `simplifyRing` 负责。
  return out.length >= 2 ? out : points;
}

/// 环的抽稀：闭合环保留闭合性。
///
/// DP 需要一个非退化的首尾弦，而闭合环的首尾是同一个点（弦长为 0），直接跑
/// 会把所有顶点都判成"距离 0"而全删。所以先找出离起点最远的顶点把环劈成两条
/// 折线，各自抽稀后拼回去。
List<Vec2> simplifyRing(List<Vec2> ring, double tolerance) {
  final n = ring.length;
  if (tolerance <= 0 || n < 5) return ring;

  final closed = (ring.first.x - ring.last.x).abs() < 1e-12 &&
      (ring.first.y - ring.last.y).abs() < 1e-12;
  final open = closed ? ring.sublist(0, n - 1) : ring;
  if (open.length < 4) return ring;

  var far = -1.0;
  var farIndex = 1;
  for (var i = 1; i < open.length; i++) {
    final dx = open[i].x - open[0].x;
    final dy = open[i].y - open[0].y;
    final d = dx * dx + dy * dy;
    if (d > far) {
      far = d;
      farIndex = i;
    }
  }
  if (far <= 1e-18) return ring;

  final head = simplifyPolyline(open.sublist(0, farIndex + 1), tolerance);
  final tail = simplifyPolyline(open.sublist(farIndex), tolerance);

  final out = <Vec2>[...head, ...tail.skip(1)];
  if (out.length < 3) return ring;
  if (closed) out.add(out.first);
  return out;
}

/// 环的有向面积（tile 空间）。
double signedRingArea(List<Vec2> ring) {
  var a = 0.0;
  for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    a += ring[j].x * ring[i].y - ring[i].x * ring[j].y;
  }
  return a / 2;
}

/// 环是否小到不值得画（面积小于 [minArea]，单位 tile²）。
///
/// 只按面积判断，不按周长：细长条（堤坝、国界飞地）面积小但视觉上有意义，
/// 而真正该丢的是"几个像素的小岛"。
bool ringIsTiny(List<Vec2> ring, double minArea) {
  if (minArea <= 0) return false;
  return signedRingArea(ring).abs() < minArea;
}

/// 折线总长度（tile 空间），用于丢弃过短的线要素。
double polylineLength(List<Vec2> points) {
  var sum = 0.0;
  for (var i = 1; i < points.length; i++) {
    final dx = points[i].x - points[i - 1].x;
    final dy = points[i].y - points[i - 1].y;
    sum += math.sqrt(dx * dx + dy * dy);
  }
  return sum;
}
