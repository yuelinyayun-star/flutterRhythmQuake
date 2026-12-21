import '../../models/weather_alert_map_item.dart';

final class NativeWeatherAlertDetailHttpOwner {
  NativeWeatherAlertDetailHttpOwner({
    int primaryPort = 0,
    int secondaryPort = 0,
    bool manualClock = false,
  }) {
    throw UnsupportedError('Native weather-detail HTTP policy unavailable');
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
  Future<WeatherAlertDetail?> fetch(String file) async => null;
  void advanceForTest(int elapsedMs) {}
  void dispose() {}
}
