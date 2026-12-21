import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'native_station_core_library_io.dart';

/// Owns no routing, authentication or transport. Only Rust retains seen
/// identities. The host projects Dart dynamic toString semantics to the
/// narrow wire fields, not entire source payloads or unrelated user data.
final class NativeWhewsIngress implements Finalizable {
  NativeWhewsIngress({bool requireSnapshot = false}) : _handle = _openVerified(requireSnapshot) {
    if (_handle == nullptr) {
      throw StateError('Native WHEWS ingress unavailable');
    }
    _finalizer.attach(this, _handle, detach: this);
  }

  NativeWhewsIngress.forStation({required bool kma})
      : _handle = _openStation(kma) {
    if (_handle == nullptr) {
      throw StateError('Native WHEWS ${kma ? 'KMA' : 'NIED'} station projection unavailable');
    }
    _finalizer.attach(this, _handle, detach: this);
  }

  static Pointer<Void> _openStation(bool kma) {
    try {
      if (kma) {
        _api.projectKmaStation;
      } else {
        _api.projectNiedStation;
      }
      _api.close;
      return _api.open();
    } on ArgumentError catch (error) {
      throw StateError('Required native WHEWS ${kma ? 'KMA' : 'NIED'} station ABI unavailable: $error');
    }
  }

