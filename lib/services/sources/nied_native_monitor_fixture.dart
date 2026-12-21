// Explicit test-only adapter for NiedMonitorService. No HTTP client, timer,
// per-layer requests, PNG/GIF parser, detector or record writer belongs here.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../models/nied_scan_positions.dart';
import '../../models/nied_station_db.dart';
import 'native_station_runtime.dart';

final class NiedNativeMonitorFixture {
  NiedNativeMonitorFixture({
    required this.port,
    required this.automatic,
    this.orderedPrepared = false,
    this.detection = false,
    this.detectionArchive = false,
    this.journalRoot,
    DateTime Function()? now,
    this.elapsed,
  }) : _now = now ?? DateTime.now {
    if (!kDebugMode ||
        kIsWeb ||
        !Platform.isWindows ||
        !NativeStationRuntime.supported ||
        port < 1024 ||
        port > 65535) {
      throw UnsupportedError('Windows debug NIED loopback fixture only');
    }
  }

  final int port;
  final bool automatic;
  final bool orderedPrepared;
  final bool detection;
  final bool detectionArchive;
  final String? journalRoot;
  Map<String, int>? _archiveTicket;
  int _sensitivity = 2;
  bool _solve = false;
  final DateTime Function() _now;
  final Duration Function()? elapsed;
  final Stopwatch _clock = Stopwatch();
  final NativeStationRuntime _runtime = NativeStationRuntime();
  final StreamController<Map<String, dynamic>> _frames =
      StreamController.broadcast();
  Stream<Map<String, dynamic>> get frames => _frames.stream;
  int _generation = 0;
  bool _running = false;
  Completer<void>? _stopping;

  void start(void Function(Map<String, dynamic>) onFrame) {
    if (_running) return;
    final catalogue = <List<Object>>[
      for (final station in NiedStationDb.stations)
        if (NiedScanPositions.positions[station['code']] case final pixel?)
          [station['code'] as String, pixel[0], pixel[1]],
    ];
    _clock.reset();
    _clock.start();
    _running = true;
    _runtime.onFrame = (frame) {
      if (frame['generation'] != _generation) return;
      if (_stopping != null) {
        if (frame['status'] == 'disconnected' &&
            frame['fetch']?['running'] == false &&
            frame['niedJournalStopPending'] != true) {
          final error = frame['niedJournalStopError'];
          _finishStop(error is String ? StateError(error) : null);
        }
        return;
      }
      if (!_running) return;
      onFrame(frame);
      _frames.add(frame);
    };
    try {
      _runtime.start({
        'kind': 'nied_gif_shadow',
        'testing': true,
        'niedGifShadow': true,
        'niedGifCatalogue': catalogue,
        'niedGifPhysicalShadow': true,
        'niedGifFetchShadow': true,
        'niedGifLoopbackHttpShadow': true,
        'niedGifLoopbackPort': port,
        'niedGifLoopbackAutoPace': automatic,
        'niedGifPreparedFifo': orderedPrepared,
        if (journalRoot != null) 'niedGifJournalRoot': journalRoot,
        if (detectionArchive) ...{
          'niedGifDetectionArchive': true,
          'niedArchiveTicket': _archiveTicket,
        },
        if (detection) ...{
          'niedGifDetectionSensitivity': _sensitivity,
          'niedGifDetectionSolve': _solve,
          'niedGifDetectionLab': [
            for (var i = 0; i < NiedStationDb.stations.length; i++)
              if (NiedScanPositions.positions.containsKey(
                NiedStationDb.stations[i]['code'],
              ))
                [
                  i,
                  NiedStationDb.stations[i]['name'],
                  NiedStationDb.stations[i]['lat'],
                  NiedStationDb.stations[i]['lng'],
                  NiedStationDb.stations[i]['code'],
                  NiedStationDb.stations[i]['pref'] ?? '',
                ],
          ],
        },
      });
    } catch (_) {
      _running = false;
      _finishStop();
      rethrow;
    }
  }

  void configure(String source, DateTime? replayStartJst, int stepSeconds) {
    if (!_running) return;
    _generation++;
    // The existing Dart service exposes JST wall-clock DateTimes, not a
    // UTC instant. Only adapt representation at the transport boundary.
    final jt = replayStartJst;
    final utc = jt == null
        ? null
        : DateTime.utc(
            jt.year,
            jt.month,
            jt.day,
            jt.hour,
            jt.minute,
            jt.second,
            jt.millisecond,
          ).subtract(const Duration(hours: 9));
    _send('nied_gif_fetch_configure', {
      'source': source,
      'replayStartMs': utc?.millisecondsSinceEpoch,
      'stepSeconds': stepSeconds,
      // Match the old monitor's local DateTime carrying the JST wall fields.
      // Keep the transport's canonical epoch unchanged.
      if (detection)
        'detectionWallShiftMs':
            const Duration(hours: 9).inMilliseconds -
            (jt ?? _now()).timeZoneOffset.inMilliseconds,
    });
  }

  void policy(bool forInference) {
    if (!detection) {
      _send('nied_gif_physical_policy', {'forInference': forInference});
    }
  }

  void configureDetection(int sensitivity, bool solve) {
    if (!detection) return;
    _sensitivity = sensitivity;
    _solve = solve;
    _send('nied_gif_detection_settings', {
      'sensitivity': sensitivity,
      'solve': solve,
    });
  }

  void configureDetectionArchive(Map<String, int>? ticket) {
    if (!detectionArchive) return;
    _archiveTicket = ticket;
    _send('nied_gif_detection_archive', {'ticket': ticket});
  }

  void ackPublication(int epoch, int sequence) {
    _send('nied_gif_journal_ack', {'epoch': epoch, 'sequence': sequence});
  }

  // Explicit injected-clock command for the offline test harness. In the
  // ordinary fixture mode, even the one-second tick belongs to Rust.
  void tickForTest() {
    if (automatic) throw StateError('The Rust fixture owns its clock');
    _send('nied_gif_fetch_tick', const {});
  }

  void _send(String command, Map<String, Object?> parameters) {
    if (!_running && command != 'nied_gif_fetch_stop') return;
    final tick = elapsed?.call() ?? _clock.elapsed;
    _runtime.injectOriginal(
      utf8.encode(
        jsonEncode({
          'type': command,
          'generation': _generation,
          'elapsedMs': tick.inMilliseconds,
          ...parameters,
        }),
      ),
      _now(),
    );
  }

  Future<void> stop() {
    if (_stopping case final pending?) return pending.future;
    if (!_running) return Future.value();
    _running = false;
    _generation++;
    final done = _stopping = Completer<void>();
    try {
      // Rust cancels its clock and HTTP before acknowledging disconnect.
      // The service holds its test fixture lease until that acknowledgement.
      _send('nied_gif_fetch_stop', const {});
    } catch (_) {
      _finishStop();
      rethrow;
    }
    return done.future;
  }

  void _finishStop([Object? error]) {
    _runtime.stop();
    _runtime.onFrame = null;
    _clock.stop();
    final done = _stopping;
    _stopping = null;
    if (error == null) {
      done?.complete();
    } else {
      done?.completeError(error);
    }
  }

  void dispose() {
    unawaited(stop().whenComplete(_frames.close));
  }
}

DateTime? niedFixtureJst(Object? raw) {
  if (raw is! int) return null;
  final wall = DateTime.fromMillisecondsSinceEpoch(
    raw,
    isUtc: true,
  ).add(const Duration(hours: 9));
  return DateTime(
    wall.year,
    wall.month,
    wall.day,
    wall.hour,
    wall.minute,
    wall.second,
    wall.millisecond,
  );
}
