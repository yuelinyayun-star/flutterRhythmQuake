import 'dart:async';
import 'dart:js_interop';

@JS('WebSocket')
extension type _Socket._(JSObject _) implements JSObject {
  external factory _Socket(JSString url);
  external int get readyState;
  external void send(JSString text);
  external void close();
  external set onopen(JSFunction? callback);
  external set onclose(JSFunction? callback);
  external set onerror(JSFunction? callback);
  external set onmessage(JSFunction? callback);
}

@JS()
extension type _Message._(JSObject _) implements JSObject {
  external JSAny? get data;
}

/// A browser WebSocket capability, not a connection policy. All connect,
/// close and send decisions are received from the one Rust Worker.
final class WebWolfxSocketHost {
  WebWolfxSocketHost({
    required this.urls,
    required this.control,
    required this.deliver,
    required this.status,
    required this.error,
  });

  final List<Uri> urls;
  final Future<void> Function(String op, int generation) control;
  final Future<void> Function(String? text, int generation) deliver;
  final void Function(String state) status;
  final void Function(Object) error;
  final _sockets = <int, _Socket>{};
  final _closing = <int>{};
  bool _disposed = false;

  void apply(List<Map<String, Object?>> actions) {
    if (_disposed) return;
    for (final action in actions) {
      final generation = action['generation'] as int?;
      switch (action['op']) {
        case 'open':
          _open(generation!, action['endpoint'] as int);
        case 'close':
          _close(generation!);
        case 'send':
          final channel = _sockets[generation];
          try {
            channel?.send((action['text'] as String).toJS);
          } catch (_) {
            _report('wolfxSocketFailed', generation!);
          }
        case 'status':
          status(action['state'] as String);
      }
    }
  }

  void _report(String op, int generation) {
    if (_disposed) return;
    unawaited(control(op, generation).catchError(_reportError));
  }

  void _reportError(Object problem, StackTrace _) {
    if (!_disposed) error(problem);
  }

  void _open(int generation, int endpoint) {
    try {
      final channel = _Socket(urls[endpoint].toString().toJS);
      _sockets[generation] = channel;
      channel.onopen = ((JSAny? _) {
        _report('wolfxSocketOpened', generation);
      }).toJS;
      channel.onerror = ((JSAny? _) {
        _report('wolfxSocketFailed', generation);
      }).toJS;
      channel.onclose = ((JSAny? _) {
        if (_closing.remove(generation)) {
          _release(generation);
          _report('wolfxSocketClosed', generation);
        } else {
          _report('wolfxSocketFailed', generation);
        }
      }).toJS;
      channel.onmessage = ((_Message message) {
        if (_disposed) return;
        final raw = message.data.dartify();
        unawaited(
          deliver(
            raw is String ? raw : null,
            generation,
          ).catchError(_reportError),
        );
      }).toJS;
    } catch (_) {
      _report('wolfxSocketFailed', generation);
    }
  }

  void _release(int generation) {
    final channel = _sockets.remove(generation);
    if (channel == null) return;
    channel.onclose = null;
    channel.onopen = null;
    channel.onerror = null;
    channel.onmessage = null;
  }

  void _close(int generation) {
    final channel = _sockets[generation];
    // A remote close may have already happened before Rust commands cleanup.
    if (channel == null || channel.readyState == 3) {
      _release(generation);
      _report('wolfxSocketClosed', generation);
      return;
    }
    if (!_closing.add(generation)) return;
    try {
      channel.close();
    } catch (_) {
      _closing.remove(generation);
      _release(generation);
      _report('wolfxSocketClosed', generation);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final generation in _sockets.keys.toList()) {
      final channel = _sockets[generation]!;
      _release(generation);
      try {
        channel.close();
      } catch (_) {}
    }
    _closing.clear();
  }
}
