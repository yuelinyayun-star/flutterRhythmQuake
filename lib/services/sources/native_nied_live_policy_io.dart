import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

final class NativeNiedLivePolicy {
  static bool get required =>
      Platform.isWindows && StationCoreLibrary.supported;

  static bool get supported => _bindings != null;

  static final _bindings = _load();
  static _Bindings? _load() {
    // This normal path was qualified on Windows.
    if (!required) return null;
    try {
      return _Bindings(StationCoreLibrary.library);
    } on ArgumentError {
      return null;
    } on StateError {
      return null;
    }
  }

  static Duration wait(Duration elapsed) =>
      Duration(microseconds: _bindings!.wait(elapsed.inMicroseconds));

  static (int, bool) requestPlan(List<DateTime> stamps) {
    int at(int i) => i < stamps.length ? stamps[i].microsecondsSinceEpoch : 0;
    final plan = _bindings!.coordinate(0, stamps.length, at(0), at(1), at(2));
    return (plan & 0xff, (plan & 0x100) != 0);
  }

  static int afterRequests(bool attempted, bool fetched, bool previous) =>
      _bindings!.coordinate(
        1,
        (attempted ? 1 : 0) | (fetched ? 2 : 0) | (previous ? 4 : 0),
        0,
        0,
        0,
      );

  static int metadataAction(
    bool recovering,
    bool anchor,
    Duration? sinceRefresh,
  ) => _bindings!.coordinate(
    2,
    (recovering ? 1 : 0) | (anchor ? 2 : 0) | (sinceRefresh != null ? 4 : 0),
    sinceRefresh?.inMicroseconds ?? 0,
    0,
    0,
  );

  static DateTime? metadataTime(String source) {
    final units = source.codeUnits;
    if (units.isEmpty || units.length > 32 * 1024 * 1024) return null;
    final input = calloc<Uint16>(units.length);
    final fields = calloc<Uint16>(6);
    try {
      input.asTypedList(units.length).setAll(0, units);
      if (_bindings!.metadataTime(input, units.length, fields) != 1) {
        return null;
      }
      return DateTime(
        fields[0],
        fields[1],
        fields[2],
        fields[3],
        fields[4],
        fields[5],
      );
    } finally {
      calloc.free(fields);
      calloc.free(input);
    }
  }

  static String metadataUrl(String source, int nonce) {
    const capacity = 128;
    final output = calloc<Uint8>(capacity);
    try {
      final len = _bindings!.metadataRoute(
        source == 'kmoni' ? 1 : 0,
        nonce,
        output,
        capacity,
      );
      if (len <= 0 || len > capacity) {
        throw StateError('NIED Rust metadata route rejected');
      }
      return String.fromCharCodes(output.asTypedList(len));
    } finally {
      calloc.free(output);
    }
  }

  static bool requestPhysical({
    required bool replay,
    required bool enabled,
    required bool forward,
    required bool lastAttempt,
  }) =>
      _bindings!.physicalPolicy(
        0,
        (replay ? 1 : 0) |
            (enabled ? 2 : 0) |
            (forward ? 4 : 0) |
            (lastAttempt ? 8 : 0),
        0,
        0,
      ) ==
      1;

  static int physicalEffect({
    required bool replay,
    required bool initiallyEnabled,
    required bool stillEnabled,
    required DateTime requested,
    required DateTime? visible,
  }) => _bindings!.physicalPolicy(
    1,
    (replay ? 1 : 0) |
        (initiallyEnabled ? 2 : 0) |
        (stillEnabled ? 4 : 0) |
        (visible != null ? 8 : 0) |
        (visible?.isUtc == requested.isUtc ? 16 : 0),
    requested.microsecondsSinceEpoch,
    visible?.microsecondsSinceEpoch ?? 0,
  );

