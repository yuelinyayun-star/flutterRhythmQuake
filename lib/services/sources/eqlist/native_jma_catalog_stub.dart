abstract final class NativeJmaCatalogueHttp {
  static const webDefault = false;
  static bool get enabled => false;
  static void requireAbi() => throw UnsupportedError('Native JMA catalogue unavailable');
  static int gate(int phase, int fact) =>
      throw UnsupportedError('Native JMA catalogue unavailable');
  static Never _missingRows() => throw UnsupportedError('Native JMA rows unavailable');
  static void requireRowsAbi() => _missingRows();
  static bool allowRowFact(int phase, int fact) => _missingRows();
  static String? rowShindo(String location, double lat, double lon, int scale,
      bool foreign) => _missingRows();
  static void requireScheduleAbi() => _missingRows();
  static bool admitPoll(int? ageUs) => _missingRows();
  static Duration duration(int phase) => _missingRows();
  static void requireTitleAbi() => _missingRows();
  static String rowTitle(List<String> texts) => _missingRows();
  static void requireClocksAbi() => _missingRows();
  static (String, DateTime?, DateTime?) rowClocks(String origin, String issue) =>
      _missingRows();
  static void requireNumbersAbi() => _missingRows();
  static List<double> rowNumbers(List<Object?> values) => _missingRows();
  static void requireMapAbi() => _missingRows();
  static int reportScale(String text) => _missingRows();
}
