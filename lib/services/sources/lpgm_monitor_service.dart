import 'dart:async';
import 'api_json_decoder.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../../models/nied_scan_positions.dart';
import '../../models/nied_station_db.dart';
import 'http_response_bytes.dart';
import 'web_source_proxy.dart';
import 'station_image_decoder.dart';
import 'nied_background_worker.dart';
import 'native_station_image_decoder.dart';
import 'native_lmoni_lpgm_feed.dart'
    if (dart.library.io) 'native_lmoni_lpgm_feed_io.dart';

class LpgmStationReading {
  final String code;
  final String name;
  final LatLng coordinate;
  final double sva;
  final int lpgmClass;

  const LpgmStationReading({
    required this.code,
    required this.name,
    required this.coordinate,
    required this.sva,
    required this.lpgmClass,
  });
}

class LpgmSnapshot {
  final DateTime dataTime;
  final double maxSva;
  final int maxClass;
  final List<LpgmStationReading> topStations;

  /// Original RGB color at the max-SVA station position on the GIF image
  final int? maxRawRgb;

  const LpgmSnapshot({
    required this.dataTime,
    required this.maxSva,
    required this.maxClass,
    required this.topStations,
    this.maxRawRgb,
  });
}

class LpgmInputFrame {
  final DateTime dataTime;
  final Uint8List imageBytes;

  const LpgmInputFrame({required this.dataTime, required this.imageBytes});
}

class LpgmMonitorService {
  static final LpgmMonitorService _instance = LpgmMonitorService._internal();
  factory LpgmMonitorService() => _instance;
  LpgmMonitorService._internal();

  static const int _imgW = 352;
  static const int _imgH = 400;
  // ISKH08 (Tsubata) is a persistent LPGM-layer outlier. Keep the source GIF
  // untouched and exclude this station only from derived readings.
  static const Set<String> blockedStationCodes = {'ISKH08'};
  static const String _latestUrl =
      'https://www.lmoni.bosai.go.jp/img_svr/webservice/server/pros/latest.json';
  static const String legendImageUrl =
      'https://www.lmoni.bosai.go.jp/monitor/data/data/map_img/ScaleImg2/nied_abrspmx_s_w_scale.png';
  static const Duration _metadataTimeout = Duration(seconds: 3);
  static const Duration _imageTimeout = Duration(seconds: 3);
  static const Duration _metadataRefreshInterval = Duration(seconds: 60);

  bool get _nativeFeed =>
      NativeLmoniLpgmFeed.supported && NativeLmoniLpgmFeed.selected;
  String? nativeFeedError;
  bool _feedReady() {
    if (!_nativeFeed) return true;
    try {
      NativeLmoniLpgmFeed.requireAbi();
      nativeFeedError = null;
      return true;
    } on StateError catch (error) {
      nativeFeedError = error.message;
      debugPrint(nativeFeedError);
      return false;
    }
  }
  Object? _feedRule(String op, Map<String,Object?> fields) =>
      NativeLmoniLpgmFeed.command(op, fields);
  bool _httpAccepted(int status) => _nativeFeed
      ? (_feedRule('http', {'status':status}) as Map)['admitted'] as bool
      : status == 200;
  Duration _httpTimeout({required bool image}) {
    if (!_nativeFeed) return image ? _imageTimeout : _metadataTimeout;
    final raw = _feedRule('http',const {}) as Map;
    return Duration(seconds:raw[image ? 'imageSeconds' : 'metadataSeconds'] as int);
  }
  String _formatLiveStamp(DateTime time) {
    if (!_nativeFeed) return _formatStamp(time);
    return _feedRule('format', {'civil':[
      time.year,time.month,time.day,time.hour,time.minute,time.second,
    ]}) as String;
  }

  static const double _isolatedHighSva = 5.0;
  static const double _supportingRiseMinSva = 0.1;
  static const double _supportingRiseMultiplier = 2.0;

  bool _running = false;
  bool get isRunning => _running;

