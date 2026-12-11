import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutterrhythmquake/services/sources/precipitation_stations_service.dart';
import 'package:flutterrhythmquake/widgets/map/weather_station_map_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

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

class _Capture extends VectorBasemapGpuOverlayController {
  _Capture(super.style);
  int submissions = 0, removals = 0;
  List features = [];
  List<ml.StyleLayer> layers = [];
  @override
  Future<void> removeGroup(String id) async {
    removals++;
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
    expect(slot, VectorBasemapGpuLayerSlot.weatherStations);
    submissions++;
    features = data.toJson()['features'] as List;
    layers = buildLayers('src');
    return true;
  }
}

class _Hourly extends Fake implements PrecipitationStationsService {
  int fetches = 0;
  @override
  Future<Float64List?> fetch(DateTime time, Completer<void> abort) async {
    fetches++;
    return Float64List.fromList([31.2, 121.5, 0.5, 32, 118, 24.0]);
  }

  @override
  void close() {}
}

void main() {
  testWidgets(
    'original Beijing 12/13h JSONP via production fetch/decoder to the station GPU atlas',
    (t) async {
      final verified = {
        for (final h in [12, 13])
          h: File('test/fixtures/weather_precipitation_20261125/$h.jsonp')
              .readAsBytesSync(),
      };
      final style = _Style(), cap = _Capture(style);
      final svc = PrecipitationStationsService(
        client: MockClient((request) async {
          final h = int.parse(request.url.pathSegments[2]);
          return http.Response.bytes(verified[h]!, 200);
        }),
      );
      for (final hour in [12, 13]) {
        await t.pumpWidget(
          MaterialApp(
            home: FlutterMap(
              options: const MapOptions(
                initialCenter: LatLng(23.9, 106.6),
                initialZoom: 9,
              ),
              children: [
                VectorBasemapGpuOverlayScope(
                  controller: cap,
                  child: PrecipitationStationsLayer(
                    time: DateTime.utc(2026, 11, 25, hour - 8),
                    service: svc,
                  ),
                ),
              ],
            ),
          ),
        );
        await t.pump(const Duration(milliseconds: 150));
        for (int i = 0; i < 6; i++) {
          await t.pump(const Duration(milliseconds: 5));
        }
        expect(cap.features.length, hour == 12 ? 111 : 109);
        expect(cap.features.first['properties']['img'], isNotEmpty);
        if (hour == 12) {
          final c = cap.features.first['geometry']['coordinates'] as List;
          expect(c[0], closeTo(106.6, 0.02));
          expect(c[1], closeTo(23.9, 0.02));
        }
        expect(
          find.byKey(const ValueKey('precipitation-station-points')),
          findsNothing,
        );
      }
      expect(t.takeException(), isNull);
    },
  );

  for (final native in [true, false]) {
    testWidgets(
      'hourly precipitation ${native ? "GPU" : "CPU"}: cached hour, zoom gate and lifecycle',
      (t) async {
        final style = _Style(),
            capture = _Capture(style),
            service = _Hourly(),
            camera = MapController();
        final time = DateTime.utc(2026, 12, 9, 3);
        Widget host(DateTime hour) {
          final layer = PrecipitationStationsLayer(
            time: hour,
            service: service,
          );
          return MaterialApp(
            home: FlutterMap(
              mapController: camera,
              options: const MapOptions(
                initialCenter: LatLng(31.2, 121.5),
                initialZoom: 7,
              ),
              children: [
                if (native)
                  VectorBasemapGpuOverlayScope(
                    controller: capture,
                    child: layer,
                  )
                else
                  layer,
              ],
            ),
          );
        }

        Future<void> load(DateTime hour) async {
          await t.pumpWidget(host(hour));
          await t.pump(const Duration(milliseconds: 101));
          for (int i = 0; i < 4; i++) {
            await t.pump(const Duration(milliseconds: 5));
          }
        }

        await load(time);
        final painted = find.byKey(
          const ValueKey('precipitation-station-points'),
        );
        expect(painted, native ? findsNothing : findsOneWidget);
        if (native) {
          expect(capture.submissions, 1);
          expect(capture.features[0]['geometry']['coordinates'], [121.5, 31.2]);
          expect(
            capture.features[1]['properties']['c'].toLowerCase(),
            '#6a059f',
          );
          expect(capture.layers.first.toJson()['maxzoom'], closeTo(7.4, 1e-8));
          expect(capture.layers.last.toJson()['minzoom'], closeTo(7.4, 1e-8));
          expect(style.added, hasLength(2));
        }
        camera.move(const LatLng(32, 118), 9.25);
        await t.pumpAndSettle();
        expect(capture.submissions, native ? 1 : 0);
        expect(painted, native ? findsNothing : findsOneWidget);
        await load(time.add(const Duration(hours: 1)));
        await load(time);
        expect(service.fetches, 2);
        expect(capture.submissions, native ? 3 : 0);
        await t.pumpWidget(const SizedBox.shrink());
        if (native) expect(capture.removals, greaterThan(0));
        expect(t.takeException(), isNull);
      },
    );
  }
}
