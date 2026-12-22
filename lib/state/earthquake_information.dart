import '../core/utils/catalog_event_identity.dart';
import '../models/unified_quake_data.dart';

/// Layers B and C of the architecture plan: which earthquake information
/// changed, and which earthquake the information view shows.
///
/// The list itself (one row per earthquake per source) is the existing
/// `QuakeProvider.historyBySource`, already merged per event by the eqlist
/// manager; it is not re-implemented here. EEWs never enter this layer.

/// Common fragment kinds every information source maps onto (plan 5-3).
/// This first version infers them from existing fields; sources whose
/// inference is unreliable are listed for Codex to emit directly.
enum InformationFragmentKind {
  /// 速報: JMA 震度速報, automatic solutions of other agencies.
  preliminary,

  /// 震源: JMA 震源に関する情報 (including 遠地地震).
  hypocenter,

  /// 震源・震度: JMA 震源・震度情報 / 各地の震度, reviewed reports elsewhere.
  hypocenterAndIntensity,

  /// 顕著な地震の震源要素更新のお知らせ.
  hypocenterUpdate,

  /// 長周期地震動に関する観測情報.
  lpgm,

  /// Cancellation. Never selects or switches.
  cancel,

  /// Not earthquake information for the list (その他の情報, 遠地噴火).
  other,
}

const _jmaInformationSources = {'jmaEqlist', 'p2pJmaEqlist'};

String? _string(Object? value) => value is String ? value : null;

/// Same identifiers the desktop camera policy reads from the payload.
({String? product, String? issueType}) _jmaTelegram(UnifiedQuakeData event) {
  final raw = event.sourcePayload;
  final issue = raw?['issue'];
  final report = raw?['report'];
  return (
    product: _string(
      report is Map
          ? report['product']
          : raw?['product'] ?? raw?['telegram'] ?? raw?['telegramType'],
    ),
    issueType: _string(issue is Map ? issue['type'] : null),
  );
}

bool isForeignInformation(UnifiedQuakeData event) {
  if (!_jmaInformationSources.contains(event.source)) return false;
  final t = _jmaTelegram(event);
  return t.issueType == 'Foreign' || event.titleText == '遠地地震に関する情報';
}

InformationFragmentKind informationFragmentKind(UnifiedQuakeData event) {
  if (event.isCanceled) return InformationFragmentKind.cancel;
  return informationContentKind(event);
}

/// The kind a telegram belongs to, ignoring cancellation: a cancel telegram
/// cancels the fragments of this kind (KEVi, plan 5-1 #3).
InformationFragmentKind informationContentKind(UnifiedQuakeData event) {
  if (event.isJmaLpgm) return InformationFragmentKind.lpgm;
  if (_jmaInformationSources.contains(event.source)) {
    final t = _jmaTelegram(event);
    final title = event.titleText;
    if (const {'遠地噴火に関する情報', 'その他の情報'}.contains(title) ||
        t.issueType == 'Other') {
      return InformationFragmentKind.other;
    }
    if (t.product == 'VXSE51' ||
        t.issueType == 'ScalePrompt' ||
        title == '震度速報') {
      return InformationFragmentKind.preliminary;
    }
    if (t.product == 'VXSE61' || title == '顕著な地震の震源要素更新のお知らせ') {
      return InformationFragmentKind.hypocenterUpdate;
    }
    if (t.product == 'VXSE52' ||
        t.issueType == 'Destination' ||
        t.issueType == 'Foreign' ||
        const {'震源に関する情報', '震源情報', '遠地地震に関する情報'}.contains(title)) {
      return InformationFragmentKind.hypocenter;
    }
    return InformationFragmentKind.hypocenterAndIntensity;
  }
  return event.reviewType == 'automatic'
      ? InformationFragmentKind.preliminary
      : InformationFragmentKind.hypocenterAndIntensity;
}

