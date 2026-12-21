import '../../models/usgs_shakemap.dart';

abstract final class NativeUsgsShakeMapContours {
  static const supported = false;
  static const selectedByBuild = false;
  static Never _unavailable() =>
      throw UnsupportedError('USGS ShakeMap contours');
  static void requireAbi() => _unavailable();
  static const selectionSelectedByBuild = false;
  static void requireSelectionAbi() => _unavailable();
  static bool magnitudeAllowed(double threshold, double magnitude) =>
      _unavailable();
  static bool compatible(
    String existingId,
    String wantedId,
    int existingUs,
    int wantedUs,
    double existingLat,
    double wantedLat,
    double existingLon,
    double wantedLon,
  ) => _unavailable();
  static List<UsgsMmiContour> parse(Map<String, dynamic> raw) => _unavailable();
}
