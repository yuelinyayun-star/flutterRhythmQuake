import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/nied_display_detection_frame.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/sources/nied_gif_observation.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/shake_detection_service.dart';
import 'package:flutterrhythmquake/widgets/map/nied_display_catalogue.dart';
import 'package:flutterrhythmquake/widgets/map/nied_intensity_layer.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:flutterrhythmquake/widgets/map/station_gpu_overlay_layers.dart';
import 'package:latlong2/latlong.dart';

NiedStation station(int index, int level) => NiedStation(
  id: 20 + index,
  code: 'S$index',
  name: 'N$index',
  coordinate: LatLng(35, 137.0 + index * .2),
  network: 'K-Net',
  prefecture: 'Tokyo',
  expireSeconds: 10,
  level: level,
);
const stamp = 1796530000123456;
const detection = ShakeDetectionSnapshot(
  stage: ShakeDetectStage.detected,
  weakCount: 1,
  detectedCount: 2,
  strongCount: 1,
  maxShindo: 4,
  detectedStations: [
    DetectedStationEntry(
      code: 'S2',
      prefecture: 'Tokyo',
      level: 14,
      jmaShindo: 4,
      detectState: 2,
      detectReason: 'fixture',
    ),
  ],
  gridCells: {
    'g': NiedDetectionGridCell(center: LatLng(35, 137), level: 14, shindo: 3.5),
  },
  subAreaShindo: {7: 3.5},
);

void main() {
  testWidgets(
    'packed display uses exactly the legacy renderer for dots, badges and grid',
    (tester) async {
      final stations = [
        station(0, -1),
        station(1, 7),
        station(2, 14)..isActive = true,
        station(3, 20)
          ..gifLayerQualityFlags[NiedGifLayer.realtimeShindo] = {
            'missing fixture',
          },
      ];
      final catalogue = NiedDisplayCatalogue.fromStations(stations)!;
      final candidate = NiedDisplayFrame.decode(
        NiedDisplayFrame.encodeStations(
          stations,
          generation: 2,
          frameStampMicros: stamp,
        )!,
      )!;
      final view = catalogue.bind(
        candidate,
        generation: 2,
        acceptedFrameStampMicros: stamp,
        authoritativeLiveVisible: true,
      )!;
      final grids = unpackNiedDisplayDetection(
        NiedDisplayDetectionFrame.decode(
          NiedDisplayDetectionFrame.encode(
            detection,
            generation: 2,
            catalogueSignature: catalogue.signature,
            frameStampMicros: stamp,
          )!,
        )!,
      );
      List<Object?> current() {
        final dots = tester
            .widget<StationDotPainterLayer>(find.byType(StationDotPainterLayer))
            .dots;
        final badges = tester
            .widget<GpuBadgeMarkerLayer>(find.byType(GpuBadgeMarkerLayer))
            .markers;
        final grid = tester
            .widget<GpuDetectionGridLayer>(find.byType(GpuDetectionGridLayer))
            .cells;
        return [
          [
            for (final dot in dots)
              (
                dot.coordinate,
                dot.color,
                dot.radius,
                dot.fillOpacity,
                dot.borderOpacity,
                dot.borderWidth,
              ),
          ],
          [
            for (final badge in badges)
              (
                badge.coordinate,
                badge.spriteKey,
                badge.logicalSize,
                badge.sortKey,
              ),
          ],
          [
            for (final cell in grid)
              (cell.points.join('|'), cell.color, cell.strokeWidth),
          ],
        ];
      }

      Future<void> show({
        required bool typed,
        required bool display0,
        required bool forceDots,
      }) => tester.pumpWidget(
        MaterialApp(
          home: FlutterMap(
            options: const MapOptions(
              initialCenter: LatLng(35, 137),
              initialZoom: 6,
            ),
            children: [
              NiedIntensityLayer(
                stations: typed ? null : stations,
                preparedDisplay: typed ? view : null,
                detectionGridCells: typed
                    ? grids.gridCells
                    : detection.gridCells,
                displayShindo0: display0,
                informationFocusDotsOnly: forceDots,
              ),
            ],
          ),
        ),
      );

      for (final display0 in [false, true]) {
        for (final forceDots in [false, true]) {
          await show(typed: false, display0: display0, forceDots: forceDots);
          final old = current();
          await show(typed: true, display0: display0, forceDots: forceDots);
          expect(current(), old);
        }
      }
      final selected = view.materializeSummaryStation(2);
      expect(
        (selected.code, selected.level, selected.isActive, selected.prefecture),
        ('S2', 14, true, 'Tokyo'),
      );
      expect(grids.detectedStations.single.detectReason, 'fixture');
      expect(grids.subAreaShindo, detection.subAreaShindo);
    },
  );
}
