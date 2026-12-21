abstract final class NativeRhythmJmaEnvelope {
  static bool get enabled => false;
  static void requireAbi() {}
  static int route(Object? kind, Object? product, Object? classification,
      bool information) => throw UnsupportedError('Native envelope unavailable');
}
