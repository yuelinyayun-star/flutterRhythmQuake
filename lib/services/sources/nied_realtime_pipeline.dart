import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show StandardMessageCodec, rootBundle;

import '../../core/event_detection/event_detection_models.dart';
import '../../core/nied_replay_logger.dart';
import '../../models/source_payload.dart';
import '../foreground_station_payload.dart';
import '../../models/station_history_frame.dart';
import '../nied_display_frame.dart';
import '../nied_display_detection_frame.dart';
import '../debug/map_drag_trace.dart';
import '../nied_history_snapshot.dart';
import '../ntp_service.dart';
import '../station_history_capture.dart';
import '../obs_automation_input_service.dart';
import 'jp_shindo_scale.dart';
import 'jian_station_service.dart';
import 'lmoni_image_service.dart';
import 'native_ka_history.dart';
import 'nied_array_observation_processor.dart';
import 'nied_background_worker.dart';
import 'nied_monitor.dart';
import 'native_nied_live_policy.dart';
import 'native_nied_topology.dart';
import 'nied_native_monitor_fixture.dart';
import 'nied_source_estimation_worker.dart';
import 'nied_source_station_frame.dart';
import 'nied_yahoo_service.dart';
import 'shake_detection_service.dart';
import 'station_image_decoder.dart';
import 'whews_nied_station_metadata.dart';
import 'whews_socket_client.dart';
import 'whews_station_service.dart';
import 'data_owner_asset.dart';
import 'source_connection_lifecycle.dart';

class NiedPipelineFrame {
  NiedPipelineFrame(
    this.source,
    this._stationFrame,
    this.detection,
    this.eventDetection,
    this._preparedHistory,
    this.original,
    this.dataTime,
    this.receivedAt,
    this.signals,
    this.processingIsolate,
    this.layerSignature,
    this.automationSamples, [
    this.inferenceDiagnostics = const {},
    this.ingressRevision,
    this.yahooDisplay,
    this.yahooArchive,
    this.hostedRows,
    this.hostedReceipt,
    this.hostedCatalogue,
    this.hostedTransitionAt,
    this.motion = noNiedMotion,
  ]);
  final NiedMotionPeaks motion;
  final (Uint8List, Uint8List)? yahooDisplay;
  final StationHistoryFrame? yahooArchive;
  final Uint8List? hostedRows;
  final DateTime? hostedReceipt;
  final Uint8List? hostedCatalogue;
  final DateTime? hostedTransitionAt;
  int get stationCount => _stationFrame.stationCount;
  int get hostedCatalogueVersion => _stationFrame.catalogueVersion;
  final String source;
  // Timer-free, native-owner-free display views, prepared by the data owner.
  final NiedSourceStationFrame _stationFrame;
  // Send compact original values once. Display objects are created only in
  // the receiving isolate, without sending thousands of duplicated maps.
  late final List<NiedStation> stations = NiedSourceStationDecoder().apply(
    _stationFrame,
  );
  final ShakeDetectionSnapshot detection;
  final EventDetection? eventDetection;
  final Map<String, dynamic>? _preparedHistory;
  // Keep the latest frame available for an EEW starting between updates.
  // Its input is independently owned; a later frame cannot change it.
  late final Map<String, dynamic> history =
      _preparedHistory ?? _niedFrameHistory(stations, source, detection);
  @visibleForTesting
  bool get historyPreparedByOwner => _preparedHistory != null;
  final Map<String, dynamic>? original;
  final DateTime? dataTime;
  final DateTime receivedAt;
  final List<int?> signals;
  final String? processingIsolate;
  final String layerSignature;
  final List<ObsStationInputSample> automationSamples;
  final Map<String, Object?> inferenceDiagnostics;
  final int? ingressRevision;
}

/// Raw, Rust-owned observations for the isolated loopback host, deliberately
/// not a [NiedPipelineFrame]. Optional KA/detection data has no effect or history sink.
final class NiedNativeLoopbackBatch {
  NiedNativeLoopbackBatch(
    this.source,
    this.dataTime,
    this.revision,
    Map<String, dynamic> prepared,
  ) : prepared = Map.unmodifiable(prepared);

  final String source;
  final DateTime dataTime;
  final int revision;
  final Map<String, dynamic> prepared;
}

/// One owner from live HTTP/WS ingress through KA, detection, inference input,
/// timers and archive projection. The host only forwards display/effect output.
class NiedRealtimePipeline {
  static NiedRealtimePipeline? active;
  static NiedRealtimePipeline? _nativeLoopbackLease;
  bool get acceptsGifInjection =>
      _nativeLoopback == null && (_source == 'lmoni' || _source == 'kmoni');
  static bool get supported => !kIsWeb && NativeKaHistorySession.supported;
  void Function(NiedPipelineFrame)? onFrame;
  void Function(NiedSourceEstimationResult)? onEstimate;
  void Function(WhewsSocketState)? onStatus;
  void Function(Object)? onError;
  Isolate? _isolate;
  static final _previousOwner = SourceConnectionBarrier();
  Completer<void>? _exitDone;
  SendPort? _commands;
  ReceivePort? _responses, _errors, _exits;
  Completer<SendPort?>? _ready;
  final _pending = <int, Completer<void>>{};
  int _generation = 0, _nextId = 0;
  String? _source;
  bool _estimate = false;
  int _sensitivity = 2;
  bool _disposed = false;
  Timer? _restartTimer;
  int _frameCount = 0;
  DateTime? _lastDataTime;
  int _stationCount = 0;
  Map<String, Object?> _inferenceDiagnostics = const {};
  Map<String, Object?> get diagnostics => {
    'source': _source,
    'running': isRunning,
    'frames': _frameCount,
    'stations': _stationCount,
    'dataTime': _lastDataTime?.toIso8601String(),
    'estimateEnabled': _estimate,
    'inference': _inferenceDiagnostics,
    'pendingRequests': _pending.length,
  };
  NiedReplayConfig _replay = const NiedReplayConfig.disabled();
  final bool testMode;
  final String? testPrefecturesJson;
  final bool externalIngress;
  final int? yahooBridgeGeneration;
  NiedRealtimePipeline({
    this.testMode = false,
    this.testPrefecturesJson,
    this.externalIngress = false,
    this.yahooBridgeGeneration,
  }) : _nativeLoopback = null,
       _nativeLoopbackDetection = false,
       _nativeLoopbackArchive = false;

