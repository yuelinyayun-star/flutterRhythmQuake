import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;

import 'native_station_core_library_io.dart';

/// No source timer, stale-generation policy, location lookup or cache in Dart.
final class NativeWeatherHourlyOwner implements Finalizable {
  NativeWeatherHourlyOwner({
    required this.get,
    required this.onSnapshot,
    required this.manualClock,
    this.testWall,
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
        throw StateError('Native hourly weather owner unavailable');
      }
      _finalizer.attach(this, _handle, detach: this);
      _portFinalizer.attach(this, _port, detach: this);
    } catch (_) {
      _port.close();
      rethrow;
    }
  }

  static bool get supported => StationCoreLibrary.supported;

  static bool defaultOwnerForPlatform({
    required bool isWindows,
    required bool isAndroid,
    required bool isFlutterTest,
    required bool librarySupported,
  }) => (isWindows || isAndroid) && (!isFlutterTest || librarySupported);

  // Windows applications always use the owner. Stub-only Dart unit tests
  // without a requested DLL exercise the compatibility implementation.
  static bool get windowsDefault =>
      Platform.isWindows &&
      (Platform.environment['FLUTTER_TEST'] != 'true' || supported);

  // Android applications always use the owner with no silent Dart fallback.
  static bool get androidDefault => defaultOwnerForPlatform(
    isWindows: false,
    isAndroid: Platform.isAndroid,
    isFlutterTest: Platform.environment['FLUTTER_TEST'] == 'true',
    librarySupported: supported,
  );
  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);
  static final _portFinalizer = Finalizer<RawReceivePort>(
    (port) => port.close(),
  );
  static const _realWall = -9223372036854775808;

  final Future<http.Response> Function(Uri) get;
  final void Function(Map<String, dynamic>) onSnapshot;
  final DateTime Function()? testWall;
  final bool manualClock;
  final _calls = <int, Completer<void>>{};
  late final RawReceivePort _port;
  Pointer<Void> _handle = nullptr;
  int _serial = 0;
  bool _draining = false;
  bool _closing = false;
  int get _wall => testWall?.call().millisecondsSinceEpoch ?? _realWall;

  Future<void> start(double latitude, double longitude) =>
      _request(1, latitude, longitude);
  Future<void> refresh() => _request(2);
  void pause(bool clear) => _control(3, id: clear ? 1 : 0);
  void advanceForTest(int elapsed) => _control(4, elapsed: elapsed);

  Future<void> _request(int op, [double lat = 0, double lng = 0]) {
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
    int elapsed = 0,
  }) {
    if (_handle == nullptr) return;
    if (_api.control(_handle, op, id, lat, lng, _wall, elapsed) != 1) {
      throw StateError('Native hourly weather command rejected');
    }
    _drain();
  }

  Future<void> _runGet(int id, Uri uri) async {
    http.Response? response;
    try {
      response = await get(uri);
    } catch (_) {
      // Rust owns transport error, timeout, stale-response, and retry policy.
    }
    if (_handle == nullptr) return;
    final bytes = response?.bodyBytes ?? Uint8List(0);
    final result = using((arena) {
      final memory = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length)
        ..asTypedList(bytes.length).setAll(0, bytes);
      return _api.reply(
        _handle,
        id,
        response?.statusCode ?? 0,
        memory,
        bytes.length,
        _wall,
      );
    });
    if (result != 1) throw StateError('Native hourly weather reply rejected');
    _drain();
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
          final message = jsonDecode(
            utf8.decode(ptr.asTypedList(len.value)),
          ) as Map<String, dynamic>;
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
      });
    } finally {
      _draining = false;
    }
  }

  void dispose() {
    if (_handle == nullptr || _closing) return;
    _closing = true;
    // Stop periodic work now; existing callers finish on their original
    // response/timeout as in the legacy service. No further snapshot escapes.
    _control(5);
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
      // Evaluating the lazy lookups before open prevents partial ownership:
      // a mismatched DLL must fail at the service boundary, not on an I/O reply.
      final symbols = <Function>[open, control, reply, take, close];
      assert(symbols.length == 5);
    } catch (error) {
      throw StateError('Native hourly weather ABI unavailable: $error');
    }
  }

  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>, Uint32),
        Pointer<Void> Function(int, Pointer<Void>, int)
      >('rq_weather_hourly_owner_open');
  late final control = lib
      .lookupFunction<
        Uint32 Function(
          Pointer<Void>,
          Uint32,
          Uint64,
          Double,
          Double,
          Int64,
          Uint64,
        ),
        int Function(Pointer<Void>, int, int, double, double, int, int)
      >('rq_weather_hourly_owner_control');
  late final reply = lib
      .lookupFunction<
        Uint32 Function(
          Pointer<Void>,
          Uint64,
          Uint32,
          Pointer<Uint8>,
          Size,
          Int64,
        ),
        int Function(Pointer<Void>, int, int, Pointer<Uint8>, int, int)
      >('rq_weather_hourly_owner_reply');
  late final take = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_weather_hourly_owner_take');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_weather_hourly_owner_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
