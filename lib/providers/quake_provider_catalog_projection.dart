part of 'quake_provider.dart';

/// Provider-owned catalogue working set. The Native owner still exclusively
/// owns transaction identity, descriptor deltas, ACKs and retry decisions.
class _QuakeCatalogProjection {
  final _snapshots = <String, List<QuakeMessage>>{};
  final _filtered = <String, _FilteredCatalogBucket>{};
  List<List<QuakeMessage>> _lastVisibleBuckets = const [];
  List<QuakeMessage>? _lastOrdered;
  int _publicationSignature = 0;
  int _isolatedEpoch = 0;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _isolatedEpoch++;
    _filtered.clear();
    _snapshots.clear();
    _lastVisibleBuckets = const [];
    _lastOrdered = null;
  }

  static Map<String, double> thresholds(
    Map<String, QuakeSourceType> sources,
    Map<QuakeSourceType, double> filters,
  ) => {
    for (final entry in sources.entries)
      if (filters[entry.value] case final double threshold)
        entry.key: threshold,
  };

  List<QuakeMessage> _snapshot(String key, List<QuakeMessage> rows) {
    final previous = _snapshots[key];
    if (previous != null && previous.length == rows.length) {
      var index = 0;
      while (index < rows.length && identical(previous[index], rows[index])) {
        index++;
      }
      if (index == rows.length) return previous;
    }
    // The manager can mutate its lists in place. Never cache its list identity.
    return _snapshots[key] = List<QuakeMessage>.unmodifiable(rows);
  }

  Future<void> projectIsolated(
    Map<String, List<QuakeMessage>> buckets,
    Set<String> sourceFilter,
    double magnitudeFilter,
    Map<String, double> bucketFilters,
    Future<List<QuakeMessage>> Function(
      Map<String, List<QuakeMessage>> buckets, {
      required Set<String> sourceFilter,
      required double magnitudeFilter,
      required Map<String, double> bucketFilters,
    })
    project,
    void Function(List<QuakeMessage>) publish,
  ) async {
    final epoch = ++_isolatedEpoch;
    try {
      _snapshots.removeWhere((key, _) => !buckets.containsKey(key));
      final rows = await project(
        {
          for (final entry in buckets.entries)
            entry.key: _snapshot(entry.key, entry.value),
        },
        sourceFilter: Set.unmodifiable(sourceFilter),
        magnitudeFilter: magnitudeFilter,
        bucketFilters: bucketFilters,
      );
      if (_disposed || epoch != _isolatedEpoch) return;
      publish(rows);
    } catch (error) {
      if (!_disposed && epoch == _isolatedEpoch) {
        debugPrint('Rust catalog projection failed: $error');
      }
    }
  }

  List<QuakeMessage> projectDart(
    Map<String, List<QuakeMessage>> buckets,
    Set<String> sourceFilter,
    double magnitudeFilter,
    Map<String, double> bucketFilters,
  ) {
    _filtered.removeWhere(
      (key, _) =>
          !buckets.containsKey(key) ||
          !sourceFilter.contains(key) ||
          (bucketFilters[key] ?? 0) < 0,
    );
    _snapshots.removeWhere(
      (key, _) =>
          !buckets.containsKey(key) ||
          !sourceFilter.contains(key) ||
          (bucketFilters[key] ?? 0) < 0,
    );
    final visibleBuckets = <List<QuakeMessage>>[];
    for (final entry in buckets.entries) {
      if (!sourceFilter.contains(entry.key)) continue;
      final threshold = bucketFilters[entry.key];
      if (threshold != null && threshold < 0) continue;
      final snapshot = _snapshot(entry.key, entry.value);
      var cached = _filtered[entry.key];
      if (cached == null ||
          !identical(cached.snapshot, snapshot) ||
          cached.sourceThreshold != threshold ||
          cached.magnitudeFilter != magnitudeFilter) {
        final rows = <QuakeMessage>[
          for (final event in snapshot)
            if (!(threshold != null &&
                    threshold > 0 &&
                    event.magnitude < threshold) &&
                !(magnitudeFilter > 0 && event.magnitude < magnitudeFilter))
              event,
        ];
        cached = _FilteredCatalogBucket(
          snapshot,
          threshold,
          magnitudeFilter,
          rows,
        );
        _filtered[entry.key] = cached;
      }
      visibleBuckets.add(cached.rows);
    }
    final previous = _lastOrdered;
    if (previous != null &&
        visibleBuckets.length == _lastVisibleBuckets.length) {
      var index = 0;
      while (index < visibleBuckets.length &&
          identical(visibleBuckets[index], _lastVisibleBuckets[index])) {
        index++;
      }
      if (index == visibleBuckets.length) return List.of(previous);
    }
    final merged = <QuakeMessage>[for (final rows in visibleBuckets) ...rows];
    // Keep the original traversal, cross-bucket JMA selection and sort:
    // tie behavior must not change when only one bucket has been updated.
    _dedupeJmaHistoryEvents(merged);
    merged.sort((a, b) => _toUtc(b).compareTo(_toUtc(a)));
    if (merged.length > 100) merged.removeRange(100, merged.length);
    _lastVisibleBuckets = visibleBuckets;
    _lastOrdered = List.of(merged);
    return merged;
  }

  bool shouldPublish(List<QuakeMessage> merged) {
    final signature = Object.hash(
      merged.length,
      Object.hashAll(
        merged.map(
          (item) => Object.hash(
            item.eventId,
            item.source,
            item.magnitude,
            item.originTime.millisecondsSinceEpoch,
            item.location,
            item.usgsUpdated,
            item.usgsProductTypes,
            item.reportTime,
            item.reportNumText,
            item.reviewType,
            item.nodalPlane1,
            item.nodalPlane2,
            item.centroidDepth,
            Object.hashAll(item.momentTensor?.toMap().values ?? const []),
            item.cmtMetadata == null
                ? null
                : jsonEncode(item.cmtMetadata!.toMap()),
          ),
        ),
      ),
    );
    if (signature == _publicationSignature) return false;
    _publicationSignature = signature;
    return true;
  }

  void _dedupeJmaHistoryEvents(List<QuakeMessage> items) {
    final seen = <String, int>{};
    var i = 0;
    while (i < items.length) {
      final key = _jmaHistoryDedupeKey(items[i]);
      if (key == null) {
        i++;
        continue;
      }
      final existingIndex = seen[key];
      if (existingIndex == null) {
        seen[key] = i;
        i++;
        continue;
      }
      final preferred = _preferJmaHistoryEvent(items[existingIndex], items[i]);
      items[existingIndex] = preferred;
      items.removeAt(i);
    }
  }

  String? _jmaHistoryDedupeKey(QuakeMessage event) {
    if (!_isJmaHistorySource(event.source)) return null;
    final location = event.location.trim().replaceAll(RegExp(r'\s+'), '');
    if (location.isEmpty) return null;
    final originMinute =
        _toUtc(event).millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;
    final magnitude = (event.magnitude * 10).round();
    final depth = event.depth.round();
    return '$originMinute|$location|$magnitude|$depth';
  }

  bool _isJmaHistorySource(QuakeSourceType source) {
    return source == QuakeSourceType.wolfx ||
        source == QuakeSourceType.jma_fan ||
        source == QuakeSourceType.p2p;
  }

  QuakeMessage _preferJmaHistoryEvent(QuakeMessage a, QuakeMessage b) {
    final aReviewed = _isReviewedJmaHistoryEvent(a);
    final bReviewed = _isReviewedJmaHistoryEvent(b);
    if (aReviewed != bReviewed) return bReviewed ? b : a;
    final aReport = a.reportTime;
    final bReport = b.reportTime;
    if (aReport != null && bReport != null && bReport.isAfter(aReport)) {
      return b;
    }
    return a;
  }

  bool _isReviewedJmaHistoryEvent(QuakeMessage event) {
    final text =
        '${event.infoTypeName ?? ''} ${event.reviewType ?? ''} '
                '${event.reportNumText ?? ''} ${event.tsunamiWarning ?? ''}'
            .toLowerCase();
    return text.contains('reviewed') ||
        text.contains('confirmed') ||
        text.contains('正式') ||
        text.contains('確定') ||
        text.contains('已核实');
  }

  /// 将保存的来源墙上时间转换为 UTC，统一比较不同来源的事件。
  DateTime _toUtc(QuakeMessage event) {
    return QuakeTime.eventInstantUtc(event);
  }
}

class _FilteredCatalogBucket {
  const _FilteredCatalogBucket(
    this.snapshot,
    this.sourceThreshold,
    this.magnitudeFilter,
    this.rows,
  );

  final List<QuakeMessage> snapshot;
  final double? sourceThreshold;
  final double magnitudeFilter;
  final List<QuakeMessage> rows;
}
