import 'package:flutter/services.dart';

import '../models/unified_quake_data.dart';
import '../widgets/ui/mobile_eew_card_presentation.dart';
import 'native_eew_shindo.dart';
import 'kma_eew_local_intensity.dart';
import 'native_mobile_eew_popup.dart';

class AndroidEewNotification {
  static const _channel = MethodChannel('flutterrhythmquake/eew_notification');

  static Future<void> show(
    UnifiedQuakeData event, {
    required double? latitude,
    required double? longitude,
  }) => _channel.invokeMethod<void>(
    'show',
    frame(event, latitude: latitude, longitude: longitude),
  );

  static Map<String, Object?> frame(
    UnifiedQuakeData event, {
    required double? latitude,
    required double? longitude,
  }) {
    final hasLocation =
        latitude != null && longitude != null && !event.isCanceled;
    final region = hasLocation
        ? NativeEewShindo.region(event.source, latitude, longitude)
        : null;
    final lat = event.lat;
    final lng = event.lng;
    final intensity =
        hasLocation &&
            region == null &&
            !event.isAssumption &&
            lat != null &&
            lng != null
        ? event.source == 'kmaEew'
              ? kmaEewLocalIntensityAt(event, latitude, longitude)
              : NativeMobileEewPopup.localIntensity(
                  event.magnitude,
                  latitude,
                  longitude,
                  lat,
                  lng,
                )
        : null;
    final card = MobileEewCardPresentation(event).frame(
      local: mobileEewLocalDisplay(
        event,
        region: region,
        latitude: latitude,
        longitude: longitude,
        intensity: intensity?.isFinite == true ? intensity : null,
      ),
      sCountdown: null,
    );
    final parameters = [
      card['sasmexType'],
      card['magnitude'],
      card['depth'],
      card['parameters'],
    ].whereType<String>().where((part) => part.isNotEmpty).join('  ·  ');
    return {
      'title': card['title'],
      'place': card['place'],
      'parameters': parameters,
      'maximumLabel': card['maximumLabel'],
      'maximum': card['maximum'],
      'accent': card['accent'],
      'localLabel': card['localLabel'],
      'local': card['local'],
      'time': card['time'],
      'canceled': event.isCanceled,
    };
  }
}
