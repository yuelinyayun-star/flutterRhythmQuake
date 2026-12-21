import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeSnetStationApi {
  static bool get supported => StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_NATIVE_SNET_STATION_API',
    defaultValue: true,
  );
  static final _target = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int)
      >('rq_snet_target_decision_v1');
  static final _decision = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(Int32, Int64, Int64),
        int Function(int, int, int)
      >('rq_snet_poll_decision_v1');
  static final _project = StationCoreLibrary.library
      .lookupFunction<
        Int32 Function(
          Pointer<Uint8>,
          Pointer<Uint8>,
          Pointer<Int32>,
          Size,
          Pointer<Double>,
        ),
        int Function(
          Pointer<Uint8>,
          Pointer<Uint8>,
          Pointer<Int32>,
          int,
          Pointer<Double>,
        )
      >('rq_snet_project_tiles_v1');

  static void requireAbi() {
    try {
      _target;
      _decision;
      _project;
    } on ArgumentError catch (error) {
      throw StateError('Required Rust S-net station ABI unavailable: $error');
    }
  }

  static int targetDecision(Object? value, String? base, String? valid) =>
      using((arena) {
        final bytes = JsonUtf8Encoder().convert([value, base, valid]);
        final data = arena<Uint8>(bytes.length);
        data.asTypedList(bytes.length).setAll(0, bytes);
        return _target(data, bytes.length);
      });
  static int decide(int op, int a, [int b = 0]) => _decision(op, a, b);
  static Float64List project(Uint8List a, Uint8List b, Int32List xy) =>
      using((arena) {
        const tileBytes = 256 * 256 * 4;
        if (a.length < tileBytes || b.length < tileBytes || xy.length.isOdd) {
          throw const FormatException('Invalid S-net tile data');
        }
        final n = arena<Uint8>(tileBytes);
        final s = arena<Uint8>(tileBytes);
        n.asTypedList(tileBytes).setRange(0, tileBytes, a);
        s.asTypedList(tileBytes).setRange(0, tileBytes, b);
        final pos = arena<Int32>(xy.length);
        pos.asTypedList(xy.length).setAll(0, xy);
        final out = arena<Double>(xy.length);
        if (_project(n, s, pos, xy.length ~/ 2, out) != 0) {
          throw StateError('S-net tile projection rejected');
        }
        return Float64List.fromList(out.asTypedList(xy.length));
      });
}
