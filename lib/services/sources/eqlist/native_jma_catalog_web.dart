import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import '../../../core/utils/jma_seis_int_loc.dart';

@JS()
extension type _Jma551Runtime(JSObject _) implements JSObject {
  external JSNumber gate(JSNumber phase, JSNumber fact);
  external JSNumber schedule(JSNumber phase, JSNumber present, JSNumber age);
  external JSNumber allowRow(JSNumber phase, JSNumber fact);
  external JSNumber shindo(
    JSUint16Array place,
    JSNumber lat,
    JSNumber lon,
    JSString scale,
    JSNumber foreign,
  );
  external JSString scale(JSUint16Array value);
  external JSNumber title(JSString wire);
  external JSFloat64Array numbers(JSString wire);
  external JSString clocks(JSUint16Array origin, JSUint16Array issue);
  external JSString map(JSNumber phase, JSString wire);
  external JSNumber route(JSNumber issue, JSNumber quake);
}

_Jma551Runtime _require({bool live = false}) {
  final key = live ? '__rqP2p551Live' : '__rqJma551Catalogue';
  final value = globalContext.getProperty<JSObject?>(key.toJS);
  if (value != null) return _Jma551Runtime(value);
  final errors = globalContext.getProperty<JSObject?>(
    '__rqWeatherCapabilityErrors'.toJS,
  );
  final why = errors?.getProperty<JSString?>(key.toJS)?.toDart;
  throw StateError(
    'Required Rust Web JMA 551 $key unavailable${why == null ? '' : ': $why'}',
  );
}

JSUint16Array _units(String value) => Uint16List.fromList(value.codeUnits).toJS;
String _text(Object? value) =>
    String.fromCharCodes((value as List).cast<int>());
Object? _map(int phase, Map<String, Object?> fields, {bool live = false}) =>
    jsonDecode(
      _require(live: live).map(phase.toJS, jsonEncode(fields).toJS).toDart,
    );

abstract final class NativeJmaCatalogueHttp {
  static const webDefault = bool.fromEnvironment(
    'RQ_WEB_JMA_551_CATALOGUE_RUST',
    defaultValue: true,
  );
  static const enabled = webDefault;
  static void requireAbi() => _require();
  static void requireRowsAbi() => _require();
  static void requireScheduleAbi() => _require();
  static void requireTitleAbi() => _require();
  static void requireClocksAbi() => _require();
  static void requireNumbersAbi() => _require();
  static void requireMapAbi() => _require();
  static int gate(int phase, int fact) =>
      _require().gate(phase.toJS, fact.toJS).toDartInt;
  static bool allowRowFact(int phase, int fact) =>
      _require().allowRow(phase.toJS, fact.toJS).toDartInt == 1;
  static bool admitPoll(int? ageUs) =>
      _require()
          .schedule(0.toJS, (ageUs == null ? 0 : 1).toJS, (ageUs ?? 0).toJS)
          .toDartInt ==
      1;
  static Duration duration(int phase) => Duration(
    microseconds: _require().schedule(phase.toJS, 0.toJS, 0.toJS).toDartInt,
  );
  static int reportScale(String text) =>
      int.parse(_require().scale(_units(text)).toDart);
  static String? rowShindo(
    String location,
    double lat,
    double lon,
    int scale,
    bool foreign,
  ) {
    final idx = _require()
        .shindo(
          _units(location),
          lat.toJS,
          lon.toJS,
          scale.toString().toJS,
          (foreign ? 1 : 0).toJS,
        )
        .toDartInt;
    return idx < 0
        ? null
        : const [
            '0',
            '1',
            '2',
            '3',
            '4',
            '5-',
            '5+',
            '6-',
            '6+',
            '7',
            '不明',
          ][idx];
  }

  static String rowTitle(List<String> texts) {
    final idx = _require()
        .title(jsonEncode([for (final s in texts) s.codeUnits]).toJS)
        .toDartInt;
    if (idx < 0) throw StateError('Rust Web JMA 551 title rejected input');
    return const [
      '地震情報',
      '震度速報',
      '震源情報',
      '震度・震源情報',
      '各地の震度情報',
      'その他の情報',
      '遠地地震に関する情報',
      '遠地噴火に関する情報',
    ][idx];
  }

