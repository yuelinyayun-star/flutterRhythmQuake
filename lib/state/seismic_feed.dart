import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/source_estimation/source_estimation_models.dart';
import '../core/utils/catalog_event_identity.dart';
import '../models/quake_message.dart';
import '../models/tsunami_message.dart';
import '../models/unified_quake_data.dart';
import '../providers/map_state_provider.dart';
import '../providers/quake_provider.dart';
import 'active_alerts.dart';
import 'earthquake_information.dart';
import 'other_information.dart';
import 'seismic_map_scope.dart';
import 'seismic_view_settings_store.dart';
import 'station_shake_detections.dart';
import 'seismic_view_controller.dart';
import 'shake_detection_state.dart';
import 'tsunami_state.dart';

/// NIED's detection grade (`SeismicActiveEvent.maxShindo`, -1 = not yet
/// graded) on KEVi's level scale. Medium, KEVi's default switch threshold,
/// starts at JMA intensity 1.
ShakeLevel shakeLevelForShindo(int maxShindo) => switch (maxShindo) {
  < 0 => ShakeLevel.weaker,
  0 => ShakeLevel.weak,
  1 || 2 => ShakeLevel.medium,
  3 || 4 => ShakeLevel.strong,
  _ => ShakeLevel.stronger,
};

/// The seismic section's live state (layers A to E) fed from the existing
/// providers. It only reads QuakeProvider and the station tracker, and only
/// writes the map's history selection while the information view is shown.
/// Desktop does not create it.
class SeismicFeed extends ChangeNotifier {
  SeismicFeed({
    required this._quake,
    required this._map,
    required this._shake,
    required this.localIntensity,
    this.otherInformation,
    ActiveAlertSelector? selector,
    DateTime Function()? clock,
    this.shakeThreshold = ShakeLevel.medium,
  }) : _clock = clock ?? DateTime.now,
       _alerts = ActiveAlertsTracker(
         select: selector ?? fallbackActiveAlertSelector,
       ),
       controller = SeismicViewController(clock: clock) {
    _quake.addListener(_onQuake);
    _quake.jmaTsunamiListenable.addListener(_onTsunami);
    _quake.internationalTsunamiListenable.addListener(_onTsunami);
    _quake.historyListenable.addListener(_onHistory);
    _map.addListener(_onMap);
    _shake.addListener(_onShake);
    stationShakeDetections.addListener(_onShake);
    SeismicViewSettingsStore.notifier.addListener(_onSettings);
    _onSettings();
    unawaited(SeismicViewSettingsStore.load());
    otherInformation?.addListener(_onOther);
    _seenOther.addAll(otherInformation?.value.map((i) => i.signature) ?? []);
    _syncAlerts();
    _information.update(_quake.unifiedEvents);
    for (final event in _information.primed) {
      _store.apply(
        InformationUpdate(
          key: informationKey(event),
          event: event,
          kind: informationFragmentKind(event),
          isNew: false,
        ),
      );
    }
    _syncTsunami(notify: false);
    _syncShake(notify: false);
    controller.start(_world);
    _lastView = controller.view;
    _syncSelection();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _publishMapScope();
  }

  /// Every listener notification also refreshes what the map draws.
  @override
  void notifyListeners() {
    _publishMapScope();
    super.notifyListeners();
  }

  void _publishMapScope() {
    seismicMapScope.value = SeismicMapScope(
      view: controller.view,
      indices: {
        for (final a in _alerts.snapshot.alerts)
          if (a.displayIndex != null) a.key: a.displayIndex!,
      },
      selectedInformation: _selected.key,
      dimmed: dimmedAlertKeys(_alerts.snapshot.alerts),
    );
  }

  final QuakeProvider _quake;
  final MapStateProvider _map;
  final ValueListenable<SeismicActiveEvent?> _shake;
  final DateTime Function() _clock;
  final double? Function(UnifiedQuakeData event) localIntensity;
  final ShakeLevel shakeThreshold;

  /// Megaquake / volcano bulletins (rule 17: badge on the information view).
  final ValueListenable<List<OtherInformationItem>>? otherInformation;
  final SeismicViewController controller;