  /// Windows Debug + local HTTP fixture only. Production constructors remain
  /// on the old pipeline and never route these batches into effects.
  @visibleForTesting
  NiedRealtimePipeline.forNativeLoopback({
    required int loopbackPort,
    bool automatic = true,
    bool detection = false,
    bool useExistingReplayArchive = false,
    String? journalRoot,
    DateTime Function()? now,
    Duration Function()? elapsed,
  }) : testMode = true,
       testPrefecturesJson = null,
       externalIngress = false,
       yahooBridgeGeneration = null,
       _nativeLoopbackDetection = detection,
       _nativeLoopbackArchive = useExistingReplayArchive,
       _nativeLoopback = NiedMonitorService.forNativeFixture(
         loopbackPort: loopbackPort,
         automatic: automatic,
         orderedPrepared: true,
         detection: detection,
         detectionArchive: useExistingReplayArchive,
         journalRoot: journalRoot,
         now: now,
         elapsed: elapsed,
       );

  final NiedMonitorService? _nativeLoopback;
  final bool _nativeLoopbackDetection;
  final bool _nativeLoopbackArchive;
  StreamSubscription<Map<String, dynamic>>? _nativeLoopbackSub;
  Future<void>? _nativeLoopbackClosing;
  int _lastNativeLoopbackRevision = 0;
  Map<String, dynamic>? _nativeLoopbackState;

  /// Only actual Rust observation publications. Transport state/diagnostics
  /// never create a batch, and partial rows never reach ordinary onFrame.
  @visibleForTesting
  void Function(NiedNativeLoopbackBatch)? onNativeLoopbackBatch;

  /// Rust expiry and observation batches share ordered delivery here.
  /// The consumer may inspect actions, but this host never dispatches them.
  @visibleForTesting
  void Function(Map<String, dynamic> result, bool observation)?
  onNativeLoopbackDetection;

  /// Optional inspect-only sink when direct recording is NOT selected.
  /// A direct archive is appended in Rust, never on both paths.
  @visibleForTesting
  void Function(int type, Map<String, dynamic> record)?
  onNativeLoopbackArchiveIntent;

  @visibleForTesting
  Map<String, dynamic>? get nativeLoopbackState => _nativeLoopbackState;

  @visibleForTesting
  Future<void> get nativeLoopbackClosed =>
      _nativeLoopbackClosing ?? Future.value();

  @visibleForTesting
  Future<void> tickNativeLoopbackForTest() =>
      _nativeLoopback!.advanceNativeFixtureClock();

  @visibleForTesting
  void setNativeLoopbackPhysicalPermissionForTest(bool enabled) =>
      _nativeLoopback!.setPhysicalLayersEnabled(enabled);

  bool get isRunning => _source != null;

  Future<void> start({
    required String source,
    required NiedReplayConfig replay,
    required int sensitivity,
    required bool estimate,
  }) async {
    if (_disposed) return;
    if (_nativeLoopback case final monitor?) {
      await _startNativeLoopback(
        monitor,
        source,
        replay,
        sensitivity,
        estimate,
      );
      return;
    }
    if (_nativeLoopbackLease != null) {
      throw StateError('An isolated Rust NIED owner is active or closing');
    }
    if (!testMode &&
        !externalIngress &&
        (source == 'lmoni' || source == 'kmoni') &&
        NativeNiedLivePolicy.required &&
        !NativeNiedLivePolicy.supported) {
      stop();
      onStatus?.call(WhewsSocketState.error);
      onError?.call(StateError(NiedMonitorService.livePolicyUnavailableMessage));
      return;
    }
    _restartTimer?.cancel();
    _restartTimer = null;
    final same =
        _source == source &&
        _replay.enabled == replay.enabled &&
        _replay.startJst == replay.startJst &&
        _replay.stepSeconds == replay.stepSeconds;
    if (!same) stop();
    _source = source;
    active = this;
    _replay = replay;
    _sensitivity = sensitivity;
    _estimate = estimate;
    await _ensureStarted();
    if (_source == source) _sendSettings();
  }

