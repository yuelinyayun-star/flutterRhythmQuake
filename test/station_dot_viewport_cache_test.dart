import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:latlong2/latlong.dart';

class _Dots extends ListBase<StationDot> {
  _Dots(this.values);
  final List<StationDot> values;
  int reads = 0;
  @override
  int get length => values.length;
  @override
  set length(int value) => throw UnsupportedError('immutable');
  @override
  StationDot operator [](int i) {
    reads++;
    return values[i];
  }

  @override
  void operator []=(int i, StationDot value) =>
      throw UnsupportedError('immutable');
}

StationDot dot(double lon) => StationDot(
  coordinate: LatLng(0, lon),
  color: Colors.green,
  radius: 4,
  fillOpacity: 1,
  borderOpacity: 0,
  borderWidth: 0,
);

void main() {
  testWidgets(
    'dense CPU layer reuses indices without freezing visible station positions',
    (tester) async {
      final controller = MapController();
      final dots = _Dots([
        dot(0),
        dot(1),
        dot(19),
        for (var i = 0; i < 400; i++) dot(100 + i / 100),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: FlutterMap(
            mapController: controller,
            options: const MapOptions(
              initialCenter: LatLng(0, 0),
              initialZoom: 5,
            ),
            children: [StationDotPainterLayer(dots: dots)],
          ),
        ),
      );
      List<StationDot> visible() {
        final target = find.byWidgetPredicate(
          (w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_StationDotPainter',
        );
        final dynamic painter = tester.widget<CustomPaint>(target).painter;
        final records = painter.dots as List<({StationDot dot, Offset point})>;
        return [for (final record in records) record.dot];
      }

      expect(visible(), [dots.values[0], dots.values[1]]);
      dots.reads = 0;
      controller.move(const LatLng(0, 3), 5);
      await tester.pump();
      expect(visible(), [dots.values[0], dots.values[1], dots.values[2]]);
      expect(
        dots.reads,
        lessThan(10),
      ); // no inventory scan on a pan inside buffer
      controller.move(const LatLng(0, 102), 5);
      await tester.pump();
      expect(visible(), orderedEquals(dots.values.skip(3)));
      controller.move(const LatLng(0, 360), 6);
      await tester.pump();
      expect(visible(), [dots.values[0], dots.values[1]]);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    },
  );
}
