import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:flutterrhythmquake/models/weather_alert_map_item.dart';
import 'package:flutterrhythmquake/widgets/map/weather_alert_map_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

typedef Sprite = ({ui.Image image, double pixelRatio, bool sdf});

class Witness implements VectorBasemapGpuOverlayController {
  final polygonCalls = <Map<Symbol, dynamic>>[];
  int get polys => polygonCalls.length;
  final removals = <String>[];
  final calls = <Map<Symbol, dynamic>>[];
  final images = <String, FutureOr<Sprite> Function()>{};
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #isDisposed || i.memberName == #hasRegisteredImage)
      return false;
    if (i.memberName == #removeGroup) {
      removals.add(i.positionalArguments.single as String);
      return Future<void>.value();
    }
    if (i.memberName == #ensureImages) {
      images.addAll(
        (i.positionalArguments.single as Map)
            .cast<String, FutureOr<Sprite> Function()>(),
      );
      return Future.value(true);
    }
    if (i.memberName == #upsertGeoJsonGroup) {
      if ((i.namedArguments[#groupId] as String).startsWith('walert_bdg_'))
        calls.add(i.namedArguments);
      if ((i.namedArguments[#groupId] as String).startsWith('walert_poly_'))
        polygonCalls.add(i.namedArguments);
      return Future.value(true);
    }
    return super.noSuchMethod(i);
  }
}

void main() {
  final folder = Directory('build/cut18-b4-windows-audit')
    ..createSync(recursive: true);
  final rows = jsonDecode(
    File('test/fixtures/cut18_weather_badges/alarmMap-sample.json')
        .readAsStringSync(),
  )['rows'];
  final fixtures = [
    for (final row in rows) WeatherAlertMapItem.fromRawList(row)!,
  ];
  testWidgets('real alert CPU image vs production native symbol readback', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(640, 480));
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetDevicePixelRatio);
    await t.runAsync(() async {
      final loaders = {
        'MPLUSRounded1c': 'assets/fonts/MPLUSRounded1c-Bold.ttf',
        'JetBrainsMono': 'assets/fonts/JetBrainsMono-Variable.ttf',
      };
      for (final e in loaders.entries) {
        final loader = FontLoader(e.key)
          ..addFont(
            Future.value(ByteData.sublistView(File(e.value).readAsBytesSync())),
          );
        await loader.load();
      }
    });
    for (var idx = 0; idx < fixtures.length; idx++) {
      final a = fixtures[idx];
      final alert = WeatherAlertMapItem(
        id: a.id,
        aid: a.aid,
        areaName: a.areaName,
        title: a.title,
        fileId: a.fileId,
        center: a.center,
        signalType: a.signalType,
        signalLevel: a.signalLevel,
        typeCode: a.typeCode,
        levelCode: a.levelCode,
        polygons: const [],
      );
      final zooms = idx == 0
          ? [3.5, 7.0, 9.0]
          : idx == 1
          ? [4.99, 5.0, 5.01]
          : [6.79, 6.8, 6.81, 9.0];
      final p = Witness();
      Widget host(double z, bool sel, {Witness? ctrl, Key? key}) {
        Widget body = WeatherAlertMapLayer(
          alerts: [alert],
          selectedAlert: sel ? alert : null,
        );
        if (ctrl != null)
          body = VectorBasemapGpuOverlayScope(controller: ctrl, child: body);
        return MaterialApp(
          home: RepaintBoundary(
            key: key,
            child: ColoredBox(
              color: const Color(0xff304050),
              child: FlutterMap(
                key: UniqueKey(),
                options: MapOptions(
                  initialCenter: alert.center,
                  initialZoom: z,
                  backgroundColor: const Color(0xff304050),
                ),
                children: [body],
              ),
            ),
          ),
        );
      }

      for (final sel in [false, true]) {
        await t.pumpWidget(host(7, sel, ctrl: p));
        await t.pump();
        await t.pump(const Duration(milliseconds: 25));
        final call = p.calls.last;
        final frames = <String, n.RenderedFeatureQueryOptions>{};
        final result = await t.runAsync(() async {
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
            const n.RenderSessionAttachOptions(
              driver: n.RenderDriverKind.coreWorker,
            ),
          );
          await session.ready;
          await map.setStyleJson({
            'version': 8,
            'sources': <String, dynamic>{},
            'layers': [
              {
                'id': 'bg',
                'type': 'background',
                'paint': {'background-color': '#304050'},
              },
            ],
          });
          final st = StyleControllerNative(map);
          await st.load();
          final c = VectorBasemapGpuOverlayController(st);
          final id = call[#groupId] as String;
          var seq = 0;
          final ticker = Timer.periodic(const Duration(milliseconds: 20), (_) {
            session.drainFrameResults();
            session.demandFrame(
              n.FrameDemand(flags: n.FrameDemandFlag.force, token: ++seq),
            );
          });
          try {
            expect(await c.ensureImages(p.images), isTrue);
            final layers =
                call[#buildLayers] as List<ml.StyleLayer> Function(String);
            expect(
              await c.upsertGeoJsonGroup(
                groupId: id,
                slot: call[#slot] as VectorBasemapGpuLayerSlot,
                data: call[#data] as ml.GeoJsonData,
                buildLayers: layers,
              ),
              isTrue,
            );
            final options = n.RenderedFeatureQueryOptions(
              layerIds: [for (final l in layers('x')) l.id],
            );
            for (final z in zooms) {
              await map.updateCamera(
                n.CameraUpdate(
                  mode: n.CameraUpdateMode.jump,
                  camera: n.CameraOptions(
                    center: n.LatLng(
                      latitude: a.center.latitude,
                      longitude: a.center.longitude,
                    ),
                    zoom: z - 1,
                  ),
                ),
              );
              await Future<void>.delayed(const Duration(milliseconds: 340));
              final hits = await session.queryRenderedFeatures(
                const n.RenderedQueryGeometry.point(
                  n.ScreenPoint(x: 320, y: 240),
                ),
                options: options,
              );
              final out = await session.readTexture();
              expect(out.data.length, 640 * 480 * 4);
              final name = 'r${idx}-s${sel ? 1 : 0}-z$z';
              File('${folder.path}/$name.gpu.rgba').writeAsBytesSync(out.data);
              print(
                'BADGE $name ${a.signalType}${a.signalLevel} CPU-visible=${alert.isIconVisibleAtZoom(z)} GPU-hits=${hits.length}',
              );
            }
            return true;
          } finally {
            ticker.cancel();
            c.markDisposed();
            session.release();
            map.release();
            rt.release();
          }
        });
        expect(result, isTrue);
        for (final z in zooms) {
          final key = GlobalKey();
          await t.pumpWidget(host(z, sel, key: key));
          await t.pump();
          final frame =
              key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = frame.toImageSync(pixelRatio: 1);
          final png = await t.runAsync(
            () => image.toByteData(format: ui.ImageByteFormat.png),
          );
          expect(png, isNotNull);
          File('${folder.path}/r${idx}-s${sel ? 1 : 0}-z$z.cpu.png')
              .writeAsBytesSync(png!.buffer.asUint8List());
          image.dispose();
        }
      }
    }
  }, timeout: const Timeout(Duration(seconds: 100)));

  testWidgets('same-ID warning geometry updates its resident source only', (
    t,
  ) async {
    final a = fixtures.first;
    final witness = Witness();
    final ctl = MapController();
    Widget host(
      List<WeatherAlertMapItem> alerts, {
      WeatherAlertMapItem? selected,
    }) => MaterialApp(
      home: FlutterMap(
        mapController: ctl,
        options: MapOptions(initialCenter: a.center, initialZoom: 7),
        children: [
          VectorBasemapOverlayBackendScope(
            useNativeLayers: true,
            child: VectorBasemapGpuOverlayScope(
              controller: witness,
              child: WeatherAlertMapLayer(
                alerts: alerts,
                selectedAlert: selected,
              ),
            ),
          ),
        ],
      ),
    );
    WeatherAlertMapItem clone(List<List<LatLng>> rings) => WeatherAlertMapItem(
      id: a.id,
      aid: a.aid,
      areaName: a.areaName,
      title: a.title,
      fileId: a.fileId,
      center: a.center,
      signalType: a.signalType,
      signalLevel: a.signalLevel,
      typeCode: a.typeCode,
      levelCode: a.levelCode,
      polygons: rings,
    );
    Future<void> show(
      List<WeatherAlertMapItem> alerts, {
      WeatherAlertMapItem? selected,
    }) async {
      await t.pumpWidget(host(alerts, selected: selected));
      await t.pump(const Duration(milliseconds: 30));
    }

    Map geometry(Map<Symbol, dynamic> call) =>
        ((call[#data] as ml.GeoJsonData).toJson()['features'] as List)
                .first['geometry']
            as Map;
    final rings = a.polygons.map((r) => r.toList()).toList();
    final v = rings.first.first;
    await show([a]);
    expect(witness.polys, 1);
    final before = witness.polygonCalls.single;
    final initialBadges = witness.calls.length;
    expect(initialBadges, 1);
    await show([clone(rings)]);
    expect(witness.polys, 1, reason: 'new equal lists must remain a no-op');
    rings.first[0] = LatLng(v.latitude, v.longitude + .005);
    final changed = clone(rings);
    await show([changed]);
    expect(witness.polys, 2);
    final vertexEdit = witness.polygonCalls.last;
    expect(vertexEdit[#groupId], before[#groupId]);
    expect(vertexEdit[#rebuildLayers], isNot(true));
    expect(geometry(vertexEdit)['coordinates'][0][0], [
      v.longitude + .005,
      v.latitude,
    ]);
    expect(
      witness.calls.length,
      initialBadges,
      reason: 'a vertex edit does not republish the badge',
    );
    rings.first[0] = v;
    await show([changed]);
    expect(
      witness.polys,
      3,
      reason: 'input-list reuse must not alias the last GPU snapshot',
    );
    expect(geometry(witness.polygonCalls.last), geometry(before));
    expect(witness.calls.length, initialBadges);
    await show([a], selected: a);
    expect(witness.polys, 4);
    expect(
      ((witness.polygonCalls.last[#data] as ml.GeoJsonData).toJson()['features']
              as List)
          .first['properties']['sel'],
      1,
    );
    await show([]);
    expect(witness.removals, contains(before[#groupId]));
    await show([a]);
    expect(witness.polys, 5);

    // Replay the exact production groups in the real native renderer. Shift
    // copies of the archive's geometry, not the source fixture, out of view.
    final distance = a.polygons
        .expand((r) => r)
        .fold<double>(
          0,
          (d, p) => (p.longitude - a.center.longitude).abs() > d
              ? (p.longitude - a.center.longitude).abs()
              : d,
        );
    final translated = clone([
      for (final r in a.polygons)
        [for (final p in r) LatLng(p.latitude, p.longitude + distance + 10)],
    ]);
    await show([translated]);
    final moved = witness.polygonCalls.last;
    expect(moved[#groupId], before[#groupId]);
    final matched = await t.runAsync(() async {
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
        const n.RenderSessionAttachOptions(
          driver: n.RenderDriverKind.coreWorker,
        ),
      );
      await session.ready;
      await map.setStyleJson({
        'version': 8,
        'sources': <String, dynamic>{},
        'layers': [
          {
            'id': 'bg',
            'type': 'background',
            'paint': {'background-color': '#304050'},
          },
        ],
      });
      final st = StyleControllerNative(map);
      await st.load();
      final c = VectorBasemapGpuOverlayController(st);
      var seq = 0;
      final ticker = Timer.periodic(const Duration(milliseconds: 20), (_) {
        session.drainFrameResults();
        session.demandFrame(
          n.FrameDemand(flags: n.FrameDemandFlag.force, token: ++seq),
        );
      });
      try {
        await map.updateCamera(
          n.CameraUpdate(
            mode: n.CameraUpdateMode.jump,
            camera: n.CameraOptions(
              center: n.LatLng(
                latitude: a.center.latitude,
                longitude: a.center.longitude,
              ),
              zoom: 8,
            ),
          ),
        );
        Future<Uint8List> frame(Map<Symbol, dynamic> call) async {
          expect(
            await c.upsertGeoJsonGroup(
              groupId: call[#groupId] as String,
              slot: call[#slot] as VectorBasemapGpuLayerSlot,
              data: call[#data] as ml.GeoJsonData,
              buildLayers:
                  call[#buildLayers] as List<ml.StyleLayer> Function(String),
            ),
            isTrue,
          );
          await Future<void>.delayed(const Duration(milliseconds: 560));
          final out = await session.readTexture();
          expect(out.data.length, 640 * 480 * 4);
          return Uint8List.fromList(out.data);
        }

        final original = await frame(before);
        final outside = await frame(moved);
        final restored = await frame(before);
        int paintPixels(Uint8List pixels) {
          var count = 0;
          for (var i = 0; i < pixels.length; i += 4) {
            if (pixels[i] != outside[0] ||
                pixels[i + 1] != outside[1] ||
                pixels[i + 2] != outside[2])
              count++;
          }
          return count;
        }

        final counts = [
          paintPixels(original),
          paintPixels(outside),
          paintPixels(restored),
        ];
        print('WARNING_POLYGON_GPU_PIXELS $counts');
        expect(counts[0], greaterThan(0));
        expect(counts[1], 0);
        expect(restored, orderedEquals(original));
        return true;
      } finally {
        ticker.cancel();
        c.markDisposed();
        session.release();
        map.release();
        rt.release();
      }
    });
    expect(matched, isTrue);
  });
}
