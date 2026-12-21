import 'dart:async';
import 'api_json_decoder.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import '../../core/nied_replay_logger.dart';
import '../ntp_service.dart';
import '../../core/source_estimation/kotoho7_js_receiver_bridge.dart';
import 'lmoni_image_service.dart';
import 'jp_shindo_scale.dart';
import 'nied_gif_observation.dart';
import 'nied_background_worker.dart';
import 'http_response_bytes.dart';
import 'station_image_decoder.dart';
import 'ka_station_history.dart';
import 'native_station_summary.dart';
import 'nied_native_monitor_fixture.dart';
import 'native_nied_live_policy.dart';

typedef NiedMotionPeaks = (double?, double?, double?);
const NiedMotionPeaks noNiedMotion = (null, null, null);

NiedMotionPeaks niedMotionPeaks(List<NiedStation> stations) {
  if (stations.isEmpty) return noNiedMotion;
  if (NativeStationSummary.supported) {
    return NativeStationSummary.niedPeaks(stations.length, (rows) {
      var index = 0;
      for (final station in stations) {
        rows[index++] = station.pgaObservation?.pga ?? double.nan;
        rows[index++] = station.pgvObservation?.pgv ?? double.nan;
        rows[index++] = station.pgdObservation?.pgd ?? double.nan;
      }
    });
  }
  double? peak(double? previous, double? value) {
    if (value == null || !value.isFinite || value < 0) return previous;
    return previous == null || value > previous ? value : previous;
  }
  double? pga, pgv, pgd;
  for (final station in stations) {
    pga = peak(pga, station.pgaObservation?.pga);
    pgv = peak(pgv, station.pgvObservation?.pgv);
    pgd = peak(pgd, station.pgdObservation?.pgd);
  }
  return (pga, pgv, pgd);
}

class NiedReplayConfig {
  final bool enabled;
  final DateTime? startJst;
  final int stepSeconds;

  const NiedReplayConfig({
    required this.enabled,
    this.startJst,
    this.stepSeconds = 1,
  });

  const NiedReplayConfig.disabled()
    : enabled = false,
      startJst = null,
      stepSeconds = 1;
}

/// NIED 测站数据模型
class NiedStation {
  final int id;
  final String code;
  final String name;
  final LatLng coordinate;
  final String network;
  final String prefecture;

  /// KA level in the -1..20 domain used by detection, display, and estimation.
  int level;
  final Map<NiedGifLayer, NiedGifObservation> gifObservations;
  final Map<NiedGifLayer, Set<String>> gifLayerQualityFlags;
  NiedGifObservation? get gifObservation =>
      gifObservations[NiedGifLayer.realtimeShindo];
  bool get isRealtimeObservationMissing =>
      gifLayerQualityFlags[NiedGifLayer.realtimeShindo]?.isNotEmpty == true;
  NiedGifObservation? get pgaObservation =>
      gifObservations[NiedGifLayer.peakAcceleration];
  NiedGifObservation? get pgvObservation =>
      gifObservations[NiedGifLayer.peakVelocity];
  NiedGifObservation? get pgdObservation =>
      gifObservations[NiedGifLayer.peakDisplacement];
  double calibrationFactor;
  int thresholdCode;
  int ascend;
  int triggerStamp;
  double activity;
  bool isActive;
  int? abnormalUpdateCount;
  int? _detectState;
  String? _detectReason;
  int get detectState => _detectState ?? 0;
  set detectState(int value) => _detectState = value;
  String get detectReason => _detectReason ?? '';
  set detectReason(String value) => _detectReason = value;
  List<int> _recentLevel;
  List<int> get recentLevel => _recentLevel;
  set recentLevel(List<int> values) {
    final history = _recentLevel;
    if (history is KaStationHistory && !identical(history, values)) {
      history.replace(values);
    } else {
      _recentLevel = values;
    }
  }

  int expireSeconds;
  int defaultExpireSeconds;
  static const int kaExpireSeconds = 10;
  static const int maxExpireSeconds = 60;
  DateTime? lastUpdate;
  DateTime? lastDataTime;
  DateTime? lastReceivedAt;
  int pixelX;
  int pixelY;
  final bool scanReliable;
  final String? pixelClusterId;
  Timer? activeTimer;
  DateTime? _activeUntil;

  NiedStation({
    required this.id,
    required this.code,
    required this.name,
    required this.coordinate,
    required this.network,
    required this.prefecture,
    required this.expireSeconds,
    this.pixelX = 0,
    this.pixelY = 0,
    this.scanReliable = true,
    this.pixelClusterId,
    this.level = -1,
  }) : defaultExpireSeconds = expireSeconds,
       gifObservations = <NiedGifLayer, NiedGifObservation>{},
       gifLayerQualityFlags = <NiedGifLayer, Set<String>>{},
       calibrationFactor = 1.0,
       thresholdCode = 320,
       ascend = 0,
       triggerStamp = 0,
       activity = 0.0,
       isActive = false,
       abnormalUpdateCount = null,
       _detectState = 0,
       _detectReason = '',
       _recentLevel = [];

  /// Capture mutable observations without copying timers or allocating defaults
  /// that would immediately be replaced by the captured values.
  NiedStation.detachedSnapshot(NiedStation source)
    : id = source.id,
      code = source.code,
      name = source.name,
      coordinate = source.coordinate,
      network = source.network,
      prefecture = source.prefecture,
      expireSeconds = source.expireSeconds,
      defaultExpireSeconds = source.defaultExpireSeconds,
      pixelX = source.pixelX,
      pixelY = source.pixelY,
      scanReliable = source.scanReliable,
      pixelClusterId = source.pixelClusterId,
      level = source.level,
      calibrationFactor = source.calibrationFactor,
      thresholdCode = source.thresholdCode,
      ascend = source.ascend,
      triggerStamp = source.triggerStamp,
      activity = source.activity,
      isActive = source.isActive,
      abnormalUpdateCount = source.abnormalUpdateCount,
      _detectState = source.detectState,
      _detectReason = source.detectReason,
      _recentLevel = source.recentLevel is KaStationHistory
          ? (source.recentLevel as KaStationHistory).detachedCopy()
          : List.of(source.recentLevel),
      lastUpdate = source.lastUpdate,
      lastDataTime = source.lastDataTime,
      lastReceivedAt = source.lastReceivedAt,
      gifObservations = Map.of(source.gifObservations),
      gifLayerQualityFlags = {
        for (final entry in source.gifLayerQualityFlags.entries)
          entry.key: Set.of(entry.value),
      };

  double get continuousShindo => gifObservation?.shindo ?? 0.0;
  int get kaLevel => level;
  List<int> get recentKaLevel => recentLevel;

  set continuousShindo(double value) {
    if (!value.isFinite) return;
    final current =
        gifObservation ??
        const NiedGifObservation(layer: NiedGifLayer.realtimeShindo);
    if (identical(current.shindo, value)) return;
    gifObservations[NiedGifLayer.realtimeShindo] = current.copyWith(
      layer: NiedGifLayer.realtimeShindo,
      shindo: value,
    );
  }

  void updateGifObservation(NiedGifObservation? observation) {
    if (observation == null) return;
    gifObservations[observation.layer] = observation;
    gifLayerQualityFlags.remove(observation.layer);
  }

  void clearGifObservation(NiedGifLayer layer, {required String qualityFlag}) {
    gifObservations.remove(layer);
    gifLayerQualityFlags[layer] = {qualityFlag};
  }

