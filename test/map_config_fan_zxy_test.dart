import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/map_config.dart';

void main() {
  const fanTileKeys = <String>[
    'petalDark',
    'petalLight',
    'arcgisSatellite',
    'arcgisTopo',
    'arcgisHillshade',
    'demElevation',
    'cloudLayer',
    'rainLayer',
    'cnContour',
  ];

  test('FAN tile keys are removed from options and normalize to vector basemap', () {
    for (final key in const [
      'petalDark',
      'petalLight',
      'arcgisSatellite',
      'arcgisTopo',
      'arcgisHillshade',
      'demElevation',
    ]) {
      expect(MapConfig.baseTileOptions.values, isNot(contains(key)));
      expect(MapConfig.normalizeBaseTileKey(key), MapConfig.vectorBasemapKey);
      expect(MapConfig.urlByKey(key), isEmpty);
    }
    for (final key in const ['cloudLayer', 'rainLayer', 'cnContour']) {
      expect(MapConfig.overlayOptions.values, isNot(contains(key)));
      expect(MapConfig.isRemovedOverlayKey(key), isTrue);
      expect(MapConfig.urlByKey(key), isEmpty);
    }
  });

  test('FAN tile sources are not treated as TMS', () {
    for (final key in fanTileKeys) {
      expect(MapConfig.isTmsTileKey(key), isFalse);
    }
  });

  test('GFS wind is data-backed rather than a FAN tile overlay', () {
    expect(MapConfig.overlayOptions['GFS 风场'], 'windLayer');
    expect(MapConfig.urlByKey('windLayer'), isEmpty);
  });

  test('Jian basemaps use the published XYZ paths without a token', () {
    const sources = <String, String>{
      'jianSatellite': 'arcwi',
      MapConfig.jianSatelliteRoadsKey: 'arcwi',
      'jianOcean': 'arcwob',
      'jianHillshade': 'arcwh',
      'jianTerrain': 'arcterr',
      'jianPhysical': 'arcphys',
      'jianRelief': 'arcshade',
    };
    for (final entry in sources.entries) {
      expect(MapConfig.normalizeBaseTileKey(entry.key), entry.key);
      expect(MapConfig.isJianTileKey(entry.key), isTrue);
      expect(
        MapConfig.urlByKey(entry.key),
        'https://tilemap.sismotide.top/${entry.value}/{z}/{x}/{y}',
      );
      expect(MapConfig.isTmsTileKey(entry.key), isFalse);
    }
    expect(
      MapConfig.jianTransportation,
      'https://tilemap.sismotide.top/arctrans/{z}/{x}/{y}',
    );
    expect(MapConfig.jianTransportationMaxNativeZoom, 13);
    expect(MapConfig.maxNativeZoomByKey('jianSatellite'), 18);
    expect(MapConfig.maxNativeZoomByKey(MapConfig.jianSatelliteRoadsKey), 18);
    expect(MapConfig.maxNativeZoomByKey('jianOcean'), 10);
    expect(MapConfig.maxNativeZoomByKey('jianHillshade'), 15);
    expect(MapConfig.maxNativeZoomByKey('jianTerrain'), 9);
    expect(MapConfig.maxNativeZoomByKey('jianPhysical'), 8);
    expect(MapConfig.maxNativeZoomByKey('jianRelief'), 13);
    expect(MapConfig.maxNativeZoomByKey('petalLight'), 19);
  });
}
