/// 填充多边形的**三角化**（ear clipping），供 `drawVertices` 走 GPU 网格。
///
/// 为什么需要它：Flutter `Canvas` 的 `drawPath` 要把每一帧的顶点重新打包进
/// `Path`（每顶点一次 `Offset` 分配 + Skia 的命令缓冲），矢量瓦片在拖动时因此
/// 每帧都要几千万次操作。MapLibre 的做法是**解码时用 earcut 三角化一次**，之后
/// 每帧只变换顶点（`fill_bucket.cpp` / `subdivision.ts`）。这里的 ear clipping
/// 就是那个"三角化一次"。
///
/// 为什么不用完整 earcut：完整版要带 z-order 曲线与孔洞消除（几百行）。这里只
/// 处理**单环、无洞、顶点数可控**的多边形——其余（带洞、自交、超大）返回 `null`，
/// 由调用方回退到原来的 `Path` 绘制。这条分界线让代码量减半，而世界国界里绝大多数
/// 多边形都落在网格路径上。
///
/// 返回的索引指向**输入环的下标**，调用方按同一顺序投影顶点即可。
library;

import 'dart:typed_data';

import '../math/geo_geometry.dart' show Vec2;

const double _eps = 1e-9;
const double _epsSq = _eps * _eps;

/// 三角化一个简单环（首尾不必重复）。失败返回 `null`。
///
/// [maxVertices] 是 O(n²) 的护栏：超过就放弃网格、回退 Path——解码期的一次性
/// 成本也要有上限，不然首次进入会卡成几秒。
Uint32List? triangulateRing(List<Vec2> ring, {int maxVertices = 400}) {
  final n = ring.length;
  if (n < 3 || n > maxVertices * 2) return null;

  // 1. 去掉连续重复点与收尾重合点（MVT 的环常常首尾重复）。
  final xs = Float64List(n);
  final ys = Float64List(n);
  var m = 0;
  for (var i = 0; i < n; i++) {
    final p = ring[i];
    if (!p.x.isFinite || !p.y.isFinite) return null;
    if (m > 0) {
      final dx = p.x - xs[m - 1], dy = p.y - ys[m - 1];
      if (dx * dx + dy * dy <= _epsSq) continue;
    }
    xs[m] = p.x;
    ys[m] = p.y;
    m++;
  }
  while (m > 1) {
    final dx = xs[m - 1] - xs[0], dy = ys[m - 1] - ys[0];
    if (dx * dx + dy * dy > _epsSq) break;
    m--;
  }
  if (m < 3 || m > maxVertices) return null;

  // 2. 有向面积定方向；退化环（共线/零面积）直接放弃。
  var area2 = 0.0;
  for (var i = 0, j = m - 1; i < m; j = i++) {
    area2 += xs[j] * ys[i] - xs[i] * ys[j];
  }
  if (area2.abs() < 1e-12) return null;
  final ccw = area2 > 0;

  // 3. 双向链表 + 逐耳裁剪。
  final prev = Int32List(m);
  final next = Int32List(m);
  for (var i = 0; i < m; i++) {
    prev[i] = i - 1;
    next[i] = i + 1;
  }
  prev[0] = m - 1;
  next[m - 1] = 0;

  final out = <int>[];
  var remaining = m;
  var i = 0;
  // 每剪掉一个耳朵至少要遍历一圈；超过这个预算说明卡住了（自交/退化）。
  var budget = m * m * 2;

  while (remaining > 3) {
    if (budget-- <= 0) return null;
    final p = prev[i], q = i, r = next[i];
    if (_isEar(p, q, r, xs, ys, ccw, prev, next)) {
      out
        ..add(p)
        ..add(q)
        ..add(r);
      next[p] = r;
      prev[r] = p;
      remaining--;
      i = p; // 从刚剪处继续，相邻耳朵通常还成立
    } else {
      i = next[i];
    }
  }
  out
    ..add(prev[i])
    ..add(i)
    ..add(next[i]);
  return Uint32List.fromList(out);
}

/// [q] 是否为凸耳：凸顶点 + 三角形内不含其它顶点。
bool _isEar(
  int p,
  int q,
  int r,
  Float64List xs,
  Float64List ys,
  bool ccw,
  Int32List prev,
  Int32List next,
) {
  final ax = xs[p], ay = ys[p];
  final bx = xs[q], by = ys[q];
  final cx = xs[r], cy = ys[r];

  // 凸性：叉积符号与环绕方向一致。
  final cross = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
  if (ccw ? cross <= 0 : cross >= 0) return false;

  // 其余顶点落在三角形内 → 不是耳朵。只遍历**活动环**上的顶点。
  for (var t = next[r]; t != p; t = next[t]) {
    if (t == q) continue;
    if (_pointInTriangle(xs[t], ys[t], ax, ay, bx, by, cx, cy)) return false;
  }
  return true;
}

bool _pointInTriangle(
  double px,
  double py,
  double ax,
  double ay,
  double bx,
  double by,
  double cx,
  double cy,
) {
  final d1 = (px - bx) * (ay - by) - (ax - bx) * (py - by);
  final d2 = (px - cx) * (by - cy) - (bx - cx) * (py - cy);
  final d3 = (px - ax) * (cy - ay) - (cx - ax) * (py - ay);
  final hasNeg = d1 < 0 || d2 < 0 || d3 < 0;
  final hasPos = d1 > 0 || d2 > 0 || d3 > 0;
  return !(hasNeg && hasPos);
}

/// 一个可以直接喂给 `Canvas.drawVertices` 的填充网格（tile 空间 `[0,1]²`）。
class MvtFillMesh {
  const MvtFillMesh(this.positions, this.indices, this.vertexCount);

  /// `[x0,y0, x1,y1, ...]`，与源环同一个顶点顺序。
  final Float32List positions;

  /// 三角形索引，指向 [positions] 的顶点序号。
  final Uint32List indices;

  final int vertexCount;
}

/// 把单个多边形（外环 + 洞）变成网格；不适合时返回 `null`。
///
/// 有洞的多边形直接放弃：`PathFillType.nonZero` 天然处理洞，而 ear clipping 要
/// 额外做孔洞桥接（`eliminateHoles`），收益/风险不划算。
MvtFillMesh? buildMvtFillMesh(List<List<Vec2>> rings,
    {int maxVertices = 400}) {
  if (rings.length != 1) return null;
  final ring = rings.first;
  if (ring.length < 3 || ring.length > maxVertices) return null;

  final indices = triangulateRing(ring, maxVertices: maxVertices);
  if (indices == null) return null;

  final positions = Float32List(ring.length * 2);
  for (var i = 0; i < ring.length; i++) {
    positions[i * 2] = ring[i].x;
    positions[i * 2 + 1] = ring[i].y;
  }
  return MvtFillMesh(positions, indices, ring.length);
}
