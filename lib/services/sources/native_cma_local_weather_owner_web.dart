import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

@JS('__rqCmaLocalWeatherWasm')
external JSObject? get _wasmBridge;

/// Web Rust/Wasm adapter for the shared `cma_local_weather_runtime::Runtime`
/// and static directory/observation parsing.
///
/// Browser keeps only `http.Client`, `SharedPreferences`, `Timer`, and UI
/// projection; no Dart business fallback is kept on Web.
final class NativeCmaLocalWeatherOwner {
  NativeCmaLocalWeatherOwner({
    required this.readPrefs,
    required this.savePrefs,
    required this.get,
    required this.onState,
    required this.onDirectory,
    required this.onObservationCache,
    required this.manualClock,
  }) : _clock = Stopwatch()..start() {
    final bridge = _wasmBridge;
    if (bridge == null) {
      throw UnsupportedError('Rust/Wasm CMA local weather owner unavailable');
    }
    final ready = bridge.getProperty<JSAny?>('ready'.toJS);
    if (ready == null || !(ready as JSBoolean).toDart) {
      final err = bridge.getProperty<JSAny?>('error'.toJS);
      final reason = err != null ? (err as JSString).toDart : 'Wasm not ready';
      throw StateError(
        'Could not start Rust/Wasm CMA local weather owner: $reason',
      );
    }
    _bridge = bridge;
    try {
      _handle = _bridge.callMethod<JSNumber>('open'.toJS).toDartInt;
    } catch (error) {
      throw StateError(
        'Could not start Rust/Wasm CMA local weather owner: $error',
      );
    }
    if (_handle == 0) {
      throw StateError(
        'Could not start Rust/Wasm CMA local weather owner: null handle',
      );
    }
  }

  static bool get supported => _wasmBridge != null;
  static bool get windowsDefault => false;
  static bool get androidDefault => false;
  static bool get webDefault => true;

  static bool defaultOwnerForPlatform({
    required bool isWindows,
    required bool isAndroid,
    required bool isFlutterTest,
    required bool librarySupported,
  }) => false;

  static Map<String, dynamic>? parseDirectoryForWeb(Uint8List bytes) {
    final bridge = _wasmBridge;
    if (bridge == null) return null;
    final ready = bridge.getProperty<JSAny?>('ready'.toJS);
    if (ready == null || !(ready as JSBoolean).toDart) return null;
    final raw = bridge
        .callMethodVarArgs<JSString>('stationParse'.toJS, <JSAny?>[
          1.toJS,
          ''.toJS,
          bytes.toJS,
        ])
        .toDart;
    return jsonDecode(raw) as Map<String, dynamic>;
  }

  static Map<String, dynamic>? parseObservationForWeb(
    String stationId,
    Uint8List bytes,
  ) {
    final bridge = _wasmBridge;
    if (bridge == null) return null;
    final ready = bridge.getProperty<JSAny?>('ready'.toJS);
    if (ready == null || !(ready as JSBoolean).toDart) return null;
    final raw = bridge
        .callMethodVarArgs<JSString>('stationParse'.toJS, <JSAny?>[
          2.toJS,
          stationId.toJS,
          bytes.toJS,
        ])
        .toDart;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final obs = decoded['observation'];
    return obs is Map<String, dynamic> ? obs : null;
  }

  final Future<Map<String, Object?>> Function() readPrefs;
  final Future<void> Function(
    double lat,
    double lng,
    Map<String, dynamic> station,
  )
  savePrefs;
  final Future<http.Response> Function(Uri uri) get;
  final void Function(Map<String, dynamic>) onState;
  final void Function(List<dynamic>) onDirectory;
  final void Function(String stationId, Map<String, dynamic> observation)
  onObservationCache;
  final bool manualClock;

  final Stopwatch _clock;
  final Map<int, Completer<void>> _calls = <int, Completer<void>>{};
  late final JSObject _bridge;
  int _handle = 0;
  int _nextCall = 0;
  int _manualNowMs = 0;
  bool _closing = false;
  Timer? _deadlineTimer;

  double get _nowMs =>
      manualClock ? _manualNowMs.toDouble() : _clock.elapsedMilliseconds.toDouble();

  Future<void> startForLocation(double lat, double lng) {
    final completer = Completer<void>();
    if (_handle == 0 || _closing) {
      completer.complete();
      return completer.future;
    }
    final call = ++_nextCall;
    _calls[call] = completer;
    _control(1, call: call, lat: lat, lng: lng);
    return completer.future;
  }

  Future<void> refreshNow() {
    final completer = Completer<void>();
    if (_handle == 0 || _closing) {
      completer.complete();
      return completer.future;
    }
    final call = ++_nextCall;
    _calls[call] = completer;
    _control(2, call: call);
    return completer.future;
  }

