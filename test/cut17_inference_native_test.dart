import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:flutterrhythmquake/widgets/map/quake_map_view.dart';
import 'package:flutterrhythmquake/core/source_estimation/source_estimation_models.dart';
import 'support/actual_inference_sources.dart';

class _CaptureStyle extends Fake implements ml.StyleController {
  final added = <String>{}, retired = <String>{};
  @override
  Future<void> setPlacementTransitions({required bool enabled}) async {}
  @override
  Future<void> addImageFromUiImage({
    required String id,
    required ui.Image image,
    double pixelRatio = 1,
    ml.StyleImageOptions options = const ml.StyleImageOptions(),
  }) async {
    expect(image.width, greaterThan(0));
    expect(image.height, greaterThan(0));
    added.add(id);
  }

  @override
  Future<void> removeImage(String id) async {
    retired.add(id);
  }
}

class _Capture extends VectorBasemapGpuOverlayController {
  _Capture(super.style);
  final frames = <String, List>{},
      ordered = <String, List<ml.StyleLayer>>{},
      counts = <String, int>{};
  @override
  Future<void> removeGroup(String id) async {
    frames.remove(id);
    ordered.remove(id);
  }

  @override
  Future<bool> upsertGeoJsonGroup({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required ml.GeoJsonData data,
    required List<ml.StyleLayer> Function(String) buildLayers,
    VectorBasemapGpuLayerSlot Function(ml.StyleLayer)? layerSlot,
    String? traceLabel,
    void Function(List<ml.StyleLayer>)? updateExistingLayers,
    bool rebuildLayers = false,
  }) async {
    frames[groupId] = (data.toJson()['features'] as List);
    ordered[groupId] = buildLayers('source-$groupId');
    if (const bool.fromEnvironment('CUT17_INFERENCE_STYLE_DUMP') &&
        frames[groupId]!.isNotEmpty) {
      final dir = Directory('build/cut17-native-inference')
        ..createSync(recursive: true);
      File('${dir.path}/${slot.name}.json').writeAsStringSync(
        jsonEncode({
          'geo': data.toJson(),
          'layers': [for (final l in ordered[groupId]!) l.toJson()],
        }),
      );
    }
    counts[slot.name] = (counts[slot.name] ?? 0) + 1;
    return true;
  }

  List<dynamic> forSlot(VectorBasemapGpuLayerSlot slot) => [
    for (final entry in frames.entries)
      if (entry.key.startsWith('${slot.name}_')) ...entry.value,
  ];
}

