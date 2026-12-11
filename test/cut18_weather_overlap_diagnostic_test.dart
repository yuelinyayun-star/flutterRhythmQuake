import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;

import 'package:flutterrhythmquake/models/weather_alert_map_item.dart';
import 'package:flutterrhythmquake/widgets/map/weather_alert_map_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

import 'cut18_b4_windows_badge_ab_test.dart' show Witness;
import 'cut18_wind_location_native_test.dart' show withNative;

WeatherAlertMapItem copyAt(WeatherAlertMapItem input, LatLng point) =>
    WeatherAlertMapItem(
      id: input.id,
      aid: input.aid,
      areaName: input.areaName,
      title: input.title,
      fileId: input.fileId,
      center: point,
      signalType: input.signalType,
      signalLevel: input.signalLevel,
      typeCode: input.typeCode,
      levelCode: input.levelCode,
      polygons: const [],
    );

class _QueryMap implements ml.MapController {
  List<ml.RenderedFeature> rendered = const [];
  List<String>? requestedLayers;

  @override
  Future<List<ml.RenderedFeature>> queryRenderedFeatures(
    ml.QueryGeometry geometry, {
    List<String>? layerIds,
    ml.Expression<bool>? filter,
  }) async {
    requestedLayers = layerIds;
    return rendered;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PickingWitness extends Witness {
  @override
  _QueryMap get nativeMap => query;
  final query = _QueryMap();
}

void main() {
  test('native picking uses layer stack before symbol order and ignores unrelated hits', () {
    ml.RenderedFeature row(String layer, String id, int sort) =>
        ml.RenderedFeature(
          id: null,
          layerId: layer,
          properties: {'alertId': id, 'sk': sort},
        );
    const layers = ['province', 'city', 'county'];
    final hits = [
      row('city', 'selected city', 10000),
      row('county', 'first county', 4),
      row('province', 'province', 3000),
      row('county', 'selected county', 10008),
      row('unrelated', 'unrelated', 20000),
    ];
    for (final ordered in [hits, hits.reversed]) {
      expect(
        WeatherAlertMapLayerState.topRenderedBadgeId(ordered, layers),
        'selected county',
      );
    }
  });

  testWidgets(
    'native overlap tap follows draw order; desktop hand is badge-only',
    (t) async {
      await t.binding.setSurfaceSize(const Size(640, 480));
      addTearDown(() => t.binding.setSurfaceSize(null));
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      final rows =
          jsonDecode(
                File('test/fixtures/cut18_weather_badges/alarmMap-sample.json')
                    .readAsStringSync(),
              )['rows']
              as List;
      final lower = WeatherAlertMapItem.fromRawList(rows.first)!;
      final topRaw = WeatherAlertMapItem.fromRawList(rows[2])!;
      final map = MapController();
      const tap = Offset(320, 240);
      const zoom = 8.0;
      final witness = _PickingWitness();
      final layerKey = GlobalKey<WeatherAlertMapLayerState>();
      WeatherAlertMapItem? picked;
      List<WeatherAlertMapItem> alerts = [lower];
      Widget host() => MaterialApp(
        home: FlutterMap(
          mapController: map,
          options: MapOptions(
            initialCenter: lower.center,
            initialZoom: zoom,
            onTap: (p, _) async {
              picked = await layerKey.currentState!.pick(
                p.relative!,
                map.camera,
              );
            },
          ),
          children: [
            VectorBasemapOverlayBackendScope(
              useNativeLayers: true,
              child: VectorBasemapGpuOverlayScope(
                controller: witness,
                child: WeatherAlertMapLayer(key: layerKey, alerts: alerts),
              ),
            ),
          ],
        ),
      );
      await t.pumpWidget(host());
      final top = copyAt(
        topRaw,
        map.camera.screenOffsetToLatLng(tap.translate(8, 0)),
      );
      alerts = [lower, top];
      await t.pumpWidget(host());
      await t.pump(const Duration(milliseconds: 50));
      expect(
        (map.camera.latLngToScreenOffset(lower.center) - tap).distance,
        lessThan(.1),
      );
      expect(
        WeatherAlertMapLayer.hitTest(alerts, map.camera, tap)?.id,
        lower.id,
      );
      final call = witness.calls.last;
      final group = call[#groupId] as String;
      final build = call[#buildLayers] as List<ml.StyleLayer> Function(String);
      final data = call[#data] as ml.GeoJsonData;
      final features = data.toJson()['features'] as List;
      expect(features, hasLength(2));
      await t.runAsync(
        () => withNative((native, session, style, controller) async {
          expect(await controller.ensureImages(witness.images), isTrue);
          expect(
            await controller.upsertGeoJsonGroup(
              groupId: group,
              slot: VectorBasemapGpuLayerSlot.weatherAlerts,
              data: data,
              buildLayers: build,
            ),
            isTrue,
          );
          await native.updateCamera(
            n.CameraUpdate(
              mode: n.CameraUpdateMode.jump,
              camera: n.CameraOptions(
                center: n.LatLng(
                  latitude: lower.center.latitude,
                  longitude: lower.center.longitude,
                ),
                zoom: zoom - 1,
              ),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 650));
          final layers = build('w');
          final hits = await session.queryRenderedFeatures(
            const n.RenderedQueryGeometry.point(n.ScreenPoint(x: 320, y: 240)),
            options: n.RenderedFeatureQueryOptions(
              layerIds: [for (final l in layers) l.id],
            ),
          );
          expect(
            hits.map((h) => h.layerId),
            containsAll([layers[0].id, layers[2].id]),
          );
          debugPrint('STYLE_ORDER ${style.layers.map((l) => l.id).join(",")}');
          witness.query.rendered = [
            for (final hit in hits)
              ml.RenderedFeature(
                id: null,
                layerId: hit.layerId,
                properties: Map<String, Object?>.from(
                  (hit.feature as Map)['properties'] as Map,
                ),
              ),
          ];
          final both = List<int>.of((await session.readTexture()).data);
          Future<List<int>> only(int index) async {
            expect(
              await controller.upsertGeoJsonGroup(
                groupId: group,
                slot: VectorBasemapGpuLayerSlot.weatherAlerts,
                data: ml.GeoJsonData.json({
                  'type': 'FeatureCollection',
                  'features': [features[index]],
                }),
                buildLayers: build,
              ),
              isTrue,
            );
            await Future<void>.delayed(const Duration(milliseconds: 600));
            return List<int>.of((await session.readTexture()).data);
          }

          final topOnly = await only(1);
          final bottomOnly = await only(0);
          int distance(List<int> a, List<int> b, int px, int py) {
            final off = (py * 640 + px) * 4;
            return (a[off] - b[off]).abs() +
                (a[off + 1] - b[off + 1]).abs() +
                (a[off + 2] - b[off + 2]).abs();
          }

          final dTop = distance(both, topOnly, 320, 240),
              dLower = distance(both, bottomOnly, 320, 240);
          debugPrint('OVERLAP pixel delta top=$dTop bottom=$dLower');
          expect(dTop, lessThan(dLower));
        }),
      );
      await t.tapAt(tap);
      await t.pump(const Duration(milliseconds: 450));
      expect(picked?.id, top.id);
      expect(witness.query.requestedLayers, [for (final l in build('w')) l.id]);
      final mouse = await t.createGesture(
        kind: ui.PointerDeviceKind.mouse,
        pointer: 7,
      );
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: const Offset(35, 35));
      await t.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        isNot(SystemMouseCursors.click),
      );
      await mouse.moveTo(tap);
      await t.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.click,
      );
      await mouse.moveTo(const Offset(35, 35));
      await t.pump();
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        isNot(SystemMouseCursors.click),
      );
    },
  );
}
