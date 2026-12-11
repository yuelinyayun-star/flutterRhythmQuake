import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:flutterrhythmquake/services/location_service.dart';
import 'package:flutterrhythmquake/widgets/map/gfs_wind_native.dart';
import 'package:flutterrhythmquake/widgets/map/user_location_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

const center = n.RenderedQueryGeometry.point(n.ScreenPoint(x: 320, y: 240));
typedef Sprite = ({ui.Image image, double pixelRatio, bool sdf});

class LocationWitness implements VectorBasemapGpuOverlayController {
  Map<String, FutureOr<Sprite> Function()>? sprites;
  Map<Symbol, dynamic>? call;
  @override
  dynamic noSuchMethod(Invocation i) {
    switch (i.memberName) {
      case #isDisposed:
      case #hasRegisteredImage:
        return false;
      case #ensureImages:
        sprites = (i.positionalArguments.single as Map).cast();
        return Future.value(true);
      case #upsertGeoJsonGroup:
        call = i.namedArguments;
        return Future.value(true);
      case #updateExistingLayersOnly:
        return Future.value(true);
      case #removeGroup:
        return Future<void>.value();
    }
    return super.noSuchMethod(i);
  }
}

Future<void> withNative(
  Future<void> Function(
    n.MapHandle map,
    n.RenderSessionHandle session,
    StyleControllerNative style,
    VectorBasemapGpuOverlayController ctl,
  )
  body,
) async {
  final rt = n.RuntimeHandle.create();
  final map = rt.createMap(
    n.MapOptions(
      initialExtent: const n.LogicalExtent(
        width: 640,
        height: 480,
        scaleFactor: 1,
      ),
    ),
  );
  await map.ready;
  final session = map.attachOffscreen(
    const n.OffscreenDescriptor(
      logicalSize: n.LogicalSize(width: 640, height: 480),
    ),
    const n.RenderSessionAttachOptions(driver: n.RenderDriverKind.coreWorker),
  );
  await session.ready;
  await map.setStyleJson({
    'version': 8,
    'sources': <String, dynamic>{},
    'layers': [
      {
        'id': 'bg',
        'type': 'background',
        'paint': {'background-color': '#202020'},
      },
    ],
  });
  final style = StyleControllerNative(map);
  await style.load();
  final ctl = VectorBasemapGpuOverlayController(style);
  var sequence = 0;
  final ticker = Timer.periodic(const Duration(milliseconds: 16), (_) {
    session.drainFrameResults();
    session.demandFrame(
      n.FrameDemand(flags: n.FrameDemandFlag.force, token: ++sequence),
    );
  });
  try {
    await body(map, session, style, ctl);
  } finally {
    ticker.cancel();
    ctl.markDisposed();
    session.release();
    map.release();
    rt.release();
  }
}

