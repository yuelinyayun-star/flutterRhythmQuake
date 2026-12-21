import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';

import '../core/utils/quake_time.dart';
import '../models/quake_message.dart';

@JS()
extension type _CatalogueRuntime(JSObject _) implements JSObject {
  external JSString run(JSNumber op, JSString input);
}

abstract final class WebCatalogueProjection {
  static const enabled = bool.fromEnvironment(
    'RQ_WEB_CROSS_SOURCE_CATALOGUE_RUST',
    defaultValue: true,
  );
  static const _key = '__rqWebCatalogueProjection';
  static _CatalogueRuntime? get _bridge {
    final v = globalContext.getProperty<JSObject?>(_key.toJS);
    return v == null ? null : _CatalogueRuntime(v);
  }

  static bool _reported = false;
  static bool ready() {
    if (_bridge != null) return true;
    if (!_reported) {
      _reported = true;
      final failures = globalContext.getProperty<JSObject?>(
        '__rqWeatherCapabilityErrors'.toJS,
      );
      final detail = failures?.getProperty<JSString?>(_key.toJS)?.toDart;
      debugPrint(
        'Web Rust cross-source catalogue unavailable: ${detail ?? 'missing Wasm capability'}',
      );
    }
    return false;
  }

  static final _reportedOperations = <String>{};

  static T? attempt<T extends Object>(String operation, T Function() call) {
    if (!ready()) return null;
    try {
      final result = call();
      _reportedOperations.remove(operation);
      return result;
    } on Object catch (error) {
      if (_reportedOperations.add(operation)) {
        debugPrint(
          'Web Rust cross-source catalogue $operation failed (${error.runtimeType}); previous catalogue retained, no Dart fallback.',
        );
      }
      return null;
    }
  }

  static Object? _query(int op, Map<String, Object?> data) => jsonDecode(
    (_bridge ?? (throw StateError('Web Rust catalogue unavailable')))
        .run(op.toJS, jsonEncode(data).toJS)
        .toDart,
  );
  static Object? _num(double? value) =>
      value == null || value.isFinite ? value : value.toString();
  static DateTime _bucketUtc(QuakeMessage e) {
    final t = e.originTime;
    return DateTime.utc(
      t.year,
      t.month,
      t.day,
      t.hour,
      t.minute,
      t.second,
      t.millisecond,
      t.microsecond,
    ).subtract(Duration(hours: QuakeTime.isJapanSource(e.source) ? 9 : 8));
  }

  static Map<String, Object?> _row(QuakeMessage e, {required bool flat}) {
    final t = flat ? QuakeTime.eventInstantUtc(e) : _bucketUtc(e);
    return {
      'jma':
          e.source == QuakeSourceType.wolfx ||
          e.source == QuakeSourceType.jma_fan ||
          e.source == QuakeSourceType.p2p,
      'id': e.eventId.codeUnits,
      'place': e.location.codeUnits,
      'lat': _num(e.latitude),
      'lon': _num(e.longitude),
      'mag': _num(e.magnitude),
      'depth': _num(e.depth),
      if (flat) ...{
        'flatMs': t.millisecondsSinceEpoch.toString(),
        'flatUs': t.microsecondsSinceEpoch.toString(),
        'reportUs': e.reportTime?.microsecondsSinceEpoch.toString(),
        'reviewText':
            '${e.infoTypeName ?? ''} ${e.reviewType ?? ''} ${e.reportNumText ?? ''} ${e.tsunamiWarning ?? ''}'
                .codeUnits,
      } else ...{
        'bucketMs': t.millisecondsSinceEpoch.toString(),
        'bucketUs': t.microsecondsSinceEpoch.toString(),
      },
    };
  }

  static List<QuakeMessage> flat(
    Map<String, List<QuakeMessage>> buckets,
    Set<String> sources,
    double magnitude,
    double? Function(String) threshold,
  ) {
    final input = <Map<String, Object?>>[], rows = <QuakeMessage>[];
    for (final entry in buckets.entries) {
      final cutoff = threshold(entry.key);
      for (final row in entry.value) {
        rows.add(row);
        input.add({
          ..._row(row, flat: true),
          'bucket': entry.key,
          'threshold': _num(cutoff),
        });
      }
    }
    final selected = (_query(0, {
      'rows': input,
      'enabled': sources.toList(),
      'mag': _num(magnitude),
    }) as List).cast<int>();
    return [for (final i in selected) rows[i]];
  }