  Timer? _timer;
  int _runGeneration = 0;
  int? _tickingGeneration;
  String? _lastStamp;
  DateTime? _liveFrameAnchorJst;
  final Stopwatch _liveFrameAnchorClock = Stopwatch();
  final Stopwatch _metadataRefreshClock = Stopwatch();
  LpgmSnapshot? _latestSnapshot;
  LpgmInputFrame? _latestInputFrame;
  List<_LpgmPoint> _points = const [];
  Map<String, _LpgmPoint> _pointByCode = const {};
  Map<String, double> _previousSvaByCode = {};
  Map<String, double> _currentSvaByCode = {};
  final Set<String> _confirmedSupportingRiseCodes = {};
  // Construct the dart:io client only when native monitoring actually starts.
  // Flutter Web can instantiate the map without opening this native service.
  late final HttpClient _client = HttpClient()
    ..badCertificateCallback = ((X509Certificate cert, String host, int port) =>
        true)
    ..connectionTimeout = const Duration(seconds: 8)
    ..maxConnectionsPerHost = 2;

  /// 多项式拟合系数（Approach G: 分段 H→pos + 正向最小距离红色区）
  /// 从 LPGM 色标图片采样后用最小二乘法拟合

  /// 非红色区 Seg1（H_norm > 65°）：H_norm/360 → position，deg=8
  static const _seg1HCoeffs = [
    -13.756892493387474,
    328.958029890138221,
    -3190.918598515499980,
    16806.689547560992651,
    -52826.731377120268007,
    101797.755763668290456,
    -117842.866795022258884,
    75168.634575526608387,
    -20285.598918820709514,
  ];

  /// 非红色区 Seg2（10° < H_norm ≤ 65°）：H_norm/360 → position，deg=8
  static const _seg2HCoeffs = [
    -0.810940738606774,
    175.473819552740480,
    -7693.684764532855297,
    178704.675070021330612,
    -2459875.003526113461703,
    20664799.061271760612726,
    -103876591.255096301436424,
    286634236.782177150249481,
    -333609828.117548406124115,
  ];

  /// 红色区正向 pos→H（pos 0.80~1.00），deg=7
  static const _fwdRedHCoeffs = [
    -317.606418568731158,
    1529.274225936303537,
    -2546.891986670196729,
    1120.213918891942285,
    1467.996471615477503,
    -1919.134431419236307,
    735.142609758312915,
    -68.988896493292302,
  ];

  /// 红色区正向 pos→V（pos 0.80~1.00），deg=6
  static const _fwdRedVCoeffs = [
    7624.402922573011892,
    -35905.804882620301214,
    58259.456480197964993,
    -25087.462649548655463,
    -29685.464062582039332,
    35384.701423115729995,
    -10589.307931537665354,
  ];

  final _snapshotController = StreamController<LpgmSnapshot>.broadcast();
  final _frameController = StreamController<LpgmInputFrame>.broadcast();
  Duration _interval = const Duration(seconds: 1);
  Stream<LpgmSnapshot> get snapshotStream => _snapshotController.stream;
  Stream<LpgmInputFrame> get inputFrameStream => _frameController.stream;
  LpgmSnapshot? get latestSnapshot => _latestSnapshot;
  LpgmInputFrame? get latestInputFrame => _latestInputFrame;

