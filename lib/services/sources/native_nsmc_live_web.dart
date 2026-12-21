import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

@JS('__rqNsmcLiveWasm')
external _Bridge? get _bridge;

extension type _Bridge(JSObject _) implements JSObject {
  external JSNumber policy(JSNumber op, JSNumber a, JSNumber b);
  external JSString command(JSNumber op, JSUint8Array bytes);
}

const selected = bool.fromEnvironment(
  'RQ_WEB_NSMC_LIVE_CANDIDATE',
  defaultValue: true,
);
_Bridge get _active =>
    _bridge ?? (throw StateError('NSMC live Rust/Wasm unavailable'));
int policy(int op, [int a = 0, int b = 0]) =>
    _active.policy(op.toJS, a.toJS, b.toJS).toDartInt;
void requireAbi() {
  if (policy(0) != 1) throw StateError('NSMC live Rust/Wasm ABI mismatch');
}

dynamic _command(int op, List<int> bytes) => jsonDecode(
  _active
      .command(
        op.toJS,
        (bytes is Uint8List ? bytes : Uint8List.fromList(bytes)).toJS,
      )
      .toDart,
);
dynamic plan(int op, [String text = '']) => _command(op, utf8.encode(text));
List<Map<String, dynamic>> catalog(List<int> bytes) =>
    (_command(2, bytes) as List).cast<Map<String, dynamic>>();
