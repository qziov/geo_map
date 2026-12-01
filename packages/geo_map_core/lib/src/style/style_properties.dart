/// Known paint/layout properties for the M1 layer types, with defaults.
///
/// Aligns with `@maplibre/maplibre-gl-style-spec` `reference/v8.json`
/// (`paint_fill:6383`, `paint_line:6896`, `layout_fill:966`, `layout_line:1175`,
/// `paint_symbol`/`layout_symbol`). Defaults match `v8.json`
/// (`fill-color` `#000000`, `line-width` 1, `text-size` 16, …).
///
/// `symbol` covers the v8 symbol subset the Canvas painter implements:
/// `text-field`/`text-size`/`text-allow-overlap`/`text-ignore-placement`/
/// `symbol-sort-key`/`text-color`/`text-halo-*`/`text-opacity`, plus icons
/// (`icon-image`/`icon-size`/`icon-color`/`icon-allow-overlap`/
/// `icon-ignore-placement`), `text-anchor`/`icon-anchor` (+ offsets), rotation
/// (`text-rotate`/`icon-rotate`), and `symbol-placement: line`.
library;

enum StylePropertyType { number, color, boolean, string, array }

class StylePropertyDef {
  const StylePropertyDef(
    this.type, {
    this.defaultValue,
    this.dataDriven = false,
    this.interpolated = false,
  });

  final StylePropertyType type;
  final Object? defaultValue;
  final bool dataDriven;
  final bool interpolated;
}

/// `layerType -> paint property -> definition`.
const Map<String, Map<String, StylePropertyDef>> layerPaintDefs = {
  // `raster` is an image overlay keyed by a runtime ImageSource id in
  // `GeoStyleController`. The style document only carries its description;
  // no dart:ui object leaks into geo_map_core.
  'raster': {
    'raster-opacity': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, interpolated: true),
    // Whether the source image is Web-Mercator rendered (radar / WAFS) and
    // the mesh must sample Mercator y rather than linear latitude.
    'mercator-sampling': StylePropertyDef(StylePropertyType.boolean,
        defaultValue: false),
    // 颜色调整（与 MapLibre raster 语义一致）：
    // 亮度重映射 [min,max] → 对比度 (-1..1) → 饱和度 (-1..1)。
    'raster-brightness-min': StylePropertyDef(StylePropertyType.number,
        defaultValue: 0, interpolated: true),
    'raster-brightness-max': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, interpolated: true),
    'raster-contrast': StylePropertyDef(StylePropertyType.number,
        defaultValue: 0, interpolated: true),
    'raster-saturation': StylePropertyDef(StylePropertyType.number,
        defaultValue: 0, interpolated: true),
  },
  'background': {
    'background-color': StylePropertyDef(StylePropertyType.color,
        defaultValue: '#000000', interpolated: true),
    'background-opacity': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, interpolated: true),
  },
  'fill': {
    'fill-color': StylePropertyDef(StylePropertyType.color,
        defaultValue: '#000000', dataDriven: true, interpolated: true),
    'fill-opacity': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, interpolated: true),
    'fill-outline-color': StylePropertyDef(StylePropertyType.color,
        dataDriven: true, interpolated: true),
    'fill-antialias':
        StylePropertyDef(StylePropertyType.boolean, defaultValue: true),
  },
  'line': {
    'line-color': StylePropertyDef(StylePropertyType.color,
        defaultValue: '#000000', dataDriven: true, interpolated: true),
    'line-width': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, dataDriven: true, interpolated: true),
    'line-opacity': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, interpolated: true),
    'line-gap-width': StylePropertyDef(StylePropertyType.number,
        defaultValue: 0, dataDriven: true, interpolated: true),
  },
  'symbol': {
    'text-color': StylePropertyDef(StylePropertyType.color,
        defaultValue: '#000000', dataDriven: true, interpolated: true),
    'text-opacity': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, interpolated: true),
    'text-halo-color': StylePropertyDef(StylePropertyType.color,
        defaultValue: 'rgba(0,0,0,0)', dataDriven: true, interpolated: true),
    'text-halo-width': StylePropertyDef(StylePropertyType.number,
        defaultValue: 0, dataDriven: true, interpolated: true),
    'icon-color': StylePropertyDef(StylePropertyType.color,
        defaultValue: '#000000', dataDriven: true, interpolated: true),
  },
};

/// `layerType -> layout property -> definition`.
const Map<String, Map<String, StylePropertyDef>> layerLayoutDefs = {
  'background': {
    'visibility':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'visible'),
  },
  'fill': {
    'fill-sort-key':
        StylePropertyDef(StylePropertyType.number, dataDriven: true),
    'visibility':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'visible'),
  },
  'symbol': {
    'text-field': StylePropertyDef(StylePropertyType.string, dataDriven: true),
    'text-size': StylePropertyDef(StylePropertyType.number,
        defaultValue: 16, dataDriven: true, interpolated: true),
    'text-allow-overlap':
        StylePropertyDef(StylePropertyType.boolean, defaultValue: false),
    'text-ignore-placement':
        StylePropertyDef(StylePropertyType.boolean, defaultValue: false),
    'text-anchor':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'center'),
    'text-offset': StylePropertyDef(StylePropertyType.array, defaultValue: [0, 0]),
    'symbol-placement':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'point'),
    'symbol-sort-key':
        StylePropertyDef(StylePropertyType.number, dataDriven: true),
    'icon-image': StylePropertyDef(StylePropertyType.string, dataDriven: true),
    'icon-size': StylePropertyDef(StylePropertyType.number,
        defaultValue: 1, dataDriven: true, interpolated: true),
    'icon-anchor':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'center'),
    'icon-offset': StylePropertyDef(StylePropertyType.array, defaultValue: [0, 0]),
    'icon-allow-overlap':
        StylePropertyDef(StylePropertyType.boolean, defaultValue: false),
    'icon-ignore-placement':
        StylePropertyDef(StylePropertyType.boolean, defaultValue: false),
    'text-rotate': StylePropertyDef(StylePropertyType.number, defaultValue: 0),
    'icon-rotate': StylePropertyDef(StylePropertyType.number, defaultValue: 0),
    'visibility':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'visible'),
  },
  'line': {
    'line-join':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'miter'),
    'line-cap': StylePropertyDef(StylePropertyType.string, defaultValue: 'butt'),
    'line-sort-key':
        StylePropertyDef(StylePropertyType.number, dataDriven: true),
    'visibility':
        StylePropertyDef(StylePropertyType.string, defaultValue: 'visible'),
  },
};
