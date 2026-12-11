import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/nied_resident_station_dots.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:latlong2/latlong.dart';

const lat = LatLng(32, 133);
const other = LatLng(36, 141);

StationDot paint(
  LatLng position, {
  Color color = Colors.blue,
  double alpha = .3,
}) => StationDot(
  coordinate: position,
  color: color,
  radius: 3,
  fillOpacity: alpha,
  borderOpacity: .8,
  borderWidth: 1,
);

void main() {
  test('geometry keeps the upstream IDs and badge slots resident', () {
    final snapshot = NiedResidentSnapshot([
      (id: 42, coordinate: lat, dot: paint(lat)),
      (id: 63, coordinate: other, dot: null),
    ]);
    expect(snapshot.valid, isTrue);
    final features = snapshot.toGeoJson()['features'] as List;
    expect(features.map((x) => x['id']), [42, 63]);
    expect(features[1]['geometry']['coordinates'], [141, 36]);
    expect(features[1]['properties'], {'c': '#000000', 'fo': 0, 'bo': 0});
  });
  test(
    'unchanged frame sends nothing; only changed fields and IDs are sent',
    () {
      final old = NiedResidentSnapshot([
        (id: 42, coordinate: lat, dot: paint(lat)),
        (id: 63, coordinate: other, dot: paint(other)),
      ]);
      final sameVisuals = NiedResidentSnapshot([
        (id: 42, coordinate: lat, dot: paint(lat)),
        (id: 63, coordinate: other, dot: paint(other)),
      ]);
      final next = NiedResidentSnapshot([
        (id: 42, coordinate: lat, dot: paint(lat, alpha: .6)),
        (id: 63, coordinate: other, dot: paint(other)),
      ]);
      expect(sameVisuals.diff(old), isEmpty);
      expect(next.sameTopology(old), isTrue);
      final diff = next.diff(old).single;
      expect(diff.id, 42);
      expect(diff.state, {'fo': .6});
    },
  );
  test(
    'badge promotion hides resident dots; demotion restores exact paint',
    () {
      final current = NiedResidentSnapshot([
        (id: 9, coordinate: lat, dot: paint(lat)),
      ]);
      final badge = NiedResidentSnapshot([(id: 9, coordinate: lat, dot: null)]);
      expect(badge.sameTopology(current), isTrue);
      expect(badge.diff(current).single.state, {
        'c': '#000000',
        'fo': 0,
        'bo': 0,
      });
      expect(current.diff(badge).single.state, {
        'c': '#2196f3',
        'fo': .3,
        'bo': .8,
      });
    },
  );
  test(
    'topology checks include source order, ID, coordinates and ownership',
    () {
      final current = NiedResidentSnapshot([
        (id: 42, coordinate: lat, dot: paint(lat)),
        (id: 63, coordinate: other, dot: null),
      ]);
      expect(
        current.sameTopology(
          NiedResidentSnapshot(current.features.reversed.toList()),
        ),
        isFalse,
      );
      expect(
        current.sameTopology(
          NiedResidentSnapshot([
            (id: 42, coordinate: lat, dot: paint(lat)),
            (id: 63, coordinate: lat, dot: null),
          ]),
        ),
        isFalse,
      );
      expect(
        NiedResidentSnapshot([
          (id: 42, coordinate: lat, dot: paint(lat)),
          (id: 42, coordinate: other, dot: null),
        ]).valid,
        isFalse,
      );
      expect(
        NiedResidentSnapshot([(id: 1, coordinate: lat, dot: paint(other))])
            .valid,
        isFalse,
      );
    },
  );
}
