import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../models/station_history_frame.dart';
import '../../models/source_payload.dart';
import '../debug/map_drag_trace.dart';
import '../foreground_station_payload.dart';
import '../station_history_capture.dart';
import 'cwa_station_service.dart';
import 'seisjs_service.dart';
import 'kma_monitor.dart';
import 'palert_service.dart';
import 'api_json_decoder.dart';
import 'station_json_decoder.dart';

const _hostedArchiveFlag = 0x01;
const _hostedPAlertFlag = 0x02;

bool isHostedPAlertBinaryPacket(ByteData data) =>
    data.lengthInBytes >= 2 && (data.getUint8(0) & _hostedPAlertFlag) != 0;

/// Only acknowledged background archives can omit the duplicated raw JSON.
Uint8List encodeHostedPAlertDisplay(
  Map<String, dynamic> payload, {
  required bool archived,
}) {
  final display = archived
      ? (Map<String, dynamic>.of(payload)..remove('originalJson'))
      : payload;
  final encoded = const StandardMessageCodec().encodeMessage(display)!;
  return Uint8List(encoded.lengthInBytes + 1)
    ..[0] = _hostedPAlertFlag | (archived ? _hostedArchiveFlag : 0)
    ..setRange(
      1,
      encoded.lengthInBytes + 1,
      encoded.buffer.asUint8List(encoded.offsetInBytes, encoded.lengthInBytes),
    );
}

/// Sends exact prepared display bytes using a reusable, display-only isolate.
final class HostedPAlertDisplayEncoder {
  final _worker =
      _HostedPAlertCodecWorker<
        (Map<String, dynamic>, bool),
        TransferableTypedData
      >(_pAlertDisplayWorker, 'RQHostedPAlertDisplay');

  Future<Uint8List> encode(
    Map<String, dynamic> payload, {
    required bool archived,
  }) async {
    // An accepted archive retains raw JSON only in the fallback map.
    final display = archived
        ? (Map<String, dynamic>.of(payload)..remove('originalJson'))
        : payload;
    final bytes = await _worker.run((
      display,
      archived,
    ), trace: 'RQ/stations.palert.binaryDispatch');
    return bytes.materialize().asUint8List();
  }

  void close() => _worker.close();
}

/// Internal UI-only data. The raw display map remains unchanged and available
/// for fallback, recording and other existing consumers.
final class HostedPAlertPreparedDisplay {
  const HostedPAlertPreparedDisplay({
    required this.stations,
    required this.dataTime,
    required this.receivedTime,
  });

  static const payloadKey = '_rqPAlertPrepared';
  static const detectionSupersededKey = '_rqPAlertDetectionSuperseded';

  final List<PAlertStation> stations;
  final DateTime? dataTime;
  final DateTime? receivedTime;
}

final class HostedPAlertForegroundDecoder {
  final _worker =
      _HostedPAlertCodecWorker<TransferableTypedData, Map<String, dynamic>>(
        _pAlertForegroundDecodeWorker,
        'RQHostedPAlertForegroundDecode',
      );

  Future<Map<String, dynamic>> decode(ByteData data) {
    if (!isHostedPAlertBinaryPacket(data)) {
      throw ArgumentError('Missing P-Alert display marker');
    }
    // Take ownership before the async channel callback yields. Only this
    // bounded copy runs on the foreground isolate; the nested codec does not.
    final input = MapDragTrace.measure(
      'RQ/stations.palert.foregroundDetach',
      () => TransferableTypedData.fromList([
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      ]),
    );
    return _worker.run(input, trace: 'RQ/stations.palert.foregroundDispatch');
  }

  void close() => _worker.close();
}

/// Orders sideband observation and final stream handoff without parking alerts
/// behind display decode or its transport ACK.
final class HostedPAlertForegroundHandoff {
  int _signalEpoch = 0;
  int _lifecycleEpoch = 0;

  void observeSideband(Map<String, dynamic> payload) {
    if (payload['kind'] == 'signal' &&
        payload['source'] == 'palert' &&
        (payload['action'] == 'detected' || payload['action'] == 'expired')) {
      _signalEpoch++;
    }
  }

