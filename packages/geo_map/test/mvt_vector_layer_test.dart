/// End-to-end integration test for [MvtVectorLayer].
///
/// Drives the whole vector-tile pipeline through the real widget tree with an
/// in-memory [GeoTileSource] that returns a hand-built MVT tile (no network, no
/// fixture file): `fetch → decodeMvtTileAsync → buildMvtFillBucket /
/// buildMvtLineBucket → bucket → paint`. This is the path that has no other
/// coverage — the core suite tests decode/bucket in isolation, but never the
/// [MvtVectorLayer]'s `_mappingFor` / `_addPolygon` / `_addPolyline` projection
/// mapping, nor the async decode-into-cache lifecycle inside a widget.
library;

import 'dart:convert';
import 'dart:math' show Point;
import 'dart:ui' show ImageByteFormat;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;

import 'test_helpers.dart';
import 'package:geo_map/src/style/mvt_decode_pool.dart';

/// Minimal protobuf writer so this test can mint an MVT tile without a fixture.
///
/// Mirrors the writer in `geo_map_core`'s own MVT tests (kept private there),
/// trimmed to the fields a `Tile` / `TileLayer` / `TileFeature` needs.
class _Wire {
  final BytesBuilder _b = BytesBuilder();

  void _varint(int value) {
    var x = value;
    while (x >= 0x80) {
      _b.addByte((x & 0x7f) | 0x80);
      x >>= 7;
    }
    _b.addByte(x & 0x7f);
  }

  void _tag(int field, int wire) => _varint((field << 3) | wire);

  void rawVarint(int field, int value) {
    _tag(field, 0);
    _varint(value);
  }

  void bytes(int field, List<int> data) {
    _tag(field, 2);
    _varint(data.length);
    _b.add(data);
  }

  void string(int field, String value) => bytes(field, utf8.encode(value));

  void message(int field, _Wire child) => bytes(field, child.toBytes());

  void packed(int field, List<int> values) {
    final child = _Wire();
    for (final v in values) {
      child._varint(v);
    }
    bytes(field, child.toBytes());
  }

  Uint8List toBytes() => _b.toBytes();
}

int _zz(int value) => (value << 1) ^ (value >> 31);
int _cmd(int id, int count) => (count << 3) | id;

_Wire _feature({required int type, required List<int> geometry, int? id}) {
  final f = _Wire();
  if (id != null) f.rawVarint(1, id);
  f.packed(2, const <int>[]); // no tags (features carry no properties here)
  f.rawVarint(3, type);
  f.packed(4, geometry);
  return f;
}

_Wire _layer(String name, List<_Wire> features) {
    final l = _Wire();
    l.string(1, name);
    for (final f in features) {
      l.message(2, f);
    }
    l.rawVarint(5, 4096); // extent
  l.rawVarint(15, 2); // version
  return l;
}

Uint8List _tile(List<_Wire> layers) {
  final t = _Wire();
  for (final l in layers) {
    t.message(3, l);
  }
  return t.toBytes();
}

/// A single tile whose `s` layer holds a full-bleed polygon, a line, and a point
/// at its centre. Normalized to [0,1] by the decoder, so it maps onto whichever
/// covering tile the camera asks for and lands on screen at the camera centre.
Uint8List _sampleTile() => _tile(<_Wire>[
      _layer('s', <_Wire>[
        _feature(
          type: 3, // polygon
          geometry: <int>[
            _cmd(1, 1), _zz(0), _zz(0), //
            _cmd(2, 3), _zz(4096), _zz(0), _zz(0), _zz(4096), _zz(-4096), _zz(0), //
            _cmd(7, 1), // ClosePath
          ],
        ),
        _feature(
          type: 2, // line string
          geometry: <int>[
            _cmd(1, 1), _zz(1024), _zz(2048), //
            _cmd(2, 1), _zz(2048), _zz(0), //
          ],
        ),
        _feature(
          type: 1, // point
          geometry: <int>[
            _cmd(1, 1), _zz(2048), _zz(2048), //
          ],
        ),
      ]),
    ]);

class _MemMvtSource implements GeoTileSource {
  _MemMvtSource(this._bytes);
  final Uint8List _bytes;

  @override
  int get minZoom => 0;

  @override
  int get maxZoom => 12;

  @override
  TileSchemeKind get scheme => TileSchemeKind.webMercator;

