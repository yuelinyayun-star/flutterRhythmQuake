import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:latlong2/latlong.dart';

import '../../models/weather_alert_map_item.dart';
import 'native_station_core_library_io.dart';

/// Transport and presentation adapter; all timing and snapshot policy is Rust.
final class NativeWeatherAlertOwner implements Finalizable {
  NativeWeatherAlertOwner({
    this.get,
    required this.onLoading,
    required this.onSnapshot,
    bool manualClock = false,
    int loopbackPort = 0,
  }) {
    _api.verifyBindings();
    final weak = WeakReference(this);
    // RawReceivePort otherwise executes in Zone.root. Keep app logging and
    // any existing http.runWithClient transport bound to the originating zone.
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
        get == null ? 1 : 0,
        loopbackPort,
      );
      if (_handle == nullptr) {
        throw StateError('Native weather alert owner allocation failed');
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
  static bool get windowsDefault =>
      Platform.isWindows &&
      (Platform.environment['FLUTTER_TEST'] != 'true' || supported);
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

  final Future<(int, Uint8List)?> Function()? get;
  final void Function(bool) onLoading;
  final void Function(List<WeatherAlertMapItem>) onSnapshot;
  late final RawReceivePort _port;
  Pointer<Void> _handle = nullptr;
  final _calls = <int, Completer<void>>{};
  bool _disposed = false, _draining = false, _running = false;
  int _nextCall = 0;
  DateTime? _lastFetchTime;

  bool get running => _running;
  DateTime? get lastFetchTime => _lastFetchTime;
  bool get hasFreshSnapshot => _control(5) == 2;

  void start(Duration interval) =>
      _control(1, interval.inMilliseconds.clamp(1, 0x7fffffffffffffff));
  void stop() => _control(2);

  Future<void> fetch(bool force) {
    final call = ++_nextCall;
    final result = Completer<void>();
    _calls[call] = result;
    try {
      _control(3, force ? 1 : 0, call);
    } catch (error, stack) {
      _calls.remove(call)?.completeError(error, stack);
    }
    return result.future;
  }

  void advanceForTest(int elapsedMs, int wallMs) =>
      _control(4, elapsedMs, 0, wallMs);

  int _control(int op, [int arg = 0, int tag = 0, int wallMs = 0]) {
    if (_disposed) throw StateError('Native weather alert owner disposed');
    final result = _api.control(_handle, op, arg, tag, wallMs);
    if (result == 0) throw StateError('Native weather alert control rejected');
    _drain();
    return result;
  }

  Future<void> _executeGet(int serial) async {
    final fetch = get;
    if (fetch == null) throw StateError('Unexpected host HTTP request');
    (int, Uint8List)? response;
    try {
      response = await fetch();
    } catch (error) {
      // Preserve transport-error handling; there is no retry in Flutter.
      response = null;
    }
    if (_disposed) return;
    final bytes = response?.$2;
    using((arena) {
      final count = bytes?.length ?? 0;
      final data = count == 0
          ? nullptr.cast<Uint8>()
          : (arena<Uint8>(count)..asTypedList(count).setAll(0, bytes!));
      if (_api.reply(_handle, serial, response?.$1 ?? 0, data, count) != 1) {
        throw StateError('Native weather alert response rejected');
      }
    });
    _drain();
  }

  void _drain() {
    if (_disposed || _draining) return;
    _draining = true;
    try {
      using((arena) {
        final length = arena<Size>();
        while (!_disposed) {
          final data = _api.take(_handle, length);
          if (data == nullptr) break;
          final value = jsonDecode(
            utf8.decode(data.asTypedList(length.value)),
          ) as Map<String, dynamic>;
          switch (value['type']) {
            case 'get':
              unawaited(_executeGet(value['serial'] as int));
            case 'loading':
              onLoading(value['value'] as bool);
            case 'running':
              _running = value['value'] as bool;
            case 'fetchedAt':
              _lastFetchTime = switch (value['value']) {
                final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
                _ => null,
              };
            case 'snapshot':
              onSnapshot([
                for (final row in value['value'] as List) _alert(row as Map),
              ]);
            case 'done':
              _calls.remove(value['call'] as int)?.complete();
          }
        }
      });
    } finally {
      _draining = false;
    }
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

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _port.close();
    _finalizer.detach(this);
    _portFinalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
    for (final call in _calls.values) {
      call.complete();
    }
    _calls.clear();
  }
}

class _Bindings {
  void verifyBindings() {
    try {
      final symbols = <Function>[open, control, reply, take, close];
      assert(symbols.length == 5);
    } catch (error) {
      throw StateError('Native weather alert list ABI unavailable: $error');
    }
  }

  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>, Uint32, Uint32, Uint32),
        Pointer<Void> Function(int, Pointer<Void>, int, int, int)
      >('rq_weather_alert_open_v2');
  late final control = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint32, Uint64, Uint64, Int64),
        int Function(Pointer<Void>, int, int, int, int)
      >('rq_weather_alert_control');
  late final reply = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint64, Uint32, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, int, int, Pointer<Uint8>, int)
      >('rq_weather_alert_reply');
  late final take = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_weather_alert_take');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_weather_alert_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
