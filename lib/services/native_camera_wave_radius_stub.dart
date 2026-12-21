class NativeCameraWaveRadius {
  static bool get supported => false;
  static String? get unavailableReason => null;
  static double sample(
    double depth,
    int originUs,
    int nowUs,
    bool tablesLoaded,
  ) => throw UnsupportedError('Native instantaneous camera radius unavailable');
}