  Future<void> _startNativeLoopback(
    NiedMonitorService monitor,
    String source,
    NiedReplayConfig replay,
    int sensitivity,
    bool estimate,
  ) async {
    if ((source != 'lmoni' && source != 'kmoni') ||
        (replay.enabled && replay.startJst == null) ||
        (estimate && !_nativeLoopbackDetection)) {
      throw UnsupportedError(
        'Rust loopback only supports the selected Lmoni/Kmoni fixture',
      );
    }
    if (_nativeLoopbackArchive &&
        (!_nativeLoopbackDetection ||
            !NiedReplayLogger.instance.hasNiedDebugArchiveRoot)) {
      throw UnsupportedError(
        'NIED direct archive requires an isolated temporary logger root',
      );
    }
    if (_source == source &&
        _replay.enabled == replay.enabled &&
        _replay.startJst == replay.startJst &&
        _replay.stepSeconds == replay.stepSeconds) {
      _sensitivity = sensitivity;
      _estimate = estimate;
      if (_nativeLoopbackDetection) {
        monitor.configureNativeFixtureDetection(sensitivity, estimate);
      }
      return;
    }
    if (isRunning) stop();
    final revision = ++_generation;
    await nativeLoopbackClosed;
    await _previousOwner.wait();
    if (_disposed || _generation != revision) return;
    if ((_nativeLoopbackLease != null &&
            !identical(_nativeLoopbackLease, this)) ||
        (active != null && !identical(active, this))) {
      throw StateError('Another NIED pipeline already owns ingress');
    }
    _nativeLoopbackLease = this;
    active = this;
    _source = source;
    _replay = replay;
    _nativeLoopbackState = null;
    _lastNativeLoopbackRevision = 0;
    _sensitivity = sensitivity;
    _estimate = estimate;
    _nativeLoopbackSub = monitor.nativeFixtureFrames.listen((state) {
      if (revision != _generation || _source != source) return;
      void ack() {
        if (revision != _generation) return;
        if (state['niedJournalEpoch'] case final int epoch) {
          monitor.ackNativeFixturePublication(
            epoch,
            state['niedJournalSequence'] as int,
          );
        }
      }

      try {
        if (state['niedDetectionLab'] case final Map detection) {
          if (detection['error'] case final String error) {
            onError?.call(StateError(error));
            stop();
            return;
          }
          final result = Map<String, dynamic>.unmodifiable(detection);
          final observation = state['niedObservationBatch'] == true;
          // A hold's internal delta is retained by the Rust owner, just as the
          // old Dart detector did not emit an application frame for that delta.
          if (!observation && (result['idlePublications'] as List).isEmpty) {
            ack();
            return;
          }
          onNativeLoopbackDetection?.call(result, observation);
          if (revision != _generation) return;
          if (result['niedArchiveEnqueueFailures'] case final int count) {
            onError?.call(
              StateError(
                'NIED archive worker rejected $count record intent(s)',
              ),
            );
          }
          if (onNativeLoopbackArchiveIntent case final sink?
              when !_nativeLoopbackArchive) {
            for (final record in result['archiveIntents'] as List) {
              if (revision != _generation) return;
              sink(3, Map<String, dynamic>.unmodifiable(record as Map));
            }
          }
        }
        if (state['niedDetectionOnly'] == true) {
          ack();
          return;
        }
        if (state['niedObservationBatch'] != true) {
          _nativeLoopbackState = Map.unmodifiable(state);
          if (state['niedObservationDeliveryError'] case final String error) {
            onError?.call(StateError(error));
            stop();
          }
          return;
        }
        final id = state['niedPublicationRevision'];
        final stamp = niedFixtureJst(state['dataTimeMs']);
        if (id is! int || id <= _lastNativeLoopbackRevision || stamp == null) {
          return;
        }
        _lastNativeLoopbackRevision = id;
        onNativeLoopbackBatch?.call(
          NiedNativeLoopbackBatch(source, stamp, id, state),
        );
        ack();
      } catch (error) {
        onError?.call(error);
        stop();
      }
    });
    try {
      monitor.configureEndpoint(source);
      monitor.configureReplay(replay);
      if (_nativeLoopbackDetection) {
        monitor.configureNativeFixtureDetection(sensitivity, estimate);
      }
      if (_nativeLoopbackArchive) {
        _syncNativeLoopbackArchive();
      }
      monitor.start();
      if (_nativeLoopbackArchive) {
        NiedReplayLogger.instance.niedDebugArchiveLifecycle.addListener(
          _syncNativeLoopbackArchive,
        );
      }
    } catch (_) {
      stop();
      rethrow;
    }
  }

  void _syncNativeLoopbackArchive() {
    if (_source == null || !_nativeLoopbackArchive) return;
    _nativeLoopback!.configureNativeFixtureDetectionArchive(
      NiedReplayLogger.instance.debugNiedArchiveTicket(),
    );
  }

  void setSensitivity(int value) {
    _sensitivity = value;
    if (_nativeLoopbackDetection) {
      _nativeLoopback!.configureNativeFixtureDetection(value, _estimate);
      return;
    }
    _sendSettings();
  }

  void setEstimateEnabled(bool value) {
    if (_nativeLoopbackDetection) {
      if (_estimate == value) return;
      _estimate = value;
      _nativeLoopback!.configureNativeFixtureDetection(_sensitivity, value);
      return;
    }
    if (value && _nativeLoopback != null) {
      throw UnsupportedError(
        'Detection and inference are not attached to the fixture',
      );
    }
    if (_estimate == value) return;
    _estimate = value;
    _sendSettings();
  }

  void _sendSettings() => _commands?.send((
    'settings',
    (
      _sensitivity,
      _estimate,
      NiedReplayLogger.instance.isEnabled,
      StationHistoryCapture.instance.recording,
    ),
  ));
  void _sendClock() {
    final clock = NtpService();
    _commands?.send((
      'clock',
      (clock.deviceOffset, clock.lastSyncedAt, clock.isSynced),
    ));
  }

  Future<void> acceptHostedColumns(
    NiedSourceStationFrame columns, {
    required bool recording,
  }) {
    if (!externalIngress || !isRunning) {
      return Future.error(
        StateError('NIED external column owner is not running'),
      );
    }
    return _request('hostedColumns', (columns, recording));
  }

  Future<void> acceptHostedArray(
    WhewsStationFrame frame, {
    required bool recording,
  }) {
    if (!externalIngress || frame.source != _source) {
      return Future.error(StateError('Mismatched NIED array owner'));
    }
    return _request('hostedArray', (frame, recording));
  }

  @visibleForTesting
  Future<void> injectArray(WhewsStationFrame frame, DateTime receivedAt) =>
      _request('array', (frame, receivedAt));
  // Original-GIF debugging uses the same data owner as live ingress.
  Future<void> injectGif(
    Uint8List bytes,
    DateTime dataTime,
    DateTime receivedAt,
  ) => _request('gif', (
    TransferableTypedData.fromList([bytes]),
    dataTime,
    receivedAt,
  ));

  Future<void> beginGifInjection() => _request('beginInjection', true);
  Future<void> endGifInjection() => _request('endInjection', true);
  Future<void> importStations(Map<String, dynamic> originalSnapshot) =>
      _request('import', snapshotSourcePayload(originalSnapshot));

  /// Run the normal native owner on externally captured JSON station frames.
  /// This mode never starts a second source connection and does not auto-publish
  /// archives: the caller owns frame routing and recording.
  Future<void> acceptExternalFrame(
    Map<String, dynamic> payload, {
    int? revision,
    TransferableTypedData? hostedRows,
    bool hostedRecording = false,
  }) {
    if (!externalIngress || !isRunning) {
      return Future.error(StateError('NIED external ingress is not running'));
    }
    if (payload['kind'] != 'nied' ||
        payload['source'] != _source ||
        payload['stations'] is! List) {
      return Future.error(
        ArgumentError('NIED frame must match the active source'),
      );
    }
    if (hostedRows != null) {
      return _request('hostedYahoo', (hostedRows, revision, hostedRecording));
    }
    return _request('externalFrame', (
      snapshotSourcePayload(payload),
      revision,
      hostedRecording,
    ));
  }

  Future<void> _request(String kind, Object payload) async {
    if (_nativeLoopback != null) {
      throw UnsupportedError('The Rust fixture owns all source ingress');
    }
    final generation = _generation;
    final port = await _ensureStarted();
    if (port == null || generation != _generation) return;
    final id = _nextId++;
    final done = Completer<void>();
    _pending[id] = done;
    port.send((id, kind, payload));
    return done.future;
  }

