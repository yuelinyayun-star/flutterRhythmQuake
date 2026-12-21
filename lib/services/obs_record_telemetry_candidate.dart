import 'native_obs_automation_policy.dart';

class ObsRecordTelemetryCandidate {
  static Map<String, Object?> _shape(Object? raw) => switch (raw) {
    int value => {'kind': 'int', 'value': value},
    double value when value.isFinite => {'kind': 'double', 'value': value},
    double _ => {'kind': 'nonfinite'},
    String value => {'kind': 'text', 'units': value.codeUnits},
    _ => {'kind': 'other'},
  };

  static void probe() {
    final result = _request({'command': 'probe'});
    if (result['effect'] != 'probe' || result['version'] != 1) _unavailable();
  }

  static (int, int) project(Object? duration, Object? bytes) {
    final result = _request({
      'command': 'recordQuery',
      'duration': _shape(duration),
      'bytes': _shape(bytes),
    });
    if (result['effect'] == 'nonFinite') {
      throw UnsupportedError('Infinity or NaN toInt');
    }
    if (result['effect'] != 'recordTelemetry' ||
        result['durationMs'] is! int ||
        result['bytes'] is! int)
      _unavailable();
    return (result['durationMs'] as int, result['bytes'] as int);
  }

  static Never _unavailable() =>
      throw StateError('Rust OBS record telemetry unavailable');

  static Map<String, dynamic> _request(Map<String, Object?> details) {
    final Map<String, dynamic>? result;
    try {
      result = NativeObsAutomationPolicy.programRequest({
        'op': 'planObsRecordTelemetryV1',
        ...details,
      });
    } catch (_) {
      _unavailable();
    }
    return result ?? _unavailable();
  }
}
