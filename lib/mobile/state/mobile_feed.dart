import 'package:flutter/foundation.dart';

import '../../models/eew_event_group.dart';
import '../../models/jma_tsunami_list.dart';
import '../../models/quake_message.dart';
import '../../models/unified_quake_data.dart';
import '../../providers/quake_provider.dart';
import 'mobile_feed_models.dart';

/// Read-only view of the data the phone UI needs. Implemented over
/// [QuakeProvider]'s public API; tests use a fake.
abstract class MobileFeedSource {
  /// Fires when the live list (EEW + info) or EEW history may have changed.
  Listenable get liveChanges;

  /// Fires when the catalog list may have changed.
  Listenable get catalogChanges;
  ValueListenable<List<JmaTsunamiListGroup>> get jmaTsunami;
  ValueListenable<List<JmaTsunamiListGroup>> get internationalTsunami;

  List<UnifiedQuakeData> get liveEvents;
  Map<String, List<QuakeMessage>> get catalogBySource;
  Set<String> get sourceFilter;
  List<EewEventGroup> get eewHistory;
}

class QuakeProviderFeedSource implements MobileFeedSource {
  QuakeProviderFeedSource(this.provider);
  final QuakeProvider provider;

  @override
  Listenable get liveChanges => provider;
  @override
  Listenable get catalogChanges => provider.historyListenable;
  @override
  ValueListenable<List<JmaTsunamiListGroup>> get jmaTsunami =>
      provider.jmaTsunamiListenable;
  @override
  ValueListenable<List<JmaTsunamiListGroup>> get internationalTsunami =>
      provider.internationalTsunamiListenable;
  @override
  List<UnifiedQuakeData> get liveEvents => provider.unifiedEvents;
  @override
  Map<String, List<QuakeMessage>> get catalogBySource =>
      provider.historyBySource;
  @override
  Set<String> get sourceFilter => provider.sourceFilter;
  @override
  List<EewEventGroup> get eewHistory => provider.eewHistory;
}

/// Active alerts only, most severe first. Notifies only when the set of
/// alerts or one of their revisions changes, not on every provider tick.
class ActiveAlertsModel extends ChangeNotifier {
  ActiveAlertsModel(this._source) {
    _listenable = Listenable.merge([
      _source.liveChanges,
      _source.jmaTsunami,
      _source.internationalTsunami,
    ])..addListener(_refresh);
    _items = _compute();
  }

  final MobileFeedSource _source;
  late final Listenable _listenable;
  late List<MobileAlert> _items;

  List<MobileAlert> get items => _items;
  bool get isEmpty => _items.isEmpty;
  AlertLevel? get topLevel => _items.firstOrNull?.level;

  List<MobileAlert> _compute() {
    final alerts = <MobileAlert>[
      for (final event in _source.liveEvents)
        if (event.isEew && !event.isHistory) EewAlert(event),
      for (final group in _source.jmaTsunami.value)
        if (TsunamiAlert.isAlert(group)) TsunamiAlert(group),
      for (final group in _source.internationalTsunami.value)
        if (TsunamiAlert.isAlert(group)) TsunamiAlert(group),
    ];
    // Stable: keeps the provider's order within one level.
    mergeSort<MobileAlert>(
      alerts,
      compare: (a, b) => a.level.index.compareTo(b.level.index),
    );
    return List.unmodifiable(alerts);
  }

  static Object _revision(MobileAlert a) => switch (a) {
    EewAlert(:final event) => event,
    TsunamiAlert(:final group) => group,
  };

  void _refresh() {
    final next = _compute();
    if (_sameAlerts(next, _items)) return;
    _items = next;
    notifyListeners();
  }

  static bool _sameAlerts(List<MobileAlert> a, List<MobileAlert> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(_revision(a[i]), _revision(b[i]))) return false;
    }
    return true;
  }

  @override
  void dispose() {
    _listenable.removeListener(_refresh);
    super.dispose();
  }
}

/// Reports list (catalog, information bulletins, tsunami bulletins, ended
/// EEW), newest first. Independent from [ActiveAlertsModel]: an EEW update
/// does not rebuild the list unless the list itself changed.
class ReportFeedModel extends ChangeNotifier {
  ReportFeedModel(this._source, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now {
    _listenable = Listenable.merge([
      _source.liveChanges,
      _source.catalogChanges,
      _source.jmaTsunami,
      _source.internationalTsunami,
    ])..addListener(_refresh);
    _items = _compute();
    _seen = {for (final r in _items) r.key};
  }

  /// Ended EEWs stay in the reports list this long after they were received.
  static const endedEewWindow = Duration(hours: 24);

  final MobileFeedSource _source;
  final DateTime Function() _clock;
  late final Listenable _listenable;
  late List<MobileReport> _items;
  late Set<String> _seen;

  /// Number of reports that arrived since [markAllSeen]. Drives the tab badge.
  final ValueNotifier<int> unread = ValueNotifier(0);

  List<MobileReport> get items => _items;

  /// Filter buckets that currently have items, in display order.
  List<String> get buckets {
    final present = {for (final r in _items) r.bucket};
    return [
      for (final b in _bucketOrder)
        if (present.remove(b)) b,
      ...present,
    ];
  }

  static const _bucketOrder = [
    'eew',
    'info',
    'tsunami',
    'volcano',
    'cencEqlist',
    'jmaEqlist',
    'cwaEqlist',
    'usgsEqlist',
    'kmaEqlist',
    'emscEqlist',
    'fssnEqlist',
  ];

  void markAllSeen() {
    _seen = {for (final r in _items) r.key};
    unread.value = 0;
  }

  List<MobileReport> _compute() {
    final now = _clock();
    final activeEew = {
      for (final e in _source.liveEvents)
        if (e.isEew && !e.isHistory) '${e.source}:${e.eventId}',
    };
    final reports = <MobileReport>[
      for (final event in _source.liveEvents)
        if (!event.isEew && !event.isEmpty) LiveInfoReport(event),
      for (final entry in _source.catalogBySource.entries)
        for (final message in entry.value) CatalogReport(message, entry.key),
      if (_source.sourceFilter.contains('jmaEqlist'))
        for (final group in _source.jmaTsunami.value)
          if (group.grade != 'stationForecast' && group.grade != 'observation')
            TsunamiReport(group),
      for (final group in _source.internationalTsunami.value)
        TsunamiReport(group),
      for (final group in _source.eewHistory)
        if (group.reports.isNotEmpty &&
            !activeEew.contains('${group.latest.source}:${group.eventId}') &&
            now.difference(group.firstArrivedAt) <= endedEewWindow)
          EndedEewReport(group),
    ];
    // A catalog item can sit in several buckets; keep the first one.
    final seenKeys = <String>{};
    reports.retainWhere((r) => seenKeys.add(r.key));
    // Instants are computed once; the provider can notify many times a second.
    final keyed = [for (final r in reports) (r, r.instant)];
    mergeSort<(MobileReport, DateTime)>(
      keyed,
      compare: (a, b) => b.$2.compareTo(a.$2),
    );
    return List.unmodifiable([for (final (r, _) in keyed) r]);
  }

  void _refresh() {
    final next = _compute();
    if (_sameReports(next, _items)) return;
    _items = next;
    unread.value = next.where((r) => !_seen.contains(r.key)).length;
    notifyListeners();
  }

  static bool _sameReports(List<MobileReport> a, List<MobileReport> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i].revision, b[i].revision)) return false;
    }
    return true;
  }

  @override
  void dispose() {
    _listenable.removeListener(_refresh);
    unread.dispose();
    super.dispose();
  }
}