  void invalidateLifecycle() => _lifecycleEpoch++;

  Future<bool> accept({
    required Future<Map<String, dynamic>> Function() decode,
    required bool Function() canAccept,
    required void Function(Map<String, dynamic>) emit,
  }) async {
    if (!canAccept()) return false;
    final signalEpoch = _signalEpoch;
    final lifecycleEpoch = _lifecycleEpoch;
    final payload = await decode();
    if (!canAccept() || lifecycleEpoch != _lifecycleEpoch) return false;
    if (payload['kind'] != 'palert' ||
        payload[HostedPAlertPreparedDisplay.payloadKey]
            is! HostedPAlertPreparedDisplay) {
      return false;
    }
    if (signalEpoch != _signalEpoch) {
      payload[HostedPAlertPreparedDisplay.detectionSupersededKey] = true;
    }
    emit(payload);
    return true;
  }
}

/// A reusable worker with a single in-flight codec operation. Errors do not
/// ACK display delivery; a later operation may recreate an exited worker.
final class _HostedPAlertCodecWorker<Input, Output> {
  _HostedPAlertCodecWorker(this.entry, this.debugName);

  final void Function(SendPort) entry;
  final String debugName;
  ReceivePort? _receive;
  Isolate? _isolate;
  Completer<SendPort>? _ready;
  Completer<Output>? _job;
  bool _closed = false;

  Future<Output> run(Input input, {required String trace}) async {
    if (_closed || _job != null) {
      throw StateError('P-Alert display codec unavailable');
    }
    final ready = _ready ?? _start();
    final control = await ready.future;
    if (_closed || !identical(_ready, ready) || _job != null) {
      throw StateError('P-Alert display codec unavailable');
    }
    final job = _job = Completer<Output>();
    try {
      MapDragTrace.measure(trace, () => control.send(input));
    } on Object {
      _job = null;
      rethrow;
    }
    return job.future;
  }

  Completer<SendPort> _start() {
    final receive = _receive = ReceivePort();
    final ready = _ready = Completer<SendPort>();
    receive.listen((Object? message) {
      if (message is SendPort && !ready.isCompleted) {
        ready.complete(message);
      } else if (message is Output) {
        final job = _job;
        _job = null;
        job?.complete(message);
      } else if (message == false) {
        final job = _job;
        _job = null;
        job?.completeError(StateError('P-Alert display codec rejected value'));
      } else {
        _detach(receive, StateError('P-Alert display worker exited: $message'));
      }
    });
    unawaited(() async {
      try {
        final isolate = await Isolate.spawn(
          entry,
          receive.sendPort,
          debugName: debugName,
          onExit: receive.sendPort,
          onError: receive.sendPort,
        );
        if (identical(_receive, receive)) {
          _isolate = isolate;
        } else {
          isolate.kill(priority: Isolate.immediate);
        }
      } on Object catch (error) {
        _detach(receive, error);
      }
    }());
    return ready;
  }

  void _detach(ReceivePort receive, Object error) {
    if (!identical(_receive, receive)) return;
    _receive = null;
    receive.close();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    final ready = _ready;
    _ready = null;
    if (ready != null && !ready.isCompleted) ready.completeError(error);
    final job = _job;
    _job = null;
    job?.completeError(error);
  }

  void close() {
    _closed = true;
    final receive = _receive;
    if (receive != null) {
      _detach(receive, StateError('P-Alert display worker closed'));
    }
  }
}

void _pAlertDisplayWorker(SendPort output) {
  final control = ReceivePort();
  output.send(control.sendPort);
  control.listen((Object? request) {
    final (payload, archived) = request! as (Map<String, dynamic>, bool);
    try {
      final bytes = MapDragTrace.measure(
        'RQ/stations.palert.binaryEncode',
        () => encodeHostedPAlertDisplay(payload, archived: archived),
      );
      output.send(TransferableTypedData.fromList([bytes]));
    } on Object {
      output.send(false);
    }
  });
}