  static bool sameJma(QuakeMessage a, QuakeMessage b) =>
      _query(1, {'a': _row(a, flat: false), 'b': _row(b, flat: false)}) as bool;
  static List<int?> observed(
    List<QuakeMessage> summaries,
    List<QuakeMessage> reports,
  ) => (_query(2, {
    'summaries': [for (final e in summaries) _row(e, flat: false)],
    'reports': [for (final e in reports) _row(e, flat: false)],
  }) as List).cast<int?>();
  static List<QuakeMessage> sortBucket(List<QuakeMessage> rows) {
    final order = (_query(3, {
      'rows': [for (final e in rows) _row(e, flat: false)],
    }) as List).cast<int>();
    return [for (final i in order) rows[i]];
  }

  static ({
    List<QuakeMessage>? pruned,
    List<QuakeMessage>? updated,
    Map<String, String> aliases,
  })
  upsert(
    String bucket,
    List<QuakeMessage> rows,
    QuakeMessage incoming,
    bool replay,
    Map<String, String>? aliases,
    bool unified,
    QuakeSourceType? agency,
  ) {
    final refs = Map<QuakeMessage, int>.identity();
    Map<String, Object?> encode(QuakeMessage e) {
      final a = QuakeTime.eventInstantUtc(e);
      final plus = a.add(const Duration(hours: 8));
      String two(int i) => i.toString().padLeft(2, '0');
      String fixed(double v, int digits) =>
          v.isFinite ? v.toStringAsFixed(digits) : v.toString();
      return {
        ..._row(e, flat: false),
        'ref': refs.putIfAbsent(e, () => refs.length),
        'review': e.reviewType?.codeUnits ?? const <int>[],
        'infoType': e.infoTypeName?.codeUnits ?? const <int>[],
        'api': e.apiTypeLabel?.codeUnits ?? const <int>[],
        'reportText': e.reportNumText?.codeUnits ?? const <int>[],
        'cenc': e.source == QuakeSourceType.cenc,
        'agency': e.source == agency,
        'latText': e.latitude.toString(),
        'lonText': e.longitude.toString(),
        'magText': e.magnitude.toString(),
        'depthText': e.depth.toString(),
        'lat3': fixed(e.latitude, 3),
        'lon3': fixed(e.longitude, 3),
        'depth1': fixed(e.depth, 1),
        'depthRound': e.depth.isFinite
            ? e.depth.round().toString()
            : e.depth.toString(),
        'agencyMs': a.millisecondsSinceEpoch.toString(),
        'agencyUs': a.microsecondsSinceEpoch.toString(),
        'agencyReport': e.reportTime == null
            ? null
            : QuakeTime.eventInstantUtc(
                e,
                value: e.reportTime,
              ).microsecondsSinceEpoch.toString(),
        'utcMinute': a.second == 0 && a.millisecond == 0 && a.microsecond == 0,
        'utcSecondZero': a.second == 0,
        'wallMinute':
            e.originTime.second == 0 &&
            e.originTime.millisecond == 0 &&
            e.originTime.microsecond == 0,
        'utcPlus8Clock':
            '${plus.year}${two(plus.month)}${two(plus.day)}${two(plus.hour)}${two(plus.minute)}${two(plus.second)}',
        if (bucket == 'whews_ingv') 'ingvId': _num(double.tryParse(e.eventId)),
      };
    }

    final answer = _query(4, {
      'bucket': bucket,
      'rows': [for (final e in rows) encode(e)],
      'incoming': encode(incoming),
      'aliasesEnabled': aliases != null,
      'unifiedAgency': unified,
      'replay': replay,
      'aliases': [
        for (final e in aliases?.entries ?? const <MapEntry<String, String>>[])
          [e.key.codeUnits, e.value.codeUnits],
      ],
    }) as Map<String, dynamic>;
    List<QuakeMessage>? select(Object? slots) => slots == null
        ? null
        : [
            for (final slot in (slots as List).cast<int>())
              slot == -1 ? incoming : rows[slot],
          ];
    String text(Object? input) =>
        String.fromCharCodes((input as List).cast<int>());
    return (
      pruned: select(answer['pruned']),
      updated: select(answer['updated']),
      aliases: {
        for (final pair in (answer['aliases'] as List))
          text(pair[0]): text(pair[1]),
      },
    );
  }
}
