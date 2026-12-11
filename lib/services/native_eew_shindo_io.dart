import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

typedef _NativePrediction =
    Double Function(Double, Double, Double, Double, Double, Double, Double);
typedef _Prediction =
    double Function(double, double, double, double, double, double, double);

abstract final class NativeEewShindo {
  static bool get supported => StationCoreLibrary.supported;

  static final _region = StationCoreLibrary.library
      .lookupFunction<
        Pointer<Uint8> Function(Uint32, Double, Double, Pointer<Size>),
        Pointer<Uint8> Function(int, double, double, Pointer<Size>)
      >('rq_eew_local_shindo_region');
  static final _jmaReportedRank = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)
      >('rq_jma_local_reported_rank');
  static final jma = StationCoreLibrary.library
      .lookupFunction<_NativePrediction, _Prediction>('rq_jma_predict_shindo');
  static final cwaPga = StationCoreLibrary.library
      .lookupFunction<_NativePrediction, _Prediction>('rq_cwa_predict_pga');

  static String? region(String source, double latitude, double longitude) {
    final kind = switch (source) {
      'jmaEew' => 1,
      'cwaEew' => 2,
      _ => 0,
    };
    if (kind == 0) return null;
    return using((arena) {
      final length = arena<Size>();
      final name = _region(kind, latitude, longitude, length);
      return name == nullptr
          ? null
          : utf8.decode(name.asTypedList(length.value));
    });
  }

  static int? jmaReportedRank(String warnArea, String region) {
    if (warnArea.isEmpty) return null;
    return using((arena) {
      final data = warnArea.toNativeUtf8(allocator: arena);
      final name = region.toNativeUtf8(allocator: arena);
      final rank = _jmaReportedRank(
        data.cast(),
        data.length,
        name.cast(),
        name.length,
      );
      return rank < 0 ? null : rank;
    });
  }
}
