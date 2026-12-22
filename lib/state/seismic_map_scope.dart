import 'package:flutter/foundation.dart';

import '../models/unified_quake_data.dart';
import 'active_alerts.dart';
import 'earthquake_information.dart';
import 'seismic_view_controller.dart';

/// What the shared map shows on the phone (plan step 6). Desktop never sets
/// it, so `seismicMapScope.value == null` means "draw everything as before".
@immutable
class SeismicMapScope {
  const SeismicMapScope({
    required this.view,
    this.indices = const {},
    this.selectedInformation,
    this.dimmed = const {},
  });

  final SeismicView view;

  /// Stable EEW numbers while two or more EEWs are live (layer A).
  final Map<ActiveAlertKey, int> indices;

  /// ②: the selected earthquake (layer C); other information is not drawn.
  final InformationKey? selectedInformation;

  /// ① live: EEW and stations. ② information: the selected earthquake.
  /// ③ tsunami: tsunami layers only.
  bool get showsEew => view == SeismicView.live;
  bool get showsStations => view == SeismicView.live;
  bool get showsInformation => view == SeismicView.information;
  bool get showsTsunami => view == SeismicView.tsunami;

  int? displayIndexOf(UnifiedQuakeData event) =>
      event.isEew ? indices[activeAlertKey(event)] : null;

  /// A final (or cancelled) EEW is dimmed while other EEWs continue
  /// (KEVi, plan 2-3); a lone final EEW is drawn normally. The feed puts
  /// the numbers of dimmed EEWs in [dimmed].
  bool dims(UnifiedQuakeData event) =>
      event.isEew && dimmed.contains(activeAlertKey(event));

  final Set<ActiveAlertKey> dimmed;

  /// Whether an event of the live unified list belongs on this view's map.
  bool includes(UnifiedQuakeData event) => event.isEew
      ? showsEew
      : showsInformation && informationKey(event) == selectedInformation;

  @override
  bool operator ==(Object other) =>
      other is SeismicMapScope &&
      other.view == view &&
      other.selectedInformation == selectedInformation &&
      setEquals(other.dimmed, dimmed) &&
      mapEquals(other.indices, indices);

  @override
  int get hashCode => Object.hash(
    view,
    selectedInformation,
    Object.hashAllUnordered(dimmed),
    Object.hashAllUnordered(
      indices.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );
}

/// Set by SeismicFeed (phone only); null on desktop.
final seismicMapScope = ValueNotifier<SeismicMapScope?>(null);

/// Final or cancelled EEWs while another EEW continues (plan 2-3, KEVi).
Set<ActiveAlertKey> dimmedAlertKeys(Iterable<ActiveAlert> alerts) {
  bool ended(ActiveAlert a) => a.event.isFinal || a.event.isCanceled;
  if (!alerts.any((a) => !ended(a))) return const {};
  return {for (final a in alerts) if (ended(a)) a.key};
}
