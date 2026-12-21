import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

@JS('__rqEmscCatalogWasm')
external _EmscCatalog? get _bridge;

extension type _EmscCatalog(JSObject _) implements JSObject {
  external String command(JSUint8Array input);
}

abstract final class NativeEmscAdmission {
  static bool get windowsDefault => false;
  static bool get webRequested =>
      const bool.fromEnvironment('RQ_WEB_EMSC_CATALOG_RUST_CANDIDATE', defaultValue: true);
  static bool get webReady => _bridge != null;

  static Object? _call(String op, [Map<String, Object?>? fields]) {
    final bridge = _bridge;
    if (bridge == null) {
      final failures = globalContext.getProperty<JSObject?>(
        '__rqWeatherCapabilityErrors'.toJS,
      );
      final reason = failures?.getProperty<JSString?>('__rqEmscCatalogWasm'.toJS)?.toDart;
      throw StateError(reason == null
          ? 'Web Rust EMSC catalogue ABI unavailable'
          : 'Web Rust EMSC catalogue ABI unavailable: $reason');
    }
    final encoded = utf8.encode(jsonEncode({'op': op, ...?fields}));
    return jsonDecode(bridge.command(encoded.toJS));
  }

  static void requireAbi() {
    if (_call('ready') != 1) {
      throw StateError('Web Rust EMSC catalogue ABI unavailable');
    }
  }
  static void requireRetryAbi() => requireAbi();
  static void requireRetentionAbi() => requireAbi();
  static void requireFeatureAbi() => requireAbi();
  static void requireEnvelopeAbi() => requireAbi();
  static void requireDisplayAbi() => requireAbi();
  static int retryDelayMillis(int base, int failures) =>
      _call('retry', {'base': base, 'failures': failures}) as int;
  static List<int> retainedOrder(List<int> clocks) =>
      (_call('order', {'clocks': clocks}) as List).cast<int>();
  static Map<String, dynamic>? projectFeature(Map<String, Object?> fields) =>
      _call('feature', {'fields': fields}) as Map<String, dynamic>?;
  static (String, int) projectDisplay(Map<String, Object?> fields) {
    final dto = _call('display', {'fields': fields}) as Map;
    return (String.fromCharCodes((dto['location'] as List).cast<int>()),
        dto['intensity'] as int);
  }

  static bool acceptHistoryEnvelope(bool hasList) =>
      _call('historyEnvelope', {'hasList': hasList}) == true;
  static bool acceptLiveEnvelope(String? action, bool hasMap) =>
      _call('liveEnvelope', {'action': action, 'hasMap': hasMap}) == true;
  static bool acceptHttpStatus(int code) =>
      _call('httpStatus', {'status': code}) == true;
  static int timeoutMs() => _call('timeoutMs') as int;
  static bool active(bool running, int generation, int owner) =>
      _call('active', {'running': running, 'generation': generation, 'owner': owner}) == true;

  static bool admit({
    required double magnitude,
    required bool existing,
    required bool live,
    required bool seenLive,
    required int? oldMicros,
    required int? newMicros,
    required bool shallowEqual,
  }) => _call('admit', {
    'magnitude': magnitude, 'existing': existing, 'live': live,
    'seenLive': seenLive, 'old': oldMicros, 'new': newMicros,
    'shallowEqual': shallowEqual,
  }) == true;
}