  Future<void> start({Duration interval = const Duration(seconds: 1)}) async {
    if ((_running && _interval == interval) || !_feedReady()) return;
    if (_running) {
      stop();
    }
    _interval = interval;
    _running = true;
    _runGeneration++;
    _resetLiveFrameAnchor();
    if (kIsWeb) _buildPoints();
    _timer = Timer.periodic(_interval, (_) => _tick());
    unawaited(_tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _running = false;
    _runGeneration++;
    _tickingGeneration = null;
    _lastStamp = null;
    _resetLiveFrameAnchor();
    _previousSvaByCode.clear();
    _currentSvaByCode.clear();
    _confirmedSupportingRiseCodes.clear();
    if (!kIsWeb) unawaited(NiedBackgroundWorker.instance.resetLpgm());
  }

  void dispose() {
    stop();
    _snapshotController.close();
    _frameController.close();
  }

  Future<void> refreshDebugFrame() async {
    if (!_frameController.hasListener || !_feedReady()) return;
    try {
      final stamp = await _fetchLatestStamp();
      if (stamp == null) return;
      final time = _parseStamp(stamp);
      if (time == null) return;
      final frame = await _fetchGif(_buildRtImageUrl(stamp));
      if (frame == null) return;
      _latestInputFrame = LpgmInputFrame(
        dataTime: time,
        imageBytes: frame.gifBytes,
      );
      _frameController.add(_latestInputFrame!);
    } catch (_) {
      // Debug-only frame refresh failure should not affect monitoring.
    }
  }

  final _receipts = Expando<DateTime>();
  DateTime? receiptFor(LpgmSnapshot snapshot) => _receipts[snapshot];

  Future<void> _tick() async {
    if (!_running) return;
    final generation = _runGeneration;
    if (_tickingGeneration == generation) return;
    _tickingGeneration = generation;
    try {
      final stamp = await _stampForTick(generation);
      if (!_isCurrentRun(generation)) return;
      if (stamp == null || (_nativeFeed
          ? _feedRule('sameStamp',{'first':stamp,'second':_lastStamp}) as bool
          : stamp == _lastStamp)) return;
      final time = _parseStamp(stamp);
      if (time == null) return;
      final frame = await _fetchGif(_buildRtImageUrl(stamp));
      if (!_isCurrentRun(generation)) return;
      if (frame == null) return;
      final receivedAt = DateTime.now().toUtc();
      _lastStamp = stamp;
      if (_frameController.hasListener) {
        _latestInputFrame = LpgmInputFrame(
          dataTime: time,
          imageBytes: frame.gifBytes,
        );
        _frameController.add(_latestInputFrame!);
      } else {
        _latestInputFrame = null;
      }
      if (kIsWeb) {
        _parseFrame(frame.packedRgb, time);
      } else {
        final snapshot = await NiedBackgroundWorker.instance.processLpgmFrame(
          imageBytes: frame.gifBytes,
          dataTime: time,
        );
        if (!_isCurrentRun(generation)) return;
        if (snapshot != null) {
          _receipts[snapshot] = receivedAt;
          _snapshotController.add(_latestSnapshot = snapshot);
        }
      }
    } catch (_) {
      // keep silent for now; caller can observe stream gaps.
    } finally {
      if (_tickingGeneration == generation) {
        _tickingGeneration = null;
      }
    }
  }

  Future<String?> _stampForTick(int generation) async {
    final anchor = _liveFrameAnchorJst;
    final refreshDue = _nativeFeed
        ? _feedRule('refresh', {
            'hasAnchor':anchor != null,
            'clockRunning':_metadataRefreshClock.isRunning,
            'elapsed':anchor==null || !_metadataRefreshClock.isRunning
                ? null : _metadataRefreshClock.elapsed.inMicroseconds,
          }) as bool
        : anchor == null ||
            !_metadataRefreshClock.isRunning ||
            _metadataRefreshClock.elapsed >= _metadataRefreshInterval;
    if (refreshDue) {
      _metadataRefreshClock
        ..reset()
        ..start();
      if (anchor == null) {
        await _refreshLiveFrameAnchor(generation);
      } else {
        // Keep the one-second image clock moving while periodic time sync is
        // in flight, matching the official Lmoni viewer.
        unawaited(_refreshLiveFrameAnchor(generation));
      }
    }

    final current = _projectLiveFrameTime();
    return current == null ? null : _formatLiveStamp(current);
  }

  Future<void> _refreshLiveFrameAnchor(int generation) async {
    final stamp = await _fetchLatestStamp();
    if (!_isCurrentRun(generation) || stamp == null) return;
    final latest = _parseStamp(stamp);
    if (latest == null) return;
    final current = _liveFrameAnchorJst;
    if (_nativeFeed
        ? !(_feedRule('newAnchor', {
            'old':current?.microsecondsSinceEpoch,
            'incoming':latest.microsecondsSinceEpoch,
          }) as bool)
        : current != null && !latest.isAfter(current)) return;
    _liveFrameAnchorJst = latest;
    _liveFrameAnchorClock
      ..reset()
      ..start();
  }

  DateTime? _projectLiveFrameTime() {
    final anchor = _liveFrameAnchorJst;
    if (anchor == null) return null;
    return anchor.add(
      Duration(seconds: _nativeFeed
          ? _feedRule('project', {'elapsed':_liveFrameAnchorClock.elapsed.inMicroseconds}) as int
          : _liveFrameAnchorClock.elapsed.inSeconds),
    );
  }

  void _resetLiveFrameAnchor() {
    _liveFrameAnchorJst = null;
    _liveFrameAnchorClock
      ..stop()
      ..reset();
    _metadataRefreshClock
      ..stop()
      ..reset();
  }

  bool _isCurrentRun(int generation) => _nativeFeed
      ? _feedRule('generation', {
          'running':_running,'old':_runGeneration,'incoming':generation,
        }) as bool
      : _running && _runGeneration == generation;

  Future<String?> _fetchLatestStamp() async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final url = _nativeFeed
        ? _feedRule('metadataUrl',{'millis':nowMs}) as String
        : '$_latestUrl?_=$nowMs';
    final text = await _fetchText(url);
    if (text == null) return null;
    if (_nativeFeed) return _feedRule('metadata',{'body':text}) as String?;
    String latest;
    try {
      final decoded = decodeApiJson(text);
      if (decoded is! Map<String, dynamic>) return null;
      final value = decoded['latest_time'];
      if (value is! String) return null;
      latest = value.trim();
    } catch (_) {
      return null;
    }
    return latest.replaceAll('/', '').replaceAll(' ', '').replaceAll(':', '');
  }

