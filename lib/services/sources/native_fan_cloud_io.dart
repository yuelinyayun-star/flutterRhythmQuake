import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'native_station_core_library_io.dart';

bool get selected => const bool.fromEnvironment('RQ_FAN_SATELLITE_RUST_CANDIDATE', defaultValue: true) && StationCoreLibrary.supported;
final _frame = StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
    int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)>('rq_fan_cloud_frame_v1');
final _policy = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Uint8, Int64, Int64),
    int Function(int, int, int)>('rq_fan_cloud_policy_v1');
int policy(int op, [int a = 0, int b = 0]) => _policy(op, a, b);
void requireAbi() {
  _frame;
  if (policy(0) != 1) throw StateError('FAN cloud policy ABI mismatch');
}
List<dynamic>? frame(List<int> bytes) => using((arena) {
  final input = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
  input.asTypedList(bytes.length).setAll(0, bytes);
  final len = _frame(input, bytes.length, nullptr, 0);
  if (len <= 0) throw StateError('FAN cloud policy rejected input');
  final out = arena<Uint8>(len);
  if (_frame(input, bytes.length, out, len) != len) throw StateError('FAN cloud policy changed output');
  return jsonDecode(utf8.decode(out.asTypedList(len))) as List<dynamic>?;
});
