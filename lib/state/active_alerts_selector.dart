import '../models/unified_quake_data.dart';
import '../services/native_mobile_eew_popup.dart';
import 'active_alerts.dart';

/// Same priority row the floating EEW card sends to the Rust selector
/// (`rq_mobile_eew_popup_select`): regional source, agency warning, local
/// grade, S-wave seconds, arrival. Negative values mark missing estimates.
List<int> activeAlertPriorityRow(
  UnifiedQuakeData event, {
  required double? localIntensity,
  required int? sCountdown,
}) => [
  event.source == 'globalQuakeEew' ? 0 : 1,
  event.isWarn ? 1 : 0,
  localIntensity?.round() ?? -1,
  localIntensity == null ? -1 : sCountdown ?? -1,
  event.arrivedAt?.microsecondsSinceEpoch ?? -1,
];

/// The production selector: the floating card's Rust rule where the station
/// core is available, the portable fallback elsewhere (iOS, web).
ActiveAlertSelector nativeActiveAlertSelector({
  required double? Function(UnifiedQuakeData event) localIntensity,
  required int? Function(UnifiedQuakeData event) sCountdown,
}) {
  if (!NativeMobileEewPopup.supported) return fallbackActiveAlertSelector;
  List<int> row(UnifiedQuakeData event) => activeAlertPriorityRow(
    event,
    localIntensity: localIntensity(event),
    sCountdown: sCountdown(event),
  );
  return (incoming, current) => NativeMobileEewPopup.select([
    for (final event in incoming) ...row(event),
    if (current != null) ...row(current),
  ], hasCurrent: current != null);
}
