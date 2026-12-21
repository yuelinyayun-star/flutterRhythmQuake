import 'dart:typed_data';

abstract final class NativeSnetStationApi {
  static bool get supported => false;
  static const selectedByBuild = false;
  static void requireAbi() =>
      throw UnsupportedError('S-net Rust ABI unavailable');
  static int targetDecision(Object? value, String? base, String? valid) =>
      throw UnsupportedError('S-net Rust ABI unavailable');
  static int decide(int op, int a, [int b = 0]) =>
      throw UnsupportedError('S-net Rust ABI unavailable');
  static Float64List project(Uint8List a, Uint8List b, Int32List xy) =>
      throw UnsupportedError('S-net Rust ABI unavailable');
}
