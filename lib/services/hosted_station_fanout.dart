import 'dart:async';

import 'sources/hosted_station_source_worker.dart'
    show HostedPAlertPreparedDisplay;

/// The process mailbox has exactly one destructive reader. Map, automation and
/// details subscribe here independently; canceling one cannot consume another's
/// events. New subscribers get only current view state, never transient alerts.
class HostedStationFanout {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _latest = <String, Map<String, dynamic>>{};
  bool get hasListener => _events.hasListener;
  static const _keys = {
    'nied': 'nied',
    'niedPrepared': 'nied',
    'whewsNied': 'nied',
    'snet': 'snet',
    'whewsSnet': 'snet',
    'kma': 'kma',
    'whewsKma': 'kma',
    'cwa': 'cwa',
    'palert': 'palert',
    'seisjs': 'seisjs',
    'lpgm': 'lpgm',
  };
  static String? viewKey(Object? kind) => _keys[kind];
  void invalidate(String kind) => _latest.remove(kind);
  void add(Map<String, dynamic> packet) {
    final key = _keys[packet['kind']];
    if (packet['kind'] == 'signal' &&
        packet['source'] == 'palert' &&
        packet['action'] == 'expired') {
      final old = _latest['palert'];
      if (old != null) {
        _latest['palert'] = {
          ...old,
          'detectedStationIds': const [],
          'detectionGrid': const [],
        };
      }
    }
    if (key == 'palert' &&
        packet[HostedPAlertPreparedDisplay.detectionSupersededKey] == true) {
      // This station decode started before a more recent sideband. New listeners
      // need the latest known detection geometry, never the obsolete packet's.
      final current = _latest[key];
      _latest[key!] = {
        ...packet,
        HostedPAlertPreparedDisplay.detectionSupersededKey: false,
        'detectedStationIds': current?['detectedStationIds'] ?? const [],
        'detectionGrid': current?['detectionGrid'] ?? const [],
      };
    } else if (key != null) {
      _latest[key] = packet;
    }
    _events.add(packet);
  }

  void clear() => _latest.clear();
  Stream<Map<String, dynamic>> get stream => Stream.multi((sink) {
    final sub = _events.stream.listen(
      sink.addSync,
      onError: sink.addErrorSync,
      onDone: sink.closeSync,
    );
    sink.onCancel = sub.cancel;
    for (final item in _latest.values) {
      sink.add({
        ...item,
        'hostedInitialView': true,
        if (item['kind'] == 'palert') 'hostedDetectionStateCurrent': true,
      });
    }
  }, isBroadcast: true);
}

/// At most one not-yet-delivered *view* per canonical source (including aliases).
/// An active B retires an older dormant A before it reaches the FIFO. Signals
/// do not take part in replacement and go through in their own arrival order.
class DormantStationViews<T> {
  final _pending = <String, (String, T)>{};
  bool get isEmpty => _pending.isEmpty;
  void invalidate(String kind) => _pending.remove(kind);
  void clear() => _pending.clear();
  void submit(
    String wireKind,
    T value, {
    required bool receiverAvailable,
    required void Function(String, T) emit,
  }) {
    final key = HostedStationFanout.viewKey(wireKind);
    if (key != null) {
      _pending.remove(key);
      if (!receiverAvailable) {
        _pending[key] = (wireKind, value);
        return;
      }
    }
    emit(wireKind, value);
  }

  void flush(void Function(String, T) emit) {
    final copy = _pending.values.toList(growable: false);
    _pending.clear();
    for (final (kind, value) in copy) {
      emit(kind, value);
    }
  }
}

// A source-reset boundary must be queued after the old source's archive work,
// not applied synchronously while an older readback is still pending.
Future<void> queueHostedArchiveReset(
  Future<void> previous,
  void Function() reset,
) => previous.then((_) => reset());
