import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeUsgsCmtTensor {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_USGS_CMT_TENSOR_RUST_CANDIDATE',
  );
  static final _select = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Pointer<Uint8>, Size),
        int Function(Pointer<Uint8>, int)
      >('rq_usgs_cmt_tensor_policy_v1');

  static const lifecycleSelectedByBuild = bool.fromEnvironment(
    'RQ_USGS_CMT_LIFECYCLE_RUST_CANDIDATE',
  );
  static final _policy = StationCoreLibrary.library.lookupFunction<
      Int64 Function(Uint8, Int64, Int64),
      int Function(int, int, int)>('rq_usgs_cmt_lifecycle_v1');

  static void requireLifecycleAbi() {
    try {
      _policy;
    } on ArgumentError catch (error) {
      throw StateError('Required Rust USGS CMT lifecycle ABI unavailable: $error');
    }
  }

  static int lifecycle(int phase, int a, [int b = 0]) {
    final decision = _policy(phase, a, b);
    if (decision < 0) throw StateError('USGS CMT lifecycle rejected phase $phase');
    return decision;
  }

  static void requireAbi() {
    try {
      _select;
    } on ArgumentError catch (error) {
      throw StateError('Required Rust USGS CMT tensor ABI unavailable: $error');
    }
  }

  static (int, String)? choose(List<Object?> tensors) => using((arena) {
    final payload = JsonUtf8Encoder().convert(tensors);
    final buffer = arena<Uint8>(payload.length);
    buffer.asTypedList(payload.length).setAll(0, payload);
    final key = _select(buffer, payload.length);
    if (key == -1) return null;
    if (key < 0 || (key ~/ 2) >= tensors.length) {
      throw const FormatException('USGS CMT malformed moment-tensor product');
    }
    return (key ~/ 2, key.isOdd ? 'reviewed' : 'automatic');
  });
}
