import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

typedef _NativeJson = IntPtr Function(
  Pointer<Uint8>,
  Size,
  Pointer<Uint8>,
  Size,
);
typedef _DartJson = int Function(Pointer<Uint8>, int, Pointer<Uint8>, int);

abstract final class NativeJmaCmtList {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;

  static final _list = StationCoreLibrary.library
      .lookupFunction<_NativeJson, _DartJson>('rq_jma_cmt_catalog_list_v1');
  static final _detail = StationCoreLibrary.library
      .lookupFunction<_NativeJson, _DartJson>('rq_jma_cmt_catalog_detail_v1');
  static final _evict = StationCoreLibrary.library
      .lookupFunction<_NativeJson, _DartJson>(
        'rq_jma_cmt_catalog_detail_evict_v1',
      );
  static final _plan = StationCoreLibrary.library
      .lookupFunction<Int64 Function(Uint8, Int64), int Function(int, int)>(
        'rq_jma_cmt_catalog_plan_v1',
      );
  static final _current = StationCoreLibrary.library
      .lookupFunction<Uint8 Function(Int64, Int64), int Function(int, int)>(
        'rq_jma_cmt_catalog_current_v1',
      );
  static final _detailAction = StationCoreLibrary.library
      .lookupFunction<Uint8 Function(Size, Uint8), int Function(int, int)>(
        'rq_jma_cmt_catalog_detail_action_v1',
      );

  static const _candidate = bool.fromEnvironment('RQ_JMA_CMT_RUST_CANDIDATE');
  static bool get selectedByBuild => _candidate && supported;
  static bool get listSelectedByBuild => supported;

  static void requireListProjectionAbi() {
    try {
      _list;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA CMT list ABI unavailable: $error');
    }
  }

  static final _product = StationCoreLibrary.library
      .lookupFunction<_NativeJson, _DartJson>('rq_jma_cmt_catalog_product_v1');
  static final _latest = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Pointer<Int64>, Size),
        int Function(Pointer<Int64>, int)
      >('rq_jma_cmt_catalog_latest_v1');
  static final _publishAction = StationCoreLibrary.library
      .lookupFunction<Uint8 Function(Uint8, Uint8), int Function(int, int)>(
        'rq_jma_cmt_catalog_publish_action_v1',
      );

  static int latestIndex(List<int> clocks) => using((arena) {
    final input = arena<Int64>(clocks.length + 1);
    input.asTypedList(clocks.length).setAll(0, clocks);
    return _latest(input, clocks.length);
  });

  static int publishAction(bool hasRow, bool firstLoad) =>
      _publishAction(hasRow ? 1 : 0, firstLoad ? 1 : 0);

  static Map<String, dynamic> product(Map<String, dynamic> source) {
    requireAbi();
    final numeric = ByteData(8);
    Object? encode(Object? value) {
      if (value is double) {
        numeric.setFloat64(0, value);
        return {r'$cmtF64': numeric.getInt64(0)};
      }
      if (value is Map) {
        return {
          for (final item in value.entries)
            item.key.toString(): encode(item.value),
        };
      }
      if (value is List) return value.map(encode).toList();
      return value;
    }

    final bytes = JsonUtf8Encoder().convert(encode(source));
    final result = _json(_product, bytes, 'product') as Map<String, dynamic>;
    for (final name in const [
      'magnitude',
      'depth',
      'latitude',
      'longitude',
      'centroidDepth',
    ]) {
      result[name] = _number(result[name], numeric);
    }
    if (result['tensorNed'] case final List tensor) {
      result['tensorNed'] = [
        for (final value in tensor) _number(value, numeric)!,
      ];
    }
    if (result['metadata'] case final Map<String, dynamic> metadata) {
      for (final name in const [
        'centroidLatitude',
        'centroidLongitude',
        'nonDoubleCoupleRatio',
        'varianceReduction',
        'doubleCoupleRatio',
      ]) {
        metadata[name] = _number(metadata[name], numeric);
      }
    }
    return result;
  }

  static int plan(int phase, int fact) => _plan(phase, fact);
  static bool isCurrent(int expected, int observed) =>
      _current(expected, observed) == 1;
  static int detailAction(int pathLength, bool hasCached) =>
      _detailAction(pathLength, hasCached ? 1 : 0);

  static void requireAbi() {
    try {
      _list;
      _plan;
      _detail;
      _current;
      _detailAction;
      _product;
      _latest;
      _publishAction;
      _evict;
    } on ArgumentError catch (error) {
      throw StateError('Required native JMA CMT list ABI unavailable: $error');
    }
  }

  static Object? _json(
    _DartJson fn,
    List<int> bytes,
    String operation, {
    bool allowEmpty = false,
  }) {
    return using((arena) {
      final input = arena<Uint8>(bytes.length + 1);
      input.asTypedList(bytes.length).setAll(0, bytes);
      final size = fn(input, bytes.length, nullptr, 0);
      if (size == 0 && allowEmpty) return null;
      if (size < 2)
        throw StateError('Native JMA CMT $operation rejected input');
      final output = arena<Uint8>(size);
      if (fn(input, bytes.length, output, size) != size) {
        throw StateError('Native JMA CMT $operation output changed size');
      }
      return jsonDecode(utf8.decode(output.asTypedList(size)));
    });
  }

  static double? _number(Object? wire, ByteData bits) {
    if (wire == null) return null;
    bits.setInt64(0, wire as int);
    return bits.getFloat64(0);
  }

  static List<String> evictions(
    Iterable<String> active,
    Iterable<String> cached,
  ) {
    final wire = JsonUtf8Encoder().convert([active.toList(), cached.toList()]);
    return (_json(_evict, wire, 'cache policy') as List).cast<String>();
  }

  static List<Map<String, dynamic>> parse(String html) {
    requireListProjectionAbi();
    final rows = _json(_list, utf8.encode(html), 'list') as List;
    final bits = ByteData(8);
    return [
      for (final row in rows.cast<List<dynamic>>())
        {
          'eventId': row[0] as String,
          'originTime': row[1] as String,
          'latitude': _number(row[2], bits),
          'longitude': _number(row[3], bits),
          'depth': _number(row[4], bits),
          'magnitude': _number(row[5], bits),
          'centroidDepth': null,
          'nodalPlane1': row[6] as String,
          'nodalPlane2': row[7] as String,
          'reviewType': 'reviewed',
          'location': row[8] as String,
          if (row[9] != null) '_detailPath': row[9] as String,
        },
    ];
  }

  static Map<String, dynamic>? parseDetail(String html) {
    final detail = _json(
      _detail,
      utf8.encode(html),
      'detail',
      allowEmpty: true,
    ) as Map<String, dynamic>?;
    if (detail == null) return null;
    final bits = ByteData(8);
    detail['centroidDepth'] = _number(detail['centroidDepth'], bits);
    final metadata = detail['cmtMetadata'] as Map<String, dynamic>;
    for (final name in const [
      'centroidLatitude',
      'centroidLongitude',
      'nonDoubleCoupleRatio',
      'varianceReduction',
    ]) {
      metadata[name] = _number(metadata[name], bits);
    }
    return detail;
  }
}
