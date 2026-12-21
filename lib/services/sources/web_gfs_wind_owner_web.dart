import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

@JS('__rqGfsWebOwnerWasm')
external _WindOwnerBridge? get _installed;

extension type _WindOwnerBridge(JSObject _) implements JSObject {
  external int open();
  external void close(int h);
  external String command(int h, JSUint8Array head, JSUint8Array body);
}

final class WebGfsWindOwner {
  WebGfsWindOwner(this._http)
    : _port =
          _installed ??
          (throw UnsupportedError('Rust/Wasm GFS HTTP owner unavailable')) {
    _handle = _port.open();
    if (_handle == 0) throw StateError('Rust/Wasm GFS owner allocation failed');
    _finalizer.attach(this, (_port, _handle), detach: this);
  }
  static final _finalizer = Finalizer<(_WindOwnerBridge, int)>(
    (x) => x.$1.close(x.$2),
  );
  final Future<http.Response> Function(bool jian, Uri uri) _http;
  final _WindOwnerBridge _port;
  final _calls = <int, Completer<({int time, List<dynamic> vectors})>>{};
  final _errors = <int, (Object, StackTrace)>{};
  late final int _handle;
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
      utf8.encode(jsonEncode(command)).toJS,
      (body ?? Uint8List(0)).toJS,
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
