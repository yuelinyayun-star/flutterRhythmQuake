abstract final class NativeIclProduct {
  static bool get jianEnabled => false;
  static Never _missing() => throw UnsupportedError('ICL product ABI unavailable');
  static void requireAbi() => _missing();
  static int kind(String? value) => _missing();
  static bool admit(int? revision, double? lat, double? lng, int fields) => _missing();
  static double? intensity(int op, double? a, double? b) => _missing();
}
