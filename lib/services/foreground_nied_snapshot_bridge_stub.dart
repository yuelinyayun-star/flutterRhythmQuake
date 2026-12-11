import 'dart:typed_data';

final class ForegroundNiedSnapshotBridge {
  static const enabled = false;
  static const takeoverEnabled = false;
  static const lmoniSourceToken = 1;
  static const kmoniSourceToken = 2;
  static const yahooSourceToken = 3;
  static const pollInterval = Duration(milliseconds: 100);
  static bool get available => false;
  static void Function() listen(
    void Function(int version, Uint8List bytes) consume, {
    required bool Function() visible,
  }) => () {};
  static bool tryPublish(
    Uint8List bytes, {
    int generation = 0,
    int sourceToken = 0,
  }) => false;
  static void updateVisibility(bool visible) {}
  static bool requestTakeover({
    required int generation,
    required int sourceToken,
  }) => false;
  static bool acknowledge({
    required int version,
    required int generation,
    required int sourceToken,
  }) => false;
  static void releaseTakeover() {}
  static bool shouldRevokeReaderLease({
    required int generation,
    required int sourceToken,
  }) => true;
  static bool canBypass({required int generation, required int sourceToken}) =>
      false;
}
