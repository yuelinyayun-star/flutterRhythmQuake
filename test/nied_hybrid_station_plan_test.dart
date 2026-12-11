import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/nied_hybrid_station_plan.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:latlong2/latlong.dart';

NiedHybridDot d(
  int id,
  double lat,
  double lon,
  NiedHybridDotKind kind, {
  Color? color,
}) => (
  id: id,
  kind: kind,
  dot: StationDot(
    coordinate: LatLng(lat, lon),
    color:
        color ??
        switch (kind) {
          NiedHybridDotKind.idle => const Color(0x4d0003cf),
          NiedHybridDotKind.missing => const Color(0x4d888888),
          NiedHybridDotKind.active => const Color(0x4d12dc72),
        },
    radius: 2,
    fillOpacity: .34,
    borderWidth: .8,
    borderOpacity: .6,
  ),
);

NiedHybridStationPlan plan(
  List<NiedHybridDot> rows, {
  int epoch = 1,
  double min = 6,
  double max = 6.25,
}) => NiedHybridStationPlan.build(
  rows,
  minZoom: min,
  maxZoom: max,
  epoch: epoch,
)!;

void main() {
  test('disjoint idle/missing layers never use feature state', () {
    final p = plan([
      d(1, 34, 140, NiedHybridDotKind.idle),
      d(2, 36, 142, NiedHybridDotKind.active),
      d(3, 38, 144, NiedHybridDotKind.missing),
    ]);
    expect(p.buckets, [
      NiedHybridBucket.idle,
      NiedHybridBucket.dynamic,
      NiedHybridBucket.missing,
    ]);
    final layers = p.buildLayers(sourceId: 'same-source', layerPrefix: 'nied');
    final json = layers.map((l) => jsonEncode(l.toJson())).toList();
    expect(json[0], isNot(contains('feature-state')));
    expect(json[1], isNot(contains('feature-state')));
    expect(json[2], contains('feature-state'));
    expect(json[2], contains('epoch'));
    expect(json.every((s) => s.contains('same-source')), isTrue);
    expect(p.covers(6.25), isTrue);
    expect(p.covers(6.3), isFalse);
  });

  test('mixed components preserve source order, including chained and wrapped overlaps', () {
    final p = plan([
      d(1, 0, 179.99, NiedHybridDotKind.idle),
      d(2, 0, -179.99, NiedHybridDotKind.missing),
      d(3, 0, -179.90, NiedHybridDotKind.idle),
      d(4, 0, 0, NiedHybridDotKind.idle),
    ]);
    expect(p.buckets, [
      NiedHybridBucket.dynamic,
      NiedHybridBucket.dynamic,
      NiedHybridBucket.dynamic,
      NiedHybridBucket.idle,
    ]);
    final features = p.geoJson()['features'] as List;
    expect(features.map((f) => f['id']), [1, 2, 3, 4]);
  });

  test('only changed dynamic dots use full epoch-stamped paint delta', () {
    final idle = d(1, 34, 140, NiedHybridDotKind.idle);
    final missing = d(2, 38, 144, NiedHybridDotKind.missing);
    final active = d(3, 36, 142, NiedHybridDotKind.active);
    final old = plan([idle, missing, active]);
    expect(old.changesFrom(old), isEmpty);
    final act2 = d(3, 36, 142, NiedHybridDotKind.active, color: Colors.red);
    final delta = plan([idle, missing, act2]).changesFrom(old)!.single;
    expect(delta.id, 3);
    expect(delta.state, {'c': '#f44336', 'fo': .34, 'bo': .6, 'epoch': 1});
    expect(plan([idle, missing, act2], epoch: 2).changesFrom(old), isNull);
    expect(
      plan([idle, missing, d(3, 36, 142, NiedHybridDotKind.idle)])
          .changesFrom(old),
      isNull,
    );
    expect(
      plan([
        d(1, 34, 140, NiedHybridDotKind.idle, color: Colors.green),
        missing,
        act2,
      ]).changesFrom(old),
      isNull,
    );
    expect(plan([act2, missing, idle]).changesFrom(old), isNull);
  });

  test('survey conservative bucket sizes on frozen Japanese topology', () {
    final file = File('test/fixtures/whews_nied/stations.json');
    final raw =
        (jsonDecode(file.readAsStringSync()) as Map)['stations'] as List;
    final rows = [
      for (var i = 0; i < raw.length; i++)
        d(
          i,
          (raw[i]['latitude'] as num).toDouble(),
          (raw[i]['longitude'] as num).toDouble(),
          i % 31 == 0
              ? NiedHybridDotKind.missing
              : i % 20 == 0
              ? NiedHybridDotKind.active
              : NiedHybridDotKind.idle,
        ),
    ];
    for (final z in [5.0, 6.0, 7.0, 8.0]) {
      final p = plan(rows, min: z, max: z + .25);
      final counts = [for (final b in NiedHybridBucket.values) p.count(b)];
      // Real station coordinates; paint kinds are deterministic synthetic
      // stress inputs, not a claim about recorded observation conditions.
      print('hybrid z$z count=${rows.length} idle/missing/dynamic=$counts');
      expect(counts.reduce((a, b) => a + b), rows.length);
      if (z >= 7.0) expect(counts.last, lessThan(rows.length));
    }
  });
}
