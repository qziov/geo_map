/// `GeoJsonLayer` 的两种预设：直绘 vs 瓦片索引。
///
/// 这层封装的价值在于「切换零代价」：给定同一份 `features`，调用方只改一个
/// 枚举就能在「像素级精确」和「高速加载」之间换挡。测试盯三件事：
/// * `visualFidelity` 立刻走 `StyleVectorLayer`，**不建索引**（不白付加载成本）；
/// * `fastLoad` 索引就绪后才切到 `MvtVectorLayer`，期间显示 placeholder；
/// * 切回直绘会释放索引（否则换挡一次就泄漏一份索引）。
library;

import 'dart:math' show Point;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';
import 'package:geo_map/src/style/mvt_decode_pool.dart';
import 'package:latlong2/latlong.dart' show LatLng;

const LatLng _center = LatLng(35.86, 104.19);

GeoJsonFeature _box() => GeoJsonFeature(
      id: 'z1',
      geometry: PolygonGeometry([
        [
          const LatLng(31, 100),
          const LatLng(31, 108),
          const LatLng(41, 108),
          const LatLng(41, 100),
          const LatLng(31, 100),
        ],
      ]),
      properties: const {'kind': 'zone'},
    );

/// [withSourceLayer] 为 false 时模拟「只为直绘写的样式」——
/// `fastLoad` 需要 `source-layer`，直绘不需要。
StyleSpec _style({bool withSourceLayer = true}) => StyleSpec.parse(<String, Object?>{
      'version': 8,
      'sources': <String, Object?>{
        'geo': <String, Object?>{'type': 'geojson'},
      },
      'layers': <Object?>[
        <String, Object?>{
          'id': 'fill',
          'type': 'fill',
          'source': 'geo',
          if (withSourceLayer) 'source-layer': 'geojson',
          'paint': <String, Object?>{'fill-color': '#e63946', 'fill-opacity': 0.5},
        },
      ],
    });

MapCamera _camera() => MapCamera(
      crs: const Epsg3857(),
      center: _center,
      zoom: 4.2,
      rotation: 0,
      nonRotatedSize: const Point<double>(800, 600),
    );

Widget _host(Widget child) => Directionality(
      textDirection: TextDirection.ltr,
      child: MapInheritedModel(camera: _camera(), child: child),
    );

Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 60 && !done(); i++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump();
  }
  // 条件在两次 pump 之间变成真时，`setState` 排的那一帧还没画——补一帧。
  await tester.pump();
}

void main() {
  setUpAll(() => MvtDecodePool.useInline = true);

  testWidgets('visualFidelity 直接走 StyleVectorLayer，不建索引', (tester) async {
    GeoJsonTileSource? ready;
    await tester.pumpWidget(
      _host(GeoJsonLayer(
        features: [_box()],
        style: _style(withSourceLayer: false),
        preset: GeoJsonRenderPreset.visualFidelity,
        onSourceReady: (s) => ready = s,
      )),
    );
    await tester.pump();

    expect(find.byType(StyleVectorLayer), findsOneWidget);
    expect(find.byType(MvtVectorLayer), findsNothing);
    // 再等 100ms 也不该冒出索引——直绘路径不该付这份成本。
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pump();
    }
    expect(ready, isNull, reason: '直绘预设不应构建瓦片索引');
  });

  testWidgets('fastLoad 索引就绪后切成 MvtVectorLayer，期间显示 placeholder',
      (tester) async {
    GeoJsonTileSource? ready;
    await tester.pumpWidget(
      _host(GeoJsonLayer(
        features: [_box()],
        style: _style(),
        preset: GeoJsonRenderPreset.fastLoad,
        placeholder: const Text('indexing'),
        onSourceReady: (s) => ready = s,
      )),
    );
    await tester.pump();
    expect(find.text('indexing'), findsOneWidget, reason: '首帧还没有索引');

    await _pumpUntil(tester, () => ready != null);
    expect(ready, isNotNull);
    expect(find.byType(MvtVectorLayer), findsOneWidget);
    expect(find.text('indexing'), findsNothing);
    expect(ready!.index.sourceFeatureCount, 1);
    expect(ready!.index.sourceVertexCount, 5);
  });

  testWidgets('切回 visualFidelity 会释放索引，再切回来是新建的一份', (tester) async {
    final built = <GeoJsonTileSource>[];
    final features = [_box()];
    Widget build(GeoJsonRenderPreset preset) => _host(GeoJsonLayer(
          features: features,
          // 这份样式带 `source-layer`：两条路径都能画（直绘会忽略它）。
          style: _style(),
          preset: preset,
          onSourceReady: built.add,
        ));

    await tester.pumpWidget(build(GeoJsonRenderPreset.fastLoad));
    await _pumpUntil(tester, () => built.isNotEmpty);
    expect(find.byType(MvtVectorLayer), findsOneWidget);

    await tester.pumpWidget(build(GeoJsonRenderPreset.visualFidelity));
    await tester.pump();
    expect(find.byType(StyleVectorLayer), findsOneWidget);
    expect(find.byType(MvtVectorLayer), findsNothing);

    // 再切回瓦片：必须是**新建**的索引（旧的已 dispose），不能复用。
    await tester.pumpWidget(build(GeoJsonRenderPreset.fastLoad));
    await _pumpUntil(tester, () => built.length > 1);
    expect(built.length, 2);
    expect(identical(built[0], built[1]), isFalse);
  });
}