  Future<SendPort?> _ensureStarted() {
    if (_ready != null) return _ready!.future;
    final source = _source;
    if (source == null) return Future.value(null);
    final ready = _ready = Completer<SendPort?>();
    final generation = _generation;
    final responses = _responses = ReceivePort();
    final errors = _errors = ReceivePort();
    final exits = _exits = ReceivePort();
    final exitDone = Completer<void>();
    SendPort? generationPort;
    responses.listen((dynamic message) {
      if (_generation != generation) return;
      if (message is SendPort) {
        _commands = generationPort = message;
        if (!ready.isCompleted) ready.complete(message);
      } else if (message is NiedPipelineFrame) {
        _frameCount++;
        _lastDataTime = message.dataTime;
        _stationCount = message.stationCount;
        _inferenceDiagnostics = message.inferenceDiagnostics;
        final capture = StationHistoryCapture.instance;
        if (!externalIngress && message.original != null) {
          capture.restoreOriginal('${message.source}.nied', message.original!);
        }
        final frame = message;
        if (!externalIngress) {
          LmoniImageService().acceptPreparedStations(frame.stations);
          capture.publish(
            'nied',
            () => frame.history,
            originalJson: frame.original,
            receivedAt: frame.receivedAt,
          );
        }
        onFrame?.call(frame);
      } else if (message is NiedSourceEstimationResult) {
        if (_estimate) onEstimate?.call(message);
      } else if (message is NiedGifFrame) {
        LmoniImageService().acceptPreparedGif(message);
      } else if (message is WhewsSocketState) {
        onStatus?.call(message);
      } else if (message is (int, String?)) {
        final done = _pending.remove(message.$1);
        if (message.$2 == null) {
          done?.complete();
        } else {
          done?.completeError(StateError(message.$2!));
        }
      } else if (message is (String, Object)) {
        if (message.$1 == 'error') {
          onError?.call(StateError(message.$2.toString()));
        }
      } else if (message is (int, Map<String, dynamic>)) {
        NiedReplayLogger.instance.acceptPreparedRecord(message.$1, message.$2);
      } else if (message is (DateTime, String, Uint8List, String)) {
        NiedReplayLogger.instance.recordGifBytes(
          jstTime: message.$1,
          gifUrl: message.$2,
          bytes: message.$3,
          layerKey: message.$4,
        );
      }
    });
    void failed(Object error) {
      if (generation != _generation) return;
      final restartSource = _source;
      onError?.call(error);
      onStatus?.call(WhewsSocketState.error);
      stop();
      if (!_disposed && !testMode && restartSource != null) {
        _restartTimer = Timer(const Duration(seconds: 2), () {
          unawaited(
            start(
              source: restartSource,
              replay: _replay,
              sensitivity: _sensitivity,
              estimate: _estimate,
            ),
          );
        });
      }
    }

    errors.listen(
      (dynamic error) => failed(StateError('NIED data owner: $error')),
    );
    exits.listen((_) {
      if (!exitDone.isCompleted) exitDone.complete();
      exits.close();
      failed(StateError('NIED data owner exited'));
    });
    final ntp = NtpService();
    unawaited(() async {
      try {
        await _previousOwner.wait();
        if (generation != _generation) {
          exits.close();
          return;
        }
        _exitDone = exitDone;
        await Isolate.spawn(
          _niedPipelineMain,
          (
            responses.sendPort,
            source,
            _replay,
            _sensitivity,
            _estimate,
            (ntp.deviceOffset, ntp.lastSyncedAt, ntp.isSynced),
            testMode,
            externalIngress,
            yahooBridgeGeneration,
            // APK assets are not filesystem siblings of app_process. Read once
            // through the owning FlutterEngine, then parse boundaries in the worker.
            testPrefecturesJson ??
                (externalIngress &&
                        !kIsWeb &&
                        defaultTargetPlatform == TargetPlatform.android &&
                        (source == 'whews' || source == 'jian')
                    ? await rootBundle.loadString(
                        'assets/maps/japan_prefectures.geojson',
                      )
                    : null),
            NiedReplayLogger.instance.isEnabled,
            StationHistoryCapture.instance.recording,
          ),
          onError: errors.sendPort,
          onExit: exits.sendPort,
          debugName: 'nied-realtime-data-owner',
        ).then((isolate) {
          if (generation != _generation) {
            if (generationPort != null) {
              generationPort!.send('close');
            } else {
              isolate.kill(priority: Isolate.immediate);
            }
          } else {
            _isolate = isolate;
          }
        });
      } catch (error) {
        if (!exitDone.isCompleted) exitDone.complete();
        exits.close();
        failed(error);
      }
    }());
    NiedReplayLogger.instance.revision.addListener(_sendSettings);
    StationHistoryCapture.instance.addRecordingListener(_sendSettings);
    NtpService().clockRevision.addListener(_sendClock);
    return ready.future;
  }

  void stop() {
    if (_nativeLoopback case final monitor?) {
      if (_nativeLoopbackArchive) {
        NiedReplayLogger.instance.niedDebugArchiveLifecycle.removeListener(
          _syncNativeLoopbackArchive,
        );
        monitor.configureNativeFixtureDetectionArchive(null);
      }
      _generation++;
      _source = null;
      _nativeLoopbackState = null;
      if (identical(active, this)) active = null;
      cancelSourceSubscription(_nativeLoopbackSub);
      _nativeLoopbackSub = null;
      if (identical(_nativeLoopbackLease, this)) {
        monitor.stop();
        _nativeLoopbackClosing = monitor.nativeFixtureClosed.then((_) {
          if (identical(_nativeLoopbackLease, this))
            _nativeLoopbackLease = null;
        });
      }
      return;
    }
    _restartTimer?.cancel();
    _restartTimer = null;
    _generation++;
    _source = null;
    if (identical(active, this)) active = null;
    NiedReplayLogger.instance.revision.removeListener(_sendSettings);
    StationHistoryCapture.instance.removeRecordingListener(_sendSettings);
    NtpService().clockRevision.removeListener(_sendClock);
    if (_ready case final ready? when !ready.isCompleted) ready.complete(null);
    final exitDone = _exitDone;
    final isolate = _isolate;
    _exitDone = null;
    if (exitDone != null) {
      _previousOwner.close(() async {
        try {
          await exitDone.future.timeout(const Duration(seconds: 10));
        } on TimeoutException {
          // Drain an exit notification queued behind a local host stall first.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (exitDone.isCompleted) return;
          isolate?.kill(priority: Isolate.immediate);
          throw StateError('NIED owner shutdown was not confirmed');
        }
      });
    }
    if (_commands != null) {
      _commands!.send('close');
    } else {
      _isolate?.kill(priority: Isolate.immediate);
    }
    _ready = null;
    _commands = null;
    _isolate = null;
    _responses?.close();
    _errors?.close();
    if (exitDone == null) _exits?.close();
    _responses = _errors = _exits = null;
    for (final pending in _pending.values) {
      pending.complete();
    }
    _pending.clear();
  }