  @override
  TileRowOrder get rowOrder => TileRowOrder.xyzTopDown;

  @override
  int get maxConcurrentRequests => 6;

  @override
  String get attribution => 'mem';

  @override
  Future<TileFetchResult> fetch(int z, int x, int y) async =>
      TileFetchResult.ok(_bytes);

  @override
  void dispose() {}
}

/// 只有一条线层的样式：用来单独量"线宽 → 覆盖像素"。
///
/// 不能复用 `_mvtStyle()`——那个带 land/countries 填充，整屏像素数被填充占满，
/// 线宽变化会被完全淹没（实测两种宽度都是 422736）。
StyleSpec _lineOnlyStyle({required double lineWidth}) =>
    StyleSpec.parse(<String, Object?>{
      'version': 8,
      'sources': <String, Object?>{
        'world': <String, Object?>{'type': 'vector'},
      },
      'layers': <Object?>[
        <String, Object?>{
          'id': 'only-line',
          'type': 'line',
          'source': 'world',
          'source-layer': 's',
          'paint': <String, Object?>{
            'line-color': '#1d3557',
            'line-width': lineWidth,
          },
        },
      ],
    });

StyleSpec _mvtStyle({double lineWidth = 2}) => StyleSpec.parse(<String, Object?>{
      'version': 8,
      'sources': <String, Object?>{'s': <String, Object?>{'type': 'vector'}},
      'layers': <Object?>[
        <String, Object?>{
          'id': 'fill',
          'type': 'fill',
          'source': 's',
          'source-layer': 's',
          'paint': <String, Object?>{'fill-color': '#e63946', 'fill-opacity': 0.6},
        },
        <String, Object?>{
          'id': 'line',
          'type': 'line',
          'source': 's',
          'source-layer': 's',
          'paint': <String, Object?>{'line-color': '#1d3557', 'line-width': lineWidth},
        },
        <String, Object?>{
          'id': 'label',
          'type': 'symbol',
          'source': 's',
          'source-layer': 's',
          'layout': <String, Object?>{'text-field': 'Hi'},
          'paint': <String, Object?>{'text-color': '#000000', 'text-size': 16},
        },
      ],
    });

const LatLng _center = LatLng(35.86, 104.19);

MapCamera _camera({MapProjectionDelegate? delegate}) => MapCamera(
      crs: const Epsg3857(),
      center: _center,
      zoom: 4.2,
      rotation: 0,
      nonRotatedSize: const Point<double>(800, 600),
      projectionDelegate: delegate,
    );

Widget _host(Widget child, {MapProjectionDelegate? delegate}) => Directionality(
      textDirection: TextDirection.ltr,
      child: MapInheritedModel(camera: _camera(delegate: delegate), child: child),
    );

/// Drives frames until the layer reports decoded tiles, or ~2 s pass.
///
/// The decode runs on a real isolate, which the test's fake-async zone never
/// lets finish — `pump` only advances fake time. Alternating a real `runAsync`
/// wait with a `pump` lets fetch/decode/bucket complete and the diagnostics
/// post-frame callback fire.
Future<void> _pumpUntilReady(
  WidgetTester tester,
  MvtDiagnostics? Function() diag,
) async {
  for (var i = 0; i < 40; i++) {
    if (diag() != null && diag()!.readyCount > 0) return;
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
  }
}

/// Rasterizes the layer's [RepaintBoundary] and counts non-transparent pixels.
///
/// `toImage` runs on the raster thread, so it must leave the fake-async zone or
/// the test hangs until its 10-minute timeout.
Future<int> _opaquePixelsOf(WidgetTester tester) async {
  final rb = tester.element(find.byType(RepaintBoundary)).renderObject!
      as RenderRepaintBoundary;
  var opaque = 0;
  await tester.runAsync(() async {
    final image = await rb.toImage();
    opaque = await countOpaquePixels(image);
  });
  return opaque;
}

