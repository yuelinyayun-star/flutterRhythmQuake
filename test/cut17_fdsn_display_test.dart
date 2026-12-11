import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/core/fdsn_intensity.dart';
import 'package:flutterrhythmquake/services/sources/fdsn_station_service.dart';
import 'package:flutterrhythmquake/widgets/map/fdsn_station_layer.dart';
import 'package:flutterrhythmquake/widgets/map/fdsn_display_encoder.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

class _Style extends Fake implements ml.StyleController {
  @override
  Future<void> setPlacementTransitions({required bool enabled}) async {}
}

class _Capture extends VectorBasemapGpuOverlayController {
  _Capture() : super(_Style());
  final commits = <List<dynamic>>[];
  final layers = <ml.StyleLayer>[];
  int withdrawals = 0;
  @override
  bool get usesFdsnWorkerBytes => true;
  @override
  bool hasRegisteredImage(String id) => true;
  @override
  Future<bool> upsertFdsnWorkerBytes({
    required String groupId,
    required String text,
    required Uint8List bytes,
    required List<ml.StyleLayer> Function(String) buildLayers,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return false;
    expect(utf8.decode(bytes), text);
    commits.add((jsonDecode(text) as Map)['features'] as List);
    layers
      ..clear()
      ..addAll(buildLayers('source'));
    return true;
  }

  @override
  Future<void> removeGroup(String groupId) async {
    withdrawals++;
  }
}

void main() {
  test('persistent isolate: 3000 original coordinate rows preserve order, utf8, colors and labels', () async {
    final file = File(
      'test/fixtures/fdsn_3000/pressure3000-93e7c357c635f5bf.json.gz',
    );
    final input =
        jsonDecode(utf8.decode(gzip.decode(await file.readAsBytes()))) as Map;
    final records = input['records'] as List;
    final selected = <String, dynamic>{
      for (final r in records) r['code'] as String: r,
    }.values.toList();
    expect(selected.length, 3000);
    final rows = FdsnDisplayRows(3000);
    final expected = <Map>[];
    for (var i = 0; i < selected.length; i++) {
      final m = selected[i]['metadataRow'];
      final lat = double.parse(m[4]), lon = double.parse(m[5]);
      final label = i.isEven ? 0 : -1;
      rows.add(
        lon,
        lat,
        i % 4,
        0xff00fedc,
        i % 17 - 1,
        i % 3 == 0 ? 0xfff80008 : null,
        label,
      );
      expected.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [lon, lat],
        },
        'properties': {
          'img': 'rq_fdsn_shape_${i % 4}',
          'c': '#00fedc',
          'sk': i % 17 - 1,
          if (i % 3 == 0) 'ec': '#f80008',
          if (label == 0) 'lbl': '样例',
        },
      });
    }
    final encoder = FdsnDisplayEncoder();
    addTearDown(encoder.dispose);
    final frame = await encoder.encode(rows, ['样例']);
    expect(frame.text, utf8.decode(frame.bytes));
    expect(jsonDecode(frame.text)['features'], expected);
    final next = await encoder.encode(FdsnDisplayRows(0), []);
    expect(jsonDecode(next.text)['features'], isEmpty);
  });
  testWidgets(
    'actual FdsnStationLayer: latest visual snapshot at 250ms; receipt-only no submit; stale in-flight withdrawal',
    (t) async {
      final old = FdsnIntensity.scale.value;
      FdsnIntensity.scale.value = FdsnIntensityScale.mmi;
      addTearDown(() => FdsnIntensity.scale.value = old);
      final cap = _Capture();
      int now = 0;
      final d = FdsnLayerDiagnostics()..displayNowMicros = () => now;
      Completer<void>? stall;
      d.displayEncoder = (rows, labels) async {
        final frame = encodeFdsnDisplayRows(
          rows.take().materialize().asByteData(),
          labels,
        );
        if (stall != null) await stall!.future;
        return frame;
      };
      final data = ValueNotifier<List<FdsnStation>>([]);
      Widget host() => MaterialApp(
        home: FlutterMap(
          options: const MapOptions(),
          children: [
            VectorBasemapGpuOverlayScope(
              controller: cap,
              child: ValueListenableBuilder<List<FdsnStation>>(
                valueListenable: data,
                builder: (_, value, __) =>
                    FdsnStationLayer(stations: value, diagnostics: d),
              ),
            ),
          ],
        ),
      );
      FdsnStation row(double m) => FdsnStation(
        network: 'NL',
        station: 'SL012',
        location: '',
        coordinate: const LatLng(52.855091, 4.868278),
        source: 'ORFEUS',
        intensity: m,
        lastMotionUpdate: DateTime.now().subtract(const Duration(seconds: 2)),
      );
      Future<void> tick(int ms) async {
        now += ms * 1000;
        await t.pump(Duration(milliseconds: ms));
        await t.pump(Duration.zero);
        await t.pump(Duration.zero);
      }

      data.value = [row(2)];
      await t.pumpWidget(host());
      await tick(0);
      expect(cap.commits.length, 1);
      expect(cap.layers.length, 3);
      for (var i = 1; i <= 4; i++) {
        data.value = [row((i + 2).toDouble())];
        await tick(50);
      }
      expect(cap.commits.length, 1);
      data.value = [row(8)];
      await tick(50);
      expect(cap.commits.length, 2);
      expect(cap.commits.last.single['properties']['sk'], 8);
      final sampled = d.sampledDisplayFrames;
      for (var i = 0; i < 10; i++) {
        data.value = [row(8)];
        await tick(50);
      }
      expect(cap.commits.length, 2);
      expect(d.sampledDisplayFrames - sampled, lessThanOrEqualTo(2));
      stall = Completer<void>();
      data.value = [row(9)];
      await tick(250);
      data.value = [];
      await tick(0);
      expect(cap.withdrawals, greaterThan(0));
      stall!.complete();
      await tick(0);
      expect(cap.commits.length, 2);
      await t.pumpWidget(const SizedBox());

      cap.markDisposed();
      data.dispose();
    },
  );
}
