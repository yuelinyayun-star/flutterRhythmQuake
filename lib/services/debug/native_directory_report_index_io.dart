import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../sources/native_station_core_library_io.dart';

// Directory file listing and report objects remain on the Flutter host. The
// Rust index owns only structural admission and per-directory identities.
final class NativeDirectoryReportIndex {
  NativeDirectoryReportIndex() {
    try {
      final library = StationCoreLibrary.library;
      final open = library
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'rq_replay_directory_report_index_open',
          );
      _header = library
          .lookupFunction<
            Uint32 Function(
              Pointer<Uint8>,
              UintPtr,
              Pointer<Uint8>,
              UintPtr,
              Double,
              Uint32,
              UintPtr,
              IntPtr,
            ),
            int Function(
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              int,
              double,
              int,
              int,
              int,
            )
          >('rq_replay_directory_report_index_header');
      _admit = library
          .lookupFunction<
            Uint32 Function(
              Pointer<Void>,
              Pointer<Uint8>,
              UintPtr,
              Pointer<Uint8>,
              UintPtr,
            ),
            int Function(
              Pointer<Void>,
              Pointer<Uint8>,
              int,
              Pointer<Uint8>,
              int,
            )
          >('rq_replay_directory_report_index_admit');
      _close = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('rq_replay_directory_report_index_close');
      _owner = open();
      if (_owner == nullptr)
        throw StateError('Rust directory report index unavailable');
    } on ArgumentError {
      throw StateError('Missing Rust directory report index capability');
    }
  }

  late final Pointer<Void> _owner;
  late final int Function(
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
    int,
    double,
    int,
    int,
    int,
  )
  _header;
  late final int Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
    int,
  )
  _admit;
  late final void Function(Pointer<Void>) _close;

  (Pointer<Uint8>, int) _transport(Arena arena, Object? value) {
    final bytes = value is String ? utf8.encode(value) : const <int>[];
    final raw = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    raw.asTypedList(bytes.length).setAll(0, bytes);
    return (raw, bytes.length);
  }

  void admitManifest(Map manifest) => using((arena) {
    final fmt = _transport(arena, manifest['format']);
    final layout = _transport(arena, manifest['layout']);
    final version = manifest['version'];
    final reports = manifest['reports'];
    final arrivals = manifest['arrivalInstantsUtc'];
    // Structural types are simply encoded to bits at the FFI boundary; the
    // Rust header decides which fields and cardinalities are mandatory.
    final shapes =
        (reports is List ? 1 : 0) |
        (manifest['name'] is String ? 2 : 0) |
        (manifest['frameCount'] is int ? 4 : 0) |
        (manifest['omittedReports'] is int ? 8 : 0);
    final verdict = _header(
      fmt.$1,
      fmt.$2,
      layout.$1,
      layout.$2,
      version is num ? version.toDouble() : double.nan,
      shapes,
      reports is List ? reports.length : 0,
      arrivals is List ? arrivals.length : -1,
    );
    switch (verdict) {
      case 0:
        return;
      case 1:
        throw const FormatException('不是受支持的文件夹回放格式');
      case 2:
        throw const FormatException('回放报文数量无效');
      case 3:
        throw const FormatException('报文接收时间索引无效');
      default:
        throw StateError('Rust directory report header failed: $verdict');
    }
  });

  void admitRow(Object? row) => using((arena) {
    final file = _transport(arena, row is Map ? row['file'] : null);
    final digest = _transport(arena, row is Map ? row['sha256'] : null);
    final verdict = _admit(_owner, file.$1, file.$2, digest.$1, digest.$2);
    if (verdict == 4) throw const FormatException('报文文件索引无效');
    if (verdict != 0)
      throw StateError('Rust directory report index failed: $verdict');
  });

  void dispose() => _close(_owner);
}
