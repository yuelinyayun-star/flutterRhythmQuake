import 'dart:ffi';
import 'dart:io';

import 'native_station_core_library_io.dart';

abstract final class NativeUsgsDyfiHttp {
  static bool get enabled =>
      StationCoreLibrary.supported &&
      ((Platform.isWindows &&
              const bool.fromEnvironment('RQ_USGS_DYFI_HTTP_RUST_CANDIDATE', defaultValue: true)) ||
          (Platform.isAndroid &&
              const bool.fromEnvironment('RQ_USGS_DYFI_HTTP_ANDROID_RUST_CANDIDATE', defaultValue: true)));

  static final _apply = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Uint8, Int64, Int64),
        int Function(int, int, int)
      >('rq_usgs_dyfi_http_v1');

  static final compare = StationCoreLibrary.library.lookupFunction<
      Uint8 Function(Uint8, Double, Double),
      int Function(int, double, double)>('rq_usgs_dyfi_compare_v1');

  static final _productCmp = StationCoreLibrary.library.lookupFunction<
      Int8 Function(Double, Double), int Function(double, double)>(
          'rq_usgs_dyfi_product_cmp_v1');
  static final _productValues = StationCoreLibrary.library.lookupFunction<
      Uint8 Function(Double, Uint8, Int64), int Function(double, int, int)>(
          'rq_usgs_dyfi_product_values_v1');

  static int productCompare(num a, num b) {
    // FFI doubles cannot reproduce exact comparison of large integers.
    const limit = 9007199254740992;
    if ((a is int && (a > limit || a < -limit)) ||
        (b is int && (b > limit || b < -limit))) return a.compareTo(b);
    return _productCmp(a.toDouble(), b.toDouble());
  }

  static bool validProductValues(double? max, int? count) =>
      _productValues(max ?? 0, max == null ? 0 : 1, count ?? 0) == 1;

  static void requireAbi() {
    if (!enabled) return;
    try {
      compare;
      _productCmp;
      _productValues;
      if (_apply(255, 0, 0) != 1) {
        throw StateError('Invalid DYFI HTTP ABI version');
      }
    } on ArgumentError catch (error) {
      throw StateError('Required native DYFI HTTP ABI unavailable: $error');
    }
  }

  static int apply(int op, int a, int b) => _apply(op, a, b);
}
