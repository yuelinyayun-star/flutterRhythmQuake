abstract final class NativeP2pJmaMerge {
  static bool get windowsDefault => false;
  static void requireAbi() => throw UnsupportedError('Native P2P 551 merge unavailable');
  static Object? project(Map<String, Object?> wire) =>
      throw UnsupportedError('Native P2P 551 merge unavailable');
}


abstract final class NativeP2pRetry {
  static void requireAbi() => throw UnsupportedError('Native P2P retry unavailable');
  static (int, int) transition(
    int command,
    int count, {
    bool manualClose = false,
    bool timerActive = false,
  }) => throw UnsupportedError('Native P2P retry unavailable');
}


abstract final class NativeP2pIngress {
  static void requireAbi() => throw UnsupportedError('Native P2P ingress unavailable');
  static bool isPong(Object? frame) =>
      throw UnsupportedError('Native P2P ingress unavailable');
  static int route551(String? code, bool hasIssue, bool hasEarthquake) =>
      throw UnsupportedError('Native P2P ingress unavailable');
}


abstract final class NativeP2pPoints {
  static void requireAbi() => throw UnsupportedError('Native P2P station points unavailable');
  static String warnArea(List? points) =>
      throw UnsupportedError('Native P2P station points unavailable');
}


abstract final class NativeP2pReportMaximum {
  static void requireAbi() => throw UnsupportedError('Native P2P report maximum unavailable');
  static (String, String) project(Object? scale, String? issueType, List? points) =>
      throw UnsupportedError('Native P2P report maximum unavailable');
}


abstract final class NativeP2pQuakeFields {
  static void requireAbi() => throw UnsupportedError('Native P2P quake fields unavailable');
  static (String, double, double, double?, double?) project(
    Object? hypocenter, String? issueType,
  ) => throw UnsupportedError('Native P2P quake fields unavailable');
}


abstract final class NativeP2pEventClock {
  static void requireAbi() => throw UnsupportedError('Native P2P event clock unavailable');
  static (String, DateTime?, DateTime?) project({
    required String? earthquakeClock,
    required String? issueClock,
    required Object? issueId,
    required Object? outerId,
  }) => throw UnsupportedError('Native P2P event clock unavailable');
}


abstract final class NativeP2pBulletinTitle {
  static void requireAbi() =>
      throw UnsupportedError('Native P2P bulletin title unavailable');
  static String project(
    String? issueType,
    Object? freeFormComment,
    Object? forecast,
    Object? earthquakeComment,
  ) => throw UnsupportedError('Native P2P bulletin title unavailable');
}

abstract final class NativeP2pKeepalive {
  static (Duration, Duration, String) policy() =>
      throw UnsupportedError('Native P2P keepalive unavailable');
}
