/// MVT（Mapbox Vector Tile）**编码器**。
///
/// ## 为什么要有编码器
///
/// `MvtVectorLayer` 的解码侧（`decode pool` / bucket 构建 / `unitXYZ` / 瓦片
/// LRU / 裁剪 / 符号碰撞）已经为 60fps 调过一遍。把 GeoJSON 预切成瓦片后，只要
/// 能产出**合法的 MVT 字节**，GeoJSON 就能直接复用那条管线——而不是给 GeoJSON
/// 另写一套渲染器（`style_vector_layer.dart` 的每帧全量路径正是这么来的）。
///
/// 代价是一次「编码 → 解码」往返；收益是把「每帧 O(全量顶点)」换成「每帧
/// O(可见瓦片顶点)」，且解码发生在 worker isolate 上。若日后 `pm=decode`
/// 显示编码开销明显，可以改为在 worker 里直接产出 `MvtTile` 结构，跳过序列化。
///
/// 编码遵循 MVT 2.1 规范：
/// * `Tile.layers` = 3，`Layer.version` = 15、`Layer.extent` = 5、`Layer.name` = 1；
/// * 要素的 `tags` 是对 `keys` / `values` 表的索引对，本编码器自动去重；
/// * 几何用 `MoveTo/LineTo/ClosePath` 命令整数 + **zigzag** 增量坐标表示；
/// * 面的外环在瓦片坐标系（y 向下）里必须是**顺时针**（`mvtRingSignedArea > 0`），
///   内环相反——与 `classifyMvtPolygonRings` 的口径一致。
library;

import 'dart:convert';
import 'dart:typed_data';

import '../geojson_vt/geo_json_vt.dart' show VtGeomKind, VtTile, VtTileFeature;
import '../math/geo_geometry.dart' show Vec2;

/// 把一块 [VtTile] 编码成 MVT 字节。
///
/// [layerName] 是样式里 `source-layer` 要引用的名字——整份 GeoJSON 只产出**一个**
/// 图层，要素靠属性 + `filter` 区分（与 MapLibre 对 geojson source 的处理一致）。
Uint8List encodeVtTileToMvt(VtTile tile, {String layerName = 'geojson'}) {
  final keys = <String>[];
  final keyIndex = <String, int>{};
  final values = <Object?>[];
  final valueIndex = <Object, int>{};

  final features = <Uint8List>[];
  for (final feature in tile.features) {
    final commands = _geometryCommands(feature);
    if (commands.isEmpty) continue;

    final tags = <int>[];
    for (final entry in feature.properties.entries) {
      final value = entry.value;
      if (!_isEncodable(value)) continue;
      final ki = keyIndex.putIfAbsent(entry.key, () {
        keys.add(entry.key);
        return keys.length - 1;
      });
      final vi = valueIndex.putIfAbsent(value!, () {
        values.add(value);
        return values.length - 1;
      });
      tags
        ..add(ki)
        ..add(vi);
    }

    final body = _Pbf();
    final id = feature.id;
    if (id != null && id >= 0) body.uint(1, id);
    if (tags.isNotEmpty) body.packed(2, tags);
    body.uint(3, _geomType(feature.kind));
    body.packed(4, commands);
    features.add(body.takeBytes());
  }

  final layer = _Pbf();
  layer.uint(15, 2); // version
  layer.string(1, layerName);
  if (tile.extent > 0) layer.uint(5, tile.extent);
  for (final feature in features) {
    layer.bytes(2, feature);
  }
  for (final key in keys) {
    layer.string(3, key);
  }
  for (final value in values) {
    layer.message(4, _encodeValue(value));
  }

  final out = _Pbf();
  out.message(3, layer);
  return out.takeBytes();
}

/// 属性值是否能进 MVT 的 `values` 表（字符串 / 数字 / 布尔）。
bool _isEncodable(Object? value) =>
    value is String || value is num || value is bool;

int _geomType(VtGeomKind kind) => switch (kind) {
      VtGeomKind.point => 1,
      VtGeomKind.line => 2,
      VtGeomKind.polygon => 3,
    };

_Pbf _encodeValue(Object? value) {
  final out = _Pbf();
  if (value is String) {
    out.string(1, value);
  } else if (value is bool) {
    out.uint(7, value ? 1 : 0);
  } else if (value is int) {
    if (value >= 0) {
      out.uint(5, value);
    } else {
      out.sint(6, value);
    }
  } else if (value is num) {
    out.doubleField(3, value.toDouble());
  }
  return out;
}

// ── 几何 ────────────────────────────────────────────────────────────────────

const int _cmdMoveTo = 1;
const int _cmdLineTo = 2;
const int _cmdClosePath = 7;

