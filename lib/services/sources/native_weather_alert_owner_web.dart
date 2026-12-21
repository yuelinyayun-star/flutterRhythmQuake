import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:latlong2/latlong.dart';

import '../../models/weather_alert_map_item.dart';

@JS('__rqWeatherAlertMapWasm')
external _AlertBridge? get _installed;

extension type _AlertBridge(JSObject _) implements JSObject {
  external int open(bool manual);
  external void close(int handle);
  external int control(int h, int op, int arg, int call, int elapsed, int wall);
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

final class NativeWeatherAlertOwner {
  NativeWeatherAlertOwner({
    required Future<(int, Uint8List)?> Function()? get,
    required this.onLoading,
    required this.onSnapshot,
    this.manualClock = false,
    int loopbackPort = 0,
  }) : _get =
           get ??
           (throw UnsupportedError('Browser weather alert transport required')),
       _bridge =
           _installed ??
           (throw UnsupportedError('Rust/Wasm weather alert map unavailable')) {
    if (loopbackPort != 0)
      throw UnsupportedError('Native loopback is unavailable on Web');
    _handle = _bridge.open(manualClock);
    if (_handle == 0)
      throw StateError('Rust/Wasm weather alert map allocation failed');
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

  final Future<(int, Uint8List)?> Function() _get;
  final bool manualClock;
  final void Function(bool) onLoading;
  final void Function(List<WeatherAlertMapItem>) onSnapshot;
  final _AlertBridge _bridge;
  final _clock = Stopwatch()..start();
  final _calls = <int, Completer<void>>{};
  int _handle = 0, _serial = 0, _manualElapsed = 0, _manualWall = 0;
  Timer? _timer;
  bool _draining = false, _running = false;
  DateTime? _fetched;
  int get _elapsed => manualClock ? _manualElapsed : _clock.elapsedMilliseconds;
  int get _wall =>
      manualClock ? _manualWall : DateTime.now().millisecondsSinceEpoch;
  bool get running => _running;
  DateTime? get lastFetchTime => _fetched;
  bool get hasFreshSnapshot => _control(5) == 2;

  void start(Duration interval) => _control(1, interval.inMilliseconds);
  void stop() => _control(2);
  Future<void> fetch(bool force) {
    final call = ++_serial;
    final done = Completer<void>();
    _calls[call] = done;
    try {
      _control(3, force ? 1 : 0, call);
    } catch (e, s) {
      _calls.remove(call)?.completeError(e, s);
    }
    return done.future;
  }

  void advanceForTest(int elapsedMs, int wallMs) {
    if (!manualClock || elapsedMs < _manualElapsed)
      throw StateError('Invalid weather alert test clock');
    _manualElapsed = elapsedMs;
    _manualWall = wallMs;
    _control(4);
  }

  int _control(int op, [int arg = 0, int call = 0]) {
    if (_handle == 0) throw StateError('Rust/Wasm weather alert map disposed');
    final result = _bridge.control(_handle, op, arg, call, _elapsed, _wall);
    if (result == 0)
      throw StateError('Rust/Wasm weather alert control rejected');
    _drain();
    return result;
  }

  Future<void> _request(int serial) async {
    (int, Uint8List)? response;
    try {
      response = await _get();
    } catch (_) {
      /* Rust owns transport errors. */
    }
    if (_handle == 0) return;
    if (!_bridge.reply(
      _handle,
      serial,
      response?.$1 ?? 0,
      (response?.$2 ?? Uint8List(0)).toJS,
      _elapsed,
      _wall,
    )) {
      throw StateError('Rust/Wasm weather alert reply rejected');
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
        final value = jsonDecode(raw) as Map<String, dynamic>;
        switch (value['type']) {
          case 'get':
            unawaited(_request(value['serial'] as int));
          case 'decode':
            Timer.run(() {
              if (_handle != 0) _control(6);
            });
          case 'loading':
            onLoading(value['value'] as bool);
          case 'running':
            _running = value['value'] as bool;
          case 'fetchedAt':
            final ms = value['value'] as int?;
            _fetched = ms == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(ms);
          case 'snapshot':
            onSnapshot([
              for (final r in value['value'] as List) _alert(r as Map),
            ]);
          case 'done':
            _calls.remove(value['call'] as int)?.complete();
        }
      }
    } finally {
      _draining = false;
      _timer?.cancel();
      _timer = null;
      if (_handle != 0 && !manualClock) {
        final dh = _bridge.delay(_handle);
        if (dh >= 0) {
          final remaining = dh.toInt() - _elapsed;
          _timer = Timer(
            Duration(milliseconds: remaining > 0 ? remaining : 0),
            () => _control(4),
          );
        }
      }
    }
  }

  void dispose() {
    if (_handle == 0) return;
    _timer?.cancel();
    _timer = null;
    _bridge.close(_handle);
    _handle = 0;
    for (final d in _calls.values) {
      d.complete();
    }
    _calls.clear();
  }

  static double _number(Object? value) =>
      value is num ? value.toDouble() : double.parse(value as String);
  static LatLng _point(List pair) => LatLng(_number(pair[0]), _number(pair[1]));
  static WeatherAlertMapItem _alert(Map row) => WeatherAlertMapItem(
    id: row['id'] as String,
    aid: row['aid'] as String,
    fileId: row['fileId'] as String,
    areaName: row['areaName'] as String,
    title: row['title'] as String,
    center: _point(row['center'] as List),
    signalType: row['signalType'] as String,
    signalLevel: row['signalLevel'] as String,
    typeCode: row['typeCode'] as String,
    levelCode: row['levelCode'] as String,
    polygons: [
      for (final ring in row['polygons'] as List)
        [for (final pair in ring as List) _point(pair as List)],
    ],
  );
}
