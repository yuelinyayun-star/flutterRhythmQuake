import 'dart:convert';
import 'dart:js_interop';

@JS('__rqJmaWebDirectoryWasm')
external _DirectoryBridge? get _installed;

extension type _DirectoryBridge(JSObject _) implements JSObject {
  external _BrowserSession session(bool satellite, JSFunction onFrame);
}
extension type _BrowserSession(JSObject _) implements JSObject {
  external void start(int intervalMs, int attempts);
  external void stop(bool clear);
  external JSPromise<JSAny?> fetch(int attempts);
  external void close();
}

// Transitional UI delivery only; even this non-UI binding remains open in the strict ledger.
final class WebJmaDirectoryOwner {
  WebJmaDirectoryOwner({
    required bool satellite,
    required void Function(Map<String, dynamic>?) onFrame,
  }) : _onFrame = onFrame {
    final bridge = _installed ??
        (throw UnsupportedError('Rust/Wasm JMA directory unavailable'));
    _session = bridge.session(
      satellite,
      _receiver(WeakReference<WebJmaDirectoryOwner>(this)),
    );
    _finalizer.attach(this, _session, detach: this);
  }
  final void Function(Map<String, dynamic>?) _onFrame;
  static JSFunction _receiver(WeakReference<WebJmaDirectoryOwner> owner) =>
      ((String raw) => owner.target?._onFrame(jsonDecode(raw) as Map<String, dynamic>?)).toJS;
  static final _finalizer = Finalizer<_BrowserSession>((s) => s.close());
  late final _BrowserSession _session;
  void start(Duration interval, {int attempts = 1}) =>
      _session.start(interval.inMilliseconds, attempts);
  void stop({bool clear = false}) => _session.stop(clear);
  Future<void> fetch({int attempts = 1}) async { await _session.fetch(attempts).toDart; }
  void dispose() {
    _finalizer.detach(this);
    _session.close();
  }
}
