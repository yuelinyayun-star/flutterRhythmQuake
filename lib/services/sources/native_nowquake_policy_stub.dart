abstract final class NativeNowquakePolicy {
  static const enabled = false;
  static void requireAbi() {}
  static String summaryName(String location, String? magnitude) =>
      throw UnsupportedError('Native NowQuake policy unavailable');
  static double? maximum(List<double> values) =>
      throw UnsupportedError('Native NowQuake policy unavailable');
  static bool admitsPacket(bool idPresent, List<double> coordinates) =>
      throw UnsupportedError('Native NowQuake policy unavailable');
  static int apply(int op, int a, int b) => throw UnsupportedError('Native NowQuake policy unavailable');
}
