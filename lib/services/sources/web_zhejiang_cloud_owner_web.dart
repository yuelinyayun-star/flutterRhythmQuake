import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

@JS('__rqFanWebCloudWasm')
external _CloudBridge? get _installed;

extension type _CloudBridge(JSObject _) implements JSObject {
  external int open();
  external void close(int h);
  external String command(int h, JSUint8Array command, JSUint8Array body);
}

final class WebZhejiangCloudOwner<T extends Object> {
  WebZhejiangCloudOwner({
    required this.get,
    required this.project,
    required this.publish,
  }) : _bridge =
           _installed ??
           (throw UnsupportedError(
             'Rust/Wasm Zhejiang cloud owner unavailable',
           )) {
    _handle = _bridge.open();
    if (_handle == 0)
      throw StateError('Rust/Wasm Zhejiang cloud allocation failed');
    _finalizer.attach(this, (_bridge, _handle), detach: this);
  }
  static final _finalizer = Finalizer<(_CloudBridge, int)>(
    (x) => x.$1.close(x.$2),
  );
  final Future<http.Response> Function(Uri) get;
  final T? Function(List<dynamic>) project;
  final void Function(T?) publish;
  final _CloudBridge _bridge;
  final _watch = Stopwatch()..start();
  final _calls = <int, Completer<void>>{};
  int _handle = 0, _serial = 0;
  Timer? _wake;

  void start(Duration interval, int attempts) => _command({
    'op': 'start',
    'interval': interval.inMilliseconds,
    'attempts': attempts < 1 ? 1 : attempts,
  });
  Future<void> fetch(int attempts) {
    final id = ++_serial;
    final done = Completer<void>();
    _calls[id] = done;
    try {
      _command({
        'op': 'fetch',
        'call': id,
        'attempts': attempts < 1 ? 1 : attempts,
      });
    } catch (e, s) {
      _calls.remove(id)?.completeError(e, s);
    }
    return done.future;
  }

  void stop({required bool clear}) => _command({'op': 'stop', 'clear': clear});
  Future<void> _get(int id, String url) async {
    http.Response? response;
    try {
      response = await get(Uri.parse(url));
    } catch (_) {}
    if (_handle != 0)
      _command({
        'op': 'reply',
        'id': id,
        'status': response?.statusCode ?? 0,
      }, body: response?.bodyBytes);
  }

  void _project(int id, List<dynamic> row) {
    T? frame;
    try {
      frame = project(row);
    } catch (_) {
      /* The timezone/presentation adapter rejected the frame. */
    }
    _command({'op': 'projected', 'id': id, 'ok': frame != null}, frame: frame);
  }

  void _command(Map<String, dynamic> v, {Uint8List? body, T? frame}) {
    if (_handle == 0) return;
    v['now'] = _watch.elapsedMilliseconds;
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
    for (final row in (result['events'] as List).cast<Map<String, dynamic>>()) {
      switch (row['type']) {
        case 'get':
          unawaited(_get(row['id'] as int, row['url'] as String));
        case 'frame':
          _project(row['id'] as int, row['row'] as List<dynamic>);
        case 'publish':
          publish(frame!);
        case 'clear':
          publish(null);
        case 'done':
          _calls.remove(row['call'] as int)?.complete();
      }
    }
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
