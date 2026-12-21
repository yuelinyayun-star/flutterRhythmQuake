import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

abstract final class NativeUsgsPoll {
  static const webDefault = false;
  static bool get windowsDefault =>
      Platform.isWindows && StationCoreLibrary.supported;

  static final _plan = StationCoreLibrary.library.lookupFunction<
    Int32 Function(Uint8, Uint16, Uint8, Uint8, Size),
    int Function(int, int, int, int, int)
  >('rq_usgs_poll_plan_v1');

  static void requireAbi() {
    try {
      _plan;
    } on ArgumentError catch (error) {
      throw StateError('Required native USGS poll ABI unavailable: $error');
    }
  }

  static bool acceptHttp(int status) => _plan(0, status, 0, 0, 0) >= 0;
  static int plan(int status, bool bodyIsMap, int featuresKind, int count) =>
      _plan(1, status, bodyIsMap ? 1 : 0, featuresKind, count);
}


abstract final class NativeUsgsFeatureMetadata {
  static final _project = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_usgs_feature_metadata_v1');
  static final _free = StationCoreLibrary.library.lookupFunction<
    Void Function(Pointer<Uint8>, Size),
    void Function(Pointer<Uint8>, int)
  >('rq_usgs_feature_metadata_free_v1');

  static void requireAbi() {
    try {
      _project;
      _free;
    } on ArgumentError catch (error) {
      throw StateError('Required native USGS feature metadata ABI unavailable: $error');
    }
  }

  static Map<String, dynamic> project(Map<String, Object?> wire) =>
      _projectUsgs(wire, _project) as Map<String, dynamic>;
}

Object? _projectUsgs(
  Map<String, Object?> wire,
  Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>) call,
) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    final outputSize = arena<Size>();
    input.asTypedList(bytes.length).setAll(0, bytes);
    final output = call(input, bytes.length, outputSize);
    if (output == nullptr) throw StateError('Native USGS feature projection rejected');
    try {
      return jsonDecode(utf8.decode(output.asTypedList(outputSize.value)));
    } finally {
      NativeUsgsFeatureMetadata._free(output, outputSize.value);
    }
  });


abstract final class NativeUsgsFeatureNumbers {
  static final _numbers = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_usgs_feature_numbers_v1');

  static void requireAbi() {
    try {
      _numbers;
      NativeUsgsFeatureMetadata._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native USGS feature numbers ABI unavailable: $error');
    }
  }

  static (double?, double?, double?, double?) project(Map<String, Object?> wire) {
    final row = _projectUsgs(wire, _numbers) as List;
    final scratch = ByteData(8);
    double? number(int index) {
      final bits = row[index] as List?;
      if (bits == null) return null;
      scratch.setUint32(0, bits[0] as int);
      scratch.setUint32(4, bits[1] as int);
      return scratch.getFloat64(0);
    }
    return (number(0), number(1), number(2), number(3));
  }
}


abstract final class NativeUsgsFeatureDisplay {
  static final _regionsNeeded = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Double, Double),
    int Function(double, double)
  >('rq_usgs_display_regions_needed_v1');
  static final _display = StationCoreLibrary.library.lookupFunction<
    Pointer<Uint8> Function(Pointer<Uint8>, Size, Pointer<Size>),
    Pointer<Uint8> Function(Pointer<Uint8>, int, Pointer<Size>)
  >('rq_usgs_feature_display_v1');

  static void requireAbi() {
    try {
      _regionsNeeded;
      _display;
      NativeUsgsFeatureMetadata._free;
    } on ArgumentError catch (error) {
      throw StateError('Required native USGS feature display ABI unavailable: $error');
    }
  }

  static bool needsRegions(double latitude, double longitude) =>
      _regionsNeeded(latitude, longitude) != 0;

  static (String, int) project(
    double latitude,
    double longitude,
    double magnitude,
    double depth, {
    required String? place,
    required bool nativeDetailReady,
    required String? customDetail,
  }) {
    final scratch = ByteData(8);
    List<int> bits(double value) {
      scratch.setFloat64(0, value);
      return [scratch.getUint32(0), scratch.getUint32(4)];
    }

    final result = _projectUsgs({
      'latitude': bits(latitude),
      'longitude': bits(longitude),
      'magnitude': bits(magnitude),
      'depth': bits(depth),
      'place': place?.codeUnits,
      'nativeDetailReady': nativeDetailReady,
      'customDetail': customDetail?.codeUnits,
    }, _display);
    if (result == null) throw StateError('Native USGS feature display rejected');
    final row = result as Map<String, dynamic>;
    return (
      String.fromCharCodes((row['location'] as List).cast<int>()),
      row['intensity'] as int,
    );
  }
}


abstract final class NativeUsgsSchedule {
  static final _plan = StationCoreLibrary.library.lookupFunction<
    Uint8 Function(Uint8, Int64, Pointer<Int64>),
    int Function(int, int, Pointer<Int64>)
  >('rq_usgs_poll_schedule_v1');

  static void requireAbi() {
    try {
      _plan;
    } on ArgumentError catch (error) {
      throw StateError('Required native USGS schedule ABI unavailable: $error');
    }
  }

  static (Duration, Duration, bool) plan(Duration? requested) => using((arena) {
    final timing = arena<Int64>(2);
    final immediate = _plan(
      requested == null ? 0 : 1, requested?.inMicroseconds ?? 0, timing,
    );
    return (
      Duration(microseconds: timing[0]),
      Duration(microseconds: timing[1]),
      immediate == 1,
    );
  });
}
