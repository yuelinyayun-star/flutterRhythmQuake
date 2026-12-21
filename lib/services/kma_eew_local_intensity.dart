import '../core/calculator.dart';
import '../core/intensity_calculator.dart';
import '../models/unified_quake_data.dart';
import 'native_mobile_eew_popup.dart';

/// One location-based estimate for the KMA popup and notification policy.
double? kmaEewLocalIntensityAt(
  UnifiedQuakeData event,
  double? latitude,
  double? longitude,
) {
  final lat = event.lat;
  final lng = event.lng;
  if (latitude == null ||
      longitude == null ||
      lat == null ||
      lng == null ||
      event.isAssumption ||
      !event.magnitude.isFinite ||
      event.magnitude <= 0 ||
      !QuakeCalculator.isUsableMapCoordinate(latitude, longitude) ||
      !QuakeCalculator.isUsableMapCoordinate(lat, lng) ||
      QuakeCalculator.isLikelyUninitializedCoordinate(lat, lng)) {
    return null;
  }
  final value = NativeMobileEewPopup.supported
      ? NativeMobileEewPopup.localIntensity(
          event.magnitude,
          latitude,
          longitude,
          lat,
          lng,
        )
      : IntensityCalculator.calculate(
          mag: event.magnitude,
          distance: QuakeCalculator.haversineDistance(
            latitude,
            longitude,
            lat,
            lng,
          ),
        );
  return value.isFinite ? value : null;
}
