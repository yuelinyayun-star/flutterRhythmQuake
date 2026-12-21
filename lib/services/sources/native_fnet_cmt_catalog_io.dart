import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:euc/euc.dart';
import 'package:ffi/ffi.dart';

import 'fnet_request_plan_unavailable.dart';
import 'native_station_core_library_io.dart';

abstract final class NativeFnetCmtCatalog {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_FNET_CMT_CATALOG_RUST_CANDIDATE',
    defaultValue: true,
  );
  static final _wire = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Uint8, Pointer<Uint8>, Size, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)
      >('rq_fnet_cmt_catalog_v1');

  static const cacheSelectedByBuild = bool.fromEnvironment(
    'RQ_FNET_CMT_CACHE_RUST_CANDIDATE',
    defaultValue: true,
  );
  static const scheduleSelectedByBuild = bool.fromEnvironment(
    'RQ_FNET_CMT_SCHEDULE_RUST_CANDIDATE',
    defaultValue: true,
  );
  static final _schedule = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Uint8, Int64, Int64),
        int Function(int, int, int)
      >('rq_fnet_cmt_schedule_v1');

  static int schedule(int phase, [int a = 0, int b = 0]) {
    final value = _schedule(phase, a, b);
    if (value < 0)
      throw StateError('Native F-net CMT schedule rejected phase $phase');
    return value;
  }

  static void requireAbi() {
    try {
      _wire;
    } on ArgumentError catch (e) {
      throw StateError(
        'Required native F-net CMT catalogue ABI unavailable: $e',
      );
    }
  }

  static void requireScheduleAbi() {
    try {
      _wire;
      if (_schedule(7, 0, 0) != 1) {
        throw FnetRequestPlanUnavailable("incompatible protocol");
      }
      if (_schedule(9, 0, 0) != 1) {
        throw FnetRequestPlanUnavailable("incompatible lifecycle protocol");
      }
    } on ArgumentError catch (e) {
      throw FnetRequestPlanUnavailable(e.toString());
    }
  }

  static Object? _run(int phase, String text) => using((arena) {
    final bytes = utf8.encode(text);
    final input = arena<Uint8>(bytes.length + 1);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = _wire(phase, input, bytes.length, nullptr, 0);
    if (size < 1) throw StateError('Native F-net CMT catalogue rejected input');
    final out = arena<Uint8>(size);
    if (_wire(phase, input, bytes.length, out, size) != size) {
      throw StateError('Native F-net CMT catalogue output length changed');
    }
    return jsonDecode(utf8.decode(out.asTypedList(size)));
  });
  static void _restore(Map<String, dynamic> map, Iterable<String> fields) {
    for (final key in fields) {
      final value = map[key];
      if (value is String) map[key] = double.parse(value);
    }
  }

  static List<Map<String, dynamic>> list(List<int> body) {
    final rows = (_run(0, EucJP().decode(body)) as List)
        .cast<Map<String, dynamic>>();
    for (final row in rows) {
      final t = (row.remove('originCivil') as List).cast<int>();
      row['originTime'] = DateTime.utc(
        t[0],
        t[1],
        t[2],
        t[3],
        t[4],
      ).toIso8601String();
      _restore(row, [
        'latitude',
        'longitude',
        'depth',
        'magnitude',
        'centroidDepth',
        'quality',
      ]);
    }
    return rows;
  }

  static Map<String, dynamic>? detail(List<int> body) {
    final result = _run(1, EucJP().decode(body)) as Map<String, dynamic>?;
    if (result == null) return null;
    _restore(result, ['centroidDepth']);
    final metadata = result['cmtMetadata'] as Map<String, dynamic>?;
    if (metadata != null)
      _restore(metadata, [
        'centroidLatitude',
        'centroidLongitude',
        'varianceReduction',
      ]);
    return result;
  }

  static String listRequestBody(int year, int month) =>
      _run(3, jsonEncode([year, month])) as String;
  static String detailRequestId(String rawId) => _run(4, rawId) as String;
  static bool sameReview(String cached, String current) =>
      _run(5, jsonEncode([cached, current])) == true;

  static List<Object>? lifecycle(int event, List<Object> state) =>
      (_run(6, jsonEncode([event, ...state])) as List?)?.cast<Object>();

  static void requireCacheAbi() {
    try {
      if (_run(10, '') != 1) {
        throw StateError('incompatible cache policy protocol');
      }
    } on ArgumentError catch (e) {
      throw FnetRequestPlanUnavailable('cache policy unavailable: $e');
    } on StateError catch (e) {
      throw FnetRequestPlanUnavailable('cache policy unavailable: ' + e.message);
    }
  }

  static int cacheAction(String id, String? cachedReview, String review) =>
      _run(11, jsonEncode([id, cachedReview, review])) as int;

  static List<String> expiredCacheKeys(
    Iterable<String> keys,
    Iterable<String> current,
  ) => (_run(13, jsonEncode([keys.toList(), current.toList()])) as List)
      .cast<String>();

  static bool complete(Map<String, dynamic>? detail) =>
      _run(
        2,
        jsonEncode({
          'location': detail?['location']?.toString(),
          'nodalPlane1': detail?['nodalPlane1']?.toString(),
          'nodalPlane2': detail?['nodalPlane2']?.toString(),
        }),
      ) ==
      true;
}