void _pAlertForegroundDecodeWorker(SendPort output) {
  final control = ReceivePort();
  output.send(control.sendPort);
  control.listen((Object? request) {
    try {
      final data = (request! as TransferableTypedData)
          .materialize()
          .asByteData();
      final payload = MapDragTrace.measure(
        'RQ/stations.palert.foregroundDecode',
        () => HostedStationWorkerFrame.decodeDisplay(data),
      );
      if (payload['kind'] != 'palert') {
        output.send(false);
        return;
      }
      // Station rows often share the same observation/receipt timestamp. Keep
      // the cache local to this display packet, including invalid parse results.
      final times = <String, DateTime?>{};
      DateTime? displayTime(dynamic raw) {
        if (raw == null) return null;
        final key = raw.toString();
        return times.putIfAbsent(key, () => DateTime.tryParse(key));
      }

      payload[HostedPAlertPreparedDisplay.payloadKey] = MapDragTrace.measure(
        'RQ/stations.palert.foregroundNormalize',
        () => HostedPAlertPreparedDisplay(
          stations: ForegroundStationPayload.decodePAlert(
            payload['stations'],
            nativeDisplay: payload['nativeDisplay'] == true,
            displayTime: displayTime,
          ),
          dataTime: ForegroundStationPayload.frameTime(payload),
          receivedTime: DateTime.tryParse(
            payload['receivedTime']?.toString() ?? '',
          ),
        ),
      );
      MapDragTrace.measure(
        'RQ/stations.palert.foregroundReturn',
        () => output.send(payload),
      );
    } on Object {
      output.send(false);
    }
  });
}

/// P-Alert display-only submission lane. Irrecoverable ACK loss is not
/// retried on the binary channel; explicit rejection uses the full payload.
final class HostedPAlertDisplayQueue {
  HostedPAlertDisplayQueue({
    required this.canUseBinary,
    required this.sendBinary,
    required this.sendLegacy,
    required this.encode,
    this.maxQueuedBinary = 3,
  });

  final bool Function(bool archived) canUseBinary;
  final Future<ByteData?> Function(ByteData) sendBinary;
  final void Function(Map<String, dynamic>) sendLegacy;
  final Future<Uint8List> Function(
    Map<String, dynamic>, {
    required bool archived,
  })
  encode;
  final int maxQueuedBinary;
  Future<void> _tail = Future<void>.value();
  int _queuedBinary = 0;

  /// A null return leaves non-frame messages on their immediate path.
  Future<void>? enqueueIfFrame(Map<String, dynamic> payload) {
    if (payload['kind'] != 'palert') return null;
    final archived = payload['backgroundRecorded'] == true;
    return _enqueue(
      archived,
      () => encode(payload, archived: archived),
      () => sendLegacy(payload),
    );
  }

  /// Shares the legacy producer's FIFO and backpressure/ACK rules. No map
  /// materialization on the merged platform thread for an accepted packet.
  Future<void> enqueuePrepared(
    HostedStationWorkerFrame frame,
    bool archived,
    void Function() fallback,
  ) => _enqueue(archived, () => frame.display, fallback);

  Future<void> _enqueue(
    bool archived,
    FutureOr<Uint8List> Function() bytesForFrame,
    void Function() fallback,
  ) {
    final admitted = _queuedBinary < maxQueuedBinary;
    if (admitted) _queuedBinary++;
    if (!admitted) {
      MapDragTrace.mark('RQ/stations.palert.binaryBackpressure');
    }
    final next = _tail.then((_) async {
      try {
        if (admitted && canUseBinary(archived)) {
          try {
            final bytes = await bytesForFrame();
            // Visibility/recording can change while the worker encodes.
            if (canUseBinary(archived)) {
              final ack = await sendBinary(ByteData.sublistView(bytes));
              if (ack?.lengthInBytes == 1 && ack!.getUint8(0) == 1) {
                MapDragTrace.mark('RQ/stations.palert.binaryAccepted');
                return;
              }
            }
          } on Object catch (error) {
            debugPrint('[Hosted P-Alert binary fallback] $error');
          }
        }
        fallback();
      } finally {
        if (admitted) _queuedBinary--;
      }
    });
    _tail = next.catchError((Object error) {
      debugPrint('[Hosted P-Alert forwarding] $error');
    });
    return _tail;
  }
}

