final class NativeEewCameraFollowGate {
  NativeEewCameraFollowGate() {
    throw UnsupportedError('Rust camera follow unavailable');
  }
  static bool get supported => false;
  static bool get available => false;
  static String? get unavailableReason => null;
  bool get released => throw UnsupportedError('Rust camera follow unavailable');
  bool syncEvents(Iterable<String> keys, DateTime now) =>
      throw UnsupportedError('Rust camera follow unavailable');
  void noteTargetZoom(double target, double minimum, DateTime now) =>
      throw UnsupportedError('Rust camera follow unavailable');
  static bool focusSingle(bool split, bool selected) =>
      throw UnsupportedError('Rust camera follow unavailable');
}
