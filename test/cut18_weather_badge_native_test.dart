import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutterrhythmquake/models/weather_alert_map_item.dart';
import 'package:flutterrhythmquake/widgets/map/weather_alert_map_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

class Capture implements VectorBasemapGpuOverlayController {
  final badges = <Map>[];
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #isDisposed) return false;
    if (i.memberName == #hasRegisteredImage) return false;
    if (i.memberName == #ensureImages) {
      for (final builder in (i.positionalArguments.single as Map).values) {
        final frame = builder();
        expect(frame.image.width, greaterThan(0));
        frame.image.dispose();
      }
      return Future.value(true);
    }
    if (i.memberName == #removeGroup) return Future<void>.value();
    if (i.memberName == #upsertGeoJsonGroup) {
      final a = i.namedArguments;
      if ((a[#groupId] as String).startsWith('walert_bdg_')) {
        final data = (a[#data] as ml.GeoJsonData).toJson();
        final make = a[#buildLayers] as List<ml.StyleLayer> Function(String);
        final record = {
          'geo': data,
          'layers': [for (final l in make('sites')) l.toJson()],
        };
        badges.add(record);
        if (const bool.fromEnvironment('RQ_WEATHER_BADGE_DUMP')) {
          final d = Directory('build/cut18-weather-badges')
            ..createSync(recursive: true);
          File('${d.path}/production-style.json')
              .writeAsStringSync(jsonEncode(record));
        }
      }
      return Future.value(true);
    }
    return super.noSuchMethod(i);
  }
}

WeatherAlertMapItem alert(
  String aid, {
  String signal = '暴雨',
  String level = '黄色',
  String typeCode = '03',
  String levelCode = '02',
  double lon = 116.4,
}) => WeatherAlertMapItem(
  id: 'fixed',
  aid: aid,
  areaName: '测试区',
  title: '测试预警',
  fileId: 'fixture',
  center: LatLng(40, lon),
  signalType: signal,
  signalLevel: level,
  typeCode: typeCode,
  levelCode: levelCode,
  polygons: const [],
);

void main() {
  testWidgets(
    'official municipal, city and county alerts reach distinct native LOD groups',
    (t) async {
      final doc = jsonDecode(
        File('test/fixtures/cut18_weather_badges/alarmMap-sample.json')
            .readAsStringSync(),
      );
      final alerts = [
        for (final row in doc['rows']) WeatherAlertMapItem.fromRawList(row)!,
      ];
      final p = Capture();
      await t.pumpWidget(
        MaterialApp(
          home: FlutterMap(
            options: MapOptions(
              initialCenter: alerts.first.center,
              initialZoom: 7,
            ),
            children: [
              VectorBasemapGpuOverlayScope(
                controller: p,
                child: WeatherAlertMapLayer(alerts: alerts),
              ),
            ],
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 25));
      await t.pump(const Duration(milliseconds: 25));
      final features = p.badges.single['geo']['features'] as List;
      expect(features.map((f) => f['properties']['lod']), [0, 1, 2]);
      for (var i = 0; i < 3; i++) {
        final a = alerts[i];
        expect(features[i]['geometry']['coordinates'], [
          a.center.longitude,
          a.center.latitude,
        ]);
        expect(a.polygons, isNotEmpty);
        expect(features[i]['properties']['sel'], 1.0);
      }
      if (const bool.fromEnvironment('RQ_WEATHER_BADGE_DUMP')) {
        File('build/cut18-weather-badges/original-alerts-style.json')
            .writeAsStringSync(jsonEncode(p.badges.single));
      }
    },
  );

  testWidgets(
    'actual GPU widget emits three legal LOD symbol layers and never uses CPU markers',
    (t) async {
      final p = Capture();
      final c = MapController();
      Future<void> show(WeatherAlertMapItem a, {bool selected = false}) async {
        await t.pumpWidget(
          MaterialApp(
            home: FlutterMap(
              mapController: c,
              options: const MapOptions(
                initialCenter: LatLng(40, 116.4),
                initialZoom: 7,
              ),
              children: [
                VectorBasemapGpuOverlayScope(
                  controller: p,
                  child: WeatherAlertMapLayer(
                    alerts: [a],
                    selectedAlert: selected ? a : null,
                  ),
                ),
              ],
            ),
          ),
        );
        await t.pump(const Duration(milliseconds: 25));
        await t.pump(const Duration(milliseconds: 25));
        expect(find.byType(MarkerLayer), findsNothing);
      }

      final orig = alert('10122001');
      await show(orig);
      final obj = p.badges.last;
      final layers = obj['layers'] as List;
      expect(layers.map((l) => l['minzoom'] ?? 0), [0, 4.0, 5.8]);
      for (var i = 0; i < 3; i++) {
        final l = layers[i];
        expect(l['id'], endsWith('_lod$i'));
        expect(l['layout']['icon-size'], [
          'interpolate',
          ['linear'],
          ['zoom'],
          2.5,
          [
            '*',
            .85,
            ['get', 'sel'],
          ],
          8.0,
          [
            '*',
            1.28,
            ['get', 'sel'],
          ],
        ]);
        final a = alert(['10122', '1012201', '10122001'][i]);
        for (final z in [3.5, 4.99, 5.0, 6.79, 6.8, 9.0]) {
          expect(z - 1 >= (l['minzoom'] ?? 0), a.isIconVisibleAtZoom(z));
        }
      }
      Map feature() => p.badges.last['geo']['features'][0] as Map;
      expect(feature()['properties']['sel'], 1.0);
      for (final a in [
        alert('10122001', typeCode: '04'),
        alert('10122001', typeCode: '04', levelCode: '01'),
        alert('10122001', typeCode: '04', levelCode: '01', signal: '大雾'),
        alert(
          '10122001',
          typeCode: '04',
          levelCode: '01',
          signal: '大雾',
          level: '红色',
        ),
        alert(
          '10122001',
          typeCode: '04',
          levelCode: '01',
          signal: '大雾',
          level: '红色',
          lon: 116.5,
        ),
      ]) {
        final count = p.badges.length;
        await show(a);
        expect(p.badges.length, count + 1);
      }
      expect(feature()['geometry']['coordinates'], [116.5, 40.0]);
      await show(orig, selected: true);
      expect(feature()['properties']['sel'], 1.15);
      final cam = c.camera, pt = cam.latLngToScreenOffset(orig.center);
      expect(
        WeatherAlertMapLayer.hitTest([orig], cam, pt, selectedAlert: orig),
        same(orig),
      );
      final card = WeatherAlertMapLayer.getPopupCardRect(orig, cam)!;
      expect(
        card.left - pt.dx,
        closeTo(
          24 * WeatherAlertMapLayer.getBadgeZoomScale(cam.zoom) * 1.15 + 10,
          1e-8,
        ),
      );
      expect(
        WeatherAlertMapLayer.hitTest(
          [orig],
          cam,
          card.center,
          selectedAlert: orig,
        ),
        isNull,
      );
    },
  );
}
