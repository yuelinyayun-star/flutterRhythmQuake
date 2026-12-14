import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/sources/cwa_station_service.dart';
import 'package:flutterrhythmquake/widgets/map/cwa_station_layer.dart';
import 'package:flutterrhythmquake/widgets/map/nied_resident_station_dots.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:flutterrhythmquake/widgets/map/cwa_station_native_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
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
      final rows = [
        idle,
        low,
        highNoAlert,
        for (var i = 0; i < 450; i++) station('T-$i', 120 + i * .002, -1),
      ];
      Future<void> show({bool display0 = false, bool native = true}) =>
          tester.pumpWidget(
            MaterialApp(
              home: FlutterMap(
                mapController: controller,
                options: const MapOptions(
                  initialCenter: LatLng(23.7, 121),
                  initialZoom: 5,
                ),
                children: [
                  VectorBasemapOverlayBackendScope(
                    useNativeLayers: native,
                    child: CwaStationLayer(
                      stations: rows,
                      displayShindo0: display0,
                    ),
                  ),
                ],
              ),
            ),
          );
      CwaSymbolFrame current() => tester
          .widget<CwaStationNativeLayer>(find.byType(CwaStationNativeLayer))
          .frame;
      await show();
      final before = current();
      expect(before.rows, hasLength(453));
      expect(before.rows.map((e) => e.key), rows.map((s) => s.id));
      expect(before.dots.valid, isTrue);
      expect(find.byType(StationDotPainterLayer), findsNothing);
      highNoAlert.preparedGridLevel = 16;
      await show();
      final changed = current();
      expect(changed.sameLayout(before), isTrue);
      expect(changed.paintDelta(before, 3).single.state['rev'], 3);
      expect(changed.paintDelta(before, 3).single.id, 2);
      await show(display0: true);
      final badge = current();
      expect(badge.sameLayout(changed), isFalse);
      expect(badge.rows[1].badge!.spriteKey, 'ka_shindo_v2_7');
      final features = badge.geometry(5, 2)['features'] as List;
      expect(features, hasLength(453));
      expect(
        features[1]['properties'],
        containsPair('img', 'ka_shindo_v2_7@2.0'),
      );
      expect(features[1]['properties'], containsPair('fo', 0.0));
      await show();
      final back = current();
      expect(back.rows[1].badge, isNull);
      expect(back.rows[1].feature.dot, isNotNull);
      expect(back.sameLayout(badge), isFalse);
      rows.setAll(0, [low, highNoAlert, idle]);
      await show();
      expect(current().sameLayout(back), isFalse);
      final gpu = current().dots.features
          .map((e) => e.dot?.color.toARGB32())
          .toList();
      await show(native: false);
      expect(find.byType(CwaStationNativeLayer), findsNothing);
      final cpu = tester.widget<StationDotPainterLayer>(
        find.byType(StationDotPainterLayer),
      );
      expect(cpu.dots.map((d) => d.color.toARGB32()), gpu);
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
