import 'dart:js_interop';
import 'dart:typed_data';

@JS('__rqChinaLocalAlertWasm')
external _AlertBridge? get _installed;

extension type _AlertBridge(JSObject _) implements JSObject {
  external int open();
  external void close(int h);
  external String command(int h, JSUint8Array bytes);
}

final class LocalAlertPort {
  LocalAlertPort()
    : _bridge =
          _installed ??
          (throw UnsupportedError(
            'Rust/Wasm local China weather owner unavailable',
          )) {
    _handle = _bridge.open();
    if (_handle == 0)
      throw StateError('Rust/Wasm local alert owner allocation failed');
    _finalizer.attach(this, (_bridge, _handle), detach: this);
  }
  final _AlertBridge _bridge;
  late final int _handle;
  static final _finalizer = Finalizer<(_AlertBridge, int)>(
    (x) => x.$1.close(x.$2),
  );
  String command(Uint8List bytes) => _bridge.command(_handle, bytes.toJS);
}
