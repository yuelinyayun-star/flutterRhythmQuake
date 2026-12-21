import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'sources/native_station_core_library_io.dart';

class NativeSasmexInstantWave {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static final bool _available = _check();
  static String? _unavailableReason;
  static String? get unavailableReason => _unavailableReason;

  static bool _check() {
    try {
      final library = StationCoreLibrary.library;
      for (final symbol in [
        'rq_sasmex_instant_wave',
        'rq_sasmex_instant_camera_radius',
      ]) {
        if (!library.providesSymbol(symbol)) {
          throw StateError(
            'Station-core ABI 1 is missing the SASMEX propagation capability ($symbol)',
          );
        }
      }
      return true;
    } on StateError catch (error) {
      _unavailableReason = error.message;
      debugPrint('Rust SASMEX instant propagation disabled: $error');
      return false;
    }
  }

  static final _wave = StationCoreLibrary.library
      .lookupFunction<
        Uint8 Function(Double, Uint8, Uint8, Pointer<Double>),
        int Function(double, int, int, Pointer<Double>)
      >('rq_sasmex_instant_wave');
  static final _camera = StationCoreLibrary.library
      .lookupFunction<
        Double Function(Double, Uint8, Uint8),
        double Function(double, int, int)
      >('rq_sasmex_instant_camera_radius');

  static ({double pRadiusKm, double sRadiusKm})? wave(
    double elapsed,
    bool severe,
    bool cancelled,
  ) {
    if (!_available) return null;
    return using((arena) {
      final radii = arena<Double>(2);
      final active = _wave(elapsed, severe ? 1 : 0, cancelled ? 1 : 0, radii);
      return active == 0 ? null : (pRadiusKm: radii[0], sRadiusKm: radii[1]);
    });
  }

  static double camera(double elapsed, bool severe, bool cancelled) =>
      _available ? _camera(elapsed, severe ? 1 : 0, cancelled ? 1 : 0) : 0;
}
