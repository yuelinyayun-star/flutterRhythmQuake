import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../../models/source_status.dart';
import '../../models/source_payload.dart';
import '../../models/unified_quake_data.dart';
import '../../utils/catalog_location.dart';
import 'base_source.dart';
import 'native_rhythm_jma_lifecycle_stub.dart'
    if (dart.library.io) 'native_rhythm_jma_lifecycle_io.dart';
import 'source_socket.dart';
import 'native_rhythm_jma_envelope_stub.dart'
    if (dart.library.io) 'native_rhythm_jma_envelope_io.dart';

/// Rhythm gateway JMA relay. The gateway publishes the complete data envelope.
class RhythmJmaService extends BaseSourceService {
  RhythmJmaService({
    this.information = false,
    String? url,
    WebSocketChannel Function(Uri)? socketFactoryForTest,
    this.legacyLifecycleForTest = false,
    this.nativeLifecycleManualClockForTest = false,
  }) : url = url ?? (information ? informationUrl : eewUrl),
       _openSocket = socketFactoryForTest ?? connectSourceSocket;

  static const eewSourceName = 'Rhythm JMA EEW';
  static const informationSourceName = 'Rhythm JMA 情报';
  static const eewUrl = 'wss://ws.yuelinrhythm.top/jma-eew';
  static const informationUrl = 'wss://ws.yuelinrhythm.top/jma-information';
  final bool information;
  static const enabledPreferenceKey = 'api_source_sasmex_enabled';
  static const nativeLifecycleExperiment = bool.fromEnvironment(
    'RQ_NATIVE_RHYTHM_JMA_LOOPBACK_LIFECYCLE',
  );

  final String url;
  final WebSocketChannel Function(Uri) _openSocket;
  final bool legacyLifecycleForTest;
  final bool nativeLifecycleManualClockForTest;
  NativeRhythmJmaLifecycle? _nativeLifecycle;

  // The experiment must never select a real deployment endpoint, even when
  // someone compiles with the flag. Use numeric loopback without DNS.
  Uri? _candidateUri() {
    if (!nativeLifecycleExperiment ||
        legacyLifecycleForTest ||
        !NativeRhythmJmaLifecycle.supported) {
      return null;
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'ws' ||
        uri.host != '127.0.0.1' ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path != (information ? '/jma-information' : '/jma-eew')) {
      return null;
    }
    return uri;
  }

  bool get usesNativeLifecycleForTest => _nativeLifecycle != null;

  void advanceNativeLifecycleForTest(Duration elapsed) =>
      _nativeLifecycle!.advanceForTest(elapsed);

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _retryTimer;
  Timer? _pingTimer;
  bool _running = false;
  int _generation = 0;

  @override
  String get name => information ? informationSourceName : eewSourceName;

  @override
  void connect() {
    NativeRhythmJmaEnvelope.requireAbi();
    if (_candidateUri() case final Uri uri) {
      final lifecycle = _nativeLifecycle ??= NativeRhythmJmaLifecycle(
        information: information,
        uri: uri,
        openSocket: _openSocket,
        onStatus: (status) => onStatusChanged?.call(status),
        onFrame: _decodeAndEmit,
        manualClock: nativeLifecycleManualClockForTest,
      );
      lifecycle.start();
      return;
    }
    if (_running) return;
    _running = true;
    unawaited(_open());
  }

  Future<void> _open() async {
    final generation = ++_generation;
    onStatusChanged?.call(SourceStatus.connecting);
    _closeSocket();
    try {
      final channel = _openSocket(Uri.parse(url));
      _channel = channel;
      await channel.ready.timeout(const Duration(seconds: 20));
      if (!_current(channel, generation)) return;
      onStatusChanged?.call(SourceStatus.connected);
      _pingTimer = Timer.periodic(const Duration(seconds: 20), (_) {
        if (_current(channel, generation)) {
          channel.sink.add(jsonEncode({'type': 'ping'}));
        }
      });
      _subscription = channel.stream.listen(
        (message) => _receive(channel, generation, message),
        onError: (_, _) => _fail(channel, generation),
        onDone: () => _fail(channel, generation),
        cancelOnError: true,
      );
    } catch (_) {
      _fail(null, generation);
    }
  }

  void _receive(WebSocketChannel channel, int generation, dynamic raw) {
    if (!_current(channel, generation)) return;
    _decodeAndEmit(raw);
  }

  void _decodeAndEmit(dynamic raw) {
    try {
      final decoded = raw is String
          ? jsonDecode(raw)
          : jsonDecode(utf8.decode(raw is List<int> ? raw : <int>[]));
      if (decoded is! Map) return;
      final event = parseEnvelope(
        Map<String, dynamic>.from(decoded),
        information: information,
      );
      if (event == null) return;
      emitUnified(event);
      onStatusChanged?.call(SourceStatus.connected);
    } catch (_) {}
  }

