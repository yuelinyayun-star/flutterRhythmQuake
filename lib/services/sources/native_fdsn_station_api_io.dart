import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

typedef _Clock = Int64 Function(Pointer<Uint8>, Size);
const _noDate = -0x8000000000000000;

int _clock(Pointer<Uint8> data, int size) {
  if (data == nullptr) return DateTime.now().microsecondsSinceEpoch;
  final text = utf8.decode(data.asTypedList(size));
  if (text.startsWith('\u0000U')) {
    final time = DateTime.tryParse(text.substring(2));
    return time?.isUtc == true ? time!.microsecondsSinceEpoch : _noDate;
  }
  if (text.startsWith('\u0000S')) {
    final keys = (jsonDecode(text.substring(2)) as List<dynamic>).cast<int>();
    final order = List<int>.generate(keys.length, (i) => i)
      ..sort((a, b) => keys[b].compareTo(keys[a]));
    return order.first;
  }
  return DateTime.tryParse(
        text.endsWith('Z') ? text : '${text}Z',
      )?.microsecondsSinceEpoch ??
      _noDate;
}

abstract final class NativeFdsnStationApi {
  static bool get selected =>
      const bool.fromEnvironment('RQ_NATIVE_FDSN_STATION_API', defaultValue: true) &&
      StationCoreLibrary.supported;

  static final _api = StationCoreLibrary.library
      .lookupFunction<
        Pointer<Uint8> Function(
          Int32,
          Pointer<Uint8>,
          Size,
          Pointer<NativeFunction<_Clock>>,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          int,
          Pointer<Uint8>,
          int,
          Pointer<NativeFunction<_Clock>>,
          Pointer<Size>,
        )
      >('rq_fdsn_station_api_v1');
  static final _free = StationCoreLibrary.library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_fdsn_station_free_v1');
  static final _gate = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Int32, Int64, Int64, Int64),
        int Function(int, int, int, int)
      >('rq_fdsn_station_gate_v1');

  static void requireAbi() {
    try {
      _api;
      _free;
      _gate;
    } on ArgumentError catch (error) {
      throw StateError('Required Rust FDSN ABI unavailable: $error');
    }
  }

  static bool gate(int op, int a, [int b = 0, int c = 0]) =>
      _gate(op, a, b, c) == 1;

  static List<dynamic> transform(int mode, String input) => using((arena) {
    final bytes = utf8.encode(input);
    final data = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    final length = arena<Size>();
    final result = _api(
      mode,
      data,
      bytes.length,
      Pointer.fromFunction<_Clock>(_clock, _noDate),
      length,
    );
    if (result == nullptr)
      throw const FormatException('Rust FDSN response rejected');
    try {
      return jsonDecode(utf8.decode(result.asTypedList(length.value)))
          as List<dynamic>;
    } finally {
      _free(result, length.value);
    }
  });
}
