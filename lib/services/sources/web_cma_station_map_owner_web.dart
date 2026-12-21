import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

@JS('__rqCmaStationMapWasm')
external _Bridge? get _installed;

extension type _Bridge(JSObject _) implements JSObject {
  external int open();
  external void close(int h);
  external String command(int h, JSUint8Array head, JSUint8Array body);
}

const selected = bool.fromEnvironment(
  'RQ_WEB_CMA_STATION_MAP_CANDIDATE',
  defaultValue: true,
);

final class WebCmaStationMapOwner {
  WebCmaStationMapOwner({
    required this.get,
    required this.directory,
    required this.observations,
  }) : _bridge =
           _installed ??
           (throw UnsupportedError(
             'Rust/Wasm CMA map station owner unavailable',
           )) {
    _handle = _bridge.open();
    if (_handle == 0)
      throw StateError('Rust/Wasm CMA map station allocation failed');
    _finalizer.attach(this, (_bridge, _handle), detach: this);
  }
  static final _finalizer = Finalizer<(_Bridge, int)>((x) => x.$1.close(x.$2));
  final Future<http.Response> Function(Uri, bool, int, http.Client?) get;
  final void Function(List<dynamic>, List<String>) directory;
  final void Function(Map<String, dynamic>) observations;
  final _Bridge _bridge;
  final _clock = Stopwatch()..start();
  final _waiters = <int, (Completer<void>, http.Client?)>{};
  int _serial = 0;
  late final int _handle;
  Timer? _timer;
  Future<void> ensure({
    required bool force,
    required bool has,
    DateTime? fetched,
    http.Client? client,
  }) {
    final call = ++_serial;
    final pending = Completer<void>();
    _waiters[call] = (pending, client);
    try {
      _command({
        'op': 'directory',
        'call': call,
        'force': force,
        'has': has,
        'fetched': fetched?.microsecondsSinceEpoch,
      });
    } catch (e, s) {
      _waiters.remove(call)?.$1.completeError(e, s);
    }
    return pending.future;
  }

  void preload(Iterable<String> ids, Map<String, int> observed) =>
      _command({'op': 'enqueue', 'ids': ids.toList(), 'observed': observed});
  Future<void> _fetch(Map row) async {
    http.Response? result;
    try {
      result = await get(
        Uri.parse(row['url'] as String),
        row['directory'] as bool,
        row['seconds'] as int,
        _waiters[row['call']]?.$2,
      );
    } catch (_) {}
    _command({
      'op': 'reply',
      'id': row['id'],
      'status': result?.statusCode ?? 0,
    }, body: result?.bodyBytes);
  }

  void _command(Map<String, dynamic> v, {Uint8List? body}) {
    v['now'] = _clock.elapsedMilliseconds;
    v['wall'] = DateTime.now().microsecondsSinceEpoch;
    final raw = jsonDecode(
      _bridge.command(
        _handle,
        utf8.encode(jsonEncode(v)).toJS,
        (body ?? Uint8List(0)).toJS,
      ),
    ) as Map;
    _timer?.cancel();
    _timer = null;
    if (raw['deadline'] case final int at) {
      final remaining = at - _clock.elapsedMilliseconds;
      _timer = Timer(
        Duration(milliseconds: remaining > 0 ? remaining : 0),
        () => _command({'op': 'tick'}),
      );
    }
    for (final row in (raw['events'] as List).cast<Map>()) {
      switch (row['type']) {
        case 'get':
          unawaited(_fetch(row));
        case 'directory':
          directory(
            row['value'] as List<dynamic>,
            (row['rain'] as List).cast<String>(),
          );
        case 'observations':
          observations({
            for (final pair in (row['value'] as List).cast<List>())
              pair[0] as String: pair[1],
          });
        case 'done':
          _waiters.remove(row['call'] as int)?.$1.complete();
      }
    }
  }
}