/// 訂正報 (plan 5-1 #3): Wolfx `report.status == corrected`, P2P
/// `issue.correct` other than None, or a title marked 訂正.
bool isCorrectionInformation(UnifiedQuakeData event) {
  final raw = event.sourcePayload;
  final report = raw?['report'];
  if (report is Map && report['status'] == 'corrected') return true;
  final issue = raw?['issue'];
  final correct = issue is Map ? issue['correct'] : null;
  if (correct is String && correct.isNotEmpty && correct != 'None') {
    return true;
  }
  return event.titleText.contains('訂正');
}

/// One earthquake in the information list: the list bucket and the
/// agency-stable catalog identity used by the eqlist manager.
typedef InformationKey = (String bucket, String id);

String informationBucket(String source) =>
    source == 'p2pJmaEqlist' ? 'jmaEqlist' : source;

InformationKey informationKey(UnifiedQuakeData event) {
  final bucket = informationBucket(event.source);
  return (bucket, catalogEventId(bucket, event.eventId));
}

class InformationUpdate {
  const InformationUpdate({
    required this.key,
    required this.event,
    required this.kind,
    required this.isNew,
  });

  final InformationKey key;
  final UnifiedQuakeData event;
  final InformationFragmentKind kind;

  /// First fragment of this earthquake seen by the tracker.
  final bool isNew;

  /// Fragments that select the earthquake and may switch the view.
  bool get selects =>
      kind != InformationFragmentKind.cancel &&
      kind != InformationFragmentKind.other;
}

/// Detects new and updated earthquake information among the provider's
/// unified events, with the same signature fields as the desktop map's
/// information focus. Volcano information is "other information" (plan 3-1)
/// and is not reported here.
class InformationUpdateTracker {
  Set<String> _signatures = const {};
  final _seenKeys = <InformationKey>{};
  bool _primed = false;

  /// What the first call found: it feeds the event store, never selects.
  List<UnifiedQuakeData> primed = const [];

  static String signature(UnifiedQuakeData event) {
    final time =
        event.reportTime ?? event.originTime ?? event.arrivedAt ?? DateTime(0);
    return [
      event.source,
      event.eventId,
      event.titleText,
      event.reportNumText,
      event.reviewType,
      event.maxIntensity,
      event.isCanceled,
      event.warnArea.hashCode,
      time.millisecondsSinceEpoch,
    ].join(':');
  }

  /// The first call only records what is already there (KEVi's bulk load:
  /// no selection jump, no view switch); later calls report changes, newest
  /// arrival last.
  List<InformationUpdate> update(Iterable<UnifiedQuakeData> unifiedEvents) {
    final current = <String>{};
    final changed = <UnifiedQuakeData>[];
    for (final event in unifiedEvents) {
      if (event.isEew || event.isVolcanoEvent) continue;
      final sig = signature(event);
      current.add(sig);
      if (!_signatures.contains(sig)) changed.add(event);
    }
    _signatures = current;
    if (!_primed) {
      _primed = true;
      _seenKeys.addAll(changed.map(informationKey));
      primed = changed;
      return const [];
    }
    changed.sort((a, b) {
      final ta = a.arrivedAt ?? a.reportTime, tb = b.arrivedAt ?? b.reportTime;
      if (ta == null || tb == null) return 0;
      return ta.compareTo(tb);
    });
    return [
      for (final event in changed)
        InformationUpdate(
          key: informationKey(event),
          event: event,
          kind: informationFragmentKind(event),
          isNew: _seenKeys.add(informationKey(event)),
        ),
    ];
  }
}

/// How the information view got its current selection.
enum SelectionOrigin { latest, update, user }

/// Layer C: the one earthquake the information view (and its map) shows.
/// KEVi's EarthquakeSeries rules:
/// 1. With nothing selected, or after the selection disappears or is
///    cancelled, show the latest earthquake in the list.
/// 2. Any new fragment of any earthquake selects it.
/// 3. A user pick holds until the next fragment arrives.
class SelectedEarthquake {
  InformationKey? _key;
  SelectionOrigin? _origin;

  InformationKey? get key => _key;
  SelectionOrigin? get origin => _origin;

