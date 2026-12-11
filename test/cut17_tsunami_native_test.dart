import 'dart:math' as math;
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutterrhythmquake/widgets/map/international_tsunami_layer.dart';

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutterrhythmquake/models/tsunami_gauge_plan.dart';
import 'package:flutterrhythmquake/models/tsunami_message.dart';
import 'package:flutterrhythmquake/services/tsunami_gauge_service.dart';
import 'package:flutterrhythmquake/widgets/map/tsunami_gauge_layer.dart';
import 'package:flutterrhythmquake/widgets/map/tsunami_gauge_marker.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:flutterrhythmquake/widgets/map/cut17_tsunami_native_markers.dart';

class _Style extends Fake implements ml.StyleController {
  final added = <String>{}, removed = <String>{};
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
    removed.add(id);
  }
}

class _Ctrl extends VectorBasemapGpuOverlayController {
  _Ctrl(super.style);
  int submitted = 0, retired = 0;
  ml.SymbolStyleLayer? layer;
  @override
  Future<void> removeGroup(String id) async {
    retired++;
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
    submitted++;
    layer = buildLayers('sampleSource').single as ml.SymbolStyleLayer;
    return true;
  }
}

const _g = TsunamiGaugeData(
  id: 'g1',
  name: '石巻港',
  latitude: 38.41,
  longitude: 141.30,
  forecastText: '3',
  forecastUnit: 'm',
  forecastLabel: '予想',
  observationText: '0.5',
  observationUnit: 'm',
  observationLabel: '観測',
  forecastFraction: .7,
  observedFraction: .4,
  members: [0],
);

class _Svc extends TsunamiGaugeService {
  @override
  Future<TsunamiGaugePlan> prepare(
    TsunamiMessage message, {
    List<Map<String, dynamic>> regions = const [],
    DateTime? now,
  }) async => const TsunamiGaugePlan(
    markers: [_g],
    levels: [
      [0],
    ],
    entries: [
      {
        'details': [
          {'label': '参照', 'value': '石巻港'},
        ],
      },
    ],
  );
}

void main() {
  test('published layer slots retain all original geographic siblings and weather alert ceiling', () {
    final slots = <VectorBasemapGpuLayerSlot>[
      VectorBasemapGpuLayerSlot.eventMarkers,
      for (final src in [
        TsunamiSource.ptwc,
        TsunamiSource.ntwc,
        TsunamiSource.incois,
        TsunamiSource.cat,
        TsunamiSource.cwa,
      ])
        tsunamiInternationalSlot(src),
      for (final src in [
        TsunamiSource.nmefc,
        TsunamiSource.ptwc,
        TsunamiSource.ntwc,
        TsunamiSource.incois,
        TsunamiSource.cat,
        TsunamiSource.cwa,
        TsunamiSource.jma,
      ]) ...[tsunamiCoastSlot(src), tsunamiGaugeSlot(src)],
      VectorBasemapGpuLayerSlot.tsunamiNmefcFallback,
      VectorBasemapGpuLayerSlot.weatherAlerts,
    ];
    for (var i = 1; i < slots.length; i++) {
      expect(slots[i].index, greaterThan(slots[i - 1].index));
    }
  });
  for (final row in [
    (TsunamiSource.ptwc, 'ptwc_25210002_4'),
    (TsunamiSource.ntwc, 'ntwc_t06p1k_12'),
  ]) {
    testWidgets(
      'official archived ${row.$1.name} native origin; touch and desktop tooltip',
      (t) async {
        final raw = jsonDecode(
          File('test/fixtures/cut17_tsunami/${row.$2}.json').readAsStringSync(),
        );
        final msg = TsunamiMessage.parseInternationalTsunami(
          row.$1,
          (raw['Data'] as Map).cast<String, dynamic>(),
        );
        final style = _Style(), ctl = _Ctrl(style);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: FlutterMap(
                options: MapOptions(
                  initialCenter: LatLng(msg.epicenterLat!, msg.epicenterLng!),
                  initialZoom: 6,
                ),
                children: [
                  VectorBasemapGpuOverlayScope(
                    controller: ctl,
                    child: InternationalTsunamiLayer(
                      tsunami: msg,
                      showObservations: false,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(ctl.submitted, 1);
        final message = [
          msg.source.displayLabel,
          msg.title,
          msg.epicenterName,
        ].where((e) => e.isNotEmpty).join('\n');
        final target = find.byTooltip(message);
        expect(target, findsOneWidget);
        await t.tap(target);
        await t.pump(const Duration(milliseconds: 300));
        expect(find.text(message), findsOneWidget);
        Tooltip.dismissAllToolTips();
        await t.pumpAndSettle();
        final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(t.getCenter(target));
        await t.pump(const Duration(seconds: 1));
        await t.pumpAndSettle();
        expect(find.text(message), findsOneWidget);
        await mouse.removePointer();
        await t.pumpWidget(const SizedBox());
        await t.pumpAndSettle();
        expect(style.added, hasLength(1));
        expect(style.removed, style.added);
      },
    );
  }
  test('native exponential interpolation equals Flutter zoom curve, including clamps', () {
    final expr = tsunamiGaugeNativeScale().toJson() as List;
    final x0 = expr[3] as double, x1 = expr[5] as double;
    final base = (expr[1] as List)[1] as double;
    for (final z in [-10.0, 0.0, 1.2, 3.0, 5.0, 5.4, 6.2, 7.9, 12.0]) {
      final x = (z - 1).clamp(x0, x1);
      final t = (math.pow(base, x - x0) - 1) / (math.pow(base, x1 - x0) - 1);
      expect(
        .30 + (1.60 - .30) * t,
        closeTo(TsunamiGaugeMarker.scaleAtZoom(z), 1e-9),
      );
    }
  });
  testWidgets(
    'native-only gauge draws a real sprite, retains dialog, does not republish on pan / fractional zoom, releases image on removal',
    (t) async {
      final style = _Style(),
          ctl = _Ctrl(style),
          map = MapController(),
          svc = _Svc();
      final native = MaterialApp(
        home: Scaffold(
          body: FlutterMap(
            mapController: map,
            options: const MapOptions(
              initialCenter: LatLng(38.41, 141.30),
              initialZoom: 7,
            ),
            children: [
              VectorBasemapGpuOverlayScope(
                controller: ctl,
                child: TsunamiGaugeLayer(
                  tsunami: const TsunamiMessage(
                    source: TsunamiSource.jma,
                    grade: TsunamiGrade.warning,
                  ),
                  service: svc,
                ),
              ),
            ],
          ),
        ),
      );
      await t.pumpWidget(native);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(ctl.submitted, 1);
      expect(style.added, hasLength(1));
      expect(find.byType(TsunamiGaugeMarker), findsNothing);
      await t.tap(find.byKey(const ValueKey('tsunami_gauge_jma_g1')));
      await t.pumpAndSettle();
      expect(find.text('参照：石巻港'), findsOneWidget);
      await t.tap(find.text('关闭'));
      await t.pumpAndSettle();
      map.move(const LatLng(38.411, 141.31), 7.4);
      await t.pumpAndSettle();
      expect(ctl.submitted, 1);
      expect(style.added, hasLength(1));
      await t.pumpWidget(const SizedBox());
      await t.pumpAndSettle();
      expect(ctl.retired, 1);
      expect(style.added, style.removed);
    },
  );
}
