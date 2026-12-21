import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeEmscAdmission {
  static bool get webRequested => false;
  static bool get webReady => false;
  static bool acceptHttpStatus(int code) => code == 200;
  static int timeoutMs() => 15000;
  static bool active(bool running, int generation, int owner) =>
      running && generation == owner;
  static bool get windowsDefault =>
      Platform.isWindows && StationCoreLibrary.supported;

  static final _admit = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Double, Uint8, Uint8, Uint8, Uint8, Int64, Uint8, Int64, Uint8),
    int Function(double, int, int, int, int, int, int, int, int)
  >('rq_emsc_admit_v1');

  static void requireAbi() {
    try {
      _admit;
    } on ArgumentError catch (error) {
      throw StateError('Required native EMSC admission ABI unavailable: $error');
    }
  }

  static final _retry = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Int64, Uint64),
    int Function(int, int)
  >('rq_emsc_retry_delay_v1');

  static int retryDelayMillis(int base, int failures) => _retry(base, failures);

  static void requireRetryAbi() {
    try {
      _retry;
    } on ArgumentError catch (error) {
      throw StateError('Required native EMSC retry ABI unavailable: $error');
    }
  }

  static final _retained = StationCoreLibrary.library.lookupFunction<
    Int64 Function(Pointer<Int64>, Size, Pointer<Uint32>),
    int Function(Pointer<Int64>, int, Pointer<Uint32>)
  >('rq_emsc_retained_order_v1');

  static void requireRetentionAbi() {
    try {
      _retained;
    } on ArgumentError catch (error) {
      throw StateError('Required native EMSC retention ABI unavailable: $error');
    }
  }

  static List<int> retainedOrder(List<int> clocks) => using((arena) {
    if (clocks.isEmpty) return <int>[];
    final input = arena<Int64>(clocks.length);
    input.asTypedList(clocks.length).setAll(0, clocks);
    final output = arena<Uint32>(clocks.length);
    final count = _retained(input, clocks.length, output);
    if (count < 0 || count > clocks.length) {
      throw StateError('Native EMSC retained order rejected: $count');
    }
    return List<int>.of(output.asTypedList(count));
  });

  static final _feature = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_emsc_project_feature_v1');
  static final _freeFeature = StationCoreLibrary.library.lookupFunction<
    Void Function(Pointer<Uint8>, Size),
    void Function(Pointer<Uint8>, int)
  >('rq_emsc_project_feature_free_v1');

  static void requireFeatureAbi() {
    try {
      _feature;
      _freeFeature;
    } on ArgumentError catch (error) {
      throw StateError('Required native EMSC feature projection ABI unavailable: $error');
    }
  }

  static final _display = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_emsc_project_display_v1');

  static void requireDisplayAbi() {
    try {
      _display;
      _freeFeature;
    } on ArgumentError catch (error) {
      throw StateError('Required native EMSC display projection ABI unavailable: $error');
    }
  }

  static (String, int) projectDisplay(Map<String, Object?> fields) {
    final result = _project(fields, _display);
    if (result == null) throw StateError('Native EMSC display projection rejected record');
    return (
      String.fromCharCodes((result['location'] as List).cast<int>()),
      result['intensity'] as int,
    );
  }

  static Map<String, dynamic>? projectFeature(Map<String, Object?> fields) =>
      _project(fields, _feature);

  static Map<String, dynamic>? _project(
    Map<String, Object?> fields,
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>) call,
  ) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(fields);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = call(input, bytes.length, size);
    if (result == nullptr) throw StateError('Native EMSC projection failed');
    try {
      return jsonDecode(utf8.decode(result.asTypedList(size.value))) as Map<String, dynamic>?;
    } finally {
      _freeFeature(result, size.value);
    }
  });

  static final _liveEnvelope = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Pointer<Uint8>, Size, Uint8),
    int Function(Pointer<Uint8>, int, int)
  >('rq_emsc_accept_live_envelope_v1');
  static final _historyEnvelope = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Uint8),
    int Function(int)
  >('rq_emsc_accept_history_envelope_v1');

  static void requireEnvelopeAbi() {
    try {
      _liveEnvelope;
      _historyEnvelope;
    } on ArgumentError catch (error) {
      throw StateError('Required native EMSC envelope ABI unavailable: $error');
    }
  }

  static bool acceptHistoryEnvelope(bool hasList) =>
      _historyEnvelope(hasList ? 1 : 0) == 1;

  static bool acceptLiveEnvelope(String? action, bool hasMap) => using((arena) {
    final bytes = utf8.encode(action ?? '');
    final input = arena<Uint8>(bytes.length + 1);
    input.asTypedList(bytes.length).setAll(0, bytes);
    return _liveEnvelope(input, bytes.length, hasMap ? 1 : 0) == 1;
  });

  static bool admit({
    required double magnitude,
    required bool existing,
    required bool live,
    required bool seenLive,
    required int? oldMicros,
    required int? newMicros,
    required bool shallowEqual,
  }) => _admit(
    magnitude,
    existing ? 1 : 0,
    live ? 1 : 0,
    seenLive ? 1 : 0,
    oldMicros == null ? 0 : 1,
    oldMicros ?? 0,
    newMicros == null ? 0 : 1,
    newMicros ?? 0,
    shallowEqual ? 1 : 0,
  ) == 1;
}
