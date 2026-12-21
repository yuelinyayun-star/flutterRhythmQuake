import 'dart:convert';
import 'dart:typed_data';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../../models/quake_message.dart';
import '../wolfx_policy_io.dart' as wolfx;
import '../wolfx_policy_portable.dart' show WolfxCatalogue;
import '../native_station_core_library_io.dart';

abstract final class NativeCencCatalog {
  static bool get enabled => Platform.isWindows && StationCoreLibrary.supported;
  static final _gate = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Uint8, Int64), int Function(int, int)
  >('rq_cenc_http_catalog_gate_v1');

  static void requireAbi() {
    try {
      _gate;
    } on ArgumentError catch (error) {
      throw StateError('Required native CENC HTTP catalogue gate ABI unavailable: $error');
    }
  }

  static bool gate(int phase, int fact) => _gate(phase, fact) == 1;
  static final _schedule = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Uint8, Uint8, Int64), int Function(int, int, int)
  >('rq_cenc_http_catalog_schedule_v1');

  static void requireScheduleAbi() {
    try {
      _schedule;
    } on ArgumentError catch (error) {
      throw StateError('Required native CENC HTTP catalogue schedule ABI unavailable: $error');
    }
  }

  static bool startTimer(bool active) => _schedule(0, active ? 1 : 0, 0) == 1;
  static bool admitPoll(int? ageUs) =>
      _schedule(1, ageUs == null ? 0 : 1, ageUs ?? 0) == 1;
  static Duration duration(int phase) => Duration(microseconds: _schedule(phase, 0, 0));

  static const selectedRowsByBuild = true;
  static final _rows = StationCoreLibrary.library.lookupFunction<
    IntPtr Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size),
    int Function(Pointer<Uint8>, int, Pointer<Uint8>, int)
  >('rq_cenc_http_catalog_rows_v1');

  static void requireRowsAbi() {
    try {
      _rows;
      for (final symbol in const ['rq_wolfx_cenc_list_id', 'rq_wolfx_cenc_list_review']) {
        if (!StationCoreLibrary.library.providesSymbol(symbol)) {
          throw ArgumentError('Missing shared Rust CENC field $symbol');
        }
      }
    } on ArgumentError catch (error) {
      throw StateError('Required native CENC HTTP catalogue rows ABI unavailable: $error');
    }
  }

  static List<QuakeMessage> rows(Map<String, dynamic> original) {
    requireRowsAbi();
    final numbers = ByteData(8);
    double number(Object? value) {
      numbers.setInt64(0, value as int);
      return numbers.getFloat64(0);
    }
    Object? facts(Object? value) {
      if (value is double) {
        numbers.setFloat64(0, value);
        return {'f64': numbers.getInt64(0)};
      }
      if (value == null || value is String || value is int || value is bool) return value;
      return const {'other': true};
    }
    const fields = ['originTime', 'time', 'ReportTime', 'location', 'placeName',
      'type', 'reviewType', 'intensity', 'maxIntensity', 'magnitude', 'Magnitude',
      'depth', 'Depth', 'latitude', 'Latitude', 'longitude', 'Longitude'];
    final payload = [
      for (final entry in original.entries)
        [entry.key, if (entry.value case final Map<String, dynamic> row) {
          'fields': {for (final key in fields) key: facts(row[key])},
          'texts': {for (final key in const ['location','placeName','type','reviewType'])
            key: row[key]?.toString()},
        } else null],
    ];
    final data = JsonUtf8Encoder().convert(payload);
    final wire = using((arena) {
      final input = arena<Uint8>(data.length+1);
      input.asTypedList(data.length).setAll(0, data);
      final size = _rows(input,data.length,nullptr,0);
      if (size < 2) throw StateError('Native CENC HTTP catalogue rows rejected input');
      final output = arena<Uint8>(size);
      if (_rows(input,data.length,output,size) != size) {
        throw StateError('Native CENC HTTP catalogue rows output changed size');
      }
      return jsonDecode(utf8.decode(output.asTypedList(size))) as Map<String,dynamic>;
    });

    if (wire['failure'] case final String failure) {
      final entry = original[wire['key']] as Map<String,dynamic>;
      // Keep the existing failure surface of the transport callback.
      if (failure == 'origin') (entry['originTime'] ?? entry['time']) as String?;
      if (failure == 'report') entry['ReportTime'] as String?;
      if (failure == 'intensity') number(wire['intensity']).round();
      throw StateError('Native CENC HTTP catalogue row reported an unknown failure');
    }

    DateTime? materialize(Object? wire) {
      if (wire is! Map || wire['civil'] is! List) return null;
      final c = (wire['civil'] as List).cast<int>();
      if (wire['normalizeUtc'] != true) return DateTime(c[0],c[1],c[2],c[3],c[4],c[5],c[6]~/1000,c[6]%1000);
      final v = DateTime.utc(c[0],c[1],c[2],c[3],c[4],c[5],c[6]~/1000,c[6]%1000);
      return DateTime(v.year,v.month,v.day,v.hour,v.minute,v.second,v.millisecond,v.microsecond);
    }

    final catalogue = wolfx.openCatalogue();
    if (catalogue == null) {
      throw StateError('Required native HTTP CENC shared catalogue ABI unavailable');
    }
    try {
      return [
        for (final row in (wire['rows'] as List).cast<Map<String,dynamic>>())
          _message(row, original, number, materialize, catalogue),
      ];
    } finally {
      catalogue.close();
    }
  }

  static QuakeMessage _message(
    Map<String,dynamic> row, Map<String,dynamic> original, double Function(Object?) number,
    DateTime? Function(Object?) materialize, WolfxCatalogue catalogue,
  ) {
    final origin = materialize(row['origin']);
    final latitude = number(row['latitude']);
    final longitude = number(row['longitude']);
    final review = catalogue.review(row['rawReview'] as String);
    return QuakeMessage(
      source: QuakeSourceType.cenc,
      eventId: catalogue.cencEventId(original[row['key']] as Map<String,dynamic>,origin,latitude,longitude),
      location: row['location'] as String, magnitude: number(row['magnitude']),
      latitude: latitude, longitude: longitude, depth: number(row['depth']),
      originTime: origin ?? DateTime.now(), maxIntensity: row['maxIntensity'] as int,
      isHistory: true, isTest: false, isInfoEvent: true,
      infoTypeName: review.label, reviewType: review.type,
      reportTime: materialize(row['report']), timeZone: 8, apiTypeLabel: 'Wolfx',
    );
  }

}