  void dispose() {
    _disposed = true;
    stop();
    _nativeLoopback?.dispose();
  }
}

typedef _Configuration = (
  SendPort,
  String,
  NiedReplayConfig,
  int,
  bool,
  (int, DateTime?, bool),
  bool,
  bool,
  int?,
  String?,
  bool,
  bool,
);

void _niedPipelineMain(_Configuration config) {
  final (
    output,
    source,
    replay,
    sensitivity,
    estimate,
    clock,
    testMode,
    externalIngress,
    yahooBridgeGeneration,
    prefecturesJson,
    logging,
    recording,
  ) = config;
  NtpService().restoreClockSample(clock.$1, clock.$2, clock.$3);
  StationImageDecoder.cpuOnly = true;
  final logger = NiedReplayLogger.instance;
  logger.externalRecordSink = (type, record) => output.send((type, record));
  logger.externalDetectionSourceWire = NiedReplayLogger.useRustDetectionSource;
  logger.externalFrameSourceWire = NiedReplayLogger.useRustFrameSource;
  logger.externalEpicenterSourceWire = NiedReplayLogger.useRustEpicenterSource;
  logger.externalTriggerSourceWire = NiedReplayLogger.useRustTriggerSource;
  logger.externalGifSink = (time, url, bytes, layer) =>
      output.send((time, url, bytes, layer));
  logger.setExternalRecordingEnabled(logging);
  final owner = _NiedPipelineOwner(
    output,
    source,
    estimate,
    sensitivity,
    recording,
    prefecturesJson: prefecturesJson,
    yahooBridgeGeneration: yahooBridgeGeneration,
    requireRustArrayDirectory: NativeNiedTopology.requiresArrayDirectory &&
        (!testMode || const bool.fromEnvironment('RQ_NIED_TEST_REQUIRE_RUST_RANK')),
    requireRustRanking: SrevSourceProjection.requiresRustWideSelection &&
        (!testMode || const bool.fromEnvironment('RQ_NIED_TEST_REQUIRE_RUST_RANK')),
    requireForegroundProjection: !externalIngress &&
        (testMode
            ? const bool.fromEnvironment('RQ_NIED_TEST_REQUIRE_FOREGROUND_PROJECTION')
            : SrevSourceProjection.androidForegroundNeedsRust),
  );
  final input = ReceivePort();
  Future<void> commands = Future.value();
  input.listen((dynamic message) {
    if (message == 'close') {
      unawaited(
        owner.close().then(
          (_) {
            input.close();
            Isolate.exit();
          },
          onError: (Object error, StackTrace stack) {
            output.send(('error', 'NIED shutdown failed: $error'));
          },
        ),
      );
      return;
    }
    if (message is (String, dynamic)) {
      switch (message.$1) {
        case 'clock':
          final (offset, stamp, synced) = message.$2 as (int, DateTime?, bool);
          NtpService().restoreClockSample(offset, stamp, synced);
        case 'settings':
          final (value, enabled, logging, recording) =
              message.$2 as (int, bool, bool, bool);
          owner.configure(value, enabled);
          owner.recording = recording;
          logger.setExternalRecordingEnabled(logging);
      }
      return;
    }
    final (id, kind, payload) = message as (int, String, Object);
    commands = commands.then((_) async {
      try {
        if (kind == 'hostedColumns') {
          final (columns, recording) =
              payload as (NiedSourceStationFrame, bool);
          owner.recording = recording;
          final stations = NiedSourceStationDecoder().apply(columns);
          // External detector owns and mutates these runtime histories, including on source teardown.
          for (final station in stations) {
            station.recentLevel = <int>[];
          }
          owner.accept(stations);
        } else if (kind == 'hostedArray') {
          final (frame, recording) = payload as (WhewsStationFrame, bool);
          owner.recording = recording;
          if (frame.receivedAt == null && frame.coordinates.isNotEmpty) {
            throw StateError('NIED array observation missing ingress receipt');
          }
          // An empty lifecycle reset has zero observations and is never archived.
          if (frame.coordinates.isEmpty) {
            owner.array.configure(const []);
            owner.inference.reset();
            owner.accept(
              const [],
              hostedObservation: false,
              transitionAt: frame.transitionAt,
            );
          } else {
            await owner.processArray(frame, frame.receivedAt!);
          }
        } else if (kind == 'array') {
          final (frame, received) = payload as (WhewsStationFrame, DateTime);
          await owner.processArray(frame, received);
        } else if (kind == 'gif') {
          final (bytes, time, received) =
              payload as (TransferableTypedData, DateTime, DateTime);
          await owner.processGif(
            bytes.materialize().asUint8List(),
            time,
            received,
          );
        }
        if (kind == 'beginInjection') {
          owner.resetForInjection();
        } else if (kind == 'endInjection') {
          owner.resetForInjection();
          if (!testMode && !externalIngress) {
            owner.startMonitor(replay);
          }
        } else if (kind == 'hostedYahoo') {
          final (rows, revision, recording) =
              payload as (TransferableTypedData, int?, bool);
          final raw = const StandardMessageCodec().decodeMessage(
            rows.materialize().asByteData(),
          );
          owner.recording = recording;
          owner.accept(
            ForegroundStationPayload.decodeNied(raw),
            ingressRevision: revision,
          );
        } else if (kind == 'externalFrame') {
          final (raw, revision, recording) =
              payload as (Map<String, dynamic>, int?, bool);
          owner.recording = recording;
          final original = raw['originalJson'];
          if (original is Map) {
            StationHistoryCapture.instance.restoreOriginal(
              '$source.nied',
              original,
            );
          }
          owner.accept(
            ForegroundStationPayload.decodeNied(raw['stations']),
            ingressRevision: revision,
          );
        } else if (kind == 'import') {
          final raw = payload as Map<String, dynamic>;
          owner.accept(ForegroundStationPayload.decodeNied(raw['stations']));
        }
        output.send((id, null));
      } catch (error) {
        output.send((id, error.toString()));
      }
    });
  });
  output.send(input.sendPort);
  if (!externalIngress) owner.start(replay, testMode: testMode);
}

