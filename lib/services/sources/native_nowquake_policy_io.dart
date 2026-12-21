import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'dart:io';
import 'native_station_core_library_io.dart';

abstract final class NativeNowquakePolicy {
  static bool get enabled =>
      StationCoreLibrary.supported &&
      ((Platform.isWindows &&
              const bool.fromEnvironment('RQ_NOWQUAKE_POLICY_RUST_CANDIDATE', defaultValue: true)) ||
          (Platform.isAndroid &&
              const bool.fromEnvironment('RQ_NOWQUAKE_POLICY_ANDROID_RUST_CANDIDATE', defaultValue: true)));
  static final _apply = StationCoreLibrary.library
    .lookupFunction<Int64 Function(Uint8, Int64, Int64), int Function(int, int, int)>(
      'rq_nowquake_api_policy_v1');
  static final _summary = StationCoreLibrary.library.lookupFunction<
      IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, IntPtr, Pointer<Uint8>, Size),
      int Function(Pointer<Uint8>, int, Pointer<Uint8>, int, Pointer<Uint8>, int)>(
    'rq_nowquake_summary_name_v1');
  static final _maximum = StationCoreLibrary.library.lookupFunction<
      Double Function(Pointer<Double>, Size), double Function(Pointer<Double>, int)>(
    'rq_nowquake_station_max_v1');

  static String summaryName(String location, String? magnitude) => using((arena) {
    final a = utf8.encode(location);
    final b = utf8.encode(magnitude ?? '');
    final left = arena<Uint8>(a.length + 1);
    final right = arena<Uint8>(b.length + 1);
    left.asTypedList(a.length).setAll(0, a);
    right.asTypedList(b.length).setAll(0, b);
    final n = a.length + b.length + 64;
    final out = arena<Uint8>(n);
    final len = _summary(left, a.length, right, magnitude == null ? -1 : b.length, out, n);
    if (len < 0 || len > n) throw StateError('Invalid NowQuake summary length');
    return utf8.decode(out.asTypedList(len));
  });

  static double? maximum(List<double> values) => using((arena) {
    final data = arena<Double>(values.length + 1);
    data.asTypedList(values.length).setAll(0, values);
    final value = _maximum(data, values.length);
    return value.isNaN ? null : value;
  });

  static final _admitPacket = StationCoreLibrary.library.lookupFunction<
      Uint8 Function(Uint8, Pointer<Double>, Size),
      int Function(int, Pointer<Double>, int)>('rq_nowquake_packet_admission_v1');

  static bool admitsPacket(bool idPresent, List<double> coordinates) =>
      using((arena) {
        final data = arena<Double>(coordinates.length + 1);
        data.asTypedList(coordinates.length).setAll(0, coordinates);
        return _admitPacket(idPresent ? 1 : 0, data, coordinates.length) == 1;
      });

  static void requireAbi() {
    if (!enabled) return;
    try {
      _summary;
      _maximum;
      _admitPacket;
      if (_apply(10, 0, 0) != 262143) throw StateError('Required NowQuake station aliases unavailable');
      if (_apply(255, 0, 0) != 1) throw StateError('Invalid NowQuake policy version');
    } on ArgumentError catch (error) {
      throw StateError('Required native NowQuake policy ABI unavailable: $error');
    }
  }
  static int apply(int op, int a, int b) => _apply(op, a, b);
}
