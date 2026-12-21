import '../core/utils/eew_event_identity.dart';
import '../models/unified_quake_data.dart';

/// One live EEW per reporting agency event. Transport duplicates from the
/// same agency share a key, exactly as the floating card host keys them.
typedef ActiveAlertKey = (String source, String eventId);

ActiveAlertKey activeAlertKey(UnifiedQuakeData event) =>
    (event.source, canonicalEewEventId(event));

class ActiveAlert {
  const ActiveAlert({
    required this.key,
    required this.event,
    required this.displayIndex,
    required this.isPrimary,
  });

  final ActiveAlertKey key;
  final UnifiedQuakeData event;

  /// Stable number shown on the card and the map label while two or more
  /// EEWs are live; null when only one is live (EQMonitor's assigner).
  final int? displayIndex;
  final bool isPrimary;
}

/// Read-only result of one [ActiveAlertsTracker.update].
class ActiveAlertsSnapshot {
  const ActiveAlertsSnapshot(this.alerts);

  static const empty = ActiveAlertsSnapshot([]);

  /// Primary first, then the others in order of occurrence.
  final List<ActiveAlert> alerts;

  bool get isEmpty => alerts.isEmpty;
  ActiveAlert? get primary => alerts.isEmpty ? null : alerts.first;
  List<ActiveAlert> get others =>
      alerts.length <= 1 ? const [] : alerts.sublist(1);
}

/// Picks which of [incoming] should become primary. With [current] (the
/// primary still shown), returns an index only when an incoming alert may
/// replace it; returns -1 to keep [current]. Production uses the Rust rule
/// behind the floating card (`rq_mobile_eew_popup_select`).
typedef ActiveAlertSelector = int Function(
  List<UnifiedQuakeData> incoming,
  UnifiedQuakeData? current,
);

/// Portable fallback for platforms without the station core: warning first,
/// then the most recent arrival. Never replaces a shown primary unless the
/// candidate is a warning and the current one is not.
int fallbackActiveAlertSelector(
  List<UnifiedQuakeData> incoming,
  UnifiedQuakeData? current,
) {
  var best = -1;
  for (var i = 0; i < incoming.length; i++) {
    final event = incoming[i];
    if (current != null && !(event.isWarn && !current.isWarn)) continue;
    if (best < 0) {
      best = i;
      continue;
    }
    final chosen = incoming[best];
    if (event.isWarn != chosen.isWarn) {
      if (event.isWarn) best = i;
      continue;
    }
    final a = event.arrivedAt, b = chosen.arrivedAt;
    if (a != null && (b == null || a.isAfter(b))) best = i;
  }
  return best;
}

/// Layer A of the architecture plan: the live EEW set, separated from
/// earthquake information. Pure state; the owner feeds it the provider's
/// unified events whenever they change.
///
/// - Expiry is not decided here: the provider already removes expired EEWs
///   (Rust `unified_event_policy`), so whatever is passed in is alive.
/// - The primary alert is sticky: it changes only when a new or updated alert
///   may replace it under [select], or when it disappears.
/// - Display indices are stable while two or more alerts are live.
class ActiveAlertsTracker {
  ActiveAlertsTracker({this.select = fallbackActiveAlertSelector});

  final ActiveAlertSelector select;

  Map<ActiveAlertKey, UnifiedQuakeData> _events = const {};
  Map<ActiveAlertKey, int> _indices = const {};
  ActiveAlertKey? _primary;
  ActiveAlertsSnapshot _snapshot = ActiveAlertsSnapshot.empty;

  ActiveAlertsSnapshot get snapshot => _snapshot;

  /// Keys that appeared for the first time in the last [update].
  Set<ActiveAlertKey> get lastNewKeys => _lastNew;
  Set<ActiveAlertKey> _lastNew = const {};

  /// Keys whose event was replaced (a later report) in the last [update].
  Set<ActiveAlertKey> get lastUpdatedKeys => _lastUpdated;
  Set<ActiveAlertKey> _lastUpdated = const {};

