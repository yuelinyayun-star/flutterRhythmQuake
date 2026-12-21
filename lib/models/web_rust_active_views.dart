import 'active_event_keys.dart';

/// Browser Worker event metadata, associated only with this runtime session.
final class WebRustActiveView {
  const WebRustActiveView._({
    required this.token,
    required this.key,
    required this.canonical,
    required this.slot,
    required this.source,
    required this.report,
    required this.canceled,
  });

  factory WebRustActiveView._decode(Map row) => WebRustActiveView._(
    token: row['token'] as int,
    key: row['key'] as String,
    canonical: row['canonical'] as String,
    slot: row['slot'] as String,
    source: row['source'] as String,
    report: row['report'] as String,
    canceled: row['canceled'] as bool,
  );

  final int token;
  final String key, canonical, slot, source, report;
  final bool canceled;
}

/// A cache of already-computed active-view records, not an event owner.
/// Construct one for one Worker transport, pass start/stop acknowledgments,
/// and only consume full snapshots for the current generation. No helper in
/// this class compares reports, derives identity, expires, or admits an event.
final class WebRustActiveViews {
  int? _generation;
  int _revision = 0;
  Map<int, WebRustActiveView> _rows = const {};

  int? get generation => _generation;
  int get revision => _revision;
  Map<int, WebRustActiveView> get rows => _rows;

  ActiveEventKeys<T> bindActiveKeys<T extends Object>(Map<int, T> pool) =>
      ActiveEventKeys.bind(
        [for (final token in rows.keys) ?pool[token]],
        pool,
        [for (final row in rows.values) (row.token, row.key)],
      );

  void start(Map response) {
    final generation = response['generation'];
    if (generation is! int || generation <= 0 || _generation != null) {
      throw const FormatException('Invalid active-view generation start');
    }
    _generation = generation;
    _revision = 0;
    _rows = const {};
  }

  /// Returns true only when a new current-generation snapshot was applied.
  bool apply(Map batch) {
    final snapshot = batch['webActiveViews'];
    if (snapshot == null || _generation == null) return false;
    if (snapshot is! Map || snapshot['schema'] != 1) {
      throw const FormatException('Unknown Rust active-view schema');
    }
    if (snapshot['generation'] != _generation) return false;
    final revision = snapshot['revision'] as int;
    if (revision <= _revision) return false;
    final next = <int, WebRustActiveView>{};
    final active = (batch['active'] as List).cast<int>();
    final rows = snapshot['rows'] as List;
    if (active.length != rows.length) {
      throw const FormatException('Incomplete Rust active views');
    }
    for (var index = 0; index < rows.length; index++) {
      final row = WebRustActiveView._decode(rows[index] as Map);
      if (row.token != active[index] || next.containsKey(row.token)) {
        throw const FormatException('Rust active-view token mismatch');
      }
      next[row.token] = row;
    }
    _rows = Map.unmodifiable(next);
    _revision = revision;
    return true;
  }

  bool stop(Map response) {
    if (_generation == null || response['generation'] != _generation) {
      return false;
    }
    _generation = null;
    _revision = 0;
    _rows = const {};
    return true;
  }
}