  Map<String, dynamic>? projectStation(Map<String, dynamic> frame, {required bool kma}) =>
      using((arena) {
        final bytes = JsonUtf8Encoder().convert(frame);
        final input = arena<Uint8>(bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final size = arena<Size>();
        final project = kma ? _api.projectKmaStation : _api.projectNiedStation;
        final output = project(_handle, input, bytes.length, size);
        if (output == nullptr) {
          throw StateError('Native WHEWS ${kma ? 'KMA' : 'NIED'} station projection rejected');
        }
        return jsonDecode(utf8.decode(output.asTypedList(size.value)))
            as Map<String, dynamic>?;
      });

  static bool stationAfter(int next, int previous, bool hasPrevious) =>
      StationCoreLibrary.library.lookupFunction<
        Uint8 Function(Int64, Int64, Uint8),
        int Function(int, int, int)
      >('rq_whews_station_ingress_after_v1')(next, previous, hasPrevious ? 1 : 0) == 1;

  static int niedWatchClock(int operation, int now, int deadline) =>
      StationCoreLibrary.library.lookupFunction<
        Int64 Function(Uint8, Int64, Int64),
        int Function(int, int, int)
      >('rq_whews_nied_observation_watch_clock_v1')(operation, now, deadline);

  static Pointer<Void> _openVerified(bool requireSnapshot) {
    try {
      _api.apply;
      if (windowsDefault || requireSnapshot) {
        _api.finishSnapshot;
        _api.prepareJmaSnapshot;
        _api.visitJmaSnapshot;
      }
      _api.close;
      return _api.open();
    } on ArgumentError catch (error) {
      throw StateError('Required native WHEWS ingress ABI unavailable: $error');
    }
  }

  static void requireJmaProjectionAbi() {
    try {
      _api.projectJmaReportClock;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS JMA projection ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectJmaReport(Map<String, dynamic> raw) => using((
    arena,
  ) {
    // Preserve Dart scalar spelling, including non-string aliases and
    // isolated UTF-16 units. Rust, not the host, picks each alias.
    const timeFields = [
      'OriginTime', 'shockTime', 'originTime', 'ReportTime',
      'reportTime', 'updateTime', 'createTime', 'AnnouncedTime',
    ];
    final wire = <String, Object?>{
      'clockNumbers': {
        for (final field in timeFields)
          if (raw[field] is num) field: raw[field],
      },
      'clockTexts': {
        for (final field in timeFields)
          if (raw[field] != null) field: raw[field].toString().codeUnits,
      },
      'strings': {
        for (final key in const [
          'infoTypeName',
          'MaxIntensity',
          'epiIntensity',
          'jmaShindo',
          'OriginTime',
          'shockTime',
          'originTime',
        ])
          key: raw[key] is String,
      },
      for (final field in const [
        'isTraining',
        'isCancel',
        'cancel',
        'isAssumption',
        'isPLUM',
        'isWarn',
        'isFinal',
        'final',
      ])
        if (raw[field] != null) field: raw[field] == true,
      for (final field in const [
        'EventID',
        'id',
        'eventId',
        'updates',
        'serial',
        'Magunitude',
        'magnitude',
        'mag',
        'Depth',
        'depth',
        'depthKm',
        'Latitude',
        'latitude',
        'lat',
        'Longitude',
        'longitude',
        'lng',
        'Hypocenter',
        'placeName',
        'location',
        'infoTypeName',
        'MaxIntensity',
        'epiIntensity',
        'jmaShindo',
      ])
        if (raw[field] != null) field: raw[field].toString().codeUnits,
      for (final field in const [
        'OriginTime',
        'shockTime',
        'originTime',
        'ReportTime',
        'reportTime',
        'updateTime',
        'createTime',
        'AnnouncedTime',
      ])
        if (raw[field] != null) field: true,
    };
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final output = _api.projectJmaReportClock(_handle, input, bytes.length, size);
    if (output == nullptr) {
      throw StateError('Native WHEWS JMA projection rejected');
    }
    return jsonDecode(utf8.decode(output.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireKmaProjectionAbi() {
    try {
      _api.projectKmaClock;
      _api.projectKmaFe;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS KMA projection ABI unavailable: $error',
      );
    }
  }

  static Map<String, Object?> _timeWire(Map<String, dynamic> raw) {
    const fields = [
      'OriginTime', 'shockTime', 'originTime', 'ReportTime',
      'reportTime', 'updateTime', 'createTime', 'AnnouncedTime',
    ];
    return {
      'clockNumbers': {
        for (final field in fields)
          if (raw[field] is num) field: raw[field],
      },
      'clockTexts': {
        for (final field in fields)
          if (raw[field] != null) field: raw[field].toString().codeUnits,
      },
    };
  }

  Map<String, dynamic> projectKmaReport(Map<String, dynamic> raw) =>
      using((arena) {
        String type(Object? value) => value is int
            ? 'int'
            : value is double
            ? 'double'
            : value is String
            ? 'string'
            : 'other';
        final areas = raw['maxIntensityArea'];
        final wire = <String, Object?>{
          ..._timeWire(raw),
          'numberTypes': {
            for (final key in const ['updates', 'serial']) key: type(raw[key]),
          },
          if (raw['isWarn'] is bool) 'isWarn': raw['isWarn'],
          if (areas is List)
            'areas': [
              for (final area in areas)
                if (area is String) area.codeUnits,
            ],
          for (final field in const [
            'eventId',
            'id',
            'updates',
            'serial',
            'maxIntensity',
            'epiIntensity',
            'maxMMI',
            'maxMmi',
            'maxMmiLabel',
            'intensity',
            'depth',
            'depthKm',
            'latitude',
            'lat',
            'longitude',
            'lng',
            'magnitude',
            'mag',
            'placename_zh',
            'location',
            'placeName',
          ])
            if (raw[field] != null) field: raw[field].toString().codeUnits,
          for (final field in const [
            'originTime',
            'shockTime',
            'createTime',
            'reportTime',
            'updateTime',
          ])
            if (raw[field] != null) field: true,
        };
        final bytes = JsonUtf8Encoder().convert(wire);
        final input = arena<Uint8>(bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final size = arena<Size>();
        final output = _api.projectKmaClock(_handle, input, bytes.length, size);
        if (output == nullptr) {
          throw StateError('Native WHEWS KMA projection rejected');
        }
        return jsonDecode(utf8.decode(output.asTypedList(size.value)))
            as Map<String, dynamic>;
      });

  String projectKmaFePlace(
    double latitude,
    double longitude,
    String fallback, {
    required bool nativeDetailReady,
    String? customDetail,
  }) => using((arena) {
    final bytes = JsonUtf8Encoder().convert({
      'latitude': latitude,
      'longitude': longitude,
      'fallback': fallback.codeUnits,
      'nativeDetailReady': nativeDetailReady,
      'customDetail': customDetail?.codeUnits,
    });
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final output = _api.projectKmaFe(_handle, input, bytes.length, size);
    if (output == nullptr) {
      throw StateError('Native WHEWS KMA FE lookup rejected');
    }
    final units =
        jsonDecode(utf8.decode(output.asTypedList(size.value))) as List;
    return String.fromCharCodes(units.cast<int>());
  });

  static void requireCwaProjectionAbi() {
    try {
      _api.projectCwaClock;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS CWA projection ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectCwaReport(Map<String, dynamic> raw) =>
      using((arena) {
        final area = raw['warnArea'];
        final wire = <String, Object?>{
          ..._timeWire(raw),
          'warnAreaType': area is String
              ? 'text'
              : area is List
              ? 'list'
              : 'none',
          'strings': {
            for (final key in const ['OriginTime', 'originTime', 'shockTime'])
              key: raw[key] is String,
          },
          for (final field in const ['isCancel', 'cancel', 'isFinal', 'final'])
            if (raw[field] != null) field: raw[field] == true,
          for (final field in const [
            'EventID',
            'ID',
            'eventId',
            'id',
            'updates',
            'serial',
            'MaxIntensity',
            'jmaShindo',
            'epiIntensity',
            'maxIntensity',
            'HypoCenter',
            'Hypocenter',
            'placeName',
            'location',
            'Magunitude',
            'magnitude',
            'mag',
            'Depth',
            'depth',
            'depthKm',
            'Latitude',
            'latitude',
            'lat',
            'Longitude',
            'longitude',
            'lng',
          ])
            if (raw[field] != null) field: raw[field].toString().codeUnits,
          for (final field in const [
            'OriginTime',
            'originTime',
            'shockTime',
            'ReportTime',
            'reportTime',
            'updateTime',
            'createTime',
          ])
            if (raw[field] != null) field: true,
        };
        final bytes = JsonUtf8Encoder().convert(wire);
        final input = arena<Uint8>(bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final size = arena<Size>();
        final output = _api.projectCwaClock(_handle, input, bytes.length, size);
        if (output == nullptr) {
          throw StateError('Native WHEWS CWA projection rejected');
        }
        return jsonDecode(utf8.decode(output.asTypedList(size.value)))
            as Map<String, dynamic>;
      });

  static void requireCeaProjectionAbi() {
    try {
      _api.projectCeaClock;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS CEA projection ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectCeaReport(Map<String, dynamic> raw) =>
      using((arena) {
        final wire = <String, Object?>{
          ..._timeWire(raw),
          'strings': {
            for (final key in const ['OriginTime', 'originTime', 'shockTime'])
              key: raw[key] is String,
          },
          if (raw['isFinal'] != null) 'isFinal': raw['isFinal'] == true,
          for (final field in const [
            'EventID',
            'eventId',
            'id',
            'updates',
            'serial',
            'maxIntensity',
            'epiIntensity',
            'maxMMI',
            'maxMmi',
            'maxMmiLabel',
            'intensity',
            'HypoCenter',
            'Hypocenter',
            'location',
            'placeName',
            'Magnitude',
            'Magunitude',
            'magnitude',
            'mag',
            'Depth',
            'depth',
            'depthKm',
            'Latitude',
            'latitude',
            'lat',
            'Longitude',
            'longitude',
            'lng',
          ])
            if (raw[field] != null) field: raw[field].toString().codeUnits,
          for (final field in const ['OriginTime', 'originTime', 'shockTime'])
            if (raw[field] != null) field: true,
        };
        final bytes = JsonUtf8Encoder().convert(wire);
        final input = arena<Uint8>(bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final size = arena<Size>();
        final output = _api.projectCeaClock(_handle, input, bytes.length, size);
        if (output == nullptr) {
          throw StateError('Native WHEWS CEA projection rejected');
        }
        return jsonDecode(utf8.decode(output.asTypedList(size.value)))
            as Map<String, dynamic>;
      });

  static void requireSaProjectionAbi() {
    try {
      _api.projectSaClock;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS ShakeAlert projection ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectSaReport(Map<String, dynamic> raw) =>
      using((arena) {
        String type(Object? value) => value is int
            ? 'int'
            : value is double
            ? 'double'
            : value is String
            ? 'string'
            : 'other';
        final wire = <String, Object?>{
          ..._timeWire(raw),
          'strings': {
            for (final key in const ['originTime', 'shockTime'])
              key: raw[key] is String,
          },
          'numberTypes': {
            for (final key in const ['updates', 'serial']) key: type(raw[key]),
          },
          for (final field in const [
            'eventId',
            'id',
            'updates',
            'serial',
            'maxIntensity',
            'epiIntensity',
            'maxMMI',
            'maxMmi',
            'maxMmiLabel',
            'intensity',
            'location',
            'placeName',
            'magnitude',
            'mag',
            'depth',
            'depthKm',
            'latitude',
            'lat',
            'longitude',
            'lng',
          ])
            if (raw[field] != null) field: raw[field].toString().codeUnits,
          for (final field in const [
            'originTime',
            'shockTime',
            'reportTime',
            'updateTime',
            'createTime',
          ])
            if (raw[field] != null) field: true,
        };
        final bytes = JsonUtf8Encoder().convert(wire);
        final input = arena<Uint8>(bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final size = arena<Size>();
        final output = _api.projectSaClock(_handle, input, bytes.length, size);
        if (output == nullptr) {
          throw StateError('Native WHEWS ShakeAlert projection rejected');
        }
        return jsonDecode(utf8.decode(output.asTypedList(size.value)))
            as Map<String, dynamic>;
      });

  static void requirePtwcProjectionAbi() {
    try {
      _api.projectPtwc;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS PTWC projection ABI unavailable: $error',
      );
    }
  }

  static void requireNtwcProjectionAbi() {
    try {
      _api.projectNtwc;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS NTWC projection ABI unavailable: $error',
      );
    }
  }

  static void requireIncoisProjectionAbi() {
    try {
      _api.projectIncois;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS INCOIS projection ABI unavailable: $error',
      );
    }
  }

  static void requireCatProjectionAbi() {
    try {
      _api.projectCat;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS CAT tsunami projection ABI unavailable: $error',
      );
    }
  }

  static void requireCwaTsunamiProjectionAbi() {
    try {
      _api.projectCwaTsunami;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS CWA tsunami projection ABI unavailable: $error',
      );
    }
  }

  static void requireNmefcSnapshotAbi() {
    try {
      if (_api.nmefcSnapshotVersion() == 1) return;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS NMEFC snapshot ABI unavailable: $error',
      );
    }
    throw StateError('Unsupported native WHEWS NMEFC snapshot ABI');
  }

  static void requireInternationalSnapshotAbi() {
    try {
      if (_api.internationalSnapshotVersion() == 1) return;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS international snapshot ABI unavailable: $error',
      );
    }
    throw StateError('Unsupported native WHEWS international snapshot ABI');
  }

  static void requirePtwcDetailAbi() {
    try {
      _api.ptwcDetailCommand;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS PTWC detail ABI unavailable: $error',
      );
    }
  }

  static void requireNtwcDetailAbi() {
    try {
      _api.ntwcDetailCommand;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS NTWC detail ABI unavailable: $error',
      );
    }
  }

  static void requireIncoisDetailAbi() {
    try {
      _api.incoisDetailCommand;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS INCOIS detail ABI unavailable: $error',
      );
    }
  }

  static void requireNmefcDetailAbi() {
    try {
      _api.nmefcDetailCommand;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS NMEFC detail ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> internationalDetailCommand(
    Map<String, Object?> command, {
    required String source,
  }) {
    if (_handle == nullptr) return const {};
    return using((arena) {
      final bytes = JsonUtf8Encoder().convert(command);
      final input = arena<Uint8>(bytes.length);
      input.asTypedList(bytes.length).setAll(0, bytes);
      final size = arena<Size>();
      final run = switch (source) {
        'ptwc' => _api.ptwcDetailCommand,
        'ntwc' => _api.ntwcDetailCommand,
        'incois' => _api.incoisDetailCommand,
        'nmefc' => _api.nmefcDetailCommand,
        _ => throw ArgumentError.value(source),
      };
      final result = run(_handle, input, bytes.length, size);
      if (result == nullptr) {
        throw StateError('Native WHEWS international detail rejected');
      }
      return jsonDecode(utf8.decode(result.asTypedList(size.value)))
          as Map<String, dynamic>;
    });
  }

  static void requireWeatherAlarmAbi() {
    try {
      _api.projectWeatherAlarm;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS weather alarm ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic>? projectWeatherAlarm(
    Map<String, dynamic> raw,
    Map<String, Object?> clock,
  ) => using((arena) {
    const textFields = [
      'id',
      'headline',
      'title',
      'effective',
      'expires',
      'expireTime',
      'endTime',
      'description',
      'type',
      'latitude',
      'longitude',
    ];
    final bytes = JsonUtf8Encoder().convert({
      ...clock,
      for (final key in textFields)
        if (raw[key] != null) key: raw[key].toString().codeUnits,
    });
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectWeatherAlarm(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS weather alarm rejected');
    }
    final dto = jsonDecode(
      utf8.decode(result.asTypedList(size.value)),
    ) as Map<String, dynamic>;
    if (dto['visible'] != true) return null;
    for (final key in const [
      'id',
      'headline',
      'effective',
      'expires',
      'description',
      'type',
    ]) {
      dto[key] = String.fromCharCodes((dto[key] as List).cast<int>());
    }
    return dto;
  });

  static void requireKmaCatalogAbi() {
    try {
      _api.projectKmaCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS KMA catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectKmaCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    final wire = {
      'clockNumbers': {
        for (final key in const [
          'originTime', 'shockTime', 'reportTime', 'updateTime', 'createTime',
        ])
          if (raw[key] is num) key: raw[key],
      },
      'strings': {
        for (final key in const ['reviewType', 'infoTypeName', 'maxIntensity', 'epiIntensity'])
          key: raw[key] is String,
      },
      'numbers': {
        for (final key in const ['maxIntensity', 'epiIntensity'])
          key: raw[key] is num,
      },
      for (final key in const [
        'eventId',
        'id',
        'maxIntensity',
        'epiIntensity',
        'magnitude',
        'mag',
        'depth',
        'depthKm',
        'latitude',
        'lat',
        'longitude',
        'lng',
        'location',
        'placeName',
        'reviewType',
        'infoTypeName',
        'originTime',
        'shockTime',
        'updateTime',
        'createTime',
        'reportTime',
      ])
        if (raw[key] != null) key: raw[key].toString().codeUnits,
    };
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectKmaCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS KMA catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireCencCatalogAbi() {
    try {
      _api.projectCencCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS CENC catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectCencCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    const keys = [
      'eventId', 'id', 'EventID', 'reviewType', 'infoTypeName', 'type',
      'maxIntensity', 'epiIntensity', 'intensity',
      'magnitude', 'mag', 'Magnitude', 'depth', 'depthKm', 'Depth',
      'latitude', 'lat', 'Latitude', 'longitude', 'lng', 'Longitude',
      'location', 'placeName', 'HypoCenter', 'originTime', 'shockTime', 'time',
      'createTime', 'updateTime', 'ReportTime',
    ];
    final wire = {
      'strings': {for (final key in keys) key: raw[key] is String},
      for (final key in keys)
        if (raw[key] != null) key: raw[key].toString().codeUnits,
    };
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectCencCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS CENC catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireJmaCatalogAbi() {
    try {
      _api.projectJmaCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS JMA catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectJmaCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    final bytes = JsonUtf8Encoder().convert(raw);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectJmaCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS JMA catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireEarlyEstCatalogAbi() {
    try {
      _api.projectEarlyEstCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS Early-est catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectEarlyEstCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    final bytes = JsonUtf8Encoder().convert(raw);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectEarlyEstCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS Early-est catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static bool hasAggregateProductRoute() {
    try {
      _api.aggregateProductRoute;
      return true;
    } on ArgumentError {
      return false;
    } on StateError {
      return false;
    }
  }

  static int aggregateProductRoute(Map<String, Object?> envelope) => using((arena) {
    final bytes = JsonUtf8Encoder().convert(envelope);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final route = _api.aggregateProductRoute(input, bytes.length);
    if (route < 0 || route > 24) throw StateError('Unknown WHEWS aggregate product route');
    return route;
  });

  static bool requireVaCatalog() {
    try {
      _api.projectVaCatalog;
      return true;
    } on ArgumentError {
      return false;
    }
  }

  Map<String, dynamic> projectVaCatalog(Map<String, dynamic> raw) => using((arena) {
    Object? numeric(Object? value) => value is num || value is String
        ? value.toString() : null;
    const textFields = [
      'id', 'kindCode', 'kindName', 'infoKind', 'infoTypeName', 'title',
      'volcanoName', 'volcanoCode', 'craterName', 'headline', 'activity',
      'prevention', 'nextAdvisory', 'plumeDirection', 'observation',
      'publishingOffice', 'reportTime', 'updateTime', 'createTime',
      'targetTime', 'windTime',
    ];
    const numbers = [
      'updates', 'serial', 'latitude', 'longitude', 'lat', 'lng',
      'elevation', 'plumeHeight', 'plumeHeightSea',
    ];
    final bytes = JsonUtf8Encoder().convert({
      for (final key in textFields) key: raw[key]?.toString(),
      for (final key in numbers)
        if (raw[key] != null) key: numeric(raw[key]) ?? false,
      'winds': [
        if (raw['winds'] case final List winds)
          for (final wind in winds)
            if (wind is Map)
              {for (final key in ['heightFt','degree','speedKt']) key: numeric(wind[key])},
      ],
    });
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectVaCatalog(_handle, input, bytes.length, size);
    if (result == nullptr) throw StateError('Native WHEWS VA catalogue rejected');
    return jsonDecode(utf8.decode(result.asTypedList(size.value))) as Map<String, dynamic>;
  });

  static void requireVa60Abi() {
    try {
      _api.projectVaClock;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS VA VFVO60 ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectVa60(Map<String, dynamic> raw) => using((
    arena,
  ) {
    final bytes = JsonUtf8Encoder().convert(raw);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectVaClock(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS VA VFVO60 projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireGsrasCatalogAbi() {
    try {
      _api.projectGsrasCatalog;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS GSRAS catalog ABI unavailable: $error',
      );
    }
  }

  static void requireGenericCatalogTimeAbi() {
    try {
      _api.projectGenericCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS generic catalog time ABI unavailable: $error',
      );
    }
  }

  // A single Rust DTO owns catalog fields and the source clock.
  Map<String, dynamic> projectGenericCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    final bytes = JsonUtf8Encoder().convert(raw);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectGenericCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS generic catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireSpecializedCatalogAbi() {
    try {
      _api.projectSpecializedCatalog;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS specialized catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectSpecializedCatalog(String source, Map<String, dynamic> raw) => using((
    arena,
  ) {
    final bytes = JsonUtf8Encoder().convert({'source': source, 'data': raw});
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectSpecializedCatalog(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS specialized catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireUsgsCatalogAbi() {
    try {
      _api.projectUsgsCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS USGS catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectUsgsCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    final wire = {
      'clockStrings': {
        for (final key in const ['originTime', 'shockTime', 'updateTime'])
          key: raw[key] is String,
      },
      'strings': {
        for (final key in const ['reviewType', 'infoTypeName'])
          key: raw[key] is String,
      },
      for (final key in const [
        'eventId',
        'id',
        'maxIntensity',
        'epiIntensity',
        'magnitude',
        'mag',
        'depth',
        'depthKm',
        'latitude',
        'lat',
        'longitude',
        'lng',
        'location',
        'placeName',
        'reviewType',
        'infoTypeName',
        'originTime',
        'shockTime',
        'updateTime',
      ])
        if (raw[key] != null) key: raw[key].toString().codeUnits,
    };
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectUsgsCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS USGS catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  static void requireCwaCatalogAbi() {
    try {
      _api.projectCwaCatalogTime;
    } on ArgumentError catch (error) {
      throw StateError(
        'Required native WHEWS CWA catalog ABI unavailable: $error',
      );
    }
  }

  Map<String, dynamic> projectCwaCatalog(Map<String, dynamic> raw) => using((
    arena,
  ) {
    // Only a serialization adapter for raw nested rows. Rust chooses
    // the county, rank, fallback maximum, and row order.
    Object? safeJson(Object? value) {
      return switch (value) {
        String text => String.fromCharCodes(text.runes),
        Map map => {
          for (final entry in map.entries)
            if (entry.key is String)
              String.fromCharCodes((entry.key as String).runes): safeJson(
                entry.value,
              ),
        },
        List list => list.map(safeJson).toList(),
        double n when !n.isFinite => n.toString(),
        _ => value,
      };
    }

    final wire = {
      'clockNumbers': {
        for (final key in const [
          'originTime', 'shockTime', 'reportTime', 'createTime', 'updateTime',
        ])
          if (raw[key] is num) key: raw[key],
      },
      'observations': {
        for (final key in const ['list', 'intensities', 'intensityAreas'])
          key: safeJson(raw[key]),
      },
      for (final key in const [
        'eventId',
        'id',
        'maxIntensity',
        'epiIntensity',
        'jmaShindo',
        'magnitude',
        'mag',
        'depth',
        'depthKm',
        'latitude',
        'lat',
        'longitude',
        'lng',
        'lon',
        'location',
        'placeName',
        'loc',
        'originTime',
        'shockTime',
        'reportTime',
        'createTime',
        'updateTime',
      ])
        if (raw[key] != null) key: raw[key].toString().codeUnits,
    };
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final result = _api.projectCwaCatalogTime(_handle, input, bytes.length, size);
    if (result == nullptr) {
      throw StateError('Native WHEWS CWA catalog projection rejected');
    }
    return jsonDecode(utf8.decode(result.asTypedList(size.value)))
        as Map<String, dynamic>;
  });

  Map<String, dynamic> projectInternationalReport(
    Map<String, dynamic> raw, {
    required String source,
  }) => using((arena) {
    Map<String, Object> fields(Map row, List<String> keys) => {
      for (final key in keys)
        if (row[key] != null) key: row[key].toString().codeUnits,
    };
    List<Map<String, Object>> rows(Object? raw, List<String> keys) =>
        raw is List
        ? raw.whereType<Map>().map((row) => fields(row, keys)).toList()
        : const [];
    final maps = raw['maps'] as Map<String, dynamic>?;
    final wire = {
      ...fields(raw, const [
        'level',
        'headline',
        'description',
        'instruction',
        'issueTime',
        'shockTime',
        'id',
        'eventId',
        'updates',
        'expires',
        'latitude',
        'longitude',
        'magnitude',
        'depth',
        'placeName',
        'bulletinUrl',
        'detailUrl',
        'capUrl',
      ]),
      if (maps != null)
        ...fields(maps, const ['energyMapUrl', 'travelTimeMapUrl']),
      'warningAreas': rows(raw['warningAreas'], const [
        'areaColor',
        'waveHeight',
        'areaDesc',
        'areaName',
        'arrivalTime',
        'infoStatus',
      ]),
      'stations': rows(raw['stations'], const [
        'waveHeight',
        'stationId',
        'stationName',
        'infoStatus',
        'arrivalTime',
        'latitude',
        'longitude',
      ]),
    };
    final bytes = JsonUtf8Encoder().convert(wire);
    final input = arena<Uint8>(bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final size = arena<Size>();
    final project = switch (source) {
      "ntwc" => _api.projectNtwc,
      "ptwc" => _api.projectPtwc,
      "incois" => _api.projectIncois,
      "cwa" => _api.projectCwaTsunami,
      'cat' => _api.projectCat,
      _ => throw ArgumentError.value(source),
    };
    final output = project(_handle, input, bytes.length, size);
    if (output == nullptr) {
      throw StateError('Native WHEWS international projection rejected');
    }
    void decodeText(Map<String, dynamic> dto, List<String> keys) {
      for (final key in keys) {
        final value = dto[key];
        if (value is List) dto[key] = String.fromCharCodes(value.cast<int>());
      }
    }

    final dto = jsonDecode(
      utf8.decode(output.asTypedList(size.value)),
    ) as Map<String, dynamic>;
    decodeText(dto, const [
      'id',
      'eventId',
      'reportTime',
      'originTime',
      'title',
      'titleText',
      'bulletinLevel',
      'expires',
      'epicenterName',
      'htmlUrl',
      'earthquakeMapUrl',
      'amplitudeMapUrl',
    ]);
    for (final row in (dto['areas'] as List).cast<Map<String, dynamic>>()) {
      decodeText(row, const [
        'name',
        'description',
        'arrivalTime',
        'condition',
      ]);
    }
    for (final row
        in (dto['observations'] as List).cast<Map<String, dynamic>>()) {
      decodeText(row, const [
        'stationId',
        'stationName',
        'condition',
        'location',
        'time',
        'maxWaveHeight',
      ]);
    }
    dto['sourcePayload'] = Map<String, dynamic>.from(raw);
    return dto;
  });

  static bool get windowsDefault => Platform.isWindows && supported;
  static bool get androidAnonymousApiCandidate => Platform.isAndroid && supported &&
      const bool.fromEnvironment('RQ_WHEWS_ANDROID_ANONYMOUS_API_RUST_CANDIDATE', defaultValue: true);
  static bool get androidProductCandidate => Platform.isAndroid && supported &&
      const bool.fromEnvironment('RQ_WHEWS_ANDROID_PRODUCT_API_RUST_CANDIDATE');
  static bool get supported => StationCoreLibrary.supported;
  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);

  static const _dataFields = [
    'id',
    'eventId',
    'EventID',
    'ID',
    'updates',
    'serial',
    'Serial',
    'ReportNum',
    'reportNumber',
    'updateTime',
    'createTime',
    'reportTime',
    'ReportTime',
  ];

  Pointer<Void> _handle;

  Map<String, Object?> _wire(Map<String, dynamic> frame) {
    final data = frame['Data'];
    // Dart's conversion differs for integral doubles, lists, maps, and
    // negative zero. Do not ask Rust to recreate the SDK's rendering.
    return {
      'source': frame['source']?.toString(),
      'md5': frame['md5']?.toString(),
      if (data is Map) ...{
        'cancel': data['isCancel'] == true || data['cancel'] == true,
        'Data': {
          for (final field in _dataFields)
            if (data[field] != null) field: data[field].toString(),
        },
      },
    };
  }

  bool observe(Map<String, dynamic> frame) =>
      _run(JsonUtf8Encoder().convert(_wire(frame)));

  bool observeJmaTsunami(String? key) =>
      _run(JsonUtf8Encoder().convert({'existingJmaTsunamiKey': key}));

  void beginSnapshot([List<dynamic>? message]) {
    _run(const [], mode: 2);
    if (message != null) {
      _jmaSnapshotCall(
        message,
        (bytes, len) => _api.prepareJmaSnapshot(_handle, bytes, len),
      );
    }
  }

  bool visitJmaSnapshot(int index, Map<String, dynamic> frame) =>
      _jmaSnapshotCall(
        frame,
        (bytes, len) => _api.visitJmaSnapshot(_handle, index, bytes, len),
      );

  bool _jmaSnapshotCall(Object value, int Function(Pointer<Uint8>, int) call) =>
      using((arena) {
        final bytes = JsonUtf8Encoder().convert(value);
        final input = arena<Uint8>(bytes.length);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final code = call(input, bytes.length);
        if (code > 1) throw StateError('Native WHEWS JMA snapshot rejected');
        return code == 1;
      });

  void addSnapshotRow({
    required int index,
    required String group,
    required Map<String, dynamic> frame,
    required Map<String, Object?>? report,
    required bool legacyWinner,
    required bool numberedPreferred,
    required String? jmaKey,
    Map<String, Object?>? nativeNmefc,
    Map<String, int?>? nativeInternationalClock,
  }) => _run(
    JsonUtf8Encoder().convert({
      'index': index,
      'group': group,
      'wire': group == 'jma_tsunami'
          ? {'existingJmaTsunamiKey': jmaKey}
          : _wire(frame),
      'report': report,
      'dataMap': frame['Data'] is Map,
      'legacyWinner': legacyWinner,
      'numberedPreferred': numberedPreferred,
      'nativeNmefc': ?nativeNmefc,
      'nativeInternationalClock': ?nativeInternationalClock,
    }),
    mode: 3,
  );

  List<int> finishSnapshot(int capacity) => using((arena) {
    final output = arena<Size>(capacity == 0 ? 1 : capacity);
    final count = _api.finishSnapshot(_handle, output, capacity);
    if (count < 0 || count > capacity) {
      throw StateError('Native WHEWS snapshot plan rejected');
    }
    return [for (var i = 0; i < count; i++) output[i]];
  });

  bool seen(String key) => _run(utf8.encode(key), mode: 1);

  bool _run(List<int> bytes, {int mode = 0}) => using((arena) {
    final input = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    input.asTypedList(bytes.length).setAll(0, bytes);
    final result = _api.apply(_handle, input, bytes.length, mode);
    if (result > 1) throw StateError('Native WHEWS ingress rejected frame');
    return result == 1;
  });

  void dispose() {
    if (_handle == nullptr) return;
    _finalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
  }
}

final class _Bindings {
  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_whews_ingress_open',
      );
  late final apply = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Pointer<Uint8>, Size, Uint32),
        int Function(Pointer<Void>, Pointer<Uint8>, int, int)
      >('rq_whews_ingress_apply');
  late final finishSnapshot = lib
      .lookupFunction<
        Size Function(Pointer<Void>, Pointer<Size>, Size),
        int Function(Pointer<Void>, Pointer<Size>, int)
      >('rq_whews_tsunami_snapshot_finish');
  late final prepareJmaSnapshot = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, Pointer<Uint8>, int)
      >('rq_whews_jma_snapshot_prepare');
  late final visitJmaSnapshot = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Size, Pointer<Uint8>, Size),
        int Function(Pointer<Void>, int, Pointer<Uint8>, int)
      >('rq_whews_jma_snapshot_visit');
  late final projectJmaReport = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_jma_report_project');
  late final projectJmaReportClock = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_jma_report_clock_v1');
  late final projectNiedStation = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_nied_station_projection_v1');
  late final projectKmaStation = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_kma_station_projection_v1');
  late final projectKma = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_kma_report_project');
  late final projectKmaClock = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_kma_report_clock_v1');
  late final projectKmaFe = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_kma_fe_project');
  late final projectCwa = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cwa_report_project');
  late final projectCwaClock = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cwa_report_clock_v1');
  late final projectCea = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cea_report_project');
  late final projectCeaClock = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cea_report_clock_v1');
  late final projectSa = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_sa_report_project');
  late final projectSaClock = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_sa_report_clock_v1');
  late final projectPtwc = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_ptwc_report_project');
  late final projectNtwc = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_ntwc_report_project');
  late final projectIncois = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_incois_report_project');
  late final projectCat = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cat_report_project');
  late final projectCwaTsunami = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cwa_tsunami_report_project');
  late final nmefcSnapshotVersion = lib
      .lookupFunction<Uint32 Function(), int Function()>(
        'rq_whews_nmefc_snapshot_version',
      );
  late final internationalSnapshotVersion = lib
      .lookupFunction<Uint32 Function(), int Function()>(
        'rq_whews_int_snapshot_version',
      );
  late final ptwcDetailCommand = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_ptwc_detail_command');
  late final ntwcDetailCommand = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_ntwc_detail_command');
  late final incoisDetailCommand = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_incois_detail_command');
  late final nmefcDetailCommand = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_nmefc_detail_command');
  late final projectWeatherAlarm = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_weatheralarm_project');
  late final projectKmaCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_kma_catalog_project');
  late final projectKmaCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_kma_catalog_time_project_v1');
  late final projectCencCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cenc_catalog_project');
  late final projectCencCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cenc_catalog_time_project_v1');
  late final projectJmaCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_jma_catalog_project');
  late final projectJmaCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_jma_catalog_time_project_v1');
  late final projectEarlyEstCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_early_est_catalog_project');
  late final projectEarlyEstCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_early_est_catalog_time_project_v1');
  late final projectVa60 = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_va60_project');
  late final aggregateProductRoute = lib.lookupFunction<
    Int32 Function(Pointer<Uint8>, Size),
    int Function(Pointer<Uint8>, int)
  >('rq_whews_aggregate_product_route_v1');

  late final projectVaCatalog = lib.lookupFunction<
      Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>, Size, Pointer<Size>),
      Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Size>)
    >('rq_whews_va_catalog_v2');
  late final projectVaClock = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_va_clock_project_v1');
  late final projectGsrasCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_gsras_catalog_project');
  late final projectGenericCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_generic_catalog_time_project_v1');
  late final projectSpecializedCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_specialized_catalog_project_v1');
  late final projectUsgsCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_usgs_catalog_project');
  late final projectUsgsCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_usgs_catalog_time_project_v1');
  late final projectCwaCatalog = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cwa_catalog_project');
  late final projectCwaCatalogTime = lib
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          Pointer<Size>,
        )
      >('rq_whews_cwa_catalog_time_project_v1');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_whews_ingress_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
