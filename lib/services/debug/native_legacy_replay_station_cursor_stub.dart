final class NativeLegacyReplayStationCursor {
  NativeLegacyReplayStationCursor(List<int> times, int frameCount) {
    _unsupported();
  }
  Never _unsupported() => throw UnsupportedError(
    'Rust legacy replay station cursor requires native replay FFI',
  );
  void beginDrain() => _unsupported();
  void endDrain() => _unsupported();
  int takeDue(int micros) => _unsupported();
  int get nextIndex => _unsupported();
  bool get hasNextTimer => _unsupported();
  bool get hasPending => _unsupported();
  Duration clampTimerDelay(Duration raw) => _unsupported();
  Duration get tailPollDelay => _unsupported();
  void dispose() => _unsupported();
}