Future<void> waitUntil(bool Function() ok) async {
  for (var i = 0; i < 100; i++) {
    if (ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ok(), isTrue);
}

void main() {
  test('wind stroke matches the Flutter lateral fade after native AA', () {
    for (final dpr in [1.0, 1.25, 2.0, 3.0, 3.5]) {
      final stroke = VectorBasemapGpuOverlayController.windTrailStroke(dpr);
      final edge = stroke.width / 2 + .5 / dpr;
      final fade = stroke.blur + 1 / dpr;
      expect(edge, closeTo(1.2, 1e-9));
      expect(fade, closeTo(1.2, 1e-9));
      expect((edge - .6) / fade, closeTo(.5, 1e-9));
    }
  });
  testWidgets('Vulkan wind strip fades laterally to the background', (t) async {
    await t.runAsync(
      () => withNative((map, session, style, ctl) async {
        final renderer = GfsWindNativeRenderer(ctl, 'wind_lateral');
        renderer.setVisible(true);
        await renderer.start();
        try {
          await map.updateCamera(
            const n.CameraUpdate(
              mode: n.CameraUpdateMode.jump,
              camera: n.CameraOptions(center: n.LatLng(), zoom: 3),
            ),
          );
          var rows = <int>[];
          for (var attempt = 0; attempt < 10; attempt++) {
            await waitUntil(() => renderer.canSubmit);
            renderer.submit(
              Float64List.fromList([
                .485,
                .5 + .5 / 4096,
                .515,
                .5 + .5 / 4096,
                192,
                192,
              ]),
            );
            await Future<void>.delayed(const Duration(milliseconds: 160));
            final pixels = (await session.readTexture()).data;
            rows = [
              for (var y = 237; y <= 243; y++) pixels[(640 * y + 320) * 4],
            ];
            if (rows.reduce((a, b) => a > b ? a : b) > 100) break;
          }
          expect(rows[0], 32);
          expect(rows[6], 32);
          expect(rows[3], greaterThan(120));
          expect(rows[2], inInclusiveRange(33, rows[3] - 1));
          expect(rows[4], inInclusiveRange(33, rows[3] - 1));
          print('GFS_LATERAL_RGBA red sample rows [237..243]: $rows');
          final orig = style.sources['rq_src_wind_lateral'];
          renderer.setPixelRatio(2);
          expect(identical(style.sources['rq_src_wind_lateral'], orig), isTrue);
        } finally {
          renderer.dispose();
        }
      }),
    );
  });

  test('normalized wind tiles reach both sides of the date line only near the seam', () {
    final frame = Float64List.fromList([.9995, .49, 1.0005, .49, 175, 175]);
    expect(
      encodeGfsWindTile(frame, const n.CanonicalTileId(z: 3, x: 7, y: 3)),
      isNotEmpty,
    );
    expect(
      encodeGfsWindTile(frame, const n.CanonicalTileId(z: 3, x: 0, y: 3)),
      isNotEmpty,
    );
    expect(
      encodeGfsWindTile(frame, const n.CanonicalTileId(z: 3, x: 4, y: 3)),
      isEmpty,
    );
  });

  testWidgets(
    'native wind source replaces resident tiles and honors geographic Z slots',
    (t) async {
      await t.runAsync(
        () => withNative((map, session, style, ctl) async {
          final renderer = GfsWindNativeRenderer(ctl, 'wind_test');
          renderer.setVisible(true);
          try {
            Future<void> marker(
              String id,
              VectorBasemapGpuLayerSlot slot,
            ) async {
              expect(
                await ctl.upsertGeoJsonGroup(
                  groupId: id,
                  slot: slot,
                  data: ml.GeoJsonData.json({
                    'type': 'FeatureCollection',
                    'features': [
                      {
                        'type': 'Feature',
                        'geometry': {
                          'type': 'Point',
                          'coordinates': [0, 0],
                        },
                        'properties': <String, Object?>{},
                      },
                    ],
                  }),
                  buildLayers: (s) => [
                    ml.CircleStyleLayer(
                      id: id,
                      sourceId: s,
                      radius: const ml.Literal(2),
                    ),
                  ],
                ),
                isTrue,
              );
            }

            await marker('station_test', VectorBasemapGpuLayerSlot.stationDots);
            await renderer.start();
            await marker('label_test', VectorBasemapGpuLayerSlot.basemapLabels);
            const layer = 'rq_lyr_wind_test_trail';
            final ids = style.layers.map((layer) => layer.id).toList();
            expect(ids.indexOf('label_test'), lessThan(ids.indexOf(layer)));
            expect(ids.indexOf(layer), lessThan(ids.indexOf('station_test')));
            final options = n.RenderedFeatureQueryOptions(layerIds: [layer]);
            await map.updateCamera(
              const n.CameraUpdate(
                mode: n.CameraUpdateMode.jump,
                camera: n.CameraOptions(center: n.LatLng(), zoom: 3),
              ),
            );
            await waitUntil(() => renderer.canSubmit);
            Future<int> feed(double y) async {
              // Native tile subscriptions can arrive just after the first
              // subscription. Repost the same immutable frame until witnessed.
              for (var attempt = 0; attempt < 12; attempt++) {
                await waitUntil(() => renderer.canSubmit);
                renderer.submit(
                  Float64List.fromList([.485, y, .515, y, 190, 190]),
                );
                await waitUntil(() => renderer.canSubmit);
                await Future<void>.delayed(const Duration(milliseconds: 160));
                final count = (await session.queryRenderedFeatures(
                  center,
                  options: options,
                )).length;
                if ((count > 0) == (y == .5)) return count;
              }
              throw StateError('Wind frame not presented at latitude $y');
            }

            final a = await feed(.5), b = await feed(.52), c = await feed(.5);
            print('WIND_NATIVE center hits $a -> $b -> $c');
            expect(a, greaterThan(0));
            expect(b, 0);
            expect(c, greaterThan(0));
            // Two segments from the same particle at full life: CPU uses
            // vertices 192 -> 96 -> 0; the production native path samples
            // each interval at four positions into per-line MVT values.
            await waitUntil(() => renderer.canSubmit);
            renderer.submit(
              Float64List.fromList([
                .485,
                .5,
                .5,
                .5,
                192,
                96,
                .5,
                .5,
                .515,
                .5,
                96,
                0,
              ]),
            );
            await waitUntil(() => renderer.canSubmit);
            await Future<void>.delayed(const Duration(milliseconds: 450));
            final items = await session.queryRenderedFeatures(
              const n.RenderedQueryGeometry.box(
                n.ScreenBox(
                  min: n.ScreenPoint(),
                  max: n.ScreenPoint(x: 640, y: 480),
                ),
              ),
              options: options,
            );
            final values = {
              for (final item in items)
                if ((item.feature as Map)['properties'] case final Map p)
                  (p['a'] as num).toInt(),
            }.toList()..sort();
            expect(values, [12, 36, 60, 84, 108, 132, 156, 180]);
            debugPrint(
              'GFS_ALPHA native samples $values vs CPU vertex gradient [192,96,0]',
            );
            await map.updateCamera(
              const n.CameraUpdate(
                mode: n.CameraUpdateMode.jump,
                camera: n.CameraOptions(
                  center: n.LatLng(longitude: 179.9),
                  zoom: 5,
                ),
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 250));
            await waitUntil(() => renderer.canSubmit);
            renderer.submit(
              Float64List.fromList([.998, .5, 1.001, .5, 190, 190]),
            );
            await waitUntil(() => renderer.canSubmit);
            await Future<void>.delayed(const Duration(milliseconds: 450));
            expect(
              await session.queryRenderedFeatures(center, options: options),
              isNotEmpty,
            );
            renderer.setVisible(false);
            await Future<void>.delayed(const Duration(milliseconds: 400));
            expect(
              await session.queryRenderedFeatures(center, options: options),
              isEmpty,
            );
            renderer.dispose();
            await Future<void>.delayed(const Duration(milliseconds: 120));
            expect(style.layers[layer], isNull);
          } finally {
            renderer.dispose();
          }
        }),
      );
    },
  );

  testWidgets(
    'native location sprite retains original faint halo, bright ring and center',
    (t) async {
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      LocationService().setCurrentLatLng(0, 0);
      final w = LocationWitness();
      await t.pumpWidget(
        MaterialApp(
          home: FlutterMap(
            options: const MapOptions(
              initialCenter: LatLng(0, 0),
              initialZoom: 6,
            ),
            children: [
              VectorBasemapOverlayBackendScope(
                useNativeLayers: true,
                child: VectorBasemapGpuOverlayScope(
                  controller: w,
                  child: const UserLocationLayer(),
                ),
              ),
            ],
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 80));
      expect(
        find.byWidgetPredicate(
          (e) => e is CustomPaint && e.painter is UserLocationPainter,
        ),
        findsNothing,
      );
      final command = w.call!;
      expect(command[#slot], VectorBasemapGpuLayerSlot.userLocation);
      await t.runAsync(
        () => withNative((map, session, style, ctl) async {
          expect(await ctl.ensureImages(w.sprites!), isTrue);
          final layers =
              command[#buildLayers] as List<ml.StyleLayer> Function(String);
          expect(
            await ctl.upsertGeoJsonGroup(
              groupId: command[#groupId] as String,
              slot: VectorBasemapGpuLayerSlot.userLocation,
              data: command[#data] as ml.GeoJsonData,
              buildLayers: layers,
            ),
            isTrue,
          );
          await map.updateCamera(
            const n.CameraUpdate(
              mode: n.CameraUpdateMode.jump,
              camera: n.CameraOptions(center: n.LatLng(), zoom: 6),
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 650));
          final pix = (await session.readTexture()).data;
          int red(int radius) => pix[(240 * 640 + 320 + radius) * 4];
          final values = [
            for (final r in [0, 10, 13, 14, 15, 16, 18]) red(r),
          ];
          print('LOCATION_NATIVE red [0,10,13,14,15,16,18] = $values');
          expect(red(0), greaterThan(230));
          expect(red(10), greaterThan(red(18)));
          expect(
            red(15),
            greaterThan(red(18)),
            reason: '16dp halo survives past the 14dp ring',
          );
          expect(
            values.sublist(2, 4).reduce((a, b) => a > b ? a : b),
            greaterThan(red(10)),
          );
        }),
      );
    },
  );
}
