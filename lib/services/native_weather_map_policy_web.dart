import 'dart:js_interop';

import 'native_weather_map_policy_portable.dart' as portable;

@JS('__rqWeatherMapPolicy')
external _WasmWeatherMapPolicy? get _bridge;

extension type _WasmWeatherMapPolicy(JSObject _) implements JSObject {
  external int requiredSources(int general, int mobile);
}

/// Opt-in to the Rust acquisition policy without changing either display profile.
abstract final class NativeWeatherMapPolicy {
  static const _selected = bool.fromEnvironment(
    'RQ_WEB_WEATHER_MAP_POLICY_CANDIDATE',
    defaultValue: true,
  );
  static bool get supported => _selected && _bridge != null;

  static int requiredSources(int general, int mobile) {
    if (!_selected)
      return portable.NativeWeatherMapPolicy.requiredSources(general, mobile);
    final policy = _bridge;
    if (policy == null) {
      throw UnsupportedError('Rust Web weather-map source policy unavailable');
    }
    return policy.requiredSources(general, mobile);
  }
}
