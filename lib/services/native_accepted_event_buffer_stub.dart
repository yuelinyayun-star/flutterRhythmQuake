final class NativeAcceptedEventBuffer {
  NativeAcceptedEventBuffer(List<String> rows, int nowMs) {
    throw UnsupportedError('Rust accepted-event buffer unavailable');
  }
  static bool get supported => false;
  bool eligible(bool history, bool snapshot) =>
      throw UnsupportedError('Rust accepted-event buffer unavailable');
  bool append(String row) =>
      throw UnsupportedError('Rust accepted-event buffer unavailable');
  List<String> checkpoint(int nowMs) =>
      throw UnsupportedError('Rust accepted-event buffer unavailable');
  List<String> snapshot(int nowMs) =>
      throw UnsupportedError('Rust accepted-event buffer unavailable');
}
