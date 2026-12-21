import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import 'sources/native_station_core_library_io.dart';

typedef _Resolve = int Function(
  Pointer<Uint8>,
  int,
  int,
  int,
  int,
  int,
  double,
  double,
);

class NativeSasmexStateMask {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static String? _unavailableReason;
  static String? get unavailableReason => _unavailableReason;
  static final _Resolve? _resolve = _open();

  static _Resolve? _open() {
    try {
      const symbol = 'rq_sasmex_state_mask_at';
      final library = StationCoreLibrary.library;
      if (!library.providesSymbol(symbol)) {
        throw StateError(
          'Station-core ABI 1 is missing the SASMEX state mask capability ($symbol)',
        );
      }
      return library.lookupFunction<
        Int32 Function(
          Pointer<Uint8>,
          Size,
          Uint8,
          Int64,
          Int64,
          Int64,
          Double,
          Double,
        ),
        _Resolve
      >(symbol);
    } on StateError catch (error) {
      _unavailableReason = error.message;
      debugPrint('Rust SASMEX state mask disabled: $error');
      return null;
    }
  }

  static ({int index, bool severe})? at({
    required Map<String, Object?> names,
    required int flags,
    required int nowUs,
    required int? originUs,
    required int replayOffsetUs,
    required double? lat,
    required double? lng,
  }) {
    final resolve = _resolve;
    if (resolve == null) return null;
    final wire = utf8.encode(jsonEncode(names));
    final selection = using((arena) {
      final data = arena<Uint8>(wire.length);
      data.asTypedList(wire.length).setAll(0, wire);
      return resolve(
        data,
        wire.length,
        flags,
        nowUs,
        originUs ?? (-9223372036854775807 - 1),
        replayOffsetUs,
        lat ?? double.nan,
        lng ?? double.nan,
      );
    });
    if (selection == 0) return null;
    if (selection < 0 || (selection & ~0x1ff) != 0 || (selection & 0xff) == 0) {
      throw StateError('Invalid Rust SASMEX state mask');
    }
    return (index: (selection & 0xff) - 1, severe: selection & 0x100 != 0);
  }
}
