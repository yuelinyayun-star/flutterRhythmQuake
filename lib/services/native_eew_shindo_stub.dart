abstract final class NativeEewShindo {
  static bool get supported => false;

  static String? region(String source, double latitude, double longitude) =>
      throw UnsupportedError('Native EEW regions');

  static int? jmaReportedRank(String warnArea, String region) =>
      throw UnsupportedError('Native JMA area prediction');

  static double jma(
    double magnitude,
    double depth,
    double latitude,
    double longitude,
    double targetLat,
    double targetLng,
    double arv,
  ) => throw UnsupportedError('Native JMA shake prediction');

  static double cwaPga(
    double amplitude,
    double depthSquared,
    double latitude,
    double longitude,
    double targetLat,
    double targetLng,
    double site,
  ) => throw UnsupportedError('Native CWA shake prediction');
}
