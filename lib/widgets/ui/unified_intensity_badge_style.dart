import 'dart:ui';

import '../../core/cwa_intensity_prediction.dart';
import '../../core/intensity_class.dart';
import '../../models/unified_event_presentation.dart';
import '../../models/unified_quake_data.dart';
import '../map/ka_shindo_marker_style.dart';

({String label, String value}) unifiedIntensityBadgeText(
  UnifiedQuakeData event,
  UnifiedEventPresentation presentation,
) {
  final cwa = cwaEewBadgeIntensity(event);
  if (cwa != null) {
    return (
      label: cwa.estimated ? '预估震度' : presentation.intensityLabel,
      value: CwaIntensityPrediction.labels[cwa.rank],
    );
  }
  final estimated = estimatedNewApiEewBadgeIntensity(event);
  final forced = forcedInfoIntensityValue(event);
  final reportedZero =
      event.isEew &&
      !event.useShindo &&
      const {'Jian Project', 'WHEWS'}.contains(event.apiTypeLabel) &&
      double.tryParse(event.maxIntensity) == 0;
  return (
    label: estimated != null || forced != null
        ? '预估烈度'
        : presentation.intensityLabel,
    value: estimated == null && forced == null
        ? (reportedZero ? '0' : presentation.intensityValue)
        : estimated == 0
        ? '0'
        : unifiedRomanIntensityLabel('${estimated ?? forced}'),
  );
}

Color unifiedIntensityBadgeColor(UnifiedQuakeData event) {
  final cwa = cwaEewBadgeIntensity(event);
  if (cwa != null) {
    return KaShindoMarkerStyle.colorForLevel(
      CwaIntensityPrediction.markerLevels[cwa.rank],
    );
  }
  final estimated = estimatedNewApiEewBadgeIntensity(event);
  if (estimated != null) {
    return unifiedIntensityClassColor(intensityClassName(estimated.toDouble()));
  }
  final forced = forcedInfoIntensityValue(event);
  return unifiedIntensityClassColor(
    forced == null ? event.className : intensityClassName(double.parse(forced)),
  );
}

Color unifiedIntensityClassColor(String className) => switch (className) {
  'purple' => const Color(0xFF7F007F),
  'dark-red' => const Color(0xFFAF0000),
  'red' => const Color(0xFFDF0F0F),
  'dark-orange' => const Color(0xFFFF4F00),
  'orange' => const Color(0xFFFF8F00),
  'yellow' => const Color(0xFFF7E757),
  'green' => const Color(0xFF5FDF8F),
  'blue' => const Color(0xFF3FAFFF),
  'sky-blue' => const Color(0xFF5FCFFF),
  'dark-gray' => const Color(0xFF9F9F9F),
  _ => const Color(0xFFCFCFCF),
};