  final ActiveAlertsTracker _alerts;
  final _information = InformationUpdateTracker();
  final _selected = SelectedEarthquake();
  final _store = EarthquakeInformationStore();
  final _tsunami = TsunamiTracker();
  final _shakeTracker = ShakeDetectionTracker();
  final _seenOther = <String>{};
  Map<ActiveAlertKey, UnifiedQuakeData> _previousAlerts = const {};
  int? _revision;
  Timer? _timer;
  SeismicView? _lastView;
  QuakeMessage? _appliedSelection;
  bool _disposed = false;

  ActiveAlertsSnapshot get alerts => _alerts.snapshot;
  SeismicView get view => controller.view;
  Set<SeismicView> get badges => controller.badges;
  bool get tsunamiAvailable => controller.tsunamiAvailable;
  bool get tsunamiActive => _tsunami.isActive;
  TsunamiGrade get tsunamiGrade => _tsunami.highestGrade;
  bool get tsunamiWarningProminent => controller.tsunamiWarningProminent;
  Iterable<TsunamiMessage> get tsunamiInForce => _tsunami.inForce;
  InformationKey? get selectedInformation => _selected.key;

  /// The in-force tsunami bulletin of the selected earthquake: JMA by event
  /// id, other agencies by origin time (within 2 minutes).
  TsunamiMessage? get selectedTsunami {
    final key = _selected.key;
    if (key == null) return null;
    final info = _store[key]?.compose() ?? _quake.historyInfoDisplayEvent;
    for (final t in _tsunami.inForce) {
      if (key.$1 == 'jmaEqlist' &&
          t.eventId.isNotEmpty &&
          catalogEventId('jmaEqlist', t.eventId) == key.$2) {
        return t;
      }
      final a = info?.originTime, b = DateTime.tryParse(t.originTime);
      if (a != null && b != null && a.difference(b).inSeconds.abs() <= 120) {
        return t;
      }
    }
    return null;
  }

  /// Layer C: the selected earthquake (plan 5-1 #4). The card is the
  /// existing merged information card of that earthquake (multi-API merge
  /// unchanged); the fragment store adds what that card cannot know:
  /// cancellation of a fragment kind or of the whole earthquake, and a
  /// hypocenter from a tsunami bulletin. Never an EEW.
  UnifiedQuakeData? get selectedInformationEvent {
    final key = _selected.key;
    if (key == null) return null;
    final stored = _store[key];
    final t = selectedTsunami;
    final tsunamiHypocenter =
        t == null || t.epicenterLat == null || t.epicenterLng == null
        ? null
        : (
            lat: t.epicenterLat!,
            lng: t.epicenterLng!,
            magnitude: t.magnitude,
            depth: t.depth,
            name: t.epicenterName,
          );
    final card = _quake.selectedInformationMapEvent;
    final base = card != null && !card.isEew && informationKey(card) == key
        ? card
        : null;
    if (base == null) {
      // Ids of the live card and the list row can differ in form; the map
      // selection the feed wrote is still this earthquake.
      return stored?.compose(tsunamiHypocenter: tsunamiHypocenter) ??
          (card != null && !card.isEew ? card : null);
    }
    if (stored != null && stored.fragments.any((f) => !f.isValid)) {
      // A cancelled or corrected fragment: the merged card may still carry
      // its content, so the fragments decide.
      return stored.compose(tsunamiHypocenter: tsunamiHypocenter) ?? base;
    }
    if ((base.lat == null || base.lng == null) && tsunamiHypocenter != null) {
      return base.copyWith(
        lat: tsunamiHypocenter.lat,
        lng: tsunamiHypocenter.lng,
        magnitude: tsunamiHypocenter.magnitude,
        depth: tsunamiHypocenter.depth,
        hypocenter: tsunamiHypocenter.name.isEmpty
            ? null
            : tsunamiHypocenter.name,
      );
    }
    return base;
  }

  /// Whether the selected earthquake is cancelled in full.
  bool get selectedInformationCanceled =>
      _store[_selected.key]?.isCanceled ?? false;

