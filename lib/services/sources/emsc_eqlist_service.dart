import 'dart:async';
import '../hosted_catalogue_trace.dart';
import '../epicenter_region_service.dart';
import 'api_json_decoder.dart';
import 'native_emsc_admission.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'source_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/intensity_calculator.dart';
import '../../models/quake_message.dart';
import '../../utils/fe_regions.dart';

typedef EmscSocketFactory = WebSocketChannel Function(Uri uri);
typedef EmscSnapshotLoader = Future<List<dynamic>> Function();

/// Official EMSC standing-order feed. HTTP is used once per connection to
/// populate/catch up the history; realtime events always come from WebSocket.
class EmscEqlistService {
  static const double _minimumMagnitude = 3.0;
  static final EmscEqlistService _instance = EmscEqlistService.detached();
  factory EmscEqlistService() => _instance;

  EmscEqlistService.hosted() : this.detached();

  @visibleForTesting
  EmscEqlistService.detached({
    EmscSocketFactory? socketFactory,
    EmscSnapshotLoader? snapshotLoader,
    @visibleForTesting http.Client? snapshotClientForTest,
    this.reconnectDelay = const Duration(seconds: 2),
    this.legacyAdmissionForTest = false,
    this.legacyRetryForTest = false,
    this.legacyRetentionForTest = false,
    this.legacyFeatureProjectionForTest = false,
    this.legacyEnvelopeForTest = false,
    this.legacyDisplayForTest = false,
  }) : _socketFactory = socketFactory ?? _openSocket,
       _snapshotLoader = snapshotLoader,
       _snapshotClientForTest = snapshotClientForTest;

  static final endpoint = Uri.parse(
    'wss://www.seismicportal.eu/standing_order/websocket',
  );
  static final historyEndpoint = Uri.parse(
    'https://www.seismicportal.eu/fdsnws/event/1/query?format=json&limit=50&orderby=time&minmag=3.0',
  );

  static WebSocketChannel _openSocket(Uri uri) => kIsWeb
      ? WebSocketChannel.connect(uri)
      : connectSourceSocket(
          uri,
          pingInterval: const Duration(seconds: 15),
          connectTimeout: const Duration(seconds: 15),
        );

  Future<List<dynamic>> _loadSnapshot() async {
    if (_webRustActive && !_requireWebCatalogue()) {
      throw StateError(_webCatalogueError!);
    }
    final response = await (_snapshotClientForTest?.get(historyEndpoint) ?? http.get(historyEndpoint))
        .timeout(_requestTimeout);
    if (!(_webRustActive ? NativeEmscAdmission.acceptHttpStatus(response.statusCode) : response.statusCode == 200)) {
      throw StateError('EMSC history HTTP ${response.statusCode}');
    }
    final body = measureCatalogueParse(
      'emsc.decode',
      () => decodeApiJsonBytes(response.bodyBytes),
    );
    final features = body is Map ? body['features'] : null;
    final accepted = _nativeEnvelope
        ? NativeEmscAdmission.acceptHistoryEnvelope(features is List)
        : features is List;
    if (!accepted) {
      throw const FormatException('EMSC history has no features');
    }
    return features as List;
  }

  final EmscSocketFactory _socketFactory;
  final EmscSnapshotLoader? _snapshotLoader;
  final http.Client? _snapshotClientForTest;
  final Duration reconnectDelay;
  @visibleForTesting
  final bool legacyAdmissionForTest;
  @visibleForTesting
  final bool legacyRetryForTest;
  @visibleForTesting
  final bool legacyRetentionForTest;
  @visibleForTesting
  final bool legacyFeatureProjectionForTest;
  @visibleForTesting
  final bool legacyEnvelopeForTest;
  @visibleForTesting
  final bool legacyDisplayForTest;
  bool _webRustActive = false;
  String? _webCatalogueError;
  String? get webCatalogueError => _webCatalogueError;

