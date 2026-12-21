import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'china_local_alert_port_stub.dart'
    if (dart.library.io) 'china_local_alert_port_io.dart'
    if (dart.library.js_interop) 'china_local_alert_port_web.dart';

final class ChinaLocalAlertOwner {
  ChinaLocalAlertOwner({
    required this.get,
    required this.config,
    required this.onEvent,
  });
  final Future<http.Response> Function(Uri) get;
  final Map<String, dynamic> Function() config;
  final void Function(Map<String, dynamic>) onEvent;
  final LocalAlertPort _port = LocalAlertPort();
  final _clock = Stopwatch()..start();
  final _waiters = <int, Completer<void>>{};
  Timer? _timer;
  int _serial = 0;

  void start(int interval) => _command({'op': 'start', 'interval': interval});
  void stop() => _command({'op': 'stop'});
  Future<void> fetch() {
    final id = ++_serial;
    final pending = Completer<void>();
    _waiters[id] = pending;
    try {
      _command({'op': 'fetch', 'call': id});
    } catch (e, s) {
      _waiters.remove(id)?.completeError(e, s);
    }
    return pending.future;
  }

  Future<void> _get(int id, String url) async {
    http.Response? response;
    try {
      response = await get(Uri.parse(url));
    } catch (_) {}
    _command({
      'op': 'reply',
      'id': id,
      'status': response?.statusCode ?? 0,
      'bytes': response?.bodyBytes ?? Uint8List(0),
      'config': config(),
    });
  }

  void _command(Map<String, dynamic> input) {
    input['now'] = _clock.elapsedMilliseconds;
    final r = jsonDecode(
      _port.command(utf8.encode(jsonEncode(input))),
    ) as Map<String, dynamic>;
    _timer?.cancel();
    _timer = null;
    if (r['deadline'] case final int at) {
      final remaining = at - _clock.elapsedMilliseconds;
      _timer = Timer(
        Duration(milliseconds: remaining > 0 ? remaining : 0),
        () => _command({'op': 'tick'}),
      );
    }
    for (final row in (r['events'] as List).cast<Map<String, dynamic>>()) {
      switch (row['type']) {
        case 'get':
          unawaited(_get(row['id'] as int, row['url'] as String));
        case 'done':
          _waiters.remove(row['call'] as int)?.complete();
        default:
          onEvent(row);
      }
    }
  }
}
