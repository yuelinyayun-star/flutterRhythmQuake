import 'dart:async';

import 'api_json_decoder.dart';
import 'native_whews_ingress_stub.dart'
    if (dart.library.io) 'native_whews_ingress_io.dart';
import '../station_history_capture.dart';

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import '../../core/utils/quake_time.dart';
import 'whews_socket_client.dart';
import 'source_connection_lifecycle.dart';
import 'station_json_decoder.dart';
import 'station_json_values.dart';

enum WhewsStationKind { nied, snet, kma }

class WhewsStationFrame {
  const WhewsStationFrame({
    required this.kind,
    required this.dataTime,
    required this.coordinates,
    required this.values,
    this.receivedAt,
    this.transitionAt,
    this.source = 'whews',
    this.codes = const [],
    this.names = const [],
    this.regions = const [],
    this.stationTypes = const [],
    this.pga = const [],
    this.pgv = const [],
    this.originalJson,
  });

  final WhewsStationKind kind;
  final DateTime dataTime;
  // Actual local ingress time; absent on metadata/expiry frames.
  final DateTime? receivedAt;
  // Local expiry/clear of a previously published observation, not a network receipt.
  final DateTime? transitionAt;
  final List<LatLng> coordinates;
  final List<double> values;
  final String source;
  final List<String> codes;
  final List<String> names;
  final List<String> regions;
  final List<String> stationTypes;
  final List<double> pga;
  final List<double> pgv;
  final Map<String, dynamic>? originalJson;
}

class WhewsStationService {
  WhewsStationService({
    required this.kind,
    String apiToken = '',
    this.socketFactory = WhewsSocketClient.new,
    StationJsonDecoder? jsonDecoder,
    this.legacyNiedProjectionForTest = false,
    this.legacyKmaProjectionForTest = false,
    this.legacyNiedWatchForTest = false,
    this.watchNowForTest,
    this.legacyStationClearForTest = false,
    this.legacyStationMetadataForTest = false,
    this.legacyStationOrderForTest = false,
  }) : _apiToken = apiToken.trim(),
       _jsonDecoder = jsonDecoder ?? StationJsonDecoder();

  static const String niedEnabledPreferenceKey =
      'api_source_whews_nied_enabled';
  static const String snetEnabledPreferenceKey =
      'api_source_whews_snet_enabled';
  static const String kmaEnabledPreferenceKey =
      'api_source_whews_kma_station_enabled';

  final WhewsStationKind kind;
  @visibleForTesting
  final bool legacyNiedProjectionForTest;
  @visibleForTesting
  final bool legacyKmaProjectionForTest;
  @visibleForTesting
  final bool legacyNiedWatchForTest;
  @visibleForTesting
  final DateTime Function()? watchNowForTest;
  @visibleForTesting
  final bool legacyStationClearForTest;
  bool get _nativeClear =>
      _nativeStationProjection && !legacyStationClearForTest;

  @visibleForTesting
  final bool legacyStationMetadataForTest;
  bool get _usesNativeMetadata =>
      _nativeStationProjection && !legacyStationMetadataForTest;
  @visibleForTesting
  final bool legacyStationOrderForTest;
  DateTime _watchNow() => watchNowForTest?.call() ?? DateTime.now();
  bool get _usesNativeWatch =>
      !legacyNiedWatchForTest &&
      kind == WhewsStationKind.nied &&
      _nativeStationProjection;
  bool get _nativeStationProjection =>
      NativeWhewsIngress.windowsDefault &&
      (kind == WhewsStationKind.nied && !legacyNiedProjectionForTest ||
          kind == WhewsStationKind.kma && !legacyKmaProjectionForTest);
  bool get _isKma => kind == WhewsStationKind.kma;
  NativeWhewsIngress? _nativeStationIngress;
  NativeWhewsIngress _openNativeStation() =>
      _nativeStationIngress ??= NativeWhewsIngress.forStation(kma: _isKma);
  Map<String, dynamic>? _projectStation(Map<String, dynamic> frame) =>
      _openNativeStation().projectStation(frame, kma: _isKma);

  // Only marshal original scalar values. Rust validates numeric types/ranges.
  static Object? _wireScalar(Object? value) {
    if (value is double && !value.isFinite) return value.toString();
    return value is num || value is String ? value : null;
  }

  static Object? _wireList(Object? value) =>
      value is List ? value.map(_wireScalar).toList(growable: false) : null;

