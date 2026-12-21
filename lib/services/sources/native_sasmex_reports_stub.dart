final class NativeSasmexReports {
  NativeSasmexReports({bool requireParser = false}) {
    throw UnsupportedError('SASMEX report owner unavailable');
  }
  static bool get enabled => false;
  static bool get parserEnabled => false;
  Map<String, dynamic>? parse(Map<String, dynamic> frame) => null;
  void restore(String encoded) {}
  int? accept({
    required String id,
    required int? time,
    required bool snapshot,
    required String canonical,
  }) => null;
  String? takeCheckpoint() => null;
  void dispose() {}
}
