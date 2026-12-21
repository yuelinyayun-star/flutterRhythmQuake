import 'dart:ffi';
import 'native_station_core_library_io.dart';
bool get selected => const bool.fromEnvironment('RQ_CMA_PRECIP_STATION_RUST_CANDIDATE', defaultValue: true) && StationCoreLibrary.supported;
final _call=StationCoreLibrary.library.lookupFunction<
    Int64 Function(Uint8, Int64, Int64, Int64, Int64),
    int Function(int, int, int, int, int)>('rq_cma_precip_station_policy_v1');
int policy(int op, [int a=0,int b=0,int c=0,int d=0]) => _call(op,a,b,c,d);
void requireAbi() {
  StationCoreLibrary.library.lookup<NativeFunction<Void Function()>>(
    'rq_weather_precipitation_stations',
  );
  if (policy(0) != 1) throw StateError('CMA station precipitation ABI mismatch');
}
