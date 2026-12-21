import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'package:http/http.dart' as http;

@JS('__rqPrecipStationWasm')
external _Bridge? get _installed;
extension type _Bridge(JSObject _) implements JSObject { external _Owner createFetchOwner(); }
extension type _Owner(JSObject _) implements JSObject {
 external JSPromise<JSFloat64Array?> fetch(int ms,JSPromise aborted,JSFunction timeout,JSFunction? injected);
 external void close();
}
extension type _Sink(JSObject _) implements JSObject {
 external bool admit(int status,int length);
 external bool chunk(JSUint8Array data);
 external void end();
 external void fail();
}
const selected=true;

final class WebPrecipStationOwner {
  WebPrecipStationOwner() : _owner=(_installed ??
      (throw UnsupportedError('Rust/Wasm precipitation station owner unavailable'))).createFetchOwner();
  final _Owner _owner;
  Future<Float64List?> fetch(DateTime time,Completer<void> abort,http.Client? injected) async{
    // Preserve explicitly injected package:http transports (tests/embedders) without forking policy.
    final pump = injected==null ? null : ((String url,_Sink sink) {
      return _pump(injected,url,sink,abort).toJS;
    }).toJS;
    final stopped=abort.future.then<JSAny?>((_)=>null).toJS;
    final v=await _owner.fetch(time.millisecondsSinceEpoch,stopped,
      (() {if(!abort.isCompleted)abort.complete();}).toJS,pump).toDart;
    return v?.toDart;
  }
  static Future<void> _pump(http.Client client,String url,_Sink sink,Completer<void> abort) async {
    try {
      final response=await client.send(http.AbortableRequest('GET',Uri.parse(url),abortTrigger:abort.future));
      if(!sink.admit(response.statusCode,response.contentLength??0)){await response.stream.listen(null).cancel();return;}
      await for(final chunk in response.stream){if(!sink.chunk(Uint8List.fromList(chunk).toJS))return;}
      sink.end();
    } on http.ClientException {sink.fail();} on FormatException {sink.fail();}
  }
  void close()=>_owner.close();
}