class _NiedPipelineOwner {
  _NiedPipelineOwner(
    this.output,
    this.source,
    this.estimateEnabled,
    int sensitivity,
    this.recording, {
    this.prefecturesJson,
    this.yahooBridgeGeneration,
    required this.requireRustRanking,
    required this.requireRustArrayDirectory,
    required this.requireForegroundProjection,
  }) {
    configure(sensitivity, estimateEnabled);
    detector.onDetectionSnapshotChanged = (snapshot) {
      detection = snapshot;
      if (!processing) emit();
    };
    detector.onEventDetectionChanged = (event) {
      eventDetection = event;
    };
    detector.onShakeDetected = (value) {
      signals.add(value);
      if (!processing) emit();
    };
    detector.onShakeExpired = () {
      signals.add(null);
      if (!processing) {
        emit();
        if (estimateEnabled)
          output.send(inference.project(const [], stations, DateTime.now()));
      }
    };
  }
  final SendPort output;
  final String source;
  final String? prefecturesJson;
  final int? yahooBridgeGeneration;
  final image = LmoniImageService();
  final monitor = NiedMonitorService();
  final yahoo = NiedYahooService();
  final whews = WhewsStationService(kind: WhewsStationKind.nied);
  final jian = JianStationService(kind: WhewsStationKind.nied);
  final detector = ShakeDetectionService.forSource('nied', nativeOwner: true);
  late final inference = SrevSourceProjection(
    useForegroundNativeContract: requireForegroundProjection,
  );
  final bool requireForegroundProjection;
  bool _foregroundProjectionCapabilityReported = false;
  final bool requireRustRanking;
  final bool requireRustArrayDirectory;
  bool _rankCapabilityReported = false;
  bool _arrayDirectoryCapabilityReported = false;
  bool _frameOutputCapabilityReported = false;
  int _hypFrames = 0, _hypUs = 0, _maxHypUs = 0;
  final array = NiedArrayObservationProcessor();
  final encoder = NiedSourceStationEncoder();
  Uint8List? _encodedCatalogue;
  int? _encodedVersion;
  final subscriptions = <StreamSubscription<dynamic>>[];
  ShakeDetectionSnapshot detection = ShakeDetectionService.idleSnapshot;
  EventDetection? eventDetection;
  List<NiedStation> stations = const [];
  final signals = <int?>[];
  bool recording;
  bool estimateEnabled, processing = false, closed = false;

  Future<void> arrayFrames = Future.value();

  void configure(int sensitivity, bool estimate) {
    detector.setSensitivity(sensitivity);
    if (estimate && requireForegroundProjection &&
        !SrevSourceProjection.supportsForegroundNativeContract) {
      if (!_foregroundProjectionCapabilityReported) {
        _foregroundProjectionCapabilityReported = true;
        output.send(('error', 'NIED SREV estimation disabled: Rust foreground projection ABI is unavailable'));
      }
      estimate = false;
    }
    if (estimate && requireRustRanking && !SrevSourceProjection.useRustWideSelectionState) {
      if (!_rankCapabilityReported) {
        _rankCapabilityReported = true;
        output.send(('error', 'NIED SREV estimation disabled: Rust source ranking v2 is unavailable'));
      }
      estimate = false;
    }
    detector.solveSrev = estimate;
    if (estimateEnabled && !estimate) {
      inference.reset();
    }
    estimateEnabled = estimate;
    if (!estimate) monitor.setPhysicalLayersEnabled(false);
  }

  void start(NiedReplayConfig replay, {required bool testMode}) {
    void status(bool value) => output.send(
      value ? WhewsSocketState.connected : WhewsSocketState.error,
    );
    image.onStatusChanged = status;
    yahoo.onStatusChanged = status;
    subscriptions.add(
      image.stationStream.listen((value) {
        if (value != null && source != 'yahoo') accept(value);
      }),
    );
    subscriptions.add(image.gifFrameStream.listen(output.send));
    subscriptions.add(
      yahoo.stationStream.listen((value) {
        if (value != null && source == 'yahoo') accept(value);
      }),
    );
    void queueArray(WhewsStationFrame frame) {
      final receivedAt = DateTime.now();
      arrayFrames = arrayFrames
          .then((_) => processArray(frame, receivedAt))
          .catchError((Object error) {
            if (!closed) output.send(('error', error.toString()));
          });
    }

    subscriptions.add(whews.frameStream.listen(queueArray));
    subscriptions.add(jian.frameStream.listen(queueArray));
    whews.stateNotifier.addListener(
      () => output.send(whews.stateNotifier.value),
    );
    jian.stateNotifier.addListener(() => output.send(jian.stateNotifier.value));
    if (testMode) {
      if (source == 'lmoni' || source == 'kmoni') image.start();
      return;
    }
    switch (source) {
      case 'whews':
        whews.start();
      case 'jian':
        jian.start();
      case 'yahoo':
        yahoo.configureReplay(replay);
        yahoo.start();
      default:
        if (!NativeNiedLivePolicy.required || NativeNiedLivePolicy.supported) {
          image.start();
        }
        startMonitor(replay);
    }
  }

  void startMonitor(NiedReplayConfig replay) {
    monitor.configureEndpoint(source);
    monitor.configureReplay(replay);
    monitor.start();
    if (monitor.liveStartError case final error?) {
      output.send(WhewsSocketState.error);
      output.send(('error', error));
    }
  }

  Future<String> loadAsset(String key) async {
    if (prefecturesJson != null) return prefecturesJson!;
    // Windows packages keep unchanged assets beside the executable. The engine
    // asset channel does not provide background-isolate responses on this host.
    // Read and decode the original file here, without a UI messenger roundtrip.
    return readPackagedDataOwnerAsset(key);
  }

