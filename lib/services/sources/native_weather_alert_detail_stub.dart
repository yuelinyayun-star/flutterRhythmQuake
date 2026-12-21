import 'package:http/http.dart' as http;

import '../../models/weather_alert_map_item.dart';

final class NativeWeatherAlertDetailOwner {
  NativeWeatherAlertDetailOwner(Future<http.Response> Function(String) get) {
    throw UnsupportedError('Native weather detail owner unavailable');
  }
  static bool get supported => false;
  Future<WeatherAlertDetail?> fetch(String file) async => null;
  void dispose() {}
}
