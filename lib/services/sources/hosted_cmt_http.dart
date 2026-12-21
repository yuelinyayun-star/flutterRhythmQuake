import 'package:flutter/foundation.dart' show compute;
import 'package:http/http.dart' as http;

import '../debug/map_drag_trace.dart';
import 'hosted_aux_parse.dart';
import 'hosted_cmt_http_guard.dart'
    if (dart.library.io) 'hosted_cmt_http_guard_io.dart';

// No client pooling, status reinterpretation, or second transport. Worker
// owns the same one-shot package:http GET, response, and original parser.
// On the direct path the caller's Zone/client policy remains intact.
typedef _Job<A, R> = (String, Uri, Duration?, A, R Function(http.Response, A));

Future<(int, R?)> fetchCmtHttp<A, R>(
  String route,
  Uri uri,
  A arg,
  R Function(http.Response, A) parse, {
  Duration? timeout,
  bool Function()? stillCurrent,
}) async {
  final job = (route, uri, timeout, arg, parse);
  if (HostedAuxParse.enabled && canIsolateCmtHttp) {
    return compute(_worker<A, R>, job, debugLabel: 'rq.cmt.http.$route');
  }
  final response = await _get(uri, timeout);
  if (response.statusCode != 200 || stillCurrent?.call() == false) {
    return (response.statusCode, null);
  }
  if (HostedAuxParse.enabled) {
    // Transport override stays on its owning isolate; ordinary response data,
    // without the client/request object, may still use the previous parse path.
    final parsed = await HostedAuxParse.run(route, (
      auxHttpBody(response),
      arg,
      parse,
    ), _parseDetached<A, R>);
    return (response.statusCode, parsed);
  }
  return (response.statusCode, parse(response, arg));
}

Future<http.Response> _get(Uri uri, Duration? timeout) {
  final response = http.get(uri);
  return timeout == null ? response : response.timeout(timeout);
}

Future<(int, R?)> _worker<A, R>(_Job<A, R> job) async {
  MapDragTrace.mark('RQ/aux.http.worker.start.${job.$1}');
  final response = await _get(job.$2, job.$3);
  MapDragTrace.mark('RQ/aux.http.worker.received.${job.$1}');
  return (
    response.statusCode,
    response.statusCode == 200
        ? MapDragTrace.measure(
            'RQ/aux.parse.${job.$1}',
            () => job.$5(response, job.$4),
          )
        : null,
  );
}

R _parseDetached<A, R>((AuxHttpBody, A, R Function(http.Response, A)) data) =>
    data.$3(auxResponse(data.$1), data.$2);
