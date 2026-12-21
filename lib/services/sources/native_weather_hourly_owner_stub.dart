import 'package:http/http.dart' as http;

final class NativeWeatherHourlyOwner {
  NativeWeatherHourlyOwner({
    required Future<http.Response> Function(Uri) get,
    required void Function(Map<String, dynamic>) onSnapshot,
    required bool manualClock,
    DateTime Function()? testWall,
  }) {
    throw UnsupportedError('Native hourly weather owner unavailable');
  }

  static bool get supported => false;
  static bool get windowsDefault => false;
  static bool get androidDefault => false;
  static bool defaultOwnerForPlatform({
    required bool isWindows,
    required bool isAndroid,
    required bool isFlutterTest,
    required bool librarySupported,
  }) => false;
  Future<void> start(double latitude, double longitude) async {}
  Future<void> refresh() async {}
  void pause(bool clear) {}
  void advanceForTest(int elapsed) {}
  void dispose() {}
}
