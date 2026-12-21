final class NativeLegacyReplayExpiry {
  NativeLegacyReplayExpiry() {
    _unsupported();
  }
  Never _unsupported() => throw UnsupportedError(
    'Rust legacy replay expiry requires native replay FFI',
  );
  Duration timerDelay(Duration oldDelay) => _unsupported();
  List<int> select(List<(String, String)> rows) => _unsupported();
}
