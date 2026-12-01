/// 归一化墨卡托空间里的**矩形裁剪**，供 geojson-vt 切片使用。
///
/// 与 `mvt_clip.dart` 的区别（两者不重叠）：
/// * `mvt_clip` 裁的是**解码后**的瓦片几何，边界固定为 `[0, extent]`，目的是
///   去掉 buffer 边（否则线图层会画出瓦片网格）；
/// * 这里裁的是**建索引时**的原始几何，边界是 `瓦片 ± buffer`，目的是把要素
///   收窄到「只有这块瓦片需要的那一段」，从而让上传给渲染器的顶点数下降。
///
/// 两条不变量：
/// 1. **不引入新顶点语义**——裁出来的交点按线性插值取，和 geojson-vt 一致
///    （Mercator 是仿射，线性插值在瓦片空间里就是精确的）。
/// 2. **保持环的绕向**——Sutherland–Hodgman 不反转方向，因此投影阶段归一化过的
///    「外环正、内环负」在裁剪后仍然成立，MVT 编码不需要再判一次。
library;

import '../math/geo_geometry.dart' show Vec2;

/// 归一化墨卡托空间（`x` 向东、`y` 向南，均在 `[0,1]`）里的轴对齐矩形。
///
/// 允许超出 `[0,1]`：跨 180° 经线的要素在展开后会落到 `x < 0` 或 `x > 1`，
/// 由调用方决定是否为它再生成一份 `±1` 的平移副本。
class VtBounds {
  const VtBounds(this.minX, this.minY, this.maxX, this.maxY);

  /// 由四个端点构造（自动排序，避免调用方写反）。
  factory VtBounds.fromCorners(double x0, double y0, double x1, double y1) =>
      VtBounds(
        x0 < x1 ? x0 : x1,
        y0 < y1 ? y0 : y1,
        x0 < x1 ? x1 : x0,
        y0 < y1 ? y1 : y0,
      );

  final double minX;
  final double minY;
  final double maxX;
  final double maxY;

  bool contains(Vec2 p) =>
      p.x >= minX && p.x <= maxX && p.y >= minY && p.y <= maxY;

  bool overlaps(VtBounds o) =>
      minX <= o.maxX && maxX >= o.minX && minY <= o.maxY && maxY >= o.minY;

  VtBounds translate(double dx) =>
      VtBounds(minX + dx, minY, maxX + dx, maxY);

  VtBounds inflate(double d) =>
      VtBounds(minX - d, minY - d, maxX + d, maxY + d);

  @override
  String toString() => 'VtBounds($minX,$minY .. $maxX,$maxY)';
}

/// 一组点的包围盒；空输入返回 `null`。
VtBounds? boundsOfPoints(List<Vec2> points) {
  if (points.isEmpty) return null;
  var minX = points.first.x, maxX = minX;
  var minY = points.first.y, maxY = minY;
  for (var i = 1; i < points.length; i++) {
    final p = points[i];
    if (p.x < minX) minX = p.x;
    if (p.x > maxX) maxX = p.x;
    if (p.y < minY) minY = p.y;
    if (p.y > maxY) maxY = p.y;
  }
  return VtBounds(minX, minY, maxX, maxY);
}

/// 合并两个包围盒。
VtBounds mergeBounds(VtBounds a, VtBounds b) => VtBounds(
      a.minX < b.minX ? a.minX : b.minX,
      a.minY < b.minY ? a.minY : b.minY,
      a.maxX > b.maxX ? a.maxX : b.maxX,
      a.maxY > b.maxY ? a.maxY : b.maxY,
    );

/// 四条裁剪边。
enum _Edge { left, right, top, bottom }

/// Sutherland–Hodgman：把闭合环裁到 [b]。
///
/// 输入可以是闭合环（首尾相同）也可以是开放折线；返回**始终闭合**
/// （`first == last`）的环，或 `null`（裁完不足 3 个不同顶点）。
List<Vec2>? clipRingToBounds(List<Vec2> ring, VtBounds b) {
  var output = _openRing(ring);
  if (output.length < 3) return null;

  for (final edge in _Edge.values) {
    if (output.isEmpty) return null;
    final input = output;
    output = <Vec2>[];
    var previous = input.last;
    var previousInside = _inside(previous, edge, b);
    for (final current in input) {
      final currentInside = _inside(current, edge, b);
      if (currentInside) {
        if (!previousInside) output.add(_intersect(previous, current, edge, b));
        output.add(current);
      } else if (previousInside) {
        output.add(_intersect(previous, current, edge, b));
      }
      previous = current;
      previousInside = currentInside;
    }
    output = _dedupe(output);
  }

  if (output.length < 3) return null;
  // 阈值 1e-12 只是去掉浮点级的重复点：SH 在边角处会吐出一对相邻的同一交点。
  if (_closeEnough(output.first, output.last)) {
    output[output.length - 1] = output.first;
  } else {
    output.add(output.first);
  }
  return output.length >= 4 ? output : null;
}

