import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../models/unified_quake_data.dart';
import '../../providers/quake_provider.dart';
import '../../services/location_service.dart';
import '../../services/native_eew_shindo.dart';
import '../../services/native_mobile_eew_popup.dart';
import '../../widgets/ui/mobile_eew_card_host.dart'
    show mobileEewLocalIntensity;
import '../../widgets/ui/mobile_eew_card_presentation.dart';
import '../../widgets/ui/unified_intensity_badge_style.dart';
import '../state/mobile_feed_models.dart';

/// What one alert card shows. EEW fields come from the existing mobile EEW
/// card presentation (the same text the Android floating card uses).
class AlertViewData {
  const AlertViewData({
    required this.level,
    required this.title,
    required this.place,
    required this.accent,
    this.magnitude = '',
    this.depth = '',
    this.maximumLabel = '',
    this.maximum = '',
    this.localLabel = '',
    this.local = '',
    this.localAccent = const Color(0xFFCFCFCF),
    this.time = '',
    this.countdownSeconds,
    this.lines = const [],
    this.isTsunami = false,
  });

  final AlertLevel level;
  final String title;
  final String place;
  final Color accent;
  final String magnitude;
  final String depth;
  final String maximumLabel;
  final String maximum;
  final String localLabel;
  final String local;
  final Color localAccent;
  final String time;

  /// Seconds until S-wave arrival at the user's location; null if unknown.
  final int? countdownSeconds;

  /// Extra rows (tsunami regions).
  final List<String> lines;
  final bool isTsunami;

  /// Whether local shaking is strong enough to use the full-screen card even
  /// for a forecast-level EEW: JMA shindo 4+ or intensity (烈度) 6+.
  bool get strongLocalShaking {
    final v = local.trim();
    if (localLabel.contains('震度')) {
      final n = int.tryParse(v.isEmpty ? '' : v[0]);
      return n != null && n >= 4;
    }
    final n = double.tryParse(v);
    return n != null && n >= 6;
  }

  bool get fullScreen =>
      level == AlertLevel.critical ||
      (level == AlertLevel.forecast && strongLocalShaking);
}

/// Resolves the display data of an alert. Called every second while a card
/// is visible (for the countdown), so implementations cache per revision.
typedef AlertResolver = AlertViewData Function(
  BuildContext context,
  MobileAlert alert,
);

/// App resolver: existing presentation, local estimate and S countdown.
AlertViewData resolveAppAlert(BuildContext context, MobileAlert alert) =>
    switch (alert) {
      EewAlert(:final event) => _eew(context, event, alert.level),
      TsunamiAlert(:final group) => AlertViewData(
        level: alert.level,
        isTsunami: true,
        title: group.label,
        place: group.headline,
        accent: unifiedIntensityClassColor(group.className),
        time: group.reportTime,
        lines: [
          for (final row in group.rows.take(4))
            [
              row.name,
              if (row.height.isNotEmpty) row.height,
              if (row.arrivalTime.isNotEmpty) row.arrivalTime,
            ].join('  '),
          if (group.regionCount > 4)
            '等 ${group.regionCount} 个${group.countLabel}',
        ],
      ),
    };

final _presentations = Expando<MobileEewCardPresentation>();
final _locals = Expando<MobileEewLocalDisplay>();

AlertViewData _eew(
  BuildContext context,
  UnifiedQuakeData event,
  AlertLevel level,
) {
  final presentation = _presentations[event] ??= MobileEewCardPresentation(
    event,
  );
  final local = _locals[event] ??= _localDisplay(event);
  final countdown = event.depth >= 0 && !event.isAssumption
      ? context.read<QuakeProvider>().unifiedSCountdown(event)
      : null;
  final frame = presentation.frame(local: local, sCountdown: countdown);
  String text(String key) => (frame[key] as String?) ?? '';
  return AlertViewData(
    level: level,
    title: text('title'),
    place: text('place'),
    magnitude: text('magnitude').isEmpty
        ? text('parameters')
        : text('magnitude'),
    depth: text('depth'),
    maximumLabel: text('maximumLabel'),
    maximum: text('maximum'),
    accent: Color(frame['accent'] as int),
    localLabel: local.label,
    local: local.value,
    localAccent: Color(local.accent),
    time: text('time'),
    countdownSeconds: countdown,
  );
}

MobileEewLocalDisplay _localDisplay(UnifiedQuakeData event) {
  // Station core (Rust) is used on Android/Windows only. Elsewhere the card
  // shows "—" for the local estimate rather than failing.
  final native = NativeEewShindo.supported && NativeMobileEewPopup.supported;
  final position = LocationService().currentPosition;
  final region = native && position != null
      ? NativeEewShindo.region(
          event.source,
          position.latitude,
          position.longitude,
        )
      : null;
  return mobileEewLocalDisplay(
    event,
    region: region,
    latitude: position?.latitude,
    longitude: position?.longitude,
    intensity: native && region == null ? mobileEewLocalIntensity(event) : null,
  );
}