/// Android BinaryCodec payload: one flags byte followed by a complete
/// StandardMessageCodec display value. The heavy value is encoded on the worker.
final class HostedStationWorkerFrame {
  HostedStationWorkerFrame(
    this.kind,
    this._fullDisplay,
    this._archive, [
    this._archiveDisplay,
    this.displayOnly = false,
  ]);

  final bool displayOnly;

  static const _codec = StandardMessageCodec();
  final String kind;
  final Uint8List _fullDisplay;
  final Uint8List? _archiveDisplay;
  bool _archived = false;
  Uint8List get display =>
      _archived ? (_archiveDisplay ?? _fullDisplay) : _fullDisplay;
  final TransferableTypedData? _archive;

  Map<String, dynamic> legacyDisplay() =>
      decodeDisplay(ByteData.sublistView(display));

  static Map<String, dynamic> decodeDisplay(ByteData data) {
    if (data.lengthInBytes < 2)
      throw const FormatException('Empty station envelope');
    final payload = ByteData.sublistView(data, 1);
    final aligned = payload.offsetInBytes % 8 == 0
        ? payload
        : ByteData.sublistView(
            Uint8List.fromList(
              payload.buffer.asUint8List(
                payload.offsetInBytes,
                payload.lengthInBytes,
              ),
            ),
          );
    final raw = Map<String, dynamic>.from(
      _codec.decodeMessage(aligned)! as Map,
    );
    if ((data.getUint8(0) & _hostedArchiveFlag) != 0) {
      raw['backgroundRecorded'] = true;
    }
    return raw;
  }

  void setArchived(bool accepted) {
    _archived = accepted;
    display[0] =
        (kind == 'palert' ? _hostedPAlertFlag : 0) |
        (accepted ? _hostedArchiveFlag : 0);
  }

  StationHistoryFrame? takeArchive() {
    final transfer = _archive;
    if (transfer == null) return null;
    final value =
        _codec.decodeMessage(transfer.materialize().asByteData())! as List;
    Map<String, dynamic>? unpack(Object? raw) {
      if (raw == null) return null;
      if (raw is Uint8List) {
        return PackedSourceJson(raw).root as Map<String, dynamic>;
      }
      return Map<String, dynamic>.from(raw as Map);
    }

    return StationHistoryFrame(
      receivedAt: DateTime.fromMicrosecondsSinceEpoch(
        value[0] as int,
        isUtc: true,
      ),
      snapshot: unpack(value[1])!,
      originalJson: unpack(value[2]),
    );
  }

  @visibleForTesting
  static TransferableTypedData encodeDisplay(Map<String, dynamic> payload) {
    final data = _codec.encodeMessage(payload)!;
    // One typed copy; no Android Java JSON round trip.
    return TransferableTypedData.fromList([
      Uint8List(1),
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    ]);
  }

  @visibleForTesting
  static TransferableTypedData? encodeArchive(StationHistoryFrame? frame) {
    if (frame == null) return null;
    Object? pack(Map<String, dynamic>? value) {
      if (value == null) return null;
      final existing = packedSourceJsonTransport(value);
      if (existing != null && existing.$2 == 0) return existing.$1;
      // An already packed Rust CWA archive stays untouched. For a Dart PEWS
      // archive build its owned tree here, not on Android's merged main/UI tid.
      if (StationJsonDecoder.nativeSupported) {
        final document = decodeApiJsonDocument(
          JsonUtf8Encoder().convert(value),
        );
        if (document is Map<String, dynamic>) {
          final packed = packedSourceJsonTransport(document);
          if (packed != null && packed.$2 == 0) return packed.$1;
        }
      }
      return value;
    }

    final data = _codec.encodeMessage([
      frame.receivedAt.microsecondsSinceEpoch,
      pack(frame.snapshot),
      pack(frame.originalJson),
    ])!;
    return TransferableTypedData.fromList([
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    ]);
  }
}

