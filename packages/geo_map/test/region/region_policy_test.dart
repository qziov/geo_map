import 'package:flutter_test/flutter_test.dart';
import 'package:geo_map/geo_map.dart';

void main() {
  test('RegionPolicy presets cover the expected semantics', () {
    expect(RegionPolicy.standard.featureTest, RegionFeatureTest.contains);
    expect(RegionPolicy.standard.clipGeometry, isTrue);
    expect(RegionPolicy.standard.filterSymbols, isTrue);
    expect(RegionPolicy.standard.clipSymbols, isFalse);

    expect(RegionPolicy.boundsOnly.featureTest, RegionFeatureTest.bounds);
    expect(RegionPolicy.boundsOnly.clipGeometry, isFalse);
    expect(RegionPolicy.boundsOnly.filterSymbols, isFalse);

    expect(RegionPolicy.filterOnly.clipGeometry, isFalse);
    expect(RegionPolicy.clipOnly.featureTest, RegionFeatureTest.none);
    expect(RegionPolicy.clipOnly.filterSymbols, isFalse);
    expect(RegionPolicy.strict.clipSymbols, isTrue);
  });

  test('RegionPolicy value equality and copyWith', () {
    const custom = RegionPolicy(
      featureTest: RegionFeatureTest.bounds,
      clipGeometry: false,
      tileRoi: false,
    );
    expect(
      custom,
      equals(const RegionPolicy(
        featureTest: RegionFeatureTest.bounds,
        clipGeometry: false,
        tileRoi: false,
      )),
    );
    expect(custom.copyWith(tileRoi: true).tileRoi, isTrue);
    expect(custom.copyWith(tileRoi: true), isNot(equals(custom)));
  });
}
