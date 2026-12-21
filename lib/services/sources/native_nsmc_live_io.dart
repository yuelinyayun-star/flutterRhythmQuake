import 'dart:typed_data';
import '../native_weather_playback_catalog.dart';
import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'native_station_core_library_io.dart';

bool get selected => const bool.fromEnvironment('RQ_NSMC_LIVE_RUST_CANDIDATE', defaultValue: true) && StationCoreLibrary.supported;
final _frame = StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Uint8, Pointer<Uint8>, Size, Pointer<Uint8>, Size),
    int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)>('rq_nsmc_live_api_v1');
final _policy = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Uint8, Int64, Int64),
    int Function(int, int, int)>('rq_nsmc_live_policy_v1');
int policy(int op, [int a = 0, int b = 0]) => _policy(op, a, b);
void requireAbi() {
  _frame;
  final lib = StationCoreLibrary.library;
  for (final symbol in const [
    'rq_weather_playback_catalog', 'rq_weather_playback_free',
    'rq_nsmc_tile_bounds', 'rq_nsmc_project', 'rq_nsmc_project_free',
  ]) {
    lib.lookup<NativeFunction<Void Function()>>(symbol);
  }
  if (policy(0) != 1) throw StateError('NSMC live policy ABI mismatch');
}
dynamic plan(int op, [String text = '']) => using((arena) {
  final bytes = utf8.encode(text);
  final input = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
  input.asTypedList(bytes.length).setAll(0, bytes);
  final len = _frame(op, input, bytes.length, nullptr, 0);
  if (len <= 0) throw StateError('NSMC live policy rejected input');
  final out = arena<Uint8>(len);
  if (_frame(op, input, bytes.length, out, len) != len) throw StateError('NSMC live policy changed output');
  return jsonDecode(utf8.decode(out.asTypedList(len)));
});

List<Map<String, dynamic>> catalog(List<int> bytes) => NativeWeatherPlaybackCatalog.parse(4, Uint8List.fromList(bytes));
