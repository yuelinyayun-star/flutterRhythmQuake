import 'weather_native_abi_guard.dart';
import '../web_rust_weather_gate_stub.dart'
    if (dart.library.js_interop) '../web_rust_weather_gate_web.dart';
import 'native_nsmc_live_stub.dart'
    if (dart.library.io) 'native_nsmc_live_io.dart'
    if (dart.library.js_interop) 'native_nsmc_live_web.dart'
    as native;
import 'hosted_aux_parse.dart';

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show debugPrint, visibleForTesting, VoidCallback;
import 'package:http/http.dart' as http;

import '../native_nsmc_image.dart';
import '../native_weather_playback_catalog.dart';

import 'web_source_proxy.dart';

class NsmcSatelliteCloudFrame {
  const NsmcSatelliteCloudFrame({required this.time, required this.imageBytes})
    : isTiled = false,
      onVisibleReady = null;
  NsmcSatelliteCloudFrame.tiles({required this.time, this.onVisibleReady})
    : imageBytes = Uint8List(0),
      isTiled = true;
  final DateTime time;
  final Uint8List imageBytes;
  final bool isTiled;
  final VoidCallback? onVisibleReady;
}

class NsmcSatelliteCloudService {
  static List<Map<String, dynamic>> _catalog(Uint8List bytes) => native.selected
      ? native.catalog(bytes)
      : NativeWeatherPlaybackCatalog.parse(4, bytes);
  static final _instance = NsmcSatelliteCloudService._(http.Client());
  factory NsmcSatelliteCloudService() => _instance;
  NsmcSatelliteCloudService._(this._client);

  @visibleForTesting
  NsmcSatelliteCloudService.forTest({required http.Client client})
    : _client = client;

  static const refreshInterval = Duration(minutes: 30);
  static const targetTimesUrl =
      'https://data.nsmc.org.cn/nsmcapi/v1/nsmc/image/animation/datatime/mongodb'
      '?dataCode=GEO_MULT_GBAL_L2_GGM_IRX_GLL_YYYYMMDD_HHmm_4000M.PNG&hourRange=24';
  static const mercatorLatitude = 85.0511287798066;
  static const imageWidth = 2048;
  static const imageHeight = 1024;

  final http.Client _client;
  final _frames = StreamController<NsmcSatelliteCloudFrame?>.broadcast();
  Timer? _timer;
  bool _started = false;
  bool _fetching = false;
  bool _queued = false;
  int _session = 0;
  NsmcSatelliteCloudFrame? _latestFrame;

  Stream<NsmcSatelliteCloudFrame?> get frameStream => _frames.stream;
  NsmcSatelliteCloudFrame? get latestFrame => _latestFrame;
  bool get isRunning => _started;

  void start({Duration interval = refreshInterval}) {
    if (_started) return;
    if (native.selected && !webRustWeatherAvailable('__rqNsmcLiveWasm')) return;
    if (native.selected &&
        !weatherNativeAbiReady('NSMC satellite', native.requireAbi)) {
      return;
    }
    _started = true;
    if (_latestFrame != null) _frames.add(_latestFrame);
    _timer = Timer.periodic(interval, (_) => unawaited(fetchNow()));
    unawaited(fetchNow());
  }

  void stop({bool clear = false}) {
    _started = false;
    _session++;
    _queued = false;
    _timer?.cancel();
    _timer = null;
    if (clear && _latestFrame != null) {
      _latestFrame = null;
      _frames.add(null);
    }
  }

