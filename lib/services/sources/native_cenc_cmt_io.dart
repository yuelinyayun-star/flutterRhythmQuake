import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_cenc_cmt_types.dart';
import 'native_station_core_library_io.dart';

abstract final class NativeCencCmt {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_CENC_CMT_HTML_RUST_CANDIDATE',
  );
  static final _wire = StationCoreLibrary.library.lookupFunction<
      IntPtr Function(Uint8, Pointer<Uint8>, Size, Pointer<Uint8>, Size),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)
  >('rq_cenc_cmt_html_v1');

  static void requireAbi() {
    try {
      if (_run(9, '') != 1) {
        throw StateError('incompatible CENC CMT protocol');
      }
    } on ArgumentError catch (error) {
      throw CencCmtNativeUnavailable('Required native CENC CMT HTML ABI unavailable: $error');
    } on StateError catch (error) {
      throw CencCmtNativeUnavailable('Required native CENC CMT HTML ABI unavailable: $error');
    }
  }

  static Object? _run(int phase, String data) => using((arena) {
    final bytes = utf8.encode(data);
    final input = arena<Uint8>(bytes.length + 1);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final needed = _wire(phase, input, bytes.length, nullptr, 0);
    if (needed < 1) throw StateError('Native CENC CMT rejected phase $phase');
    final output = arena<Uint8>(needed);
    if (_wire(phase, input, bytes.length, output, needed) != needed) {
      throw StateError('Native CENC CMT response length changed');
    }
    return jsonDecode(utf8.decode(output.asTypedList(needed)));
  });

  static List<CencNativeCmtRequest> get requests => (_run(2, '') as List)
      .map((p) => (uri: Uri.parse(p[0] as String), mode: p[1] as String, review: p[2] as String))
      .toList();

  static bool generationMatches(int active, int expected) =>
      _run(3, jsonEncode([active, expected])) == true;

  static List<Object> transition(int op, List<Object> state) =>
      (_run(4, jsonEncode([op, ...state])) as List).cast<Object>();
  static Duration get period => Duration(milliseconds: _run(5, '') as int);
  static Duration get timeout => Duration(milliseconds: _run(6, '') as int);
  static bool acceptsStatus(int status) => _run(7, jsonEncode(status)) == true;
  static bool idle(bool active) => _run(8, jsonEncode(active)) == true;

  static List<Map<String, dynamic>> parse(String html, String review) {
    final rows = (_run(0, jsonEncode([html, review])) as List)
        .cast<Map<String, dynamic>>();
    for (final row in rows) {
      for (final key in ['latitude','longitude','depth','magnitude','centroidDepth']) {
        if (row[key] is String) row[key] = double.parse(row[key] as String);
      }
    }
    return rows;
  }

  static List<Map<String, dynamic>> merge(List<List<Map<String, dynamic>>> rows) {
    final ids = rows
        .map((list) => list.map((row) => row['eventId']?.toString() ?? '').toList())
        .toList();
    final order = _run(1, jsonEncode(ids)) as List;
    return order.map((p) => rows[p[0] as int][p[1] as int]).toList();
  }
}
