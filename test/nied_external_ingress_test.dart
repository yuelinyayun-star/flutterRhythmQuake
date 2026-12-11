import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/foreground_station_payload.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/nied_display_detection_frame.dart';
import 'package:flutterrhythmquake/services/nied_shadow_envelope.dart';
import 'package:flutterrhythmquake/services/sources/lmoni_image_service.dart';
import 'package:flutterrhythmquake/services/sources/nied_background_worker.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/nied_realtime_pipeline.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('external ingress uses the same native owner without network', () async {
    final fixtures =
        Directory('test/fixtures/nied_recovery')
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.gif'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(fixtures, isNotEmpty);
    final local = NiedRealtimePipeline(testMode: true);
    final candidate = NiedRealtimePipeline(externalIngress: true);
    final image = LmoniImageService()..start();
    List<NiedStation> rows = const [];
    final sub = image.stationStream.listen((stations) {
      if (stations != null) rows = stations;
    });
    NiedPipelineFrame? expected, actual;
    local.onFrame = (frame) => expected = frame;
    candidate.onFrame = (frame) => actual = frame;
    try {
      for (final pipeline in [local, candidate]) {
        await pipeline.start(
          source: 'lmoni',
          replay: const NiedReplayConfig.disabled(),
          sensitivity: 2,
          estimate: false,
        );
      }
      var revision = 40;
      for (final file in fixtures.take(4)) {
        final bytes = file.readAsBytesSync();
        final stamp = RegExp(r'(\d{14})').firstMatch(file.path)!.group(1)!;
        final time = DateTime.parse(
          '${stamp.substring(0, 8)}T${stamp.substring(8)}',
        );
        final received = time.toUtc();
        final scan = await NiedBackgroundWorker.instance.scanFrame(
          surfaceBytes: bytes,
          configs: image.backgroundScanConfigs,
          configSignature: image.backgroundScanConfigSignature,
        );
        image.processSampledFrame(
          scan!,
          surfaceGifBytes: bytes,
          dataTime: time,
          receivedAt: received,
        );
        await Future<void>.delayed(Duration.zero);
        expect(rows, isNotEmpty);
        final payload = ForegroundStationPayload.nied(
          rows,
          source: 'lmoni',
          includeTrackingHistory: false,
        );
        await local.injectGif(bytes, time, received);
        await candidate.acceptExternalFrame(payload, revision: ++revision);
        expect(actual!.ingressRevision, revision);
        expect(expected!.ingressRevision, isNull);
        expect(actual!.dataTime, expected!.dataTime);
        expect(actual!.layerSignature, expected!.layerSignature);
        expect(actual!.signals, expected!.signals);
        expect(actual!.history, expected!.history);
        final encoded = NiedDisplayFrame.encodeStations(
          actual!.stations,
          generation: 3,
          frameStampMicros: actual!.dataTime!.microsecondsSinceEpoch,
        );
        expect(encoded, isNotNull);
        final prepared = NiedDisplayFrame.decode(encoded!)!;
        expect(prepared.generation, 3);
        expect(
          prepared.frameStampMicros,
          expected!.dataTime!.microsecondsSinceEpoch,
        );
        expect(prepared.count, expected!.stations.length);
        final detection = NiedDisplayDetectionFrame.encode(
          actual!.detection,
          generation: prepared.generation,
          catalogueSignature: prepared.catalogueSignature,
          frameStampMicros: prepared.frameStampMicros,
        )!;
        expect(
          NiedShadowEnvelope.decode(
            NiedShadowEnvelope.encode(encoded, detection)!,
          ),
          isNotNull,
        );
        final mismatched = NiedDisplayDetectionFrame.encode(
          actual!.detection,
          generation: prepared.generation + 1,
          catalogueSignature: prepared.catalogueSignature,
          frameStampMicros: prepared.frameStampMicros,
        )!;
        expect(
          NiedShadowEnvelope.decode(
            NiedShadowEnvelope.encode(encoded, mismatched)!,
          ),
          isNull,
        );
      }
    } finally {
      candidate.dispose();
      local.dispose();
      await sub.cancel();
      image.stop();
      NiedBackgroundWorker.instance.stop();
    }
  });
}
