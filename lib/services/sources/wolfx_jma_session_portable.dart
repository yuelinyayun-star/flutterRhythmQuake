import 'dart:typed_data';

import '../../models/unified_quake_data.dart';
import '../quake_event_adapter.dart';
import 'wolfx_jma_detail_decoder_portable.dart';
import 'wolfx_policy_portable.dart' as policy;

enum DetailRead { unavailable, join, snapshot, fetch }

enum DetailResponse { stale, refresh, decode, error }

DetailRead detailRead(bool manual, bool running, bool pending, int? ageUs) {
  if (!manual && !running) return DetailRead.unavailable;
  if (pending) return DetailRead.join;
  if (ageUs != null && policy.detailFresh(ageUs)) return DetailRead.snapshot;
  return manual ? DetailRead.fetch : DetailRead.unavailable;
}

DetailResponse detailResponse(bool current, int status) {
  if (!current) return DetailResponse.stale;
  return switch (status) {
    304 => DetailResponse.refresh,
    200 => DetailResponse.decode,
    _ => DetailResponse.error,
  };
}

abstract interface class DetailSession {
  List<UnifiedQuakeData> snapshot();
  void receive(
    Uint8List bytes,
    DateTime Function() now,
    void Function(UnifiedQuakeData)? onReport,
    bool Function() current,
  );
  void close();
}

DetailSession openDetailSession() => _PortableSession();

final class _PortableSession implements DetailSession {
  final _history = policy.openDetailHistory();
  Map<(String, String), UnifiedQuakeData> _observations = const {};
  String? _digest;
  bool _hasSnapshot = false;
  bool _closed = false;

  @override
  void close() {
    _closed = true;
    _history.close();
  }

  @override
  List<UnifiedQuakeData> snapshot() =>
      _observations.values.toList(growable: false);

  @override
  void receive(
    Uint8List bytes,
    DateTime Function() now,
    void Function(UnifiedQuakeData)? onReport,
    bool Function() current,
  ) {
    _closed = false;
    final data = decodeWolfxJmaDetail(bytes);
    final digest = data['md5'];
    if (digest is String && digest.isNotEmpty && digest == _digest) return;
    final rows = (data['reports'] as List).cast<Map<String, dynamic>>();
    final observations = <(String, String), UnifiedQuakeData>{};
    final pending = <({(String, String) key, UnifiedQuakeData event})>[];
    for (final row in rows) {
      final report = row['report'] as Map<String, dynamic>;
      final key = (row['eventId'] as String, report['id'] as String);
      final previous = _observations[key];
      if (previous != null) observations[key] = previous;
      final action = _history.action(
        key,
        live: onReport != null,
        previous: previous != null,
        lpgm: report['product'] == 'VXSE62',
      );
      if (action == policy.DetailAction.skip) continue;
      final event = QuakeEventAdapter.convertWolfxJmaDetail(
        row,
        isSnapshot: !_hasSnapshot,
      );
      if (event != null &&
          !event.isJmaLpgm &&
          !event.isCanceled &&
          event.warnArea.isNotEmpty) {
        observations[key] = event;
      }
      if (action == policy.DetailAction.observe) continue;
      if (event == null || !_isCurrentObservation(event, now)) {
        _history.add(key);
      } else {
        pending.add((key: key, event: event));
      }
    }
    _observations = observations;
    pending.sort((left, right) {
      final a =
          left.event.jmaLpgmBulletin?.freshnessTime ?? left.event.reportTime;
      final b =
          right.event.jmaLpgmBulletin?.freshnessTime ?? right.event.reportTime;
      if (a == null) return b == null ? 0 : -1;
      if (b == null) return 1;
      return a.compareTo(b);
    });
    for (final row in pending) {
      if (!current()) return;
      if (_history.add(row.key)) onReport?.call(row.event);
    }
    // A synchronous onReport callback can dispose the feed.
    if (!_closed) _history.finish();
    if (current()) {
      _digest = digest is String ? digest : null;
      _hasSnapshot = true;
    }
  }

  bool _isCurrentObservation(UnifiedQuakeData event, DateTime Function() now) {
    final bulletin = event.jmaLpgmBulletin;
    if (bulletin == null) return true;
    final stamp = bulletin.freshnessTime;
    if (stamp == null) return false;
    return policy.detailLpgmCurrent(
      now().difference(stamp).inMicroseconds,
      bulletin.isCanceled,
      bulletin.maxLgInt,
    );
  }
}
