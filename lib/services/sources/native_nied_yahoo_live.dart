abstract final class NativeNiedYahooLive {
  static const supported = false;
  static const selected = false;
  static Never _unavailable() => throw UnsupportedError('Native NIED Yahoo live API unavailable');
  static void requireAbi() => _unavailable();
  static Object? command(String op, Map<String,Object?> args) => _unavailable();
}
