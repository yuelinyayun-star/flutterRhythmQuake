import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;

import 'native_station_core_library_io.dart';

/// Pure system I/O and state projection adapter for CMA home current weather.
/// All station selection, 5 km debouncing, cache validation, refresh/retry
/// timers, HTTP deadlines, and stale-revision invalidation live in Rust.
final class NativeCmaLocalWeatherOwner implements Finalizable {
  NativeCmaLocalWeatherOwner({
    required this.readPrefs,
    required this.savePrefs,
    required this.get,
    required this.onState,
    required this.onDirectory,
    required this.onObservationCache,
    required this.manualClock,
  }) {
    _api.verifyBindings();
    final weak = WeakReference(this);
    _port = RawReceivePort(
      Zone.current.bindUnaryCallback<void, Object?>(
        (_) => weak.target?._drain(),
      ),
    );
    try {
      _handle = _api.open(
        _port.sendPort.nativePort,
        NativeApi.postCObject.cast(),
        manualClock ? 1 : 0,
      );
      if (_handle == nullptr) {
        throw StateError('Native CMA local weather owner unavailable');
      }
      _finalizer.attach(this, _handle, detach: this);
      _portFinalizer.attach(this, _port, detach: this);
    } catch (_) {
      _port.close();
      rethrow;
    }
  }

  static bool defaultOwnerForPlatform({
    required bool isWindows,
    required bool isAndroid,
    required bool isFlutterTest,
    required bool librarySupported,
  }) => (isWindows || isAndroid) && (!isFlutterTest || librarySupported);

  static bool get supported => StationCoreLibrary.supported;

  static bool get windowsDefault => defaultOwnerForPlatform(
    isWindows: Platform.isWindows,
    isAndroid: false,
    isFlutterTest: Platform.environment['FLUTTER_TEST'] == 'true',
    librarySupported: supported,
  );

  static bool get androidDefault => defaultOwnerForPlatform(
    isWindows: false,
    isAndroid: Platform.isAndroid,
    isFlutterTest: Platform.environment['FLUTTER_TEST'] == 'true',
    librarySupported: supported,
  );

