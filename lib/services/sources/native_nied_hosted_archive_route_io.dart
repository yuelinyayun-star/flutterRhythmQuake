import 'dart:ffi';

import 'native_station_core_library_io.dart';

/// One instance per native hosted source generation.
final class NativeNiedHostedArchiveRoute implements Finalizable {
  NativeNiedHostedArchiveRoute() {
    if (!StationCoreLibrary.supported) {
      throw UnsupportedError('NIED Rust hosted archive route unavailable');
    }
    late final _Bindings api;
    try {
      api = _api;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required NIED Rust hosted archive ABI unavailable: $error',
      );
    }
    _handle = api.open();
    if (_handle == nullptr) {
      throw StateError('NIED Rust hosted archive owner unavailable');
    }
    _finalizer.attach(this, _handle, detach: this);
  }

  static final _api = _Bindings(StationCoreLibrary.library);
  static final _finalizer = NativeFinalizer(_api.closePointer);
  Pointer<Void> _handle = nullptr;

  // Observe returns replace-seed/clear-seed/persist bits from the owner.
  int observe({
    required int token,
    required DateTime? receipt,
    required bool hasDataTime,
    required bool empty,
    required bool transition,
    required bool recording,
  }) {
    return _step(
      0,
      token,
      receipt?.microsecondsSinceEpoch ?? 0,
      (receipt != null ? 1 : 0) |
          (hasDataTime ? 2 : 0) |
          (empty ? 4 : 0) |
          (transition ? 8 : 0) |
          (recording ? 16 : 0),
    );
  }

  int seed(DateTime now, {required bool currentSourceMatches}) =>
      _step(1, 0, now.microsecondsSinceEpoch, currentSourceMatches ? 1 : 0);

  int _step(int op, int token, int micros, int flags) {
    if (_handle == nullptr) {
      throw StateError('NIED Rust hosted archive owner closed');
    }
    final result = _api.step(_handle, op, token, micros, flags);
    if (result < 0) {
      throw StateError('NIED Rust hosted archive operation rejected');
    }
    return result;
  }

  void dispose() {
    if (_handle == nullptr) return;
    final handle = _handle;
    _handle = nullptr;
    _finalizer.detach(this);
    _api.close(handle);
  }
}

final class _Bindings {
  _Bindings(DynamicLibrary library)
    : open = library
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'rq_nied_hosted_archive_route_open_v1',
          ),
      closePointer = library
          .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
            'rq_nied_hosted_archive_route_close_v1',
          ),
      step = library
          .lookupFunction<
            Int64 Function(Pointer<Void>, Int32, Int64, Int64, Int32),
            int Function(Pointer<Void>, int, int, int, int)
          >('rq_nied_hosted_archive_route_step_v1');

  final Pointer<Void> Function() open;
  final Pointer<NativeFunction<Void Function(Pointer<Void>)>> closePointer;
  late final void Function(Pointer<Void>) close = closePointer.asFunction();
  final int Function(Pointer<Void>, int, int, int, int) step;
}
