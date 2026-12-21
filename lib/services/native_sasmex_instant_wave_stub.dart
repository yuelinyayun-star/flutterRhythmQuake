class NativeSasmexInstantWave {
  static bool get supported => false;
  static String? get unavailableReason => null;
  static ({double pRadiusKm, double sRadiusKm})? wave(
    double elapsed,
    bool severe,
    bool cancelled,
  ) => throw UnsupportedError('Native SASMEX propagation unavailable');
  static double camera(double elapsed, bool severe, bool cancelled) =>
      throw UnsupportedError('Native SASMEX propagation unavailable');
}
