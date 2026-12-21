import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../models/weather_alert_map_item.dart';

@JS('__rqWeatherAlertDetailWasm')
external _DetailBridge? get _installed;

extension type _DetailBridge(JSObject _) implements JSObject {
  external int open();
  external void close(int handle);
  external bool command(
    int h,
    int op,
    int serial,
    int status,
    JSUint8Array body,
    int elapsed,
    int wall,
  );
  external String? take(int h);
  external double deadline(int h);
}

final class WebWeatherAlertDetailOwner {
  WebWeatherAlertDetailOwner(this._get)
    : _bridge =
          _installed ??
          (throw UnsupportedError(
            'Rust/Wasm weather alert detail unavailable',
          )) {
    _handle = _bridge.open();
    if (_handle == 0)
      throw StateError('Rust/Wasm weather detail allocation failed');
  }

  final Future<http.Response> Function(Uri) _get;
  final _DetailBridge _bridge;
  final _clock = Stopwatch()..start();
  final _calls = <int, Completer<WeatherAlertDetail?>>{};
  final _models = <int, WeatherAlertDetail>{};
  int _handle = 0, _serial = 0;
  bool _draining = false;
  Timer? _timer;

  Future<WeatherAlertDetail?> fetch(String file) {
    final call = ++_serial;
    final result = Completer<WeatherAlertDetail?>();
    _calls[call] = result;
    try {
      _command(1, call, 0, utf8.encode(file));
    } catch (e, s) {
      _calls.remove(call)?.completeError(e, s);
    }
    return result.future;
  }

  void _command(int op, int serial, int status, Uint8List bytes) {
    if (_handle == 0) throw StateError('Rust/Wasm weather detail disposed');
    if (!_bridge.command(
      _handle,
      op,
      serial,
      status,
      bytes.toJS,
      _clock.elapsedMilliseconds,
      DateTime.now().millisecondsSinceEpoch,
    )) {
      throw StateError('Rust/Wasm weather detail command rejected');
    }
    _drain();
  }

  Future<void> _request(int serial, String url) async {
    http.Response? response;
    try {
      response = await _get(Uri.parse(url));
    } catch (_) {
      /* Rust owns transport failure. */
    }
    if (_handle != 0)
      _command(
        2,
        serial,
        response?.statusCode ?? 0,
        response?.bodyBytes ?? Uint8List(0),
      );
  }

  WeatherAlertDetail _object(Map v) => _models.putIfAbsent(
    v['id'] as int,
    () => _projectDetail(v['detail'] as Map),
  );

  void _drain() {
    if (_draining) return;
    _draining = true;
    try {
      while (_handle != 0) {
        final raw = _bridge.take(_handle);
        if (raw == null) break;
        final v = jsonDecode(raw) as Map<String, dynamic>;
        switch (v['type']) {
          case 'empty':
            _calls.remove(v['call'] as int)?.complete();
          case 'hit':
            _calls.remove(v['call'] as int)?.complete(_object(v));
          case 'wait':
            break;
          case 'get':
            unawaited(_request(v['request'] as int, v['url'] as String));
          default:
            if (v['evicted'] case final int id) _models.remove(id);
            final detail = v['detail'] == null ? null : _object(v);
            for (final call in (v['callers'] as List).cast<int>()) {
              _calls.remove(call)?.complete(detail);
            }
        }
      }
    } finally {
      _draining = false;
      _timer?.cancel();
      _timer = null;
      if (_handle != 0) {
        final at = _bridge.deadline(_handle);
        if (at >= 0) {
          final remaining = at.toInt() - _clock.elapsedMilliseconds;
          _timer = Timer(
            Duration(milliseconds: remaining > 0 ? remaining : 0),
            () => _command(4, 0, 0, Uint8List(0)),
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
    for (final call in _calls.values) {
      call.complete();
    }
    _calls.clear();
    _models.clear();
  }
}

WeatherAlertDetail _projectDetail(Map row) {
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
