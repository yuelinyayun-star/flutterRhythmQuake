import 'dart:js_interop';
import 'dart:typed_data';
@JS('__rqCwaTownship')
external _Host? get _host;
extension type _Host(JSObject _) implements JSObject{
 external JSString names();
 external JSUint8Array? predict(JSNumber m,JSNumber z,JSNumber lat,JSNumber lng,JSNumber adj,JSString warning);
}
bool get ownsTownshipForecast=>true;
_Host get _ready=>_host??(throw StateError('Rust/Wasm CWA forecast owner not initialized'));
String townshipNames()=>_ready.names().toDart;
Uint8List? townshipForecast(double m,double z,double lat,double lng,double adj,String warn,int cap){
 final bytes=_ready.predict(m.toJS,z.toJS,lat.toJS,lng.toJS,adj.toJS,warn.toJS)?.toDart;
 if(bytes!=null && bytes.length!=cap)throw StateError('Incorrect Rust/Wasm CWA frame length');
 return bytes;
}
