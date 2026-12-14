import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/sources/fan_radar_service.dart';
import 'package:flutterrhythmquake/widgets/map/fan_radar_layer.dart';
import 'package:flutterrhythmquake/services/sources/fan_satellite_cloud_service.dart';
import 'package:flutterrhythmquake/services/sources/nsmc_satellite_cloud_service.dart';
import 'package:flutterrhythmquake/widgets/map/fan_satellite_cloud_layer.dart';
import 'package:flutterrhythmquake/widgets/map/nsmc_satellite_cloud_layer.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

class _RecordingGpu implements VectorBasemapGpuOverlayController {
  final calls =
      <
        ({
          String group,
          Uint8List bytes,
          ml.LngLatQuad quad,
          double opacity,
          VectorBasemapGpuLayerSlot slot,
        })
      >[];
  final removed = <String>[];

  @override
  bool get isDisposed => false;

  @override
  Future<bool> upsertProjectedImageFrame({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required Uint8List bytes,
    required ml.LngLatQuad coordinates,
    required double opacity,
    ml.RasterResampling resampling = ml.RasterResampling.linear,
  }) async {
    calls.add((
      group: groupId,
      bytes: bytes,
      quad: coordinates,
      opacity: opacity,
      slot: slot,
    ));
    return true;
  }

  @override
  Future<void> removeGroup(String groupId) async {
    removed.add(groupId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final fixture in [
    (
      name: 'national radar',
      file: 'test/fixtures/cma_radar/ACHN_QREF_20260921_221200.png',
      sw: const LatLng(12.316339, 69.64609),
      ne: const LatLng(54.376029, 140.209411),
    ),
    (
      name: 'hourly precipitation',
      file: 'test/radar_fixtures/prec_2026120920.png',
      sw: const LatLng(18, 73),
      ne: const LatLng(55, 136),
    ),
  ]) {
    testWidgets(
      '${fixture.name} uses native projected tiles without resubmitting on rebuild',
      (tester) async {
        final controller = _RecordingGpu();
        final bytes = File(fixture.file).readAsBytesSync();
        final data = ByteData.sublistView(bytes);
        final frame = FanRadarFrame(
          time: DateTime.utc(2026, 12, 9),
          southWest: fixture.sw,
          northEast: fixture.ne,
          width: data.getUint32(16),
          height: data.getUint32(20),
          imageBytes: bytes,
        );

        Future<void> pump(FanRadarFrame? value) => tester.pumpWidget(
          VectorBasemapGpuOverlayScope(
            controller: controller,
            child: FanRadarLayer(frame: value),
          ),
        );
        await pump(frame);
        await pump(frame);
        final upload = controller.calls.single;
        expect(upload.bytes, same(bytes));
        expect(upload.slot, VectorBasemapGpuLayerSlot.weatherRaster);
        expect(upload.opacity, 0.60);
        expect(upload.quad.topLeft.lon, fixture.sw.longitude);
        expect(upload.quad.topLeft.lat, fixture.ne.latitude);
        expect(upload.quad.topRight.lon, fixture.ne.longitude);
        expect(upload.quad.bottomRight.lat, fixture.sw.latitude);
        expect(find.byType(OverlayImageLayer), findsNothing);
        await pump(null);
        expect(controller.removed, [upload.group]);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'FAN satellite submits its delivered rectangle to projected tiles',
    (tester) async {
      final controller = _RecordingGpu();
      final bytes = Uint8List.fromList([1]);
      final frame = FanSatelliteCloudFrame(
        time: DateTime.utc(2026, 12, 9),
        southWest: const LatLng(5, 65),
        northEast: const LatLng(60, 150),
        imageBytes: bytes,
      );
      await tester.pumpWidget(
        VectorBasemapGpuOverlayScope(
          controller: controller,
          child: FanSatelliteCloudLayer(frame: frame),
        ),
      );
      final upload = controller.calls.single;
      expect(upload.bytes, same(bytes));
      expect(upload.opacity, .72);
      expect(upload.quad.bottomLeft.lon, 65);
      expect(upload.quad.bottomLeft.lat, 5);
      expect(upload.quad.topRight.lon, 150);
      expect(upload.quad.topRight.lat, 60);
      expect(find.byType(OverlayImageLayer), findsNothing);
    },
  );

  testWidgets(
    'NSMC global image uses projected world bounds and an empty frame never mounts the Flutter layer',
    (tester) async {
      final controller = _RecordingGpu();
      final bytes = Uint8List.fromList([1]);
      Future<void> pump(Uint8List image) => tester.pumpWidget(
        VectorBasemapGpuOverlayScope(
          controller: controller,
          child: NsmcSatelliteCloudLayer(
            frame: NsmcSatelliteCloudFrame(
              time: DateTime.utc(2026, 12, 9),
              imageBytes: image,
            ),
          ),
        ),
      );
      await pump(bytes);
      final upload = controller.calls.single;
      expect(upload.bytes, same(bytes));
      expect(upload.opacity, .72);
      expect(upload.quad.topLeft.lon, -180);
      expect(upload.quad.topRight.lon, 180);
      expect(
        upload.quad.topLeft.lat,
        NsmcSatelliteCloudService.mercatorLatitude,
      );
      expect(
        upload.quad.bottomLeft.lat,
        -NsmcSatelliteCloudService.mercatorLatitude,
      );
      await pump(Uint8List(0));
      expect(find.byType(MobileLayerTransformer), findsNothing);
      expect(controller.removed, [upload.group]);
      expect(tester.takeException(), isNull);
    },
  );
}
