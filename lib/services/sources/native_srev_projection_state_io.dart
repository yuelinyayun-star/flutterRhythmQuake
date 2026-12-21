import '../../core/source_estimation/srev_kaizou_magnitude.dart';

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';
import 'nied_monitor.dart';
import 'native_srev_member_observation.dart';

/// Owns only projection policy after native SREV/HYP. Numeric station tokens
/// are a transport dictionary; station eligibility/hold/peak decisions live in Rust.
final class NativeSrevProjectionState implements Finalizable {
  NativeSrevProjectionState() : _owner = _bindings!.open() {
    if (_owner == nullptr) {
      throw StateError('NIED SREV projection allocation failed');
    }
    _finalizer.attach(this, _owner, detach: this);
  }

  static bool get supported => _bindings != null;
  static bool get requiresWideSelection => Platform.isWindows;
  static bool get isAndroid => Platform.isAndroid;

  // Validated as one contract for the new foreground entry. Independent
  // projectors on Android still use the existing compatibility behavior.
  static bool get supportsForegroundContract =>
      supported &&
      supportsSelection &&
      supportsWideSelection &&
      supportsLifecycle &&
      supportsMagnitude &&
      supportsMembers &&
      supportsDetectionView;
  static bool get supportsMembers => supported && _member != null;
  static bool get supportsLifecycle => supported && _lifecycle != null;
  static final _lifecycle =
      _bindings == null ||
          !StationCoreLibrary.library.providesSymbol(
            'rq_srev_projection_lifecycle_v1',
          )
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Pointer<Int64>,
            Size,
            Size,
            Pointer<Int64>,
          ),
          int Function(Pointer<Void>, Pointer<Int64>, int, int, Pointer<Int64>)
        >('rq_srev_projection_lifecycle_v1');

  (List<int>, List<int>, int) lifecycle(List<(int, int)> keys, int previous) {
    final input = calloc<Int64>(keys.isEmpty ? 1 : keys.length * 2);
    final output = calloc<Int64>(1 + keys.length + previous);
    try {
      for (var i = 0; i < keys.length; i++) {
        input[i * 2] = keys[i].$1;
        input[i * 2 + 1] = keys[i].$2;
      }
      if (_lifecycle!(_owner, input, keys.length, previous, output) != 1) {
        throw StateError('NIED SREV projection rejected event lifecycle');
      }
      return (
        [
          for (var i = 0; i < keys.length; i++)
            if (output[1 + i] != 0) i,
        ],
        [
          for (var i = 0; i < previous; i++)
            if (output[1 + keys.length + i] != 0) i,
        ],
        output[0],
      );
    } finally {
      calloc.free(output);
      calloc.free(input);
    }
  }

  static bool get supportsMagnitude => supported && _magnitude != null;
  static final _magnitude =
      _bindings == null ||
          !StationCoreLibrary.library.providesSymbol(
            'rq_srev_projection_magnitude_v1',
          )
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int32 Function(Double, Double, Double, Int32, Pointer<Double>),
          int Function(double, double, double, int, Pointer<Double>)
        >('rq_srev_projection_magnitude_v1');

  (SrevKaizouMagnitudeResult?, double?) calculateMagnitude(
    double latitude,
    double longitude,
    double intensity,
    bool multiple,
  ) {
    final output = calloc<Double>(7);
    try {
      final station = _magnitude!(
        latitude,
        longitude,
        intensity,
        multiple ? 1 : 0,
        output,
      );
      if (station < 0) throw UnsupportedError('Infinity or NaN toInt');
      if (station == 0) return (null, null);
      final row = srevKaizouScratchStations[station - 1];
      return (
        SrevKaizouMagnitudeResult(
          magnitude: output[0],
          roundedSourceLatitude: output[1],
          roundedSourceLongitude: output[2],
          nearestStationCode: row.code,
          nearestStationName: row.name,
          nearestStationDistanceKm: output[3],
          clampedStationDistanceKm: output[4],
          inputIntensity: intensity,
          processedIntensity: output[5],
          multipleSources: multiple,
          scannedStationCount: srevKaizouScratchStations.length,
        ),
        output[6],
      );
    } finally {
      calloc.free(output);
    }
  }

  static bool get supportsDetectionView => supported && _view != null;
  static final _view =
      _bindings == null ||
          !StationCoreLibrary.library.providesSymbol(
            'rq_srev_projection_view_v1',
          )
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int32 Function(Pointer<Int64>, Size, Int64, Pointer<Int64>),
          int Function(Pointer<Int64>, int, int, Pointer<Int64>)
        >('rq_srev_projection_view_v1');

  (int, int, List<(int, bool)>) detectionView(
    List<(bool, int)> rows,
    int primary,
  ) {
    final input = calloc<Int64>(rows.isEmpty ? 1 : rows.length * 2);
    final output = calloc<Int64>(3 + rows.length * 2);
    try {
      for (var i = 0; i < rows.length; i++) {
        input[i * 2] = rows[i].$1 ? 1 : 0;
        input[i * 2 + 1] = rows[i].$2;
      }
      if (_view!(input, rows.length, primary, output) != 1) {
        throw StateError(
          'NIED SREV projection rejected detection display state',
        );
      }
      return (
        output[0],
        output[1],
        [
          for (var i = 0; i < output[2]; i++)
            (output[3 + i * 2], output[4 + i * 2] != 0),
        ],
      );
    } finally {
      calloc.free(output);
      calloc.free(input);
    }
  }

  static bool get supportsSelection =>
      supported && _rank != null && _stage != null;
  static bool get supportsWideSelection => supported && _wideRank != null;
  static final _rank = _loadRank('rq_srev_projection_rank_v1');
  static final _wideRank = _loadRank('rq_srev_projection_rank_v2');
  static int Function(Pointer<Int64>, int, int, Pointer<Int64>)? _loadRank(
    String symbol,
  ) => _bindings == null || !StationCoreLibrary.library.providesSymbol(symbol)
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int32 Function(Pointer<Int64>, Size, Int64, Pointer<Int64>),
          int Function(Pointer<Int64>, int, int, Pointer<Int64>)
        >(symbol);
  static final _stage =
      _bindings == null ||
          !StationCoreLibrary.library.providesSymbol(
            'rq_srev_projection_stage_v1',
          )
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int64 Function(Int64, Int64),
          int Function(int, int)
        >('rq_srev_projection_stage_v1');

  (int, int) stage(int level, int previous) {
    final result = _stage!(level, previous);
    return (result ~/ 4 - 1, result % 4);
  }

  (int, List<int>)? rank(List<(bool, int)> rows, int previous) {
    if (rows.length > 33 && !supportsWideSelection) return null;
    final input = calloc<Int64>(rows.isEmpty ? 1 : rows.length * 2);
    final output = calloc<Int64>(rows.length + 1);
    try {
      for (var i = 0; i < rows.length; i++) {
        input[2 * i] = rows[i].$1 ? 1 : 0;
        input[2 * i + 1] = rows[i].$2;
      }
      if ((_wideRank ?? _rank!)(input, rows.length, previous, output) != 1) {
        throw StateError('NIED SREV projection rejected source ranking');
      }
      return (output[0], [for (var i = 1; i <= rows.length; i++) output[i]]);
    } finally {
      calloc.free(output);
      calloc.free(input);
    }
  }

  static final _member =
      _bindings == null ||
          !StationCoreLibrary.library.providesSymbol(
            'rq_srev_projection_member_v1',
          )
      ? null
      : StationCoreLibrary.library.lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Int64,
            Int64,
            Uint32,
            Int64,
            Int32,
            Int64,
            Int64,
            Int64,
            Double,
            Pointer<Int64>,
            Pointer<Double>,
          ),
          int Function(
            Pointer<Void>,
            int,
            int,
            int,
            int,
            int,
            int,
            int,
            int,
            double,
            Pointer<Int64>,
            Pointer<Double>,
          )
        >('rq_srev_projection_member_v1');
  static final _bindings = _load();
  static final _finalizer = NativeFinalizer(_bindings!.drop);

  static _Bindings? _load() {
    if (!(Platform.isWindows || Platform.isAndroid) ||
        !StationCoreLibrary.supported) {
      return null;
    }
    try {
      return _Bindings(StationCoreLibrary.library);
    } on ArgumentError {
      return null;
    } on StateError {
      if (Platform.isAndroid) return null;
      rethrow;
    } on StateError {
      return null;
    }
  }

  final Pointer<Void> _owner;
  final _codes = <String, int>{};
  int _station(String code) => _codes.putIfAbsent(code, () => _codes.length);

  void beginFrame(DateTime observed, List<NiedStation> stations) {
    final data = calloc<Double>(stations.isEmpty ? 1 : stations.length * 4);
    try {
      final rows = data.asTypedList(stations.length * 4);
      var at = 0;
      for (final s in stations) {
        rows[at++] = _station(s.code).toDouble();
        rows[at++] = s.gifObservation?.shindo ?? double.nan;
        rows[at++] = s.kaLevel.toDouble();
        rows[at++] = s.isActive && !s.isRealtimeObservationMissing ? 1 : 0;
      }
      if (_bindings!.begin(
            _owner,
            observed.microsecondsSinceEpoch,
            data,
            stations.length,
          ) !=
          1) {
        throw StateError('NIED SREV projection rejected station frame');
      }
    } finally {
      calloc.free(data);
    }
  }

  (double?, double?) peak(
    int startMs,
    int slot,
    bool multiple,
    List<NiedStation> members,
  ) {
    final count = multiple ? members.length : 0;
    final ids = calloc<Uint32>(count == 0 ? 1 : count);
    final out = calloc<Double>(2);
    try {
      for (var i = 0; i < count; i++) {
        ids[i] = _station(members[i].code);
      }
      if (_bindings!.peak(
            _owner,
            startMs,
            slot,
            multiple ? 1 : 0,
            ids,
            count,
            out,
          ) !=
          1) {
        throw StateError('NIED SREV projection rejected event peak');
      }
      return (out[0].isNaN ? null : out[0], out[1].isNaN ? null : out[1]);
    } finally {
      calloc.free(out);
      calloc.free(ids);
    }
  }

  List<NativeSrevMemberObservation> observeMembers(
    int startMs,
    int slot,
    DateTime observed,
    List<NiedStation> members,
  ) {
    final times = calloc<Int64>(9);
    final values = calloc<Double>(2);
    try {
      DateTime date(int field, int flag) => DateTime.fromMicrosecondsSinceEpoch(
        times[field],
        isUtc: (times[4] & flag) != 0,
      );
      final result = <NativeSrevMemberObservation>[];
      for (final station in members) {
        final raw = station.gifObservation?.shindo;
        final flags = (observed.isUtc ? 1 : 0) | (raw != null ? 2 : 0);
        if (_member!(
              _owner,
              startMs,
              slot,
              _station(station.code),
              observed.microsecondsSinceEpoch,
              flags,
              station.triggerStamp,
              station.level,
              station.detectState,
              raw ?? 0.0,
              times,
              values,
            ) !=
            1) {
          throw StateError('NIED SREV projection rejected member observation');
        }
        result.add((
          first: date(0, 1),
          trigger: times[1] > 0
              ? DateTime.fromMillisecondsSinceEpoch(times[1], isUtc: true)
              : null,
          peakAt: date(2, 2),
          lastAt: date(3, 4),
          peak: values[0],
          value: values[1],
          count: times[5],
          rawLevel: times[6],
          detectLevel: times[7],
          strong: times[8] != 0,
        ));
      }
      return result;
    } finally {
      calloc.free(values);
      calloc.free(times);
    }
  }

  void endFrame() => _bindings!.control(_owner, 0);
  void reset() {
    _bindings!.control(_owner, 1);
    _codes.clear();
  }

  int report(int old, num? accepted, Object? observed, num? previous) =>
      _bindings!.report(
        old,
        accepted?.toDouble() ?? double.nan,
        observed is num ? observed.toDouble() : double.nan,
        previous?.toDouble() ?? double.nan,
      );
}

