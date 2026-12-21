abstract final class NativeJmaMegaquakeLifecycle {
  static const supported = false;
  static const selectedByBuild = false;
  static Never _unavailable() =>
      throw UnsupportedError('JMA megaquake lifecycle');
  static void requireAbi() => _unavailable();
  static int rule(int phase, int a, [int b = 0, int c = 0]) => _unavailable();
}
