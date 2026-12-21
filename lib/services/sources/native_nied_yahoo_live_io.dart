import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeNiedYahooLive {
  static bool get supported => (Platform.isWindows || (Platform.isAndroid && const bool.fromEnvironment('RQ_ANDROID_STATION_SOURCE_HTTP_CANDIDATE', defaultValue: true))) && StationCoreLibrary.supported;
  static const selected = bool.fromEnvironment('RQ_NIED_YAHOO_LIVE_RUST_CANDIDATE', defaultValue: true);

  static final _wire = StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
    int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)
  >('rq_nied_yahoo_live_v1');

  static void requireAbi() {
    try { _wire; } on ArgumentError {
      throw StateError('Required native NIED Yahoo live API ABI unavailable');
    }
  }

  static Object? command(String op, Map<String,Object?> args) => using((arena) {
    final bytes = JsonUtf8Encoder().convert({'op':op, ...args});
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final len = _wire(input,bytes.length,nullptr,0);
    if (len < 2) throw StateError('Native NIED Yahoo live API rejected input');
    final output = arena<Uint8>(len);
    if (_wire(input,bytes.length,output,len) != len) {
      throw StateError('Native NIED Yahoo live API output size changed');
    }
    return jsonDecode(utf8.decode(output.asTypedList(len)));
  });
}
