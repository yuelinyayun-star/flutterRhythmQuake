import 'package:http/http.dart' as http;

import '../../models/weather_alert_map_item.dart';

final class WebWeatherAlertDetailOwner {
  WebWeatherAlertDetailOwner(Future<http.Response> Function(Uri) get) {
    throw UnsupportedError('Web weather alert detail unavailable');
  }
  Future<WeatherAlertDetail?> fetch(String file) async => null;
  void dispose() {}
}