/// 生成 MVT 几何命令整数序列（`[命令, 参数...]` 平铺）。
///
/// 增量坐标贯穿整条要素（跨多个 part 也不重置），这是规范要求——解码器只维护
/// 一个游标。
List<int> _geometryCommands(VtTileFeature feature) {
  final out = <int>[];
  var cursorX = 0;
  var cursorY = 0;

  void moveTo(int x, int y) {
    out
      ..add((1 << 3) | _cmdMoveTo)
      ..add(_zigzag(x - cursorX))
      ..add(_zigzag(y - cursorY));
    cursorX = x;
    cursorY = y;
  }

  void lineTo(List<Vec2> points, int from, int count) {
    out.add((count << 3) | _cmdLineTo);
    for (var i = from; i < from + count; i++) {
      final x = points[i].x.round();
      final y = points[i].y.round();
      out
        ..add(_zigzag(x - cursorX))
        ..add(_zigzag(y - cursorY));
      cursorX = x;
      cursorY = y;
    }
  }

  switch (feature.kind) {
    case VtGeomKind.point:
      final points = <Vec2>[];
      for (final ring in feature.geometry) {
        if (ring.isEmpty) continue;
        final p = ring.first;
        if (points.isNotEmpty && _sameRounded(points.last, p)) continue;
        points.add(p);
      }
      if (points.isEmpty) return const <int>[];
      out.add((points.length << 3) | _cmdMoveTo);
      for (final p in points) {
        final x = p.x.round();
        final y = p.y.round();
        out
          ..add(_zigzag(x - cursorX))
          ..add(_zigzag(y - cursorY));
        cursorX = x;
        cursorY = y;
      }
      return out;

    case VtGeomKind.line:
      for (final line in feature.geometry) {
        final points = _dedupe(line);
        if (points.length < 2) continue;
        moveTo(points.first.x.round(), points.first.y.round());
        lineTo(points, 1, points.length - 1);
      }
      return out;

    case VtGeomKind.polygon:
      for (final ring in feature.geometry) {
        final points = _dedupe(ring);
        // ClosePath 自己负责闭合，几何里不能带重复的尾点（会多出一个零长度
        // 线段，三角化时会退化成零面积三角形）。
        final open = points.length >= 2 && _sameRounded(points.last, points.first)
            ? points.sublist(0, points.length - 1)
            : points;
        if (open.length < 3) continue;
        moveTo(open.first.x.round(), open.first.y.round());
        lineTo(open, 1, open.length - 1);
        out.add((1 << 3) | _cmdClosePath);
      }
      return out;
  }
}

List<Vec2> _dedupe(List<Vec2> points) {
  if (points.length < 2) return points;
  final out = <Vec2>[points.first];
  for (var i = 1; i < points.length; i++) {
    if (!_sameRounded(out.last, points[i])) out.add(points[i]);
  }
  return out;
}

bool _sameRounded(Vec2 a, Vec2 b) =>
    a.x.round() == b.x.round() && a.y.round() == b.y.round();

int _zigzag(int value) => (value << 1) ^ (value >> 63);

// ── protobuf 写出 ───────────────────────────────────────────────────────────

/// 最小 protobuf writer：只需要 varint / 长度前缀字节串 / 字符串 / packed。
class _Pbf {
  final BytesBuilder _out = BytesBuilder(copy: true);

  int get length => _out.length;

  Uint8List takeBytes() => _out.takeBytes();

  void varint(int value) {
    if (value < 0) {
      // 64 位二补码的 10 字节形式（`int_value` 允许负数）。
      var v = value;
      for (var i = 0; i < 9; i++) {
        _out.addByte((v & 0x7f) | 0x80);
        v >>= 7;
      }
      _out.addByte(v & 0x01);
      return;
    }
    while (value > 0x7f) {
      _out.addByte((value & 0x7f) | 0x80);
      value >>= 7;
    }
    _out.addByte(value);
  }

  void tag(int field, int wire) => varint((field << 3) | wire);

  void uint(int field, int value) {
    tag(field, 0);
    varint(value);
  }

  void sint(int field, int value) {
    tag(field, 0);
    varint(_zigzag(value));
  }

  void doubleField(int field, double value) {
    final data = ByteData(8)..setFloat64(0, value, Endian.little);
    bytes(field, data.buffer.asUint8List());
  }

  void string(int field, String value) => bytes(field, utf8.encode(value));

  void bytes(int field, List<int> data) {
    tag(field, 2);
    varint(data.length);
    _out.add(data);
  }

  void message(int field, _Pbf body) => bytes(field, body.takeBytes());

  /// `repeated ... [packed = true]`：一串 varint 打成一个 length-delimited 块。
  void packed(int field, List<int> values) {
    final body = _Pbf();
    for (final value in values) {
      body.varint(value);
    }
    message(field, body);
  }
}
