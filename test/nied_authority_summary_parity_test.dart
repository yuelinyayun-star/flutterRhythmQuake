import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/shake_detection_service.dart';
import 'package:flutterrhythmquake/widgets/map/nied_display_catalogue.dart';
import 'package:flutterrhythmquake/widgets/map/station_summary_projection.dart';
import 'package:flutterrhythmquake/widgets/map/station_summary_worker.dart';
import 'package:flutterrhythmquake/widgets/ui/station_dashboard.dart';
import 'package:latlong2/latlong.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'typed station sidebar crosses isolate and matches legacy Rust summary',
    () async {
      final worker = StationSummaryWorker();
      addTearDown(worker.dispose);
      final stations = [
        NiedStation(
          id: 21,
          code: 'a',
          name: 'A',
          coordinate: const LatLng(35, 137),
          network: 'K-Net',
          prefecture: 'Tokyo',
          expireSeconds: 10,
          level: 11,
        )..isActive = true,
        NiedStation(
          id: 22,
          code: 'b',
          name: 'B',
          coordinate: const LatLng(35.2, 137.1),
          network: 'K-Net',
          prefecture: 'Kanagawa',
          expireSeconds: 10,
          level: 12,
        )..isActive = true,
        NiedStation(
          id: 23,
          code: 'c',
          name: 'C',
          coordinate: const LatLng(35.6, 137.2),
          network: 'K-Net',
          prefecture: 'Gumma',
          expireSeconds: 10,
          level: 18,
        ),
      ];
      const detection = ShakeDetectionSnapshot(
        stage: ShakeDetectStage.strong,
        weakCount: 0,
        detectedCount: 2,
        strongCount: 1,
        maxShindo: 4,
        gridCells: {
          'a': NiedDetectionGridCell(
            center: LatLng(35, 137),
            level: 14,
            shindo: 3.5,
          ),
        },
      );
      final catalogue = NiedDisplayCatalogue.fromStations(stations)!;
      const stamp = 1796530000123456;
      NiedDisplayView typed(int epoch) {
        final frame = NiedDisplayFrame.decode(
          NiedDisplayFrame.encodeStations(
            stations,
            generation: epoch,
            frameStampMicros: stamp,
          )!,
        )!;
        return catalogue.bind(
          frame,
          generation: epoch,
          acceptedFrameStampMicros: stamp,
          authoritativeLiveVisible: true,
        )!;
      }

      StationSummaryRequest make({
        NiedDisplayView? view,
        Set<String>? changed,
      }) => StationSummaryRequest(
        nied: view == null ? stations : const [],
        niedDisplay: view,
        detection: detection,
        kma: const [],
        cwa: const [],
        palert: const [],
        seisjs: const [],
        snet: const [],
        lpgm: null,
        windowEnd: DateTime.utc(2026, 12, 6),
        changed: changed,
      );
      Object snapshot(StationSummaryData data) => [
        (
          data.niedMaxStation?.id,
          data.niedMaxStation?.level,
          data.niedMaxStation?.code,
          data.niedMaxStation?.name,
          data.niedMaxStation?.isActive,
        ),
        [
          for (final area in data.niedDetect!.visualAreas)
            (area.name, area.jmaShindo),
        ],
        (
          data.niedDetect!.stage,
          data.niedDetect!.maxShindo,
          data.niedDetect!.visualGridCount,
        ),
      ];
      final baseline = snapshot((await worker.project(make()))!);
      expect(
        snapshot(
          (await worker.project(
            make(view: typed(2), changed: {'nied', 'detection'}),
          ))!,
        ),
        baseline,
      );
      expect(
        snapshot(
          (await worker.project(
            make(view: typed(2), changed: {'nied', 'detection'}),
          ))!,
        ),
        baseline,
      );
      expect(
        snapshot((await worker.project(make(changed: {'nied', 'detection'})))!),
        baseline,
      );
    },
    skip: !StationSummaryProjection.supported,
  );
}