  ActiveAlertsSnapshot update(Iterable<UnifiedQuakeData> unifiedEvents) {
    final next = <ActiveAlertKey, UnifiedQuakeData>{};
    for (final event in unifiedEvents) {
      if (!event.isEew || event.isHistory || event.isSnapshot) continue;
      next.putIfAbsent(activeAlertKey(event), () => event);
    }
    final previous = _events;
    _events = next;
    _lastNew = {
      for (final key in next.keys)
        if (!previous.containsKey(key)) key,
    };
    _lastUpdated = {
      for (final entry in next.entries)
        if (previous.containsKey(entry.key) &&
            !identical(previous[entry.key], entry.value))
          entry.key,
    };
    _indices = _assignIndices(next);
    _primary = _choosePrimary(next);
    _snapshot = _buildSnapshot(next);
    return _snapshot;
  }

  /// Cancelled reports stay visible (with their own expiry) but only lead
  /// when nothing else is live.
  ActiveAlertKey? _choosePrimary(Map<ActiveAlertKey, UnifiedQuakeData> next) {
    if (next.isEmpty) return null;
    final eligible = [
      for (final entry in next.entries)
        if (!entry.value.isCanceled) entry,
    ];
    final pool = eligible.isEmpty ? next.entries.toList() : eligible;
    final current = _primary == null ? null : next[_primary];
    if (current != null && !current.isCanceled) {
      final changed = [
        for (final entry in pool)
          if (entry.key != _primary &&
              (_lastNew.contains(entry.key) ||
                  _lastUpdated.contains(entry.key)))
            entry,
      ];
      if (changed.isEmpty) return _primary;
      final index = select([for (final e in changed) e.value], current);
      return index >= 0 && index < changed.length
          ? changed[index].key
          : _primary;
    }
    if (pool.length == 1) return pool.single.key;
    final index = select([for (final e in pool) e.value], null);
    return index >= 0 && index < pool.length ? pool[index].key : pool.first.key;
  }

  Map<ActiveAlertKey, int> _assignIndices(
    Map<ActiveAlertKey, UnifiedQuakeData> next,
  ) {
    if (next.length < 2) return const {};
    final kept = {
      for (final entry in _indices.entries)
        if (next.containsKey(entry.key)) entry.key: entry.value,
    };
    final newcomers = [
      for (final key in next.keys)
        if (!kept.containsKey(key)) key,
    ]..sort((a, b) => _compareOccurrence(next[a]!, next[b]!, a, b));
    var nextIndex = kept.values.fold(0, (m, v) => v > m ? v : m) + 1;
    return {...kept, for (final key in newcomers) key: nextIndex++};
  }

  static int _compareOccurrence(
    UnifiedQuakeData a,
    UnifiedQuakeData b,
    ActiveAlertKey ka,
    ActiveAlertKey kb,
  ) {
    final ta = a.originTime ?? a.arrivedAt;
    final tb = b.originTime ?? b.arrivedAt;
    if (ta != null && tb != null && ta != tb) return ta.compareTo(tb);
    if (ta == null && tb != null) return 1;
    if (ta != null && tb == null) return -1;
    final source = ka.$1.compareTo(kb.$1);
    return source != 0 ? source : ka.$2.compareTo(kb.$2);
  }

  ActiveAlertsSnapshot _buildSnapshot(
    Map<ActiveAlertKey, UnifiedQuakeData> next,
  ) {
    if (next.isEmpty) return ActiveAlertsSnapshot.empty;
    final others =
        [
          for (final key in next.keys)
            if (key != _primary) key,
        ]..sort((a, b) {
          final ia = _indices[a], ib = _indices[b];
          if (ia != null && ib != null) return ia.compareTo(ib);
          return _compareOccurrence(next[a]!, next[b]!, a, b);
        });
    ActiveAlert alert(ActiveAlertKey key) => ActiveAlert(
      key: key,
      event: next[key]!,
      displayIndex: _indices[key],
      isPrimary: key == _primary,
    );
    return ActiveAlertsSnapshot([
      if (_primary != null) alert(_primary!),
      for (final key in others) alert(key),
    ]);
  }
}
