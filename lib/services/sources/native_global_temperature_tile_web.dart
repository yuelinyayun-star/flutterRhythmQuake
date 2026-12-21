import 'dart:js_interop';
import 'global_temperature_tile_projection.dart';
import 'weather_native_abi_guard.dart';
export 'global_temperature_tile_projection.dart' show GlobalTemperatureTilePlan;
@JS('__rqGlobalTemperatureWasm')
external _Temp? get _installed;
extension type _Temp(JSObject _) implements JSObject {
  external bool? get typedV4;
  external _Projection fields(int us);
  external _Projection? fieldsWide(int milliseconds, int microsecond);
}
extension type _Projection(JSObject _) implements JSObject {
  external String get period;
  external String get url;
  external int get delay;
}
GlobalTemperatureTilePlan globalTemperatureTilePlan(DateTime time) {
  final bridge = _installed;
  if (bridge == null || bridge.typedV4 != true) {
    throw UnsupportedError('Required Rust/Wasm global-temperature projection v4 unavailable');
  }
  // The historical opt-out now changes only the precision contract, never the owner.
  const defaultPrecision = bool.fromEnvironment('RQ_WEB_GLOBAL_TEMPERATURE_TILE_CANDIDATE', defaultValue:true);
  final x = defaultPrecision ? bridge.fields(time.microsecondsSinceEpoch) : bridge.fieldsWide(time.millisecondsSinceEpoch, time.microsecond);
  if (x==null) {
    // SDK exception text at the positive civil-time endpoint. The condition is decided in Rust.
    throw ArgumentError('(275760, 9, 13, 1, 0, 0, 0, 0)');
  }
  return (period:x.period, urlTemplate:x.url, delay:Duration(microseconds:x.delay));
}
GlobalTemperatureTilePlan? availableGlobalTemperatureTilePlan(DateTime time) {
  GlobalTemperatureTilePlan? result;
  if (!weatherNativeAbiReady('Global temperature tiles', () { result = globalTemperatureTilePlan(time); })) return null;
  return result;
}
