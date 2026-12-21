import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../native_station_core_library_io.dart';

abstract final class NativeCwaCatalog {
  static bool get enabled => Platform.isWindows && StationCoreLibrary.supported;
  static final _envelope = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Uint8, Size, Uint8),
    int Function(int, int, int)
  >('rq_cwa_http_catalog_envelope_v1');

  static void requireAbi() {
    try {
      _envelope;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP catalog ABI unavailable: $error');
    }
  }

  static int envelope(List<dynamic>? rows) => _envelope(
    rows == null ? 0 : 1,
    rows?.length ?? 0,
    rows != null && rows.isNotEmpty && rows.first is Map ? 1 : 0,
  );
  static final _detail = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8, Pointer<Uint8>, Size, Int64),
    int Function(int, Pointer<Uint8>, int, int)
  >('rq_cwa_http_detail_policy_v1');

  static void requireDetailAbi() {
    try {
      _detail;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP detail policy ABI unavailable: $error');
    }
  }

  static Object? _wireScalar(Object? value) => switch (value) {
    String v => v.codeUnits,
    double v when !v.isFinite => v.toString(),
    num() || bool() || null => value,
    _ => const <String, Object?>{},
  };

  static bool detailMatches(List<Object?> a, List<Object?> b) => using((arena) {
    final bytes = JsonUtf8Encoder().convert([
      a.map(_wireScalar).toList(),
      b.map(_wireScalar).toList(),
    ]);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final result = _detail(0, input, bytes.length, 0);
    if (result < 0) throw StateError('Native CWA HTTP detail policy rejected input');
    return result == 1;
  });

  static bool detailFresh(int ageUs) => _detail(1, nullptr, 0, ageUs) == 1;
  static bool detailOverCapacity(int size) => _detail(2, nullptr, 0, size) == 1;
  static bool detailJoin(bool active) => _detail(3, nullptr, 0, active ? 1 : 0) == 1;

  static final _ranks = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_cwa_http_county_ranks_v1');
  static final _free = StationCoreLibrary.library.lookupFunction<
    Void Function(Pointer<Uint8>, Size),
    void Function(Pointer<Uint8>, int)
  >('rq_cwa_http_county_ranks_free_v1');

  static void requireRanksAbi() {
    try {
      _ranks;
      _free;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP county ranks ABI unavailable: $error');
    }
  }

  static List<dynamic> countyRanks(List<Object?> wire) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final output = _ranks(input, bytes.length, size);
    if (output == nullptr) throw StateError('Native CWA county ranks rejected input');
    try {
      return jsonDecode(utf8.decode(output.asTypedList(size.value))) as List;
    } finally {
      _free(output, size.value);
    }
  });
  static final _poll = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Uint8, Int64, Int64, Int64),
    int Function(int, int, int, int)
  >('rq_cwa_http_poll_policy_v1');

  static void requirePollAbi() {
    try {
      _poll;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP poll policy ABI unavailable: $error');
    }
  }

  static bool pollAdmit(bool busy, int? pushAge) =>
      _poll(0, busy ? 1 : 0, pushAge == null ? 0 : 1, pushAge ?? 0) == 1;
  static bool pollCurrent(int issued, int current) => _poll(1, issued, current, 0) == 1;
  static int pollStop(int generation) => _poll(2, generation, 0, 0);
  static Duration pollDuration(int which) => Duration(microseconds: _poll(which, 0, 0, 0));

  static final _row = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_cwa_http_row_fields_v1');

  static void requireRowAbi() {
    try {
      _row;
      _free;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP row fields ABI unavailable: $error');
    }
  }

  static List<dynamic>? rowFields(Map<String, Object?> wire) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final output = _row(input, bytes.length, size);
    if (output == nullptr) throw StateError('Native CWA row fields rejected input');
    try {
      return jsonDecode(utf8.decode(output.asTypedList(size.value))) as List?;
    } finally {
      _free(output, size.value);
    }
  });

  static final _selection = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8, Pointer<Uint16>, Size, Pointer<Uint16>, Size, Size, Pointer<Uint16>),
    int Function(int, Pointer<Uint16>, int, Pointer<Uint16>, int, int, Pointer<Uint16>)
  >('rq_cwa_http_selection_v1');

  static void requireSelectionAbi() {
    try {
      _selection;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP selection ABI unavailable: $error');
    }
  }

  static Pointer<Uint16> _selectionUnits(Arena arena, String? text) {
    if (text == null) return nullptr;
    final units = text.codeUnits;
    return arena<Uint16>(units.length + 1)
      ..asTypedList(units.length).setAll(0, units);
  }

  static bool attachedSummary(String selected, String? reported, int numericMask) =>
      using((arena) => _selection(0, _selectionUnits(arena, reported),
        reported?.length ?? 0, _selectionUnits(arena, selected), selected.length,
        numericMask, nullptr) == 1);

  static int summaryChoice(int count) => _selection(1, nullptr, 0, nullptr, 0, count, nullptr);

  static String? detailKey(String? id, String md5) => using((arena) {
    final size = (id?.length ?? 0) + md5.length + 1;
    final result = arena<Uint16>(size);
    final used = _selection(2, _selectionUnits(arena, id), id?.length ?? 0,
      _selectionUnits(arena, md5), md5.length, size, result);
    if (used < 0) throw StateError('Native CWA HTTP selection rejected key');
    return used == 0 ? null : String.fromCharCodes(result.asTypedList(used));
  });
  static final _admission = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Uint8, Int32), int Function(int, int)
  >('rq_cwa_http_admission_v1');

  static void requireAdmissionAbi() {
    try {
      _admission;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP admission ABI unavailable: $error');
    }
  }

  static bool admitHttp(int phase, int observed) => _admission(phase, observed) == 1;
  static final _cachePlan = StationCoreLibrary.library.lookupFunction<
    Size Function(Uint8, Size, Size), int Function(int, int, int)
  >('rq_cwa_http_cache_plan_v1');

  static void requireCachePlanAbi() {
    try {
      _cachePlan;
    } on ArgumentError catch (error) {
      throw StateError('Required native CWA HTTP cache plan ABI unavailable: $error');
    }
  }

  static int cachedDetailAction(bool exists, bool valid) =>
      _cachePlan(0, exists ? 1 : 0, valid ? 1 : 0);
  static int detailEvictions(int count) => _cachePlan(1, count, 0);
}
