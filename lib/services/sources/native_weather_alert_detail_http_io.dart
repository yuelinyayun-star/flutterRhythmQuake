import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../models/weather_alert_map_item.dart';
import 'native_station_core_library_io.dart';
import 'native_weather_alert_detail_io.dart' show weatherAlertDetailFromNative;

/// Only one-hop I/O and rendering-model identity. Cache, logical deadline,
/// redirect selection, loop count and cancellation semantics are native.
final class NativeWeatherAlertDetailHttpOwner implements Finalizable {
  NativeWeatherAlertDetailHttpOwner({
    this.primaryPort = 0,
    this.secondaryPort = 0,
    bool manualClock = false,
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
        primaryPort,
        secondaryPort,
      );
      if (_handle == nullptr) {
        throw StateError('Native detail HTTP policy unavailable');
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

  final int primaryPort;
  final int secondaryPort;
  late final RawReceivePort _port;
  Pointer<Void> _handle = nullptr;
  bool _draining = false;
  int _serial = 0;
  final _clients = <int, HttpClient>{};
  final _models = <int, WeatherAlertDetail>{};
  final _calls = <int, Completer<WeatherAlertDetail?>>{};

  Future<WeatherAlertDetail?> fetch(String file) {
    if (_handle == nullptr) return Future.value();
    final call = ++_serial;
    final done = Completer<WeatherAlertDetail?>();
    _calls[call] = done;
    try {
      final bytes = utf8.encode(file);
      final accepted = using((arena) {
        final buffer = _borrow(arena, bytes);
        return _api.fetch(_handle, call, buffer, bytes.length);
      });
      if (accepted != 1) throw StateError('Native detail request rejected');
      _drain();
    } catch (error, stack) {
      _calls.remove(call)?.completeError(error, stack);
    }
    return done.future;
  }

  void advanceForTest(int elapsedMs) {
    if (_api.advance(_handle, elapsedMs) != 1) {
      throw StateError('Native detail loopback clock rejected');
    }
    _drain();
  }

  static Pointer<Uint8> _borrow(Arena arena, Uint8List bytes) =>
      arena<Uint8>(bytes.isEmpty ? 1 : bytes.length)
        ..asTypedList(bytes.length).setAll(0, bytes);

  HttpClient _client() {
    final client = HttpClient();
    if (primaryPort != 0) client.findProxy = (_) => 'DIRECT';
    return client;
  }

  Future<void> _execute(Map<String, dynamic> command) async {
    final hop = command['id'] as int;
    final connection = command['client'] as int;
    var headers = <Map<String, String>?>[];
    var body = Uint8List(0);
    var status = 0;
    try {
      final uri = Uri.parse(command['url'] as String);
      // Test hosts may only ever make real I/O to the authorized local fixture.
      if (primaryPort != 0 &&
          (uri.scheme != 'http' ||
              (uri.host != '127.0.0.1' && uri.host != 'localhost') ||
              (uri.port != primaryPort && uri.port != secondaryPort))) {
        throw StateError('Weather detail fixture attempted to leave loopback');
      }
      final client = _clients.putIfAbsent(connection, _client);
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      for (final header in (command['headers'] as Map).entries) {
        request.headers.set(header.key as String, header.value as String);
      }
      final response = await request.close();
      // The SDK retains its normal socket, framing and decompression behavior.
      // Do not supply status or redirect metadata until the entire body
      // actually drains; a truncated successful response is not an HTTP 200.
      final output = await response.fold(
        BytesBuilder(copy: false),
        (buffer, bytes) => buffer..add(bytes),
      );
      body = output.takeBytes();
      status = response.statusCode;
      headers = [
        for (final value
            in response.headers[HttpHeaders.locationHeader] ?? const <String>[])
          _location(uri, value),
      ];
    } catch (_) {
      // Underlying socket/Dart IO exception. The Rust owner decides failure.
    }
    if (_handle == nullptr) return;
    final loc = utf8.encode(jsonEncode(headers));
    final result = using((arena) {
      return _api.reply(
        _handle,
        hop,
        status,
        _borrow(arena, loc),
        loc.length,
        _borrow(arena, body),
        body.length,
      );
    });
    if (result != 1) throw StateError('Native detail HTTP reply rejected');
    _drain();
  }

  static Map<String, String>? _location(Uri original, String raw) {
    try {
      final reference = Uri.parse(raw);
      return {
        'reference': reference.toString(),
        'target': original.resolveUri(reference).toString(),
      };
    } catch (_) {
      return null;
    }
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
            case 'get':
              unawaited(_execute(message));
            case 'release':
              _clients.remove(message['client'] as int)?.close();
            case 'complete':
              if (message['evicted'] case final int id) _models.remove(id);
              final value = message['detail'] == null
                  ? null
                  : _models.putIfAbsent(
                      message['id'] as int,
                      () => weatherAlertDetailFromNative(
                        message['detail'] as Map,
                      ),
                    );
              for (final id in (message['callers'] as List).cast<int>()) {
                _calls.remove(id)?.complete(value);
              }
          }
        }
      });
    } finally {
      _draining = false;
    }
  }

  void dispose() {
    if (_handle == nullptr) return;
    _port.close();
    _finalizer.detach(this);
    _portFinalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
    for (final client in _clients.values) {
      client.close(force: true);
    }
    _clients.clear();
    _models.clear();
    for (final call in _calls.values) {
      call.complete();
    }
    _calls.clear();
  }
}

final class _Bindings {
  void verifyBindings() {
    try {
      final symbols = <Function>[open, fetch, reply, advance, take, close];
      assert(symbols.length == 6);
    } catch (error) {
      throw StateError('Native weather detail ABI unavailable: $error');
    }
  }

  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>, Uint32, Uint32, Uint32),
        Pointer<Void> Function(int, Pointer<Void>, int, int, int)
      >('rq_weather_detail_http_open');
  late final fetch = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint64, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, int, Pointer<Uint8>, int)
      >('rq_weather_detail_http_fetch');
  late final reply = lib
      .lookupFunction<
        Uint32 Function(
          Pointer<Void>,
          Uint64,
          Uint32,
          Pointer<Uint8>,
          Size,
          Pointer<Uint8>,
          Size,
        ),
        int Function(
          Pointer<Void>,
          int,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
        )
      >('rq_weather_detail_http_reply');
  late final advance = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint64),
        int Function(Pointer<Void>, int)
      >('rq_weather_detail_http_advance');
  late final take = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>),
        Pointer<Uint8> Function(Pointer<Void>, Pointer<Size>)
      >('rq_weather_detail_http_take');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_weather_detail_http_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
