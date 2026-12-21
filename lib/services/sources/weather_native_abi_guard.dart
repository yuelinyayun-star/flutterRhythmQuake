import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;

final _reportedWeatherAbiFailures = <String>{};

/// Linux/Web and explicitly opted-out native modes keep their existing paths.
/// A missing required native payload disables only its own overlay.
bool weatherNativeAbiReady(String source, void Function() probe) {
  try {
    probe();
    return true;
  } catch (error) {
    if (kIsWeb) rethrow;
    if (_reportedWeatherAbiFailures.add(source)) {
      debugPrint('[$source] Native Rust API unavailable: $error');
    }
    return false;
  }
}
