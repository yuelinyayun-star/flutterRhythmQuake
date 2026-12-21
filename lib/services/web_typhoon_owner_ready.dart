/// A read-only worker contract probe. The caller creates transport and obtains
/// preferences only after this returns. Each step has an explicit timeout.
Future<void> verifyWebTyphoonOwnerReady({
  required Future<Map<String, Object?>> Function(Map<String, Object?>) request,
  required Future<List<String>> Function(List<Object?>) activity,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final started = await request({'kind': 'start'}).timeout(timeout);
  if (started['error'] != null) throw StateError('${started['error']}');
  if ((await activity([]).timeout(timeout)).isNotEmpty) {
    throw StateError('Invalid typhoon Worker handshake');
  }
  final ping = await request({
    'kind': 'query',
    'command': {
      'op': 'candidateTyphoonPoll',
      'input': {'step': 'cacheRead', 'generation': 0, 'revision': 0},
    },
  }).timeout(timeout);
  final marker = ping['result'];
  if (ping['error'] != null ||
      marker is! Map ||
      marker['publish'] != false ||
      marker['refresh'] != true) {
    throw StateError('Rust Web typhoon polling capability unavailable');
  }
  final plan = await request({
    'kind': 'query',
    'command': {
      'op': 'candidateTyphoonPoll',
      'input': {'step':'snapshot','previous':[],'ids':[],'detail':[]},
    },
  }).timeout(timeout);
  final policy=plan['result'];
  if (plan['error']!=null || policy is! Map ||
      policy['do']!='render' || policy['complete']!=true ||
      policy['rows'] is! List || (policy['rows'] as List).isNotEmpty ||
      policy.containsKey('commit')) {
    throw StateError('Rust Web typhoon source-plan capability unavailable');
  }
}

/// A shared alternate event Worker and a standalone typhoon Worker cannot
/// claim the same page together. This lease does not start either Worker.
abstract final class WebTyphoonStandaloneReservation {
  static Object? _holder;
  static bool get held => _holder != null;

  static bool tryAcquire(Object candidate, {required bool sharedWorkerActive}) {
    if (sharedWorkerActive ||
        (_holder != null && !identical(_holder, candidate)))
      return false;
    _holder = candidate;
    return true;
  }

  static void release(Object candidate) {
    if (identical(_holder, candidate)) _holder = null;
  }
}