void main() {
  // widget 测试是 fake-async：isolate 回包不会被驱动，强制走内联解码。
  // 常驻 worker 的路径由 mvt_decode_pool_test.dart 用真实异步覆盖。
  setUpAll(() => MvtDecodePool.useInline = true);

  testWidgets('fetch → decode → bucket → paint runs without throwing (2D)',
      (tester) async {
    MvtDiagnostics? diag;
    await tester.pumpWidget(
      _host(MvtVectorLayer(
        source: _MemMvtSource(_sampleTile()),
        style: _mvtStyle(),
        onDiagnostics: (d) => diag = d,
      )),
    );
    await _pumpUntilReady(tester, () => diag);

    expect(tester.takeException(), isNull);
    expect(diag, isNotNull, reason: 'diagnostics reported at least once');
    expect(diag!.readyCount, greaterThan(0),
        reason: 'at least one tile decoded and bucketed');
    // Fill polygon + line + placed label must leave marks.
    expect(await _opaquePixelsOf(tester), greaterThan(0));

    // 埋点必须真的接上：否则 `draw` 行永远显示 0，调优时会误判"没在画"。
    expect(PerfMetrics.drawnTiles, greaterThan(0), reason: '应记录本帧画的块数');
    expect(PerfMetrics.drawnVertices, greaterThan(0), reason: '应记录填充顶点数');
  });

  testWidgets('fetch → decode → bucket → paint under the globe projector',
      (tester) async {
    MvtDiagnostics? diag;
    await tester.pumpWidget(
      _host(
        MvtVectorLayer(
          source: _MemMvtSource(_sampleTile()),
          style: _mvtStyle(),
          onDiagnostics: (d) => diag = d,
        ),
        delegate: GlobeProjectionDelegate(),
      ),
    );
    await _pumpUntilReady(tester, () => diag);

    expect(tester.takeException(), isNull);
    expect(diag!.readyCount, greaterThan(0));
    expect(await _opaquePixelsOf(tester), greaterThan(0));
  });

  group('background layer', () {
    StyleSpec _bgStyle({Object? opacity}) =>
        StyleSpec.parse(<String, Object?>{
          'version': 8,
          'sources': <String, Object?>{
            's': <String, Object?>{'type': 'vector'}
          },
          'layers': <Object?>[
            <String, Object?>{
              'id': 'bg',
              'type': 'background',
              'paint': <String, Object?>{
                'background-color': '#D7E3EC',
                if (opacity != null) 'background-opacity': opacity,
              },
            },
          ],
        });

    testWidgets('线宽越大覆盖像素越多（三角带按屏幕宽度挤出，不是零宽度）',
        (tester) async {
      Future<int> paintWithWidth(double width) async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          _host(MvtVectorLayer(
            source: _MemMvtSource(_sampleTile()),
            style: _lineOnlyStyle(lineWidth: width),
          )),
        );
        // 等到瓦片解码完成（in-flight 结束后才画得出线）。
        await tester.runAsync(() => Future<void>.delayed(
              const Duration(milliseconds: 120),
            ));
        await tester.pump();
        await tester.pump();
        return _opaquePixelsOf(tester);
      }

      final thin = await paintWithWidth(1.5);
      final thick = await paintWithWidth(8);
      expect(thin, greaterThan(0), reason: '细线也要画出来');
      expect(thick, greaterThan(thin),
          reason: '8px 的线应比 1.5px 覆盖更多像素；否则说明挤出宽度算错了');
    });

    testWidgets('paints the full viewport opaquely', (tester) async {
      await tester.pumpWidget(
        _host(MvtVectorLayer(
          source: _MemMvtSource(_sampleTile()),
          style: _bgStyle(),
        )),
      );
      await tester.pump();
      // 800×600 全部不透明（background 与瓦片解码无关，首帧即画）。
      expect(await _opaquePixelsOf(tester), 800 * 600);
    });

    testWidgets('background-opacity 0.5 yields half-alpha pixels',
        (tester) async {
      await tester.pumpWidget(
        _host(MvtVectorLayer(
          source: _MemMvtSource(_sampleTile()),
          style: _bgStyle(opacity: 0.5),
        )),
      );
      await tester.pump();
      final rb = tester.element(find.byType(RepaintBoundary)).renderObject!
          as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await rb.toImage();
        final data =
            await image.toByteData(format: ImageByteFormat.rawRgba);
        // 首像素：alpha = (255 * 0.5).round() = 128。rawRgba 读回的是
        // 预乘字节：R/G/B ≈ 样式色 × (128/255)。
        expect(data!.getUint8(0), (0xD7 * 128 / 255).round()); // 108
        expect(data.getUint8(1), (0xE3 * 128 / 255).round()); // 114
        expect(data.getUint8(2), (0xEC * 128 / 255).round()); // 118
        expect(data.getUint8(3), 128);
      });
    });
  });
}
