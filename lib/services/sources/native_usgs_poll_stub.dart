abstract final class NativeUsgsPoll {
  static const webDefault = false;
  static bool get windowsDefault => false;
  static void requireAbi() => throw UnsupportedError('Native USGS poll unavailable');
  static bool acceptHttp(int status) => throw UnsupportedError('Native USGS poll unavailable');
  static int plan(int status, bool bodyIsMap, int featuresKind, int count) =>
      throw UnsupportedError('Native USGS poll unavailable');
}


abstract final class NativeUsgsFeatureMetadata {
  static void requireAbi() =>
      throw UnsupportedError('Native USGS feature metadata unavailable');
  static Map<String, dynamic> project(Map<String, Object?> wire) =>
      throw UnsupportedError('Native USGS feature metadata unavailable');
}


abstract final class NativeUsgsFeatureNumbers {
  static void requireAbi() =>
      throw UnsupportedError('Native USGS feature numbers unavailable');
  static (double?, double?, double?, double?) project(Map<String, Object?> wire) =>
      throw UnsupportedError('Native USGS feature numbers unavailable');
}


abstract final class NativeUsgsFeatureDisplay {
  static void requireAbi() =>
      throw UnsupportedError('Native USGS feature display unavailable');
  static bool needsRegions(double latitude, double longitude) =>
      throw UnsupportedError('Native USGS feature display unavailable');
  static (String, int) project(
    double latitude,
    double longitude,
    double magnitude,
    double depth, {
    required String? place,
    required bool nativeDetailReady,
    required String? customDetail,
  }) => throw UnsupportedError('Native USGS feature display unavailable');
}


abstract final class NativeUsgsSchedule {
  static void requireAbi() =>
      throw UnsupportedError('Native USGS schedule unavailable');
  static (Duration, Duration, bool) plan(Duration? requested) =>
      throw UnsupportedError('Native USGS schedule unavailable');
}