  Future<void> processArray(WhewsStationFrame frame, DateTime received) async {
    if (closed || frame.source != source) return;
    final jian = source == 'jian';
    final int? arrayDecision;
    if (NativeNiedTopology.requiresArrayDirectory && NativeNiedTopology.arrayDirectorySupported) {
      Object? wire(double d) => d.isNaN ? null : d.isFinite ? d : d.toString();
      arrayDecision = NativeNiedTopology.arrayDirectory({
        'jian': jian,
        'values': frame.values.length,
        'coordinates': [
          for (final x in frame.coordinates) [wire(x.latitude), wire(x.longitude)],
        ],
        'old': [
          for (final station in array.stations)
            [wire(station.coordinate.latitude), wire(station.coordinate.longitude),
              if (jian) ...[station.code, station.name, station.prefecture, station.network]],
        ],
        if (jian) 'codes': [for (final x in frame.codes) x.trim()],
        if (jian) 'names': [for (final x in frame.names) x.trim()],
        if (jian) 'regions': [for (final x in frame.regions) x.trim()],
        if (jian) 'types': [for (final x in frame.stationTypes) x.trim()],
      });
    } else {
      if (requireRustArrayDirectory) {
        if (!_arrayDirectoryCapabilityReported) {
          _arrayDirectoryCapabilityReported = true;
          output.send(('error', 'NIED array source disabled: Rust station directory unavailable'));
        }
        return;
      }
      arrayDecision = null;
    }
    if (arrayDecision == 3 || (arrayDecision == null && frame.coordinates.isEmpty)) {
      stations = const [];
      detector.reset(detachStations: true);
      emit();
      if (estimateEnabled)
        output.send(inference.project(const [], stations, received));
      return;
    }
    if (arrayDecision == 0) return;
    bool same;
    if (arrayDecision != null) {
      same = arrayDecision == 1;
    } else {
      if (frame.values.length != frame.coordinates.length ||
          (source == 'jian' &&
              (frame.codes.length != frame.coordinates.length ||
                  frame.names.length != frame.coordinates.length ||
                  frame.regions.length != frame.coordinates.length ||
                  frame.stationTypes.length != frame.coordinates.length ||
                  frame.codes.any((code) => code.trim().isEmpty)))) {
        return;
      }
      same = array.stations.length == frame.coordinates.length;
      if (same) {
        for (var i = 0; i < frame.coordinates.length; i++) {
          final station = array.stations[i];
          if (station.coordinate != frame.coordinates[i] ||
              (source == 'jian' &&
                  (station.code != frame.codes[i].trim() ||
                      (frame.names[i].trim().isNotEmpty &&
                          station.name != frame.names[i].trim()) ||
                      (frame.regions[i].trim().isNotEmpty &&
                          station.prefecture != frame.regions[i].trim()) ||
                      (frame.stationTypes[i].trim().isNotEmpty &&
                          station.network != frame.stationTypes[i].trim())))) {
            same = false;
            break;
          }
        }
      }
    }
    if (!same) {
      await loadWhewsNiedPrefectures(loadString: loadAsset);
      if (closed) return;
      processing = true;
      detector.reset(detachStations: true, emitSnapshot: false);
      inference.reset();
      encoder.reset();
      array.configure(
        buildWhewsNiedStations(
          frame.coordinates,
          source: source,
          codes: frame.codes,
          names: frame.names,
          regions: frame.regions,
          stationTypes: frame.stationTypes,
        ),
      );
      processing = false;
    }
    array.apply(frame, receivedAt: received);
    if (frame.originalJson != null) {
      StationHistoryCapture.instance.restoreOriginal(
        '$source.nied',
        frame.originalJson!,
      );
    }
    accept(array.stations, receiptOverride: frame.receivedAt);
  }

  Future<void> processGif(
    Uint8List bytes,
    DateTime time,
    DateTime received,
  ) async {
    final scanned = await NiedBackgroundWorker.instance.scanFrame(
      surfaceBytes: bytes,
      configs: image.backgroundScanConfigs,
      configSignature: image.backgroundScanConfigSignature,
    );
    if (scanned == null) throw StateError('NIED GIF decode failed');
    image.processSampledFrame(
      scanned,
      surfaceGifBytes: bytes,
      dataTime: time,
      receivedAt: received,
      publish: false,
    );
    image.publishStations();
    await Future<void>.delayed(Duration.zero);
  }

  void accept(
    List<NiedStation> value, {
    int? ingressRevision,
    DateTime? receiptOverride,
    DateTime? transitionAt,
    bool hostedObservation = true,
  }) {
    if (closed) return;
    stations = value;
    processing = true;
    final watch = Stopwatch()..start();
    try {
      if (value.isEmpty) {
        detector.reset(detachStations: true);
      } else {
        // The data owner commits holds and detection before making UI views or
        // taking HYP input. No async detector result can modify an older frame.
        detector.setStations(value);
        detector.processUpdate();
      }
    } finally {
      processing = false;
      watch.stop();
      if (estimateEnabled) {
        _hypFrames++;
        _hypUs = watch.elapsedMicroseconds;
        if (_hypUs > _maxHypUs) _maxHypUs = _hypUs;
      }
    }
    emit(
      ingressRevision: ingressRevision,
      hostedObservation: hostedObservation,
      receiptOverride: receiptOverride,
      transitionAt: transitionAt,
    );
    if (estimateEnabled) {
      final time =
          value.fold<DateTime?>(null, (old, s) {
            final t = s.lastDataTime ?? s.lastUpdate;
            return t != null && (old == null || t.isAfter(old)) ? t : old;
          }) ??
          DateTime.now();
      final result = inference.project(
        detector.srevSourceRows,
        value,
        time,
        computationMicroseconds: _hypUs,
      );
      monitor.setPhysicalLayersEnabled(result.detection.hasActiveEvent);
      output.send(result);
    }
  }

  void resetForInjection() {
    processing = true;
    monitor.stop();
    image.stop();
    image.start();
    detector.reset(detachStations: true);
    inference.reset();
    encoder.reset();
    stations = const [];
    processing = false;
    emit();
  }

