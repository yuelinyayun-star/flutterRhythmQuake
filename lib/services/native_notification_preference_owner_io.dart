import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

final class NativeNotificationPreferenceOwner implements Finalizable {
  static bool get androidHost => Platform.isAndroid;
  NativeNotificationPreferenceOwner._(this._owner) {
    _finalizer.attach(this, _owner, detach: this);
  }

  final Pointer<Void> _owner;
  bool _closed = false;

  static NativeNotificationPreferenceOwner? open({bool windowsOnly = true}) {
    if ((windowsOnly && !Platform.isWindows) || !StationCoreLibrary.supported)
      return null;
    if (windowsOnly) {
      for (final symbol in const [
        'rq_notification_preference_open_v1',
        'rq_notification_preference_close_v1',
        'rq_notification_preference_apply_v1',
        'rq_notification_preference_free_v1',
      ]) {
        if (!_lib.providesSymbol(symbol)) {
          throw StateError(
            'Windows Rust notification preference ABI lacks $symbol',
          );
        }
      }
    }
    final pointer = _open();
    if (pointer == nullptr)
      throw StateError('Cannot start notification preferences');
    return NativeNotificationPreferenceOwner._(pointer);
  }

  static final _lib = StationCoreLibrary.library;
  static final _open = _lib
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_notification_preference_open_v1',
      );
  static final _closePtr = _lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_notification_preference_close_v1',
      );
  static final _close = _closePtr.asFunction<void Function(Pointer<Void>)>();
  static final _finalizer = NativeFinalizer(_closePtr);
  static final _apply = _lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_notification_preference_apply_v1');
  static final _free = _lib
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_notification_preference_free_v1');

  Map<String, dynamic> apply(Map<String, dynamic> message) {
    if (_closed) throw StateError('notification preferences closed');
    final bytes = JsonUtf8Encoder().convert(message);
    return using((arena) {
      final input = arena<Uint8>(bytes.length);
      final length = arena<Size>();
      input.asTypedList(bytes.length).setAll(0, bytes);
      final output = _apply(_owner, input, bytes.length, length);
      if (output == nullptr)
        throw StateError('notification preferences request failed');
      try {
        final response = jsonDecode(
          utf8.decode(output.asTypedList(length.value)),
        ) as Map<String, dynamic>;
        if (response['error'] != null)
          throw StateError(response['error'].toString());
        return response;
      } finally {
        _free(output, length.value);
      }
    });
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    _finalizer.detach(this);
    _close(_owner);
  }
}