  void _webUnavailable(Object error) {
    final message = 'EMSC Web Rust catalogue unavailable: $error';
    if (_webCatalogueError != message) debugPrint(message);
    _webCatalogueError = message;
    // Stop transports and timers but retain the existing rows and callbacks.
    stop();
  }

  bool _requireWebCatalogue() {
    try {
      NativeEmscAdmission.requireAbi();
      _webCatalogueError = null;
      return true;
    } catch (error) {
      _webUnavailable(error);
      return false;
    }
  }
  bool get _nativeSelected => NativeEmscAdmission.windowsDefault || _webRustActive;
  Duration get _requestTimeout => _webRustActive
      ? Duration(milliseconds: NativeEmscAdmission.timeoutMs())
      : const Duration(seconds: 15);

  bool get _nativeDisplay =>
      _nativeSelected && !legacyDisplayForTest;
  bool get _nativeEnvelope =>
      _nativeSelected && !legacyEnvelopeForTest;
  bool get _nativeFeatureProjection => _nativeSelected && !legacyFeatureProjectionForTest;
  bool get _nativeRetention => _nativeSelected && !legacyRetentionForTest;
  bool get _nativeRetry => _nativeSelected && !legacyRetryForTest;
  bool get _nativeAdmission => _nativeSelected && !legacyAdmissionForTest;
  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _reconnectTimer;
  bool _running = false;
  bool _connected = false;
  int _generation = 0;
  int _failures = 0;
  final Map<String, _EmscRecord> _records = {};
  final Set<String> _liveEventIds = {};
  final List<QuakeMessage> _latestList = [];

  bool get isRunning => _running;
  bool get isConnected => _connected;
  List<QuakeMessage> get latestList => List.unmodifiable(_latestList);
  void Function(List<QuakeMessage>)? onListUpdated;
  void Function(Map<String, dynamic>)? onCurrentUpdated;
  void Function(bool connected)? onStatusChanged;

  void start() {
    if (_running) return;
    _webRustActive = NativeEmscAdmission.webRequested;
    if (_webRustActive) {
      // A required Web policy failure must not start any Dart fallback.
      if (!_requireWebCatalogue()) return;
    } else {
      if (_nativeAdmission) NativeEmscAdmission.requireAbi();
      if (_nativeRetry) NativeEmscAdmission.requireRetryAbi();
      if (_nativeRetention) NativeEmscAdmission.requireRetentionAbi();
      if (_nativeFeatureProjection) NativeEmscAdmission.requireFeatureAbi();
      if (_nativeEnvelope) NativeEmscAdmission.requireEnvelopeAbi();
      if (_nativeDisplay) NativeEmscAdmission.requireDisplayAbi();
    }
    _running = true;
    _connect();
  }

  void stop() {
    _running = false;
    ++_generation;
    _failures = 0;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _subscription?.cancel();
    _subscription = null;
    final socket = _socket;
    _socket = null;
    if (socket != null) unawaited(_close(socket));
    _setConnected(false);
  }

  void _setConnected(bool value) {
    _connected = value;
    onStatusChanged?.call(value);
  }

  bool _active(int generation) {
    if (!_running) return false;
    if (!_webRustActive) return generation == _generation;
    try {
      return NativeEmscAdmission.active(_running, generation, _generation);
    } catch (error) {
      _webUnavailable(error);
      return false;
    }
  }

