abstract final class NativeUsgsDyfiHttp {
  static bool get enabled => false;
  static int productCompare(num a, num b) => a.compareTo(b);
  static bool validProductValues(double? max, int? count) =>
      throw UnsupportedError('DYFI HTTP native ABI unavailable');
  static void requireAbi() {}
  static int apply(int op, int a, int b) =>
      throw UnsupportedError('DYFI HTTP native ABI unavailable');
  static int compare(int op, double a, double b) =>
      throw UnsupportedError('DYFI HTTP native ABI unavailable');
}
