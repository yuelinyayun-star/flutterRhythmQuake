import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/cwa_station_native_layer.dart';
import 'package:flutterrhythmquake/widgets/map/station_gpu_overlay_layers.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('native CWA common-source circle -> badge -> circle; source-local state cannot leak between revisions', () async {
    final rt = n.RuntimeHandle.create();
    addTearDown(rt.release);
    final map = rt.createMap(
      n.MapOptions(
        initialExtent: n.LogicalExtent(width: 128, height: 128, scaleFactor: 1),
      ),
    );
    await map.ready;
    addTearDown(map.release);
    final session = map.attachOffscreen(
      const n.OffscreenDescriptor(
        logicalSize: n.LogicalSize(width: 128, height: 128),
      ),
      const n.RenderSessionAttachOptions(driver: n.RenderDriverKind.coreWorker),
    );
    await session.ready;
    addTearDown(session.release);
    await map.setStyleJson({
      'version': 8,
      'sources': <String, dynamic>{},
      'layers': [],
    });
    final st = StyleControllerNative(map);
    await st.load();
    final c = VectorBasemapGpuOverlayController(st);
    addTearDown(c.markDisposed);
    var seq = 0;
    final timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      session.drainFrameResults();
      session.demandFrame(
        n.FrameDemand(flags: n.FrameDemandFlag.force, token: ++seq),
      );
    });
    addTearDown(timer.cancel);
    const point = LatLng(23.7, 121);
    final badge = GpuBadgeMarker(
      coordinate: point,
      spriteKey: 'cwa_native',
      logicalSize: const Size.square(24),
      paintSprite: (canvas, size) => canvas.drawCircle(
        const Offset(12, 12),
        10,
        Paint()..color = Colors.blue,
      ),
    );
    CwaSymbolFrame frame(bool mark, Color color) => CwaSymbolFrame([
      (
        key: 'station',
        feature: (
          id: 0,
          coordinate: point,
          dot: mark
              ? null
              : StationDot(
                  coordinate: point,
                  color: color,
                  radius: 3,
                  fillOpacity: 1,
                  borderOpacity: 1,
                  borderWidth: 1,
                ),
        ),
        badge: mark ? badge : null,
      ),
    ]);
    final dots = frame(false, Colors.red),
        updated = frame(false, Colors.green),
        marked = frame(true, Colors.black);
    await map.updateCamera(
      const n.CameraUpdate(
        mode: n.CameraUpdateMode.jump,
        camera: n.CameraOptions(
          center: n.LatLng(latitude: 23.7, longitude: 121),
          zoom: 9,
        ),
      ),
    );
    expect(
      await c.ensureImages({
        stationBadgeImageId(badge, 1): () => rasterizeStationBadge(badge, 1),
      }),
      isTrue,
    );
    Future<void> send(CwaSymbolFrame f, int rev) async {
      expect(
        await c.upsertGeoJsonGroup(
          groupId: 'cwa_test',
          slot: VectorBasemapGpuLayerSlot.stationDots,
          layerSlot: (l) => l is ml.SymbolStyleLayer
              ? VectorBasemapGpuLayerSlot.stationIcons
              : VectorBasemapGpuLayerSlot.stationDots,
          data: ml.GeoJsonData.json(f.geometry(rev, 1)),
          buildLayers: (id) => cwaSymbolStyles('cwa_test', id),
        ),
        isTrue,
      );
    }

    Future<void> visible(int dots, int badges) async {
      int d = -1, b = -1;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        Future<int> hits(String layer) async =>
            (await session.queryRenderedFeatures(
              const n.RenderedQueryGeometry.point(n.ScreenPoint(x: 64, y: 64)),
              options: n.RenderedFeatureQueryOptions(
                layerIds: ['rq_lyr_cwa_test_$layer'],
              ),
            )).length;
        d = await hits('circle');
        b = await hits('badges');
        if (d == dots && b == badges) break;
      }
      expect([d, b], [dots, badges]);
    }

    await send(dots, 1);
    await visible(1, 0);
    expect(
      c.setGroupFeatureStates('cwa_test', updated.paintDelta(dots, 1)),
      isTrue,
    );
    await send(marked, 2);
    await visible(0, 1);
    await send(dots, 3);
    await visible(1, 0);
    await c.removeGroup('cwa_test');
    await visible(0, 0);
  }, skip: !Platform.isWindows);
}
