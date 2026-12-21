import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// A browser HTTP capability. The Rust worker issues request identities and
/// cancel intents; this class neither parses JMA nor maintains a timer/cache.
final class WebWolfxDetailHttpHost {
  WebWolfxDetailHttpHost({required this.endpoint, required this.reply});
  final Uri endpoint;
  final Future<void> Function(int id, int status, String? bodyBase64) reply;
  final _requests = <int, http.Client>{};
  bool _disposed = false;

  void apply(List<Map<String, Object?>> actions) {
    if (_disposed) return;
    for (final action in actions) {
      final id = action['id'] as int;
      switch (action['op']) {
        case 'get':
          if (_requests.containsKey(id))
            throw StateError('Duplicate HTTP request identity');
          final client = http.Client();
          _requests[id] = client;
          unawaited(_fetch(id, client));
        case 'cancel':
          _requests.remove(id)?.close();
      }
    }
  }

  Future<void> _fetch(int id, http.Client client) async {
    var status = 0;
    String? body;
    try {
      final response = await client.get(endpoint);
      status = response.statusCode;
      if (status == 200) body = base64Encode(response.bodyBytes);
    } catch (_) {
      // Network errors are reported to Rust, not re-tried here.
    } finally {
      if (identical(_requests[id], client)) {
        _requests.remove(id);
        client.close();
        if (!_disposed) await reply(id, status, body);
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final client in _requests.values) {
      client.close();
    }
    _requests.clear();
  }
}