  static List<double> rowNumbers(List<Object?> values) => _require()
      .numbers(
        jsonEncode([
          for (final o in values) [o is num, (o?.toString() ?? '').codeUnits],
        ]).toJS,
      )
      .toDart;
  static (String, DateTime?, DateTime?) rowClocks(String origin, String issue) {
    final row = jsonDecode(
      _require().clocks(_units(origin), _units(issue)).toDart,
    ) as List;
    final fields = (row[1] as List).cast<int>();
    DateTime? materialize(int at) {
      if (fields[at] == 0) return null;
      final make = fields[at + 1] == 1 ? DateTime.utc : DateTime.new;
      final us = fields[at + 8];
      try {
        return make(
          fields[at + 2],
          fields[at + 3],
          fields[at + 4],
          fields[at + 5],
          fields[at + 6],
          fields[at + 7],
          us ~/ 1000,
          us % 1000,
        );
      } on ArgumentError {
        return null;
      }
    }

    return (_text(row[0]), materialize(0), materialize(9));
  }
}

Map<String, Object?> _scale(Object? value) => {
  'scale': value?.toString().codeUnits,
  'scaleKind': switch (value) {
    int _ => 'int',
    double _ => 'double',
    String _ => 'string',
    _ => 'other',
  },
};

abstract final class NativeP2pPoints {
  static bool _stationTableSent = false;
  static void requireAbi() => _require();
  static String warnArea(List? points, {bool live = false}) {
    if (points == null || points.isEmpty) return '';
    final rows = _map(0, {
      if (!_stationTableSent)
        'stations': [
          for (final entry in JmaSeisIntLoc.getStations())
            [entry.name.codeUnits, entry.sect.codeUnits],
        ],
      'points': [
        for (final point in points)
          if (point is Map<String, dynamic>)
            {
              'addr': point['addr']?.toString().codeUnits,
              'isArea': point['isArea'] == true,
              ..._scale(point['scale']),
            },
      ],
    }, live: live) as List?;
    if (rows == null) throw StateError('Invalid P2P station scale');
    _stationTableSent = true;
    return rows.isEmpty
        ? ''
        : jsonEncode([
            for (final row in rows)
              {'name': _text(row[0]), 'intensity': row[1], 'className': row[2]},
          ]);
  }
}

abstract final class NativeP2pReportMaximum {
  static void requireAbi() => _require();
  static (String, String) project(
    Object? scale,
    String? issueType,
    List? points, {
    bool live = false,
  }) {
    final row = _map(1, {
      'scale': _scale(scale),
      'issueType': issueType,
      'points': [
        for (final point in points ?? const [])
          point is Map ? _scale(point['scale']) : null,
      ],
    }, live: live) as List?;
    if (row == null) throw StateError('Invalid P2P report or point scale');
    return (row[0] as String, row[1] as String);
  }
}

abstract final class NativeP2pQuakeFields {
  static void requireAbi() => _require();
  static (String, double, double, double?, double?) project(
    Object? hypocenter,
    String? type, {
    bool live = false,
  }) {
    final raw = hypocenter is Map ? hypocenter : null;
    List<int>? number(Object? n) =>
        n is num || n is String ? n.toString().codeUnits : null;
    final row = _map(2, {
      'issueType': type,
      'name': raw?['name']?.toString().codeUnits,
      'latitude': number(raw?['latitude']),
      'longitude': number(raw?['longitude']),
      'magnitude': number(raw?['magnitude']),
      'depth': number(raw?['depth']),
      'depthText': raw?['depth']?.toString().codeUnits,
    }, live: live) as List;
    return (
      _text(row[0]),
      (row[1] as num).toDouble(),
      (row[2] as num).toDouble(),
      (row[3] as num?)?.toDouble(),
      (row[4] as num?)?.toDouble(),
    );
  }
}

