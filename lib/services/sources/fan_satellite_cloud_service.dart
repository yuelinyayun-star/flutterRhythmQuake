import 'weather_native_abi_guard.dart';
import '../web_rust_weather_gate_stub.dart'
    if (dart.library.js_interop) '../web_rust_weather_gate_web.dart';
import 'native_fan_cloud_stub.dart'
    if (dart.library.io) 'native_fan_cloud_io.dart'
    as native;
import 'hosted_aux_parse.dart';

import 'dart:async';

import 'api_json_decoder.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb;
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'web_source_proxy.dart';
import 'web_zhejiang_cloud_owner_stub.dart'
    if (dart.library.js_interop) 'web_zhejiang_cloud_owner_web.dart';

class FanSatelliteCloudFrame {
  const FanSatelliteCloudFrame({
    required this.time,
    required this.southWest,
    required this.northEast,
    required this.imageBytes,
  });

  final DateTime time;
  final LatLng southWest;
  final LatLng northEast;
  final Uint8List imageBytes;
}

class FanSatelliteCloudService {
  static final FanSatelliteCloudService _instance =
      FanSatelliteCloudService._internal();
  factory FanSatelliteCloudService() => _instance;
  FanSatelliteCloudService._internal();

  // Keep the legacy type name for the existing foreground/background payload.
  static const String _zhejiangCloudUrl =
      'https://typhoon.slt.zj.gov.cn/Api/LeastCloud/?type=30';

  static const Map<String, String> _headers = {
    'User-Agent': 'flutterrhythmquake/1.0',
    'Accept': 'application/json',
    'Referer': 'https://typhoon.slt.zj.gov.cn/',
  };

  final StreamController<FanSatelliteCloudFrame?> _frameController =
      StreamController<FanSatelliteCloudFrame?>.broadcast();

  Timer? _timer;
  WebZhejiangCloudOwner<FanSatelliteCloudFrame>? _web;
  bool get _useWeb =>
      kIsWeb &&
      const bool.fromEnvironment(
        'RQ_WEB_ZHEJIANG_CLOUD_CANDIDATE',
        defaultValue: true,
      );
  WebZhejiangCloudOwner<FanSatelliteCloudFrame> _webOwner() =>
      _web ??= WebZhejiangCloudOwner(
        get: (uri) =>
            http.get(sourceUri(uri), headers: sourceHeaders(_headers)),
        project: _projectNativeRow,
        publish: (frame) {
          _latestFrame = frame;
          _frameController.add(frame);
        },
      );
  bool _started = false;
  bool _fetching = false;
  bool _fetchQueued = false;
  int _session = 0;
  FanSatelliteCloudFrame? _latestFrame;

  Stream<FanSatelliteCloudFrame?> get frameStream => _frameController.stream;
  FanSatelliteCloudFrame? get latestFrame => _latestFrame;
  bool get isRunning => _started;