const _nara = LatLng(34.15, 135.7833333333);
Widget host(
  Widget child, {
  _Capture? ctrl,
  bool native = true,
  MapController? camera,
  LatLng center = _nara,
  double zoom = 7,
}) {
  Widget body = VectorBasemapOverlayBackendScope(
    useNativeLayers: native,
    child: child,
  );
  if (ctrl != null)
    body = VectorBasemapGpuOverlayScope(controller: ctrl, child: body);
  return MaterialApp(
    home: FlutterMap(
      mapController: camera,
      options: MapOptions(initialZoom: zoom, initialCenter: center),
      children: [body],
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(r7Prepare);
  test('native pixel radius uses FlutterMap southward projected distance even across the antimeridian', () {
    const crs = Epsg3857();
    for (final at in [const LatLng(34.15, 135.78), const LatLng(52, 179.8)]) {
      for (final zoom in [4, 8, 12]) {
        final ring = inferenceProjectedRing(at, 350000, zoom);
        final center = crs.latLngToOffset(at, zoom.toDouble());
        final r =
            (crs.latLngToOffset(
                      const Distance().offset(at, 350000, 180),
                      zoom.toDouble(),
                    ) -
                    center)
                .distance;
        expect(ring.first, ring.last);
        for (var i = 0; i < ring.length - 1; i++) {
          Offset pixel(List<double> p) =>
              crs.latLngToOffset(LatLng(p[1], p[0]), zoom.toDouble());
          final a = pixel(ring[i]), b = pixel(ring[i + 1]);
          expect((a - center).distance, closeTo(r, 1e-7));
          expect(r - ((a + b) * .5 - center).distance, lessThanOrEqualTo(.081));
          expect((ring[i][0] - ring[i + 1][0]).abs(), lessThan(1));
        }
        if (at.longitude > 179) expect(ring.any((p) => p.first > 180), isTrue);
      }
    }
    const slots = VectorBasemapGpuLayerSlot.values;
    const lo = VectorBasemapGpuLayerSlot.userLocation,
        hi = VectorBasemapGpuLayerSlot.volcanoIcons;
    expect(slots.sublist(lo.index + 1, hi.index).map((s) => s.name), [
      'palertInferenceWave',
      'palertInferenceEpicenter',
      'palertInferenceMarker',
      'niedInferenceCandidate',
      'niedInferenceCandidateLabel',
      'niedInferenceHyp',
      'niedInferenceWave',
      'niedInferenceEpicenter',
      'niedInferencePhases',
    ]);
  });
  testWidgets(
    'real Nara SREV HYP is native-only, identical geometry does not re-submit on drag, withdrawn atlas removed',
    (t) async {
      final c = MapController(),
          style = _CaptureStyle(),
          ctrl = _Capture(style);
      final e = r7Nied.values.last.event!, n = e.estimate!;
      expect(n.supportingStationCount, 225);
      Widget scene() => Stack(
        children: [
          buildNiedHypSourceMarkerLayer([n], primary: n, eventId: e.eventId),
          buildNiedEstimateMapLayers(
            estimate: n,
            maxShindo: e.maxShindo,
            accent: Colors.green,
            waveColor: Colors.green,
            eventId: e.eventId,
          ),
        ],
      );
      await t.pumpWidget(host(scene(), ctrl: ctrl, camera: c));
      await t.pumpAndSettle();
      final rows = ctrl.forSlot(VectorBasemapGpuLayerSlot.niedInferenceHyp);
      expect(rows, hasLength(1));
      expect(rows.single['properties']['sourceEventId'], e.eventId);
      expect(rows.single['properties']['rqRole'], 'hyp');
      expect(rows.single['geometry']['coordinates'], [n.longitude, n.latitude]);
      expect(
        ctrl.forSlot(VectorBasemapGpuLayerSlot.niedInferenceEpicenter),
        isEmpty,
      );
      expect(find.byType(MarkerLayer), findsNothing);
      expect(find.byType(CircleLayer), findsNothing);
      final before = Map<String, int>.of(ctrl.counts);
      c.move(const LatLng(34.4, 135.7), 7);
      await t.pumpAndSettle();
      expect(ctrl.counts, before);
      final count = style.added.length;
      const hyp = VectorBasemapGpuLayerSlot.niedInferenceHyp;
      c.move(const LatLng(34.4, 135.7), 7.025);
      await t.pumpAndSettle();
      expect(style.added.length, count);
      expect(ctrl.counts[hyp.name], before[hyp.name]);
      c.move(const LatLng(34.4, 135.7), 9.5);
      await t.pumpAndSettle();
      expect(style.added.length, greaterThan(count));
      final afterFirstPinch = style.added.length;
      c.move(const LatLng(34.4, 135.7), 7);
      await t.pumpAndSettle();
      expect(style.added.length, afterFirstPinch, reason: 'revisited zoom reuses its atlas');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      expect(ctrl.frames, isEmpty);
      expect(style.retired, equals(style.added));
    },
  );
  testWidgets(
    'real 1150077 frame 10 preserves method-specific P-Alert source visuals, no GPU pending CPU paint; CPU mode still labels the source',
    (t) async {
      final e = r7Palert[10]!.first, s = e.estimate!;
      expect(
        r7Receipt[10]!.toUtc().toIso8601String(),
        '2026-10-17T03:14:01.109976Z',
      );
      if (s.method == 'palert_route_a_v1') {
        expect(s.latitude, closeTo(24.481301175097574, 1e-10));
        expect(s.longitude, closeTo(121.75602286256913, 1e-10));
        expect(s.depthKm, 45);
      } else {
        expect(s.method, 'palert_hyp_v1');
        expect(s.latitude, 24.5);
        expect(s.longitude, closeTo(121.7, 1e-10));
        expect(s.depthKm, 130);
      }
      final style = _CaptureStyle(), ctrl = _Capture(style);
      await t.pumpWidget(
        host(
          buildPAlertInferenceMapLayers([e]),
          center: LatLng(s.latitude, s.longitude),
        ),
      );
      expect(find.byType(MarkerLayer), findsNothing);
      expect(find.byType(CircleLayer), findsNothing);
      await t.pumpWidget(
        host(
          buildPAlertInferenceMapLayers([e]),
          ctrl: ctrl,
          center: LatLng(s.latitude, s.longitude),
        ),
      );
      await t.pumpAndSettle();
      final rows = ctrl.forSlot(
        VectorBasemapGpuLayerSlot.palertInferenceMarker,
      );
      expect(rows, hasLength(1));
      expect(rows.single['properties']['sourceEventId'], e.eventId);
      expect(rows.single['properties']['rqRole'], 'hyp');
      expect(rows.single['geometry']['coordinates'], [s.longitude, s.latitude]);
      expect(
        ctrl.forSlot(VectorBasemapGpuLayerSlot.palertInferenceEpicenter),
        hasLength(s.method == 'palert_route_a_v1' ? 0 : 1),
      );
      await t.pumpWidget(
        host(
          buildPAlertInferenceMapLayers([e]),
          native: false,
          center: LatLng(s.latitude, s.longitude),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(MarkerLayer), findsNWidgets(2));
      expect(find.textContaining('km'), findsWidgets);
    },
  );
  testWidgets(
    'real SREV hidden radius sentinel never appears as a native ring; valid projected P/S radii keep original paint',
    (t) async {
      final e = r7Nied.values.last.event!, n = e.estimate!;
      SourceEstimate radius(double p, double s) => SourceEstimate(
        latitude: n.latitude,
        longitude: n.longitude,
        method: n.method,
        supportingStationCount: n.supportingStationCount,
        confidence: n.confidence,
        diagnostics: {
          ...n.diagnostics,
          'srev_p_radius_km': p,
          'srev_s_radius_km': s,
        },
      );
      final ctrl = _Capture(_CaptureStyle());
      Widget scene(SourceEstimate n) => host(
        buildNiedEstimateMapLayers(
          estimate: n,
          maxShindo: 3,
          accent: Colors.green,
          waveColor: Colors.green,
          eventId: e.eventId,
        ),
        ctrl: ctrl,
      );
      await t.pumpWidget(scene(radius(71, 40)));
      await t.pumpAndSettle();
      final rows = ctrl.forSlot(VectorBasemapGpuLayerSlot.niedInferenceWave);
      expect(rows, hasLength(2));
      expect(rows[0]['properties']['lw'], 1.6);
      expect(rows[1]['properties']['lw'], 2.2);
      expect(rows[0]['properties']['lo'], closeTo(.58, .001));
      expect(rows[1]['properties']['lo'], closeTo(.92, .001));
      await t.pumpWidget(scene(radius(999999, -1)));
      await t.pumpAndSettle();
      expect(
        ctrl.forSlot(VectorBasemapGpuLayerSlot.niedInferenceWave),
        isEmpty,
      );
    },
  );
}
