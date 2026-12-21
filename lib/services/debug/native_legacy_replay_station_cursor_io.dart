import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../sources/native_station_core_library_io.dart';

final class NativeLegacyReplayStationCursor implements Finalizable {
  NativeLegacyReplayStationCursor(List<int> times, int frameCount) {
    try {
      final library = StationCoreLibrary.library;
      final open = library
          .lookupFunction<
            Pointer<Void> Function(Pointer<Int64>, UintPtr, UintPtr),
            Pointer<Void> Function(Pointer<Int64>, int, int)
          >('rq_legacy_replay_station_cursor_open');
      _step = library
          .lookupFunction<
            Int64 Function(Pointer<Void>, Uint8, Int64),
            int Function(Pointer<Void>, int, int)
          >('rq_legacy_replay_station_cursor_step');
      final close = library
          .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
            'rq_legacy_replay_station_cursor_close',
          );
      _close = close.asFunction();
      _finalizer = NativeFinalizer(close);
      _owner = using((arena) {
        final input = arena<Int64>(times.isEmpty ? 1 : times.length);
        input.asTypedList(times.length).setAll(0, times);
        return open(input, times.length, frameCount);
      });
      if (_owner == nullptr)
        throw StateError('Rust legacy station cursor unavailable');
      _finalizer.attach(this, _owner, detach: this);
    } on ArgumentError {
      throw StateError('Missing Rust legacy replay station cursor capability');
    }
  }

  Pointer<Void> _owner = nullptr;
  int _hostDrainLeases = 0;
  bool _disposalRequested = false;
  late final int Function(Pointer<Void>, int, int) _step;
  late final void Function(Pointer<Void>) _close;
  late final NativeFinalizer _finalizer;

  int _invoke(int op, [int raw = 0]) {
    if (_owner == nullptr)
      throw StateError('Rust legacy station cursor closed');
    return _step(_owner, op, raw);
  }

  void beginDrain() {
    _invoke(0);
    _hostDrainLeases++;
  }

  void endDrain() {
    _invoke(1);
    _hostDrainLeases--;
    if (_disposalRequested && _hostDrainLeases == 0) _closeNow();
  }

  int takeDue(int micros) => _invoke(2, micros);
  int get nextIndex => _invoke(3);
  bool get hasNextTimer => _invoke(4) != 0;
  bool get hasPending => _invoke(5) != 0;
  Duration clampTimerDelay(Duration raw) =>
      Duration(microseconds: _invoke(6, raw.inMicroseconds));
  Duration get tailPollDelay => Duration(microseconds: _invoke(7));

  void dispose() {
    _disposalRequested = true;
    // An old host observer can stop/restart synchronously during a drain.
    // Keep the operator alive until its pending finally. The host's existing
    // session checks still decide when to ignore the stale read result.
    if (_hostDrainLeases == 0) _closeNow();
  }

  void _closeNow() {
    final owner = _owner;
    if (owner == nullptr) return;
    _owner = nullptr;
    _finalizer.detach(this);
    _close(owner);
  }
}