  /// Rule 1. [latest] is the first row of the active list (or null).
  /// [exists] reports whether the current selection is still listed.
  bool ensure({
    required InformationKey? latest,
    required bool Function(InformationKey key) exists,
  }) {
    final key = _key;
    if (key != null && exists(key)) return false;
    _key = latest;
    _origin = latest == null ? null : SelectionOrigin.latest;
    return key != latest;
  }

  /// Rule 2, and rule 1 once every fragment of the selected earthquake is
  /// cancelled ([eventCanceled]). A cancel never selects (KEVi).
  bool apply(
    InformationUpdate update, {
    InformationKey? latest,
    bool eventCanceled = false,
  }) {
    if (update.kind == InformationFragmentKind.cancel) {
      if (update.key != _key || !eventCanceled) return false;
      _key = latest == update.key ? null : latest;
      _origin = _key == null ? null : SelectionOrigin.latest;
      return true;
    }
    if (!update.selects) return false;
    final changed = _key != update.key || _origin != SelectionOrigin.update;
    _key = update.key;
    _origin = SelectionOrigin.update;
    return changed;
  }

  /// Rule 3.
  void select(InformationKey key) {
    _key = key;
    _origin = SelectionOrigin.user;
  }
}

/// EEW source → information sources paired with it (the desktop focus table,
/// `eewInformationFocus`).
const eewInformationPairs = <String, Set<String>>{
  'jmaEew': {'jmaEqlist', 'p2pJmaEqlist'},
  'cwaEew': {'cwaEqlist'},
  'ceaEew': {'cencEqlist'},
  'scEew': {'cencEqlist'},
  'cqEew': {'cencEqlist'},
  'fjEew': {'cencEqlist'},
  'kmaEew': {'kmaEqlist'},
  'sa': {'usgsEqlist'},
};

/// Information sources admitted while an EEW is live (plan 6-5). Until
/// Codex merges the same-earthquake gate (handoff patch 01) only JMA is
/// admitted; the others then follow the gate in the shared Rust policy.
const eewPairedInformationSourcesBeforeGate = {'jmaEqlist', 'p2pJmaEqlist'};

/// Rule 7 of the switcher: information paired with a live EEW.
bool isPairedWithLiveEew(
  InformationUpdate update,
  Iterable<UnifiedQuakeData> liveEews, {
  Set<String> admittedSources = eewPairedInformationSourcesBeforeGate,
}) {
  // Plan 6-5 excludes only 遠地噴火 / その他 (kind `other`, never selects).
  // 遠地地震 is excluded here only as the stand-in for the same-earthquake
  // distance filter until Codex merges handoff patch 01.
  if (!update.selects) return false;
  final source = update.event.source;
  if (!admittedSources.contains(source)) return false;
  if (isForeignInformation(update.event)) return false;
  return liveEews.any(
    (eew) =>
        !eew.isCanceled &&
        (eewInformationPairs[eew.source]?.contains(source) ?? false),
  );
}

/// One telegram of an earthquake (plan 5-1 #2).
class InformationFragment {
  InformationFragment(this.kind, this.event);

  /// Never [InformationFragmentKind.cancel].
  final InformationFragmentKind kind;
  final UnifiedQuakeData event;
  bool canceled = false;
  bool corrected = false;

  bool get isValid => !canceled && !corrected;
}

/// An earthquake assembled from its fragments (KEVi's EarthquakeEvent).
class EarthquakeInformationEvent {
  EarthquakeInformationEvent(this.key);

  final InformationKey key;
  final fragments = <InformationFragment>[];
  final _seen = <String>{};

  Iterable<InformationFragment> get _valid => fragments.where((f) => f.isValid);

  /// The whole earthquake is cancelled only when every fragment is.
  bool get isCanceled =>
      fragments.isNotEmpty && fragments.every((f) => f.canceled);

  /// 速報: an intensity flash without hypocenter-and-intensity details yet.
  bool get isPreliminary {
    final kinds = _valid.map((f) => f.kind).toSet();
    return kinds.contains(InformationFragmentKind.preliminary) &&
        !kinds.contains(InformationFragmentKind.hypocenterAndIntensity);
  }

