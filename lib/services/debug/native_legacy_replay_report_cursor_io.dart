import 'dart:ffi';

import '../sources/native_station_core_library_io.dart';

final class NativeLegacyReplayReportCursor implements Finalizable {
  NativeLegacyReplayReportCursor(int count, bool manual) {
    try {
      final lib = StationCoreLibrary.library;
      final create = lib
          .lookupFunction<
            Pointer<Void> Function(Uint64, Uint8),
            Pointer<Void> Function(int, int)
          >('rq_legacy_replay_report_cursor_open');
      _step = lib
          .lookupFunction<
            Uint64 Function(Pointer<Void>, Uint8),
            int Function(Pointer<Void>, int)
          >('rq_legacy_replay_report_cursor_step');
      final close = lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_legacy_replay_report_cursor_close',
      );
      _close = close.asFunction();
      _finalizer = NativeFinalizer(close);
      _owner = create(count, manual ? 1 : 0);
      if (_owner == nullptr)
        throw StateError('Rust legacy replay report cursor unavailable');
      _finalizer.attach(this, _owner, detach: this);
    } on ArgumentError {
      throw StateError('Missing Rust legacy replay report cursor capability');
    }
  }

  Pointer<Void> _owner = nullptr;
  late final int Function(Pointer<Void>, int) _step;
  late final void Function(Pointer<Void>) _close;
  late final NativeFinalizer _finalizer;

  int _call(int op) {
    final owner = _owner;
    if (owner == nullptr)
      throw StateError('Rust legacy replay report cursor closed');
    return _step(owner, op);
  }

  bool beginRead() => _call(0) == 1;
  void endRead() {
    // When stop/dispose raced an async loader, its old finally has no active
    // state left to release. Never call through a freed owner.
    if (_owner != nullptr) _call(1);
  }

  int get played => _call(2);
  int acknowledgeReport() => _call(3);
  int get schedule => _call(4);
  bool get canNext => _call(5) == 1;

  void dispose() {
    final owner = _owner;
    if (owner == nullptr) return;
    _owner = nullptr;
    _finalizer.detach(this);
    _close(owner);
  }
}
