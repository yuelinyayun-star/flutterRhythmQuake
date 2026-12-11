// ignore_for_file: depend_on_referenced_packages, implementation_imports
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/sources/nied_gif_observation.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/shake_detection_service.dart';
import 'package:flutterrhythmquake/widgets/map/nied_display_catalogue.dart';
import 'package:flutterrhythmquake/widgets/map/nied_intensity_layer.dart';
import 'package:flutterrhythmquake/widgets/map/nied_station_paint_equivalence.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:flutterrhythmquake/widgets/map/station_gpu_overlay_layers.dart';
import 'package:latlong2/latlong.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart'
    show StyleController, StyleSources, StyleLayers, Source, GeoJsonData;
import 'package:maplibre_platform_interface/src/style/style_backend.dart';

NiedStation station(
  int id,
  double lon,
  int level, {
  bool missing = false,
  bool active = false,
}) {
  final point = NiedStation(
    id: id,
    code: 'n$id',
    name: 'n$id',
    coordinate: LatLng(35, lon),
    network: 'K',
    prefecture: 'Tokyo',
    expireSeconds: 10,
    level: level,
  )..isActive = active;
  if (missing)
    point.gifLayerQualityFlags[NiedGifLayer.realtimeShindo] = {'test'};
  return point;
}

NiedDisplayView bind(
  List<NiedStation> raw,
  NiedDisplayCatalogue directory,
  int clock, {
  int gen = 3,
}) {
  final frame = NiedDisplayFrame.decode(
    NiedDisplayFrame.encodeStations(
      raw,
      generation: gen,
      frameStampMicros: clock,
    )!,
  )!;
  return directory.bind(
    frame,
    generation: gen,
    acceptedFrameStampMicros: clock,
    authoritativeLiveVisible: true,
  )!;
}

class _MapStyle implements StyleController, StyleBackend {
  @override
  late final StyleSources sources = StyleSources(this, layers: () => layers);
  @override
  late final StyleLayers layers = StyleLayers(this, sources: sources);
  int dotMounts = 0, dotUpdates = 0;

  @override
  void batch(void Function() updates) => updates();
  @override
  Future<void> setPlacementTransitions({required bool enabled}) async {}
  @override
  Future<void> addSource(Source source) async {
    if (source.id.startsWith('rq_src_sdots_')) dotMounts++;
  }