  static UnifiedQuakeData? parseEnvelope(
    Map<String, dynamic> envelope, {
    bool information = false,
  }) {
    final useNative = NativeRhythmJmaEnvelope.enabled;
    if (!useNative && envelope['type'] != 'data') return null;
    final payload = Map<String, dynamic>.from(envelope);
    final product =
        payload['product'] ??
        (payload['head'] is Map ? (payload['head'] as Map)['type'] : null);
    final bool isEew;
    if (useNative) {
      final route = NativeRhythmJmaEnvelope.route(
        envelope['type'], product, payload['classification'], information,
      );
      if (route == 0) return null;
      isEew = route == 2;
    } else {
      isEew =
          product == 'VXSE42' ||
          product == 'VXSE44' ||
          product == 'VXSE45' ||
          payload['classification'] == 'eew.forecast';
      if (information && isEew || !information && !isEew) return null;
    }
    final data = payload['data'] is Map
        ? Map<String, dynamic>.from(payload['data'] as Map)
        : payload;
    final hypo = data['hypocenter'] is Map
        ? Map<String, dynamic>.from(data['hypocenter'] as Map)
        : const <String, dynamic>{};
    final eventId =
        _string(payload['eventId'] ?? data['eventId']) ??
        _string(payload['id']);
    final originTime = _time(data['originTime'] ?? payload['originTime']);
    if (eventId == null || originTime == null) return null;
    final lat = _number(hypo['latitude'] ?? data['latitude']);
    final lng = _number(hypo['longitude'] ?? data['longitude']);
    final depth = _number(hypo['depth'] ?? data['depth']);
    final mag = _number(hypo['magnitude'] ?? data['magnitude']) ?? -1;
    final intensity =
        _string(data['maxIntensity'] ?? data['maxInt'] ?? data['intensity']) ??
        '-';
    final warning = data['isWarning'] == true || data['isWarn'] == true;
    final source = isEew ? 'jmaEew' : 'jmaEqlist';
    payload['sourcePayloadKind'] = 'rhythm-jma-data-envelope';
    return UnifiedQuakeData(
      source: source,
      origin: isEew ? 4 : 2,
      eventId: eventId,
      isEew: isEew,
      timeZone: 9,
      titleText:
          _string(data['title'] ?? payload['title']) ??
          (isEew ? 'JMA紧急地震速报' : 'JMA地震情报'),
      reportNumText: _string(payload['serial'] ?? data['serial']) == null
          ? ''
          : '第${_string(payload['serial'] ?? data['serial'])}报',
      useShindo: !isEew,
      maxIntensity: intensity,
      className: warning ? 'red' : 'yellow',
      hypocenter: catalogDisplayLocation(
        _string(hypo['name'] ?? hypo['code']) ?? '日本',
        lat,
        lng,
      ),
      originTime: originTime,
      reportTime: _time(
        payload['reportTime'] ?? payload['receivedAt'] ?? data['reportTime'],
      ),
      magnitude: mag,
      depth: depth ?? -1,
      lat: lat,
      lng: lng,
      isWarn: warning,
      isFinal: payload['isFinal'] == true,
      isCanceled: payload['isCanceled'] == true,
      isAssumption: data['isAssumedHypocenter'] == true,
      apiTypeLabel: 'Rhythm',
      isSnapshot: payload['isSnapshot'] == true,
      hasReportSequence: false,
      useSourceTimeForExpiry: true,
      arrivedAt: DateTime.now(),
      sourcePayload: snapshotSourcePayload(payload),
    );
  }

  static String? _string(dynamic v) {
    final s = v?.toString().trim();
    return s == null || s.isEmpty ? null : s;
  }

  static double? _number(dynamic v) =>
      v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '');
  static DateTime? _time(dynamic v) =>
      DateTime.tryParse(v?.toString() ?? '')?.toUtc();

  bool _current(WebSocketChannel c, int g) =>
      _running && g == _generation && identical(c, _channel);
  void _fail(WebSocketChannel? c, int g) {
    if (!_running ||
        g != _generation ||
        (c != null && !identical(c, _channel))) {
      return;
    }
    _closeSocket();
    onStatusChanged?.call(SourceStatus.error);
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 5), () {
      if (_running) unawaited(_open());
    });
  }

  void _closeSocket() {
    _pingTimer?.cancel();
    _pingTimer = null;
    final s = _subscription;
    _subscription = null;
    if (s != null) unawaited(s.cancel());
    final c = _channel;
    _channel = null;
    if (c != null) unawaited(c.sink.close());
  }

  @override
  void disconnect() {
    if (_nativeLifecycle case final NativeRhythmJmaLifecycle lifecycle) {
      lifecycle.stop();
      return;
    }
    _running = false;
    _generation++;
    _retryTimer?.cancel();
    _closeSocket();
    onStatusChanged?.call(SourceStatus.disconnected);
  }

  @override
  void dispose() {
    disconnect();
    _nativeLifecycle?.dispose();
    _nativeLifecycle = null;
    super.dispose();
  }
}
