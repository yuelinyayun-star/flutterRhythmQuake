import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'native_station_core_library_io.dart';
bool get selected => const bool.fromEnvironment('RQ_JMA_VOLCANO_MAP_HTTP_RUST_CANDIDATE', defaultValue: true) && StationCoreLibrary.supported;
final _request=StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Uint8,Pointer<Uint8>,Size),
    int Function(int,Pointer<Uint8>,int)>('rq_jma_volcano_map_http_request_v1');
final _policy=StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8,Int32),int Function(int,int)>('rq_jma_volcano_map_http_policy_v1');
void requireAbi() {
  _request;
  if (_policy(0,0)!=1) throw StateError('JMA VolcanoMap HTTP ABI mismatch');
}
bool statusOk(int status) => _policy(1,status)==1;
List<dynamic> request(int product) => using((arena){
  final len=_request(product,nullptr,0);
  if(len<=0) throw StateError('JMA VolcanoMap HTTP invalid product');
  final out=arena<Uint8>(len);
  if(_request(product,out,len)!=len) throw StateError('JMA VolcanoMap HTTP request length changed');
  return jsonDecode(utf8.decode(out.asTypedList(len))) as List<dynamic>;
});