/// Single owner per hosted source. Never starts a second network connection
/// while this worker is alive; on failure the manager can resume legacy only
/// after the isolate has exited.
final class HostedStationSourceWorker {
  HostedStationSourceWorker({
    required this.kind,
    required this.onFrame,
    required this.onStatus,
    required this.onSignal,
    required this.onFailure,
  });

  final String kind;
  final void Function(HostedStationWorkerFrame) onFrame;
  final void Function(bool) onStatus;
  final void Function(int?, String?) onSignal;
  final void Function() onFailure;
  Isolate? _isolate;
  SendPort? _control;
  ReceivePort? _port;
  Completer<void>? _exited;
  bool _wantRun = false;
  int _sensitivity = 2;
  bool _recording = false;
  bool _failed = false;
  bool _alertActive = false;

  Future<void> start() async {
    if (_wantRun) return;
    await _exited?.future;
    if (_wantRun) return;
    _wantRun = true;
    _failed = false;
    final port = _port = ReceivePort();
    final done = _exited = Completer<void>();
    port.listen((dynamic message) {
      if (message == null) {
        _isolate = null;
        _control = null;
        _port = null;
        port.close();
        _exited = null;
        final fallback = _wantRun;
        _wantRun = false;
        done.complete();
        if (kind == 'palert' && _alertActive) {
          _alertActive = false;
          onSignal(null, null);
        }
        if (fallback) onFailure();
        return;
      }
      if (message is SendPort) {
        _control = message;
        message.send(_wantRun ? _recording : 'stop');
        if (_wantRun && kind == 'palert') message.send(_sensitivity);
        return;
      }
      if (!_wantRun || _failed || message is! List || message.isEmpty) return;
      switch (message[0]) {
        case 'frame':
          final bytes = (message[1] as TransferableTypedData)
              .materialize()
              .asUint8List();
          onFrame(
            HostedStationWorkerFrame(
              kind,
              bytes,
              message[2] as TransferableTypedData?,
              (message.length > 3 ? message[3] as TransferableTypedData? : null)
                  ?.materialize()
                  .asUint8List(),
              message.length > 4 && message[4] == true,
            ),
          );
        case 'status':
          onStatus(message[1] as bool);
        case 'signal':
          _alertActive = message[1] != null;
          onSignal(message[1] as int?, message[2] as String?);
        default:
          // The VM sends uncaught errors as two strings, followed by exit.
          _failed = true;
          debugPrint('[Hosted station worker $kind] ${message.first}');
      }
    });
    try {
      final isolate = await Isolate.spawn(
        _runWorker,
        (port.sendPort, kind, _recording, _sensitivity),
        debugName: 'RQHostedStation-$kind',
        onError: port.sendPort,
        onExit: port.sendPort,
      );
      if (identical(_port, port)) _isolate = isolate;
    } on Object catch (error) {
      debugPrint('[Hosted station worker $kind startup] $error');
      if (identical(_port, port)) port.sendPort.send(null);
    }
  }

  void setSensitivity(int value) {
    _sensitivity = value;
    _control?.send(value);
  }

  void setRecording(bool recording) {
    _recording = recording;
    _control?.send(recording);
  }

  Future<void> stop() async {
    final done = _exited?.future;
    _wantRun = false;
    _control?.send('stop');
    if (done == null) return;
    try {
      await done.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      _isolate?.kill(priority: Isolate.immediate);
      await done;
    }
  }
}

/// A trace classification, not a filter. A clockless frame may still carry
/// catalogue, observations, or detector changes needed by the display.
@visibleForTesting
String hostedPAlertArchiveTraceClass(
  Map<String, dynamic> display, {
  required bool transition,
}) {
  if (transition) return 'transition';
  final receipt = display['receivedTime'];
  if (receipt == null) {
    final rows = display['stations'];
    return rows is List && rows.isEmpty && display['originalJson'] == null
        ? 'noReceiptEmpty'
        : 'noReceiptWithData';
  }
  return receipt is String && DateTime.tryParse(receipt) != null
      ? 'observation'
      : 'invalidReceipt';
}

