import 'dart:convert';
import 'dart:ui' as ui;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;

import 'cut18_wind_location_native_test.dart' show withNative;

import 'support/cut16_supp_products.dart';
import 'package:flutterrhythmquake/core/utils/quake_time.dart';
import 'package:flutterrhythmquake/models/cenc_ir_data.dart';
import 'package:flutterrhythmquake/models/sasmex_map_geometry.dart';
import 'package:flutterrhythmquake/models/usgs_dyfi.dart';
import 'package:flutterrhythmquake/models/usgs_shakemap.dart';
import 'package:flutterrhythmquake/services/sources/sasmex_service.dart';
import 'package:flutterrhythmquake/widgets/map/cenc_ir_layer.dart';
import 'package:flutterrhythmquake/widgets/map/sasmex_map_layer.dart';
import 'package:flutterrhythmquake/widgets/map/usgs_dyfi_layer.dart';
import 'package:flutterrhythmquake/widgets/map/usgs_shakemap_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

class Capture implements VectorBasemapGpuOverlayController {
  final layers = <String, List<ml.StyleLayer>>{};
  final submissions = <String, Map<Symbol, dynamic>>{};
  final data = <String, List>{},
      calls = <String, int>{},
      props = <String, int>{};
  final removed = <String>[];
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #isDisposed) return false;
    if (i.memberName == #ensureImages) {
      for (final fn in (i.positionalArguments.single as Map).values) {
        final t = fn();
        expect(t.image.width, greaterThan(0));
        t.image.dispose();
      }
      return Future.value(true);
    }
    if (i.memberName == #upsertGeoJsonGroup) {
      final n = i.namedArguments,
          id = n[#groupId] as String,
          label = n[#traceLabel] as String? ?? id;
      submissions[label] = n;
      final geo = (n[#data] as ml.GeoJsonData).toJson();
      calls[label] = (calls[label] ?? 0) + 1;
      data[label] = geo['features'] as List;
      final make = n[#buildLayers] as List<ml.StyleLayer> Function(String);
      layers[id] = make('sites');
      if (const bool.fromEnvironment('CUT17_NATIVE_STYLE_DUMP') &&
          ['sasmex', 'usgsDyfi', 'usgsShakeMap', 'cencIr'].contains(label)) {
        final dir = Directory('build/cut17-native-products')
          ..createSync(recursive: true);
        File(
          '${dir.path}/${label == 'cencIr' && data[label]!.any((f) => f['properties']['f'] != null)
              ? 'cencSynthetic'
              : label == 'usgsDyfi' && data[label]!.length == 1
              ? 'dyfiSeam'
              : label}.json',
        ).writeAsStringSync(
          jsonEncode({
            'layers': [for (final l in layers[id]!) l.toJson()],
            'geo': geo,
          }),
        );
      }
      return Future.value(true);
    }
    if (i.memberName == #updateExistingLayersOnly) {
      final id = i.positionalArguments[0] as String;
      if (layers[id] == null) return Future.value(false);
      (i.positionalArguments[1] as void Function(List<ml.StyleLayer>))(
        layers[id]!,
      );
      props[id] = (props[id] ?? 0) + 1;
      return Future.value(true);
    }
    if (i.memberName == #removeGroup) {
      removed.add(i.positionalArguments.single as String);
      return Future<void>.value();
    }
    return super.noSuchMethod(i);
  }
}

Widget host(
  MapController c,
  Capture p,
  Widget layer,
  LatLng center,
  double zoom,
) => MaterialApp(
  home: Scaffold(
    body: FlutterMap(
      mapController: c,
      options: MapOptions(initialCenter: center, initialZoom: zoom),
      children: [VectorBasemapGpuOverlayScope(controller: p, child: layer)],
    ),
  ),
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SasmexMapCatalog realCatalog;
  setUpAll(() async {
    realCatalog = await SasmexMapCatalog.load();
    expect(realCatalog.states, hasLength(32));
  });
  final arch = cut16Products, doc = Map<String, dynamic>.from(arch.doc);
  final event = arch.event;
  final dyfi = UsgsDyfiFrame(
    event: event,
    product: UsgsDyfiProduct.fromDetail(doc)!,
    cells: UsgsDyfiCell.parse(jsonDecode(utf8.decode(arch.cells))),
  );
  final sm = UsgsShakeMapFrame(
    event: event,
    product: UsgsShakeMapProduct.fromDetail(doc)!,
    contours: UsgsMmiContour.parse(jsonDecode(utf8.decode(arch.contours))),
  );
  testWidgets(
    'original Vanuatu: exactly three native grids; product hit opens original CDI/response dialog before and after zoom',
    (t) async {
      final c = MapController(),
          p = Capture(),
          cell = dyfi.cells!.first,
          ring = cell.rings.first;
      final ctr = LatLng(
        ring.fold<double>(0, (s, l) => s + l.latitude) / ring.length,
        ring.fold<double>(0, (s, l) => s + l.longitude) / ring.length,
      );
      await t.pumpWidget(host(c, p, UsgsDyfiGridLayer(frame: dyfi), ctr, 10));
      await t.pump();
      expect(p.data['usgsDyfi']!.length, 3);
      expect(p.calls['usgsDyfi'], 1);
      for (final zoom in [10.0, 11.0]) {
        c.move(ctr, zoom);
        await t.pump();
        await t.tapAt(c.camera.latLngToScreenOffset(ctr));
        await t.pumpAndSettle();
        expect(find.text('DYFI 体感网格'), findsOneWidget);
        expect(find.textContaining('收到 ${cell.responses} 份报告'), findsOneWidget);
        await t.tap(find.text('关闭'));
        await t.pumpAndSettle();
      }
      expect(p.calls['usgsDyfi'], 1);
      await t.pump(const Duration(milliseconds: 350));
      await t.pumpWidget(const SizedBox.shrink());
      expect(p.removed, hasLength(1));
      c.dispose();
    },
  );
  testWidgets(
    'seam-crossing grid: two world copies, hole, non-hit and zoom use original cellAt geometry',
    (t) async {
      final c = MapController(), p = Capture();
      final f = UsgsDyfiFrame(
        event: event,
        product: dyfi.product,
        cells: [
          const UsgsDyfiCell(
            cdi: 5,
            responses: 51,
            distance: 3,
            name: 'seam',
            rings: [
              [
                LatLng(1, 179),
                LatLng(1, -179),
                LatLng(-1, -179),
                LatLng(-1, 179),
              ],
              [
                LatLng(.2, 179.8),
                LatLng(.2, -179.8),
                LatLng(-.2, -179.8),
                LatLng(-.2, 179.8),
              ],
            ],
          ),
        ],
      );
      await t.pumpWidget(
        host(c, p, UsgsDyfiGridLayer(frame: f), const LatLng(0, 179.65), 7),
      );
      await t.pump();
      final coords = p.data['usgsDyfi']!.single['geometry']['coordinates'];
      expect(coords[0][1][0], 181);
      expect(coords[0].first, coords[0].last);
      expect(coords.length, 2);
      for (final (lon, zoom) in [(179.65, 7.0), (-179.65, 8.0)]) {
        c.move(LatLng(0, lon), zoom);
        await t.pump();
        await t.tapAt(c.camera.latLngToScreenOffset(LatLng(0, lon)));
        await t.pumpAndSettle();
        expect(find.text('DYFI 体感网格'), findsOneWidget);
        await t.tap(find.text('关闭'));
        await t.pumpAndSettle();
        final hole = LatLng(0, lon > 0 ? 179.95 : -179.95);
        await t.tapAt(c.camera.latLngToScreenOffset(hole));
        await t.pumpAndSettle();
        expect(find.text('DYFI 体感网格'), findsNothing);
        // The geographic edge lies a few pixels left/right of these samples,
        // not directly on the ambiguous one-pixel AA boundary.
        for (final (distance, shouldHit) in [(.025, true), (-.025, false)]) {
          final side = lon > 0 ? 1.0 : -1.0;
          final nearEdge = LatLng(0.35, side * (179 + distance));
          await t.tapAt(c.camera.latLngToScreenOffset(nearEdge));
          await t.pumpAndSettle();
          expect(
            find.text('DYFI 体感网格'),
            shouldHit ? findsOneWidget : findsNothing,
          );
          if (shouldHit) {
            expect(find.textContaining('收到 51 份报告'), findsOneWidget);
            await t.tap(find.text('关闭'));
            await t.pumpAndSettle();
          }
        }
      }
      final args = p.submissions['usgsDyfi']!;
      final make = args[#buildLayers] as List<ml.StyleLayer> Function(String);
      await t.runAsync(
        () => withNative((native, session, style, controller) async {
          expect(
            await controller.upsertGeoJsonGroup(
              groupId: args[#groupId] as String,
              slot: VectorBasemapGpuLayerSlot.usgsDyfi,
              data: args[#data] as ml.GeoJsonData,
              buildLayers: make,
            ),
            isTrue,
          );
          final fill = make('actual').firstWhere((l) => l is ml.FillStyleLayer);
          final options = n.RenderedFeatureQueryOptions(layerIds: [fill.id]);
          for (final (lon, zoom) in [(179.65, 7.0), (-179.65, 8.0)]) {
            await native.updateCamera(
              n.CameraUpdate(
                mode: n.CameraUpdateMode.jump,
                camera: n.CameraOptions(
                  center: n.LatLng(longitude: lon),
                  zoom: zoom - 1,
                ),
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 450));
            // Native map extent and camera center are known; use the real
            // projection instead of renormalizing the longitude by hand.
            final projection = n.MapProjectionHandle.create(
              native.getSnapshot().view,
            );
            try {
              final side = lon > 0 ? 1.0 : -1.0;
              final px = projection.pixelsForLatLngs([
                n.LatLng(latitude: .35, longitude: side * 179.025),
                n.LatLng(latitude: .35, longitude: side * 178.975),
              ]);
              final nativeHits = <int>[];
              for (final point in px) {
                nativeHits.add(
                  (await session.queryRenderedFeatures(
                    n.RenderedQueryGeometry.point(point),
                    options: options,
                  )).length,
                );
              }
              debugPrint(
                'DYFI seam side $lon native inside/outside: $nativeHits',
              );
              expect(nativeHits.first, greaterThan(0));
              expect(nativeHits.last, 0);
            } finally {
              projection.release();
            }
          }
        }),
      );
      expect(p.calls['usgsDyfi'], 1);
      await t.pump(const Duration(milliseconds: 350));
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
    },
  );
  testWidgets(
    'Vanuatu 7 true contours remain resident on pan/zoom; native labels are filtered in place, withdrawal removes source',
    (t) async {
      final c = MapController(), p = Capture();
      await t.pumpWidget(
        host(
          c,
          p,
          UsgsShakeMapLayer(frame: sm, showLegend: false),
          LatLng(event.latitude, event.longitude),
          8,
        ),
      );
      await t.pump();
      final features = p.data['usgsShakeMap']!;
      expect(sm.contours, hasLength(7));
      expect(
        features.where((f) => f['geometry']['type'] == 'LineString').length,
        sm.contours.fold<int>(0, (n, x) => n + x.lines.length),
      );
      expect(
        p.layers.values.single.whereType<ml.SymbolStyleLayer>(),
        hasLength(7),
      );
      c.move(const LatLng(15, 179), 5);
      await t.pump();
      expect(p.calls['usgsShakeMap'], 1);
      expect(p.props.values.fold<int>(0, (a, b) => a + b), greaterThan(0));
      await t.pumpWidget(const SizedBox.shrink());
      expect(p.removed, hasLength(1));
      c.dispose();
    },
  );
  testWidgets(
    'archived CENC Zaduo station/epicenter rendered by native symbols, not the prior geographic painter',
    (t) async {
      final c = MapController(), p = Capture();
      final obj = jsonDecode(
        File(
          'test/fixtures/cut17_products/cenc_ir_zaduo_20261024163952.original.json',
        ).readAsStringSync(),
      );
      final data = CencIrData.fromNowQuakeJson(obj);
      await t.pumpWidget(
        host(
          c,
          p,
          CencIrLayer(data: data),
          LatLng(data.epiLat, data.epiLon),
          6,
        ),
      );
      await t.pump();
      final f = p.data['cencIr']!;
      expect(f.where((x) => x['properties']['kind'] == 'epi'), hasLength(1));
      final count = f.where((x) => x['properties']['kind'] == 'disc').length;
      expect(count, greaterThan(0));
      expect(
        f.where((x) => x['properties']['kind'] == 'roman'),
        hasLength(count),
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is CencIrPainter,
        ),
        findsNothing,
      );
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
    },
  );
  testWidgets(
    'synthetic even-odd contour topology: overlapping equal-intensity polygons leave XOR gap, original rings retained for stroke',
    (t) async {
      final saved = CencIrData.fromNowQuakeJson(
        jsonDecode(
          File(
            'test/fixtures/cut17_products/cenc_ir_zaduo_20261024163952.original.json',
          ).readAsStringSync(),
        ),
      );
      List<List<double>> box(double lo, double hi) => [
        [lo, 10],
        [hi, 10],
        [hi, 12],
        [lo, 12],
        [lo, 10],
      ];
      final synth = CencIrData.fromMap({
        ...saved.toMap(),
        'contourGeojson': {
          'type': 'FeatureCollection',
          'features': [
            for (final r in [box(98, 100), box(99, 101)])
              {
                'type': 'Feature',
                'properties': {'intensity': 5},
                'geometry': {
                  'type': 'Polygon',
                  'coordinates': [r],
                },
              },
          ],
        },
      });
      final c = MapController(), p = Capture();
      await t.pumpWidget(
        host(c, p, CencIrLayer(data: synth), const LatLng(11, 99.5), 8),
      );
      await t.pump();
      final features = p.data['cencIr']!;
      final geom = features.singleWhere(
        (f) => f['properties']['f'] == 5,
      )['geometry'];
      final fills = geom['coordinates'] as List;
      bool within(double lng) {
        for (final poly in fills) {
          final shape = ui.Path()
            ..addPolygon([
              for (final xy in poly[0])
                Offset((xy[0] as num).toDouble(), (xy[1] as num).toDouble()),
            ], true);
          if (shape.contains(Offset(lng, 11))) return true;
        }
        return false;
      }

      expect(within(98.5), true);
      expect(within(99.5), false);
      expect(within(100.5), true);
      expect(features.where((f) => f['properties']['b'] == 5).length, 2);
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
    },
  );
  testWidgets(
    'original Oaxaca SASMEX: active state is resident until real display-clock expiry',
    (t) async {
      final c = MapController(), p = Capture();
      final raw = jsonDecode(
        File(
          'test/fixtures/cut17_products/sasmex_firestore_20261006.original.json',
        ).readAsStringSync(),
      );
      final epoch = raw['unix'] * 1000;
      final e = SasmexService.parseRelayFrame({
        'type': 'snapshot',
        'Data': {
          ...raw,
          'id': '$epoch',
          'eventId': '$epoch',
          'epochMs': epoch,
          'lat': raw['epicenter']['latitude'],
          'lng': raw['epicenter']['longitude'],
        },
      })!;
      var now = QuakeTime.unifiedInstantUtc(e).add(const Duration(seconds: 20));
      await t.pumpWidget(
        host(
          c,
          p,
          SasmexMapLayer(events: [e], displayClock: () => now),
          LatLng(e.lat!, e.lng!),
          7,
        ),
      );
      await t.pump();
      await t.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      final catalog = realCatalog;
      expect(catalog.stateFor(e)?.name, 'Oaxaca');
      expect(SasmexMapAnimation.at(e, now), isNotNull);
      await t.pump();
      await t.pump();
      expect(p.data['sasmex'], isNotEmpty);
      expect(p.calls['sasmex'], 1);
      expect(find.byType(PolygonLayer), findsNothing);
      await t.pump(const Duration(seconds: 1));
      expect(p.calls['sasmex'], 1);
      now = QuakeTime.unifiedInstantUtc(e).add(const Duration(seconds: 180));
      await t.pump(const Duration(seconds: 1));
      await t.pump();
      expect(p.removed, hasLength(1));
      await t.pumpWidget(const SizedBox.shrink());
      c.dispose();
    },
  );
}
