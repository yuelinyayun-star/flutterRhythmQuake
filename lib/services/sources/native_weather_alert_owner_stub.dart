import 'dart:typed_data';

import '../../models/weather_alert_map_item.dart';

final class NativeWeatherAlertOwner {
  NativeWeatherAlertOwner({
    Future<(int, Uint8List)?> Function()? get,
    required void Function(bool) onLoading,
    required void Function(List<WeatherAlertMapItem>) onSnapshot,
    bool manualClock = false,
    int loopbackPort = 0,
  }) {
    throw UnsupportedError('Native weather alert owner is unavailable');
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
  bool get running => false;
  DateTime? get lastFetchTime => null;
  bool get hasFreshSnapshot => false;
  void start(Duration interval) {}
  void stop() {}
  Future<void> fetch(bool force) async {}
  void advanceForTest(int elapsedMs, int wallMs) {}
  void dispose() {}
}