// Identity and real receipt, not station count, distinguish catalogue initialization.
bool hostedPAlertCatalogueOnly(
  Map<String, dynamic> display, {
  required bool transition,
}) {
  if (transition ||
      display['receivedTime'] != null ||
      display['dataTime'] != null)
    return false;
  final raw = display['originalJson'];
  // Native Original.metadata is a real catalogue reply, not a PGA/PGV observation.
  if (raw != null && (raw is! Map || raw.keys.any((k) => k != 'metadata')))
    return false;
  if ((display['detectedStationIds'] as List?)?.isNotEmpty == true ||
      (display['detectionGrid'] as List?)?.isNotEmpty == true)
    return false;
  final rows = display['stations'];
  if (rows is! List) return false;
  for (final row in rows) {
    if (row is! Map ||
        row['dataTime'] != null ||
        row['receivedAt'] != null ||
        row['pgaGal'] != null ||
        row['pgvCms'] != null)
      return false;
  }
  return true;
}

StationHistoryFrame? hostedPAlertArchive(
  Map<String, dynamic> display, {
  DateTime? transitionAt,
}) {
  final text = display['receivedTime'];
  final time =
      transitionAt ?? (text is String ? DateTime.tryParse(text) : null);
  if (time == null) return null;
  final original = display['originalJson'];
  return StationHistoryFrame(
    receivedAt: time,
    snapshot: Map<String, dynamic>.of(display)
      ..remove('originalJson')
      ..remove('layerSignature'),
    originalJson: original is Map<String, dynamic> ? original : null,
  );
}

