import 'dart:async';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
const selected=false;
final class WebPrecipStationOwner {
 WebPrecipStationOwner(){throw UnsupportedError('Rust/Wasm precipitation station owner unavailable');}
 Future<Float64List?> fetch(DateTime time,Completer<void> abort,http.Client? injected)=>throw UnsupportedError('Rust/Wasm precipitation station owner unavailable');
 void close(){}
}
