import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;
import 'package:maplibre_native/src/style_controller.dart';
import 'support/cut16_volcano_sites_extra.dart';
import 'package:flutterrhythmquake/widgets/map/volcano_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

class ImageStyle extends Fake implements ml.StyleController {
  final uploaded = <String, ({String asset, double pixelRatio})>{};
  @override
  Future<void> addImageFromAssets({
    required String id,
    required String asset,
    double pixelRatio = 1,
    ml.StyleImageOptions options = const ml.StyleImageOptions(),
  }) async {
    await rootBundle.load(asset);
    uploaded[id] = (asset: asset, pixelRatio: pixelRatio);
  }
}

class Spy extends VectorBasemapGpuOverlayController {
  Spy(super.style);
  late List feats;
  late List expr;
  late ml.GeoJsonData captured;
  late List<ml.StyleLayer> Function(String) makeLayers;
  @override
  Future<bool> upsertGeoJsonGroup({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required ml.GeoJsonData data,
    required List<ml.StyleLayer> Function(String) buildLayers,
    VectorBasemapGpuLayerSlot Function(ml.StyleLayer)? layerSlot,
    String? traceLabel,
    void Function(List<ml.StyleLayer>)? updateExistingLayers,
    bool rebuildLayers = false,
  }) async {
    expect(slot, VectorBasemapGpuLayerSlot.volcanoIcons);
    captured = data;
    makeLayers = buildLayers;
    feats = data.toJson()['features'] as List;
    expr =
        (buildLayers('real').single as ml.SymbolStyleLayer).iconSize!.toJson()
            as List;
    return true;
  }
}

void main() {
  testWidgets(
    'real 117 sites mount native symbol with Sakurajima Lv3 anchor, scaling and atlas registration',
    (t) async {
      final scene = await t.runAsync(cut16VolcanoSites);
      final child = scene!.child as VolcanoLayer;
      expect(child.sites.length, 117);
      final style = ImageStyle();
      final ctrl = Spy(style);
      await t.pumpWidget(
        MaterialApp(
          home: FlutterMap(
            options: const MapOptions(
              initialCenter: LatLng(31.593, 130.657),
              initialZoom: 8,
            ),
            children: [
              VectorBasemapOverlayBackendScope(
                useNativeLayers: true,
                child: VectorBasemapGpuOverlayScope(
                  controller: ctrl,
                  child: child,
                ),
              ),
            ],
          ),
        ),
      );
      await t.runAsync(() async {
        for (
          var i = 0;
          i < 150 && !ctrl.hasRegisteredImage('rq_vol_Lv3.png');
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await t.pumpAndSettle();
      expect(ctrl.hasRegisteredImage('rq_vol_Lv3.png'), isTrue);
      expect(
        style.uploaded['rq_vol_Lv3.png']!.asset,
        'assets/images/volcano/Lv3.png',
      );
      expect(ctrl.feats.length, 117);
      final f = ctrl.feats.singleWhere(
        (f) => f['geometry']['coordinates'].toString() == '[130.657, 31.593]',
      );
      expect(f['properties']['img'], 'rq_vol_Lv3.png');
      expect(f['properties']['sk'], 3);
      expect(f['properties']['s'], closeTo(19 / 15, 1e-10));
      final x = ctrl.expr;
      expect(x.take(3).toList(), [
        'interpolate',
        ['linear'],
        ['zoom'],
      ]);
      expect(x[4], [
        '*',
        ['get', 's'],
        0.6,
      ]);
      expect(x[6], [
        '*',
        ['get', 's'],
        1.25,
      ]);
      for (final multiplier in [1.0, 19 / 15]) {
        for (final z in [-2.0, (x[3] + x[5]) / 2 as double, 18.0]) {
          final t = ((z - x[3]) / (x[5] - x[3])).clamp(0, 1);
          final v = (x[4][2] * (1 - t) + x[6][2] * t) * multiplier;
          expect(
            v,
            closeTo(
              (z < 0
                      ? 0.6
                      : z > 10
                      ? 1.25
                      : 0.925) *
                  multiplier,
              1e-9,
            ),
          );
        }
      }
      final rendered = await t.runAsync(() async {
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
          'layers': [],
        });
        final nativeStyle = StyleControllerNative(map);
        await nativeStyle.load();
        final native = VectorBasemapGpuOverlayController(nativeStyle);
        var seq = 0;
        final ticker = Timer.periodic(const Duration(milliseconds: 20), (_) {
          session.drainFrameResults();
          session.demandFrame(
            n.FrameDemand(flags: n.FrameDemandFlag.force, token: ++seq),
          );
        });
        try {
          expect(
            await native.ensureAssetImages({
              for (final e in style.uploaded.entries) e.key: e.value,
            }),
            isTrue,
          );
          expect(
            await native.upsertGeoJsonGroup(
              groupId: 'volcanoRegression',
              slot: VectorBasemapGpuLayerSlot.volcanoIcons,
              data: ctrl.captured,
              buildLayers: ctrl.makeLayers,
            ),
            isTrue,
          );
          final options = n.RenderedFeatureQueryOptions(
            layerIds: [ctrl.makeLayers('unused').single.id],
          );
          for (final z in [1.6, 2.8, 8.0]) {
            await map.updateCamera(
              n.CameraUpdate(
                mode: n.CameraUpdateMode.jump,
                camera: n.CameraOptions(
                  center: const n.LatLng(latitude: 31.593, longitude: 130.657),
                  zoom: z,
                ),
              ),
            );
            await Future<void>.delayed(const Duration(milliseconds: 600));
            final hits = await session.queryRenderedFeatures(
              const n.RenderedQueryGeometry.point(
                n.ScreenPoint(x: 320, y: 240),
              ),
              options: options,
            );
            print('VOLCANO_NATIVE zoom=$z hits=${hits.length}');
            expect(hits, isNotEmpty);
          }
          return true;
        } finally {
          ticker.cancel();
          native.markDisposed();
          session.release();
          map.release();
          rt.release();
        }
      });
      expect(rendered, isTrue);
    },
  );
}
