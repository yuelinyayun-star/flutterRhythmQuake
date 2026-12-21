import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'native_station_core_library_io.dart';
bool get selected => const bool.fromEnvironment('RQ_GLOBAL_TEMPERATURE_TILE_RUST_CANDIDATE', defaultValue: true) && StationCoreLibrary.supported;
final _plan=StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Int64,Pointer<Uint8>,Size),
    int Function(int,Pointer<Uint8>,int)>('rq_global_temperature_tile_plan_v1');
List<dynamic> plan(int us) => using((arena){
  final n=_plan(us,nullptr,0);
  if(n<=0) throw StateError('Global temperature tile plan failed');
  final output=arena<Uint8>(n);
  if(_plan(us,output,n)!=n) throw StateError('Global temperature tile plan length changed');
  return jsonDecode(utf8.decode(output.asTypedList(n))) as List<dynamic>;
});