void _runWorker((SendPort, String, bool, int) args) {
  final (output, kind, initialRecording, sensitivity) = args;
  var recording = initialRecording;
  final control = ReceivePort();
  output.send(control.sendPort);
  void status(bool connected) => output.send(['status', connected]);
  void signal(int? level) => output.send([
    'signal',
    level,
    level == null ? null : DateTime.now().toUtc().toIso8601String(),
  ]);
  void emit(
    Map<String, dynamic> display,
    StationHistoryFrame? archive, {
    bool displayOnly = false,
  }) {
    TransferableTypedData? prepared;
    try {
      prepared = HostedStationWorkerFrame.encodeArchive(archive);
    } on Object catch (error) {
      if (kind == 'palert') {
        MapDragTrace.mark('RQ/stations.worker.palert.archiveEncodeError');
      }
      debugPrint('[Hosted station worker archive preparation] $error');
    }
    output.send([
      'frame',
      HostedStationWorkerFrame.encodeDisplay(display),
      prepared,
      if (kind == 'palert' &&
          prepared != null &&
          display.containsKey('originalJson'))
        HostedStationWorkerFrame.encodeDisplay(
          Map.of(display)..remove('originalJson'),
        )
      else
        null,
      displayOnly,
    ]);
  }

  final cwa = kind == 'cwa' ? CwaStationService() : null;
  final kma = kind == 'kma' ? KmaMonitorService() : null;
  final seis = kind == 'seisjs' ? SeisJsService() : null;
  final palert = kind == 'palert' ? PAlertService() : null;
  late final StreamSubscription<Object?> subscription;
  if (cwa != null) {
    cwa.onStatusChanged = status;
    cwa.onShakeDetected = signal;
    cwa.onShakeExpired = () => signal(null);
    subscription = cwa.stationStream.listen((stations) {
      MapDragTrace.measure('RQ/stations.worker.cwa', () {
        final display = ForegroundStationPayload.cwa(
          stations,
          dataTime: cwa.dataTimeNotifier.value,
          includeOriginalJson: recording,
          layerSignature: cwa.nativeLayerSignature,
        );
        StationHistoryFrame? archive;
        if (cwa.nativeActive) {
          try {
            final candidate = StationHistoryCapture.instance.latestFor('cwa');
            if (candidate != null &&
                StationHistoryCapture.matchesDisplayFrame(candidate, display)) {
              archive = candidate;
            }
          } on Object catch (error) {
            debugPrint('[Hosted station worker CWA archive fallback] $error');
          }
        }
        emit(display, archive);
      });
    });
    cwa.start();
  } else if (kma != null) {
    kma.managedRelayRecording = () =>
        true; // retain true ingress for a possible first-EEW seed
    kma.onStatusChanged = status;
    kma.onShakeDetected = signal;
    kma.onShakeExpired = () => signal(null);
    subscription = kma.stationStream.listen((stations) {
      MapDragTrace.measure('RQ/stations.worker.kma', () {
        final archive = kma.relayArchiveFor(stations);
        emit(
          archive?.snapshot ??
              ForegroundStationPayload.kma(
                stations,
                dataTime: kma.dataTimeNotifier.value,
                layerSignature: kma.nativeLayerSignature,
              ),
          archive,
        );
      });
    });
    kma.connect();
  } else if (seis != null) {
    seis.onStatusChanged = status;
    subscription = seis.stationStream.listen((stations) {
      MapDragTrace.measure('RQ/stations.worker.seisjs', () {
        final display = ForegroundStationPayload.seisjs(
          stations,
          dataTime: seis.dataTimeNotifier.value,
          includeOriginalJson: recording,
          layerSignature: seis.nativeLayerSignature,
        );
        StationHistoryFrame? archive;
        if (seis.nativeActive) {
          try {
            final candidate = StationHistoryCapture.instance.latestFor(
              'seisjs',
            );
            if (candidate != null &&
                StationHistoryCapture.matchesDisplayFrame(candidate, display))
              archive = candidate;
          } on Object catch (error) {
            debugPrint(
              '[Hosted station worker SeisJS archive fallback] $error',
            );
          }
        }
        // Native SeisJS retains its original lazily on the matched archive,
        // not necessarily in StationHistoryCapture.original(). Keep it on the
        // unacknowledged path too, in case recording races an active window.
        final original = archive?.originalJson;
        emit(
          original != null && !display.containsKey('originalJson')
              ? {...display, 'originalJson': original}
              : display,
          archive,
        );
      });
    });
    seis.connect();
  } else if (palert != null) {
    palert.setSensitivity(sensitivity);
    palert.onStatusChanged = status;
    palert.onShakeDetected = signal;
    palert.onShakeExpired = () => signal(null);
    void publish({DateTime? transitionAt}) {
      MapDragTrace.measure('RQ/stations.worker.palert', () {
        final snapshot = palert.historySnapshot(includeOriginalJson: true);
        final signature = palert.nativeLayerSignature;
        final display = signature.isEmpty
            ? snapshot
            : {...snapshot, 'layerSignature': signature};
        if (MapDragTrace.enabled) {
          final traceClass = hostedPAlertArchiveTraceClass(
            display,
            transition: transitionAt != null,
          );
          MapDragTrace.mark('RQ/stations.worker.palert.frame.$traceClass');
        }
        StationHistoryFrame? archive;
        try {
          archive = hostedPAlertArchive(display, transitionAt: transitionAt);
        } on Object catch (error) {
          MapDragTrace.mark('RQ/stations.worker.palert.archiveBuildError');
          debugPrint('[Hosted station P-Alert archive prepare] $error');
        }
        final displayOnly = hostedPAlertCatalogueOnly(
          display,
          transition: transitionAt != null,
        );
        emit(
          recording ? display : (Map.of(display)..remove('originalJson')),
          archive,
          displayOnly: displayOnly,
        );
      });
    }

    palert.onDetectionChanged = (_) {
      // The native delivery calls this immediately before delivering alarm
      // signals and posting the asynchronous station stream event. Keep
      // signals immediate and emit the transition before the next port event.
      final transition = DateTime.now();
      scheduleMicrotask(() => publish(transitionAt: transition));
    };
    subscription = palert.stationStream.listen((_) => publish());
    palert.start();
  } else {
    throw ArgumentError.value(kind, 'kind');
  }
  control.listen((dynamic message) async {
    if (message is bool) {
      recording = message;
    } else if (message is int) {
      palert?.setSensitivity(message);
    } else if (message == 'stop') {
      control.close();
      await subscription.cancel();
      cwa?.stop();
      kma?.disconnect();
      seis?.disconnect();
      palert?.stop();
      Isolate.exit();
    }
  });
}
