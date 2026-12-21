final class NativeNiedHostedArchiveRoute {
  NativeNiedHostedArchiveRoute() {
    throw UnsupportedError('NIED Rust hosted archive route unavailable');
  }
  int observe({
    required int token,
    required DateTime? receipt,
    required bool hasDataTime,
    required bool empty,
    required bool transition,
    required bool recording,
  }) => throw UnsupportedError('NIED Rust hosted archive route unavailable');
  int seed(DateTime now, {required bool currentSourceMatches}) =>
      throw UnsupportedError('NIED Rust hosted archive route unavailable');
  void dispose() {}
}
