import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;

import '../../models/weather_alert_map_item.dart';
import 'native_station_core_library_io.dart';

/// The Rust owner chooses cache hits, request identity and completion fan-out.
/// Dart only executes the existing transport and retains model object identity.
final class NativeWeatherAlertDetailOwner implements Finalizable {
  NativeWeatherAlertDetailOwner(this.get) {
    _owner = _open();
    if (_owner == nullptr) throw StateError('Native detail owner unavailable');
    _finalizer.attach(this, _owner, detach: this);
  }

  static bool get supported => StationCoreLibrary.supported;
  static final _library = StationCoreLibrary.library;
  static final _open = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_weather_detail_open',
      );
  static final _close = _library
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_weather_detail_close',
      );
  static final _finalizer = NativeFinalizer(_close);
  static final _dispatch = _library
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Uint32,
          Uint64,
          Uint32,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          int,
          int,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_weather_detail_dispatch');
  static final _free = _library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_weather_detail_free');

  final Future<http.Response> Function(String key) get;
  final _calls = <int, Completer<WeatherAlertDetail?>>{};
  // Exact object reuse for Value/model consumers; eviction is commanded by Rust.
  final _models = <int, WeatherAlertDetail>{};
  late Pointer<Void> _owner;
  int _serial = 0;

  Future<WeatherAlertDetail?> fetch(String file) {
    final call = ++_serial;
    final choice = _command(1, call, 0, utf8.encode(file));
    switch (choice['type']) {
      case 'empty':
        return Future.value();
      case 'hit':
        return Future.value(_object(choice));
      case 'wait':
      case 'get':
        final done = Completer<WeatherAlertDetail?>();
        _calls[call] = done;
        if (choice['type'] == 'get') {
          unawaited(
            _request(choice['request'] as int, choice['key'] as String),
          );
        }
        return done.future;
      default:
        throw StateError('Unexpected native weather detail decision');
    }
  }

  Future<void> _request(int serial, String key) async {
    http.Response? response;
    try {
      response = await get(key);
    } catch (_) {
      // Failed retrieval never becomes a valid cached detail.
    }
    if (_owner == nullptr) return;
    final result = _command(
      2,
      serial,
      response?.statusCode ?? 0,
      response?.bodyBytes ?? Uint8List(0),
    );
    if (result['evicted'] case final int id) _models.remove(id);
    final detail = result['detail'] == null ? null : _object(result);
    for (final call in (result['callers'] as List).cast<int>()) {
      _calls.remove(call)?.complete(detail);
    }
  }

  Map<String, dynamic> _command(int op, int call, int status, Uint8List body) =>
      using((arena) {
        final input = arena<Uint8>(body.isEmpty ? 1 : body.length)
          ..asTypedList(body.length).setAll(0, body);
        final len = arena<Size>();
        final result = _dispatch(
          _owner,
          op,
          call,
          status,
          input,
          body.length,
          len,
        );
        if (result == nullptr) {
          throw StateError('Native weather detail call rejected');
        }
        try {
          return jsonDecode(utf8.decode(result.asTypedList(len.value)))
              as Map<String, dynamic>;
        } finally {
          _free(result, len.value);
        }
      });

  WeatherAlertDetail _object(Map result) => _models.putIfAbsent(
    result['id'] as int,
    () => weatherAlertDetailFromNative(result['detail'] as Map),
  );

  void dispose() {
    if (_owner == nullptr) return;
    _finalizer.detach(this);
    _close.asFunction<void Function(Pointer<Void>)>()(_owner);
    _owner = nullptr;
    for (final result in _calls.values) {
      result.complete();
    }
    _calls.clear();
    _models.clear();
  }
}

WeatherAlertDetail weatherAlertDetailFromNative(Map row) {
  return WeatherAlertDetail(
    head: row['head'] as String,
    alertId: row['alertId'] as String,
    province: row['province'] as String,
    city: row['city'] as String,
    stationName: row['stationName'] as String,
    signalType: row['signalType'] as String,
    signalLevel: row['signalLevel'] as String,
    typeCode: row['typeCode'] as String,
    levelCode: row['levelCode'] as String,
    issueTime: row['issueTime'] as String,
    issueContent: row['issueContent'] as String,
    relieveTime: row['relieveTime'] as String,
    fileId: row['fileId'] as String,
  );
}
