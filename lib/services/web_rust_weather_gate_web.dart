import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

final _reportedWeatherModules = <String>{};
bool webRustWeatherAvailable(String globalKey) {
  if (globalContext.getProperty<JSAny?>(globalKey.toJS) != null) return true;
  if (_reportedWeatherModules.add(globalKey)) {
    final errors = globalContext.getProperty<JSObject?>(
      '__rqWeatherCapabilityErrors'.toJS,
    );
    final reason = errors?.getProperty<JSString?>(globalKey.toJS)?.toDart;
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: UnsupportedError(
          'Rust Web weather unavailable: $globalKey${reason == null ? '' : ': $reason'}',
        ),
        library: 'RhythmQuake weather',
        context: ErrorDescription(
          'while selecting a local weather API; no Dart fallback',
        ),
      ),
    );
  }
  return false;
}