  /// 遠地: built from 遠地地震に関する情報.
  bool get isForeign => _valid.any((f) => isForeignInformation(f.event));

  /// The KEVi rule from 5-1 #5: an event with a hypocenter but no
  /// intensity fragment is not kept in KEVi's history.
  bool get hasIntensity => _valid.any(
    (f) =>
        f.kind == InformationFragmentKind.preliminary ||
        f.kind == InformationFragmentKind.hypocenterAndIntensity,
  );

  /// Applies one telegram. Returns false for an exact duplicate.
  bool add(UnifiedQuakeData event) {
    final signature =
        '${InformationUpdateTracker.signature(event)}:'
        '${informationFragmentKind(event).name}';
    if (!_seen.add(signature)) return false;
    if (event.isCanceled) {
      final kind = informationContentKind(event);
      for (final f in fragments) {
        if (f.kind == kind) f.canceled = true;
      }
      return true;
    }
    final kind = informationContentKind(event);
    if (isCorrectionInformation(event)) {
      for (final f in fragments.reversed) {
        if (f.kind == kind && f.isValid) {
          f.corrected = true;
          break;
        }
      }
    }
    fragments.add(InformationFragment(kind, event));
    return true;
  }

  /// The event content: each valid fragment applied in order (5-1 #4).
  /// Tsunami bulletins may supply the hypocenter ([tsunamiHypocenter]).
  UnifiedQuakeData? compose({
    ({double lat, double lng, double? magnitude, double? depth, String name})?
    tsunamiHypocenter,
  }) {
    final valid = _valid.toList();
    if (valid.isEmpty) {
      return fragments.isEmpty ? null : fragments.last.event;
    }
    var result = valid.last.event;
    String? maxIntensity;
    String? warnArea;
    UnifiedQuakeData? hypocenter;
    for (final f in valid) {
      switch (f.kind) {
        case InformationFragmentKind.preliminary:
          maxIntensity = f.event.maxIntensity;
          if (f.event.warnArea.isNotEmpty) warnArea = f.event.warnArea;
        case InformationFragmentKind.hypocenter:
        case InformationFragmentKind.hypocenterUpdate:
          hypocenter = f.event;
        case InformationFragmentKind.hypocenterAndIntensity:
          hypocenter = f.event;
          maxIntensity = f.event.maxIntensity;
          if (f.event.warnArea.isNotEmpty) warnArea = f.event.warnArea;
        case InformationFragmentKind.lpgm:
        case InformationFragmentKind.cancel:
        case InformationFragmentKind.other:
          break;
      }
    }
    final h = hypocenter;
    final t = tsunamiHypocenter;
    result = result.copyWith(
      maxIntensity: maxIntensity,
      warnArea: warnArea,
      hypocenter: h?.hypocenter ?? (t?.name.isNotEmpty == true ? t!.name : null),
      magnitude: h?.magnitude ?? t?.magnitude,
      depth: h?.depth ?? t?.depth,
      depthText: h?.depthText,
      lat: h?.lat ?? t?.lat,
      lng: h?.lng ?? t?.lng,
      originTime: h?.originTime,
      isCanceled: isCanceled,
    );
    return result;
  }
}

/// Layer B's event store: every information telegram seen this session,
/// merged per earthquake (KEVi). The list rows stay the existing
/// `historyBySource` (plan 5-3); this store gives the selected earthquake
/// its assembled content and cancel/correction state.
class EarthquakeInformationStore {
  final events = <InformationKey, EarthquakeInformationEvent>{};

  EarthquakeInformationEvent apply(InformationUpdate update) {
    final event = events.putIfAbsent(
      update.key,
      () => EarthquakeInformationEvent(update.key),
    );
    event.add(update.event);
    return event;
  }

  EarthquakeInformationEvent? operator [](InformationKey? key) =>
      key == null ? null : events[key];
}
