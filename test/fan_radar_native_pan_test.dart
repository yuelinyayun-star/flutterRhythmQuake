import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:flutterrhythmquake/widgets/map/weather_raster_pixels.dart';
import 'package:image/image.dart' as im;
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as native;

void main() {
  for (final fixture in [
    (
      name: 'national radar',
      file: 'test/fixtures/cma_radar/ACHN_QREF_20260921_221200.png',
      bounds: [69.64609, 12.316339, 140.209411, 54.376029],
    ),
    (
      name: 'hourly precipitation',
      file: 'test/radar_fixtures/prec_2026120920.png',
      bounds: [73.0, 18.0, 136.0, 55.0],
    ),
  ]) {
    test('${fixture.name} pixels translate with the native camera', () async {
      const size = 96;
      const zoom = 6.0;
      const shift = 16;
      final bytes = File(fixture.file).readAsBytesSync();
      final raster = im.decodePng(bytes)!;
      final b = fixture.bounds;
      final mx0 = (b[0] + 180) / 360;
      final my0 = mercatorWeatherY(b[3]);
      final my1 = mercatorWeatherY(b[1]);
      // Center on real opaque signal, not on a transparent part of the image.
      final spot = raster.firstWhere(
        (p) =>
            p.x > raster.width * .2 &&
            p.x < raster.width * .8 &&
            p.y > raster.height * .2 &&
            p.y < raster.height * .8 &&
            p.a > 240 &&
            p.r + p.g + p.b > 120,
      );
      final x = mx0 + (spot.x + .5) / raster.width * (b[2] - b[0]) / 360;
      final y = my0 + (spot.y + .5) / raster.height * (my1 - my0);
      final m = math.pi * (1 - 2 * y);
      final lat = math.atan((math.exp(m) - math.exp(-m)) / 2) * 180 / math.pi;
      final lon = x * 360 - 180;
      final step = shift * 360 / (512 * math.pow(2, zoom));

      final http = HttpClient();
      addTearDown(() => http.close(force: true));
      final runtime = native.RuntimeHandle.create();
      addTearDown(runtime.release);
      var tileHits = 0;
      await runtime.setResourceProvider(
        native.ResourceProvider(
          callback: (request, handle) async {
            void reply(native.ResourceResponse response) {
              try {
                handle.complete(response);
              } on native.MaplibreException catch (e) {
                if (e.status != native.Status.invalidState) rethrow;
              }
            }

            final uri = Uri.parse(request.resolvedUrl);
            if (uri.host != '127.0.0.1') {
              reply(
                native.ResourceResponse(
                  status: native.ResourceResponseStatus.noContent,
                ),
              );
              return;
            }
            try {
              final response = await (await http.getUrl(uri)).close();
              final data = await response.fold(
                BytesBuilder(copy: false),
                (buffer, chunk) => buffer..add(chunk),
              );
              if (data.isEmpty) {
                reply(
                  native.ResourceResponse(
                    status: native.ResourceResponseStatus.noContent,
                  ),
                );
              } else {
                tileHits++;
                reply(native.ResourceResponse(bytes: data.takeBytes()));
              }
            } catch (e) {
              reply(
                native.ResourceResponse(
                  status: native.ResourceResponseStatus.error,
                  errorMessage: '$e',
                ),
              );
            }
          },
        ),
      );
      final map = runtime.createMap(
        const native.MapOptions(
          initialExtent: native.LogicalExtent(
            width: size,
            height: size,
            scaleFactor: 1,
          ),
        ),
      );
      await map.ready;
      addTearDown(map.release);
      final session = map.attachOffscreen(
        const native.OffscreenDescriptor(
          logicalSize: native.LogicalSize(width: size, height: size),
        ),
        const native.RenderSessionAttachOptions(
          driver: native.RenderDriverKind.coreWorker,
        ),
      );
      await session.ready;
      addTearDown(session.release);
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
      final style = StyleControllerNative(map);
      await style.load();
      final controller = VectorBasemapGpuOverlayController(style);
      addTearDown(controller.markDisposed);
      final quad = ml.LngLatQuad(
        topLeft: ml.Geographic(lon: b[0], lat: b[3]),
        topRight: ml.Geographic(lon: b[2], lat: b[3]),
        bottomRight: ml.Geographic(lon: b[2], lat: b[1]),
        bottomLeft: ml.Geographic(lon: b[0], lat: b[1]),
      );
      Future<void> move(double centerLon) => map.updateCamera(
        native.CameraUpdate(
          mode: native.CameraUpdateMode.jump,
          camera: native.CameraOptions(
            center: native.LatLng(latitude: lat, longitude: centerLon),
            zoom: zoom,
          ),
        ),
      );
      var token = 0;
      Future<Uint8List> renderedPixels() async {
        for (var i = 0; i < 160; i++) {
          final id = ++token;
          session.demandFrame(
            native.FrameDemand(flags: native.FrameDemandFlag.force, token: id),
          );
          await Future<void>.delayed(const Duration(milliseconds: 25));
          final frames = session.drainFrameResults();
          if (tileHits > 0 &&
              map.getSnapshot().fullyLoaded &&
              frames.any(
                (f) =>
                    f.token == id &&
                    f.disposition == native.RenderResult.rendered,
              )) {
            return Uint8List.fromList((await session.readTexture()).data);
          }
        }
        throw StateError('Real projected raster did not render');
      }

      await move(lon);
      expect(
        await controller.upsertProjectedImageFrame(
          groupId: 'cma_pan',
          slot: VectorBasemapGpuLayerSlot.weatherRaster,
          bytes: bytes,
          coordinates: quad,
          opacity: .60,
        ),
        isTrue,
      );
      addTearDown(() => controller.removeGroup('cma_pan'));
      final source = style.sources.whereType<ml.RasterSourceTiles>().single;
      final a = await renderedPixels();
      await move(lon + step);
      final shifted = await renderedPixels();
      expect(
        style.sources.whereType<ml.RasterSourceTiles>().single,
        same(source),
      );
      expect(a.any((v) => v != 0), isTrue);

      int error(int dx) {
        var total = 0;
        for (var row = 8; row < size - 8; row++) {
          for (var col = 8; col < size - shift - 8; col++) {
            final i = (row * size + col + dx) * 4;
            final j = (row * size + col) * 4;
            for (var channel = 0; channel < 3; channel++) {
              total += (a[i + channel] - shifted[j + channel]).abs();
            }
          }
        }
        return total;
      }

      final e0 = error(0), e16 = error(shift);
      expect(
        e0,
        greaterThan(0),
        reason: 'The fixture must have visible structure',
      );
      expect(
        e16,
        lessThan(e0 * .15),
        reason: 'The original image shifts by the camera displacement',
      );
      final errors = [
        for (var dx = shift - 2; dx <= shift + 2; dx++) error(dx),
      ];
      expect(errors.indexOf(errors.reduce(math.min)), 2);
      // ignore: avoid_print
      print('${fixture.name}: 16 px shift, RGB error $e0 -> $e16');
    }, timeout: const Timeout(Duration(seconds: 65)));
  }
}
