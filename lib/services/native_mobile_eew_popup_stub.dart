abstract final class NativeMobileEewPopup {
  static bool get supported => false;

  static double localIntensity(
    double magnitude,
    double userLat,
    double userLon,
    double eventLat,
    double eventLon,
  ) => throw UnsupportedError('Mobile EEW popup requires station core');

  static int select(List<int> rows, {required bool hasCurrent}) =>
      throw UnsupportedError('Mobile EEW popup requires station core');
}
