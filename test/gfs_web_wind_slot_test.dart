import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native/src/style_controller.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as n;

void main() {
  test(
    'browser wind has a tracked slot anchor and detaches exactly once',
    () async {
      final runtime = n.RuntimeHandle.create();
      addTearDown(runtime.release);
      final map = runtime.createMap(
        const n.MapOptions(
          initialExtent: n.LogicalExtent(width: 32, height: 32, scaleFactor: 1),
        ),
      );
      await map.ready;
      addTearDown(map.release);
      await map.setStyleJson({
        'version': 8,
        'sources': <String, dynamic>{},
        'layers': [
          {'id': 'bg', 'type': 'background'},
        ],
      });
      final style = StyleControllerNative(map);
      await style.load();
      final controller = VectorBasemapGpuOverlayController(style);
      addTearDown(controller.markDisposed);

      Future<bool> put(String group, VectorBasemapGpuLayerSlot slot) =>
          controller.upsertGeoJsonGroup(
            groupId: group,
            slot: slot,
            data: const ml.GeoJsonData.json({
              'type': 'FeatureCollection',
              'features': [],
            }),
            buildLayers: (source) => [
              ml.CircleStyleLayer(id: group, sourceId: source),
            ],
          );
      expect(
        await put('radar_above', VectorBasemapGpuLayerSlot.weatherRaster),
        isTrue,
      );
      var mounts = 0, removals = 0;
      Future<bool> mount() => controller.mountWebWindLayer(
        layerId: 'wind',
        addLayer: (below) {
          mounts++;
          expect(below, 'radar_above');
        },
        removeLayer: () => removals++,
      );
      expect(await mount(), isTrue);
      expect(await mount(), isFalse);
      expect(mounts, 1);
      expect(
        await put('labels_below', VectorBasemapGpuLayerSlot.basemapLabels),
        isTrue,
      );
      expect(style.layers.map((layer) => layer.id), [
        'bg',
        'labels_below',
        'wind_slot_anchor',
        'radar_above',
      ]);
      await controller.removeWebWindLayer('wind');
      expect(style.layers['wind_slot_anchor'], isNull);
      expect(removals, 1);
      await controller.removeWebWindLayer('wind');
      expect(removals, 1);
      expect(await mount(), isTrue);
      controller.markDisposed();
      expect(removals, 2);
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );
}