  Future<void> _connect() async {
    if (_webRustActive && !_requireWebCatalogue()) return;
    final generation = ++_generation;
    _liveEventIds.clear();
    try {
      final socket = _socketFactory(endpoint);
      _socket = socket;
      // Listen before ready, so the first data frame cannot fall in a gap.
      _subscription = socket.stream.listen(
        (frame) {
          if (_active(generation)) _onFrame(frame);
        },
        onError: (Object error) => _lost(generation, error),
        onDone: () => _lost(generation, null),
      );
      await socket.ready.timeout(_requestTimeout);
      if (!_active(generation)) return;
      _failures = 0;
      _setConnected(true);
      debugPrint('EMSC: official WebSocket connected');
      try {
        final features = await (_snapshotLoader?.call() ?? _loadSnapshot());
        if (!_active(generation)) return;
        measureCatalogueParse('emsc.models', () {
          for (final feature in features) {
            _acceptFeature(feature, publishCurrent: false);
          }
          _publishList();
        });
      } catch (error) {
        // History failure does not turn a working WS connection offline.
        debugPrint('EMSC: history sync failed: $error');
      }
    } catch (error) {
      _lost(generation, error);
    }
  }

  void _lost(int generation, Object? error) {
    if (!_active(generation)) return;
    ++_generation;
    _setConnected(false);
    _subscription?.cancel();
    _subscription = null;
    final socket = _socket;
    _socket = null;
    if (socket != null) unawaited(_close(socket));
    if (error != null) debugPrint('EMSC: WebSocket disconnected: $error');
    final failures = _failures++;
    final delay = Duration(milliseconds: _nativeRetry
        ? NativeEmscAdmission.retryDelayMillis(reconnectDelay.inMilliseconds, failures)
        : math.min(reconnectDelay.inMilliseconds * (1 << math.min(failures, 5)), 60000));
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_running) _connect();
    });
  }

  static Future<void> _close(WebSocketChannel socket) async {
    try {
      await socket.sink.close();
    } catch (error) {
      debugPrint('EMSC: socket close failed: $error');
    }
  }

  void _onFrame(dynamic frame) {
    try {
      final message = measureCatalogueParse(
        'emsc.wsDecode',
        () => frame is List<int>
            ? decodeApiJsonBytes(frame)
            : decodeApiJson(frame as String),
      );
      final envelope = message is Map ? message : null;
      final data = envelope?['data'];
      final action = envelope?['action']?.toString();
      final accepted = _nativeEnvelope
          ? NativeEmscAdmission.acceptLiveEnvelope(action, data is Map)
          : data is Map && (action?.toLowerCase() == 'create' ||
                action?.toLowerCase() == 'update');
      if (!accepted) return;
      if (_acceptFeature(
        data,
        publishCurrent: true,
        rawMessage: Map<String, dynamic>.from(envelope!),
      )) {
        _publishList();
      }
    } catch (error) {
      debugPrint('EMSC: invalid WebSocket frame: $error');
    }
  }

  bool _acceptFeature(
    Object? feature, {
    required bool publishCurrent,
    Map<String, dynamic>? rawMessage,
  }) {
    final record = _nativeFeatureProjection
        ? _EmscRecord.projectNative(feature)
        : _EmscRecord.parse(feature);
    if (record == null) return false;
    final previous = _records[record.eventId];
    if (_nativeAdmission) {
      final sameRecord = previous != null && _sameWireValues(previous, record);
      if (!NativeEmscAdmission.admit(
        magnitude: record.magnitude,
        existing: previous != null,
        live: publishCurrent,
        seenLive: _liveEventIds.contains(record.eventId),
        oldMicros: previous?.updated?.microsecondsSinceEpoch,
        newMicros: record.updated?.microsecondsSinceEpoch,
        shallowEqual: sameRecord,
      )) return false;
    } else if (!_legacyAdmits(record, previous, publishCurrent)) {
      return false;
    }
    _records[record.eventId] = record;
    if (publishCurrent) {
      _liveEventIds.add(record.eventId);
      onCurrentUpdated?.call({
        ...record.unifiedFields(_nativeDisplay),
        'originalData': rawMessage ?? record.feature,
      });
    }
    return true;
  }

  static bool _sameWireValues(_EmscRecord previous, _EmscRecord record) =>
      mapEquals(previous.props, record.props) &&
      listEquals(
        (previous.feature['geometry'] as Map)['coordinates'] as List,
        (record.feature['geometry'] as Map)['coordinates'] as List,
      );

  bool _legacyAdmits(_EmscRecord record, _EmscRecord? previous, bool publishCurrent) {
    if (record.magnitude < _minimumMagnitude) return false;
    if (previous != null) {
      // The REST snapshot starts after the live subscription. Never let its
      // response overwrite any event already received from this WS session.
      // Records from an earlier connection can still be caught up silently.
      if (!publishCurrent && _liveEventIds.contains(record.eventId)) {
        return false;
      }
      final oldTime = previous.updated;
      final newTime = record.updated;
      if (oldTime != null && (newTime == null || newTime.isBefore(oldTime))) {
        return false;
      }
      if (_sameWireValues(previous, record)) return false;
    }
    return true;
  }

  void _publishList() {
    final records = _records.values.toList();
    final Iterable<_EmscRecord> kept;
    if (_nativeRetention) {
      final order = NativeEmscAdmission.retainedOrder([
        for (final record in records) record.origin.microsecondsSinceEpoch,
      ]);
      kept = order.map((index) => records[index]);
    } else {
      records.sort((a, b) => b.origin.compareTo(a.origin));
      kept = records.take(50);
    }
    _latestList
      ..clear()
      ..addAll(kept.map((record) => record.quake(_nativeDisplay)));
    // Keep revision guards for the current list without unbounded growth.
    final retained = kept.map((record) => record.eventId).toSet();
    _records.removeWhere((id, _) => !retained.contains(id));
    _liveEventIds.retainAll(retained);
    onListUpdated?.call(latestList);
  }
}