  static DateTime? _nativeInstant(Map<String, dynamic> time) {
    final parts = (time['civil'] as List).cast<int>();
    final utc = time['isUtc'] == true;
    final make = utc ? DateTime.utc : DateTime.new;
    final DateTime date;
    try {
      date = make(
        parts[0],
        parts[1],
        parts[2],
        parts[3],
        parts[4],
        parts[5],
        parts[6] ~/ 1000,
        parts[6] % 1000,
      );
    } on ArgumentError {
      return null;
    }
    return utc
        ? date
        : QuakeTime.wallClockToUtc(
            date,
            Duration(minutes: time['sourceMinutes'] as int),
          );
  }

  final StationJsonDecoder _jsonDecoder;
  bool _hasDecodeCatalogue = false;
  final WhewsSocketClient Function({
    required String url,
    required String apiToken,
    required void Function(dynamic) onMessage,
    void Function(WhewsSocketState)? onStateChanged,
  })
  socketFactory;
  static const observationTimeout = Duration(seconds: 90);
  Timer? _observationTimer;
  DateTime? _observationDeadline;
  String _apiToken;
  WhewsSocketClient? _client;
  final _closing = SourceConnectionBarrier();
  Future<void> get closed => _closing.wait();
  List<LatLng> _coordinates = const [];
  DateTime? _lastDataTime;
  bool _startRequested = false;
  bool _hasPublishedStations = false;

  final ValueNotifier<WhewsSocketState> stateNotifier =
      ValueNotifier<WhewsSocketState>(WhewsSocketState.disconnected);
  final StreamController<WhewsStationFrame> _frameController =
      StreamController<WhewsStationFrame>.broadcast();

  Stream<WhewsStationFrame> get frameStream => _frameController.stream;

  String get _url => switch (kind) {
    WhewsStationKind.nied => 'wss://api.2v8.cn/ws/nied',
    WhewsStationKind.snet => 'wss://api.2v8.cn/ws/snet',
    WhewsStationKind.kma => 'wss://api.2v8.cn/ws/kma_station',
  };

  String get _stationFrameType => switch (kind) {
    WhewsStationKind.nied => 'nied_stations_update',
    WhewsStationKind.snet => 'snet_stations_update',
    WhewsStationKind.kma => 'kma_stations_update',
  };

  void setApiToken(String apiToken) {
    final next = apiToken.trim();
    if (next == _apiToken) return;
    _apiToken = next;
    if (next.isEmpty) {
      _closeClient();
      if (_startRequested) {
        stateNotifier.value = WhewsSocketState.unauthorized;
      }
      return;
    }
    final client = _client;
    if (client != null) {
      client.setApiToken(next);
    } else if (_startRequested) {
      _openClient();
    }
  }

  void start() {
    _startRequested = true;
    if (_client != null) return;
    _openClient();
  }

  void _openClient() {
    if (_client != null) return;
    if (_nativeStationProjection) {
      try {
        _openNativeStation();
        if (!legacyStationOrderForTest) {
          try {
            NativeWhewsIngress.stationAfter(0, 0, false);
          } on ArgumentError catch (error) {
            throw StateError(
              'Required WHEWS station order ABI unavailable: $error',
            );
          }
        }
        if (_usesNativeWatch) {
          try {
            NativeWhewsIngress.niedWatchClock(0, 0, 0);
          } on ArgumentError catch (error) {
            throw StateError(
              'Required native NIED observation watchdog ABI unavailable: $error',
            );
          }
        }
        if (_usesNativeMetadata &&
            _projectStation({
                  'mode': 'metadataGenerationCapability',
                })?['version'] !=
                1) {
          throw StateError(
            'Required WHEWS station metadata generation ABI unavailable',
          );
        }
        if (_nativeClear &&
            _projectStation({'mode': 'clearPublished'})?['clear'] is! bool) {
          throw StateError(
            'Required WHEWS station clear transition ABI unavailable',
          );
        }
      } catch (_) {
        _nativeStationIngress?.dispose();
        _nativeStationIngress = null;
        stateNotifier.value = WhewsSocketState.error;
        rethrow;
      }
    }
    final client = socketFactory(
      url: _url,
      apiToken: _apiToken,
      onMessage: _handleMessage,
      onStateChanged: _handleSocketState,
    );
    _client = client;
    client.frameDecoder = _decodeFrame;
    client.binaryFrameDecoder = _decodeFrameBytes;
    client.start();
  }

  void _handleSocketState(WhewsSocketState state) {
    if (state != WhewsSocketState.connected) {
      _jsonDecoder.dispose();
      _hasDecodeCatalogue = false;
    }
    if (kind != WhewsStationKind.nied) {
      stateNotifier.value = state;
      return;
    }
    if (state == WhewsSocketState.connected) {
      // Transport heartbeats cannot certify that observations are updating.
      if (_observationTimer == null) _armObservationTimer();
      return;
    }
    _observationTimer?.cancel();
    _observationTimer = null;
    _clearPublishedStations();
    stateNotifier.value = state;
    if (state == WhewsSocketState.connecting) {
      _coordinates = const [];
    }
  }