  static String gifUrl(String source, int layer, DateTime time, bool borehole) {
    final fields = calloc<Int32>(6);
    const capacity = 180;
    final output = calloc<Uint8>(capacity);
    try {
      fields.asTypedList(6).setAll(0, [
        time.year,
        time.month,
        time.day,
        time.hour,
        time.minute,
        time.second,
      ]);
      final count = _bindings!.gifRoute(
        fields,
        source == 'kmoni' ? 1 : 0,
        layer,
        borehole ? 1 : 0,
        output,
        capacity,
      );
      if (count <= 0 || count > capacity) {
        throw StateError('NIED Rust GIF route rejected');
      }
      return String.fromCharCodes(output.asTypedList(count));
    } finally {
      calloc.free(output);
      calloc.free(fields);
    }
  }

  static (DateTime, int) correctedClock(DateTime corrected, int delayMs) {
    final output = calloc<Int64>(2);
    try {
      if (_bindings!.correctedClock(
            corrected.microsecondsSinceEpoch,
            delayMs,
            output,
          ) !=
          1) {
        throw StateError('NIED Rust corrected clock rejected');
      }
      return (
        DateTime.fromMicrosecondsSinceEpoch(output[0], isUtc: true),
        output[1],
      );
    } finally {
      calloc.free(output);
    }
  }

  static List<DateTime>? candidates(
    DateTime latest,
    DateTime? projected,
    DateTime? previous,
  ) {
    final output = calloc<Int64>(43);
    try {
      const absent = -0x8000000000000000;
      final count = _bindings!.candidates(
        latest.microsecondsSinceEpoch,
        projected?.microsecondsSinceEpoch ?? absent,
        previous?.microsecondsSinceEpoch ?? absent,
        output,
      );
      if (count < 0) return null;
      final seen = <(int, int, int, int, int, int)>{};
      final result = <DateTime>[];
      for (var i = 0; i < count; i++) {
        final date = DateTime.fromMicrosecondsSinceEpoch(
          output[i + 1],
          isUtc: output[0] == 1 ? latest.isUtc : previous!.isUtc,
        );
        // URL timestamps use civil seconds. Two instants may map to one
        // wall-clock second at a host timezone's fall-back transition.
        if (seen.add((
          date.year,
          date.month,
          date.day,
          date.hour,
          date.minute,
          date.second,
        ))) {
          result.add(date);
        }
      }
      return result;
    } finally {
      calloc.free(output);
    }
  }
}

final class NativeNiedLiveRun implements Finalizable {
  NativeNiedLiveRun() : _owner = NativeNiedLivePolicy._bindings!.openRun() {
    if (_owner == nullptr) throw StateError('NIED Rust run allocation failed');
    _finalizer.attach(this, _owner, detach: this);
  }

  static final _finalizer = NativeFinalizer(
    NativeNiedLivePolicy._bindings!.dropRun,
  );
  final Pointer<Void> _owner;

  int _command(int op, [int generation = 0, int sequence = 0]) =>
      NativeNiedLivePolicy._bindings!.runCommand(
        _owner,
        op,
        generation,
        sequence,
      );

  static const _absent = -0x8000000000000000;
  int _health(int op, [Duration? elapsed, int value = 0, bool flag = false]) =>
      NativeNiedLivePolicy._bindings!.health(
        _owner,
        op,
        elapsed?.inMicroseconds ?? 0,
        value,
        flag ? 1 : 0,
      );
  void resetHealth(Duration now, {required bool resetDelay}) =>
      _health(0, now, 0, resetDelay);
  bool get recovering => _health(1) == 1;
  bool stalled(Duration now) => _health(2, now) == 1;
  bool beginRecovery() => _health(3) == 1;
  void frameProgress(Duration now) => _health(4, now);
  int get realtimeDelayMs => _health(5);
  void increaseDelay() => _health(6);
  void decayDelay() => _health(7);
  void resetDelay() => _health(8);
  DateTime? _localStamp(int value) =>
      value == _absent ? null : DateTime.fromMicrosecondsSinceEpoch(value);
  DateTime? get anchor => _localStamp(_health(9));
  void updateAnchor(DateTime time, Duration now, {required bool force}) =>
      _health(10, now, time.microsecondsSinceEpoch, force);
  DateTime? project(Duration now) => _localStamp(_health(11, now));
  int selectMetadata(Duration now) => _health(12, now);

