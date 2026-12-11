import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/nied_station_db.dart';
import 'package:flutterrhythmquake/models/station_history_frame.dart';
import 'package:flutterrhythmquake/services/native_replay_history_files_io.dart';
import 'package:flutterrhythmquake/services/foreground_station_payload.dart';
import 'package:flutterrhythmquake/services/nied_display_detection_frame.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/nied_shadow_envelope.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/services/sources/nied_realtime_pipeline.dart';
import 'package:latlong2/latlong.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Yahoo ordered real catalogue survives native external ingress', () async {
    // Bundled real Japanese station metadata; intensity string is a controlled
    // fixture, not captured Yahoo network data.
    final rows = NiedStationDb.stations.take(32).toList();
    final stations = List.generate(rows.length, (i) {
      final row = rows[i];
      return NiedStation(
        id: i,
        code: row['code'] as String,
        name: row['name'] as String,
        coordinate: LatLng(
          (row['lat'] as num).toDouble(),
          (row['lng'] as num).toDouble(),
        ),
        network: row['network'] as String,
        prefecture: row['pref'] as String,
        expireSeconds: NiedStation.kaExpireSeconds,
      );
    });
    final native = NiedRealtimePipeline(externalIngress: true);
    final directory = await Directory.systemTemp.createTemp('rq-yahoo-archive');
    final files = NativeReplayHistoryFiles(directory.path);
    NiedPipelineFrame? frame;
    native.onFrame = (value) => frame = value;
    try {
      await native.start(
        source: 'yahoo',
        replay: const NiedReplayConfig.disabled(),
        sensitivity: 2,
        estimate: false,
      );
      for (var i = 1; i <= 3; i++) {
        final stamp = DateTime.utc(2026, 12, 6, 12, 0, i);
        final receipt = stamp.add(const Duration(milliseconds: 257));
        final intensity = String.fromCharCodes(
          List<int>.generate(stations.length, (row) => 100 + (row + i) % 7),
        );
        for (var row = 0; row < stations.length; row++) {
          stations[row]
            ..lastUpdate = stamp
            ..lastDataTime = stamp
            ..lastReceivedAt = receipt
            ..update(intensity.codeUnitAt(row) - 100);
        }
        final payload = ForegroundStationPayload.nied(
          stations,
          source: 'yahoo',
          includeTrackingHistory: false,
        );
        await native
            .acceptExternalFrame(payload, revision: i)
            .timeout(const Duration(seconds: 5));
        final accepted = frame!;
        expect(accepted.source, 'yahoo');
        expect(accepted.ingressRevision, i);
        expect(accepted.dataTime, stamp);
        expect(
          accepted.stations.map((s) => s.lastReceivedAt),
          everyElement(receipt),
        );
        expect(
          accepted.stations.map((s) => s.id),
          List.generate(rows.length, (i) => i),
        );
        expect(
          accepted.stations.map((s) => s.code),
          rows.map((r) => r['code']),
        );
        expect(accepted.history['source'], 'yahoo');
        expect(accepted.history['detection'], isA<Map>());
        final archive = StationHistoryFrame(
          receivedAt: accepted.receivedAt,
          snapshot: accepted.history,
          originalJson: accepted.original,
        );
        final key =
            'test_station_nied_${archive.receivedAt.microsecondsSinceEpoch}';
        files.acceptFrame(key, archive.toMap());
        await files.flushPending();
        final reread = StationHistoryFrame.fromMap(await files.readFrame(key));
        expect(reread.receivedAt, accepted.receivedAt.toUtc());
        expect(reread.snapshot, accepted.history);
        final data = NiedDisplayFrame.encodeStations(
          accepted.stations,
          generation: 1,
          frameStampMicros: stamp.microsecondsSinceEpoch,
        )!;
        final display = NiedDisplayFrame.decode(data)!;
        expect(
          display.catalogueSignature,
          NiedDisplayFrame.signatureOf(stations),
        );
        final detection = NiedDisplayDetectionFrame.encode(
          accepted.detection,
          generation: display.generation,
          catalogueSignature: display.catalogueSignature,
          frameStampMicros: display.frameStampMicros,
        )!;
        final envelope = NiedShadowEnvelope.encode(
          data,
          detection,
          controlSequence: i,
        )!;
        expect(NiedShadowEnvelope.decode(envelope)!.$1, i);
      }
    } finally {
      native.dispose();
      files.dispose();
      await directory.delete(recursive: true);
    }
  });
}
