abstract final class NativeFnetCmtCatalog {
  static const supported = false;
  static const selectedByBuild = false;
  static const scheduleSelectedByBuild = false;
  static const cacheSelectedByBuild = false;
  static Never _unavailable() => throw UnsupportedError('F-net CMT catalogue');
  static void requireAbi() => _unavailable();
  static void requireScheduleAbi() => _unavailable();
  static int schedule(int phase, [int a = 0, int b = 0]) => _unavailable();
  static List<Map<String, dynamic>> list(List<int> bytes) => _unavailable();
  static Map<String, dynamic>? detail(List<int> bytes) => _unavailable();
  static String listRequestBody(int year, int month) => _unavailable();
  static String detailRequestId(String rawId) => _unavailable();
  static bool sameReview(String cached, String current) => _unavailable();
  static List<Object>? lifecycle(int event, List<Object> state) =>
      _unavailable();
  static void requireCacheAbi() => _unavailable();
  static int cacheAction(String id, String? cachedReview, String review) =>
      _unavailable();
  static List<String> expiredCacheKeys(
    Iterable<String> keys,
    Iterable<String> current,
  ) => _unavailable();

  static bool complete(Map<String, dynamic>? detail) => _unavailable();
}
