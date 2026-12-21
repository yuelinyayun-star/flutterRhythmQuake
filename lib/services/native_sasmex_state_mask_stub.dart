class NativeSasmexStateMask {
  static bool get supported => false;
  static String? get unavailableReason => null;
  static ({int index, bool severe})? at({
    required Map<String, Object?> names,
    required int flags,
    required int nowUs,
    required int? originUs,
    required int replayOffsetUs,
    required double? lat,
    required double? lng,
  }) => throw UnsupportedError('Native SASMEX state mask unavailable');
}