  bool acquirePhysical(int generation) =>
      NativeNiedLivePolicy._bindings!.physicalLease(_owner, generation, 1) == 1;
  void releasePhysical(int generation) =>
      NativeNiedLivePolicy._bindings!.physicalLease(_owner, generation, 0);

  int requestClock(int generation, Duration elapsed, {required bool force}) =>
      NativeNiedLivePolicy._bindings!.clockSync(
        _owner,
        0,
        generation,
        elapsed.inMicroseconds,
        force ? 1 : 0,
      );
  void completeClock(int token) =>
      NativeNiedLivePolicy._bindings!.clockSync(_owner, 1, token, 0, 0);
  void resetClockCooldown() =>
      NativeNiedLivePolicy._bindings!.clockSync(_owner, 2, 0, 0, 0);

  int _frame(
    int op, {
    int generation = 0,
    DateTime? stamp,
    Duration? elapsed,
    bool flag = false,
  }) {
    var civil = stamp?.year ?? 0;
    if (stamp != null) {
      for (final component in [
        stamp.month,
        stamp.day,
        stamp.hour,
        stamp.minute,
        stamp.second,
      ]) {
        civil = civil * 100 + component;
      }
    }
    return NativeNiedLivePolicy._bindings!.frame(
      _owner,
      op,
      generation,
      stamp?.microsecondsSinceEpoch ?? 0,
      civil,
      elapsed?.inMicroseconds ?? 0,
      flag ? 1 : 0,
    );
  }

  DateTime? get lastCommittedFrame {
    final timestamp = _frame(0);
    return timestamp == _absent
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(timestamp, isUtc: _frame(1) == 1);
  }

  bool acceptsFrame(int generation, DateTime stamp, {required bool replay}) =>
      _frame(2, generation: generation, stamp: stamp, flag: replay) == 1;
  bool commitFrame(int generation, DateTime stamp, Duration elapsed) =>
      _frame(
        3,
        generation: generation,
        stamp: stamp,
        elapsed: elapsed,
        flag: stamp.isUtc,
      ) ==
      1;
  void resetFrameCursor() => _frame(4);

  int _sourceReplay(
    int op, [
    int generation = 0,
    int value = 0,
    int options = 0,
    int step = 0,
  ]) => NativeNiedLivePolicy._bindings!.sourceReplay(
    _owner,
    op,
    generation,
    value,
    options,
    step,
  );

  bool get replayEnabled => _sourceReplay(1) == 1;
  void configureReplay(bool enabled, DateTime? start, int step) {
    final flags =
        (enabled ? 1 : 0) |
        (start != null ? 2 : 0) |
        (start?.isUtc == true ? 4 : 0);
    _sourceReplay(0, 0, start?.microsecondsSinceEpoch ?? 0, flags, step);
  }

  DateTime? nextReplay(int generation) {
    final instant = _sourceReplay(2, generation);
    return instant == _absent
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(
            instant,
            isUtc: _sourceReplay(3) == 1,
          );
  }

  int replayBridgeWaitMs(Duration since, bool hasWork) =>
      _sourceReplay(4, 0, since.inMicroseconds, hasWork ? 1 : 0);

  void restart() => _command(1);
  void stop() => _command(2);
  int? enterTick() {
    final token = _command(3);
    return token == 0 ? null : token;
  }

  void leaveTick(int generation) => _command(4, generation);
  bool current(int generation) => _command(5, generation) == 1;
  int nextMetadata(int generation) => _command(6, generation);
  bool currentMetadata(int generation, int sequence) =>
      _command(7, generation, sequence) == 1;
}

