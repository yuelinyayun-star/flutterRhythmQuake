import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../sources/native_station_core_library_io.dart';

final class NativeLegacyReplayExpiry {
  NativeLegacyReplayExpiry() {
    try {
      final library = StationCoreLibrary.library;
      _pick = library
          .lookupFunction<
            IntPtr Function(
              Pointer<Uint32>,
              UintPtr,
              UintPtr,
              Pointer<UintPtr>,
              UintPtr,
            ),
            int Function(Pointer<Uint32>, int, int, Pointer<UintPtr>, int)
          >('rq_legacy_replay_expiry_reports');
      _delay = library.lookupFunction<Int64 Function(Int64), int Function(int)>(
        'rq_legacy_replay_expiry_delay_micros',
      );
    } on ArgumentError {
      throw StateError('Missing Rust legacy replay expiry capability');
    }
  }

  late final int Function(Pointer<Uint32>, int, int, Pointer<UintPtr>, int)
  _pick;
  late final int Function(int) _delay;

  Duration timerDelay(Duration oldDelay) =>
      Duration(microseconds: _delay(oldDelay.inMicroseconds));

  List<int> select(List<(String, String)> rows) => using((arena) {
    final lengths = [
      for (final row in rows) ...[row.$1.length, row.$2.length],
    ];
    final wordCount = lengths.fold(0, (a, b) => a + b + 1);
    final packet = arena<Uint32>(wordCount == 0 ? 1 : wordCount);
    final raw = packet.asTypedList(wordCount);
    var offset = 0;
    for (final row in rows) {
      for (final value in [row.$1, row.$2]) {
        raw[offset++] = value.length;
        raw.setAll(offset, value.codeUnits);
        offset += value.length;
      }
    }
    final output = arena<UintPtr>(rows.isEmpty ? 1 : rows.length);
    final used = _pick(packet, wordCount, rows.length, output, rows.length);
    if (used < 0 || used > rows.length) {
      throw StateError('Invalid Rust legacy replay expiry result');
    }
    final indices = [for (var i = 0; i < used; i++) output[i]];
    if (indices.any((i) => i < 0 || i >= rows.length) ||
        indices.toSet().length != indices.length) {
      throw StateError('Invalid Rust legacy replay expiry result');
    }
    return indices;
  });
}
