abstract final class NativeChinaEewIclHttp {
  static bool get enabled => false;
  static void requireAbi() {}
  static int apply(int op, int a, int b) =>
      throw UnsupportedError('ICL HTTP native ABI unavailable');
}
