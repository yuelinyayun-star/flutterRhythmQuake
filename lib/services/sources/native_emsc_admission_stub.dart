abstract final class NativeEmscAdmission {
  static bool get webRequested => false;
  static bool get webReady => false;
  static bool acceptHttpStatus(int code) => code == 200;
  static int timeoutMs() => 15000;
  static bool active(bool running, int generation, int owner) =>
      running && generation == owner;
  static bool get windowsDefault => false;
  static void requireAbi() =>
      throw UnsupportedError('Native EMSC catalog admission unavailable');
  static int retryDelayMillis(int base, int failures) =>
      throw UnsupportedError('Native EMSC retry unavailable');
  static void requireRetryAbi() =>
      throw UnsupportedError('Native EMSC retry unavailable');

  static void requireRetentionAbi() =>
      throw UnsupportedError('Native EMSC retention unavailable');
  static List<int> retainedOrder(List<int> clocks) =>
      throw UnsupportedError('Native EMSC retention unavailable');

  static void requireFeatureAbi() =>
      throw UnsupportedError('Native EMSC feature unavailable');
  static Map<String, dynamic>? projectFeature(Map<String, Object?> fields) =>
      throw UnsupportedError('Native EMSC feature unavailable');

  static void requireEnvelopeAbi() =>
      throw UnsupportedError('Native EMSC envelope unavailable');
  static bool acceptHistoryEnvelope(bool hasList) =>
      throw UnsupportedError('Native EMSC envelope unavailable');
  static bool acceptLiveEnvelope(String? action, bool hasMap) =>
      throw UnsupportedError('Native EMSC envelope unavailable');

  static void requireDisplayAbi() =>
      throw UnsupportedError('Native EMSC display unavailable');

  static (String, int) projectDisplay(Map<String, Object?> fields) =>
      throw UnsupportedError('Native EMSC display unavailable');

  static bool admit({
    required double magnitude,
    required bool existing,
    required bool live,
    required bool seenLive,
    required int? oldMicros,
    required int? newMicros,
    required bool shallowEqual,
  }) => throw UnsupportedError('Native EMSC catalog admission unavailable');
}