  void emit({
    int? ingressRevision,
    bool hostedObservation = false,
    DateTime? receiptOverride,
    DateTime? transitionAt,
  }) {
    if (closed) return;
    final frame = encoder.capture(stations, includeCatalogue: true);
    if (yahooBridgeGeneration != null &&
        _encodedVersion != frame.catalogueVersion) {
      _encodedCatalogue = HostedNiedRows.encodeCatalogue(frame);
      _encodedVersion = frame.catalogueVersion;
    }
    final nativeFrameOutput = SrevSourceProjection.requiresRustWideSelection &&
        NativeNiedTopology.frameOutputSupported;
    final omitDerivedSinks = requireRustRanking && !nativeFrameOutput;
    if (omitDerivedSinks && !_frameOutputCapabilityReported &&
        (stations.isNotEmpty || hostedObservation || transitionAt != null)) {
      _frameOutputCapabilityReported = true;
      output.send(('error', 'NIED hosted recording and OBS input disabled: Rust frame output unavailable'));
    }
    final history = recording
        ? _niedFrameHistory(stations, source, detection)
        : null;
    DateTime? time;
    DateTime? receipt = receiptOverride;
    final automation = <ObsStationInputSample>[];
    if (nativeFrameOutput) {
      const noStamp = -9223372036854775808;
      final (dataRow, receiptRow, obsRows) = NativeNiedTopology.frameOutput([
        for (final s in stations) ...[
          s.lastDataTime?.microsecondsSinceEpoch ?? noStamp,
          s.lastReceivedAt?.microsecondsSinceEpoch ?? noStamp,
          s.lastUpdate?.microsecondsSinceEpoch ?? noStamp,
          s.isActive ? 1 : 0,
          s.kaLevel,
          s.detectState,
        ],
      ], hostedObservation && receiptOverride == null);
      if (dataRow >= 0) time = stations[dataRow].lastDataTime;
      if (receiptRow >= 0) receipt = stations[receiptRow].lastReceivedAt;
      for (final (row, observedKind, level, quarters, flags) in obsRows) {
        final station = stations[row];
        automation.add(ObsStationInputSample(
          stationId: station.code,
          stationName: station.name,
          active: true,
          intensityLevel: level,
          intensity: quarters / 4,
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt: switch (observedKind) {
            0 => station.lastDataTime!,
            1 => station.lastUpdate!,
            _ => DateTime.now(),
          },
          rising: (flags & 1) != 0,
          strong: (flags & 2) != 0,
        ));
      }
    } else {
      for (final station in stations) {
        final observedReceipt = station.lastReceivedAt;
        if (!omitDerivedSinks && hostedObservation &&
            receiptOverride == null &&
            observedReceipt != null &&
            (receipt == null || observedReceipt.isAfter(receipt)))
          receipt = observedReceipt;
        final stamp = station.lastDataTime;
        if (stamp != null && (time == null || stamp.isAfter(time))) time = stamp;
        if (!omitDerivedSinks && station.isActive) {
          automation.add(
            ObsStationInputSample(
              stationId: station.code,
              stationName: station.name,
              active: true,
              intensityLevel: JpShindoScale.jmaIndexFromKanameishiLevel(
                station.kaLevel,
              ),
              intensity: JpShindoScale.rawShindoFromKanameishiLevel(
                station.kaLevel,
              ),
              latitude: station.coordinate.latitude,
              longitude: station.coordinate.longitude,
              observedAt:
                  station.lastDataTime ?? station.lastUpdate ?? DateTime.now(),
              rising: station.detectState == 1,
              strong: station.detectState >= 6,
            ),
          );
        }
      }
    }
    final archiveStamp = omitDerivedSinks ? null : (receipt ?? transitionAt);
    final receivedAt = yahooBridgeGeneration == null
        ? DateTime.now()
        : archiveStamp ?? DateTime.now();
    final original = StationHistoryCapture.instance.original('$source.nied');
    final generation = yahooBridgeGeneration;
    final yahooDisplay = generation == null || time == null
        ? null
        : MapDragTrace.measure('RQ/stations.yahooOwner.encode', () {
            final bytes = NiedDisplayFrame.encodeStations(
              stations,
              generation: generation,
              frameStampMicros: time!.microsecondsSinceEpoch,
            );
            if (bytes == null) return null;
            final station = NiedDisplayFrame.decode(bytes);
            if (station == null) return null;
            final grid = NiedDisplayDetectionFrame.encode(
              detection,
              generation: generation,
              catalogueSignature: station.catalogueSignature,
              frameStampMicros: station.frameStampMicros,
            );
            return grid == null ? null : (bytes, grid);
          });
    final yahooArchive =
        generation == null || history == null || archiveStamp == null
        ? null
        : MapDragTrace.measure(
            'RQ/stations.yahooOwner.archivePrepare',
            () => StationHistoryFrame(
              receivedAt: archiveStamp,
              snapshot: history,
              originalJson: transitionAt == null ? original : null,
            ),
          );
    output.send(
      NiedPipelineFrame(
        source,
        frame,
        detection,
        eventDetection,
        history,
        original,
        time,
        receivedAt,
        List.of(signals),
        Isolate.current.debugName,
        _layerSignature(),
        automation,
        {
          'method': SrevSourceProjection.method,
          'submitted': _hypFrames,
          'completed': _hypFrames,
          'lastComputeUs': _hypUs,
          'maxComputeUs': _maxHypUs,
          'pending': 0,
          'maxPending': 0,
        },
        ingressRevision,
        yahooDisplay,
        yahooArchive,
        generation == null
            ? null
            : HostedNiedRows.encode(frame, separateCatalogue: true),
        receipt,
        _encodedCatalogue,
        transitionAt,
        source == 'jian' || source == 'whews'
            ? niedMotionPeaks(stations)
            : monitor.motion,
      ),
    );
    signals.clear();
  }

  String _layerSignature() {
    if (stations.isEmpty) return '0|idle:0:0:0:-1';
    final signature = detector.preparedLayerSignature;
    if (signature == null) {
      throw StateError('Native NIED layer projection missing');
    }
    return signature;
  }

  Future<void> close() async {
    closed = true;
    monitor.stop();
    image.stop();
    yahoo.stop();
    whews.dispose();
    jian.dispose();
    detector.reset(detachStations: true, emitSnapshot: false);
    inference.reset();
    array.dispose();
    for (final subscription in subscriptions) {
      unawaited(subscription.cancel());
    }
    NiedBackgroundWorker.instance.stop();
    await Future.wait([whews.closed, jian.closed]);
  }
}

Map<String, dynamic> _niedFrameHistory(
  List<NiedStation> stations,
  String source,
  ShakeDetectionSnapshot detection,
) {
  return snapshotSourcePayload(
    niedHistorySnapshot(stations, source, detection),
  );
}
