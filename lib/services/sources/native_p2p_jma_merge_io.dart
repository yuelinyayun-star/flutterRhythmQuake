import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../core/utils/jma_seis_int_loc.dart';
import 'native_station_core_library_io.dart';

abstract final class NativeP2pJmaMerge {
  static bool get windowsDefault => Platform.isWindows && StationCoreLibrary.supported;

  static final _project = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_p2p_jma_merge_v1');
  static final _free = StationCoreLibrary.library.lookupFunction<
    Void Function(Pointer<Uint8>, Size),
    void Function(Pointer<Uint8>, int)
  >('rq_p2p_jma_merge_free_v1');

  static void requireAbi() {
    try {
      _project;
      _free;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P 551 merge ABI unavailable: $error');
    }
  }

  static Object? project(Map<String, Object?> wire) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    final len = arena<Size>();
    input.asTypedList(bytes.length).setAll(0, bytes);
    final result = _project(input, bytes.length, len);
    if (result == nullptr) throw StateError('Native P2P 551 merge rejected input');
    try {
      return jsonDecode(utf8.decode(result.asTypedList(len.value)));
    } finally {
      _free(result, len.value);
    }
  });
}


abstract final class NativeP2pRetry {
  static final _step = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8, Int64, Uint8, Uint8, Pointer<Int64>),
    int Function(int, int, int, int, Pointer<Int64>)
  >('rq_p2p_retry_transition_v1');

  static void requireAbi() {
    try {
      _step;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P retry ABI unavailable: $error');
    }
  }

  static (int, int) transition(
    int command,
    int count, {
    bool manualClose = false,
    bool timerActive = false,
  }) => using((arena) {
    final next = arena<Int64>();
    final outcome = _step(command, count, manualClose ? 1 : 0, timerActive ? 1 : 0, next);
    if (outcome < 0) throw StateError('Native P2P retry transition rejected');
    return (next.value, outcome);
  });
}


abstract final class NativeP2pIngress {
  static final _pong = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Size, Int64, Int64, Int64, Int64),
    int Function(int, int, int, int, int)
  >('rq_p2p_pong_v1');
  static final _route = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Pointer<Uint16>, Size, Uint8, Uint8),
    int Function(Pointer<Uint16>, int, int, int)
  >('rq_p2p_551_route_v1');

  static void requireAbi() {
    try {
      _pong;
      _route;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P ingress ABI unavailable: $error');
    }
  }

  static bool isPong(Object? frame) {
    if (frame is String) {
      int unit(int i) => i < frame.length ? frame.codeUnitAt(i) : 0;
      return _pong(frame.length, unit(0), unit(1), unit(2), unit(3)) == 1;
    }
    if (frame is List<int>) {
      int unit(int i) => i < frame.length ? frame[i] : 0;
      return _pong(frame.length, unit(0), unit(1), unit(2), unit(3)) == 1;
    }
    return false;
  }

  static int route551(String? code, bool hasIssue, bool hasEarthquake) => using((arena) {
    final units = code?.codeUnits ?? const <int>[];
    final input = arena<Uint16>(units.length + 1);
    input.asTypedList(units.length).setAll(0, units);
    return _route(input, units.length, hasIssue ? 1 : 0, hasEarthquake ? 1 : 0);
  });
}


abstract final class NativeP2pPoints {
  static bool _stationTableSent = false;
  static final _project = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_p2p_551_points_v1');

  static void requireAbi() {
    try {
      _project;
      NativeP2pJmaMerge._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P station points ABI unavailable: $error');
    }
  }

