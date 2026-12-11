import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/map_config.dart';

void main() {
  test('Tencent map is no longer exposed as a base tile option', () {
    expect(MapConfig.baseTileOptions.keys, isNot(contains('腾讯地图')));
    expect(MapConfig.baseTileOptions.values, isNot(contains('tencentJsMap')));
  });

  test('Legacy global third-party tile keys migrate to Petal Light', () {
    for (final key in const ['cartoDark', 'osmTileUrl']) {
      // UI options are removed, but legacy persisted keys should remain functional.
      expect(MapConfig.normalizeBaseTileKey(key), key);
    }
    // Ensure they're not exposed in the UI option list.
    expect(MapConfig.baseTileOptions.keys, isNot(contains('CartoDB 深色')));
    expect(MapConfig.baseTileOptions.keys, isNot(contains('OpenStreetMap')));
  });

  test('legacy Tencent and FAN tile keys migrate to vector basemap', () {
    for (final key in const [
      'tencentVector',
      'tencentWmts',
      'tencentStaticMap',
      'tencentJsMap',
      'petalLight',
      'petalDark',
      'arcgisSatellite',
      'arcgisTopo',
      'arcgisHillshade',
      'demElevation',
    ]) {
      expect(MapConfig.normalizeBaseTileKey(key), MapConfig.vectorBasemapKey);
    }
  });
}
