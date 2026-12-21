import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'native_station_core_library_io.dart';
bool get selected => const bool.fromEnvironment('RQ_GFS_WIND_RUST_CANDIDATE', defaultValue: true) && StationCoreLibrary.supported;
final _wire=StationCoreLibrary.library.lookupFunction<
 IntPtr Function(Uint8,Pointer<Uint8>,Size,Pointer<Uint8>,Size),
 int Function(int,Pointer<Uint8>,int,Pointer<Uint8>,int)>('rq_gfs_wind_source_v1');
void requireAbi(){ _wire; }
dynamic run(int op,Object? value)=>using((arena){
 final b=utf8.encode(jsonEncode(value));final p=arena<Uint8>(b.length);
 p.asTypedList(b.length).setAll(0,b);
 final n=_wire(op,p,b.length,nullptr,0);if(n<=0)throw StateError('GFS wind ABI rejected input');
 final out=arena<Uint8>(n);if(_wire(op,p,b.length,out,n)!=n)throw StateError('GFS wind ABI output length changed');
 final result=jsonDecode(utf8.decode(out.asTypedList(n))) as Map;
 if(result['error']!=null)throw FormatException(result['error'] as String);
 return result['data'];
});