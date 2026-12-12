import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/direct_maplibre_host.dart';
import 'package:latlong2/latlong.dart';

void main() {
  testWidgets('direct GPU host gives commands and layout no FlutterMap', (
    tester,
  ) async {
    final controller = MapController() as MapControllerImpl;
    final events = <MapEvent>[];
    final options = MapOptions(
      initialCenter: const LatLng(34, 133),
      initialZoom: 6,
      onMapEvent: events.add,
    );
    final child = Builder(
      builder: (context) {
        expect(MapController.of(context), same(controller));
        expect(MapOptions.of(context), same(options));
        return const SizedBox.expand();
      },
    );
    Widget host(Size size) => MaterialApp(
      home: Center(
        child: SizedBox.fromSize(
          size: size,
          child: DirectMapLibreHost(
            controller: controller,
            options: options,
            child: child,
          ),
        ),
      ),
    );

    await tester.pumpWidget(host(const Size(600, 400)));
    expect(find.byType(FlutterMap), findsNothing);
    expect(controller.camera.nonRotatedSize, const Size(600, 400));
    expect(controller.camera.center, const LatLng(34, 133));

    expect(controller.move(const LatLng(35, 136), 7), isTrue);
    expect(controller.camera.center, const LatLng(35, 136));
    expect(events.whereType<MapEventMove>().last.camera.zoom, 7);

    await tester.pumpWidget(host(const Size(480, 300)));
    expect(controller.camera.nonRotatedSize, const Size(480, 300));
    expect(controller.camera.center, const LatLng(35, 136));

    // A full-map fallback must still be able to attach the same public
    // controller and receive normal programmatic moves.
    await tester.pumpWidget(
      MaterialApp(
        home: FlutterMap(
          mapController: controller,
          options: options,
          children: const <Widget>[],
        ),
      ),
    );
    expect(find.byType(FlutterMap), findsOneWidget);
    expect(controller.move(const LatLng(35.5, 137), 6), isTrue);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
}
