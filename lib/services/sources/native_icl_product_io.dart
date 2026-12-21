import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeIclProduct {
  static bool get jianEnabled => StationCoreLibrary.supported &&
      ((Platform.isWindows &&
              const bool.fromEnvironment('RQ_JIAN_ICL_PRODUCT_RUST_CANDIDATE', defaultValue: true)) ||
          (Platform.isAndroid &&
              const bool.fromEnvironment('RQ_JIAN_ICL_PRODUCT_ANDROID_RUST_CANDIDATE', defaultValue: true)));

  static final _kind = StationCoreLibrary.library.lookupFunction<
      Uint8 Function(Pointer<Uint8>, Size), int Function(Pointer<Uint8>, int)>(
        'rq_icl_product_kind_v1',
      );
  static final _admit = StationCoreLibrary.library.lookupFunction<
      Uint8 Function(Int64, Double, Double, Uint8),
      int Function(int, double, double, int)>('rq_icl_product_admit_v1');
  static final _intensity = StationCoreLibrary.library.lookupFunction<
      Double Function(Uint8, Double, Double),
      double Function(int, double, double)>('rq_icl_product_intensity_v1');

  static void requireAbi() {
    try {
      _kind;
      _admit;
      _intensity;
    } on ArgumentError catch (error) {
      throw StateError('Required native ICL product ABI unavailable: $error');
    }
  }

  static int kind(String? value) => using((arena) {
    final bytes = utf8.encode(value ?? '');
    final ptr = arena<Uint8>(bytes.length + 1);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return _kind(ptr, bytes.length);
  });

  static bool admit(int? revision, double? lat, double? lng, int fields) =>
      _admit(revision ?? 0, lat ?? double.nan, lng ?? double.nan, fields) == 1;

  static double? intensity(int op, double? a, double? b) {
    final result = _intensity(op, a ?? double.nan, b ?? double.nan);
    return result.isNaN ? null : result;
  }
}
