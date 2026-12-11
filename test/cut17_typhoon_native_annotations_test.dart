import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;

import 'cut18_wind_location_native_test.dart' show withNative, Sprite;

import 'support/cut16_weather_archive_data.dart';
import 'package:flutterrhythmquake/models/typhoon_data.dart';
import 'package:flutterrhythmquake/widgets/map/typhoon_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

class _Style extends Fake implements ml.StyleController {
  final ids = <String>{};
  final sizes = <String, Size>{};
  final atlas = <String, Sprite>{};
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
    expect(ids.add(id), isTrue);
    sizes[id] = Size(image.width / pixelRatio, image.height / pixelRatio);
    atlas[id] = (image: image.clone(), pixelRatio: pixelRatio, sdf: false);
  }

  @override
  Future<void> removeImage(String id) async {
    ids.remove(id);
    sizes.remove(id);
    atlas.remove(id)?.image.dispose();
  }
}

class _Controller extends VectorBasemapGpuOverlayController {
  _Controller(super.style);
  var symbols = 0;
  final submissions = <String, List<dynamic>>{};
  List<Map<String, Object?>> symbolLayers = [];
  List<ml.StyleLayer> Function(String)? nativeBuilder;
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
    expect(slot, VectorBasemapGpuLayerSlot.typhoon);
    final layers = buildLayers('test-source');
    submissions[groupId] = data.toJson()['features'] as List;
    if (traceLabel == 'typhoonSymbols') {
      nativeBuilder = buildLayers;
      symbolLayers = [for (final layer in layers) layer.toJson()];
      symbols++;
    }
    return true;
  }

  @override
  Future<void> removeGroup(String id) async {
    submissions.remove(id);
  }
}

List<TyphoonData> _actual() {
  final f = cut16WeatherArchives['typhoonLayer']!;
  final bytes = gzip.decode(base64Decode(f.body));
  expect(sha256.convert(bytes).toString(), f.sha);
  return TyphoonData.listFromJson(jsonDecode(utf8.decode(bytes)));
}

Widget _mount(
  List<TyphoonData> data,
  bool gpu,
  MapController map, [
  _Controller? controller,
]) {
  Widget layer = TyphoonLayer(typhoons: data);
  if (controller != null) {
    layer = VectorBasemapGpuOverlayScope(controller: controller, child: layer);
  }
  return MaterialApp(
    home: FlutterMap(
      mapController: map,
      options: const MapOptions(
        initialCenter: LatLng(35.2, 141.8),
        initialZoom: 6,
      ),
      children: [
        VectorBasemapOverlayBackendScope(useNativeLayers: gpu, child: layer),
      ],
    ),
  );
}

