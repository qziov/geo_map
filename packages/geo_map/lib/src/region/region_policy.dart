/// Per-layer semantics for applying a [RegionSnapshot].
///
/// The same region state can be used in different modes: a lightweight
/// "bounds only" preview, a strict feature filter, a pure visual mask, or the
/// default filter + clip combination.
library;

/// How vector features are tested against the region.
enum RegionFeatureTest {
  /// Skip feature filtering entirely.
  none,

  /// Only compare the feature / tile bounding box with the region bbox.
  bounds,

  /// Points use exact point-in-polygon; lines/polygons use bbox conservatively.
  contains,
}

class RegionPolicy {
  const RegionPolicy({
    this.featureTest = RegionFeatureTest.contains,
    this.clipGeometry = true,
    this.filterSymbols = true,
    this.clipSymbols = false,
    this.tileRoi = true,
  });

  /// Feature-level rejection mode (vector layers / MVT buckets).
  final RegionFeatureTest featureTest;

  /// Clip fill/line/raster output to the projected region path.
  final bool clipGeometry;

  /// Filter symbols by their anchor point (exact when featureTest=contains).
  final bool filterSymbols;

  /// Pixel-clip symbols too. Off by default to avoid half labels.
  final bool clipSymbols;

  /// Restrict MVT tile selection to tiles intersecting the region bbox.
  final bool tileRoi;

  /// Default: feature containment (points exact) + pixel clip, no symbol clip.
  static const RegionPolicy standard = RegionPolicy();

  /// Coarse preview: bbox-only filtering, no pixel clip.
  static const RegionPolicy boundsOnly = RegionPolicy(
    featureTest: RegionFeatureTest.bounds,
    clipGeometry: false,
    filterSymbols: false,
  );

  /// Filter features but do not clip crossing geometry.
  static const RegionPolicy filterOnly = RegionPolicy(
    featureTest: RegionFeatureTest.contains,
    clipGeometry: false,
  );

  /// Pure visual mask: keep all features, clip fill/line/raster paint.
  static const RegionPolicy clipOnly = RegionPolicy(
    featureTest: RegionFeatureTest.none,
    clipGeometry: true,
    filterSymbols: false,
  );

  /// Strict visual: filter + clip everything, including symbols.
  static const RegionPolicy strict = RegionPolicy(clipSymbols: true);

  RegionPolicy copyWith({
    RegionFeatureTest? featureTest,
    bool? clipGeometry,
    bool? filterSymbols,
    bool? clipSymbols,
    bool? tileRoi,
  }) =>
      RegionPolicy(
        featureTest: featureTest ?? this.featureTest,
        clipGeometry: clipGeometry ?? this.clipGeometry,
        filterSymbols: filterSymbols ?? this.filterSymbols,
        clipSymbols: clipSymbols ?? this.clipSymbols,
        tileRoi: tileRoi ?? this.tileRoi,
      );

  @override
  bool operator ==(Object other) =>
      other is RegionPolicy &&
      other.featureTest == featureTest &&
      other.clipGeometry == clipGeometry &&
      other.filterSymbols == filterSymbols &&
      other.clipSymbols == clipSymbols &&
      other.tileRoi == tileRoi;

  @override
  int get hashCode =>
      Object.hash(featureTest, clipGeometry, filterSymbols, clipSymbols, tileRoi);
}