  static String warnArea(List? points) {
    if (points == null || points.isEmpty) return '';
    return using((arena) {
      final payload = JsonUtf8Encoder().convert({
        if (!_stationTableSent)
          'stations': [
            for (final entry in JmaSeisIntLoc.getStations())
              [entry.name.codeUnits, entry.sect.codeUnits],
          ],
        'points': [
          for (final point in points)
            if (point is Map<String, dynamic>) _rawPoint(point),
        ],
      });
      final input = arena<Uint8>(payload.length);
      final length = arena<Size>();
      input.asTypedList(payload.length).setAll(0, payload);
      final result = _project(input, payload.length, length);
      if (result == nullptr) throw StateError('Native P2P station projection failed');
      try {
        final rows = jsonDecode(utf8.decode(result.asTypedList(length.value))) as List?;
        if (rows == null) throw StateError('Invalid P2P station scale');
        _stationTableSent = true;
        return rows.isEmpty ? '' : jsonEncode([
          for (final row in rows) {
            'name': String.fromCharCodes((row[0] as List).cast<int>()),
            'intensity': row[1],
            'className': row[2],
          },
        ]);
      } finally {
        NativeP2pJmaMerge._free(result, length.value);
      }
    });
  }

  static Map<String, Object?> _rawPoint(Map<String, dynamic> point) {
    return {
      'addr': point['addr']?.toString().codeUnits,
      'isArea': point['isArea'] == true,
      ..._wireP2pScale(point['scale']),
    };
  }
}

Map<String, Object?> _wireP2pScale(Object? scale) => {
  'scale': scale?.toString().codeUnits,
  'scaleKind': switch (scale) {
    int _ => 'int',
    double _ => 'double',
    String _ => 'string',
    _ => 'other',
  },
};


abstract final class NativeP2pReportMaximum {
  static final _maximum = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_p2p_551_report_max_v1');

  static void requireAbi() {
    try {
      _maximum;
      NativeP2pJmaMerge._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P report maximum ABI unavailable: $error');
    }
  }

  static (String, String) project(Object? scale, String? issueType, List? points) =>
      using((arena) {
        final payload = JsonUtf8Encoder().convert({
          'scale': _wireP2pScale(scale),
          'issueType': issueType,
          'points': [
            for (final point in points ?? const [])
              point is Map ? _wireP2pScale(point['scale']) : null,
          ],
        });
        final input = arena<Uint8>(payload.length);
        final length = arena<Size>();
        input.asTypedList(payload.length).setAll(0, payload);
        final result = _maximum(input, payload.length, length);
        if (result == nullptr) throw StateError('Native P2P report maximum projection failed');
        try {
          final shape = jsonDecode(utf8.decode(result.asTypedList(length.value))) as List?;
          if (shape == null) throw StateError('Invalid P2P report or point scale');
          return (shape[0] as String, shape[1] as String);
        } finally {
          NativeP2pJmaMerge._free(result, length.value);
        }
      });
}


abstract final class NativeP2pQuakeFields {
  static final _quake = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_p2p_551_quake_fields_v1');

  static void requireAbi() {
    try {
      _quake;
      NativeP2pJmaMerge._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P quake fields ABI unavailable: $error');
    }
  }

  static (String, double, double, double?, double?) project(
    Object? hypocenter,
    String? issueType,
  ) => using((arena) {
    final raw = hypocenter is Map ? hypocenter : null;
    List<int>? number(Object? value) =>
        value is num || value is String ? value.toString().codeUnits : null;
    final request = JsonUtf8Encoder().convert({
      'issueType': issueType,
      'name': raw?['name']?.toString().codeUnits,
      'latitude': number(raw?['latitude']),
      'longitude': number(raw?['longitude']),
      'magnitude': number(raw?['magnitude']),
      'depth': number(raw?['depth']),
      'depthText': raw?['depth']?.toString().codeUnits,
    });
    final input = arena<Uint8>(request.length);
    final length = arena<Size>();
    input.asTypedList(request.length).setAll(0, request);
    final result = _quake(input, request.length, length);
    if (result == nullptr) throw StateError('Native P2P quake fields projection failed');
    try {
      final row = jsonDecode(utf8.decode(result.asTypedList(length.value))) as List;
      return (
        String.fromCharCodes((row[0] as List).cast<int>()),
        (row[1] as num).toDouble(),
        (row[2] as num).toDouble(),
        (row[3] as num?)?.toDouble(),
        (row[4] as num?)?.toDouble(),
      );
    } finally {
      NativeP2pJmaMerge._free(result, length.value);
    }
  });
}


abstract final class NativeP2pEventClock {
  static final _clock = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_p2p_551_event_clock_v1');

