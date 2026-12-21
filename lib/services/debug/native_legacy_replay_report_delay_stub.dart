final class NativeLegacyReplayReportDelay {
  NativeLegacyReplayReportDelay() {
    _unsupported();
  }
  Never _unsupported() => throw UnsupportedError(
    'Rust legacy replay report delay requires native replay FFI',
  );
  Duration next(Duration delay) => _unsupported();
  Duration finalHold(Duration remaining) => _unsupported();
}