  void _clearPublishedStations() {
    if (_nativeClear && _nativeStationIngress == null) return;
    final lastTime = _lastDataTime;
    final clear = _nativeClear
        ? _projectStation({
                'mode': 'clearPublished',
                'hasTime': lastTime != null,
                'published': _hasPublishedStations,
              })!['clear']
              as bool
        : kind == WhewsStationKind.nied &&
              lastTime != null &&
              _hasPublishedStations;
    if (!clear) return;
    _hasPublishedStations = false;
    _frameController.add(
      WhewsStationFrame(
        kind: kind,
        dataTime: lastTime!,
        transitionAt: DateTime.now().toUtc(),
        coordinates: const [],
        values: const [],
      ),
    );
  }

  void _armObservationTimer([Duration delay = observationTimeout]) {
    _observationTimer?.cancel();
    if (_usesNativeWatch && delay == observationTimeout) {
      delay = Duration(
        microseconds: NativeWhewsIngress.niedWatchClock(0, 0, 0),
      );
    }
    _observationDeadline = _watchNow().add(delay);
    _observationTimer = Timer(delay, _handleObservationTimeout);
  }

  void _handleObservationTimeout() {
    final deadline = _observationDeadline;
    _observationTimer = null;
    if (_usesNativeWatch && deadline != null) {
      final next = NativeWhewsIngress.niedWatchClock(
        1,
        _watchNow().microsecondsSinceEpoch,
        deadline.microsecondsSinceEpoch,
      );
      if (next > 0) {
        _armObservationTimer(Duration(microseconds: next));
        return;
      }
    } else if (deadline != null &&
        _watchNow().difference(deadline) > const Duration(seconds: 5)) {
      _armObservationTimer(const Duration(seconds: 20));
      return;
    }
    _clearPublishedStations();
    stateNotifier.value = WhewsSocketState.error;
    _client?.reconnect();
  }

  void _handleMessage(dynamic message) {
    if (message is! Map) return;
    final receivedAt = DateTime.now().toUtc();
    final frame = Map<String, dynamic>.from(message);
    if (frame['type'] == _stationFrameType) {
      StationHistoryCapture.instance.retainOriginal(
        'whews.${kind.name}',
        'metadata',
        frame,
      );
      _readCoordinates(frame['stations']);
      return;
    }
    final rawData = frame['Data'];
    if (rawData is! Map || _coordinates.isEmpty) return;
    final data = Map<String, dynamic>.from(rawData);
    final DateTime? timestamp;
    final List<double>? values;
    final List<double>? pga;
    final List<double>? pgv;
    if (_nativeStationProjection) {
      final dto = _projectStation({
        'mode': 'observation',
        'count': _coordinates.length,
        'data': {
          'timestamp': _wireScalar(data['timestamp']),
          for (final key in [_isKma ? 'mmi' : 'shindo', 'pga', 'pgv'])
            key: _wireList(data[key]),
        },
      });
      if (dto == null) return;
      List<double> numbers(String key) => List.unmodifiable(
        (dto[key] as List).map((v) => (v as num).toDouble()),
      );
      timestamp = _nativeInstant(dto['time'] as Map<String, dynamic>);
      values = numbers('values');
      pga = numbers('pga');
      pgv = numbers('pgv');
    } else {
      timestamp = _parseTimestamp(data['timestamp']);
      if (timestamp == null ||
          (_lastDataTime != null && !timestamp.isAfter(_lastDataTime!)))
        return;
      final rawValues = kind == WhewsStationKind.kma
          ? data['mmi']
          : data['shindo'];
      if (rawValues is! List || rawValues.length != _coordinates.length) return;
      values = _readPrimaryValues(rawValues);
      pga = _readOptionalMotionValues(data['pga'], _coordinates.length);
      pgv = _readOptionalMotionValues(data['pgv'], _coordinates.length);
    }
    if (timestamp == null || values == null) return;
    final previous = _lastDataTime;
    final accepted = _nativeStationProjection && !legacyStationOrderForTest
        ? NativeWhewsIngress.stationAfter(
            timestamp.microsecondsSinceEpoch,
            previous?.microsecondsSinceEpoch ?? 0,
            previous != null,
          )
        : previous == null || timestamp.isAfter(previous);
    if (!accepted) return;

    _lastDataTime = timestamp;
    StationHistoryCapture.instance.retainOriginal(
      'whews.${kind.name}',
      'data',
      frame,
    );
    _hasPublishedStations = true;
    if (_startRequested && kind == WhewsStationKind.nied) {
      _observationTimer?.cancel();
      _armObservationTimer();
      stateNotifier.value = WhewsSocketState.connected;
    }
    _frameController.add(
      WhewsStationFrame(
        kind: kind,
        dataTime: timestamp,
        receivedAt: receivedAt,
        coordinates: _coordinates,
        values: values,
        pga: pga ?? const [],
        pgv: pgv ?? const [],
        originalJson: StationHistoryCapture.instance.original(
          'whews.${kind.name}',
        ),
      ),
    );
  }