  Future<void> fetchNow() async {
    if (!_started) return;
    if (_fetching) {
      _queued = true;
      return;
    }
    _fetching = true;
    try {
      do {
        _queued = false;
        final session = _session;
        try {
          final response = await _client
              .get(
                sourceUri(
                  Uri.parse(
                    native.selected ? native.plan(0) as String : targetTimesUrl,
                  ),
                ),
              )
              .timeout(
                Duration(seconds: native.selected ? native.policy(1) : 20),
              );
          if (native.selected
              ? native.policy(
                      3,
                      _started ? 1 : 0,
                      session == _session ? 1 : 0,
                    ) ==
                    0
              : !_started || session != _session)
            continue;
          if (native.selected
              ? native.policy(2, response.statusCode) == 0
              : response.statusCode != 200)
            continue;
          final catalog = await HostedAuxParse.run(
            'nsmcCatalog',
            response.bodyBytes,
            _catalog,
          );
          if (native.selected
              ? native.policy(
                      3,
                      _started ? 1 : 0,
                      session == _session ? 1 : 0,
                    ) ==
                    0
              : !_started || session != _session)
            continue;
          final time = catalog.isEmpty
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  catalog.last['epochMs'] as int,
                  isUtc: true,
                );
          if (time == null ||
              (_latestFrame != null &&
                  (native.selected
                      ? native.policy(
                              4,
                              time.millisecondsSinceEpoch,
                              _latestFrame!.time.millisecondsSinceEpoch,
                            ) ==
                            0
                      : !time.isAfter(_latestFrame!.time)))) {
            continue;
          }
          _latestFrame = NsmcSatelliteCloudFrame.tiles(time: time);
          _frames.add(_latestFrame);
        } catch (error) {
          debugPrint('[NsmcSatellite] fetch failed: ${error.runtimeType}');
        }
      } while (_queued && _started);
    } finally {
      _fetching = false;
    }
  }
}

DateTime? nsmcSatelliteLatestTime(Object? raw) {
  if (raw is! Map || raw['returnCode'] != 0 || raw['ds'] is! List) return null;
  DateTime? latest;
  for (final item in raw['ds'] as List) {
    if (item is! Map) continue;
    final date = item['dataDate'];
    final clock = item['dataTime'];
    if (date is! String ||
        clock is! String ||
        !RegExp(r'^\d{8}$').hasMatch(date) ||
        !RegExp(r'^\d{6}$').hasMatch(clock)) {
      continue;
    }
    final time = DateTime.tryParse('${date}T${clock}Z');
    if (time == null) continue;
    final stamp = time
        .toIso8601String()
        .replaceAll(RegExp(r'[-:T]'), '')
        .substring(0, 14);
    if (stamp != '$date$clock') continue;
    if (latest == null || time.isAfter(latest)) latest = time;
  }
  return latest;
}

Uri nsmcSatelliteImageUri(DateTime time) {
  final stamp = time
      .toUtc()
      .toIso8601String()
      .replaceAll(RegExp(r'[-:T]'), '')
      .substring(0, 12);
  if (native.selected) {
    final plan = native.plan(1, stamp) as List<dynamic>;
    return Uri.https(plan[0] as String, plan[1] as String, {
      for (final pair in plan[2] as List<dynamic>)
        pair[0] as String: pair[1] as String,
    });
  }
  return Uri.https('data.nsmc.org.cn', '/NSMCAPI/v1/nsmc/image/wms/compose', {
    'layers': 'GEOS_IRX',
    'datetime': stamp,
    'request': 'GetMap',
    'bbox':
        '-180,-${NsmcSatelliteCloudService.mercatorLatitude},180,${NsmcSatelliteCloudService.mercatorLatitude}',
    'width': '${NsmcSatelliteCloudService.imageWidth}',
    'height': '${NsmcSatelliteCloudService.imageHeight}',
    'version': '1.1.0',
    'format': 'png',
  });
}

int nsmcSatelliteSourceRow(int y, int outputHeight, int sourceHeight) {
  final mercatorY = math.pi * (1 - 2 * (y + 0.5) / outputHeight);
  final latitude =
      (2 * math.atan(math.exp(mercatorY)) - math.pi / 2) * 180 / math.pi;
  return ((NsmcSatelliteCloudService.mercatorLatitude - latitude) /
          (2 * NsmcSatelliteCloudService.mercatorLatitude) *
          sourceHeight)
      .floor()
      .clamp(0, sourceHeight - 1);
}

// The WMS returns EPSG:4326. Reproject rows for the map's EPSG:3857 in an
// isolate; preserve source RGBA values, including cloud opacity, unchanged.
Uint8List nsmcSatelliteToMercator(Uint8List bytes) =>
    NativeNsmcImage.project(bytes);

Uri nsmcSatelliteTileUri(DateTime time, int z, int x, int y) {
  final b = NativeNsmcImage.bounds(z, x, y);
  return nsmcSatelliteImageUri(time).replace(
    queryParameters: {
      ...nsmcSatelliteImageUri(time).queryParameters,
      'bbox': b.join(','),
      'width': '256',
      'height': '256',
    },
  );
}
