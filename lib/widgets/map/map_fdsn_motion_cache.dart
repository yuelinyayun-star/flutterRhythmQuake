import '../../services/sources/fdsn_motion_service.dart';

/// Bounded, TTL-evicting cache for recent FDSN SeedLink station motion samples
/// and UI throttle timestamps owned by a single `QuakeMapView` state instance.
///
/// Prevents unbounded memory growth across long sessions or changing station
/// rosters while preserving latest-sample lookup and 10-second UI throttling.
class MapFdsnMotionCache {
  MapFdsnMotionCache({
    this.ttl = const Duration(minutes: 10),
    this.maxEntries = 2048,
  }) : assert(maxEntries > 0);

  final Duration ttl;
  final int maxEntries;

  final Map<String, FdsnMotionSample> _latestSamples =
      <String, FdsnMotionSample>{};
  final Map<String, DateTime> _receivedAt = <String, DateTime>{};
  final Map<String, DateTime> _lastUiUpdateAt = <String, DateTime>{};

  int _evictedCount = 0;

  bool get isEmpty => _latestSamples.isEmpty;
  int get length => _latestSamples.length;
  int get evictedCount => _evictedCount;

  FdsnMotionSample? latestSample(String key) => _latestSamples[key];
  DateTime? receivedAt(String key) => _receivedAt[key];
  DateTime? lastUiUpdateAt(String key) => _lastUiUpdateAt[key];

  void recordSample(String key, FdsnMotionSample sample, DateTime now) {
    // Re-insert so LinkedHashMap iteration order stays oldest -> newest.
    _latestSamples.remove(key);
    _receivedAt.remove(key);
    _latestSamples[key] = sample;
    _receivedAt[key] = now;

    if (_latestSamples.length > maxEntries) {
      pruneExpired(now);
      while (_latestSamples.length > maxEntries) {
        final oldestKey = _receivedAt.keys.first;
        _removeKey(oldestKey);
        _evictedCount++;
      }
    }
  }

  void markUiUpdated(String key, DateTime now) {
    if (_latestSamples.containsKey(key)) {
      _lastUiUpdateAt[key] = now;
    }
  }

  /// Removes all cached entries whose `receivedAt` is older than [ttl]
  /// relative to [now]. Returns the number of evicted entries.
  int pruneExpired(DateTime now) {
    if (_receivedAt.isEmpty) return 0;
    final cutoff = now.subtract(ttl);
    final expiredKeys = <String>[];
    for (final entry in _receivedAt.entries) {
      if (entry.value.isBefore(cutoff)) {
        expiredKeys.add(entry.key);
      } else {
        // Keys are ordered oldest -> newest by receivedAt.
        break;
      }
    }
    for (final key in expiredKeys) {
      _removeKey(key);
    }
    _evictedCount += expiredKeys.length;
    return expiredKeys.length;
  }

  /// Removes all entries belonging to a disabled FDSN [source] prefix.
  int removeSource(String source) {
    final prefix = '$source:';
    final keys = _latestSamples.keys
        .where((key) => key.startsWith(prefix))
        .toList(growable: false);
    for (final key in keys) {
      _removeKey(key);
    }
    return keys.length;
  }

  void clear() {
    _latestSamples.clear();
    _receivedAt.clear();
    _lastUiUpdateAt.clear();
  }

  void _removeKey(String key) {
    _latestSamples.remove(key);
    _receivedAt.remove(key);
    _lastUiUpdateAt.remove(key);
  }
}