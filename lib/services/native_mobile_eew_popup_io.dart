import 'dart:ffi';

import 'sources/native_station_core_library_io.dart';

abstract final class NativeMobileEewPopup {
  static bool get supported => StationCoreLibrary.supported;

  static final _select = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Pointer<Int64>, Size, Uint32),
        int Function(Pointer<Int64>, int, int)
      >('rq_mobile_eew_popup_select');
  static final localIntensity = StationCoreLibrary.library
      .lookupFunction<
        Double Function(Double, Double, Double, Double, Double),
        double Function(double, double, double, double, double)
      >('rq_mobile_eew_popup_local_intensity');

  static int select(List<int> rows, {required bool hasCurrent}) {
    final buffer = StationCoreBuffer(rows.length * sizeOf<Int64>());
    try {
      final pointer = buffer.pointer.cast<Int64>();
      pointer.asTypedList(rows.length).setAll(0, rows);
      return _select(pointer, rows.length ~/ 5, hasCurrent ? 1 : 0);
    } finally {
      buffer.dispose();
    }
  }
}
