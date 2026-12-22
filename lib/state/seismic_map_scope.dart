import 'package:flutter/foundation.dart';

import '../models/unified_quake_data.dart';
import 'active_alerts.dart';
import 'seismic_view_controller.dart';

/// What the shared map shows on the phone (plan step 6). Desktop never sets
/// it, so `seismicMapScope.value == null` means "draw everything as before".
@immutable
class SeismicMapScope {
  const SeismicMapScope({required this.view, this.indices = const {}});

  final SeismicView view;

  /// Stable EEW numbers while two or more EEWs are live (layer A).
  final Map<ActiveAlertKey, int> indices;

  /// ① live: EEW and stations. ② information: the selected earthquake.
  /// ③ tsunami: tsunami layers only.
  bool get showsEew => view == SeismicView.live;
  bool get showsStations => view == SeismicView.live;
  bool get showsInformation => view == SeismicView.information;
  bool get showsTsunami => view == SeismicView.tsunami;

  int? displayIndexOf(UnifiedQuakeData event) =>
      event.isEew ? indices[activeAlertKey(event)] : null;

  /// Live EEWs that are final or cancelled are drawn dimmed (KEVi).
  bool dims(UnifiedQuakeData event) =>
      event.isEew && (event.isFinal || event.isCanceled);

  /// Whether an event of the live unified list belongs on this view's map.
  bool includes(UnifiedQuakeData event) =>
      event.isEew ? showsEew : showsInformation;

  @override
  bool operator ==(Object other) =>
      other is SeismicMapScope &&
      other.view == view &&
      mapEquals(other.indices, indices);

  @override
  int get hashCode => Object.hash(view, Object.hashAllUnordered(indices.entries.map((e) => Object.hash(e.key, e.value))));
}

/// Set by SeismicFeed (phone only); null on desktop.
final seismicMapScope = ValueNotifier<SeismicMapScope?>(null);
