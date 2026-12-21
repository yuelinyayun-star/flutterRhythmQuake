import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'hinet_aqua_native_unavailable.dart';
import 'native_station_core_library_io.dart';

abstract final class NativeHinetAquaCmt {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_HINET_AQUA_CMT_RUST_CANDIDATE',
  );
  static final _wire = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Uint8, Pointer<Uint8>, Size, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)
      >('rq_hinet_aqua_cmt_v1');

  static void requireAbi() {
    // The tie permutation intentionally matches an implementation detail of
    // this exact Dart SDK, not its documented List.sort contract.
    final sdkVersion = Platform.version.split(' ').first;
    if (sdkVersion != '3.13.5') {
      throw HinetAquaNativeUnavailable(
        'Hi-net AQUA sort parity needs verification on Dart $sdkVersion',
      );
    }
    try {
      _wire;
      try {
        if (_run(9, '') != 1) {
          throw StateError('unsupported runtime protocol');
        }
      } on StateError catch (e) {
        throw HinetAquaNativeUnavailable(
          'Required native Hi-net AQUA CMT runtime ABI unavailable: ${e.message}',
        );
      }
    } on ArgumentError catch (e) {
      throw HinetAquaNativeUnavailable('Required native Hi-net AQUA CMT ABI unavailable: $e');
    }
  }

  static Object? _run(int phase, String raw) => using((arena) {
    final bytes = utf8.encode(raw);
    final input = arena<Uint8>(bytes.length + 1);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final needed = _wire(phase, input, bytes.length, nullptr, 0);
    if (needed < 1)
      throw StateError('Native Hi-net AQUA rejected phase $phase');
    final out = arena<Uint8>(needed);
    if (_wire(phase, input, bytes.length, out, needed) != needed) {
      throw StateError('Native Hi-net AQUA response size changed');
    }
    return jsonDecode(utf8.decode(out.asTypedList(needed)));
  });

  static List<Object>? transition(int event, List<Object> state) =>
      (_run(7, jsonEncode([event, ...state])) as List?)?.cast<Object>();
  static Uri requestUri(int year, int month) =>
      Uri.parse(_run(8, jsonEncode([year, month])) as String);
  static Duration get period => Duration(milliseconds: _run(3, '') as int);
  static bool httpOk(int code) => _run(4, jsonEncode(code)) == true;
  static bool sameGeneration(int current, int expected) =>
      _run(5, jsonEncode([current, expected])) == true;
  static bool idle(bool active) => _run(6, jsonEncode(active)) == true;
  static List<DateTime> months(int year, int month) =>
      (_run(1, jsonEncode([year, month])) as List)
          .map((pair) => DateTime.utc(pair[0] as int, pair[1] as int, 1))
          .toList();

  static List<int> order(List<String> times) =>
      (_run(2, jsonEncode(times)) as List).cast<int>();

  static List<Map<String, dynamic>> list(String html) {
    final rows = (_run(0, html) as List).cast<Map<String, dynamic>>();
    for (final row in rows) {
      final t = (row.remove('originCivil') as List).cast<int>();
      row['originTime'] = DateTime.utc(
        t[0],
        t[1],
        t[2],
        t[3],
        t[4],
        t[5],
      ).toIso8601String();
      for (final key in [
        'latitude',
        'longitude',
        'depth',
        'centroidDepth',
        'magnitude',
        'quality',
      ]) {
        if (row[key] is String) row[key] = double.parse(row[key] as String);
      }
      final meta = row['cmtMetadata'] as Map<String, dynamic>;
      if (meta['varianceReduction'] is String) {
        meta['varianceReduction'] = double.parse(
          meta['varianceReduction'] as String,
        );
      }
    }
    return rows;
  }
}
