import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

@JS()
extension type _JmaPublicBulletinRuntime(JSObject _) implements JSObject {
  external JSString command(JSString input);
  external JSNumber rule(JSNumber phase, JSNumber a, JSNumber b, JSNumber c);
}

abstract final class WebJmaPublicBulletinRuntime {
  static _JmaPublicBulletinRuntime _require(String key) {
    final value = globalContext.getProperty<JSObject?>(key.toJS);
    if (value != null) return _JmaPublicBulletinRuntime(value);
    final errors = globalContext.getProperty<JSObject?>(
      '__rqWeatherCapabilityErrors'.toJS,
    );
    final error = errors?.getProperty<JSString?>(key.toJS)?.toDart;
    throw StateError(
      'Required Rust Web JMA capability unavailable: $key'
      '${error == null ? '' : ': $error'}',
    );
  }

  static void requireAbi(String key) => _require(key);

  static Object? command(String key, String op, Map<String, Object?> args) =>
      jsonDecode(
        _require(key).command(jsonEncode({'op': op, ...args}).toJS).toDart,
      );

  static int rule(String key, int phase, int a, int b, int c) =>
      _require(key).rule(phase.toJS, a.toJS, b.toJS, c.toJS).toDartInt;
}