  @override
  Future<void> addLayer(
    Map<String, Object?> json, {
    String? belowLayerId,
  }) async {}
  @override
  Future<void> removeLayer(String id) async {}
  @override
  Future<void> removeSource(String id) async {}
  @override
  Future<void> setGeoJsonData(String id, GeoJsonData data) async {
    if (id.startsWith('rq_src_sdots_')) dotUpdates++;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  testWidgets(
    'equivalent typed markers do not submit a second source payload',
    (tester) async {
      final style = _MapStyle();
      final controller = VectorBasemapGpuOverlayController(style);
      final old = [station(0, 137, 6)];
      final catalogue = NiedDisplayCatalogue.fromStations(old)!;
      Future<void> show(NiedDisplayView view) async {
        await tester.pumpWidget(
          MaterialApp(
            home: fm.FlutterMap(
              options: const fm.MapOptions(
                initialCenter: LatLng(35, 137),
                initialZoom: 6,
              ),
              children: [
                VectorBasemapGpuOverlayScope(
                  controller: controller,
                  child: NiedIntensityLayer(preparedDisplay: view),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(bind(old, catalogue, 111));
      expect(style.dotMounts, 1);
      expect(style.dotUpdates, 0);
      await show(bind([station(0, 137, 7)], catalogue, 222));
      expect(style.dotMounts, 1);
      expect(style.dotUpdates, 0);
      await show(bind([station(0, 137, 4)], catalogue, 333));
      expect(style.dotMounts, 1);
      expect(style.dotUpdates, 1);
    },
  );

  test(
    'same paint ignores clock/active and masked levels, not geometry or rank',
    () {
      final old = [station(0, 137, 6), station(1, 137.2, 12, missing: true)];
      final directory = NiedDisplayCatalogue.fromStations(old)!;
      final after = [
        station(0, 137, 7, active: true),
        station(1, 137.2, 18, missing: true),
      ];
      final a = bind(old, directory, 111), b = bind(after, directory, 222);
      expect(sameNiedTypedStationPaint(a, b), isTrue);
      expect(b.frame.frameStampMicros, 222);
      expect(b.isActiveAt(0), isTrue);
      expect(
        sameNiedTypedStationPaint(a, bind(after, directory, 333, gen: 4)),
        isFalse,
      );
      final rank = [station(0, 137, 8), after[1]];
      expect(sameNiedTypedStationPaint(a, bind(rank, directory, 333)), isFalse);
      final clearMissing = [after[0], station(1, 137.2, 18)];
      expect(
        sameNiedTypedStationPaint(a, bind(clearMissing, directory, 333)),
        isFalse,
      );
      final moved = [station(0, 137.1, 6), old[1]];
      expect(
        sameNiedTypedStationPaint(
          a,
          bind(moved, NiedDisplayCatalogue.fromStations(moved)!, 333),
        ),
        isFalse,
      );
    },
  );

  test('grid compares drawn border color, geometry and order', () {
    NiedDetectionGridCell c(int rank, double lon) => NiedDetectionGridCell(
      center: LatLng(35, lon),
      level: rank,
      shindo: rank.toDouble(),
    );
    expect(sameNiedGridPaint({'a': c(6, 137)}, {'a': c(7, 137)}), isTrue);
    expect(sameNiedGridPaint({'a': c(7, 137)}, {'a': c(8, 137)}), isFalse);
    expect(sameNiedGridPaint({'a': c(7, 137)}, {'a': c(7, 137.001)}), isFalse);
    expect(
      sameNiedGridPaint(
        {'a': c(7, 137), 'b': c(7, 138)},
        {'b': c(7, 138), 'a': c(7, 137)},
      ),
      isFalse,
    );
  });

  testWidgets(
    'typed dot widgets stay identical on same paint, even when grid changes',
    (tester) async {
      final old = [
        station(0, 137, 6),
        station(1, 137.2, 12, missing: true),
        station(2, 137.3, 8),
      ];
      final directory = NiedDisplayCatalogue.fromStations(old)!;
      final a = bind(old, directory, 111);
      final b = bind(
        [
          station(0, 137, 7),
          station(1, 137.2, 18, missing: true),
          station(2, 137.3, 9),
        ],
        directory,
        222,
      );
      final c = bind(
        [station(0, 137, 7), station(1, 137.2, 18), station(2, 137.3, 9)],
        directory,
        333,
      );
      Future<void> show(
        NiedDisplayView view,
        int grid, {
        required bool show0,
        required bool focus,
      }) => tester.pumpWidget(
        MaterialApp(
          home: fm.FlutterMap(
            options: const fm.MapOptions(
              initialCenter: LatLng(35, 137),
              initialZoom: 6,
            ),
            children: [
              NiedIntensityLayer(
                preparedDisplay: view,
                displayShindo0: show0,
                informationFocusDotsOnly: focus,
                detectionGridCells: {
                  'a': NiedDetectionGridCell(
                    center: const LatLng(35, 137),
                    level: grid,
                    shindo: 3.5,
                  ),
                },
              ),
            ],
          ),
        ),
      );
      final dot = find.byType(StationDotPainterLayer);
      final badge = find.byType(GpuBadgeMarkerLayer);
      for (final show0 in [false, true]) {
        for (final focus in [false, true]) {
          await show(a, 7, show0: show0, focus: focus);
          final before = (tester.widget(dot), tester.widget(badge));
          await show(b, 8, show0: show0, focus: focus);
          expect(identical(before.$1, tester.widget(dot)), isTrue);
          expect(identical(before.$2, tester.widget(badge)), isTrue);
          expect(
            tester
                .widget<GpuDetectionGridLayer>(
                  find.byType(GpuDetectionGridLayer),
                )
                .cells
                .single
                .color,
            const Color(0xFFFFFF00),
          );
          await show(c, 8, show0: show0, focus: focus);
          expect(identical(before.$1, tester.widget(dot)), isFalse);
        }
      }
    },
  );
}
