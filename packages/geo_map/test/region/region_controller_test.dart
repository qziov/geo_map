import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';

void main() {
  test('per-key notifier changes only when the snapshot changes', () {
    final controller = RegionController();
    addTearDown(controller.dispose);

    var notifications = 0;
    controller.region('route').addListener(() => notifications++);

    final input = RegionInput(
      bounds: const GeoBounds(south: 20, west: 90, north: 40, east: 120),
    );
    controller.setRegion('route', input: input);
    expect(notifications, 1);
    expect(controller.snapshot('route')!.enabled, isTrue);

    final revision = controller.snapshot('route')!.revision;
    controller.setRegion('route', input: input);
    expect(controller.snapshot('route')!.revision, revision);
    expect(notifications, 1);
  });

  test('source binding exposes the right snapshot for hit-testing', () {
    final controller = RegionController();
    addTearDown(controller.dispose);

    final airport = RegionInput(
      bounds: const GeoBounds(south: 30, west: 113, north: 31, east: 114),
    );
    controller.setRegion('airport', input: airport);
    controller.bindSource('metars', 'airport');

    expect(controller.regionKeyForSource('metars'), 'airport');
    expect(controller.snapshotForSource('metars')!.bounds.west, 113);
    expect(controller.snapshotForSource('unknown'), isNull);
  });
}
