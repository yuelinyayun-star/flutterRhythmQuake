import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';

import '../sources/native_station_core_library_io.dart';

abstract final class NativeLegacyReplayRuntime {
  static bool get androidHost => Platform.isAndroid;
  static bool get supported => StationCoreLibrary.supported;
  static const selected = bool.fromEnvironment('RQ_LEGACY_REPLAY_RUNTIME_RUST_CANDIDATE');

  static final _wire = StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
    int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)
  >('rq_legacy_replay_runtime_v1');

  static void requireAbi() {
    try { _wire; } on ArgumentError {
      throw StateError('Required native legacy replay runtime ABI unavailable');
    }
  }

  static void requireSymbols(List<String> names) {
    final library = StationCoreLibrary.library;
    for (final name in names) {
      try {
        library.lookup<Void>(name);
      } on ArgumentError {
        throw StateError('Required native legacy replay capability unavailable: $name');
      }
    }
  }

  static Object? command(String op, Map<String,Object?> args) => using((arena) {
    final bytes = JsonUtf8Encoder().convert({'op':op, ...args});
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final len = _wire(input,bytes.length,nullptr,0);
    // stationChoice/endIndex can return a one-byte JSON integer.
    if (len < 1) throw StateError('Native legacy replay runtime rejected input');
    final output = arena<Uint8>(len);
    if (_wire(input,bytes.length,output,len) != len) {
      throw StateError('Native legacy replay runtime output size changed');
    }
    return jsonDecode(utf8.decode(output.asTypedList(len)));
  });
}
