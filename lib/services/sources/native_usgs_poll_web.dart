import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

@JS()
extension type _UsgsCatalogueRuntime(JSObject _) implements JSObject {
  external JSString project(JSNumber op, JSString input);
  external JSNumber poll(
    JSNumber phase,
    JSNumber status,
    JSNumber kind,
    JSNumber shape,
    JSNumber count,
  );
  external JSBoolean needsRegions(JSNumber latitude, JSNumber longitude);
}

_UsgsCatalogueRuntime _require() {
  const key = '__rqUsgsOfficialCatalogue';
  final value = globalContext.getProperty<JSObject?>(key.toJS);
  if (value != null) return _UsgsCatalogueRuntime(value);
  final errors = globalContext.getProperty<JSObject?>(
    '__rqWeatherCapabilityErrors'.toJS,
  );
  final detail = errors?.getProperty<JSString?>(key.toJS)?.toDart;
  throw StateError(
    'Required Rust Web official USGS catalogue unavailable${detail == null ? '' : ': $detail'}',
  );
}

Object? _project(int op, Map<String, Object?> data) =>
    jsonDecode(_require().project(op.toJS, jsonEncode(data).toJS).toDart);

abstract final class NativeUsgsPoll {
  static const windowsDefault = false;
  static const webDefault = bool.fromEnvironment(
    'RQ_WEB_USGS_CATALOGUE_RUST',
    defaultValue: true,
  );
  static void requireAbi() => _require();
  static bool acceptHttp(int status) =>
      _require().poll(0.toJS, status.toJS, 0.toJS, 0.toJS, 0.toJS).toDartInt >=
      0;
  static int plan(int status, bool bodyIsMap, int featuresKind, int count) =>
      _require()
          .poll(
            1.toJS,
            status.toJS,
            (bodyIsMap ? 1 : 0).toJS,
            featuresKind.toJS,
            count.toJS,
          )
          .toDartInt;
}

abstract final class NativeUsgsFeatureMetadata {
  static void requireAbi() => _require();
  static Map<String, dynamic> project(Map<String, Object?> wire) =>
      _project(0, wire) as Map<String, dynamic>;
}

abstract final class NativeUsgsFeatureNumbers {
  static void requireAbi() => _require();
  static (double?, double?, double?, double?) project(
    Map<String, Object?> wire,
  ) {
    final row = _project(1, wire) as List;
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
  static void requireAbi() => _require();
  static bool needsRegions(double latitude, double longitude) =>
      _require().needsRegions(latitude.toJS, longitude.toJS).toDart;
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

    final row = _project(2, {
      'latitude': bits(latitude),
      'longitude': bits(longitude),
      'magnitude': bits(magnitude),
      'depth': bits(depth),
      'place': place?.codeUnits,
      'nativeDetailReady': nativeDetailReady,
      'customDetail': customDetail?.codeUnits,
    }) as Map<String, dynamic>;
    return (
      String.fromCharCodes((row['location'] as List).cast<int>()),
      row['intensity'] as int,
    );
  }
}

abstract final class NativeUsgsSchedule {
  static void requireAbi() => _require();
  static (Duration, Duration, bool) plan(Duration? requested) {
    final row = _project(3, {'requestedUs': requested?.inMicroseconds}) as List;
    return (
      Duration(microseconds: row[0] as int),
      Duration(microseconds: row[1] as int),
      row[2] as bool,
    );
  }
}