  @visibleForTesting
  void handleMessageForTesting(dynamic message) => _handleMessage(message);

  dynamic _decodeFrame(String raw) =>
      _hasDecodeCatalogue ? _jsonDecoder.decode(raw) : decodeApiJson(raw);
  dynamic _decodeFrameBytes(List<int> raw) => _hasDecodeCatalogue
      ? _jsonDecoder.decodeUtf8(raw)
      : decodeApiJsonBytes(raw);

  DateTime? _parseTimestamp(dynamic raw) {
    final parsed = DateTime.tryParse(raw?.toString() ?? '');
    if (parsed == null || parsed.isUtc) return parsed;
    // api.beecld.com: NIED/S-Net use UTC+8; KMA station timestamps use KST.
    return QuakeTime.wallClockToUtc(
      parsed,
      Duration(hours: kind == WhewsStationKind.kma ? 9 : 8),
    );
  }

  void _readCoordinates(dynamic rawStations) {
    if (rawStations is! List || rawStations.isEmpty) return;
    final List<LatLng> next;
    final bool? changedByOwner;
    if (_nativeStationProjection) {
      final dto = _projectStation({
        'mode': 'metadata',
        if (_usesNativeMetadata)
          'previous': [
            for (final point in _coordinates) [point.latitude, point.longitude],
          ],
        'stations': [
          for (final raw in rawStations)
            if (raw is Map)
              {
                'latitude': _wireScalar(raw['latitude']),
                'longitude': _wireScalar(raw['longitude']),
              }
            else
              null,
        ],
      });
      if (dto == null) return;
      changedByOwner = _usesNativeMetadata ? dto['changed'] as bool : null;
      next = [
        for (final row in (dto['coordinates'] as List).cast<List>())
          LatLng((row[0] as num).toDouble(), (row[1] as num).toDouble()),
      ];
    } else {
      changedByOwner = null;
      next = <LatLng>[];
      for (final raw in rawStations) {
        if (raw is! Map) return;
        final lat = _number(raw['latitude']);
        final lng = _number(raw['longitude']);
        if (lat == null ||
            lng == null ||
            !lat.isFinite ||
            !lng.isFinite ||
            lat < -90 ||
            lat > 90 ||
            lng < -180 ||
            lng > 180) {
          return;
        }
        next.add(LatLng(lat, lng));
      }
    }
    final changed = changedByOwner ?? !listEquals(_coordinates, next);
    if (changed) _clearPublishedStations();
    _coordinates = List.unmodifiable(next);
    _hasDecodeCatalogue = true;
    if (changed) _lastDataTime = null;
  }

  List<double>? _readPrimaryValues(List<dynamic> raw) {
    return readStationJsonNumbers(
      raw,
      minimum: -3,
      maximum: kind == WhewsStationKind.kma ? 11 : 7,
    );
  }

  List<double>? _readOptionalMotionValues(dynamic raw, int expectedLength) {
    if (raw == null) return const [];
    if (raw is! List || raw.length != expectedLength) return null;
    return readStationJsonNumbers(raw, minimum: 0);
  }

  double? _number(dynamic raw) {
    return switch (raw) {
      num value => value.toDouble(),
      String value => double.tryParse(value),
      _ => null,
    };
  }

  void stop() {
    _startRequested = false;
    _closeClient();
    stateNotifier.value = WhewsSocketState.disconnected;
  }

  void _closeClient() {
    _nativeStationIngress?.dispose();
    _nativeStationIngress = null;
    _jsonDecoder.dispose();
    _hasDecodeCatalogue = false;
    _observationTimer?.cancel();
    _observationTimer = null;
    final client = _client;
    _client = null;
    if (client != null)
      _closing.close(() async {
        client.dispose();
        await client.closed;
      });
    _coordinates = const [];
    _lastDataTime = null;
    _hasPublishedStations = false;
  }

  void dispose() {
    stop();
    stateNotifier.dispose();
    _frameController.close();
  }
}

bool whewsNiedSnetValueIsValid(double value) =>
    value.isFinite && value > -3.0 && value <= 7.0;
