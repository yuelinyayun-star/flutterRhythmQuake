abstract final class NativeFdsnStationApi {
  static const selected = false;
  static void requireAbi() => throw UnsupportedError('Rust FDSN requires FFI');
  static bool gate(int op, int a, [int b = 0, int c = 0]) =>
      throw UnsupportedError('Rust FDSN requires FFI');
  static List<dynamic> transform(int mode, String input) =>
      throw UnsupportedError('Rust FDSN requires FFI');
}
