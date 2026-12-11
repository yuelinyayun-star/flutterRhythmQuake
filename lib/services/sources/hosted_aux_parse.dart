import 'api_json_decoder.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:http/http.dart' as http;
import 'dart:typed_data';
import '../debug/map_drag_trace.dart';

/// Isolate-local. Only the Android BackgroundService root installs this; the
/// original parser remains synchronous on direct/non-hosted and Web paths.
abstract final class HostedAuxParse {
  static bool enabled = false;

  static Future<R> run<A, R>(String label, A raw, R Function(A) parse) {
    if (!enabled) return Future<R>.sync(() => parse(raw));
    return compute(_run<A, R>, (
      label,
      raw,
      parse,
    ), debugLabel: 'rq.aux.$label');
  }

  static R _run<A, R>((String, A, R Function(A)) job) =>
      MapDragTrace.measure('RQ/aux.parse.${job.$1}', () => job.$3(job.$2));

  // Do not send native-backed lazy collection wrappers across isolates.
  static dynamic plain(dynamic v) {
    if (v is Map)
      return <String, dynamic>{
        for (final e in v.entries) e.key as String: plain(e.value),
      };
    if (v is List) return v.map(plain).toList();
    return v;
  }
}

typedef AuxHttpBody = (Uint8List, Map<String, String>);
AuxHttpBody auxHttpBody(http.Response r) => (r.bodyBytes, r.headers);
http.Response auxResponse(AuxHttpBody r) =>
    http.Response.bytes(r.$1, 200, headers: r.$2);

dynamic _ownedJson(List<int> bytes) =>
    HostedAuxParse.plain(decodeApiJsonBytes(bytes));
dynamic _ownedLenient(List<int> bytes) => HostedAuxParse.plain(
  decodeApiJsonIngressBytes(bytes, allowMalformed: true),
);
Future<dynamic> hostedAuxJson(
  String name,
  List<int> bytes, {
  bool lenient = false,
}) => HostedAuxParse.enabled
    ? HostedAuxParse.run(name, bytes, lenient ? _ownedLenient : _ownedJson)
    : Future.sync(
        () => lenient
            ? decodeApiJsonIngressBytes(bytes, allowMalformed: true)
            : decodeApiJsonBytes(bytes),
      );