  void clearLocation() {
    if (_handle == 0 || _closing) return;
    _control(3);
  }

  void pause(bool clearState) {
    if (_handle == 0 || _closing) return;
    _control(4, arg: clearState ? 1 : 0);
  }

  void advanceForTest(int elapsedMs) {
    if (_handle == 0 || _closing) return;
    _manualNowMs = elapsedMs;
    _control(5);
  }

  void ingestExternalState(bool hasObservation) {
    if (_handle == 0 || _closing) return;
    _control(6, arg: hasObservation ? 1 : 0);
  }

  void dispose() {
    if (_handle == 0 || _closing) return;
    _closing = true;
    _control(7);
  }

  void _control(
    int op, {
    int call = 0,
    double lat = 0,
    double lng = 0,
    int arg = 0,
  }) {
    if (_handle == 0) return;
    final raw = _bridge
        .callMethodVarArgs<JSString>('control'.toJS, <JSAny?>[
          _handle.toJS,
          op.toJS,
          call.toJS,
          lat.toJS,
          lng.toJS,
          arg.toJS,
          _nowMs.toJS,
        ])
        .toDart;
    _consumeResponse(raw);
  }

  void _sendReply(int op, int id, int status, Uint8List bytes) {
    if (_handle == 0) return;
    final raw = _bridge
        .callMethodVarArgs<JSString>('reply'.toJS, <JSAny?>[
          _handle.toJS,
          op.toJS,
          id.toJS,
          status.toJS,
          bytes.toJS,
          _nowMs.toJS,
        ])
        .toDart;
    _consumeResponse(raw);
  }

  void _consumeResponse(String raw) {
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final events = decoded['events'] as List? ?? const [];
    final nextDeadline = (decoded['nextDeadlineMs'] as num?)?.toInt();
    _armDeadline(nextDeadline);
    for (final item in events) {
      if (item is! Map<String, dynamic>) continue;
      switch (item['type']) {
        case 'state':
          if (!_closing) onState(item);
        case 'directory':
          if (!_closing) onDirectory(item['summaries'] as List);
        case 'observation_cache':
          if (!_closing) {
            onObservationCache(
              item['stationId'] as String,
              item['observation'] as Map<String, dynamic>,
            );
          }
        case 'read_prefs':
          unawaited(_runReadPrefs((item['id'] as num).toInt()));
        case 'save_prefs':
          unawaited(
            _runSavePrefs(
              (item['id'] as num).toInt(),
              (item['lat'] as num).toDouble(),
              (item['lng'] as num).toDouble(),
              item['station'] as Map<String, dynamic>,
            ),
          );
        case 'get':
          unawaited(
            _runGet(
              (item['id'] as num).toInt(),
              Uri.parse(item['url'] as String),
            ),
          );
        case 'done':
          _calls.remove((item['call'] as num).toInt())?.complete();
        case 'retired':
          _close();
      }
    }
  }

  void _armDeadline(int? deadlineMs) {
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    if (_handle == 0 || manualClock || deadlineMs == null) return;
    final delay = deadlineMs - _clock.elapsedMilliseconds;
    _deadlineTimer = Timer(
      Duration(milliseconds: delay > 0 ? delay : 0),
      () {
        if (_handle != 0) _control(5);
      },
    );
  }

  Future<void> _runReadPrefs(int id) async {
    Map<String, Object?> payload = const {};
    try {
      payload = await readPrefs();
    } catch (_) {
      payload = const {};
    }
    if (_handle == 0) return;
    _sendReply(1, id, 200, Uint8List.fromList(utf8.encode(jsonEncode(payload))));
  }

  Future<void> _runSavePrefs(
    int id,
    double lat,
    double lng,
    Map<String, dynamic> station,
  ) async {
    try {
      await savePrefs(lat, lng, station);
    } catch (_) {
      // Best-effort preference persistence; Rust continues the refresh flow.
    }
    if (_handle == 0) return;
    _sendReply(2, id, 200, Uint8List(0));
  }

  Future<void> _runGet(int id, Uri uri) async {
    http.Response? response;
    try {
      response = await get(uri);
    } catch (_) {
      // Rust owns transport error, timeout, and retry policy.
    }
    if (_handle == 0) return;
    _sendReply(
      3,
      id,
      response?.statusCode ?? 0,
      response?.bodyBytes ?? Uint8List(0),
    );
  }

  void _close() {
    if (_handle == 0) return;
    final h = _handle;
    _handle = 0;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _bridge.callMethod<JSAny?>('close'.toJS, h.toJS);
    for (final pending in _calls.values) {
      pending.complete();
    }
    _calls.clear();
  }
}
