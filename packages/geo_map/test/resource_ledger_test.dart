import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';

void main() {
  setUp(() => ResourceLedger.reset());

  group('ResourceLedger', () {
    test('有 dispose 的资源：live = created - released', () {
      ResourceLedger.created(ResourceKind.vertices, 'a');
      ResourceLedger.created(ResourceKind.vertices, 'a');
      ResourceLedger.released(ResourceKind.vertices, 'a');
      final text = ResourceLedger.report();
      expect(text, contains('Vertices'));
      expect(text, contains('live=       1'));
      expect(text, contains('released=        1'));
    });

    test('没有 dispose 的资源标成 GC-only', () {
      ResourceLedger.created(ResourceKind.path, 'mvt.fillPath');
      final text = ResourceLedger.report();
      expect(text, contains('[GC-only]'));
      expect(text, contains('mvt.fillPath'));
    });

    test('没有任何记录时给出明确提示', () {
      expect(ResourceLedger.report(), contains('no records'));
    });

    test('released 计数只影响有 dispose 的类别', () {
      ResourceLedger.created(ResourceKind.path, 'p');
      ResourceLedger.released(ResourceKind.path, 'p');
      // Path 没有 dispose，released 不参与 live 计算（live 仍按 created-gc）。
      final text = ResourceLedger.report();
      expect(text, contains('live=       1'));
    });

    test('report 按 live 净增长排序', () {
      ResourceLedger.created(ResourceKind.vertices, 'growing');
      ResourceLedger.created(ResourceKind.vertices, 'growing');
      ResourceLedger.created(ResourceKind.vertices, 'stable');
      ResourceLedger.released(ResourceKind.vertices, 'stable');
      final text = ResourceLedger.report();
      expect(text.indexOf('growing'), lessThan(text.indexOf('stable')));
    });

    test('enabled=false 时不记录', () {
      ResourceLedger.enabled = false;
      addTearDown(() => ResourceLedger.enabled = true);
      ResourceLedger.created(ResourceKind.vertices, 'x');
      expect(ResourceLedger.report(), contains('no records'));
    });
  });
}
