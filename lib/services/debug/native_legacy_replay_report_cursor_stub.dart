final class NativeLegacyReplayReportCursor {
  NativeLegacyReplayReportCursor(int count, bool manual) {
    _unsupported();
  }
  Never _unsupported() => throw UnsupportedError(
    'Rust legacy replay report cursor requires native replay FFI',
  );
  bool beginRead() => _unsupported();
  void endRead() => _unsupported();
  int get played => _unsupported();
  int acknowledgeReport() => _unsupported();
  int get schedule => _unsupported();
  bool get canNext => _unsupported();
  void dispose() => _unsupported();
}