  void _parseFrame(List<int> packedRgb, DateTime dataTime) {
    if (_points.isEmpty) return;

    final readings = <LpgmStationReading>[];
    _currentSvaByCode.clear();

    for (final p in _points) {
      if (_isBlockedStation(p.code)) continue;
      final sva = _sampleSvaAt(packedRgb, p.x, p.y);
      if (sva == null || sva <= 0) continue;
      _currentSvaByCode[p.code] = sva;
      final lpClass = lpgmClassFromSva(sva);
      readings.add(
        LpgmStationReading(
          code: p.code,
          name: p.name,
          coordinate: p.coordinate,
          sva: sva,
          lpgmClass: lpClass,
        ),
      );
    }

    if (readings.isEmpty) {
      _confirmedSupportingRiseCodes.clear();
      _commitCurrentSvaFrame();
      return;
    }
    readings.sort((a, b) => b.sva.compareTo(a.sva));

    final isolatedHigh = readings.first;
    _updateSupportingRiseConfirmation(isolatedHigh, readings);
    if (_shouldSuppressIsolatedHigh(
      candidate: isolatedHigh,
      readings: readings,
      previousSvaByCode: _previousSvaByCode,
      confirmedSupportingRiseCodes: _confirmedSupportingRiseCodes,
    )) {
      readings.removeAt(0);
    }
    _commitCurrentSvaFrame();
    if (readings.isEmpty) return;

    final maxReading = readings.first;
    final maxSva = maxReading.sva;
    final maxClass = lpgmClassFromSva(maxSva);
    final top = readings.take(5).toList(growable: false);
    final maxPoint = _pointByCode[maxReading.code];
    final maxRawRgb = maxPoint == null
        ? null
        : packedRgb[maxPoint.y * _imgW + maxPoint.x];
    _snapshotController.add(
      _latestSnapshot = LpgmSnapshot(
        dataTime: dataTime,
        maxSva: maxSva,
        maxClass: maxClass,
        topStations: top,
        maxRawRgb: maxRawRgb,
      ),
    );
  }

  void _commitCurrentSvaFrame() {
    final recyclable = _previousSvaByCode;
    _previousSvaByCode = _currentSvaByCode;
    _currentSvaByCode = recyclable..clear();
  }

  void _updateSupportingRiseConfirmation(
    LpgmStationReading candidate,
    List<LpgmStationReading> readings,
  ) {
    if (candidate.sva < _isolatedHighSva) {
      _confirmedSupportingRiseCodes.clear();
      return;
    }

    _confirmedSupportingRiseCodes.removeWhere((code) {
      if (code == candidate.code) return true;
      final current = _currentSvaByCode[code];
      return current == null || current < _supportingRiseMinSva;
    });
    for (final reading in readings) {
      if (reading.code == candidate.code) continue;
      final previous = _previousSvaByCode[reading.code];
      if (_isMeaningfulSupportingRise(reading.sva, previous)) {
        _confirmedSupportingRiseCodes.add(reading.code);
      }
    }
  }

