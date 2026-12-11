import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_layer.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

MapCamera outer(double longitude, [Size size = const Size(700, 500)]) =>
    MapCamera(
      crs: const Epsg3857(),
      center: LatLng(30, longitude),
      zoom: 6,
      rotation: 0,
      nonRotatedSize: size,
      minZoom: 3,
      maxZoom: 18,
    );

ml.CameraPosition native(double longitude, {double zoom = 5}) =>
    ml.CameraPosition(
      center: ml.Geographic(lat: 30, lon: longitude),
      zoom: zoom,
      bearing: 0,
      pitch: 0,
    );

void main() {
  test('long eastward drag stays in the world reached by the gesture', () {
    final oldOuter = outer(0);
    final before = mapCameraForPresentedNativeFrame(
      oldOuter,
      native(179),
      longitudeReference: 179,
    );
    final after = mapCameraForPresentedNativeFrame(
      oldOuter,
      native(-179),
      longitudeReference: 181,
      previous: before,
    );
    expect(after.center.longitude, 181);
    expect(after.pixelOrigin.dx - before.pixelOrigin.dx, closeTo(91, 1));
    expect(after.zoom, 6);
  });

  test(
    'normalizing the controller at gesture end does not rebase the frame',
    () {
      final duringDrag = mapCameraForPresentedNativeFrame(
        outer(177),
        native(-179),
        longitudeReference: 181,
      );
      final afterEnd = mapCameraForPresentedNativeFrame(
        outer(-179),
        native(-179),
        longitudeReference: 181,
        previous: duringDrag,
      );
      expect(afterEnd, same(duringDrag));
    },
  );

  test('long westward drag and programmatic jumps use different anchors', () {
    final west = mapCameraForPresentedNativeFrame(
      outer(0),
      native(179),
      longitudeReference: -181,
    );
    expect(west.center.longitude, -181);
    final moved = mapCameraForPresentedNativeFrame(
      outer(179),
      native(179),
      previous: west,
    );
    expect(moved.center.longitude, 179);
  });

  test('identical native geometry retains camera caches unless resized', () {
    final first = mapCameraForPresentedNativeFrame(outer(117), native(117));
    final repeated = mapCameraForPresentedNativeFrame(
      outer(117),
      native(117),
      previous: first,
    );
    expect(repeated, same(first));
    final resized = mapCameraForPresentedNativeFrame(
      outer(117, const Size(900, 500)),
      native(117),
      previous: first,
    );
    expect(resized, isNot(same(first)));
    expect(resized.nonRotatedSize.width, 900);
    expect(
      mapCameraForPresentedNativeFrame(
        outer(117),
        native(117, zoom: double.nan),
        previous: first,
      ),
      same(first),
    );
  });
}
