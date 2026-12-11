import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/sources/cwa_station_service.dart';
import 'package:flutterrhythmquake/widgets/map/cwa_station_layer.dart';
import 'package:flutterrhythmquake/widgets/map/nied_resident_station_dots.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:flutterrhythmquake/widgets/map/station_gpu_overlay_layers.dart';
import 'package:latlong2/latlong.dart';


CwaStation station(
  String id,
  double longitude,
  int level, {
  bool alert = false,
}) => CwaStation(
  id: id,
  code: 9,
  net: 'TREM',
  coordinate: LatLng(23.7, longitude),
  work: true,
  hasAlert: alert,
)..preparedGridLevel = level;

void main() {
  testWidgets(
    'resident plan follows exact CWA dot style, order and source IDs',
    (tester) async {
      final controller = MapController();
      final idle = station('S-idle', 120.7, -1);
      final low = station('TREM-X', 120.8, 7, alert: true);
      final highNoAlert = station('TREM-Y', 120.9, 20);
      final rows = [idle, low, highNoAlert];
      Future<void> show({bool display0 = false}) => tester.pumpWidget(
        MaterialApp(
          home: FlutterMap(
            mapController: controller,
            options: const MapOptions(
              initialCenter: LatLng(23.7, 121),
              initialZoom: 5,
            ),
            children: [
              CwaStationLayer(stations: rows, displayShindo0: display0),
            ],
          ),
        ),
      );
      ResidentStationDotLayer resident() =>
          tester.widget(find.byType(ResidentStationDotLayer));
      StationDotPainterLayer fallback() =>
          tester.widget(find.byType(StationDotPainterLayer));
      GpuBadgeMarkerLayer badges() =>
          tester.widget(find.byType(GpuBadgeMarkerLayer));
      await show();
      final before = resident().snapshot;
      expect(before.valid, isTrue);
      expect(
        before.features.map((f) => f.coordinate),
        rows.map((s) => s.coordinate),
      );
      expect(before.features.map((f) => f.dot), orderedEquals(fallback().dots));
      expect(badges().markers, isEmpty);
      expect(
        before.features.map((f) => f.id).toSet(),
        hasLength(3),
      ); // all share raw numeric code
      highNoAlert.preparedGridLevel = 16;
      await show();
      final diff = resident().snapshot.diff(before).single;
      expect(diff.id, before.features[2].id);
      expect(diff.state.keys, ['c']);
      expect(
        badges().markers,
        isEmpty,
        reason: 'level 16 without an alert remains a dot',
      );

      rows.setAll(0, [low, highNoAlert, idle]);
      await show();
      expect(resident().snapshot.features.map((f) => f.id), [
        before.features[1].id,
        before.features[2].id,
        before.features[0].id,
      ]);
      expect(
        resident().snapshot.features.map((f) => f.dot),
        orderedEquals(fallback().dots),
      );
      await show(display0: true);
      expect(find.byType(ResidentStationDotLayer), findsNothing);
      expect(badges().markers.single.coordinate, low.coordinate);
      expect(badges().markers.single.spriteKey, 'ka_shindo_v2_7');
      expect(fallback().dots.map((d) => d.coordinate), [
        highNoAlert.coordinate,
        idle.coordinate,
      ]);
      await show();
      expect(
        find.byType(ResidentStationDotLayer),
        findsNothing,
        reason: 'do not re-enter in this activation after badge',
      );
      expect(badges().markers, isEmpty);
      expect(fallback().dots.length, 3);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );

  test('zoom paint suppression compares against last submitted paint', () {
    const position = LatLng(23.7, 121);
    ResidentStationDotSnapshot at(double fill, double border) =>
        ResidentStationDotSnapshot([
          (
            id: 9,
            coordinate: position,
            dot: StationDot(
              coordinate: position,
              color: Colors.red,
              radius: 3,
              fillOpacity: fill,
              borderOpacity: border,
              borderWidth: 1,
            ),
          ),
        ]);
    final submitted = at(.30, .5);
    expect(at(.33, .55).legacyZoomSizedPaintEquivalent(submitted), isTrue);
    expect(at(.35, .55).legacyZoomSizedPaintEquivalent(submitted), isFalse);
    expect(at(.33, .59).legacyZoomSizedPaintEquivalent(submitted), isFalse);
  });
}
