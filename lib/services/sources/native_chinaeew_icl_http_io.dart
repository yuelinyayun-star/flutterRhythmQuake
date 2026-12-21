import 'dart:ffi';
import 'dart:io';

import 'native_station_core_library_io.dart';

abstract final class NativeChinaEewIclHttp {
  static bool get enabled =>
      StationCoreLibrary.supported &&
      ((Platform.isWindows &&
              const bool.fromEnvironment('RQ_CHINA_EEW_ICL_HTTP_RUST_CANDIDATE', defaultValue: true)) ||
          (Platform.isAndroid &&
              const bool.fromEnvironment('RQ_CHINA_EEW_ICL_HTTP_ANDROID_RUST_CANDIDATE', defaultValue: true)));

  static final _apply = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Uint8, Int64, Int64),
        int Function(int, int, int)
      >('rq_chinaeew_icl_http_v1');

  static void requireAbi() {
    if (!enabled) return;
    try {
      if (_apply(255, 0, 0) != 1) {
        throw StateError('Invalid ICL HTTP ABI version');
      }
    } on ArgumentError catch (error) {
      throw StateError('Required native ICL HTTP ABI unavailable: $error');
    }
  }

  static int apply(int op, int a, int b) => _apply(op, a, b);
}
