import 'weather_native_abi_guard.dart';
import '../web_rust_weather_gate_stub.dart'
    if (dart.library.js_interop) '../web_rust_weather_gate_web.dart';
import 'native_cma_precip_station_stub.dart'
    if (dart.library.io) 'native_cma_precip_station_io.dart'
    as native;

import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'api_json_decoder.dart';
import 'precipitation_stations_decoder.dart';
import 'source_http_client.dart';
import 'web_source_proxy.dart';
import 'web_precip_station_owner_stub.dart'
    if (dart.library.js_interop) 'web_precip_station_owner_web.dart'
    as web;

class PrecipitationStationsService {
  PrecipitationStationsService({http.Client? client})
    : _injected=client, _client=client ?? (web.selected ? null : createSourceHttpClient());

  final http.Client? _client;
  final http.Client? _injected;
  bool _closed=false;
  web.WebPrecipStationOwner? _web;

  Future<Float64List?> fetch(DateTime time, Completer<void> abort) async {
    if (native.selected &&
        !weatherNativeAbiReady(
          'CMA hourly precipitation stations',
          native.requireAbi,
        )) {
      return null;
    }
    if (web.selected) {
      if (_closed || !webRustWeatherAvailable('__rqPrecipStationWasm')) return null;
      return (_web??=web.WebPrecipStationOwner()).fetch(time,abort,_injected);
    }
    final Uri uri;
    final int stamp;
    {
      final local = time.toUtc().add(
        Duration(hours: native.selected ? native.policy(1) : 8),
      );
      final hour = local.hour.toString().padLeft(2, '0');
      stamp = native.selected
          ? native.policy(2, local.year, local.month, local.day, local.hour)
          : local.year * 1000000 +
                local.month * 10000 +
                local.day * 100 +
                local.hour;
      uri = Uri.https(
        'img.weather.com.cn',
        '/newwebgis/sk/$hour/p_r.json',
        const {'callback': 'webgisDot'},
      );
    }
    final request =
        http.AbortableRequest('GET', sourceUri(uri), abortTrigger: abort.future)
          ..headers.addAll(
            sourceHeaders(const {
                  'Referer': 'https://www.weather.com.cn/live/',
                }) ??
                const {},
          );
    try {
      return await (() async {
        final response = await _client!.send(request);
        if (native.selected
            ? native.policy(
                    3,
                    response.statusCode,
                    response.contentLength ?? 0,
                  ) ==
                  0
            : response.statusCode != 200 ||
                  (response.contentLength ?? 0) > 512 * 1024) {
          await response.stream.listen(null).cancel();
          return null;
        }
        final bytes = await readApiJsonBytes(
          response.stream.transform(
            StreamTransformer.fromBind((stream) async* {
              var size = 0;
              await for (final chunk in stream) {
                size += chunk.length;
                if (native.selected
                    ? native.policy(4, size) == 0
                    : size > 512 * 1024) {
                  throw const FormatException('Oversized station data');
                }
                yield chunk;
              }
            }),
          ),
        );
        if (abort.isCompleted) return null;
        return decodePrecipitationStations(bytes, stamp);
      })().timeout(
        Duration(
          seconds: native.selected ? native.policy(5) : 8,
        ),
        onTimeout: () {
          if (!abort.isCompleted) abort.complete();
          return null;
        },
      );
    } on http.ClientException {
      return null;
    } on FormatException {
      return null;
    }
  }

  void close() { _closed=true; _web?.close(); _client?.close(); }
}
