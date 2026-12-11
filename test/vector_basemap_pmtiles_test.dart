import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/vector_basemap_local_tile_bridge.dart';
import 'package:flutterrhythmquake/services/vector_basemap_pmtiles.dart';
import 'package:flutterrhythmquake/services/vector_basemap_service.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_layer.dart';
import 'package:latlong2/latlong.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(VectorBasemapLayer.resetGpuFallbackForTest);

  test('bundled basemap.pmtiles matches verified size, magic, and SHA256', () {
    final file = File(kVectorBasemapPmTilesAsset);
    expect(file.existsSync(), isTrue);
    final bytes = file.readAsBytesSync();
    expect(bytes.length, kVectorBasemapPmTilesBytes);
    expect(ascii.decode(bytes.sublist(0, 7)), 'PMTiles');
    expect(bytes[7], 3); // PMTiles v3
    expect(sha256.convert(bytes).toString(), kVectorBasemapPmTilesSha256);
  });

  test('MapLibre style JSON preserves three-dataset KA composition and colors', () {
    const sourceUrl = 'pmtiles://file:///tmp/basemap.pmtiles';
    final decoded =
        jsonDecode(buildVectorBasemapStyleJson(sourceUrl))
            as Map<String, dynamic>;
    expect(decoded['version'], 8);
    expect(decoded['sources']['basemap']['type'], 'vector');
    expect(decoded['sources']['basemap']['url'], sourceUrl);
    final layers = (decoded['layers'] as List).cast<Map<String, dynamic>>();
    expect(layers.map((l) => l['id']).toList(), [
      'ocean',
      'dataset0_fill',
      'dataset0_border',
      'dataset1_fill',
      'dataset1_border',
      'dataset2_fill',
      'dataset2_border',
    ]);
    expect(layers[0]['paint']['background-color'], '#202124');
    expect(layers[1]['paint']['fill-color'], '#393939');
    expect(layers[2]['paint']['line-color'], '#bbbbbb');
    expect(layers[2]['paint']['line-width'], 1);
  });

  test('camera conversion maps flutter_map 256px zoom and rotation to MapLibre', () {
    final camera = MapCamera(
      crs: const Epsg3857(),
      center: const LatLng(25.744, 123.479),
      zoom: 10.0,
      rotation: 37.0,
      nonRotatedSize: const Size(1280, 720),
    );
    final mapped = mapLibreCameraFromFlutterMap(camera);
    expect(mapped.center.lat, closeTo(25.744, 1e-9));
    expect(mapped.center.lon, closeTo(123.479, 1e-9));
    expect(mapped.zoom, closeTo(9.0, 1e-9));
    expect(mapped.bearing, closeTo(-37.0, 1e-9));
    expect(mapped.pitch, 0.0);
  });

  testWidgets('no-GPU CPU compatibility mode works via preferCpuCanvas and fallback flag', (
    tester,
  ) async {
    final service = VectorBasemapService(
      loadAsset: (p) async => File(p).readAsStringSync(),
    );
    await tester.runAsync(service.load);

    VectorBasemapLayer.markGpuUnavailableForTest('simulated no Vulkan');
    expect(VectorBasemapLayer.gpuFallbackActive, isTrue);
    expect(VectorBasemapLayer.lastGpuFallbackReason, 'simulated no Vulkan');
    expect(
      VectorBasemapLayer.shouldUseCpuCanvas(
        preferCpuCanvas: false,
        hasInjectedService: false,
      ),
      isTrue,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: FlutterMap(
          options: const MapOptions(
            initialCenter: LatLng(35.68, 139.76),
            initialZoom: 5,
          ),
          children: [
            VectorBasemapLayer(service: service, preferCpuCanvas: true),
          ],
        ),
      ),
    );
    await tester.runAsync(() async {});
    await tester.pumpAndSettle();
    expect(find.byType(PolygonLayer), findsNWidgets(3));
    expect(find.byType(PolylineLayer), findsNWidgets(3));
    expect(tester.takeException(), isNull);
  });

  test('VectorBasemapGpuOverlayController.rgbHex encodes RGB channels cleanly', () {
    expect(
      VectorBasemapGpuOverlayController.rgbHex(const Color(0x4D0003CF)),
      '#0003cf',
    );
    expect(
      VectorBasemapGpuOverlayController.rgbHex(const Color(0xFFFF6400)),
      '#ff6400',
    );
    expect(
      VectorBasemapGpuOverlayController.rgbHex(const Color(0xFF000000)),
      '#000000',
    );
    expect(
      VectorBasemapGpuOverlayController.rgbHex(const Color(0xFFFFFFFF)),
      '#ffffff',
    );
  });

  testWidgets(
    'VectorBasemapLayer preserves overlayChild state across retainGraphics toggle',
    (tester) async {
      final service = VectorBasemapService(
        loadAsset: (p) async => File(p).readAsStringSync(),
      );
      await tester.runAsync(service.load);

      var initCount = 0;
      final retain = ValueNotifier<bool>(true);
      addTearDown(retain.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<bool>(
            valueListenable: retain,
            builder: (context, keepGraphics, _) => FlutterMap(
              options: const MapOptions(
                initialCenter: LatLng(35.68, 139.76),
                initialZoom: 5,
              ),
              children: [
                VectorBasemapLayer(
                  service: service,
                  retainGraphics: keepGraphics,
                  preferCpuCanvas: true,
                  overlayChild: _StatefulOverlayProbe(
                    onInit: () => initCount++,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.runAsync(() async {});
      await tester.pumpAndSettle();
      expect(initCount, 1);
      expect(find.byType(PolygonLayer), findsNWidgets(3));
      expect(find.byType(_StatefulOverlayProbe), findsOneWidget);

      // Releasing basemap graphics keeps the overlay mounted with zero reset.
      retain.value = false;
      await tester.pumpAndSettle();
      expect(initCount, 1);
      expect(find.byType(PolygonLayer), findsNothing);
      expect(find.byType(_StatefulOverlayProbe), findsOneWidget);

      // Restoring basemap graphics re-attaches basemap without recreating overlay.
      retain.value = true;
      await tester.runAsync(() async {});
      await tester.pumpAndSettle();
      expect(initCount, 1);
      expect(find.byType(PolygonLayer), findsNWidgets(3));
      expect(find.byType(_StatefulOverlayProbe), findsOneWidget);
    },
  );

  test('VectorBasemapLocalTileBridge serves tiles over loopback and enforces token', () async {
    expect(VectorBasemapLocalTileBridge.supported, isTrue);
    final urlTemplate = await VectorBasemapLocalTileBridge.registerHandler(
      'unit_test_tiles',
      (z, x, y) async {
        if (z == 4 && x == 14 && y == 6) {
          return (
            bytes: Uint8List.fromList([137, 80, 78, 71]),
            contentType: 'image/png',
          );
        }
        return null;
      },
    );
    expect(urlTemplate, isNotNull);
    final savedOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final client = HttpClient();
    try {
      final hitUrl = urlTemplate!
          .replaceAll('{z}', '4')
          .replaceAll('{x}', '14')
          .replaceAll('{y}', '6');
      final hitReq = await client.getUrl(Uri.parse(hitUrl));
      final hitResp = await hitReq.close();
      expect(hitResp.statusCode, HttpStatus.ok);
      expect(hitResp.headers.contentType?.mimeType, 'image/png');
      final hitBody = await hitResp.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(hitBody, [137, 80, 78, 71]);

      final missUrl = urlTemplate
          .replaceAll('{z}', '4')
          .replaceAll('{x}', '0')
          .replaceAll('{y}', '0');
      final missReq = await client.getUrl(Uri.parse(missUrl));
      final missResp = await missReq.close();
      expect(missResp.statusCode, HttpStatus.noContent);
      await missResp.drain<void>();

      final badTokenUrl = hitUrl.replaceFirst(
        RegExp(r'/t/[^/]+/'),
        '/t/badtoken/',
      );
      final badReq = await client.getUrl(Uri.parse(badTokenUrl));
      final badResp = await badReq.close();
      expect(badResp.statusCode, HttpStatus.notFound);
      await badResp.drain<void>();
    } finally {
      VectorBasemapLocalTileBridge.unregisterHandler('unit_test_tiles');
      client.close(force: true);
      HttpOverrides.global = savedOverrides;
    }
  });
}

class _StatefulOverlayProbe extends StatefulWidget {
  const _StatefulOverlayProbe({required this.onInit});
  final VoidCallback onInit;

  @override
  State<_StatefulOverlayProbe> createState() => _StatefulOverlayProbeState();
}

class _StatefulOverlayProbeState extends State<_StatefulOverlayProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) {
    // Must remain inside a valid MapCamera scope.
    MapCamera.of(context);
    return const SizedBox.shrink();
  }
}