class _EmscRecord {
  _EmscRecord(
    this.feature,
    this.props,
    this.eventId,
    this.origin,
    this.updated,
    this.longitude,
    this.latitude,
    this.magnitude,
    this.depth,
  );

  final Map<String, dynamic> feature;
  final Map<String, dynamic> props;
  final String eventId;
  final DateTime origin;
  final DateTime? updated;
  final double longitude, latitude, magnitude, depth;

  static DateTime? _materializeProjectedClock(Object? value) {
    if (value == null) return null;
    final clock = value as Map;
    final p = (clock['civil'] as List).cast<int>();
    final create = clock['isUtc'] == true ? DateTime.utc : DateTime.new;
    try {
      return create(p[0], p[1], p[2], p[3], p[4], p[5],
          p[6] ~/ 1000, p[6] % 1000).toUtc();
    } on ArgumentError {
      // DateTime.tryParse used to reject civil values outside the host range.
      return null;
    }
  }

  static _EmscRecord? projectNative(Object? raw) {
    if (raw is! Map) return null;
    final props = raw['properties'];
    final geometry = raw['geometry'];
    if (props is! Map || geometry is! Map) return null;
    final coords = geometry['coordinates'];
    if (coords is! List || coords.length < 2) return null;
    List<int>? wire(Object? value) => value?.toString().codeUnits;
    final projection = NativeEmscAdmission.projectFeature({
      'longitude': wire(coords[0]),
      'latitude': wire(coords[1]),
      'magnitude': wire(props['mag']),
      'depth': wire(props['depth']),
      'origin': wire(props['time']),
      'updated': wire(props['lastupdate']),
      'unid': wire(props['unid']),
      'featureId': wire(raw['id']),
    });
    if (projection == null) return null;
    final origin = _materializeProjectedClock(projection['origin']);
    if (origin == null) return null;
    return _EmscRecord(
      Map<String, dynamic>.from(raw),
      Map<String, dynamic>.from(props),
      String.fromCharCodes((projection['id'] as List).cast<int>()),
      origin,
      _materializeProjectedClock(projection['updated']),
      (projection['longitude'] as num).toDouble(),
      (projection['latitude'] as num).toDouble(),
      (projection['magnitude'] as num).toDouble(),
      (projection['depth'] as num).toDouble(),
    );
  }

