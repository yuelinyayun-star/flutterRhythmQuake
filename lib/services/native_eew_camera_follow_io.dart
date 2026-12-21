import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

final class NativeEewCameraFollowGate implements Finalizable {
  NativeEewCameraFollowGate() : _handle = _create() {
    if (_handle == nullptr) {
      throw StateError('Unable to create Rust camera follow gate');
    }
    _finalizer.attach(this, _handle);
  }
  final Pointer<Void> _handle;

  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static DynamicLibrary get _library => StationCoreLibrary.library;
  static String? _unavailableReason;
  static String? get unavailableReason => _unavailableReason;

  static final bool available = _check();
  static bool _check() {
    try {
      const exports = [
        'rq_eew_camera_follow_open',
        'rq_eew_camera_follow_close',
        'rq_eew_camera_follow_sync',
        'rq_eew_camera_follow_note_zoom',
        'rq_eew_camera_follow_released',
        'rq_eew_camera_focus_single',
      ];
      for (final symbol in exports) {
        if (!_library.providesSymbol(symbol)) {
          throw StateError(
            'Station-core ABI 1 is missing the camera follow capability ($symbol)',
          );
        }
      }
      return true;
    } on StateError catch (error) {
      _unavailableReason = error.message;
      // A mismatched DLL keeps epicenter framing but does not run old follow.
      // Package startup continues with the existing event owner.
      return false;
    }
  }

  static final _create = _library
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_eew_camera_follow_open',
      );
  static final _finalizer = NativeFinalizer(
    _library.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
      'rq_eew_camera_follow_close',
    ),
  );
  static final _sync = _library
      .lookupFunction<
        Uint8 Function(Pointer<Void>, Pointer<Uint8>, Size, Int64),
        int Function(Pointer<Void>, Pointer<Uint8>, int, int)
      >('rq_eew_camera_follow_sync');
  static final _note = _library
      .lookupFunction<
        Void Function(Pointer<Void>, Double, Double, Int64),
        void Function(Pointer<Void>, double, double, int)
      >('rq_eew_camera_follow_note_zoom');
  static final _released = _library
      .lookupFunction<
        Uint8 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('rq_eew_camera_follow_released');
  static final _pick = _library
      .lookupFunction<Uint8 Function(Uint8, Uint8), int Function(int, int)>(
        'rq_eew_camera_focus_single',
      );

  bool get released => _released(_handle) != 0;
  bool syncEvents(Iterable<String> keys, DateTime now) => using((arena) {
    final wire = utf8.encode(
      jsonEncode([for (final key in keys) key.codeUnits]),
    );
    final bytes = arena<Uint8>(wire.length);
    bytes.asTypedList(wire.length).setAll(0, wire);
    final result = _sync(
      _handle,
      bytes,
      wire.length,
      now.microsecondsSinceEpoch,
    );
    if (result > 1) throw StateError('Invalid Rust camera follow keys');
    return result != 0;
  });

  void noteTargetZoom(double target, double minimum, DateTime now) =>
      _note(_handle, target, minimum, now.microsecondsSinceEpoch);

  static bool focusSingle(bool split, bool selected) =>
      _pick(split ? 1 : 0, selected ? 1 : 0) != 0;
}