  void update(int newLevel, {bool render = true}) {
    final history = _recentLevel;
    if (history is KaStationHistory && history.isNative) {
      applyKaHistoryResult(
        history.update(
          level: newLevel,
          expireSeconds: expireSeconds,
          baseTimeMilliseconds:
              lastDataTime?.millisecondsSinceEpoch ??
              lastUpdate?.millisecondsSinceEpoch ??
              0,
          isActive: isActive,
          abnormalUpdateCount: abnormalUpdateCount,
        ),
      );
      return;
    }
    final originLevel = newLevel.clamp(-1, 20).toInt();
    final effectiveLevel = _effectiveLevel(originLevel, recentLevel);

    level = effectiveLevel;

    // Push before detection, matching KA's unshift-before-calc order.
    recentLevel.insert(0, originLevel);
    if (recentLevel.length > maxExpireSeconds) {
      recentLevel = recentLevel.sublist(0, maxExpireSeconds);
    }

    var newAscend = 0;
    var newTriggerStamp = 0;
    if (_isAbnormalStation(recentKaLevel)) {
      abnormalUpdateCount = 0;
    } else if (abnormalUpdateCount != null) {
      final nextCount = abnormalUpdateCount! + 1;
      abnormalUpdateCount = nextCount >= 600 ? null : nextCount;
    } else {
      final ascendResult = _calcAscend(
        recentKaLevel,
        expireSeconds,
        currentLevel: kaLevel,
      );
      newAscend = ascendResult.$1;
      newTriggerStamp = ascendResult.$2;
    }
    ascend = newAscend;
    triggerStamp = newAscend > 0 ? newTriggerStamp : 0;
    activity = _calcActivity(kaLevel, ascend);
  }

  void applyKaHistoryResult(KaHistoryResult result) {
    level = result.level;
    ascend = result.ascend;
    triggerStamp = result.triggerStamp;
    activity = result.activity;
    abnormalUpdateCount = result.abnormalUpdateCount;
  }

  void updateFromContinuousShindo(
    double? newContinuousShindo, {
    bool render = true,
  }) {
    if (newContinuousShindo != null && newContinuousShindo.isFinite) {
      continuousShindo = newContinuousShindo;
    }
    final level = newContinuousShindo == null || !newContinuousShindo.isFinite
        ? -1
        : JpShindoScale.kanameishiLevelFromShindo(newContinuousShindo);
    update(level, render: render);
  }

  int _effectiveLevel(int originLevel, List<int> recentLevels) {
    if (originLevel != -1) return originLevel;
    final count = recentLevels.length < 4 ? recentLevels.length : 4;
    for (var index = 0; index < count; index++) {
      if (recentLevels[index] != -1) return recentLevels[index];
    }
    return -1;
  }

  /// Matches KA calcAscend: fills short -1 gaps, then scans backwards until
  /// the first level rebound to find the latest minimum.
  (int, int) _calcAscend(
    List<int> recentLevels,
    int expireSeconds, {
    required int currentLevel,
  }) {
    if (recentLevels.isEmpty) return (0, 0);

    // Fill short missing runs with the next valid value. Long or trailing
    // missing runs end the usable history, exactly as in KA.
    final firstMissing = recentLevels.indexOf(-1);
    final arr = firstMissing >= 0 ? List<int>.from(recentLevels) : recentLevels;
    var index = firstMissing >= 0 ? firstMissing : arr.length;
    while (index < arr.length) {
      if (arr[index] != -1) {
        index++;
        continue;
      }
      var missingCount = 1;
      var nextValidIndex = index + 1;
      while (nextValidIndex < arr.length && arr[nextValidIndex] == -1) {
        missingCount++;
        if (missingCount > expireSeconds) {
          arr.removeRange(index, arr.length);
          break;
        }
        nextValidIndex++;
      }
      if (index >= arr.length) break;
      if (nextValidIndex < arr.length) {
        arr[index] = arr[nextValidIndex];
        index++;
      } else {
        arr.removeRange(index, arr.length);
        break;
      }
    }
    if (arr.isEmpty) return (0, 0);

    var latestMinVal = arr[0];
    var latestMinIndex = 0;
    var identicalCount = 1;
    for (var i = 0; i < arr.length - 1; i++) {
      final current = arr[i];
      final next = arr[i + 1];
      if (next < current) {
        latestMinVal = next;
        latestMinIndex = i + 1;
        identicalCount = 1;
      } else if (next > current) {
        break;
      } else {
        identicalCount++;
        if (identicalCount > expireSeconds) {
          break;
        }
      }
    }

    final ascend = currentLevel - latestMinVal;
    final triggerStamp = ascend > 0 && recentLevels[latestMinIndex] != -1
        ? (lastDataTime?.millisecondsSinceEpoch ??
                  lastUpdate?.millisecondsSinceEpoch ??
                  0) -
              latestMinIndex * 1000
        : 0;
    return (ascend, triggerStamp);
  }

  /// Equivalent to reference isAbnormalStation: detects 3+ peaks with
  /// amplitude >= 3 in KA level history.
  bool _isAbnormalStation(List<int> recentLevels) {
    // Read valid levels in order without allocating a filtered history.
    // Phases match the reference's search, ascent, and descent loops.
    var phase = 0;
    var hasPrevious = false;
    var previous = 0;
    var leftBottom = 0;
    var top = 0;
    var rightBottom = 0;
    var peakCount = 0;
    for (var index = 0; index < recentLevels.length; index++) {
      final current = recentLevels[index];
      if (current == -1) continue;
      if (!hasPrevious) {
        previous = current;
        hasPrevious = true;
        continue;
      }
      if (phase == 1) {
        if (current >= previous) {
          top = current;
        } else {
          rightBottom = current;
          phase = 2;
        }
      } else if (current <= previous) {
        if (phase == 2) rightBottom = current;
      } else {
        if (phase == 2 && top - leftBottom >= 3 && top - rightBottom >= 3) {
          peakCount++;
          if (peakCount >= 3) return true;
        }
        leftBottom = previous;
        top = current;
        phase = 1;
      }
      previous = current;
    }
    if (phase == 2 && top - leftBottom >= 3 && top - rightBottom >= 3) {
      peakCount++;
    }
    return peakCount >= 3;
  }

  double _calcActivity(int level, int ascend) {
    double levelActivity;
    if (ascend > 0 || isActive) {
      if (level <= 5) {
        levelActivity = 0;
      } else if (level <= 7) {
        levelActivity = isActive ? 0.5 * (level - 5) : 0.25 * (level - 5);
      } else if (level <= 11) {
        levelActivity = 2.0 * (level - 7);
      } else {
        levelActivity = 6.0 * (level - 10);
      }
    } else {
      levelActivity = 0;
    }

    double ascendActivity;
    if (ascend <= 0) {
      ascendActivity = 0;
    } else if (ascend <= 1) {
      ascendActivity = isActive ? 0.5 : 0.25;
    } else if (ascend <= 6) {
      ascendActivity = 2.0 * (ascend - 2) + 1;
    } else {
      ascendActivity = 6.0 * (ascend - 5);
    }

    return levelActivity + ascendActivity;
  }

  void setActive([void Function()? onExpired]) {
    _holdActive(const Duration(milliseconds: 10500), onExpired);
  }

  /// Transfer only UI detection state when Android replaces a frame's objects.
  /// Keep the original deadline so incoming frames cannot extend a detection.
  void adoptDetectionHold(NiedStation previous, void Function() onExpired) {
    final deadline = previous._activeUntil;
    final wasHeld =
        previous.isActive && (previous.activeTimer?.isActive ?? false);
    previous.activeTimer?.cancel();
    if (!wasHeld || deadline == null) return;
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) return;
    detectState = previous.detectState;
    detectReason = previous.detectReason;
    _holdActive(remaining, onExpired);
  }

  void _holdActive(Duration remaining, void Function()? onExpired) {
    isActive = true;
    activeTimer?.cancel();
    _activeUntil = DateTime.now().add(remaining);
    // KA keeps an activated NIED station for 10.5 seconds so the hold spans
    // the boundary before the next one-second frame arrives.
    activeTimer = Timer(remaining, () {
      isActive = false;
      _activeUntil = null;
      onExpired?.call();
    });
  }

  void terminate() {
    activeTimer?.cancel();
  }
}

/// NIED 强震监测服务 (图片获取与解析版)
class NiedMonitorService extends ChangeNotifier {
  static final NiedMonitorService _instance = NiedMonitorService._internal();
  // A test fixture and the ordinary network monitor must never start together.
  static NiedMonitorService? _fixtureOwner;
  factory NiedMonitorService() => _instance;
  NiedMonitorService._internal()
    : _nativeFixture = null,
      _textFetcher = null,
      _bytesFetcher = null,
      _clockSynchronizer = null,
      _elapsedOverride = null;

