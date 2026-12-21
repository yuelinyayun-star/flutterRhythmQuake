import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';
@JS('__rqWeatherPlaybackWasm')
external _Bridge? get _bridge;
extension type _Bridge(JSObject _) implements JSObject {
  external JSString catalog(JSNumber kind, JSUint8Array bytes);
}
abstract final class NativeWeatherPlaybackCatalog {
  static List<Map<String, dynamic>> parse(int kind, Uint8List bytes) {
    final bridge = _bridge ?? (throw StateError('Rust/Wasm playback catalog unavailable'));
    final result = jsonDecode(bridge.catalog(kind.toJS,bytes.toJS).toDart);
    if (result is Map) throw FormatException('${result['error']}');
    return (result as List).cast<Map<String, dynamic>>();
  }
}
