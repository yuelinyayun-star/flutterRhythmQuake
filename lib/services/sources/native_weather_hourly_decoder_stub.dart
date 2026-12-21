import 'dart:typed_data';

abstract final class NativeWeatherHourlyDecoder {
  static bool get supported => false;
  static Object? parse(int kind, Uint8List source, [String areaId = '']) =>
      throw UnsupportedError('Native weather hourly decoder is unavailable');
}