  static _EmscRecord? parse(Object? raw) {
    if (raw is! Map) return null;
    final feature = Map<String, dynamic>.from(raw);
    final propsRaw = feature['properties'];
    final geometry = feature['geometry'];
    if (propsRaw is! Map || geometry is! Map) return null;
    final props = Map<String, dynamic>.from(propsRaw);
    final coords = geometry['coordinates'];
    if (coords is! List || coords.length < 2) return null;
    final longitude = double.tryParse(coords[0].toString());
    final latitude = double.tryParse(coords[1].toString());
    final magnitude = double.tryParse(props['mag']?.toString() ?? '');
    final depth = double.tryParse(props['depth']?.toString() ?? '');
    final origin = DateTime.tryParse(props['time']?.toString() ?? '')?.toUtc();
    final updated = DateTime.tryParse(
      props['lastupdate']?.toString() ?? '',
    )?.toUtc();
    final unid = props['unid']?.toString().trim() ?? '';
    final eventId = unid.isNotEmpty
        ? unid
        : feature['id']?.toString().trim() ?? '';
    if (eventId.isEmpty ||
        origin == null ||
        longitude == null ||
        latitude == null ||
        magnitude == null ||
        depth == null ||
        !longitude.isFinite ||
        !latitude.isFinite ||
        !magnitude.isFinite ||
        !depth.isFinite ||
        longitude.abs() > 180 ||
        latitude.abs() > 90) {
      return null;
    }
    return _EmscRecord(
      feature,
      props,
      eventId,
      origin,
      updated,
      longitude,
      latitude,
      magnitude,
      depth,
    );
  }

  String get _legacyLocation {
    final chinese = getFEName(latitude, longitude);
    return chinese.isNotEmpty
        ? chinese
        : props['flynn_region']?.toString() ??
              props['region']?.toString() ??
              '';
  }

  (String, int) _display(bool native) {
    if (!native) {
      return (
        _legacyLocation,
        IntensityCalculator.calcCsisLevel(magnitude, depth, 0),
      );
    }
    final regions = EpicenterRegionService.instance;
    // Match getFEName: kick preparation at display time, then use whatever
    // resolver is available now. A custom asset resolver supplies raw detail.
    if (!regions.isLoaded) unawaited(regions.load());
    final ready = regions.nativeLookupReady;
    return NativeEmscAdmission.projectDisplay({
      'latitude': latitude,
      'longitude': longitude,
      'magnitude': magnitude,
      'depth': depth,
      'nativeDetailReady': ready,
      'customDetail': ready ? null : regions.lookup(latitude, longitude)?.codeUnits,
      'flynnRegion': props['flynn_region']?.toString().codeUnits,
      'region': props['region']?.toString().codeUnits,
    });
  }

  Map<String, dynamic> unifiedFields(bool native) {
    final (location, intensity) = _display(native);
    return {
      'eventId': eventId,
      'location': location,
      'latitude': latitude,
      'longitude': longitude,
      'depth': depth,
      'originTime': origin.toIso8601String(),
      'shockTime': origin.toIso8601String(),
      'createTime': updated?.toIso8601String(),
      'updateTime': updated?.toIso8601String(),
      'magnitude': magnitude,
      'maxIntensity': intensity,
    };
  }

  QuakeMessage quake(bool native) {
    final (location, intensity) = _display(native);
    return QuakeMessage(
      source: QuakeSourceType.emsc,
      eventId: eventId,
      location: location,
      magnitude: magnitude,
      latitude: latitude,
      longitude: longitude,
      depth: depth,
      originTime: origin.toLocal(),
      reportTime: updated?.toLocal(),
      timeZone: DateTime.now().timeZoneOffset.inMinutes ~/ 60,
      isHistory: true,
      maxIntensity: intensity,
      reviewType: '自动测定',
      infoTypeName: props['auth']?.toString() ?? 'EMSC',
      isInfoEvent: true,
    );
  }
}
