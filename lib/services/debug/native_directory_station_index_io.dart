import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../sources/native_station_core_library_io.dart';

// The active Dart directory iteration owns this Rust index and closes it on
// all exits. Directory enumeration and binding frame DTOs are host transport.
final class NativeDirectoryStationIndex {
  NativeDirectoryStationIndex() {
    try {
      final library = StationCoreLibrary.library;
      final open = library
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'rq_replay_directory_station_index_open',
          );
      _push = library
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
          >('rq_replay_directory_station_index_push');
      _count = library
          .lookupFunction<
            UintPtr Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('rq_replay_directory_station_index_count');
      _close = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('rq_replay_directory_station_index_close');
      _owner = open();
      if (_owner == nullptr)
        throw StateError('Rust directory station index unavailable');
    } on ArgumentError {
      throw StateError('Missing Rust directory station index capability');
    }
  }

  static const _outputBytes = 73;
  static const _kinds = [
    'nied',
    'snet',
    'kma',
    'cwa',
    'seisjs',
    'palert',
    'lpgm',
  ];
  late final Pointer<Void> _owner;
  late final int Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
    int,
  )
  _push;
  late final int Function(Pointer<Void>) _count;
  late final void Function(Pointer<Void>) _close;

  (int, String, String) push(String name) => using((arena) {
    final bytes = utf8.encode(name);
    final raw = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    raw.asTypedList(bytes.length).setAll(0, bytes);
    final output = arena<Uint8>(_outputBytes);
    final status = _push(_owner, raw, bytes.length, output, _outputBytes);
    if (status == 1) throw const FormatException('测站帧索引冲突');
    if (status == 2) {
      // Reproduce the host's original overflow diagnostic on the rejected
      // integer alone. Valid frames never take this Dart parsing path.
      int.parse(name.substring(0, name.indexOf('_')));
      throw const FormatException('测站帧索引冲突');
    }
    if (status != 0)
      throw StateError('Rust directory station index failed: $status');
    final data = output.asTypedList(_outputBytes);
    final kind = data[8];
    if (kind >= _kinds.length) throw StateError('Invalid Rust station kind');
    return (
      ByteData.sublistView(data).getInt64(0, Endian.little),
      _kinds[kind],
      ascii.decode(data.sublist(9)),
    );
  });

  int get count => _count(_owner);
  void dispose() => _close(_owner);
}
