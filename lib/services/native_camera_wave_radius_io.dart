import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'sources/native_station_core_library_io.dart';

typedef _Radius = double Function(double, int, int, int);

class NativeCameraWaveRadius {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static final _radius = _load();
  static String? _unavailableReason;
  static String? get unavailableReason => _unavailableReason;

  static _Radius? _load() {
    try {
      const symbol = 'rq_eew_camera_radius';
      final library = StationCoreLibrary.library;
      if (!library.providesSymbol(symbol)) {
        throw StateError(
          'Station-core ABI 1 is missing the instantaneous camera radius ($symbol)',
        );
      }
      return library.lookupFunction<
        Double Function(Double, Int64, Int64, Uint8),
        _Radius
      >(symbol);
    } on StateError catch (error) {
      _disable(error.message);
      return null;
    }
  }

  static void _disable(String reason) {
    if (_unavailableReason != null) return;
    _unavailableReason = reason;
    debugPrint('Rust ordinary EEW camera radius disabled: $reason');
  }

  static double sample(
    double depth,
    int originUs,
    int nowUs,
    bool tablesLoaded,
  ) {
    if (_unavailableReason != null) return 0;
    final radius = _radius?.call(depth, originUs, nowUs, tablesLoaded ? 1 : 0);
    if (radius == null) return 0;
    if (!radius.isFinite) {
      _disable('embedded travel tables unavailable');
      return 0;
    }
    return radius;
  }
}
