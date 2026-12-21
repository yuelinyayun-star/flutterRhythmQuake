import 'dart:ffi';
import 'dart:io';

import 'native_station_core_library_io.dart';

abstract final class NativeJmaMegaquakeLifecycle {
  static bool get supported =>
      (Platform.isWindows || (Platform.isAndroid && const bool.fromEnvironment('RQ_ANDROID_STATION_SOURCE_HTTP_CANDIDATE', defaultValue: true))) && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_JMA_MEGAQUAKE_LIFECYCLE_RUST_CANDIDATE',
    defaultValue: true,
  );
  static final _rule = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Uint8, Int64, Int64, Int64),
        int Function(int, int, int, int)
      >('rq_jma_megaquake_lifecycle_v1');
  static void requireAbi() {
    try {
      _rule;
    } on ArgumentError catch (e) {
      throw StateError(
        'Required native JMA megaquake lifecycle ABI unavailable: $e',
      );
    }
  }

  static int rule(int phase, int a, [int b = 0, int c = 0]) =>
      _rule(phase, a, b, c);
}