  @visibleForTesting
  NiedMonitorService.forTest({
    required Future<String?> Function(String) fetchText,
    required Future<Uint8List?> Function(String) fetchBytes,
    required Future<void> Function() syncClock,
    required Duration Function() elapsed,
  }) : _nativeFixture = null,
       _textFetcher = fetchText,
       _bytesFetcher = fetchBytes,
       _clockSynchronizer = syncClock,
       _elapsedOverride = elapsed;

  /// No preference/environment switch enables this. Callers explicitly
  /// construct a Windows debug fixture. A separate optional Rust detector
  /// produces evidence; regular callbacks and recording remain disconnected.
  NiedMonitorService.forNativeFixture({
    required int loopbackPort,
    bool automatic = true,
    bool orderedPrepared = false,
    bool detection = false,
    bool detectionArchive = false,
    String? journalRoot,
    DateTime Function()? now,
    Duration Function()? elapsed,
  }) : _nativeFixture = NiedNativeMonitorFixture(
           port: loopbackPort,
           automatic: automatic,
           orderedPrepared: orderedPrepared,
           detection: detection,
           detectionArchive: detectionArchive,
           journalRoot: journalRoot,
           now: now,
           elapsed: elapsed,
         ),
       _textFetcher = null,
       _bytesFetcher = null,
       _clockSynchronizer = null,
       _elapsedOverride = null;

  final NiedNativeMonitorFixture? _nativeFixture;
  Future<void>? _nativeFixtureClose;

  Future<void> get nativeFixtureClosed => _nativeFixtureClose ?? Future.value();

  Stream<Map<String, dynamic>> get nativeFixtureFrames => _nativeFixture!.frames;
  Future<void> advanceNativeFixtureClock() async => _nativeFixture!.tickForTest();
  /// Configuration entry for the isolated pipeline, not an application setting.
  void configureNativeFixtureDetection(int sensitivity, bool solve) =>
      _nativeFixture!.configureDetection(sensitivity, solve);

  void configureNativeFixtureDetectionArchive(Map<String, int>? ticket) =>
      _nativeFixture!.configureDetectionArchive(ticket);

  void ackNativeFixturePublication(int epoch, int sequence) =>
      _nativeFixture!.ackPublication(epoch, sequence);

  static const String _lmoniBaseUrl = 'https://www.lmoni.bosai.go.jp/img_svr';
  static const String _kmoniBaseUrl = 'http://www.kmoni.bosai.go.jp';
  static const Duration _metadataTimeout = Duration(seconds: 3);
  static const Duration _metadataRefreshInterval = Duration(seconds: 15);
  static const Duration _liveStallTimeout = Duration(seconds: 3);
  static const Duration _recoveryRetryInterval = Duration(seconds: 3);
  static const Duration _clockSyncInterval = Duration(minutes: 5);
  static const Duration _clockSyncRecoveryCooldown = Duration(seconds: 30);
  static const Duration _maxOrderedCatchUp = Duration(seconds: 10);
  static const Duration _surfaceTimeout = Duration(seconds: 3);
  static const Duration _optionalLayerTimeout = Duration(milliseconds: 900);
  static const int _defaultRealtimeDelayMs = 0;
  static const int _maxRealtimeDelayMs = 5000;
  static const int _maxLiveCandidateAttemptsPerTick = 3;

  bool _isRunning = false;
  bool get isRunning => _isRunning;
  static const livePolicyUnavailableMessage =
      'NIED Rust live policy unavailable; update station core';
  String? get liveStartError => _liveStartError;
  String? _liveStartError;

  Timer? _timer;
  final Stopwatch _nativeWakeClock = Stopwatch();
  NativeNiedLiveRun? _nativeRun;
  int _runGeneration = 0;
  int? _tickingGeneration;
  int? _physicalLayerGeneration;
  final Future<String?> Function(String)? _textFetcher;
  final Future<Uint8List?> Function(String)? _bytesFetcher;
  final Future<void> Function()? _clockSynchronizer;
  final Duration Function()? _elapsedOverride;
  final Stopwatch _runClock = Stopwatch()..start();
  Duration get _elapsed => _elapsedOverride?.call() ?? _runClock.elapsed;
  Future<void>? _clockSyncTask;
  Duration? _lastClockSyncAt;
  Duration? _lastFrameProgressAt;
  String? _lastFetchedStampKey;
  DateTime? _lastFetchedFrameTime;
  DateTime? get _lastCommittedFrame {
    final owner = _nativeRun;
    return owner == null ? _lastFetchedFrameTime : owner.lastCommittedFrame;
  }
  DateTime? _liveFrameAnchorJst;
  Duration? _liveFrameAnchorAt;
  Duration? _metadataRefreshedAt;
  int _metadataRequestSequence = 0;
  bool _liveRecoveryPending = false;
  int _realtimeDelayMs = _defaultRealtimeDelayMs;
  String _baseUrl = _lmoniBaseUrl;
  String _sourceName = 'lmoni';
  NiedReplayConfig _replayConfig = const NiedReplayConfig.disabled();
  bool get _isReplayMode => _nativeRun?.replayEnabled ?? _replayConfig.enabled;
  DateTime? _replayCursorJst;
  bool _inferenceUsesPhysicalLayers = false;
  bool Function()? hostedPhysicalRequest;
  NiedMotionPeaks _motion = noNiedMotion;
  NiedMotionPeaks get motion => _motion;
  HttpClient? _client;

  /// 回放当前帧时间（供 UI 显示用）
  final ValueNotifier<DateTime?> replayFrameTime = ValueNotifier(null);
  final ValueNotifier<DateTime?> dataFrameTime = ValueNotifier(null);

