/// 一次性探针：量一个 MVT 瓦片的顶点规模，以及抽稀/丢小要素能省多少。
///
/// 用法：`dart run tool/mvt_lod_probe.dart <z> <file.pbf>...`
/// 只读本地导出的 pbf（gzip 自动识别），不参与构建。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:geo_map_core/geo_map_core.dart';

void main(List<String> args) {
  final z = int.parse(args.first);
  final fillGran = mvtSubdivisionGranularity(
    z,
    base: mvtFillBaseGranularity,
    min: mvtFillMinGranularity,
  );
  final lineGran = mvtSubdivisionGranularity(z);
  const tilePx = 256.0;
  final tolPx = double.tryParse(Platform.environment['TOL'] ?? '') ?? 0.4;
  final tol = tolPx / tilePx;
  final minPx = double.tryParse(Platform.environment['MIN'] ?? '') ?? 1.5;
  final minArea = (minPx / tilePx) * (minPx / tilePx);
  final minLen = minPx / tilePx;

  for (final path in args.skip(1)) {
    var bytes = File(path).readAsBytesSync();
    if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      bytes = Uint8List.fromList(GZipCodec().decode(bytes));
    }
    final tile = decodeMvtTile(bytes);
    stdout.writeln('== $path  layers=${tile.layers.length}');

    for (final layer in tile.layers) {
      final polys = buildMvtFillBucket(layer, granularity: fillGran);
      var polysKept = 0, verts = 0, vertsSimplified = 0, vertsMeshed = 0;
      var dropped = 0;
      for (final p in polys) {
        if (p.rings.isEmpty) continue;
        final outer = p.rings.first;
        if (ringIsTiny(outer, minArea)) {
          dropped++;
          continue;
        }
        polysKept++;
        for (var i = 0; i < p.rings.length; i++) {
          final r = p.rings[i];
          verts += r.length;
          final s = simplifyRing(r, tol);
          vertsSimplified += s.length;
        }
        if (buildMvtFillMesh(p.rings) != null) vertsMeshed += p.rings.first.length;
      }

      final lines = buildMvtLineBucket(layer, granularity: lineGran);
      var linePts = 0, linePtsSimplified = 0, linesDropped = 0;
      for (final l in lines) {
        if (polylineLength(l.points) < minLen) {
          linesDropped++;
          continue;
        }
        linePts += l.points.length;
        linePtsSimplified += simplifyPolyline(l.points, tol).length;
      }

      final ratio = verts == 0 ? 0 : vertsSimplified / verts;
      stdout.writeln('  ${layer.name}: fill polys=${polys.length} '
          '(kept=$polysKept, drop tiny=$dropped) verts=$verts -> $vertsSimplified '
          '(${(ratio * 100).toStringAsFixed(0)}%) · meshable=$vertsMeshed'
          ' | line pts=$linePts -> $linePtsSimplified (drop=$linesDropped)');
    }
  }
}