  static bool get webDefault => false;
  static Map<String, dynamic>? parseDirectoryForWeb(Uint8List bytes) => null;
  static Map<String, dynamic>? parseObservationForWeb(
    String stationId,
    Uint8List bytes,
  ) => null;

  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);
  static final _portFinalizer = Finalizer<RawReceivePort>(
    (port) => port.close(),
  );

  final Future<Map<String, Object?>> Function() readPrefs;
  final Future<void> Function(double lat, double lng, Map<String, dynamic> station)
  savePrefs;
  final Future<http.Response> Function(Uri uri) get;
  final void Function(Map<String, dynamic>) onState;
  final void Function(List<dynamic>) onDirectory;
  final void Function(String stationId, Map<String, dynamic> observation)
  onObservationCache;
  final bool manualClock;

  final _calls = <int, Completer<void>>{};
  late final RawReceivePort _port;
  Pointer<Void> _handle = nullptr;
  int _serial = 0;
  bool _draining = false;
  bool _closing = false;

  Future<void> startForLocation(double lat, double lng) =>
      _request(1, lat: lat, lng: lng);
  Future<void> refreshNow() => _request(2);
  void clearLocation() => _control(3);
  void pause(bool clearState) => _control(4, arg: clearState ? 1 : 0);
  void advanceForTest(int elapsedMs) => _control(5, elapsed: elapsedMs);
  void ingestExternalState(bool hasObservation) =>
      _control(6, arg: hasObservation ? 1 : 0);

  Future<void> _request(int op, {double lat = 0, double lng = 0}) {
    if (_closing) return Future.value();
    final id = ++_serial;
    final done = Completer<void>();
    _calls[id] = done;
    try {
      _control(op, id: id, lat: lat, lng: lng);
    } catch (error, stack) {
      _calls.remove(id)?.completeError(error, stack);
    }
    return done.future;
  }

  void _control(
    int op, {
    int id = 0,
    double lat = 0,
    double lng = 0,
    int arg = 0,
    int elapsed = 0,
  }) {
    if (_handle == nullptr) return;
    if (_api.control(_handle, op, id, lat, lng, arg, elapsed) != 1) {
      throw StateError('Native CMA local weather command rejected');
    }
    _drain();
  }

  void _sendReply(int op, int id, int status, Uint8List bytes) {
    if (_handle == nullptr) return;
    final ok = using((arena) {
      final memory = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length)
        ..asTypedList(bytes.length).setAll(0, bytes);
      return _api.reply(_handle, op, id, status, memory, bytes.length);
    });
    if (ok != 1) {
      throw StateError('Native CMA local weather reply rejected');
    }
    _drain();
  }

  Future<void> _runReadPrefs(int id) async {
    Map<String, Object?> payload = const {};
    try {
      payload = await readPrefs();
    } catch (_) {
      payload = const {};
    }
    if (_handle == nullptr) return;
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
    if (_handle == nullptr) return;
    _sendReply(2, id, 200, Uint8List(0));
  }

  Future<void> _runGet(int id, Uri uri) async {
    http.Response? response;
    try {
      response = await get(uri);
    } catch (_) {
      // Rust owns transport error, timeout, retry, and fallback policy.
    }
    if (_handle == nullptr) return;
    _sendReply(
      3,
      id,
      response?.statusCode ?? 0,
      response?.bodyBytes ?? Uint8List(0),
    );
  }

  void _drain() {
    if (_handle == nullptr || _draining) return;
    _draining = true;
    try {
      using((arena) {
        final len = arena<Size>();
        while (_handle != nullptr) {
          final ptr = _api.take(_handle, len);
          if (ptr == nullptr) break;
          final message =
              jsonDecode(utf8.decode(ptr.asTypedList(len.value)))
                  as Map<String, dynamic>;
          switch (message['type']) {
            case 'state':
              if (!_closing) onState(message);
            case 'directory':
              if (!_closing) onDirectory(message['summaries'] as List);
            case 'observation_cache':
              if (!_closing) {
                onObservationCache(
                  message['stationId'] as String,
                  message['observation'] as Map<String, dynamic>,
                );
              }
            case 'read_prefs':
              unawaited(_runReadPrefs(message['id'] as int));
            case 'save_prefs':
              unawaited(
                _runSavePrefs(
                  message['id'] as int,
                  (message['lat'] as num).toDouble(),
                  (message['lng'] as num).toDouble(),
                  message['station'] as Map<String, dynamic>,
                ),
              );
            case 'get':
              unawaited(
                _runGet(
                  message['id'] as int,
                  Uri.parse(message['url'] as String),
                ),
              );
            case 'done':
              _calls.remove(message['call'] as int)?.complete();
            case 'retired':
              _close();
          }
        }
      });
    } finally {
      _draining = false;
    }
  }

  void dispose() {
    if (_handle == nullptr || _closing) return;
    _closing = true;
    _control(7);
  }

  void _close() {
    if (_handle == nullptr) return;
    _port.close();
    _finalizer.detach(this);
    _portFinalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
    for (final pending in _calls.values) {
      pending.complete();
    }
    _calls.clear();
  }
}

final class _Bindings {
  void verifyBindings() {
    try {
      final symbols = <Function>[open, control, reply, take, close];
      assert(symbols.length == 5);
    } catch (error) {
      throw StateError('Native CMA local weather ABI unavailable: $error');
    }
  }

  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>, Uint32),
        Pointer<Void> Function(int, Pointer<Void>, int)
      >('rq_cma_local_weather_open');
  late final control = lib
      .lookupFunction<
        Uint32 Function(
          Pointer<Void>,
          Uint32,
          Uint64,
          Double,
          Double,
          Uint64,
          Uint64,
        ),
        int Function(Pointer<Void>, int, int, double, double, int, int)
      >('rq_cma_local_weather_control');
  late final reply = lib
      .lookupFunction<
        Uint32 Function(
          Pointer<Void>,
          Uint32,
          Uint64,
          Uint32,
          Pointer<Uint8>,
          Size,
        ),
        int Function(Pointer<Void>, int, int, int, Pointer<Uint8>, int)
      >('rq_cma_local_weather_reply');
  late final take = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_cma_local_weather_take');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_cma_local_weather_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