  SeismicWorld get _world => SeismicWorld(
    alertsLive: _alerts.snapshot.alerts.any((a) => !a.event.isCanceled),
    shakeActive: _shakeTracker.isActive,
    tsunamiActive: _tsunami.isActive,
    tsunamiWarningLevel:
        _tsunami.highestGrade.index >= TsunamiGrade.warning.index,
  );

  /// A tap on the view switcher.
  void selectView(SeismicView view) {
    if (controller.select(view)) _afterViewChange();
    notifyListeners();
  }

  void _afterViewChange() {
    if (_lastView == controller.view) return;
    final left = _lastView;
    _lastView = controller.view;
    if (left == SeismicView.information) {
      // Leaving the information view clears only a selection the feed made.
      final applied = _appliedSelection;
      if (applied != null) {
        // Map writes run after the current notification, never inside it.
        scheduleMicrotask(() {
          if (identical(_map.selectedHistoryEvent, applied)) {
            _map.clearSelectedHistoryEvent();
          }
        });
      }
      _appliedSelection = null;
    }
    _syncSelection();
  }

  void _onQuake() {
    if (_revision == _quake.unifiedMapRevision) return;
    _revision = _quake.unifiedMapRevision;
    var changed = _syncAlerts();
    final world = _world;
    final live = [
      for (final a in _alerts.snapshot.alerts)
        if (!a.event.isCanceled) a.event,
    ];
    for (final update in _information.update(_quake.unifiedEvents)) {
      final latest = _latestKey();
      final before = _store[update.key]?.compose()?.maxIntensity;
      final event = _store.apply(update);
      final after = event.compose()?.maxIntensity;
      // Every new fragment selects its earthquake (KEVi); a cancel only
      // moves the selection once the whole earthquake is cancelled.
      if (_selected.apply(
        update,
        latest: latest,
        eventCanceled: event.isCanceled,
      )) {
        changed = true;
      }
      if (update.selects) {
        controller.onInformation(
          pairedWithLiveEew: isPairedWithLiveEew(update, live),
          world: world,
          triggerAllowed: controller.settings.information.allows(
            update,
            before: before,
            after: after,
          ),
        );
        changed = true;
      } else if (update.kind == InformationFragmentKind.cancel) {
        changed = true;
      }
    }
    controller.tick(world);
    _afterViewChange();
    if (_syncSelection()) changed = true;
    if (changed) notifyListeners();
  }

  bool _syncAlerts() {
    final before = _alerts.snapshot;
    final snapshot = _alerts.update(_quake.unifiedEvents);
    final next = {for (final a in snapshot.alerts) a.key: a.event};
    var upgrade = false;
    for (final key in _alerts.lastUpdatedKeys) {
      final old = _previousAlerts[key], now = next[key];
      if (old == null || now == null || now.isCanceled) continue;
      if (!old.isWarn && now.isWarn) upgrade = true;
      final a = localIntensity(old)?.round(), b = localIntensity(now)?.round();
      if (b != null && (a == null || b > a)) upgrade = true;
    }
    final hasNew = _alerts.lastNewKeys.any((k) => !next[k]!.isCanceled);
    _previousAlerts = next;
    if (controller.onAlerts(hasNew: hasNew, hasUpgrade: upgrade)) {
      _afterViewChange();
    }
    return hasNew || upgrade || !identical(before, snapshot);
  }

  void _onSettings() {
    final stored = SeismicViewSettingsStore.notifier.value;
    controller.settings = stored.copyWith();
  }

  void _onOther() {
    var fresh = false;
    for (final item in otherInformation!.value) {
      if (_seenOther.add(item.signature) && !item.canceled) fresh = true;
    }
    if (!fresh) return;
    controller.onOtherInformation();
    notifyListeners();
  }

  void _onTsunami() {
    if (_syncTsunami(notify: true)) _afterViewChange();
  }