  double? _sampleSvaAt(List<int> packedRgb, int x, int y) {
    if (x < 0 || x >= _imgW || y < 0 || y >= _imgH) return null;
    final rgb = packedRgb[y * _imgW + x];
    return _rgbToSva((rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF);
  }

  static bool _shouldSuppressIsolatedHigh({
    required LpgmStationReading candidate,
    required List<LpgmStationReading> readings,
    required Map<String, double> previousSvaByCode,
    Set<String> confirmedSupportingRiseCodes = const {},
  }) {
    if (candidate.sva < _isolatedHighSva) return false;

    for (final reading in readings) {
      if (reading.code == candidate.code) continue;
      if (reading.sva >= _isolatedHighSva) return false;
      if (confirmedSupportingRiseCodes.contains(reading.code) &&
          reading.sva >= _supportingRiseMinSva) {
        return false;
      }

      final previous = previousSvaByCode[reading.code];
      if (_isMeaningfulSupportingRise(reading.sva, previous)) {
        return false;
      }
    }
    return true;
  }

  static bool _isMeaningfulSupportingRise(double current, double? previous) {
    return previous != null &&
        previous > 0 &&
        current >= _supportingRiseMinSva &&
        current >= previous * _supportingRiseMultiplier;
  }

  static bool _isBlockedStation(String code) {
    return blockedStationCodes.contains(code);
  }

  @visibleForTesting
  static bool isBlockedStationForTesting(String code) {
    return _isBlockedStation(code);
  }

  @visibleForTesting
  double? sampleCenterSvaForTesting(List<int> packedRgb, int x, int y) {
    return _sampleSvaAt(packedRgb, x, y);
  }

  @visibleForTesting
  static bool shouldSuppressIsolatedHighForTesting({
    required LpgmStationReading candidate,
    required List<LpgmStationReading> readings,
    required Map<String, double> previousSvaByCode,
    Set<String> confirmedSupportingRiseCodes = const {},
  }) {
    return _shouldSuppressIsolatedHigh(
      candidate: candidate,
      readings: readings,
      previousSvaByCode: previousSvaByCode,
      confirmedSupportingRiseCodes: confirmedSupportingRiseCodes,
    );
  }

  double? _rgbToSva(int r, int g, int b) {
    // 使用分段多项式拟合（Approach G）
    final hsv = _rgbToHsv(r, g, b);
    final s = hsv.$2;
    final v = hsv.$3;

    // 暗色区域（低饱和度+低亮度）→ 超量程或无数据
    if (s <= 0.15 && v <= 0.25) {
      // 灰色区域对应色标顶部（SVA 超量程）
      if (v > 0.05) return 1000.0;
      return null;
    }
    // 极低亮度 → 无数据
    if (v <= 0.05) return null;

    final hDeg = hsv.$1;
    // 归一化 H：将 H > 350° 映射到 H - 360°，使红色区域 H 在 0° 附近
    final hNorm = hDeg > 350 ? hDeg - 360 : hDeg;

    double calcPos;
    if (hNorm > 65) {
      // 非红色区 Seg1（H > 65°）：H→position 多项式
      calcPos = _polyEval(_seg1HCoeffs, hNorm / 360.0).clamp(0.0, 1.0);
    } else if (hNorm > 10) {
      // 非红色区 Seg2（10° < H ≤ 65°）：H→position 多项式
      calcPos = _polyEval(_seg2HCoeffs, hNorm / 360.0).clamp(0.0, 1.0);
    } else {
      // 红色区（H ≤ 10°）：正向 pos→H + pos→V 最小距离搜索
      calcPos = _positionFromHVRed(hNorm, v);
    }

    return _svaFromPosition(calcPos);
  }

  /// 红色区：用正向 pos→H + pos→V 多项式做最小距离搜索
  /// 在 position 空间 [0.80, 1.00] 中找到最接近输入 (hNorm, v) 的位置
  static double _positionFromHVRed(double hNorm, double v) {
    final targetH = hNorm / 360.0;
    final targetV = v;

    double distAt(double pos) {
      final predH = _polyEval(_fwdRedHCoeffs, pos);
      final predV = _polyEval(_fwdRedVCoeffs, pos);
      final dh = (predH - targetH) * 3.0; // H 权重 3x
      final dv = predV - targetV;
      return dh * dh + dv * dv;
    }

    // 网格搜索初始估计
    double bestPos = 0.80;
    double bestDist = double.infinity;
    const gridN = 40; // 精度足够，减少计算量
    for (int i = (gridN * 0.80).round(); i <= gridN; i++) {
      final p = i / gridN;
      final d = distAt(p);
      if (d < bestDist) {
        bestDist = d;
        bestPos = p;
      }
    }

    // 黄金分割搜索精化
    double lo = (bestPos - 0.05).clamp(0.80, 1.0);
    double hi = (bestPos + 0.05).clamp(0.80, 1.0);
    const phi = 0.618033988749895;
    double a = lo, b = hi;
    double c = b - phi * (b - a);
    double d = a + phi * (b - a);
    for (int iter = 0; iter < 30; iter++) {
      if (distAt(c) < distAt(d)) {
        b = d;
        d = c;
        c = b - phi * (b - a);
      } else {
        a = c;
        c = d;
        d = a + phi * (b - a);
      }
    }
    return ((a + b) / 2).clamp(0.80, 1.0);
  }

  /// 多项式求值：y = c[0] + c[1]*x + c[2]*x^2 + ...
  static double _polyEval(List<double> coeffs, double x) {
    double result = 0;
    for (int i = coeffs.length - 1; i >= 0; i--) {
      result = result * x + coeffs[i];
    }
    return result;
  }

  /// 从 position (0~1) 计算 SVA
  ///
  /// LPGM 色标使用 1-2-5 工程刻度，13个标定点等距排列，
  /// 但数值增长不是对数均匀的，所以不能用简单的 10^(6p-3) 公式。
  /// 在相邻标定点之间做对数线性插值。
  static double _svaFromPosition(double p) {
    final clamped = p.clamp(0.0, 1.0);
    final n = _svaScaleValues.length; // 13
    final idx = clamped * (n - 1);
    final i = idx.toInt();
    if (i >= n - 1) return _svaScaleValues.last;
    final t = idx - i;
    // 对数线性插值
    final logA = _log10SvaScale[i];
    final logB = _log10SvaScale[i + 1];
    final logSva = logA + (logB - logA) * t;
    return math.pow(10.0, logSva).toDouble();
  }

  (double, double, double) _rgbToHsv(int r, int g, int b) {
    final rn = r / 255.0;
    final gn = g / 255.0;
    final bn = b / 255.0;
    final cMax = math.max(rn, math.max(gn, bn));
    final cMin = math.min(rn, math.min(gn, bn));
    final delta = cMax - cMin;
    double h = 0.0;
    if (delta != 0) {
      if (cMax == rn) {
        h = 60 * (((gn - bn) / delta) % 6);
      } else if (cMax == gn) {
        h = 60 * (((bn - rn) / delta) + 2);
      } else {
        h = 60 * (((rn - gn) / delta) + 4);
      }
    }
    if (h < 0) h += 360;
    final s = cMax == 0 ? 0.0 : delta / cMax;
    return (h, s, cMax);
  }

  DateTime? _parseStamp(String stamp) {
    if (_nativeFeed) {
      final raw = _feedRule('stamp',{'stamp':stamp}) as List?;
      if (raw==null) return null;
      final c=raw.cast<int>();
      // Preserve the previous local-wall DateTime rollover and DST behavior.
      return DateTime(c[0],c[1],c[2],c[3],c[4],c[5]);
    }
    if (stamp.length != 14) return null;
    try {
      final y = int.parse(stamp.substring(0, 4));
      final m = int.parse(stamp.substring(4, 6));
      final d = int.parse(stamp.substring(6, 8));
      final hh = int.parse(stamp.substring(8, 10));
      final mm = int.parse(stamp.substring(10, 12));
      final ss = int.parse(stamp.substring(12, 14));
      return DateTime(y, m, d, hh, mm, ss);
    } catch (_) {
      return null;
    }
  }

  String _buildRtImageUrl(String stamp) {
    if (_nativeFeed) return _feedRule('imageUrl',{'stamp':stamp}) as String;
    final ymd = stamp.substring(0, 8);
    return 'https://www.lmoni.bosai.go.jp/monitor/data/data/map_img/RealTimeImg/abrspmx_s/$ymd/$stamp.abrspmx_s.gif';
  }

  static String rtImageUrlFromTime(DateTime dataTime) {
    final stamp = _formatStamp(dataTime);
    final ymd = stamp.substring(0, 8);
    return 'https://www.lmoni.bosai.go.jp/monitor/data/data/map_img/RealTimeImg/abrspmx_s/$ymd/$stamp.abrspmx_s.gif';
  }

  static String _formatStamp(DateTime dataTime) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${dataTime.year.toString().padLeft(4, '0')}'
        '${two(dataTime.month)}'
        '${two(dataTime.day)}'
        '${two(dataTime.hour)}'
        '${two(dataTime.minute)}'
        '${two(dataTime.second)}';
  }

