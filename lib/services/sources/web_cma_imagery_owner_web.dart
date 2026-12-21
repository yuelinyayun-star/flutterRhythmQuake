import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

@JS('__rqCmaLiveImageryWasm')
external _ImageryBridge? get _installed;

extension type _ImageryBridge(JSObject _) implements JSObject {
  external int open(bool rain);
  external void close(int h);
  external String command(int h, JSUint8Array command, JSUint8Array body);
}

final class WebCmaImageryOwner<T extends Object> {
  WebCmaImageryOwner({
    required bool rain,
    required this.now,
    required this.get,
    required this.decode,
    required this.publish,
    required this.discard,
    required this.clear,
    required this.cached,
  }) : _bridge =
           _installed ??
           (throw UnsupportedError(
             'Rust/Wasm realtime CMA imagery unavailable',
           )) {
    _handle = _bridge.open(rain);
    if (_handle == 0)
      throw StateError('Rust/Wasm CMA imagery allocation failed');
    _finalizer.attach(this, (_bridge, _handle), detach: this);
  }
  static final _finalizer = Finalizer<(_ImageryBridge, int)>(
    (x) => x.$1.close(x.$2),
  );
  final DateTime Function() now;
  final Future<http.Response> Function(Uri) get;
  final Future<T> Function(int, Uint8List, int, int) decode;
  final void Function(T) publish, discard;
  final void Function() clear, cached;
  final _ImageryBridge _bridge;
  final _watch = Stopwatch()..start();
  final _calls = <int, Completer<void>>{};
  int _handle = 0, _serial = 0;
  Timer? _wake;

  Future<void> start(Duration interval, int attempts) =>
      _call('start', attempts, interval);
  Future<void> fetch(int attempts) => _call('fetch', attempts);
  void stop({required bool clear}) => _command({'op': 'stop', 'clear': clear});
  Future<void> _call(String op, int attempts, [Duration? interval]) {
    final id = ++_serial;
    final done = Completer<void>();
    _calls[id] = done;
    try {
      _command({
        'op': op,
        'call': id,
        'attempts': attempts < 1 ? 1 : attempts,
        'interval': interval?.inMilliseconds,
      });
    } catch (e, s) {
      _calls.remove(id)?.completeError(e, s);
    }
    return done.future;
  }

  Future<void> _get(int id, String url) async {
    http.Response? response;
    try {
      response = await get(Uri.parse(url));
    } catch (_) {
      /* Rust interprets failure status 0. */
    }
    if (_handle != 0)
      _command({
        'op': 'reply',
        'id': id,
        'status': response?.statusCode ?? 0,
      }, body: response?.bodyBytes);
  }

  Future<void> _decode(
    int id,
    int time,
    Uint8List body,
    int width,
    int height,
  ) async {
    T? rendered;
    try {
      rendered = await decode(time, body, width, height);
    } catch (_) {
      /* Failed renderer ack is not success. */
    }
    final accepted =
        _handle != 0 &&
        _command({
          'op': 'decoded',
          'id': id,
          'ok': rendered != null,
        }, rendered: rendered);
    if (rendered != null && !accepted) discard(rendered);
  }

  bool _command(Map<String, dynamic> v, {Uint8List? body, T? rendered}) {
    if (_handle == 0) return false;
    v['now'] = _watch.elapsedMilliseconds;
    v['wall'] = now().millisecondsSinceEpoch;
    final raw = _bridge.command(
      _handle,
      utf8.encode(jsonEncode(v)).toJS,
      (body ?? Uint8List(0)).toJS,
    );
    final result = jsonDecode(raw) as Map<String, dynamic>;
    _wake?.cancel();
    _wake = null;
    if (result['deadline'] case final int at) {
      final remaining = at - _watch.elapsedMilliseconds;
      _wake = Timer(
        Duration(milliseconds: remaining > 0 ? remaining : 0),
        () => _command({'op': 'tick'}),
      );
    }
    var accepted = false;
    for (final row in (result['events'] as List).cast<Map<String, dynamic>>()) {
      switch (row['type']) {
        case 'get':
          unawaited(_get(row['id'] as int, row['url'] as String));
        case 'decode':
          unawaited(
            _decode(
              row['id'] as int,
              row['time'] as int,
              body!,
              row['width'] as int,
              row['height'] as int,
            ),
          );
        case 'publish':
          if (rendered == null)
            throw StateError('Missing validated CMA host frame');
          accepted = true;
          publish(rendered);
        case 'clear':
          clear();
        case 'cached':
          cached();
        case 'done':
          _calls.remove(row['call'] as int)?.complete();
      }
    }
    return accepted;
  }

  void dispose() {
    if (_handle == 0) return;
    _wake?.cancel();
    _wake = null;
    _finalizer.detach(this);
    _bridge.close(_handle);
    _handle = 0;
    for (final c in _calls.values) {
      c.complete();
    }
    _calls.clear();
  }
}