  bool _syncTsunami({required bool notify}) {
    final changes = _tsunami.update([
      _quake.jmaTsunami,
      _quake.nmefcTsunami,
      _quake.ptwcTsunami,
      _quake.ntwcTsunami,
      _quake.incoisTsunami,
      ..._quake.additionalTsunamis,
    ], _clock());
    if (changes.isEmpty) return false;
    final switched = controller.onTsunami(changes, _world);
    if (notify) notifyListeners();
    return switched;
  }

  void _onShake() => _syncShake(notify: true);

  void _syncShake({required bool notify}) {
    final event = _shake.value;
    final changes = _shakeTracker.update([
      if (event != null && !event.isClosed)
        ShakeDetection(
          id: '${event.sourceId}:${event.eventId}',
          level: shakeLevelForShindo(event.maxShindo),
          regions: event.stationRecords.length,
        ),
      // Other networks report detection without a grade: a detection is at
      // least KEVi's medium level; more detecting points widen the region.
      for (final entry in stationShakeDetections.value.entries)
        ShakeDetection(
          id: 'network:${entry.key}',
          level: ShakeLevel.medium,
          regions: entry.value,
        ),
    ]);
    if (!notify) return;
    final switches = changes.any((c) => c.switchesView(shakeThreshold));
    if (controller.onShake(switches: switches, world: _world)) {
      _afterViewChange();
    }
    controller.tick(_world);
    _afterViewChange();
    notifyListeners();
  }

  void _tick() {
    final before = (controller.view, controller.tsunamiAvailable);
    _syncTsunami(notify: false);
    controller.tick(_world);
    _afterViewChange();
    if (before != (controller.view, controller.tsunamiAvailable)) {
      notifyListeners();
    }
  }

  void _onHistory() {
    if (_syncSelection()) notifyListeners();
  }

  /// The user tapped a row in the list: rule 3 of [SelectedEarthquake].
  void _onMap() {
    final picked = _map.selectedHistoryEvent;
    if (picked == null || identical(picked, _appliedSelection)) return;
    final key = _keyOf(picked);
    if (key == null) return;
    _appliedSelection = picked;
    _selected.select(key);
  }

  // History buckets of EqlistManager hold one merged row per earthquake.
  Iterable<(String, QuakeMessage)> get _rows sync* {
    for (final entry in _quake.historyBySource.entries) {
      for (final row in entry.value) {
        yield (entry.key, row);
      }
    }
  }

  InformationKey? _keyOf(QuakeMessage message) {
    for (final (bucket, row) in _rows) {
      if (identical(row, message)) {
        return (bucket, catalogEventId(bucket, row.eventId));
      }
    }
    return null;
  }

  QuakeMessage? _rowFor(InformationKey key) {
    for (final row in _quake.historyBySource[key.$1] ?? const []) {
      if (catalogEventId(key.$1, row.eventId) == key.$2) return row;
    }
    return null;
  }

  InformationKey? _latestKey() {
    final first = _quake.historyList.firstOrNull;
    return first == null ? null : _keyOf(first);
  }

  /// Only the information view drives the map's history selection.
  bool _syncSelection() {
    final changed = _selected.ensure(
      latest: _latestKey(),
      exists: (key) => _rowFor(key) != null,
    );
    if (controller.view != SeismicView.information) return changed;
    final key = _selected.key;
    final row = key == null ? null : _rowFor(key);
    if (row == null || identical(row, _appliedSelection)) return changed;
    _appliedSelection = row;
    scheduleMicrotask(() {
      if (_disposed || controller.view != SeismicView.information) return;
      _map.selectHistoryEvent(row);
      _map.resumeAutoZoom();
    });
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    seismicMapScope.value = null;
    _timer?.cancel();
    _quake.removeListener(_onQuake);
    _quake.jmaTsunamiListenable.removeListener(_onTsunami);
    _quake.internationalTsunamiListenable.removeListener(_onTsunami);
    _quake.historyListenable.removeListener(_onHistory);
    _map.removeListener(_onMap);
    _shake.removeListener(_onShake);
    stationShakeDetections.removeListener(_onShake);
    SeismicViewSettingsStore.notifier.removeListener(_onSettings);
    otherInformation?.removeListener(_onOther);
    super.dispose();
  }
}
