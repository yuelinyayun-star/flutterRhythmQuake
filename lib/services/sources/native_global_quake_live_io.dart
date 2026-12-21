import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';
import 'global_quake_first_report_filter.dart';

abstract final class NativeGlobalQuakeLive {
  static bool get supported =>
      (Platform.isWindows || Platform.isAndroid) && StationCoreLibrary.supported;
  static const _windowsSelected = bool.fromEnvironment(
    'RQ_GLOBAL_QUAKE_LIVE_PROJECTION_RUST_CANDIDATE',
    defaultValue: true,
  );
  static const _androidSelected = bool.fromEnvironment(
    'RQ_ANDROID_GLOBAL_QUAKE_LIVE_PROJECTION_CANDIDATE',
    defaultValue: true,
  );

  // These are product-projection flags only; they do not select a socket or
  // Java stream decoder. Android uses its existing decoder and TCP transport.
  static bool get selected => Platform.isAndroid
      ? _androidSelected
      : Platform.isWindows && _windowsSelected;

  static final _wire = StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
    int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)
  >('rq_global_quake_live_projection_v1');

  static void requireAbi() {
    try { _wire; GlobalQuakeNativeFirstReports.requireAbi(); } on ArgumentError {
      throw StateError('Required native GlobalQuake live projection ABI unavailable');
    }
  }

  static Object? command(String op, Map<String,Object?> args) => using((arena) {
    final bytes = JsonUtf8Encoder().convert({'op':op, ...args});
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final len = _wire(input,bytes.length,nullptr,0);
    if (len < 2) throw StateError('Native GlobalQuake live projection rejected input');
    final output = arena<Uint8>(len);
    if (_wire(input,bytes.length,output,len) != len) {
      throw StateError('Native GlobalQuake live projection output size changed');
    }
    return jsonDecode(utf8.decode(output.asTypedList(len)));
  });
}


final class GlobalQuakeNativeFirstReports implements Finalizable {
  static final _open = StationCoreLibrary.library.lookupFunction<
    Pointer<Void> Function(),Pointer<Void> Function()
  >('rq_global_quake_live_first_open');
  static final _closePointer = StationCoreLibrary.library
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_global_quake_live_first_close');
  static final _close = _closePointer.asFunction<void Function(Pointer<Void>)>();
  static final _configure = StationCoreLibrary.library.lookupFunction<
    Void Function(Pointer<Void>,Double),void Function(Pointer<Void>,double)
  >('rq_global_quake_live_first_configure');
  static final _decide = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Pointer<Void>,Pointer<Uint8>,Size,Double,Pointer<Double>),
    int Function(Pointer<Void>,Pointer<Uint8>,int,double,Pointer<Double>)
  >('rq_global_quake_live_first_decide');
  static final _finalizer = NativeFinalizer(_closePointer);

  static void requireAbi() {_open; _close; _configure; _decide;}

  GlobalQuakeNativeFirstReports(double threshold) {
    _owner = _open();
    if (_owner == nullptr) throw StateError('Missing GlobalQuake first report owner');
    _finalizer.attach(this,_owner,detach:this);
    configure(threshold);
  }

  Pointer<Void> _owner = nullptr;
  void configure(double threshold) => _configure(_owner,threshold);
  GlobalQuakeFirstReportDecision evaluate(String eventId, double magnitude) =>
      using((arena) {
        final id = utf8.encode(eventId);
        final key = arena<Uint8>(id.length);
        key.asTypedList(id.length).setAll(0,id);
        final first = arena<Double>();
        final flags = _decide(_owner,key,id.length,magnitude,first);
        if (flags>3) throw StateError('GlobalQuake live first report rejected identity');
        return GlobalQuakeFirstReportDecision(
          firstMagnitude:first.value, allowed:(flags & 1) != 0,
          isFirstReceivedReport:(flags & 2) != 0,
        );
      });
  void dispose(){
    if (_owner==nullptr) return;
    final owner = _owner;
    _owner = nullptr;
    _finalizer.detach(this);
    _close(owner);
  }
}
