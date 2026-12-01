/// 三角化的正确性测试。
///
/// 只认一条硬指标：**三角形面积之和 == 多边形面积**（含凹形与 L 形）。这条同时
/// 抓住了"漏三角"和"重叠三角"两类错误，比逐个顶点比对稳。
library;

import 'dart:typed_data';

import 'package:geo_map_core/geo_map_core.dart';
import 'package:test/test.dart';

double _ringArea(List<Vec2> r) {
  var a = 0.0;
  for (var i = 0, j = r.length - 1; i < r.length; j = i++) {
    a += r[j].x * r[i].y - r[i].x * r[j].y;
  }
  return (a / 2).abs();
}

double _meshArea(List<Vec2> r, Uint32List idx) {
  var a = 0.0;
  for (var t = 0; t < idx.length; t += 3) {
    final a0 = r[idx[t]], a1 = r[idx[t + 1]], a2 = r[idx[t + 2]];
    a += ((a1.x - a0.x) * (a2.y - a0.y) - (a1.y - a0.y) * (a2.x - a0.x)) / 2;
  }
  return a.abs();
}

List<Vec2> _points(List<(double, double)> xy) =>
    [for (final p in xy) Vec2(p.$1, p.$2)];

void main() {
  group('triangulateRing', () {
    test('正方形：2 个三角形，面积相等', () {
      final r = _points([(0, 0), (1, 0), (1, 1), (0, 1)]);
      final idx = triangulateRing(r)!;
      expect(idx.length, 6);
      expect(_meshArea(r, idx), closeTo(_ringArea(r), 1e-9));
    });

    test('凹形（箭头）：面积相等', () {
      final r = _points([
        (0, 0), (2, 0), (2, 2), (1, 1), (0, 2), //
      ]);
      final idx = triangulateRing(r)!;
      expect(idx.length, (r.length - 2) * 3);
      expect(_meshArea(r, idx), closeTo(_ringArea(r), 1e-9));
    });

    test('L 形：面积相等', () {
      final r = _points([
        (0, 0), (2, 0), (2, 1), (1, 1), (1, 2), (0, 2), //
      ]);
      final idx = triangulateRing(r)!;
      expect(_meshArea(r, idx), closeTo(_ringArea(r), 1e-9));
    });

    test('首尾重复点被去掉，索引不越界', () {
      final r = _points([(0, 0), (1, 0), (1, 1), (0, 1), (0, 0)]);
      final idx = triangulateRing(r)!;
      for (final i in idx) {
        expect(i, inInclusiveRange(0, r.length - 1));
      }
      expect(_meshArea(r, idx), closeTo(1, 1e-9));
    });

    test('共线退化环返回 null', () {
      final r = _points([(0, 0), (1, 0), (2, 0)]);
      expect(triangulateRing(r), isNull);
    });

    test('顶点数超过护栏返回 null', () {
      final r = [
        for (var i = 0; i < 50; i++)
          Vec2(i / 50, (i.isEven ? 0.1 : 0.2)),
      ];
      expect(triangulateRing(r, maxVertices: 10), isNull);
    });
  });

  group('buildMvtFillMesh', () {
    test('单环生成网格', () {
      final mesh = buildMvtFillMesh([
        _points([(0, 0), (1, 0), (1, 1), (0, 1)]),
      ])!;
      expect(mesh.vertexCount, 4);
      expect(mesh.positions.length, 8);
      expect(mesh.indices.length, 6);
    });

    test('带洞的多边形回退（返回 null）', () {
      final mesh = buildMvtFillMesh([
        _points([(0, 0), (2, 0), (2, 2), (0, 2)]),
        _points([(0.5, 0.5), (1.5, 0.5), (1.5, 1.5), (0.5, 1.5)]),
      ]);
      expect(mesh, isNull);
    });
  });
}
