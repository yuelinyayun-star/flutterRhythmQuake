import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'native_station_core_library_io.dart';

final class LocalAlertPort implements Finalizable {
  LocalAlertPort() {
    final bindings = _functions;
    _handle = bindings.open();
    if (_handle == nullptr)
      throw StateError('Rust local China weather owner unavailable');
    bindings.finalizer.attach(this, _handle, detach: this);
  }
  static final _functions = _Functions();
  late final Pointer<Void> _handle;
  String command(Uint8List bytes) {
    final b = _functions;
    final input = b.reserve(_handle, bytes.length);
    if (input == nullptr)
      throw StateError('Rust local alert buffer unavailable');
    input.asTypedList(bytes.length).setAll(0, bytes);
    final out = b.dispatch(_handle);
    final n = b.length(_handle);
    if (out == nullptr || n == 0)
      throw StateError('Rust local alert command rejected');
    return utf8.decode(out.asTypedList(n));
  }
}

final class _Functions {
  _Functions() {
    final bound = [open, reserve, dispatch, length, finalizer];
    assert(bound.length == 5);
  }
  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_china_local_alert_open',
      );
  late final reserve = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>, Size),
        Pointer<Uint8> Function(Pointer<Void>, int)
      >('rq_china_local_alert_reserve');
  late final dispatch = lib
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>),
        Pointer<Uint8> Function(Pointer<Void>)
      >('rq_china_local_alert_dispatch');
  late final length = lib
      .lookupFunction<
        Size Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('rq_china_local_alert_output_len');
  late final finalizer = NativeFinalizer(
    lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
      'rq_china_local_alert_close',
    ),
  );
}