  static void requireAbi() {
    try {
      _clock;
      NativeP2pJmaMerge._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P event clock ABI unavailable: $error');
    }
  }

  static (String, DateTime?, DateTime?) project({
    required String? earthquakeClock,
    required String? issueClock,
    required Object? issueId,
    required Object? outerId,
  }) => using((arena) {
    final request = JsonUtf8Encoder().convert({
      'earthquakeClock': earthquakeClock?.codeUnits,
      'issueClock': issueClock?.codeUnits,
      'issueId': issueId?.toString().codeUnits,
      'outerId': outerId?.toString().codeUnits,
    });
    final input = arena<Uint8>(request.length);
    final length = arena<Size>();
    input.asTypedList(request.length).setAll(0, request);
    final result = _clock(input, request.length, length);
    if (result == nullptr) throw StateError('Native P2P event clock projection failed');
    try {
      final row = jsonDecode(utf8.decode(result.asTypedList(length.value))) as List;
      return (
        String.fromCharCodes((row[0] as List).cast<int>()),
        _materialize(row[1]),
        _materialize(row[2]),
      );
    } finally {
      NativeP2pJmaMerge._free(result, length.value);
    }
  });

  static DateTime? _materialize(Object? raw) {
    if (raw == null) return null;
    final clock = raw as Map;
    final civil = (clock['civil'] as List).cast<int>();
    final millisecond = civil[6] ~/ 1000;
    final microsecond = civil[6] % 1000;
    if (clock['normalizeUtc'] == true) {
      try {
        final normal = DateTime.utc(
          civil[0], civil[1], civil[2], civil[3], civil[4], civil[5],
          millisecond, microsecond,
        );
        return DateTime(
          normal.year, normal.month, normal.day, normal.hour, normal.minute,
          normal.second, normal.millisecond, normal.microsecond,
        );
      } on ArgumentError {
        return null;
      }
    }
    return DateTime(
      civil[0], civil[1], civil[2], civil[3], civil[4], civil[5],
      millisecond, microsecond,
    );
  }
}


abstract final class NativeP2pBulletinTitle {
  static final _title = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_p2p_551_bulletin_title_v1');

  static void requireAbi() {
    try {
      _title;
      NativeP2pJmaMerge._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P bulletin title ABI unavailable: $error');
    }
  }

  static String project(
    String? issueType,
    Object? freeFormComment,
    Object? forecast,
    Object? earthquakeComment,
  ) => using((arena) {
    final request = JsonUtf8Encoder().convert({
      'issueType': issueType,
      'freeFormComment': freeFormComment?.toString().codeUnits,
      'forecast': forecast?.toString().codeUnits,
      'earthquakeComment': earthquakeComment?.toString().codeUnits,
    });
    final input = arena<Uint8>(request.length);
    final length = arena<Size>();
    input.asTypedList(request.length).setAll(0, request);
    final result = _title(input, request.length, length);
    if (result == nullptr) throw StateError('Native P2P bulletin title projection failed');
    try {
      return jsonDecode(utf8.decode(result.asTypedList(length.value))) as String;
    } finally {
      NativeP2pJmaMerge._free(result, length.value);
    }
  });
}

abstract final class NativeP2pKeepalive {
  static final _policy = StationCoreLibrary.library.lookupFunction<
    Uint64 Function(Uint8), int Function(int)
  >('rq_p2p_keepalive_policy_v1');

  static (Duration, Duration, String) policy() {
    try {
      final deadline = _policy(0);
      final period = _policy(1);
      final frame = _policy(2);
      if (deadline <= 0 || period <= 0 || frame <= 0 || frame > 0xffffffff) {
        throw StateError('Invalid native P2P keepalive policy');
      }
      return (
        Duration(milliseconds: deadline),
        Duration(milliseconds: period),
        String.fromCharCodes([for (var shift = 24; shift >= 0; shift -= 8)
          (frame >> shift) & 0xff]),
      );
    } on ArgumentError catch (error) {
      throw StateError('Required native P2P keepalive ABI unavailable: $error');
    }
  }
}
