import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

/// Byte-to-value interface only. Rust validates and normalizes provider data.
abstract final class NativeWeatherHourlyDecoder {
  static bool get supported => StationCoreLibrary.supported;
  static final _library = StationCoreLibrary.library;
  static final _parse = _library
      .lookupFunction<
        Pointer<Uint8> Function(
          Uint32,
          Pointer<Uint8>,
          Size,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_weather_hourly_parse');
  static final _free = _library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_weather_hourly_free');

  static Object? parse(int kind, Uint8List source, [String areaId = '']) {
    final area = utf8.encode(areaId);
    return using((arena) {
      final input = arena<Uint8>(source.isEmpty ? 1 : source.length)
        ..asTypedList(source.length).setAll(0, source);
      final areaBytes = arena<Uint8>(area.isEmpty ? 1 : area.length)
        ..asTypedList(area.length).setAll(0, area);
      final len = arena<Size>();
      final output = _parse(
        kind,
        input,
        source.length,
        areaBytes,
        area.length,
        len,
      );
      if (output == nullptr) {
        throw StateError('Native weather decoder rejected its FFI input');
      }
      try {
        final data = jsonDecode(
          utf8.decode(output.asTypedList(len.value)),
        ) as Map<String, dynamic>;
        if (data['error'] case final String error) {
          throw FormatException(error);
        }
        return data['value'];
      } finally {
        _free(output, len.value);
      }
    });
  }
}
