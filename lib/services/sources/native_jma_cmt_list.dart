abstract final class NativeJmaCmtList {
  static const bool supported = false;
  static Never _unsupported() => throw UnsupportedError(
    'Native JMA CMT catalogue is not supported on this host',
  );
  static const bool selectedByBuild = false;
  static const bool listSelectedByBuild = false;
  static void requireListProjectionAbi() => _unsupported();
  static int latestIndex(List<int> clocks) => _unsupported();
  static int publishAction(bool hasRow, bool firstLoad) => _unsupported();
  static Map<String, dynamic> product(Map<String, dynamic> source) =>
      _unsupported();
  static int plan(int phase, int fact) => _unsupported();
  static bool isCurrent(int expected, int observed) => _unsupported();
  static int detailAction(int pathLength, bool hasCached) => _unsupported();
  static List<String> evictions(
    Iterable<String> active,
    Iterable<String> cached,
  ) => _unsupported();
  static void requireAbi() => _unsupported();
  static List<Map<String, dynamic>> parse(String html) => _unsupported();
  static Map<String, dynamic>? parseDetail(String html) => _unsupported();
}
