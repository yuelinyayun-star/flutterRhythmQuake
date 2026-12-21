import 'dart:ffi';

import '../sources/native_station_core_library_io.dart';

final class NativeLegacyReplayReportDelay {
  NativeLegacyReplayReportDelay() {
    try {
      _delays = StationCoreLibrary.library.lookupFunction<
        Int64 Function(Uint8, Int64), int Function(int, int)
      >('rq_legacy_replay_report_delay_micros');
    } on ArgumentError {
      throw StateError('Missing Rust legacy replay report delay capability');
    }
  }

  late final int Function(int, int) _delays;
  Duration next(Duration delay) => Duration(
    microseconds: _delays(0, delay.inMicroseconds),
  );
  Duration finalHold(Duration remaining) => Duration(
    microseconds: _delays(1, remaining.inMicroseconds),
  );
}