abstract final class NativeLegacyReplayRuntime {
  static const androidHost = false;
  static const supported = false;
  static const selected = false;
  static Never _unavailable() => throw UnsupportedError('Native legacy replay runtime unavailable');
  static void requireAbi() => _unavailable();
  static void requireSymbols(List<String> names) => _unavailable();
  static Object? command(String op, Map<String,Object?> args) => _unavailable();
}