  void start({
    Duration interval = const Duration(minutes: 30),
    int startupAttempts = 3,
  }) {
    if (_useWeb) {
      if (!webRustWeatherAvailable('__rqFanWebCloudWasm')) return;
      final owner = _webOwner();
      _started = true;
      owner.start(interval, startupAttempts);
      return;
    }
    if (native.selected &&
        !weatherNativeAbiReady('FAN Zhejiang satellite', native.requireAbi)) {
      return;
    }
    if (_started) {
      if (_latestFrame == null) {
        unawaited(fetchNow(maxAttempts: startupAttempts));
      }
      return;
    }
    _started = true;
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => unawaited(fetchNow()));
    unawaited(fetchNow(maxAttempts: startupAttempts));
  }

  void stop({bool clear = false}) {
    if (_useWeb) {
      _started = false;
      _web?.stop(clear: clear);
      return;
    }
    _session++;
    _timer?.cancel();
    _timer = null;
    _started = false;
    _fetchQueued = false;
    if (clear && _latestFrame != null) {
      _latestFrame = null;
      _frameController.add(null);
    }
  }

  Future<void> fetchNow({int maxAttempts = 1}) async {
    if (_useWeb) {
      if (_started) await _web?.fetch(maxAttempts);
      return;
    }
    final attempts = native.selected
        ? native.policy(1, maxAttempts)
        : (maxAttempts < 1 ? 1 : maxAttempts);
    if (_fetching) {
      _fetchQueued = true;
      return;
    }
    _fetching = true;
    try {
      do {
        _fetchQueued = false;
        final session = _session;
        for (var attempt = 1; attempt <= attempts; attempt++) {
          if (!_valid(session)) return;
          final ok = await _fetchOnce(session);
          if (ok || !_valid(session)) break;
          if (attempt < attempts) {
            await Future<void>.delayed(
              Duration(
                seconds: native.selected
                    ? native.policy(2, attempt)
                    : attempt * 2,
              ),
            );
          }
        }
      } while (_eligible(_fetchQueued, _started));
    } finally {
      _fetching = false;
    }
  }

  bool _eligible(bool a, bool b) =>
      native.selected ? native.policy(3, a ? 1 : 0, b ? 1 : 0) == 1 : a && b;
  bool _valid(int session) => _eligible(_started, session == _session);

  Future<bool> _fetchOnce(int session) async {
    try {
      final response = await http
          .get(
            sourceUri(Uri.parse(_zhejiangCloudUrl)),
            headers: sourceHeaders(_headers),
          )
          .timeout(Duration(seconds: native.selected ? native.policy(5) : 20));
      if (!_valid(session)) return false;
      if ((native.selected
          ? native.policy(4, response.statusCode) == 0
          : response.statusCode != 200)) {
        debugPrint('[ZhejiangSatelliteCloud] HTTP ${response.statusCode}');
        return false;
      }
      final frame = native.selected
          ? _nativeFrameFromBytes(response.bodyBytes)
          : await HostedAuxParse.run(
              'fanSatelliteDirectory',
              response.bodyBytes,
              _frameFromBytes,
            );
      if (frame == null) return false;
      if (!_valid(session)) return false;
      _latestFrame = frame;
      _frameController.add(frame);
      debugPrint('[ZhejiangSatelliteCloud] updated: ${frame.time}');
      return true;
    } catch (e) {
      debugPrint('[ZhejiangSatelliteCloud] fetch error: $e');
      return false;
    }
  }

  static FanSatelliteCloudFrame? _nativeFrameFromBytes(List<int> bytes) {
    final row = native.frame(bytes);
    return row == null ? null : _projectNativeRow(row);
  }

  static FanSatelliteCloudFrame? _projectNativeRow(List<dynamic> row) {
    int at(int i) => row[i] as int;
    double coord(int i) => double.parse(row[i] as String);
    final time = DateTime(at(0), at(1), at(2), at(3), at(4));
    if (time.year != at(0) ||
        time.month != at(1) ||
        time.day != at(2) ||
        time.hour != at(3) ||
        time.minute != at(4)) {
      return null; // Wall-clock normalization belongs to the host timezone.
    }
    return FanSatelliteCloudFrame(
      time: time,
      southWest: LatLng(coord(5), coord(7)),
      northEast: LatLng(coord(6), coord(8)),
      imageBytes: base64Decode(row[9] as String),
    );
  }

  static FanSatelliteCloudFrame? _frameFromBytes(List<int> bytes) {
    final json = decodeApiJsonBytes(bytes);
    if (json is! Map) {
      debugPrint('[ZhejiangSatelliteCloud] response is not an object');
      return null;
    }
    return parseZhejiangFrame(Map<String, dynamic>.from(json));
  }

  static FanSatelliteCloudFrame? parseZhejiangFrame(Map<String, dynamic> raw) {
    final diffTime = _parseDouble(raw['diffTime']);
    if (diffTime == null || diffTime < 0 || diffTime >= 30000) {
      debugPrint('[ZhejiangSatelliteCloud] stale or missing cloud frame');
      return null;
    }
    final time = _parseTime(raw['timeStr']);
    final south = _parseDouble(raw['minLat']);
    final north = _parseDouble(raw['maxLat']);
    final west = _parseDouble(raw['minLng']);
    final east = _parseDouble(raw['maxLng']);
    final image = raw['cloudname'];
    if (time == null ||
        south == null ||
        north == null ||
        west == null ||
        east == null ||
        south < -90 ||
        north > 90 ||
        south >= north ||
        west < -180 ||
        east > 180 ||
        west >= east ||
        image is! String ||
        !image.startsWith('data:image/png;base64,')) {
      debugPrint('[ZhejiangSatelliteCloud] invalid cloud frame metadata');
      return null;
    }
    try {
      final bytes = base64Decode(
        image.substring('data:image/png;base64,'.length),
      );
      if (bytes.length < 24 ||
          bytes[0] != 0x89 ||
          bytes[1] != 0x50 ||
          bytes[2] != 0x4e ||
          bytes[3] != 0x47) {
        debugPrint('[ZhejiangSatelliteCloud] invalid PNG image');
        return null;
      }
      return FanSatelliteCloudFrame(
        time: time,
        southWest: LatLng(south, west),
        northEast: LatLng(north, east),
        imageBytes: bytes,
      );
    } catch (e) {
      debugPrint('[ZhejiangSatelliteCloud] image decode error: $e');
      return null;
    }
  }

  static DateTime? _parseTime(Object? value) {
    final text = '${value ?? ''}'.trim();
    final match = RegExp(r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})\.png$')
        .firstMatch(text);
    if (match == null) return null;
    final parts = [
      for (var index = 1; index <= 5; index++) int.parse(match[index]!),
    ];
    final time = DateTime(parts[0], parts[1], parts[2], parts[3], parts[4]);
    if (time.year != parts[0] ||
        time.month != parts[1] ||
        time.day != parts[2] ||
        time.hour != parts[3] ||
        time.minute != parts[4]) {
      return null;
    }
    return time;
  }

  static double? _parseDouble(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }
}