abstract final class NativeP2pEventClock {
  static void requireAbi() => _require();
  static (String, DateTime?, DateTime?) project({
    required String? earthquakeClock,
    required String? issueClock,
    required Object? issueId,
    required Object? outerId,
    bool live = false,
  }) {
    final row = _map(3, {
      'earthquakeClock': earthquakeClock?.codeUnits,
      'issueClock': issueClock?.codeUnits,
      'issueId': issueId?.toString().codeUnits,
      'outerId': outerId?.toString().codeUnits,
    }, live: live) as List;
    return (_text(row[0]), _materialize(row[1]), _materialize(row[2]));
  }

  static DateTime? _materialize(Object? raw) {
    if (raw == null) return null;
    final clock = raw as Map, civil = (clock['civil'] as List).cast<int>();
    final ms = civil[6] ~/ 1000, us = civil[6] % 1000;
    if (clock['normalizeUtc'] == true) {
      try {
        final t = DateTime.utc(
          civil[0],
          civil[1],
          civil[2],
          civil[3],
          civil[4],
          civil[5],
          ms,
          us,
        );
        return DateTime(
          t.year,
          t.month,
          t.day,
          t.hour,
          t.minute,
          t.second,
          t.millisecond,
          t.microsecond,
        );
      } on ArgumentError {
        return null;
      }
    }
    return DateTime(
      civil[0],
      civil[1],
      civil[2],
      civil[3],
      civil[4],
      civil[5],
      ms,
      us,
    );
  }
}

abstract final class NativeP2pBulletinTitle {
  static void requireAbi() => _require();
  static String project(
    String? type,
    Object? free,
    Object? forecast,
    Object? quake, {
    bool live = false,
  }) => _map(4, {
    'issueType': type,
    'freeFormComment': free?.toString().codeUnits,
    'forecast': forecast?.toString().codeUnits,
    'earthquakeComment': quake?.toString().codeUnits,
  }, live: live) as String;
}

abstract final class WebP2p551Live {
  static const enabled = bool.fromEnvironment(
    'RQ_WEB_P2P_551_LIVE_RUST',
    defaultValue: true,
  );
  static void requireAbi() => _require(live: true);
  static int route(bool issue, bool earthquake) =>
      _require(live: true)
          .route((issue ? 1 : 0).toJS, (earthquake ? 1 : 0).toJS)
          .toDartInt;
  static Object? merge(Map<String, Object?> wire) => _map(5, wire, live: true);
  static String points(List? rows) =>
      NativeP2pPoints.warnArea(rows, live: true);
  static (String, String) maximum(Object? scale, String? type, List? rows) =>
      NativeP2pReportMaximum.project(scale, type, rows, live: true);
  static (String, double, double, double?, double?) quake(
    Object? hypocenter,
    String? type,
  ) => NativeP2pQuakeFields.project(hypocenter, type, live: true);
  static (String, DateTime?, DateTime?) clock({
    required String? earthquakeClock,
    required String? issueClock,
    required Object? issueId,
    required Object? outerId,
  }) => NativeP2pEventClock.project(
    earthquakeClock: earthquakeClock,
    issueClock: issueClock,
    issueId: issueId,
    outerId: outerId,
    live: true,
  );
  static String title(
    String? type,
    Object? free,
    Object? forecast,
    Object? quake,
  ) => NativeP2pBulletinTitle.project(type, free, forecast, quake, live: true);
}

@JS()
extension type _P2p552Runtime(JSObject _) implements JSObject {
  external JSString project(JSString wire);
}

abstract final class WebP2p552Live {
  static const enabled = bool.fromEnvironment(
    'RQ_WEB_P2P_552_LIVE_RUST',
    defaultValue: true,
  );
  static Map<String, dynamic> project(Map<String, dynamic> payload) {
    const key = '__rqP2p552Live';
    final value = globalContext.getProperty<JSObject?>(key.toJS);
    if (value == null) {
      final errors = globalContext.getProperty<JSObject?>(
        '__rqWeatherCapabilityErrors'.toJS,
      );
      final why = errors?.getProperty<JSString?>(key.toJS)?.toDart;
      throw StateError(
        'Required Rust Web P2P 552 unavailable' + (why == null ? '' : ': $why'),
      );
    }
    final model = jsonDecode(
      _P2p552Runtime(value).project(jsonEncode({...payload, 'code': 552}).toJS).toDart,
    ) as Map<String, dynamic>;
    return {...model, 'sourcePayload': payload};
  }
}