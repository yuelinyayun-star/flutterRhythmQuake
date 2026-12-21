import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

@JS('__rqWeatherHourlyOwnerWasm')
external _HourlyBridge? get _installed;

extension type _HourlyBridge(JSObject _) implements JSObject {
  external int open(bool manual);
  external void close(int handle);
  external bool control(
    int h,
    int op,
    int call,
    double latitude,
    double longitude,
    int elapsed,
    int wall,
  );
  external bool reply(
    int h,
    int id,
    int status,
    JSUint8Array bytes,
    int elapsed,
    int wall,
  );
  external String? take(int h);
  external double delay(int h);
}

final class NativeWeatherHourlyOwner {
  NativeWeatherHourlyOwner({
    required this.get,
    required this.onSnapshot,
    required this.manualClock,
    this.testWall,
  }) : _bridge =
           _installed ??
           (throw UnsupportedError(
             'Rust/Wasm hourly weather owner unavailable',
           )) {
    _handle = _bridge.open(manualClock);
    if (_handle == 0)
      throw StateError('Rust/Wasm hourly weather handle unavailable');
  }

  static bool get supported => _installed != null;
  static bool get windowsDefault => false;
  static bool get androidDefault => false;
  static bool defaultOwnerForPlatform({
    required bool isWindows,
    required bool isAndroid,
    required bool isFlutterTest,
    required bool librarySupported,
  }) => false;

  final Future<http.Response> Function(Uri) get;
  final void Function(Map<String, dynamic>) onSnapshot;
  final bool manualClock;
  final DateTime Function()? testWall;
  final _HourlyBridge _bridge;
  final _clock = Stopwatch()..start();
  final _calls = <int, Completer<void>>{};
  Timer? _timer;
  int _handle = 0, _serial = 0, _manual = 0;
  bool _draining = false, _closing = false;
  int get _elapsed => manualClock ? _manual : _clock.elapsedMilliseconds;
  int get _wall => (testWall?.call() ?? DateTime.now()).millisecondsSinceEpoch;

  Future<void> start(double latitude, double longitude) =>
      _request(1, latitude, longitude);
  Future<void> refresh() => _request(2);
  void pause(bool clear) => _control(3, call: clear ? 1 : 0);

  void advanceForTest(int elapsed) {
    if (!manualClock || elapsed < _manual)
      throw StateError('Invalid hourly weather test tick');
    _manual = elapsed;
    _control(4);
  }

  Future<void> _request(int op, [double lat = 0, double lon = 0]) {
    if (_closing || _handle == 0) return Future.value();
    final done = Completer<void>();
    final call = ++_serial;
    _calls[call] = done;
    try {
      _control(op, call: call, lat: lat, lon: lon);
    } catch (e, s) {
      _calls.remove(call)?.completeError(e, s);
    }
    return done.future;
  }

  void _control(int op, {int call = 0, double lat = 0, double lon = 0}) {
    if (_handle == 0) return;
    if (!_bridge.control(_handle, op, call, lat, lon, _elapsed, _wall)) {
      throw StateError('Rust/Wasm hourly weather command rejected');
    }
    _drain();
  }

  Future<void> _runGet(int id, Uri uri) async {
    http.Response? response;
    try {
      response = await get(uri);
    } catch (_) {
      /* Rust interprets transport failure status 0. */
    }
    if (_handle == 0) return;
    final bytes = response?.bodyBytes ?? Uint8List(0);
    if (!_bridge.reply(
      _handle,
      id,
      response?.statusCode ?? 0,
      bytes.toJS,
      _elapsed,
      _wall,
    )) {
      throw StateError('Rust/Wasm hourly weather reply rejected');
    }
    _drain();
  }

  void _drain() {
    if (_handle == 0 || _draining) return;
    _draining = true;
    try {
      while (_handle != 0) {
        final raw = _bridge.take(_handle);
        if (raw == null) break;
        final message = jsonDecode(raw) as Map<String, dynamic>;
        switch (message['type']) {
          case 'snapshot':
          case 'reset':
            if (!_closing) onSnapshot(message);
          case 'done':
            _calls.remove(message['call'] as int)?.complete();
          case 'retired':
            _close();
          case 'get':
            final query = Map<String, String>.from(message['query'] as Map);
            final url = Uri.https(
              message['host'] as String,
              message['path'] as String,
              query.isEmpty ? null : query,
            );
            unawaited(_runGet(message['id'] as int, url));
        }
      }
    } finally {
      _draining = false;
      _arm();
    }
  }

  void _arm() {
    _timer?.cancel();
    _timer = null;
    if (_handle == 0 || manualClock) return;
    final deadline = _bridge.delay(_handle);
    if (deadline < 0) return;
    final remaining = deadline.toInt() - _elapsed;
    _timer = Timer(
      Duration(milliseconds: remaining > 0 ? remaining : 0),
      () => _control(4),
    );
  }

  void dispose() {
    if (_closing || _handle == 0) return;
    _closing = true;
    // Rust retains pending terminal replies/timeouts, but no snapshot escapes.
    _control(5);
  }

  void _close() {
    _bridge.close(_handle);
    _handle = 0;
    for (final pending in _calls.values) {
      pending.complete();
    }
    _calls.clear();
  }
}