  void start() {
    if (_isRunning) return;
    if (_fixtureOwner != null) {
      throw StateError('The isolated NIED fixture already owns ingress');
    }
    if (_nativeFixture case final fixture?) {
      if (_instance.isRunning) {
        throw StateError('Stop the ordinary NIED monitor before the fixture');
      }
      _fixtureOwner = this;
      _isRunning = true;
      try {
        fixture.start(_acceptNativeFixtureFrame);
        _configureNativeFixture(fixture);
      } catch (_) {
        stop();
        rethrow;
      }
      return;
    }
    _liveStartError = null;
    if (NativeNiedLivePolicy.required && !NativeNiedLivePolicy.supported) {
      _liveStartError = livePolicyUnavailableMessage;
      debugPrint(_liveStartError);
      return;
    }
    _isRunning = true;
    _lastFetchedStampKey = null;
    _lastFetchedFrameTime = null;
    if (NativeNiedLivePolicy.supported) {
      (_nativeRun ??= NativeNiedLiveRun())
        ..restart()
        ..resetClockCooldown();
    } else {
      _lastClockSyncAt = null;
      _runGeneration++;
    }
    _resetLiveFrameAnchor(resetDelay: true);
    _baseUrl = _baseUrlForSource(_sourceName);
    _client = kIsWeb ? null : _createHttpClient();
    unawaited(_tick());
    if (NativeNiedLivePolicy.supported) {
      _nativeWakeClock
        ..reset()
        ..start();
      _scheduleNativeWake();
    } else {
      _timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_tick()),
      );
    }
  }

  void _scheduleNativeWake() {
    _timer = Timer(NativeNiedLivePolicy.wait(_nativeWakeClock.elapsed), () {
      if (!_isRunning) return;
      _scheduleNativeWake();
      unawaited(_tick());
    });
  }

  void stop() {
    if (_nativeFixture case final fixture?) {
      _isRunning = false;
      _nativeFixtureClose = fixture.stop().whenComplete(() {
        if (identical(_fixtureOwner, this)) _fixtureOwner = null;
      });
      unawaited(_nativeFixtureClose);
      _inferenceUsesPhysicalLayers = false;
      _motion = noNiedMotion;
      dataFrameTime.value = null;
      return;
    }
    _isRunning = false;
    setPhysicalLayersEnabled(false);
    _motion = noNiedMotion;
    if (_nativeRun case final owner?) {
      owner.stop();
    } else {
      _runGeneration++;
    }
    _timer?.cancel();
    _timer = null;
    _nativeWakeClock.stop();
    _tickingGeneration = null;
    _physicalLayerGeneration = null;
    _client?.close(force: true);
    _client = null;
    if (_nativeRun == null) _liveRecoveryPending = false;
    dataFrameTime.value = null;
  }

  void configureEndpoint(String source) {
    final nextSource = source == 'kmoni' ? 'kmoni' : 'lmoni';
    final nextBaseUrl = _baseUrlForSource(nextSource);
    if (_sourceName == nextSource && _baseUrl == nextBaseUrl) return;

    _sourceName = nextSource;
    _baseUrl = nextBaseUrl;
    _lastFetchedStampKey = null;
    _lastFetchedFrameTime = null;
    dataFrameTime.value = null;
    _resetLiveFrameAnchor(resetDelay: true);
    _restartRunningRequests();
  }

  void configureReplay(NiedReplayConfig config) {
    _replayConfig = config;
    if (_nativeFixture == null && NativeNiedLivePolicy.supported) {
      (_nativeRun ??= NativeNiedLiveRun()).configureReplay(
        config.enabled, config.startJst, config.stepSeconds,
      );
    } else {
      _replayCursorJst = config.enabled ? config.startJst : null;
    }
    _lastFetchedStampKey = null;
    _lastFetchedFrameTime = null;
    dataFrameTime.value = null;
    _resetLiveFrameAnchor();
    _restartRunningRequests();
  }

  void setPhysicalLayersEnabled(bool enabled) {
    _inferenceUsesPhysicalLayers = enabled;
    _nativeFixture?.policy(enabled);
    if (_isReplayMode && !enabled) _motion = noNiedMotion;
  }

  void _configureNativeFixture(NiedNativeMonitorFixture fixture) {
    fixture.configure(
      _sourceName,
      _isReplayMode ? _replayConfig.startJst : null,
      _replayConfig.stepSeconds,
    );
    fixture.policy(_inferenceUsesPhysicalLayers);
  }

  void _acceptNativeFixtureFrame(Map<String, dynamic> frame) {
    if (!_isRunning) return;
    if (frame['niedDetectionOnly'] == true) return;
    final stamp = niedFixtureJst(frame['dataTimeMs']);
    final physical = frame['physical'] as Map?;
    final peaks = physical?['motionPeaks'] as Map?;
    _motion = (
      (peaks?['pga'] as num?)?.toDouble(),
      (peaks?['pgv'] as num?)?.toDouble(),
      (peaks?['pgd'] as num?)?.toDouble(),
    );
    if (_isReplayMode && stamp != null) replayFrameTime.value = stamp;
    dataFrameTime.value = stamp;
  }

  @override
  void dispose() {
    if (_nativeFixture case final fixture?) {
      stop();
      fixture.dispose();
    }
    super.dispose();
  }

  Future<void> _tick() async {
    if (!_isRunning) return;
    final owner = _nativeRun;
    final int generation;
    if (owner != null) {
      final token = owner.enterTick();
      if (token == null) return;
      generation = token;
    } else {
      generation = _runGeneration;
      if (_tickingGeneration == generation) return;
      _tickingGeneration = generation;
    }
    try {
      final stalled = owner?.stalled(_elapsed) ??
          (!_liveRecoveryPending &&
              _lastFrameProgressAt != null &&
              _elapsed - _lastFrameProgressAt! >= _liveStallTimeout);
      if (!_isReplayMode && stalled) {
        _beginLiveRecovery(generation);
      }
      final candidates = await _calculateCandidateTimes(generation);
      if (!_isCurrentRun(generation)) return;
      final nativeLive = !_isReplayMode && NativeNiedLivePolicy.supported;
      final (attemptCount, forwardCatchUp) = nativeLive
          ? NativeNiedLivePolicy.requestPlan(candidates)
          : _isReplayMode
          ? (candidates.length, false)
          : _legacyLiveRequestPlan(candidates);
      var attempted = false;
      var fetchedAny = false;
      List<Uint8List?>? prefetchedSurfaceBytes;
      if (forwardCatchUp) {
        attempted = attemptCount > 0;
        prefetchedSurfaceBytes = await Future.wait([
          for (var i = 0; i < attemptCount; i++)
            _fetchLayerSurfaceBytes(
              candidates[i],
              layer: NiedGifLayer.realtimeShindo,
              timeout: _surfaceTimeout,
              generation: generation,
            ),
        ]);
        if (!_isCurrentRun(generation)) return;
      }
      for (int i = 0; i < attemptCount; i++) {
        if (!_isCurrentRun(generation)) return;
        final stamp = candidates[i];
        String? stampKey;
        // A reconnect's metadata may trail an already accepted live frame.
        // Reprocessing it resets KA history as if a replay had moved back.
        if (owner != null) {
          if (!owner.acceptsFrame(generation, stamp, replay: _isReplayMode)) {
            continue;
          }
        } else {
          stampKey = _stampKey(stamp);
          if (stampKey == _lastFetchedStampKey) continue;
          final previousFrame = _lastFetchedFrameTime;
          if (!_isReplayMode &&
              previousFrame != null &&
              !stamp.isAfter(previousFrame)) {
            continue;
          }
        }

        attempted = true;
        final surfaceBytes = prefetchedSurfaceBytes == null
            ? await _fetchLayerSurfaceBytes(
                stamp,
                layer: NiedGifLayer.realtimeShindo,
                timeout: _surfaceTimeout,
                generation: generation,
              )
            : prefetchedSurfaceBytes[i];
        if (!_isCurrentRun(generation)) return;
        if (surfaceBytes == null) {
          if (_isReplayMode) {
            NiedReplayLogger.instance.logFetchParse(
              jstTime: stamp,
              gifUrl: _buildLayerUrl(stamp, borehole: false),
              success: false,
            );
            return;
          }
          if (forwardCatchUp) {
            continue;
          }
          continue;
        }
        _decayRealtimeDelayIfNeeded();

        final imageService = LmoniImageService();
        final frameReceivedAt = DateTime.now();
        final backgroundFrame = await NiedBackgroundWorker.instance
            .scanFrame(
              surfaceBytes: surfaceBytes,
              configs: imageService.backgroundScanConfigs,
              configSignature: imageService.backgroundScanConfigSignature,
            )
            .timeout(_optionalLayerTimeout, onTimeout: () => null);
        if (!_isCurrentRun(generation)) return;
        int surfaceWidth;
        int surfaceHeight;
        if (backgroundFrame != null) {
          imageService.processSampledFrame(
            backgroundFrame,
            surfaceGifBytes: surfaceBytes,
            dataTime: stamp,
            receivedAt: frameReceivedAt,
            publish: false,
          );
          surfaceWidth = backgroundFrame.width;
          surfaceHeight = backgroundFrame.height;
        } else {
          final surface = await _decodeBytes(surfaceBytes);
          if (surface == null) {
            continue;
          }
          imageService.processPixels(
            surface.packedRgb,
            rgbaPixels: surface.rgba,
            surfaceGifBytes: surfaceBytes,
            dataTime: stamp,
            receivedAt: frameReceivedAt,
            publish: false,
          );
          surfaceWidth = surface.width;
          surfaceHeight = surface.height;
        }
        final request = hostedPhysicalRequest;
        if (request != null) setPhysicalLayersEnabled(request());
        imageService.publishStations();
        fetchedAny = true;
        if (_isReplayMode) {
          await _waitForReplaySourceBridgeBackpressure();
        }
        // Live peaks follow the station feed. Replay retains its event-only requests.
        final requestPhysical = owner != null
            ? NativeNiedLivePolicy.requestPhysical(
                replay: _isReplayMode,
                enabled: _inferenceUsesPhysicalLayers,
                forward: forwardCatchUp,
                lastAttempt: i == attemptCount - 1,
              )
            : (!_isReplayMode || _inferenceUsesPhysicalLayers) &&
                (!forwardCatchUp || i == attemptCount - 1);
        if (requestPhysical) {
          unawaited(
            _processPhysicalLayers(
              stamp: stamp,
              receivedAt: frameReceivedAt,
              imageService: imageService,
              generation: generation,
            ),
          );
        }
        if (_isReplayMode) {
          replayFrameTime.value = stamp;
        }
        NiedReplayLogger.instance.recordGifBytes(
          jstTime: stamp,
          gifUrl: _buildLayerUrl(stamp, borehole: false),
          bytes: surfaceBytes,
          layerKey: NiedGifLayer.realtimeShindo.imageKey(borehole: false),
        );
        NiedReplayLogger.instance.logFetchParse(
          jstTime: stamp,
          gifUrl: _buildLayerUrl(stamp, borehole: false),
          success: true,
          surfaceW: surfaceWidth,
          surfaceH: surfaceHeight,
        );

        if (owner != null) {
          if (!owner.commitFrame(generation, stamp, _elapsed)) return;
        } else {
          _lastFetchedStampKey = stampKey;
          _lastFetchedFrameTime = stamp;
          _liveRecoveryPending = false;
          _lastFrameProgressAt = _elapsed;
        }
        dataFrameTime.value = stamp;
        if (!forwardCatchUp) return;
        // Broadcast streams are asynchronous and station objects are reused.
        // Let the detection/HYP listener consume this exact frame before the
        // next catch-up frame mutates the same station instances.
        await Future<void>.delayed(Duration.zero);
      }
      if (nativeLive) {
        final result = NativeNiedLivePolicy.afterRequests(
          attempted,
          fetchedAny,
          _lastCommittedFrame != null,
        );
        if (result != 0) _increaseRealtimeDelay();
        if (result == 2) _beginLiveRecovery(generation);
      } else if (attempted && !fetchedAny) {
        _increaseRealtimeDelay();
        if (_shouldRequireUpstreamResync(
          replayEnabled: _isReplayMode,
          attempted: attempted,
          fetchedAny: fetchedAny,
          previousFrameTime: _lastCommittedFrame,
        )) {
          _beginLiveRecovery(generation);
        }
      }
    } finally {
      if (owner != null) {
        owner.leaveTick(generation);
      } else if (_tickingGeneration == generation) {
        _tickingGeneration = null;
      }
    }
  }

  @visibleForTesting
  (int, bool) get liveHealthForTest => (
    _nativeRun?.realtimeDelayMs ?? _realtimeDelayMs,
    _nativeRun?.recovering ?? _liveRecoveryPending,
  );

  static const _motionLayers = [
    NiedGifLayer.peakAcceleration,
    NiedGifLayer.peakVelocity,
    NiedGifLayer.peakDisplacement,
  ];

  Future<void> _processPhysicalLayers({
    required DateTime stamp,
    required DateTime receivedAt,
    required LmoniImageService imageService,
    required int generation,
  }) async {
    final owner = _nativeRun;
    if (owner != null) {
      if (!owner.acquirePhysical(generation)) return;
    } else {
      if (!_isCurrentRun(generation) || _physicalLayerGeneration == generation) {
        return;
      }
      _physicalLayerGeneration = generation;
    }
    try {
      final forInference = _inferenceUsesPhysicalLayers;
      final bytes = await Future.wait([
        for (final layer in _motionLayers)
          _fetchLayerSurfaceBytes(
            stamp,
            layer: layer,
            timeout: _surfaceTimeout,
            generation: generation,
          ),
      ]);
      if (!_isCurrentRun(generation)) return;
      final scans = <NiedFrameScanResult?>[];
      for (final surface in bytes) {
        NiedFrameScanResult? scan;
        if (surface != null) {
          if (NativeStationSummary.supported) {
            scan = await NiedBackgroundWorker.instance.scanFrame(
              surfaceBytes: surface,
              configs: imageService.backgroundScanConfigs,
              configSignature: imageService.backgroundScanConfigSignature,
              physicalValues: true,
            );
          } else {
            final decoded = await _decodeBytes(surface);
            if (decoded != null) {
              scan = imageService.samplePhysicalPixels(decoded.packedRgb);
            }
          }
        }
        if (!_isCurrentRun(generation)) return;
        scans.add(scan);
      }
      // The next station frame carries the completed peaks. A slow response
      // must neither rewind stations nor run the detector a second time.
      final int effect;
      if (owner != null) {
        effect = NativeNiedLivePolicy.physicalEffect(
          replay: _isReplayMode,
          initiallyEnabled: forInference,
          stillEnabled: _inferenceUsesPhysicalLayers,
          requested: stamp,
          visible: imageService.lastFrameTime,
        );
      } else if (_isReplayMode && !_inferenceUsesPhysicalLayers) {
        effect = 0;
      } else {
        effect = forInference &&
                _inferenceUsesPhysicalLayers &&
                imageService.lastFrameTime == stamp
            ? 3
            : 1;
      }
      if ((effect & 1) == 0) return;
      _motion = imageService.motionPeaksFromScans(scans);
      if ((effect & 2) == 0) return;
      for (var i = 0; i < _motionLayers.length; i++) {
        imageService.processPhysicalLayerSamples(
          layer: _motionLayers[i],
          dataTime: stamp,
          receivedAt: receivedAt,
          sampled: scans[i],
        );
      }
      imageService.publishStations();
    } finally {
      if (owner != null) {
        owner.releasePhysical(generation);
      } else if (_physicalLayerGeneration == generation) {
        _physicalLayerGeneration = null;
      }
    }
  }

  Future<void> _requestClockSync(int generation, {bool force = false}) {
    final owner = _nativeRun;
    final int clockToken;
    if (owner != null) {
      clockToken = owner.requestClock(generation, _elapsed, force: force);
      if (clockToken < 0) return _clockSyncTask ?? Future<void>.value();
      if (clockToken == 0) return Future<void>.value();
    } else {
      if (!_isCurrentRun(generation)) return Future<void>.value();
      final pending = _clockSyncTask;
      if (pending != null) return pending;
      final interval = force ? _clockSyncRecoveryCooldown : _clockSyncInterval;
      final previous = _lastClockSyncAt;
      if (previous != null && _elapsed - previous < interval) {
        return Future<void>.value();
      }
      _lastClockSyncAt = _elapsed;
      clockToken = 0;
    }
    final Future<void> task =
        Future<void>.sync(
          _clockSynchronizer ?? NtpService().syncTime,
        ).catchError((Object error) {
          debugPrint('NIED clock synchronization failed: $error');
        });
    _clockSyncTask = task;
    unawaited(
      task.whenComplete(() {
        if (owner != null) owner.completeClock(clockToken);
        if (identical(_clockSyncTask, task)) _clockSyncTask = null;
      }),
    );
    return task;
  }

  @visibleForTesting
  Future<void> tickForTest() async {
    if (_nativeFixture case final fixture?) {
      fixture.tickForTest();
      return;
    }
    await _tick();
  }

  Future<Uint8List?> _fetchBytes(
    String url, {
    required Duration timeout,
    required int generation,
  }) async {
    if (!_isCurrentRun(generation)) return null;
    if (_bytesFetcher != null) {
      final bytes = await _bytesFetcher(url);
      return _isCurrentRun(generation) ? bytes : null;
    }
    if (kIsWeb) {
      try {
        final response = await http.get(Uri.parse(url)).timeout(timeout);
        if (!_isCurrentRun(generation) || response.statusCode != 200) {
          return null;
        }
        return response.bodyBytes;
      } catch (_) {
        return null;
      }
    }
    final client = _client;
    if (client == null) return null;
    HttpClientRequest? request;
    try {
      request = await client.getUrl(Uri.parse(url)).timeout(timeout);
      if (!_isCurrentRun(generation) || !identical(client, _client)) {
        request.abort();
        return null;
      }
      request.headers.set('Referer', _headers['Referer']!);
      request.headers.set('User-Agent', _headers['User-Agent']!);
      request.headers.set('Cache-Control', 'no-cache');
      request.headers.set('Pragma', 'no-cache');
      final httpResponse = await request.close().timeout(timeout);
      if (!_isCurrentRun(generation) || !identical(client, _client)) {
        await readHttpResponseBytes(
          httpResponse,
          timeout: timeout,
          discard: true,
        );
        return null;
      }
      if (httpResponse.statusCode != 200) {
        await readHttpResponseBytes(
          httpResponse,
          timeout: timeout,
          discard: true,
        );
        return null;
      }
      return await readHttpResponseBytes(httpResponse, timeout: timeout);
    } catch (e) {
      request?.abort();
      return null;
    }
  }

  Future<Uint8List?> _fetchLayerSurfaceBytes(
    DateTime stamp, {
    required NiedGifLayer layer,
    required Duration timeout,
    required int generation,
  }) {
    return _fetchBytes(
      _buildLayerUrl(stamp, layer: layer, borehole: false),
      timeout: timeout,
      generation: generation,
    );
  }

  Future<_DecodedGifFrame?> _decodeBytes(Uint8List bytes) async {
    try {
      if (StationImageDecoder.cpuOnly) {
        final decoded = await StationImageDecoder.decodeCpu(bytes);
        if (decoded == null) return null;
        return _DecodedGifFrame(
          packedRgb: decoded.packedRgb,
          rgba: decoded.rgba,
          gifBytes: bytes,
          width: decoded.width,
          height: decoded.height,
        );
      }
      final ui.Codec codec = await ui.instantiateImageCodec(bytes);
      final ui.FrameInfo frame = await codec.getNextFrame();
      final ui.Image image = frame.image;

      final ByteData? byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null) {
        image.dispose();
        codec.dispose();
        return null;
      }

      final packedRgb = _convertToPackedRgb(
        byteData,
        image.width,
        image.height,
      );
      final width = image.width;
      final height = image.height;
      image.dispose();
      codec.dispose();
      return _DecodedGifFrame(
        packedRgb: packedRgb,
        rgba: byteData.buffer.asUint8List(
          byteData.offsetInBytes,
          byteData.lengthInBytes,
        ),
        gifBytes: bytes,
        width: width,
        height: height,
      );
    } catch (e) {
      return null;
    }
  }

  Future<List<DateTime>> _calculateCandidateTimes(int generation) async {
    if (_nativeRun case final owner?) {
      if (owner.nextReplay(generation) case final replayTime?) return [replayTime];
    } else if (_isReplayMode && _replayConfig.startJst != null) {
      final replayTime = _replayCursorJst ?? _replayConfig.startJst!;
      _replayCursorJst = replayTime.add(
        Duration(seconds: _replayConfig.stepSeconds.clamp(1, 60)),
      );
      return [replayTime];
    }

    final recovering = _nativeRun?.recovering ?? _liveRecoveryPending;
    final clockSync = _requestClockSync(generation, force: recovering);
    unawaited(clockSync);
    final latest = await _latestFrameTimeForTick(generation);
    if (recovering) {
      if (latest == null) return const [];
      return _buildRecoveryCandidateTimes(latest);
    }
    if (latest != null) {
      return _buildLiveCandidateTimes(
        latestTime: latest,
        projectedTime: _projectLiveFrameTime(),
        previousFrameTime: _lastCommittedFrame,
      );
    }

    final owner = _nativeRun;
    final anchor = owner != null ? owner.anchor : _liveFrameAnchorJst;
    if (anchor == null) {
      await clockSync.timeout(_metadataTimeout, onTimeout: () {});
      if (!_isCurrentRun(generation)) return const [];
      // Lmoni metadata is authoritative once reachable. Before the first
      // latest_time arrives, keep trying the real-time GIF path from the
      // locally corrected clock so a metadata outage cannot suppress all GIF
      // requests indefinitely.
      return _buildLocalFallbackCandidateTimes(
        correctedNow: NtpService().now,
        realtimeDelayMs: _nativeRun?.realtimeDelayMs ?? _realtimeDelayMs,
        previousFrameTime: _lastCommittedFrame,
      );
    }
    return _buildLiveCandidateTimes(
      latestTime: anchor,
      projectedTime: _projectLiveFrameTime(),
      previousFrameTime: _lastCommittedFrame,
    );
  }

  Future<DateTime?> _latestFrameTimeForTick(int generation) async {
    if (_nativeRun case final owner?) {
      final anchor = owner.anchor;
      switch (owner.selectMetadata(_elapsed)) {
        case 0:
          return owner.recovering ? null : anchor;
        case 1:
          await _refreshLiveFrameAnchor(generation);
          return owner.anchor;
        case 2:
          unawaited(_refreshLiveFrameAnchor(generation, force: true));
          return anchor;
        case 3:
          final latest = await _refreshLiveFrameAnchor(generation, force: true);
          if (latest != null) owner.resetDelay();
          return latest;
        default:
          return null;
      }
    }
    if (_liveRecoveryPending) {
      final previous = _metadataRefreshedAt;
      if (previous != null && _elapsed - previous < _recoveryRetryInterval) {
        return null;
      }
      _metadataRefreshedAt = _elapsed;
      final latest = await _refreshLiveFrameAnchor(generation, force: true);
      if (latest == null) return null;
      _realtimeDelayMs = _defaultRealtimeDelayMs;
      return latest;
    }

    final anchor = _liveFrameAnchorJst;
    final refreshDue =
        anchor == null ||
        _metadataRefreshedAt == null ||
        _elapsed - _metadataRefreshedAt! >= _metadataRefreshInterval;
    if (!refreshDue) return anchor;

    _metadataRefreshedAt = _elapsed;
    if (anchor == null) {
      await _refreshLiveFrameAnchor(generation);
      return _liveFrameAnchorJst;
    }

    // The official viewers keep the one-second image clock running while
    // their periodic server-time refresh is in flight. Do the same so a slow
    // metadata response cannot pause GIF updates.
    unawaited(_refreshLiveFrameAnchor(generation, force: true));
    return anchor;
  }

  Future<DateTime?> _refreshLiveFrameAnchor(
    int generation, {
    bool force = false,
  }) async {
    final owner = _nativeRun;
    final sequence = owner?.nextMetadata(generation) ?? ++_metadataRequestSequence;
    final latest = await _fetchLatestFrameTime(generation);
    final current = owner?.currentMetadata(generation, sequence) ??
        (_isCurrentRun(generation) && sequence == _metadataRequestSequence);
    if (!current || latest == null) {
      return null;
    }
    _updateLiveFrameAnchor(latest, force: force);
    return latest;
  }

  Future<void> _waitForReplaySourceBridgeBackpressure() async {
    await Future<void>.delayed(Duration.zero);
    const maxWait = Duration(milliseconds: 1200);
    final stopwatch = Stopwatch()..start();
    var lastLogged = '';
    final owner = _nativeRun;
    while (true) {
      final elapsed = stopwatch.elapsed;
      final remaining = owner?.replayBridgeWaitMs(elapsed, true);
      if (remaining == 0 || (remaining == null && elapsed >= maxWait)) return;
      final status = Kotoho7JsReceiverBridge.queueStatus();
      final waitMs = owner?.replayBridgeWaitMs(elapsed, status.hasWork) ??
          (status.hasWork ? 25 : 0);
      if (waitMs == 0) return;
      final signature =
          '${status.pendingFrameCount}/${status.inFlightSessionCount}';
      if (kDebugMode && signature != lastLogged) {
        lastLogged = signature;
        debugPrint(
          '[NIED Replay] wait JS bridge '
          'pending=${status.pendingFrameCount} '
          'inFlight=${status.inFlightSessionCount}',
        );
      }
      await Future<void>.delayed(Duration(milliseconds: waitMs));
    }
  }

  Future<DateTime?> _fetchLatestFrameTime(int generation) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final text = await _fetchText(
      _latestFrameMetadataUrlForSource(_sourceName, nowMs),
      generation,
    );
    if (text == null) return null;
    return _parseLiveMetadata(text);
  }

  static DateTime? _parseLiveMetadata(String text) {
    try {
      if (NativeNiedLivePolicy.supported) {
        return NativeNiedLivePolicy.metadataTime(text);
      }
      final decoded = decodeApiJson(text);
      if (decoded is! Map<String, dynamic>) return null;
      final latest = decoded['latest_time'];
      if (latest is! String) return null;
      return _parseJstStampText(latest);
    } catch (_) {
      return null;
    }
  }

  static String _latestFrameMetadataUrlForSource(String source, int nonce) =>
      NativeNiedLivePolicy.supported
      ? NativeNiedLivePolicy.metadataUrl(source, nonce)
      : '${_baseUrlForSource(source)}/webservice/server/pros/latest.json?_=$nonce';

  @visibleForTesting
  static DateTime? parseLiveMetadataForTest(String source) =>
      _parseLiveMetadata(source);

  @visibleForTesting
  static String latestFrameMetadataUrlForTest({
    required String source,
    required int nonce,
  }) => _latestFrameMetadataUrlForSource(source, nonce);

  static int _liveCandidateAttemptCount(int candidateCount) =>
      candidateCount.clamp(0, _maxLiveCandidateAttemptsPerTick).toInt();

  static bool _shouldRequireUpstreamResync({
    required bool replayEnabled,
    required bool attempted,
    required bool fetchedAny,
    required DateTime? previousFrameTime,
  }) {
    return !replayEnabled &&
        attempted &&
        !fetchedAny &&
        previousFrameTime != null;
  }

  static List<DateTime> _buildRecoveryCandidateTimes(DateTime latestTime) => [
    latestTime,
  ];

  @visibleForTesting
  static int liveCandidateAttemptCountForTest(int candidateCount) =>
      _liveCandidateAttemptCount(candidateCount);

  @visibleForTesting
  static bool shouldRequireUpstreamResyncForTest({
    required bool replayEnabled,
    required bool attempted,
    required bool fetchedAny,
    required DateTime? previousFrameTime,
  }) => _shouldRequireUpstreamResync(
    replayEnabled: replayEnabled,
    attempted: attempted,
    fetchedAny: fetchedAny,
    previousFrameTime: previousFrameTime,
  );

  @visibleForTesting
  static List<DateTime> buildRecoveryCandidateTimesForTest(
    DateTime latestTime,
  ) => _buildRecoveryCandidateTimes(latestTime);

  @visibleForTesting
  static List<DateTime> buildLiveCandidateTimesForTest({
    required DateTime latestTime,
    DateTime? projectedTime,
    DateTime? previousFrameTime,
  }) {
    return _buildLiveCandidateTimes(
      latestTime: latestTime,
      projectedTime: projectedTime,
      previousFrameTime: previousFrameTime,
    );
  }

  @visibleForTesting
  static List<DateTime> buildLocalFallbackCandidateTimesForTest({
    required DateTime correctedNow,
    int realtimeDelayMs = _defaultRealtimeDelayMs,
    DateTime? previousFrameTime,
  }) {
    return _buildLocalFallbackCandidateTimes(
      correctedNow: correctedNow,
      realtimeDelayMs: realtimeDelayMs,
      previousFrameTime: previousFrameTime,
    );
  }

  @visibleForTesting
  static String gifLayerUrlForTest({
    required String source,
    required DateTime jstTime,
    NiedGifLayer layer = NiedGifLayer.realtimeShindo,
    bool borehole = false,
  }) {
    if (NativeNiedLivePolicy.supported) {
      return NativeNiedLivePolicy.gifUrl(source, layer.index, jstTime, borehole);
    }
    final baseUrl = _baseUrlForSource(source);
    return layer
        .imageUri(jstTime, borehole: borehole, baseUrl: baseUrl)
        .toString();
  }

  static String _baseUrlForSource(String source) {
    if (kIsWeb) {
      return '${Uri.base.origin}/api/${source == 'kmoni' ? 'kmoni' : 'lmoni'}';
    }
    return source == 'kmoni' ? _kmoniBaseUrl : _lmoniBaseUrl;
  }

  static List<DateTime> _buildLocalFallbackCandidateTimes({
    required DateTime correctedNow,
    required int realtimeDelayMs,
    DateTime? previousFrameTime,
  }) {
    final (utc, clampedDelay) = NativeNiedLivePolicy.supported
        ? NativeNiedLivePolicy.correctedClock(correctedNow, realtimeDelayMs)
        : (
            correctedNow.toUtc().add(const Duration(hours: 9)),
            realtimeDelayMs.clamp(0, _maxRealtimeDelayMs),
          );
    // The rest of the GIF path uses JST wall-clock DateTimes parsed from
    // latest_time, so retain the same representation for local fallback.
    final jstWallClock = DateTime(
      utc.year,
      utc.month,
      utc.day,
      utc.hour,
      utc.minute,
      utc.second,
      utc.millisecond,
      utc.microsecond,
    );
    final delayed = jstWallClock.subtract(
      Duration(milliseconds: clampedDelay),
    );
    return _buildLiveCandidateTimes(
      latestTime: delayed,
      previousFrameTime: previousFrameTime,
    );
  }

  static List<DateTime> _buildLiveCandidateTimes({
    required DateTime latestTime,
    DateTime? projectedTime,
    DateTime? previousFrameTime,
  }) {
    if (NativeNiedLivePolicy.supported) {
      final native = NativeNiedLivePolicy.candidates(
        latestTime, projectedTime, previousFrameTime,
      );
      if (native != null) return native;
      debugPrint('NIED Rust live policy rejected frame timestamps');
      return const [];
    }
    final candidates = <DateTime>[];
    final seen = <String>{};

    void add(DateTime time) {
      final key =
          "${time.year}${time.month.toString().padLeft(2, '0')}${time.day.toString().padLeft(2, '0')}${time.hour.toString().padLeft(2, '0')}${time.minute.toString().padLeft(2, '0')}${time.second.toString().padLeft(2, '0')}";
      if (seen.add(key)) candidates.add(time);
    }

    var targetTime = latestTime;
    if (projectedTime != null && projectedTime.isAfter(targetTime)) {
      targetTime = projectedTime;
    }

    if (previousFrameTime != null) {
      final catchUpTarget = latestTime.isAfter(previousFrameTime)
          ? latestTime
          : targetTime;
      if (latestTime.difference(previousFrameTime) > _maxOrderedCatchUp) {
        return _buildRecoveryCandidateTimes(latestTime);
      }
      if (catchUpTarget.isAfter(previousFrameTime)) {
        // Preserve the one-second station history used by triggerStamp and
        // HYP clustering. Metadata is only a periodic time anchor; projected
        // seconds between metadata refreshes must use the same ordered path.
        var next = previousFrameTime.add(const Duration(seconds: 1));
        for (var i = 0; i < 30 && !next.isAfter(catchUpTarget); i++) {
          add(next);
          next = next.add(const Duration(seconds: 1));
        }
      }
      return candidates;
    }

    add(latestTime);
    if (targetTime.isAfter(latestTime)) {
      final aheadSeconds = targetTime
          .difference(latestTime)
          .inSeconds
          .clamp(0, 12)
          .toInt();
      for (var i = aheadSeconds; i >= 1; i--) {
        add(latestTime.add(Duration(seconds: i)));
      }
    }
    for (var i = 1; i < 30; i++) {
      add(latestTime.subtract(Duration(seconds: i)));
    }
    return candidates;
  }

  static (int, bool) _legacyLiveRequestPlan(List<DateTime> candidates) {
    final count = _liveCandidateAttemptCount(candidates.length);
    return (count, _isForwardCatchUpCandidates(candidates, count));
  }

  static bool _isForwardCatchUpCandidates(
    List<DateTime> candidates,
    int attemptCount,
  ) {
    if (attemptCount < 2) return false;
    for (var index = 1; index < attemptCount; index++) {
      if (!candidates[index].isAfter(candidates[index - 1])) return false;
    }
    return true;
  }

  void _updateLiveFrameAnchor(DateTime latest, {bool force = false}) {
    if (_nativeRun case final owner?) {
      owner.updateAnchor(latest, _elapsed, force: force);
      return;
    }
    final current = _liveFrameAnchorJst;
    if (!force && current != null && !latest.isAfter(current)) return;
    _liveFrameAnchorJst = latest;
    _liveFrameAnchorAt = _elapsed;
  }

  DateTime? _projectLiveFrameTime() {
    final owner = _nativeRun;
    final DateTime? projected;
    if (owner != null) {
      projected = owner.project(_elapsed);
    } else {
      final anchor = _liveFrameAnchorJst;
      if (anchor == null) return null;
      final elapsedMs = (_elapsed - _liveFrameAnchorAt!).inMilliseconds;
      final projectedMs = (elapsedMs - _realtimeDelayMs).clamp(0, elapsedMs);
      projected = anchor.add(Duration(milliseconds: projectedMs));
    }
    if (projected == null) return null;
    return DateTime(
      projected.year,
      projected.month,
      projected.day,
      projected.hour,
      projected.minute,
      projected.second,
    );
  }

  void _increaseRealtimeDelay() {
    if (_isReplayMode) return;
    if (_nativeRun case final owner?) {
      owner.increaseDelay();
      return;
    }
    if (_realtimeDelayMs <= _maxRealtimeDelayMs - 100) {
      _realtimeDelayMs += 100;
    }
  }

  void _decayRealtimeDelayIfNeeded() {
    if (_isReplayMode) return;
    if (_nativeRun case final owner?) {
      owner.decayDelay();
      return;
    }
    if (_realtimeDelayMs <= _defaultRealtimeDelayMs) {
      _realtimeDelayMs = _defaultRealtimeDelayMs;
      return;
    }
    _realtimeDelayMs = (_realtimeDelayMs - 100).clamp(
      _defaultRealtimeDelayMs,
      _maxRealtimeDelayMs,
    );
  }

  void _beginLiveRecovery(int generation) {
    if (!_isCurrentRun(generation)) return;
    if (_nativeRun case final owner?) {
      if (!owner.beginRecovery()) return;
      owner.nextMetadata(generation);
    } else {
      if (_liveRecoveryPending) return;
      _liveRecoveryPending = true;
      _metadataRefreshedAt = null;
      _metadataRequestSequence++;
    }

    // A network handover can leave a pooled socket bound to the old route.
    // Recreate the client before the mandatory upstream-time refresh.
    final previousClient = _client;
    _client = kIsWeb ? null : _createHttpClient();
    previousClient?.close(force: true);
  }

  void _resetLiveFrameAnchor({bool resetDelay = false}) {
    if (_nativeRun case final owner?) {
      owner.resetFrameCursor();
      owner.resetHealth(_elapsed, resetDelay: resetDelay);
      return;
    }
    _liveRecoveryPending = false;
    if (resetDelay) _realtimeDelayMs = _defaultRealtimeDelayMs;
    _liveFrameAnchorJst = null;
    _liveFrameAnchorAt = null;
    _metadataRefreshedAt = null;
    _lastFrameProgressAt = _elapsed;
  }

  Future<String?> _fetchText(String url, int generation) async {
    if (!_isCurrentRun(generation)) return null;
    if (_textFetcher != null) {
      final text = await _textFetcher(url);
      return _isCurrentRun(generation) ? text : null;
    }
    if (kIsWeb) {
      try {
        final response = await http
            .get(Uri.parse(url))
            .timeout(_metadataTimeout);
        if (!_isCurrentRun(generation) || response.statusCode != 200) {
          return null;
        }
        return utf8.decode(response.bodyBytes);
      } catch (_) {
        return null;
      }
    }
    final client = _client;
    if (client == null) return null;
    HttpClientRequest? request;
    try {
      request = await client.getUrl(Uri.parse(url)).timeout(_metadataTimeout);
      if (!_isCurrentRun(generation) || !identical(client, _client)) {
        request.abort();
        return null;
      }
      request.headers.set('Referer', _headers['Referer']!);
      request.headers.set('User-Agent', _headers['User-Agent']!);
      request.headers.set('Cache-Control', 'no-cache');
      request.headers.set('Pragma', 'no-cache');
      final response = await request.close().timeout(_metadataTimeout);
      if (!_isCurrentRun(generation) || !identical(client, _client)) {
        await readHttpResponseBytes(
          response,
          timeout: _metadataTimeout,
          discard: true,
        );
        return null;
      }
      if (response.statusCode != 200) {
        await readHttpResponseBytes(
          response,
          timeout: _metadataTimeout,
          discard: true,
        );
        return null;
      }
      final bytes = await readHttpResponseBytes(
        response,
        timeout: _metadataTimeout,
      );
      return utf8.decode(bytes);
    } catch (_) {
      request?.abort();
      return null;
    }
  }

  HttpClient _createHttpClient() => HttpClient()
    ..badCertificateCallback = ((X509Certificate cert, String host, int port) =>
        true)
    ..connectionTimeout = const Duration(seconds: 8)
    ..maxConnectionsPerHost = 8;

  bool _isCurrentRun(int generation) =>
      _nativeRun?.current(generation) ??
      (_isRunning && _runGeneration == generation);

  void _restartRunningRequests() {
    _motion = noNiedMotion;
    if (!_isRunning) return;
    if (_nativeFixture case final fixture?) {
      _configureNativeFixture(fixture);
      return;
    }
    final previousClient = _client;
    if (_nativeRun case final owner?) {
      owner.restart();
    } else {
      _runGeneration++;
      _tickingGeneration = null;
    }
    _physicalLayerGeneration = null;
    _client = kIsWeb ? null : _createHttpClient();
    previousClient?.close(force: true);
    unawaited(_tick());
  }

  static DateTime? _parseJstStampText(String text) {
    final match = RegExp(
      r'^(\d{4})/(\d{2})/(\d{2}) (\d{2}):(\d{2}):(\d{2})$',
    ).firstMatch(text.trim());
    if (match == null) return null;
    try {
      return DateTime(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
        int.parse(match.group(4)!),
        int.parse(match.group(5)!),
        int.parse(match.group(6)!),
      );
    } catch (_) {
      return null;
    }
  }

  String _buildLayerUrl(
    DateTime jstTime, {
    NiedGifLayer layer = NiedGifLayer.realtimeShindo,
    required bool borehole,
  }) =>
      NativeNiedLivePolicy.supported
      ? NativeNiedLivePolicy.gifUrl(_sourceName, layer.index, jstTime, borehole)
      : layer.imageUri(jstTime, borehole: borehole, baseUrl: _baseUrl).toString();

  String _stampKey(DateTime stamp) {
    return "${stamp.year}${stamp.month.toString().padLeft(2, '0')}${stamp.day.toString().padLeft(2, '0')}${stamp.hour.toString().padLeft(2, '0')}${stamp.minute.toString().padLeft(2, '0')}${stamp.second.toString().padLeft(2, '0')}";
  }

  List<int> _convertToPackedRgb(ByteData data, int w, int h) {
    final rgba = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    final pixels = Uint32List(w * h);
    for (int i = 0; i < pixels.length; i++) {
      final int offset = i * 4;
      final int r = rgba[offset];
      final int g = rgba[offset + 1];
      final int b = rgba[offset + 2];
      pixels[i] = (r << 16) | (g << 8) | b;
    }
    return pixels;
  }

  Map<String, String> get _headers => {
    'Referer': _sourceName == 'kmoni'
        ? 'http://www.kmoni.bosai.go.jp/'
        : 'https://www.lmoni.bosai.go.jp/monitor/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
  };
}

class _DecodedGifFrame {
  final List<int> packedRgb;
  final Uint8List rgba;
  final Uint8List gifBytes;
  final int width;
  final int height;

  const _DecodedGifFrame({
    required this.packedRgb,
    required this.rgba,
    required this.gifBytes,
    required this.width,
    required this.height,
  });
}