/// Liang–Barsky：把开放折线裁到 [b]，返回若干连续段（每段至少 2 点）。
List<List<Vec2>> clipLineToBounds(List<Vec2> line, VtBounds b) {
  if (line.isEmpty) return const [];
  if (line.length == 1) return b.contains(line.first) ? [line] : const [];

  final out = <List<Vec2>>[];
  List<Vec2>? run;
  for (var i = 0; i < line.length - 1; i++) {
    final segment = _clipSegment(line[i], line[i + 1], b);
    if (segment == null) {
      if (run != null && run.length >= 2) out.add(run);
      run = null;
      continue;
    }
    final (a, c) = segment;
    if (run == null) {
      run = <Vec2>[a, c];
    } else if (_closeEnough(run.last, a)) {
      run.add(c);
    } else {
      if (run.length >= 2) out.add(run);
      run = <Vec2>[a, c];
    }
  }
  if (run != null && run.length >= 2) out.add(run);
  return out;
}

/// 去掉与首点重合的尾点（GeoJSON 的环是闭合的，SH 要开放环）。
List<Vec2> _openRing(List<Vec2> ring) {
  if (ring.length < 2) return ring;
  final n = ring.length;
  final closed = _closeEnough(ring.first, ring.last);
  return closed ? ring.sublist(0, n - 1) : ring;
}

List<Vec2> _dedupe(List<Vec2> points) {
  if (points.length < 2) return points;
  final out = <Vec2>[points.first];
  for (var i = 1; i < points.length; i++) {
    if (!_closeEnough(out.last, points[i])) out.add(points[i]);
  }
  return out;
}

bool _closeEnough(Vec2 a, Vec2 b) =>
    (a.x - b.x).abs() < 1e-12 && (a.y - b.y).abs() < 1e-12;

bool _inside(Vec2 p, _Edge edge, VtBounds b) => switch (edge) {
      _Edge.left => p.x >= b.minX,
      _Edge.right => p.x <= b.maxX,
      _Edge.top => p.y >= b.minY,
      _Edge.bottom => p.y <= b.maxY,
    };

/// [a] 在外、[p] 在内（或反之）时求与边界的交点。
Vec2 _intersect(Vec2 a, Vec2 p, _Edge edge, VtBounds b) {
  switch (edge) {
    case _Edge.left:
    case _Edge.right:
      final x = edge == _Edge.left ? b.minX : b.maxX;
      final dx = p.x - a.x;
      if (dx.abs() < 1e-18) return Vec2(x, a.y);
      final t = (x - a.x) / dx;
      return Vec2(x, a.y + t * (p.y - a.y));
    case _Edge.top:
    case _Edge.bottom:
      final y = edge == _Edge.top ? b.minY : b.maxY;
      final dy = p.y - a.y;
      if (dy.abs() < 1e-18) return Vec2(a.x, y);
      final t = (y - a.y) / dy;
      return Vec2(a.x + t * (p.x - a.x), y);
  }
}

(Vec2, Vec2)? _clipSegment(Vec2 a, Vec2 b, VtBounds r) {
  var t0 = 0.0;
  var t1 = 1.0;
  final dx = b.x - a.x;
  final dy = b.y - a.y;

  bool clip(double p, double q) {
    if (p == 0) return q >= 0;
    final r = q / p;
    if (p < 0) {
      if (r > t1) return false;
      if (r > t0) t0 = r;
    } else {
      if (r < t0) return false;
      if (r < t1) t1 = r;
    }
    return true;
  }

  if (!clip(-dx, a.x - r.minX)) return null;
  if (!clip(dx, r.maxX - a.x)) return null;
  if (!clip(-dy, a.y - r.minY)) return null;
  if (!clip(dy, r.maxY - a.y)) return null;

  final p0 = Vec2(a.x + t0 * dx, a.y + t0 * dy);
  final p1 = Vec2(a.x + t1 * dx, a.y + t1 * dy);
  if (_closeEnough(p0, p1)) return null;
  return (p0, p1);
}