  @visibleForTesting
  static String get latestMetadataUrlForTesting => _latestUrl;

  Future<String?> _fetchText(String url) async {
    if (kIsWeb) {
      try {
        final response = await http
            .get(sourceUri(Uri.parse(url)))
            .timeout(_httpTimeout(image:false));
        return _httpAccepted(response.statusCode)
            ? utf8.decode(response.bodyBytes)
            : null;
      } catch (_) {
        return null;
      }
    }
    HttpClientRequest? request;
    try {
      request = await _client.getUrl(Uri.parse(url)).timeout(_httpTimeout(image:false));
      request.headers.set('Referer', 'https://www.lmoni.bosai.go.jp/monitor/');
      request.headers.set('User-Agent', _ua);
      request.headers.set('Cache-Control', 'no-cache');
      request.headers.set('Pragma', 'no-cache');
      final res = await request.close().timeout(_httpTimeout(image:false));
      if (!_httpAccepted(res.statusCode)) {
        await readHttpResponseBytes(
          res,
          timeout: _httpTimeout(image:false),
          discard: true,
        );
        return null;
      }
      final bytes = await readHttpResponseBytes(res, timeout: _httpTimeout(image:false));
      return utf8.decode(bytes);
    } catch (_) {
      request?.abort();
      return null;
    }
  }

