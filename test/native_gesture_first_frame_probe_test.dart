import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_layer.dart';
import 'package:maplibre/maplibre.dart' as ml;

ml.CameraPosition camera(double lon, {double zoom = 5}) => ml.CameraPosition(
  center: ml.Geographic(lon: lon, lat: 33),
  zoom: zoom,
  bearing: 0,
  pitch: 0,
);

void main() {
  test(
    'one wake request after accepted motion, no stale native camera witness',
    () {
      final probe = NativeGestureFirstFrameProbe();
      final initial = camera(130);
      final moved = camera(130.02);
      final next = camera(130.04);
      probe.begin(initial);
      expect(probe.request(initial), isFalse);
      expect(probe.request(moved), isTrue);
      expect(probe.request(next), isFalse);
      expect(probe.observeShown(initial), isFalse);
      expect(probe.observeShown(camera(133)), isFalse);
      expect(probe.observeShown(moved), isTrue);
      expect(probe.observeShown(next), isFalse);
      expect(probe.request(camera(130.08)), isFalse);
    },
  );

  test('wrapped longitude aliases are not false changed-camera witnesses', () {
    final probe = NativeGestureFirstFrameProbe()..begin(camera(179.9));
    expect(probe.request(camera(-180.1)), isFalse);
    expect(probe.observeShown(camera(-180.1)), isFalse);
    expect(probe.request(camera(180.1)), isTrue);
    expect(probe.observeShown(camera(-179.9)), isTrue);
  });

  test(
    'unknown cold baseline and ended gestures fail closed; next can wake',
    () {
      final probe = NativeGestureFirstFrameProbe()..begin(null);
      expect(probe.request(camera(130)), isFalse);
      expect(probe.observeShown(camera(130)), isFalse);
      probe.begin(camera(130));
      expect(probe.request(camera(130, zoom: 5.1)), isTrue);
      probe.end();
      expect(probe.observeShown(camera(130, zoom: 5.1)), isFalse);
      probe.begin(camera(130));
      expect(probe.request(camera(130, zoom: 5.1)), isTrue);
    },
  );
}
