import 'dart:typed_data';

import 'package:http/http.dart' as http;

final class NativeCmaLocalWeatherOwner {
  NativeCmaLocalWeatherOwner({
    required Future<Map<String, Object?>> Function() readPrefs,
    required Future<void> Function(
      double lat,
      double lng,
      Map<String, dynamic> station,
    )
    savePrefs,
    required Future<http.Response> Function(Uri uri) get,
    required void Function(Map<String, dynamic>) onState,
    required void Function(List<dynamic>) onDirectory,
    required void Function(String stationId, Map<String, dynamic> observation)
    onObservationCache,
    required bool manualClock,
  }) {
    throw UnsupportedError('Native CMA local weather owner unavailable');
  }

  static bool get supported => false;
  static bool get windowsDefault => false;
  static bool get androidDefault => false;
  static bool get webDefault => false;
  static Map<String, dynamic>? parseDirectoryForWeb(Uint8List bytes) => null;
  static Map<String, dynamic>? parseObservationForWeb(
    String stationId,
    Uint8List bytes,
  ) => null;
  static bool defaultOwnerForPlatform({
    required bool isWindows,
    required bool isAndroid,
    required bool isFlutterTest,
    required bool librarySupported,
  }) => false;

  Future<void> startForLocation(double lat, double lng) async {}
  Future<void> refreshNow() async {}
  void clearLocation() {}
  void pause(bool clearState) {}
  void advanceForTest(int elapsedMs) {}
  void ingestExternalState(bool hasObservation) {}
  void dispose() {}
}
