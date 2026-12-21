import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:latlong2/latlong.dart';

import '../../models/usgs_shakemap.dart';
import 'native_station_core_library_io.dart';
import 'usgs_shakemap_native_unavailable.dart';

abstract final class NativeUsgsShakeMapContours {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_USGS_SHAKEMAP_CONTOURS_RUST_CANDIDATE',
  );
  static final _wire = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)
      >('rq_usgs_shakemap_contours_v1');
  static void requireAbi() {
    try {
      _wire;
    } on ArgumentError catch (e) {
      throw UsgsShakeMapNativeUnavailable(
        'Required native USGS ShakeMap contours ABI unavailable: $e',
      );
    }
  }

  static const selectionSelectedByBuild = bool.fromEnvironment(
    'RQ_USGS_SHAKEMAP_SELECTION_RUST_CANDIDATE',
  );
  static final _magnitude = StationCoreLibrary.library
      .lookupFunction<
        Uint8 Function(Double, Double),
        int Function(double, double)
      >('rq_usgs_shakemap_select_gate_v1');
  static final _match = StationCoreLibrary.library
      .lookupFunction<
        Uint8 Function(
          Pointer<Uint16>,
          Size,
          Pointer<Uint16>,
          Size,
          Int64,
          Int64,
          Double,
          Double,
          Double,
          Double,
        ),
        int Function(
          Pointer<Uint16>,
          int,
          Pointer<Uint16>,
          int,
          int,
          int,
          double,
          double,
          double,
          double,
        )
      >('rq_usgs_shakemap_select_match_v1');
  static void requireSelectionAbi() {
    try {
      _magnitude;
      _match;
    } on ArgumentError catch (e) {
      throw UsgsShakeMapNativeUnavailable(
        'Required native USGS ShakeMap selection ABI unavailable: $e',
      );
    }
  }

  static bool magnitudeAllowed(double threshold, double magnitude) =>
      _magnitude(threshold, magnitude) == 1;
  static bool compatible(
    String existingId,
    String wantedId,
    int existingUs,
    int wantedUs,
    double existingLat,
    double wantedLat,
    double existingLon,
    double wantedLon,
  ) => using((arena) {
    Pointer<Uint16> text(String s) {
      final out = arena<Uint16>(s.length + 1);
      out.asTypedList(s.length).setAll(0, s.codeUnits);
      return out;
    }

    return _match(
          text(existingId),
          existingId.length,
          text(wantedId),
          wantedId.length,
          existingUs,
          wantedUs,
          existingLat,
          wantedLat,
          existingLon,
          wantedLon,
        ) ==
        1;
  });
  static List<UsgsMmiContour> parse(Map<String, dynamic> raw) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(raw);
    final input = arena<Uint8>(bytes.length + 1);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = _wire(input, bytes.length, nullptr, 0);
    if (size < 1)
      throw StateError('Native USGS ShakeMap contours rejected input');
    final out = arena<Uint8>(size);
    if (_wire(input, bytes.length, out, size) != size) {
      throw StateError('Native USGS ShakeMap contours output changed length');
    }
    final result =
        jsonDecode(utf8.decode(out.asTypedList(size))) as Map<String, dynamic>;
    if (result['error'] case final String error) throw FormatException(error);
    return List<UsgsMmiContour>.unmodifiable([
      for (final item
          in (result['contours'] as List).cast<Map<String, dynamic>>())
        UsgsMmiContour(
          value: (item['value'] as num).toDouble(),
          weight: (item['weight'] as num).toDouble(),
          colorArgb: item['colorArgb'] as int,
          lines: List<List<LatLng>>.unmodifiable([
            for (final line in (item['lines'] as List).cast<List>())
              List<LatLng>.unmodifiable([
                for (final point in line.cast<List>())
                  LatLng(
                    (point[0] as num).toDouble(),
                    (point[1] as num).toDouble(),
                  ),
              ]),
          ]),
        ),
    ]);
  });
}