  Future<_LpgmDecodedFrame?> _fetchGif(String url) async {
    final decoded = await _fetchGifOrPng(url);
    if (decoded == null) return null;
    return _LpgmDecodedFrame(packedRgb: decoded.$1, gifBytes: decoded.$4);
  }

  Future<(List<int>, int, int, Uint8List)?> _fetchGifOrPng(String url) async {
    HttpClientRequest? request;
    try {
      final Uint8List bytes;
      if (kIsWeb) {
        final response = await http
            .get(sourceUri(Uri.parse(url)))
            .timeout(_httpTimeout(image:true));
        if (!_httpAccepted(response.statusCode)) return null;
        bytes = response.bodyBytes;
      } else {
        request = await _client.getUrl(Uri.parse(url)).timeout(_httpTimeout(image:true));
        request.headers.set(
          'Referer',
          'https://www.lmoni.bosai.go.jp/monitor/',
        );
        request.headers.set('User-Agent', _ua);
        request.headers.set('Cache-Control', 'no-cache');
        request.headers.set('Pragma', 'no-cache');
        final res = await request.close().timeout(_httpTimeout(image:true));
        if (!_httpAccepted(res.statusCode)) {
          await readHttpResponseBytes(
            res,
            timeout: _httpTimeout(image:true),
            discard: true,
          );
          return null;
        }
        bytes = await readHttpResponseBytes(res, timeout: _httpTimeout(image:true));
      }
      // Native monitoring passes the untouched image to the persistent data
      // owner. No Skia decode, full-image RGB loop or SVA calculation on UI.
      if (!kIsWeb) return (const <int>[], 0, 0, bytes);
      if (StationImageDecoder.cpuOnly) {
        final decoded = await StationImageDecoder.decodeCpu(bytes);
        if (decoded == null) return null;
        return (decoded.packedRgb, decoded.width, decoded.height, bytes);
      }
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final img = frame.image;
      final byteData = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (byteData == null) {
        img.dispose();
        codec.dispose();
        return null;
      }
      final rgba = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
      final out = Uint32List(img.width * img.height);
      for (int i = 0; i < out.length; i++) {
        final off = i * 4;
        final r = rgba[off];
        final g = rgba[off + 1];
        final b = rgba[off + 2];
        out[i] = (r << 16) | (g << 8) | b;
      }
      final w = img.width;
      final h = img.height;
      img.dispose();
      codec.dispose();
      return (out, w, h, bytes);
    } catch (_) {
      request?.abort();
      return null;
    }
  }

