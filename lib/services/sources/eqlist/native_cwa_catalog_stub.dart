abstract final class NativeCwaCatalog {
  static bool get enabled => false;
  static void requireAbi() => throw UnsupportedError('Native CWA catalog unavailable');
  static int envelope(List<dynamic>? rows) =>
      throw UnsupportedError('Native CWA catalog unavailable');
  static Never _missing() => throw UnsupportedError('Native CWA detail unavailable');
  static void requireDetailAbi() => _missing();
  static bool detailMatches(List<Object?> a, List<Object?> b) => _missing();
  static bool detailFresh(int ageUs) => _missing();
  static bool detailOverCapacity(int size) => _missing();
  static bool detailJoin(bool active) => _missing();
  static void requireRanksAbi() => _missing();
  static List<dynamic> countyRanks(List<Object?> wire) => _missing();
  static void requirePollAbi() => _missing();
  static bool pollAdmit(bool busy, int? pushAge) => _missing();
  static bool pollCurrent(int issued, int current) => _missing();
  static int pollStop(int generation) => _missing();
  static Duration pollDuration(int which) => _missing();
  static void requireRowAbi() => _missing();
  static List<dynamic>? rowFields(Map<String, Object?> wire) => _missing();
  static void requireSelectionAbi() => _missing();
  static bool attachedSummary(String selected, String? reported, int numericMask) => _missing();
  static int summaryChoice(int count) => _missing();
  static String? detailKey(String? id, String md5) => _missing();
  static void requireAdmissionAbi() => _missing();
  static bool admitHttp(int phase, int observed) => _missing();
  static void requireCachePlanAbi() => _missing();
  static int cachedDetailAction(bool exists, bool valid) => _missing();
  static int detailEvictions(int count) => _missing();
}
