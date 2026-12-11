import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/foreground_station_payload.dart';
import 'package:flutterrhythmquake/services/sources/lmoni_image_service.dart';
import 'package:flutterrhythmquake/services/sources/native_nied_detection_owner.dart';
import 'package:flutterrhythmquake/services/sources/nied_source_estimation_worker.dart';
import 'package:flutterrhythmquake/services/sources/shake_detection_service.dart';

import 'support/nied_replay_fixture.dart';

Object? comparable(NiedSourceEstimationResult? value) {
  if (value == null) return null;
  final d = value.detection;
  final event = value.event;
  final e = event?.estimate;
  return [
    d.detectorId,
    d.sourceId,
    d.eventId,
    d.state,
    d.observedAt,
    d.startedAt,
    d.updatedAt,
    d.endedAt,
    d.maxIntensity,
    d.detectionScore,
    d.memberStationIds,
    d.reasonCodes,
    if (event != null)
      [
        event.eventId,
        event.stageName,
        event.updatedAt,
        event.maxShindo,
        event.stationRecords.keys.toList(),
        event.metadata['estimate_revision'],
      ],
    if (e != null)
      [
        e.latitude,
        e.longitude,
        e.depthKm,
        e.magnitude,
        e.originTime,
        e.confidence,
        e.supportingStationCount,
        e.method,
      ],
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('non-Rust compatibility does not take hosted compact path', () async {
    final worker = NiedSourceEstimationWorker();
    addTearDown(worker.dispose);
    final time = DateTime.utc(2026, 6, 10);
    expect(
      await worker.processHostedStations(const [], observedAt: time),
      isNotNull,
    );
    expect(
      await worker.processHostedStations(const [], observedAt: time),
      isNotNull,
    );
    expect(worker.diagnostics['hostedSrevFrames'], 0);
  });

  test('51 raw GIF frames: hosted compact native worker equals packed worker', () async {
    final dir = workspaceDirectory('tmp/captures/20260610_180130_jst_nara_m36');
    if (!dir.existsSync() || !NativeNiedDetectionOwner.supported) {
      markTestSkipped('Original Nara GIFs and station_core required');
      return;
    }
    final direct = NiedSourceEstimationWorker(useSrevHyp: true);
    final packed = NiedSourceEstimationWorker(useSrevHyp: true);
    final image = LmoniImageService()..start();
    final detector = ShakeDetectionService()..setSensitivity(2);
    addTearDown(() {
      detector.reset(detachStations: true);
      image.stop();
      direct.dispose();
      packed.dispose();
    });
    int directUs = 0, packedUs = 0, frames = 0, events = 0;
    for (var second = 20; second <= 70; second++) {
      final time = DateTime(2026, 6, 10, 18, 1, second);
      final path = File(
        '${dir.path}/${formatNiedTimeKey(time)}.lmoni.jma_s.gif',
      );
      final input = await decodeNiedGifFile(path);
      expect(input, isNotNull, reason: path.path);
      final stream = image.stationStream.firstWhere((s) => s != null);
      image.processPixels(input!.packedRgb, dataTime: time, receivedAt: time);
      final payload = ForegroundStationPayload.nied(
        (await stream)!,
        source: 'lmoni',
        includeTrackingHistory: false,
      );
      final raw = jsonDecode(jsonEncode(payload)) as Map<String, dynamic>;
      final stations = ForegroundStationPayload.decodeNied(raw['stations']);
      expect(stations, isNotEmpty);
      detector.setStations(stations, background: true);
      detector.processUpdate(background: true);
      // Exercise packed -> compact -> packed -> compact within the same worker,
      // without changing real source inputs.
      final compatibilityBoundary = second == 45;
      final timer = Stopwatch()..start();
      final a = compatibilityBoundary
          ? direct.processStations(stations, observedAt: time)
          : direct.processHostedStations(stations, observedAt: time);
      timer.stop();
      if (second != 20 && !compatibilityBoundary) {
        directUs += timer.elapsedMicroseconds;
      }
      timer.reset();
      timer.start();
      final b = packed.processStations(stations, observedAt: time);
      timer.stop();
      if (second != 20 && !compatibilityBoundary) {
        packedUs += timer.elapsedMicroseconds;
      }
      // The workers must see the frame as submitted, not subsequent edits.
      stations.first.level = stations.first.level == 20 ? -1 : 20;
      final left = await a;
      final right = await b;
      expect(left, isNotNull);
      expect(
        comparable(left),
        comparable(right),
        reason: time.toIso8601String(),
      );
      if (left?.event != null) events++;
      frames++;
    }
    expect(frames, 51);
    expect(direct.diagnostics['hostedSrevFrames'], 49);
    expect(packed.diagnostics['hostedSrevFrames'], 0);
    // Timings describe the test machine; do not use them as hard thresholds.
    print(
      'NIED_HOSTED_COMPACT frames=$frames events=$events '
      'eligible=49 directTotalUs=$directUs packedTotalUs=$packedUs '
      'maxDirectUs=${direct.diagnostics['maxHostedSrevSubmitUs']}',
    );
  }, timeout: const Timeout(Duration(minutes: 4)));
}
