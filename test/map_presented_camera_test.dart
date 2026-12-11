import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

void main() {
  testWidgets('panning projects markers without rebuilding their zoom styles', (
    tester,
  ) async {
    final controller = MapController();
    addTearDown(controller.dispose);
    const markerKey = ValueKey('zoom-only-marker');
    var styleBuilds = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: FlutterMap(
          mapController: controller,
          options: const MapOptions(initialCenter: LatLng(32, 130), initialZoom: 6),
          children: [
            MarkerLayer(
              markers: [
                Marker(
                  point: const LatLng(32, 130),
                  width: 24,
                  height: 24,
                  child: Builder(
                    builder: (context) {
                      styleBuilds++;
                      final zoom = MapInheritedModel.maybeZoomOf(context)!;
                      return Text('$zoom', key: markerKey);
                    },
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    final marker = find.byKey(markerKey);
    final initialLocation = tester.getCenter(marker);
    final initialBuilds = styleBuilds;

    controller.move(const LatLng(32, 131), 6);
    await tester.pump();
    expect(tester.getCenter(marker).dx, lessThan(initialLocation.dx));
    expect(styleBuilds, initialBuilds);

    controller.move(const LatLng(32, 131), 7);
    await tester.pump();
    expect(find.text('7.0'), findsOneWidget);
    expect(styleBuilds, initialBuilds + 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('tiled overlays load from the presented camera', (tester) async {
    final controller = MapController();
    final cameraEvents = StreamController<MapEvent>.broadcast();
    final tileCameras = <MapCamera>[];
    addTearDown(controller.dispose);
    addTearDown(cameraEvents.close);

    await tester.pumpWidget(
      MaterialApp(
        home: FlutterMap(
          mapController: controller,
          options: const MapOptions(initialZoom: 8),
          children: [
            Builder(
              builder: (context) => MapInheritedModel(
                camera: MapCamera.of(context),
                controller: controller,
                options: MapOptions.of(context),
                tileEvents: cameraEvents.stream,
                child: TileLayer(
                  tileProvider: _AssetTileProvider(),
                  tileUpdateTransformer: StreamTransformer.fromHandlers(
                    handleData: (event, sink) {
                      tileCameras.add(event.camera);
                      sink.add(event);
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    tileCameras.clear();

    final previous = controller.camera;
    controller.move(const LatLng(34, 138), 10);
    await tester.pump();
    expect(tileCameras, isEmpty);

    final shown = previous.withPosition(center: const LatLng(32, 130), zoom: 9);
    cameraEvents.add(
      MapEventMove(
        source: MapEventSource.mapController,
        oldCamera: previous,
        camera: shown,
      ),
    );
    await tester.pump();
    expect(tileCameras, [shown]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _AssetTileProvider extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) =>
      const AssetImage('assets/images/volcano/vol.png');
}
