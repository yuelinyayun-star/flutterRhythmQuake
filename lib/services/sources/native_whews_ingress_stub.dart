final class NativeWhewsIngress {
  static bool stationAfter(int next, int previous, bool hasPrevious) =>
      throw StateError('Native WHEWS station admission unavailable');

  static int niedWatchClock(int operation, int now, int deadline) =>
      throw StateError('Native WHEWS NIED watchdog unavailable');

  NativeWhewsIngress.forStation({required bool kma}) {
    throw StateError('Native WHEWS NIED station projection unavailable');
  }

  Map<String, dynamic>? projectStation(Map<String, dynamic> frame, {required bool kma}) =>
      throw StateError('Native WHEWS NIED station projection unavailable');

  NativeWhewsIngress({bool requireSnapshot = false}) {
    throw UnsupportedError('Native WHEWS ingress is unavailable');
  }

  static void requireJmaProjectionAbi() =>
      throw UnsupportedError('Native WHEWS JMA projection unavailable');
  Map<String, dynamic> projectJmaReport(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS JMA projection unavailable');

  static void requireKmaProjectionAbi() =>
      throw UnsupportedError('Native WHEWS KMA projection unavailable');
  Map<String, dynamic> projectKmaReport(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS KMA projection unavailable');

  String projectKmaFePlace(
    double latitude,
    double longitude,
    String fallback, {
    required bool nativeDetailReady,
    String? customDetail,
  }) => throw UnsupportedError('Native WHEWS KMA FE lookup unavailable');

  static void requireCwaProjectionAbi() =>
      throw UnsupportedError('Native WHEWS CWA projection unavailable');
  Map<String, dynamic> projectCwaReport(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS CWA projection unavailable');

  static void requireCeaProjectionAbi() =>
      throw UnsupportedError('Native WHEWS CEA projection unavailable');
  Map<String, dynamic> projectCeaReport(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS CEA projection unavailable');

  static void requireSaProjectionAbi() =>
      throw UnsupportedError('Native WHEWS ShakeAlert projection unavailable');
  Map<String, dynamic> projectSaReport(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS ShakeAlert projection unavailable');

  static void requirePtwcProjectionAbi() =>
      throw UnsupportedError('Native WHEWS PTWC projection unavailable');
  static void requireNtwcProjectionAbi() =>
      throw UnsupportedError('Native WHEWS NTWC projection unavailable');
  static void requireIncoisProjectionAbi() =>
      throw UnsupportedError('Native WHEWS INCOIS projection unavailable');
  static void requireCatProjectionAbi() =>
      throw UnsupportedError('Native WHEWS CAT projection unavailable');
  static void requireCwaTsunamiProjectionAbi() =>
      throw UnsupportedError('Native WHEWS CWA tsunami projection unavailable');
  static void requireNmefcSnapshotAbi() =>
      throw UnsupportedError('Native WHEWS NMEFC snapshot unavailable');
  static void requireInternationalSnapshotAbi() =>
      throw UnsupportedError('Native WHEWS international snapshot unavailable');
  static void requirePtwcDetailAbi() =>
      throw UnsupportedError('Native WHEWS PTWC detail unavailable');
  static void requireNtwcDetailAbi() =>
      throw UnsupportedError('Native WHEWS NTWC detail unavailable');
  static void requireIncoisDetailAbi() =>
      throw UnsupportedError('Native WHEWS INCOIS detail unavailable');
  static void requireNmefcDetailAbi() =>
      throw UnsupportedError('Native WHEWS NMEFC detail unavailable');
  Map<String, dynamic> internationalDetailCommand(
    Map<String, Object?> command, {
    required String source,
  }) => throw UnsupportedError('Native WHEWS PTWC detail unavailable');
  static void requireWeatherAlarmAbi() =>
      throw UnsupportedError('Native WHEWS weather alarm unavailable');
  Map<String, dynamic>? projectWeatherAlarm(
    Map<String, dynamic> raw,
    Map<String, Object?> clock,
  ) => throw UnsupportedError('Native WHEWS weather alarm unavailable');
  static void requireKmaCatalogAbi() =>
      throw UnsupportedError('Native WHEWS KMA catalog unavailable');
  Map<String, dynamic> projectKmaCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS KMA catalog unavailable');
  static void requireCencCatalogAbi() =>
      throw UnsupportedError('Native WHEWS CENC catalog unavailable');
  Map<String, dynamic> projectCencCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS CENC catalog unavailable');
  static void requireJmaCatalogAbi() =>
      throw UnsupportedError('Native WHEWS JMA catalog unavailable');
  Map<String, dynamic> projectJmaCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS JMA catalog unavailable');
  static void requireEarlyEstCatalogAbi() =>
      throw UnsupportedError('Native WHEWS Early-est catalog unavailable');
  Map<String, dynamic> projectEarlyEstCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS Early-est catalog unavailable');
  static bool hasAggregateProductRoute() => false;
  static int aggregateProductRoute(Map<String, Object?> envelope) =>
      throw UnsupportedError('Native WHEWS aggregate product route unavailable');
  static bool requireVaCatalog() => false;
  Map<String, dynamic> projectVaCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS full VA catalogue unavailable');
  static void requireVa60Abi() =>
      throw UnsupportedError('Native WHEWS VA VFVO60 unavailable');
  Map<String, dynamic> projectVa60(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS VA VFVO60 unavailable');
  static void requireSpecializedCatalogAbi() =>
      throw StateError('Native WHEWS specialized catalog is unavailable');
  Map<String, dynamic> projectSpecializedCatalog(
    String source, Map<String, dynamic> raw,
  ) => throw StateError('Native WHEWS specialized catalog is unavailable');
  static void requireGenericCatalogTimeAbi() =>
      throw StateError('Native WHEWS generic catalog time is unavailable');
  static void requireGsrasCatalogAbi() =>
      throw UnsupportedError('Native WHEWS GSRAS catalog unavailable');
  Map<String, dynamic> projectGenericCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS GSRAS catalog unavailable');
  static void requireUsgsCatalogAbi() =>
      throw UnsupportedError('Native WHEWS USGS catalog unavailable');
  Map<String, dynamic> projectUsgsCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS USGS catalog unavailable');
  static void requireCwaCatalogAbi() =>
      throw UnsupportedError('Native WHEWS CWA catalog unavailable');
  Map<String, dynamic> projectCwaCatalog(Map<String, dynamic> raw) =>
      throw UnsupportedError('Native WHEWS CWA catalog unavailable');
  Map<String, dynamic> projectInternationalReport(
    Map<String, dynamic> raw, {
    required String source,
  }) => throw UnsupportedError(
    'Native WHEWS international projection unavailable',
  );

  static bool get windowsDefault => false;
  static bool get androidProductCandidate => false;
  static bool get androidAnonymousApiCandidate => false;
  static bool get supported => false;
  bool observe(Map<String, dynamic> frame) => false;
  bool observeJmaTsunami(String? key) => false;
  void beginSnapshot([List<dynamic>? message]) =>
      throw UnsupportedError('WHEWS snapshot unavailable');
  bool visitJmaSnapshot(int index, Map<String, dynamic> frame) =>
      throw UnsupportedError('WHEWS JMA snapshot unavailable');
  void addSnapshotRow({
    required int index,
    required String group,
    required Map<String, dynamic> frame,
    required Map<String, Object?>? report,
    required bool legacyWinner,
    required bool numberedPreferred,
    required String? jmaKey,
    Map<String, Object?>? nativeNmefc,
    Map<String, int?>? nativeInternationalClock,
  }) => throw UnsupportedError('WHEWS snapshot unavailable');
  List<int> finishSnapshot(int capacity) =>
      throw UnsupportedError('WHEWS snapshot unavailable');
  bool seen(String key) => false;
  void dispose() {}
}