final class _Bindings {
  _Bindings(DynamicLibrary lib)
    : open = lib
          .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
            'rq_srev_projection_hold_open_v1',
          ),
      drop = lib.lookup('rq_srev_projection_hold_drop_v1'),
      begin = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int64, Pointer<Double>, Size),
            int Function(Pointer<Void>, int, Pointer<Double>, int)
          >('rq_srev_projection_hold_begin_v1'),
      peak = lib
          .lookupFunction<
            Int32 Function(
              Pointer<Void>,
              Int64,
              Int64,
              Int32,
              Pointer<Uint32>,
              Size,
              Pointer<Double>,
            ),
            int Function(
              Pointer<Void>,
              int,
              int,
              int,
              Pointer<Uint32>,
              int,
              Pointer<Double>,
            )
          >('rq_srev_projection_hold_peak_v1'),
      control = lib
          .lookupFunction<
            Void Function(Pointer<Void>, Int32),
            void Function(Pointer<Void>, int)
          >('rq_srev_projection_hold_control_v1'),
      report = lib
          .lookupFunction<
            Int64 Function(Int64, Double, Double, Double),
            int Function(int, double, double, double)
          >('rq_srev_projection_report_v1');

  final Pointer<Void> Function() open;
  final Pointer<NativeFunction<Void Function(Pointer<Void>)>> drop;
  final int Function(Pointer<Void>, int, Pointer<Double>, int) begin;
  final int Function(
    Pointer<Void>,
    int,
    int,
    int,
    Pointer<Uint32>,
    int,
    Pointer<Double>,
  )
  peak;
  final void Function(Pointer<Void>, int) control;
  final int Function(int, double, double, double) report;
}