final class _Bindings {
  _Bindings(DynamicLibrary lib)
    : wait = lib.lookupFunction<Int64 Function(Int64), int Function(int)>(
        'rq_nied_live_wait_us',
      ),
      candidates = lib
          .lookupFunction<
            Int32 Function(Int64, Int64, Int64, Pointer<Int64>),
            int Function(int, int, int, Pointer<Int64>)
          >('rq_nied_live_candidate_times_v1'),
      coordinate = lib
          .lookupFunction<
            Int32 Function(Int32, Int32, Int64, Int64, Int64),
            int Function(int, int, int, int, int)
          >('rq_nied_live_coordination_v1'),
      metadataTime = lib
          .lookupFunction<
            Int32 Function(Pointer<Uint16>, Size, Pointer<Uint16>),
            int Function(Pointer<Uint16>, int, Pointer<Uint16>)
          >('rq_nied_live_metadata_time_v1'),
      metadataRoute = lib
          .lookupFunction<
            Size Function(Int32, Int64, Pointer<Uint8>, Size),
            int Function(int, int, Pointer<Uint8>, int)
          >('rq_nied_live_metadata_route_v1'),
      openRun = lib
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'rq_nied_live_run_open_v1',
          ),
      runCommand = lib
          .lookupFunction<
            Uint64 Function(Pointer<Void>, Int32, Uint64, Uint64),
            int Function(Pointer<Void>, int, int, int)
          >('rq_nied_live_run_command_v1'),
      dropRun = lib.lookup('rq_nied_live_run_drop_v1'),
      health = lib
          .lookupFunction<
            Int64 Function(Pointer<Void>, Int32, Int64, Int64, Int32),
            int Function(Pointer<Void>, int, int, int, int)
          >('rq_nied_live_health_v1'),
      physicalLease = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Uint64, Int32),
            int Function(Pointer<Void>, int, int)
          >('rq_nied_live_physical_lease_v1'),
      clockSync = lib
          .lookupFunction<
            Int64 Function(Pointer<Void>, Int32, Uint64, Int64, Int32),
            int Function(Pointer<Void>, int, int, int, int)
          >('rq_nied_live_clock_sync_v1'),
      frame = lib
          .lookupFunction<
            Int64 Function(
              Pointer<Void>,
              Int32,
              Uint64,
              Int64,
              Int64,
              Int64,
              Int32,
            ),
            int Function(Pointer<Void>, int, int, int, int, int, int)
          >('rq_nied_live_frame_v1'),
      physicalPolicy = lib
          .lookupFunction<
            Int32 Function(Int32, Int32, Int64, Int64),
            int Function(int, int, int, int)
          >('rq_nied_live_physical_policy_v1'),
      gifRoute = lib
          .lookupFunction<
            Size Function(
              Pointer<Int32>,
              Int32,
              Size,
              Int32,
              Pointer<Uint8>,
              Size,
            ),
            int Function(Pointer<Int32>, int, int, int, Pointer<Uint8>, int)
          >('rq_nied_live_gif_route_v1'),
      correctedClock = lib
          .lookupFunction<
            Int32 Function(Int64, Int64, Pointer<Int64>),
            int Function(int, int, Pointer<Int64>)
          >('rq_nied_live_corrected_clock_v1'),
      sourceReplay = lib
          .lookupFunction<
            Int64 Function(Pointer<Void>, Int32, Uint64, Int64, Int64, Int64),
            int Function(Pointer<Void>, int, int, int, int, int)
          >('rq_nied_source_replay_v1');

  final int Function(int) wait;
  final int Function(Pointer<Void>, int, int, int, int, int) sourceReplay;
  final int Function(Pointer<Int32>, int, int, int, Pointer<Uint8>, int)
  gifRoute;
  final int Function(int, int, Pointer<Int64>) correctedClock;
  final int Function(int, int, int, int) physicalPolicy;
  final int Function(Pointer<Void>, int, int, int, int, int, int) frame;
  final int Function(Pointer<Void>, int, int, int, int) clockSync;
  final int Function(Pointer<Void>, int, int) physicalLease;
  final int Function(Pointer<Void>, int, int, int, int) health;
  final Pointer<Void> Function() openRun;
  final int Function(Pointer<Void>, int, int, int) runCommand;
  final Pointer<NativeFunction<Void Function(Pointer<Void>)>> dropRun;
  final int Function(Pointer<Uint16>, int, Pointer<Uint16>) metadataTime;
  final int Function(int, int, Pointer<Uint8>, int) metadataRoute;
  final int Function(int, int, int, int, int) coordinate;
  final int Function(int, int, int, Pointer<Int64>) candidates;
}