  void _buildPoints() {
    final db = NiedStationDb.stations;
    final out = <_LpgmPoint>[];
    for (final s in db) {
      final code = (s['code'] as String?) ?? '';
      if (code.isEmpty || _isBlockedStation(code)) continue;
      final pos = NiedScanPositions.positions[code];
      if (pos == null) continue;
      final lat = (s['lat'] as num).toDouble();
      final lng = (s['lng'] as num).toDouble();
      out.add(
        _LpgmPoint(
          code: code,
          name: (s['name'] as String?) ?? code,
          coordinate: LatLng(lat, lng),
          x: pos[0],
          y: pos[1],
        ),
      );
    }
    _points = out;
    _pointByCode = {for (final point in out) point.code: point};
  }

  static int lpgmClassFromSva(double sva) {
    if (sva >= 100.0) return 4;
    if (sva >= 50.0) return 3;
    if (sva >= 15.0) return 2;
    if (sva >= 5.0) return 1;
    return 0;
  }

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
}

/// LPGM 色标 SVA 值（从下到上，等距排列的 1-2-5 工程刻度）
const List<double> _svaScaleValues = [
  0.001,
  0.01,
  0.1,
  1.0,
  2.0,
  5.0,
  10.0,
  20.0,
  50.0,
  100.0,
  200.0,
  500.0,
  1000.0,
];

/// 预计算的 log10(SVA) 值，用于对数线性插值
const List<double> _log10SvaScale = [
  -3.0,
  -2.0,
  -1.0,
  0.0,
  0.30103,
  0.69897,
  1.0,
  1.30103,
  1.69897,
  2.0,
  2.30103,
  2.69897,
  3.0,
];

class _LpgmPoint {
  final String code;
  final String name;
  final LatLng coordinate;
  final int x;
  final int y;
  const _LpgmPoint({
    required this.code,
    required this.name,
    required this.coordinate,
    required this.x,
    required this.y,
  });
}

class _LpgmDecodedFrame {
  final List<int> packedRgb;
  final Uint8List gifBytes;
  const _LpgmDecodedFrame({required this.packedRgb, required this.gifBytes});
}

/// Runs only inside the existing image worker, including the stateful outlier
/// history. Raw image bytes and the established color formulas stay unchanged.
class LpgmFrameProcessor {
  LpgmFrameProcessor({bool useNative = true}) {
    _engine._buildPoints();
    if (useNative && NativeStationImageDecoder.supported) {
      _decoder = NativeStationImageDecoder([
        for (final point in _engine._points) ...[point.x, point.y],
      ]);
    }
  }
  final _engine = LpgmMonitorService._internal();
  NativeStationImageDecoder? _decoder;
  final _pixels = Uint32List(
    LpgmMonitorService._imgW * LpgmMonitorService._imgH,
  );

  LpgmSnapshot? process(Uint8List bytes, DateTime dataTime) {
    final decoder = _decoder;
    final List<int> pixels;
    if (decoder != null) {
      final frame = decoder.decode(bytes);
      if (frame.width != LpgmMonitorService._imgW ||
          frame.height != LpgmMonitorService._imgH) {
        throw const FormatException('Unexpected LPGM image dimensions');
      }
      for (var i = 0; i < _engine._points.length; i++) {
        final point = _engine._points[i];
        final rgba = frame.pixels[i];
        final alpha = (rgba >> 24) & 255;
        // Match the existing dart:ui rawRgba representation, including fully
        // transparent palette entries. These are decoder pixels, not readings.
        final r = (((rgba >> 16) & 255) * alpha + 127) ~/ 255;
        final g = (((rgba >> 8) & 255) * alpha + 127) ~/ 255;
        final b = ((rgba & 255) * alpha + 127) ~/ 255;
        _pixels[point.y * LpgmMonitorService._imgW + point.x] =
            (r << 16) | (g << 8) | b;
      }
      pixels = _pixels;
    } else {
      final decoded = decodeStationImageCpu(bytes);
      if (decoded == null) throw const FormatException('Invalid LPGM image');
      pixels = decoded.packedRgb;
    }
    final previous = _engine.latestSnapshot;
    _engine._parseFrame(pixels, dataTime);
    final current = _engine.latestSnapshot;
    return identical(previous, current) ? null : current;
  }

  void dispose() {
    _decoder?.dispose();
    _decoder = null;
    _engine.dispose();
  }
}
