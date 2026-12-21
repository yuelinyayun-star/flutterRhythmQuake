import '../../models/typhoon_data.dart';

/// Plain JSON courier: business validation lives in the shared Rust policy.
typedef WebTyphoonWorkerRequest = Future<Map<String, Object?>> Function(
  Map<String, Object?> request,
);

final class WebZjTyphoonValidationPort {
  const WebZjTyphoonValidationPort(this._request, this._epoch);
  final WebTyphoonWorkerRequest _request;

  /// Return a monotonically changing ownership token, including invalidation
  /// on disposal. Never bind this to an unrelated Worker for the same page.
  final int Function() _epoch;

  Future<Object?> _check(String phase, Object? input) async {
    final epoch = _epoch();
    final reply = await _request({
      'kind': 'query',
      'command': {'op': 'validateZjTyphoon', 'phase': phase, 'input': input},
    });
    if (epoch != _epoch())
      throw StateError('Rust typhoon validation superseded');
    if (reply['error'] case final Object error) throw StateError('$error');
    final ack = reply['result'];
    if (ack is! Map ||
        ack['schema'] != 1 ||
        ack['phase'] != phase ||
        !ack.containsKey('value')) {
      throw StateError('Rust typhoon validation capability unavailable');
    }
    final value = ack['value'];
    if (phase == 'activity') {
      if (value is! List || value.any((id) => id is! String)) {
        throw StateError('Invalid Rust typhoon activity response');
      }
    } else if (value != null) {
      throw StateError('Invalid Rust typhoon validation ACK');
    }
    return value;
  }

  Future<List<String>> activity(Object? raw) async => List<String>.of(
    (await _check(
      'activity',
      raw is List
          ? [
              for (final item in raw)
                if (item is Map) item['tfid']?.toString() else null,
            ]
          : null,
    ) as List).cast<String>(),
  );

  Future<void> detail(Object? raw, String expected) async {
    final map = raw is Map ? raw : null;
    final points = map?['points'];
    await _check('detail', {
      'identity': map?['tfid']?.toString(),
      'expected': expected,
      'active': map?['isactive']?.toString(),
      'pointCount': points is List ? points.length : null,
    });
  }

  Future<void> track(int count, List<TyphoonPoint> points) async {
    await _check('track', {
      'pointCount': count,
      'points': [
        for (final p in points) [p.lat?.toString(), p.lng?.toString(), p.time],
      ],
    });
  }
}