void main() {
  testWidgets(
    'same archive: explicit CPU still paints every dot and annotation; GPU pending never paints them',
    (tester) async {
      final data = _actual();
      expect(data.single.tfid, '202625');
      final map = MapController();
      await tester.pumpWidget(_mount(data, false, map));
      final marker = tester.widget<MarkerLayer>(find.byType(MarkerLayer));
      expect(marker.markers.length, greaterThan(42));
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_TyphoonAnnotationPainter',
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(_mount(data, true, map));
      await tester.pump();
      expect(find.byType(MarkerLayer), findsNothing);
      expect(find.byType(PolylineLayer), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_TyphoonAnnotationPainter',
        ),
        findsNothing,
      );
    },
  );
  testWidgets(
    'actual Zhejiang 202625, exact CPU point positions, typed native symbols, moving camera, disposal',
    (tester) async {
      final data = _actual();
      final map = MapController();
      final style = _Style();
      final ctrl = _Controller(style);
      await tester.pumpWidget(_mount(data, false, map));
      final original = tester
          .widget<MarkerLayer>(find.byType(MarkerLayer))
          .markers;
      await tester.pumpWidget(_mount(data, true, map, ctrl));
      await tester.pump();
      Future<void> until(bool Function() predicate) async {
        for (var i = 0; i < 100 && !predicate(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(predicate(), isTrue);
      }

      await until(() => ctrl.symbols > 0);
      List<dynamic> features() => ctrl.submissions.entries
          .singleWhere((e) => e.key.endsWith('_annotations'))
          .value;
      final f = features();
      expect(
        [for (final v in f.take(original.length)) v['geometry']['coordinates']],
        [
          for (final m in original) [m.point.longitude, m.point.latitude],
        ],
      );
      expect(
        [for (final v in f.take(2)) v['properties']['kind']],
        ['warning', 'warning'],
      );
      expect(f[f.length - 3]['properties']['kind'], 'eye');
      expect(f[f.length - 2]['properties']['kind'], 'annotation');
      expect(f.last['properties']['kind'], 'leader');
      expect(ctrl.symbolLayers.map((v) => v['type']), [
        'symbol',
        'line',
        'symbol',
      ]);
      final evidence = Platform.environment['RQ_CUT17_TYPHOON_STYLE_OUT'];
      if (evidence != null) {
        File(evidence).writeAsStringSync(
          jsonEncode({'layers': ctrl.symbolLayers, 'features': f}),
        );
      }
      final l = ctrl.symbolLayers.first['layout'] as Map;
      expect(l['icon-offset'], ['get', 'xy']);
      expect(l['icon-ignore-placement'], true);
      for (final v in f.where((e) => e['properties']['kind'] != 'leader')) {
        expect(style.ids, contains(v['properties']['img']));
      }
      final submissionsBeforePan = ctrl.symbols;
      map.move(const LatLng(35.2, 141.81), 6);
      await tester.pump();
      await tester.pump();
      expect(
        ctrl.symbols,
        submissionsBeforePan,
        reason: 'plain pan with unchanged label placement does not resubmit symbols',
      );
      final anchor = (f[f.length - 2]['geometry']['coordinates'] as List);
      final eye = LatLng(
        (anchor[1] as num).toDouble(),
        (anchor[0] as num).toDouble(),
      );
      map.move(eye, 6);
      await tester.pump();
      final center = map.camera.latLngToScreenOffset(eye);
      for (final x in [8.0, map.camera.nonRotatedSize.width - 8]) {
        final shift = Offset(center.dx - x, 0);
        map.move(map.camera.screenOffsetToLatLng(center + shift), 6);
        await tester.pump();
        await until(() {
          final labels = features().where(
            (e) => e['properties']['kind'] == 'annotation',
          );
          if (labels.isEmpty) return false;
          final node = labels.single;
          final xy = node['properties']['xy'] as List;
          final actual = map.camera.latLngToScreenOffset(eye);
          if ((actual.dx - x).abs() > 1) return false;
          final size = style.sizes[node['properties']['img']]!;
          final left = actual.dx + (xy[0] as num).toDouble();
          return left >= 0 &&
              left + size.width <= map.camera.nonRotatedSize.width;
        });
        // Recenter before putting the same real cyclone at its other edge.
        map.move(eye, 6);
        await tester.pump();
      }
      final a = data.single;
      // Duplicate only in the layout stress harness, not a second real storm.
      final crowded = TyphoonData(
        tfid: '${a.tfid}_probe',
        name: 'Overlap probe',
        enname: a.enname,
        isActive: a.isActive,
        startTime: a.startTime,
        endTime: a.endTime,
        warnLevel: a.warnLevel,
        centerLng: a.centerLng,
        centerLat: a.centerLat,
        land: a.land,
        points: a.points,
        ckposition: a.ckposition,
        jl: a.jl,
      );
      await tester.pumpWidget(_mount([a, crowded], true, map, ctrl));
      await until(
        () =>
            features()
                .where((e) => e['properties']['kind'] == 'annotation')
                .length ==
            2,
      );
      Rect placed(dynamic node) {
        final xy = node['properties']['xy'] as List;
        final coordinates = node['geometry']['coordinates'] as List;
        final pos = map.camera.latLngToScreenOffset(
          LatLng(
            (coordinates[1] as num).toDouble(),
            (coordinates[0] as num).toDouble(),
          ),
        );
        final size = style.sizes[node['properties']['img']]!;
        return (pos +
                Offset((xy[0] as num).toDouble(), (xy[1] as num).toDouble())) &
            size;
      }

      final boxes = features()
          .where((e) => e['properties']['kind'] == 'annotation')
          .map(placed)
          .toList();
      debugPrint(
        'TYPHOON_EDGE both-inset passed, overlap synthetic twins = ${boxes[0].overlaps(boxes[1])}, boxes=$boxes',
      );
      expect(boxes[0].overlaps(boxes[1]), isFalse);
      final z = [
        VectorBasemapGpuLayerSlot.weatherRaster,
        VectorBasemapGpuLayerSlot.typhoon,
        VectorBasemapGpuLayerSlot.weatherStations,
        VectorBasemapGpuLayerSlot.weatherAlerts,
      ];
      expect(
        z.map((e) => e.index),
        orderedEquals(z.map((e) => e.index).toList()..sort()),
      );
      await tester.pumpWidget(_mount(data, true, map, ctrl));
      await until(
        () =>
            features()
                .where((e) => e['properties']['kind'] == 'annotation')
                .length ==
            1,
      );
      await tester.runAsync(
        () => withNative((native, session, styleApi, nativeController) async {
          await native.updateCamera(
            n.CameraUpdate(
              mode: n.CameraUpdateMode.jump,
              camera: n.CameraOptions(
                center: n.LatLng(
                  latitude: eye.latitude,
                  longitude: eye.longitude,
                ),
                zoom: 5,
              ),
            ),
          );
          final make = ctrl.nativeBuilder!;
          final annotationIds = make('annotation-witness')
              .map((l) => l.id)
              .toList();
          expect(
            await nativeController.ensureImages({
              for (final sprite in style.atlas.entries)
                sprite.key: () => (
                  image: sprite.value.image.clone(),
                  pixelRatio: sprite.value.pixelRatio,
                  sdf: false,
                ),
            }),
            isTrue,
          );
          final typed = ml.GeoJsonData.json({
            'type': 'FeatureCollection',
            'features': features(),
          });
          final tapFeature = ml.GeoJsonData.json({
            'type': 'FeatureCollection',
            'features': [
              {
                'type': 'Feature',
                'geometry': {
                  'type': 'Point',
                  'coordinates': [eye.longitude, eye.latitude],
                },
                'properties': <String, Object?>{},
              },
            ],
          });
          Future<void> witness(
            String name,
            VectorBasemapGpuLayerSlot slot,
            Color color,
          ) async {
            expect(
              await nativeController.upsertGeoJsonGroup(
                groupId: name,
                slot: slot,
                data: tapFeature,
                buildLayers: (source) => [
                  ml.CircleStyleLayer(
                    id: name,
                    sourceId: source,
                    radius: const ml.Literal(9),
                    color: ml.Literal(color),
                  ),
                ],
              ),
              isTrue,
            );
          }

          await witness(
            'weather_raster_z',
            VectorBasemapGpuLayerSlot.weatherRaster,
            Colors.red,
          );
          await witness(
            'weather_station_z',
            VectorBasemapGpuLayerSlot.weatherStations,
            Colors.green,
          );
          await witness(
            'weather_alert_z',
            VectorBasemapGpuLayerSlot.weatherAlerts,
            Colors.blue,
          );
          expect(
            await nativeController.upsertGeoJsonGroup(
              groupId: 'native_typhoon_z',
              slot: VectorBasemapGpuLayerSlot.typhoon,
              data: typed,
              buildLayers: make,
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 550));
          final ids = styleApi.layers.map((layer) => layer.id).toList();
          expect(
            ids.indexOf('weather_raster_z'),
            lessThan(ids.indexOf(annotationIds.first)),
          );
          expect(
            ids.indexOf(annotationIds.last),
            lessThan(ids.indexOf('weather_station_z')),
          );
          expect(
            ids.indexOf('weather_station_z'),
            lessThan(ids.indexOf('weather_alert_z')),
          );
          final hits = await session.queryRenderedFeatures(
            const n.RenderedQueryGeometry.box(
              n.ScreenBox(
                min: n.ScreenPoint(),
                max: n.ScreenPoint(x: 640, y: 480),
              ),
            ),
            options: n.RenderedFeatureQueryOptions(layerIds: annotationIds),
          );
          expect(hits, isNotEmpty);
          debugPrint(
            'TYPHOON native order: $ids, native annotation hits: ${hits.length}',
          );
        }),
      );
      map.move(const LatLng(-15, -45), 6);
      await tester.pump();
      await until(() => features().length == original.length);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await until(() => ctrl.submissions.isEmpty && style.ids.isEmpty);
    },
  );
}
