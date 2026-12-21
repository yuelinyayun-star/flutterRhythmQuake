import 'dart:convert';
import 'dart:js_interop';

@JS('__rqGfsWindWasm')
external _GfsWindBridge? get _installed;

extension type _GfsWindBridge(JSObject _) implements JSObject {
  external String run(int operation, JSUint8Array input);
}

const selected = bool.fromEnvironment(
  'RQ_WEB_GFS_WIND_RUST_CANDIDATE',
  defaultValue: true,
);
_GfsWindBridge requireBridge() =>
    _installed ??
    (throw UnsupportedError('Rust/Wasm GFS wind API unavailable'));
void requireAbi() {
  requireBridge();
}

dynamic run(int op, Object? value) {
  final raw = requireBridge().run(op, utf8.encode(jsonEncode(value)).toJS);
  final result = jsonDecode(raw) as Map;
  if (result['error'] != null) throw FormatException(result['error'] as String);
  return result['data'];
}
