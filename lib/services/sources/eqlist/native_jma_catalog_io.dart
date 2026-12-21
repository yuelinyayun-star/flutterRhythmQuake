import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../native_station_core_library_io.dart';

abstract final class NativeJmaCatalogueHttp {
  static const webDefault = false;
  static bool get enabled => Platform.isWindows && StationCoreLibrary.supported;
  static final _gate = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8, Int64), int Function(int, int)
  >('rq_jma_http_catalog_gate_v1');

  static void requireAbi() {
    try {
      _gate;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue gate ABI unavailable: $error');
    }
  }

  static int gate(int phase, int fact) => _gate(phase, fact);
  static final _rows = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8, Pointer<Uint16>, Size, Double, Double, Int64, Size),
    int Function(int, Pointer<Uint16>, int, double, double, int, int)
  >('rq_jma_http_catalog_rows_v1');

  static void requireRowsAbi() {
    try {
      _rows;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue rows ABI unavailable: $error');
    }
  }

  static bool allowRowFact(int phase, int fact) =>
      _rows(phase, nullptr, 0, 0, 0, 0, fact) == 1;

  static String? rowShindo(String location, double lat, double lon, int scale,
    bool foreign) => using((arena) {
      final units = location.codeUnits;
      final input = arena<Uint16>(units.length + 1);
      input.asTypedList(units.length).setAll(0, units);
      final idx = _rows(2, input, units.length, lat, lon, scale, foreign ? 1 : 0);
      return idx < 0 ? null :
          const ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7', '不明'][idx];
    });
  static final _schedule = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Uint8, Uint8, Int64), int Function(int, int, int)
  >('rq_jma_http_catalog_schedule_v1');

  static void requireScheduleAbi() {
    try {
      _schedule;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue schedule ABI unavailable: $error');
    }
  }

  static bool admitPoll(int? ageUs) =>
      _schedule(0, ageUs == null ? 0 : 1, ageUs ?? 0) == 1;
  static Duration duration(int phase) => Duration(microseconds: _schedule(phase, 0, 0));
  static final _title = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Pointer<Uint8>, Size), int Function(Pointer<Uint8>, int)
  >('rq_jma_http_catalog_title_v1');

  static void requireTitleAbi() {
    try {
      _title;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue title ABI unavailable: $error');
    }
  }

  static String rowTitle(List<String> texts) => using((arena) {
    final data = JsonUtf8Encoder().convert([for (final text in texts) text.codeUnits]);
    final wire = arena<Uint8>(data.length);
    wire.asTypedList(data.length).setAll(0, data);
    final idx = _title(wire, data.length);
    if (idx < 0) throw StateError('Native JMA HTTP catalogue title rejected input');
    return const ['地震情報', '震度速報', '震源情報', '震度・震源情報', '各地の震度情報',
      'その他の情報', '遠地地震に関する情報', '遠地噴火に関する情報'][idx];
  });
  static final _clocks = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Pointer<Uint16>, Size, Pointer<Uint16>, Size, Pointer<Int64>),
    int Function(Pointer<Uint16>, int, Pointer<Uint16>, int, Pointer<Int64>)
  >('rq_jma_http_catalog_clocks_v1');

  static void requireClocksAbi() {
    try {
      _clocks;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue clocks ABI unavailable: $error');
    }
  }

  static (String, DateTime?, DateTime?) rowClocks(String origin, String issue) =>
      using((arena) {
        final a = arena<Uint16>(origin.length + 1);
        final b = arena<Uint16>(issue.length + 1);
        a.asTypedList(origin.length).setAll(0, origin.codeUnits);
        b.asTypedList(issue.length).setAll(0, issue.codeUnits);
        final output = arena<Int64>(18);
        if (_clocks(a, origin.length, b, issue.length, output) != 1) {
          throw StateError('Native JMA HTTP catalogue clocks rejected input');
        }
        final fields = output.asTypedList(18);
        DateTime? materialize(int at) {
          if (fields[at] == 0) return null;
          final make = fields[at + 1] == 1 ? DateTime.utc : DateTime.new;
          final us = fields[at + 8];
          try {
            return make(fields[at + 2], fields[at + 3], fields[at + 4],
                fields[at + 5], fields[at + 6], fields[at + 7], us ~/ 1000, us % 1000);
          } on ArgumentError {
            return null;
          }
        }
        return (String.fromCharCodes(a.asTypedList(origin.length)),
            materialize(0), materialize(9));
      });
  static final _numbers = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Pointer<Uint8>, Size, Pointer<Uint64>),
    int Function(Pointer<Uint8>, int, Pointer<Uint64>)
  >('rq_jma_http_catalog_numbers_v1');

  static void requireNumbersAbi() {
    try {
      _numbers;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue numbers ABI unavailable: $error');
    }
  }

  static List<double> rowNumbers(List<Object?> values) => using((arena) {
    final bytes = JsonUtf8Encoder().convert([
      for (final value in values) [value is num, (value?.toString() ?? '').codeUnits],
    ]);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final output = arena<Uint64>(4);
    if (_numbers(input, bytes.length, output) != 1) {
      throw StateError('Native JMA HTTP catalogue numbers rejected input');
    }
    return [for (var i = 0; i < 4; i++)
      (ByteData(8)..setUint64(0, output[i])).getFloat64(0)];
  });
  static final _maxScale = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Pointer<Uint16>, Size), int Function(Pointer<Uint16>, int)
  >('rq_jma_http_catalog_max_scale_v1');

  static void requireMapAbi() {
    try {
      _maxScale;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA HTTP catalogue map ABI unavailable: $error');
    }
  }

  static int reportScale(String text) => using((arena) {
    final input = arena<Uint16>(text.length + 1);
    input.asTypedList(text.length).setAll(0, text.codeUnits);
    return _maxScale(input, text.length);
  });
}
