import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

import 'package:maplibre/maplibre.dart' as ml;
import 'package:flutterrhythmquake/services/sources/jma_radar_service.dart';
import 'package:flutterrhythmquake/widgets/map/weather_raster_pixels.dart';

// Exercise production non-Native style-controller branch with the Windows
// MapLibre renderer behind it, so the delayed incoming tile has real pixels.
class _NonNativeStyle extends Fake implements ml.StyleController {
  _NonNativeStyle(this.delegate);
  final StyleControllerNative delegate;
  @override
  ml.StyleSources get sources => delegate.sources;
  @override
  ml.StyleLayers get layers => delegate.layers;
  @override
  void batch(void Function() updates) => delegate.batch(updates);
  @override
  Future<void> setPlacementTransitions({required bool enabled}) =>
      delegate.setPlacementTransitions(enabled: enabled);
}

void main() {
  test('non-native raster stages JMA only after tile delivery and idle; zoom stays resident', () async {
    final fixture = File(
      'test/radar_fixtures/'
      'jma-20261209133000-20261209133000-6-56-25.png',
    ).readAsBytesSync();
    final replacement = File(
      'test/radar_fixtures/'
      'jma-20261209133500-20261209133500-6-56-25.png',
    ).readAsBytesSync();
    final allowNew = Completer<void>();
    var delivered = false;
    final runtime = n.RuntimeHandle.create();
    addTearDown(runtime.release);
    var newRequests = 0;
    await runtime.setResourceProvider(
      n.ResourceProvider(
        callback: (request, handle) async {
          final parts = Uri.parse(request.resolvedUrl).pathSegments;
          if (parts.length != 4) {
            handle.complete(
              n.ResourceResponse(status: n.ResourceResponseStatus.noContent),
            );
            return;
          }
          final fresh = parts[0] == 'new';
          if (fresh) {
            newRequests++;
            await allowNew.future;
          }
          final tile = await jmaRadarDisplayTile(
            int.parse(parts[1]),
            int.parse(parts[2]),
            int.parse(parts[3]),
            (z, x, y) async => z == 6 && x == 56 && y == 25
                ? (
                    bytes: fresh ? replacement : fixture,
                    contentType: 'image/png',
                  )
                : null,
          );
          if (fresh && tile != null) delivered = true;
          handle.complete(
            tile == null
                ? n.ResourceResponse(status: n.ResourceResponseStatus.noContent)
                : n.ResourceResponse(bytes: tile.bytes),
          );
        },
      ),
    );
    final map = runtime.createMap(
      n.MapOptions(
        initialExtent: const n.LogicalExtent(
          width: 32,
          height: 32,
          scaleFactor: 1,
        ),
        eventMask: n.RuntimeEventFlag.all,
      ),
    );
    await map.ready;
    addTearDown(map.release);
    await map.setStyleJson({
      'version': 8,
      'sources': <String, dynamic>{},
      'layers': [
        {
          'id': 'bg',
          'type': 'background',
          'paint': {'background-color': '#000000'},
        },
      ],
    });
    final session = map.attachOffscreen(
      const n.OffscreenDescriptor(
        logicalSize: n.LogicalSize(width: 32, height: 32),
      ),
      const n.RenderSessionAttachOptions(driver: n.RenderDriverKind.coreWorker),
    );
    await session.ready;
    addTearDown(session.release);
    final style = StyleControllerNative(map);
    await style.load();
    final controller = VectorBasemapGpuOverlayController(
      _NonNativeStyle(style),
    );
    addTearDown(controller.markDisposed);
    Future<void> camera(double zoom) => map.updateCamera(
      n.CameraUpdate(
        mode: n.CameraUpdateMode.jump,
        camera: n.CameraOptions(
          center: const n.LatLng(
            latitude: 32.79651010951669,
            longitude: 138.834228515625,
          ),
          zoom: zoom,
        ),
      ),
    );
    var token = 0, checksum = 0;
    Future<int> pixels() async {
      final t = ++token;
      session.demandFrame(
        n.FrameDemand(flags: n.FrameDemandFlag.force, token: t),
      );
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 14));
        if (session.drainFrameResults().any(
          (r) => r.token == t && r.disposition == n.RenderResult.rendered,
        )) {
          final p = (await session.readTexture()).data;
          var count = 0;
          checksum = 0;
          for (var j = 0; j < p.length; j += 4) {
            if (p[j] + p[j + 1] + p[j + 2] > 10) count++;
            checksum =
                ((checksum * 31) ^ (p[j] << 16 | p[j + 1] << 8 | p[j + 2])) &
                0x7fffffff;
          }
          return count;
        }
      }
      return -1;
    }

    Future<bool> frame(String endpoint) => controller.upsertRasterTilesGroup(
      groupId: 'jma_direct_zoom',
      slot: VectorBasemapGpuLayerSlot.weatherRaster,
      tiles: ['https://offline.invalid/$endpoint/{z}/{x}/{y}'],
      minZoom: 4,
      maxZoom: 10,
      opacity: .58,
      waitForMapIdle: true,
      hasTile: () => delivered,
    );
    expect([jmaRadarNativeZoom(7.49), jmaRadarNativeZoom(7.50)], [6, 8]);
    await camera(6);
    expect(await frame('old'), isTrue);
    var first = 0;
    for (var i = 0; i < 40 && first <= 0; i++) {
      first = await pixels();
    }
    expect(first, greaterThan(0));
    final prior = style.layers
        .singleWhere((l) => l.id.startsWith('rq_lyr_jma_direct_zoom_'))
        .id;
    final zoomReads = <int>[];
    for (final zoom in [6.35, 6.49, 6.50, 6.65, 6.90, 7.0, 6.55, 6.40, 6.0]) {
      await camera(zoom);
      zoomReads.add(await pixels());
      expect(style.layers[prior], isNotNull);
    }
    expect(zoomReads, everyElement(greaterThan(0)));
    var promoted = false;
    final oldChecksum = checksum;
    final incoming = frame('new').then((ok) {
      promoted = ok;
      return ok;
    });
    final readings = <int>[];
    for (var i = 0; i < 12; i++) {
      readings.add(await pixels());
    }
    expect(newRequests, greaterThan(0));
    expect(readings, everyElement(greaterThan(0)));
    expect(promoted, isFalse);
    allowNew.complete();
    for (var i = 0; i < 12 && !delivered; i++) {
      expect(await pixels(), greaterThan(0));
    }
    expect(delivered, isTrue);
    expect(promoted, isFalse);
    expect(await pixels(), greaterThan(0));
    controller.notifyRasterMapIdle();
    expect(await incoming, isTrue);
    expect(style.layers[prior], isNull);
    int next = 0;
    for (var i = 0; i < 10 && next <= 0; i++) {
      next = await pixels();
    }
    expect(next, greaterThan(0));
    final afterHandoff = [next];
    for (var i = 0; i < 8; i++) {
      afterHandoff.add(await pixels());
    }
    expect(afterHandoff, everyElement(greaterThan(0)));
    expect(checksum, isNot(oldChecksum));
    print(
      'JMA_PROTOCOL resident zoom=$zoomReads pending=$readings old=$first new=$next',
    );
    await controller.removeGroup('jma_direct_zoom');
  }, timeout: const Timeout(Duration(seconds: 45)));
}
