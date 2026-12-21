import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'native_station_core_library_io.dart';

final class _NativePort {
  _NativePort() {
    // Resolve every symbol before constructing an owner or issuing HTTP.
    final lib = StationCoreLibrary.library;
    open = lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('rq_gfs_web_owner_open');
    close = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('rq_gfs_web_owner_close');
    reserve = lib.lookupFunction<Pointer<Uint8> Function(Pointer<Void>, Size), Pointer<Uint8> Function(Pointer<Void>, int)>('rq_gfs_web_owner_reserve');
    dispatch = lib.lookupFunction<Pointer<Uint8> Function(Pointer<Void>, Size), Pointer<Uint8> Function(Pointer<Void>, int)>('rq_gfs_web_owner_dispatch');
    size = lib.lookupFunction<Size Function(Pointer<Void>), int Function(Pointer<Void>)>('rq_gfs_web_owner_output_len');
  }
  late final Pointer<Void> Function() open;
  late final void Function(Pointer<Void>) close;
  late final Pointer<Uint8> Function(Pointer<Void>, int) reserve;
  late final Pointer<Uint8> Function(Pointer<Void>, int) dispatch;
  late final int Function(Pointer<Void>) size;
  String command(Pointer<Void> handle, List<int> head, Uint8List body) {
    final input = reserve(handle, head.length + body.length);
    if (input == nullptr) throw StateError('Rust GFS input allocation failed');
    final bytes = input.asTypedList(head.length + body.length);
    bytes.setAll(0, head);
    bytes.setAll(head.length, body);
    final out = dispatch(handle, head.length);
    if (out == nullptr) throw StateError('Rust GFS command rejected');
    return utf8.decode(out.asTypedList(size(handle)));
  }
}

final class NativeGfsWindOwner {
  NativeGfsWindOwner(this._http) : _port = _createPort() {
    _handle = _port.open();
    if (_handle == nullptr) throw StateError('Rust GFS owner allocation failed');
    _finalizer.attach(this, (_port, _handle), detach: this);
  }
  static _NativePort _createPort() {
    try {
      return _NativePort();
    } catch (error) {
      throw StateError('Native Rust GFS request owner unavailable: $error');
    }
  }
  static final _finalizer = Finalizer<(_NativePort, Pointer<Void>)>(
    (x) => x.$1.close(x.$2),
  );
  final Future<http.Response> Function(bool jian, Uri uri) _http;
  final _NativePort _port;
  final _calls = <int, Completer<({int time, List<dynamic> vectors})>>{};
  final _errors = <int, (Object, StackTrace)>{};
  late final Pointer<Void> _handle;
  int _serial = 0;

  Future<({int time, List<dynamic> vectors})> fetch(
    double s,
    double n,
    double w,
    double e,
  ) {
    final call = ++_serial;
    final result = Completer<({int time, List<dynamic> vectors})>();
    _calls[call] = result;
    try {
      _command({
        'op': 'fetch',
        'call': call,
        'bounds': [s, n, w, e],
      });
    } catch (e, s) {
      _calls.remove(call)?.completeError(e, s);
    }
    return result.future;
  }

  void clearCache() => _command({'op': 'clear'});
  Future<void> _get(Map<String, dynamic> effect) async {
    final id = effect['id'] as int;
    http.Response? response;
    try {
      response = await _http(
        effect['source'] == 'jian',
        Uri.https(
          effect['host'] as String,
          effect['path'] as String,
          Map<String, String>.from(effect['query'] as Map),
        ),
      );
    } catch (e, s) {
      _errors[id] = (e, s);
    }
    try {
      _command({
        'op': 'reply',
        'id': id,
        'status': response?.statusCode,
      }, body: response?.bodyBytes);
    } finally {
      _errors.remove(id);
    }
  }

  void _clock(Map<String, dynamic> effect) {
    final jian = effect['source'] == 'jian';
    final times = [
      for (final raw in effect['values'] as List)
        jian
            ? (raw is String
                  ? DateTime.tryParse("${raw.replaceFirst(' ', 'T')}+08:00")
                        ?.microsecondsSinceEpoch
                  : null)
            : DateTime.tryParse('${raw}Z')?.microsecondsSinceEpoch,
    ];
    _command({'op': 'clock', 'id': effect['id'], 'times': times});
  }

  void _command(Map<String, dynamic> command, {Uint8List? body}) {
    command['wall'] = DateTime.now().microsecondsSinceEpoch;
    final raw = _port.command(
      _handle,
      utf8.encode(jsonEncode(command)),
      body ?? Uint8List(0),
    );
    for (final event
        in (jsonDecode(raw) as List).cast<Map<String, dynamic>>()) {
      switch (event['type']) {
        case 'get':
          unawaited(_get(event));
        case 'clock':
          _clock(event);
        case 'grid':
          _calls.remove(event['call'] as int)?.complete((
            time: event['time'] as int,
            vectors: event['vectors'] as List<dynamic>,
          ));
        case 'error':
          final call = _calls.remove(event['call'] as int),
              message = event['message'] as String;
          final rawError = _errors[event['transport']];
          if (rawError != null) {
            call?.completeError(rawError.$1, rawError.$2);
          } else if (message.startsWith('Jian wind request failed')) {
            call?.completeError(StateError(message));
          } else {
            call?.completeError(FormatException(message));
          }
      }
    }
  }
}
