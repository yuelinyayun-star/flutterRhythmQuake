import 'dart:async';
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../../core/event_detection/event_detection_models.dart';
import '../../core/event_detection/legacy_shake_event_detector_adapter.dart';
import '../../core/nied_replay_logger.dart';
import 'jp_shindo_scale.dart';
import 'nied_background_worker.dart';
import 'nied_detection_rules.dart';
import 'nied_monitor.dart';
import 'native_nied_detection_owner.dart';
import 'shake_alert_gate.dart';

enum ShakeDetectStage { idle, weak, detected, strong }

class DetectedStationEntry {
  final String code;
  final String prefecture;
  final int level;
  final int
  jmaShindo; // Legacy numerical class (-1..7), not the ten-rank index.
  int get jmaIndex =>
      level < 0 ? -1 : JpShindoScale.jmaIndexFromKanameishiLevel(level);
  final int detectState;
  final String detectReason;

  const DetectedStationEntry({
    required this.code,
    required this.prefecture,
    required this.level,
    required this.jmaShindo,
    required this.detectState,
    required this.detectReason,
  });
}

class NiedDetectionGridCell {
  final LatLng center;
  final int level;
  final double shindo;

  const NiedDetectionGridCell({
    required this.center,
    required this.level,
    required this.shindo,
  });
}

class ShakeDetectionSnapshot {
  final ShakeDetectStage stage;
  final int weakCount;
  final int detectedCount;
  final int strongCount;
  final int maxShindo;
  final List<DetectedStationEntry> detectedStations;
  final double? hypoLat;
  final double? hypoLng;
  final double? hypoDepth;
  final double? hypoConfidence;

  /// 1-based sub-area index -> max shindo. Kept for UI compatibility.
  final Map<int, double> subAreaShindo;

  /// Kanameishi-style 1-degree detection grid cells.
  final Map<String, NiedDetectionGridCell> gridCells;

  const ShakeDetectionSnapshot({
    required this.stage,
    required this.weakCount,
    required this.detectedCount,
    required this.strongCount,
    required this.maxShindo,
    this.detectedStations = const [],
    this.hypoLat,
    this.hypoLng,
    this.hypoDepth,
    this.hypoConfidence,
    this.subAreaShindo = const {},
    this.gridCells = const {},
  });
}

class ShakeDetectionService {
  static final ShakeDetectionService _instance =
      ShakeDetectionService._internal();
  factory ShakeDetectionService() => _instance;
  ShakeDetectionService._internal()
    : _sourceId = 'nied',
      _minimumJointStations = 0,
      _allowActiveRiseShortcut = true,
      _nativeOwnerRequested = false,
      _useSrev = true;

  /// Independent state and timers while reusing the NIED detection algorithm.
  ShakeDetectionService.forSource(
    this._sourceId, {
    int minimumJointStations = 0,
    bool allowActiveRiseShortcut = true,
    bool nativeOwner = false,
    bool useSrev = true,
  }) : assert(minimumJointStations >= 0),
       _minimumJointStations = minimumJointStations,
       _allowActiveRiseShortcut = allowActiveRiseShortcut,
       _nativeOwnerRequested = nativeOwner,
       _useSrev = useSrev;
  final String _sourceId;
  final int _minimumJointStations;
  final bool _allowActiveRiseShortcut;
  final bool _nativeOwnerRequested;
  final bool _useSrev;

  /// Android hosted mode promotes the shared NIED singleton to the Rust
  /// detection owner at setStations(background: true) time. iOS has no
  /// station_core build and keeps the explicit Dart worker branch instead —
  /// a platform split, not a silent Rust-to-Dart fallback.
  bool _dynamicNativeOwner = false;
  bool get _nativeOwner => _nativeOwnerRequested || _dynamicNativeOwner;
  NativeNiedDetectionOwner? _detectionOwner;
  String? get preparedLayerSignature => _detectionOwner?.layerSignature;
  int _nativeGeneration = 0;

  static const ShakeDetectionSnapshot idleSnapshot = ShakeDetectionSnapshot(
    stage: ShakeDetectStage.idle,
    weakCount: 0,
    detectedCount: 0,
    strongCount: 0,
    maxShindo: -1,
  );

  static const int nearbyLength = niedNearbyStationLimit;
  static const double _denseNearbyKm = 30.0;
  static const double _sparseFallbackNearbyKm = 40.0;
  List<NiedStation>? _stations;
  List<List<int>> _adjStationIds = [];
  List<List<double>> _distMatrix = [];
  List<double> _gridDecimal = const [0.0, 0.0];
  final Map<String, NiedDetectionGridCell> _gridCells = {};

  int _sensitivity = 2;
  int _prevMaxShindo = -1;
  final _alertGate = ShakeAlertGate();
  String _lastStationSignature = '';
  String _lastSnapshotKey = '';
  bool _shake1Notified = false;
  bool _shake2Notified = false;
  bool _focused = false;
  Timer? _expireCheckTimer;
  Timer? _stationExpiryRefreshTimer;
  bool _useBackgroundWorker = false;
  bool _backgroundDetectionRunning = false;
  bool _backgroundDetectionPending = false;
  late final LegacyShakeEventDetectorAdapter _legacyEventDetector =
      LegacyShakeEventDetectorAdapter(sourceId: _sourceId);
  Future<List<int>?>? _backgroundDetectorInit;
  int _configuredStationCount = -1;
  NiedStation? _configuredFirstStation;
  NiedStation? _configuredMiddleStation;
  NiedStation? _configuredLastStation;
  bool _configuredForBackground = false;
  bool _configuredDynamicNative = false;
  bool _backgroundExpireApplied = false;

  void Function(int shindo)? onShakeDetected;
  void Function()? onShakeExpired;
  void Function(String title, String body)? onNotification;
  void Function()? onFocusWindow;
  void Function(ShakeDetectionSnapshot snapshot)? onDetectionSnapshotChanged;
  void Function(EventDetection detection)? onEventDetectionChanged;

  void reset({
    bool clearStationState = true,
    bool clearStationValues = false,
    bool detachStations = false,
    bool emitSnapshot = true,
  }) {
    final wasSrev = _nativeOwner && _useSrev;
    srevSourceRows = const [];
    _nativeGeneration++;
    // A detached native owner is disposed below and can never process a
    // second frame. Resetting it here only rebuilds the SREV layout to
    // immediately destroy it; keep reset for owners that survive.
    if (!detachStations) {
      _detectionOwner?.reset(clearHolds: clearStationState);
    }
    _stationExpiryRefreshTimer?.cancel();
    _stationExpiryRefreshTimer = null;
    final hadActive =
        _prevMaxShindo >= 0 ||
        _gridCells.isNotEmpty ||
        (_stations?.any((station) => station.isActive) ?? false);

    if (clearStationState) {
      _clearStationRuntimeState(clearValues: clearStationValues);
    }

    _gridCells.clear();
    _gridDecimal = const [0.0, 0.0];
    _prevMaxShindo = -1;
    _alertGate.reset();
    _lastSnapshotKey = '';
    _shake1Notified = false;
    _shake2Notified = false;
    _focused = false;
    _backgroundDetectionRunning = false;
    _backgroundDetectionPending = false;
    _backgroundExpireApplied = false;
    _legacyEventDetector.reset();

    if (detachStations) {
      _detectionOwner?.dispose();
      _detectionOwner = null;
      _stations = null;
      _adjStationIds = [];
      _distMatrix = [];
      _lastStationSignature = '';
      _backgroundDetectorInit = null;
      _configuredStationCount = -1;
      _configuredFirstStation = null;
      _configuredMiddleStation = null;
      _configuredLastStation = null;
      _configuredForBackground = false;
      _configuredDynamicNative = false;
      _dynamicNativeOwner = false;
      _useBackgroundWorker = false;
      _expireCheckTimer?.cancel();
      _expireCheckTimer = null;
    }

    if (emitSnapshot) {
      final observedAt = DateTime.now();
      onDetectionSnapshotChanged?.call(idleSnapshot);
      onEventDetectionChanged?.call(
        EventDetection(
          detectorId: wasSrev
              ? 'srev_nied_detection_adapter'
              : 'legacy_shake_detection_adapter',
          sourceId: _sourceId,
          eventId: null,
          state: EventDetectionState.idle,
          observedAt: observedAt,
          metadata: const {'reset': true},
        ),
      );
    }
    if (hadActive) {
      onShakeExpired?.call();
    }
  }

  void setStations(List<NiedStation> stations, {bool background = false}) {
    final previousStations = _stations;
    _stations = stations;
    // Hosted NIED detection must run on the Rust owner whenever the platform
    // supports station_core (Windows/Android). The Dart background worker is
    // only reachable on platforms without native support (iOS) so a broken
    // native library can never silently fall back to Dart detection.
    final nativePlatform = NativeNiedDetectionOwner.supported;
    _dynamicNativeOwner =
        !_nativeOwnerRequested &&
        _sourceId == 'nied' &&
        background &&
        nativePlatform;
    _useBackgroundWorker =
        !_nativeOwner &&
        !nativePlatform &&
        _sourceId == 'nied' &&
        background &&
        NiedBackgroundWorker.instance.supported;
    final middleStation = stations.isEmpty
        ? null
        : stations[stations.length ~/ 2];
    final configUnchanged =
        _configuredForBackground == _useBackgroundWorker &&
        _configuredDynamicNative == _dynamicNativeOwner &&
        stations.length == _configuredStationCount &&
        (stations.isEmpty ||
            (identical(stations.first, _configuredFirstStation) &&
                identical(middleStation, _configuredMiddleStation) &&
                identical(stations.last, _configuredLastStation)));
    final sameLayoutAsPrevious =
        !configUnchanged &&
        _configuredForBackground == _useBackgroundWorker &&
        _configuredDynamicNative == _dynamicNativeOwner &&
        _sameStationLayout(previousStations, stations);
    if (!configUnchanged) {
      if (sameLayoutAsPrevious && previousStations != null) {
        _configuredStationCount = stations.length;
        _configuredFirstStation = stations.isEmpty ? null : stations.first;
        _configuredMiddleStation = middleStation;
        _configuredLastStation = stations.isEmpty ? null : stations.last;
        _configuredForBackground = _useBackgroundWorker;
        _configuredDynamicNative = _dynamicNativeOwner;
        if (_nativeOwner) {
          _detectionOwner!.rebind(stations);
        }
        for (var i = 0; i < stations.length; i++) {
          if (identical(stations[i], previousStations[i])) continue;
          if (!_nativeOwner) {
            stations[i].adoptDetectionHold(
              previousStations[i],
              _handleStationExpired,
            );
          }
          stations[i].defaultExpireSeconds =
              previousStations[i].defaultExpireSeconds;
          stations[i].expireSeconds = previousStations[i].expireSeconds;
        }
        _startExpireCheck();
        return;
      }
      final signature = stations
          .map(
            (s) =>
                '${s.id}:${s.code}:${s.coordinate.latitude},'
                '${s.coordinate.longitude}:${s.pixelClusterId}:${s.name}',
          )
          .join('|');
      final sameLayout =
          signature == _lastStationSignature &&
          _configuredForBackground == _useBackgroundWorker &&
          _configuredDynamicNative == _dynamicNativeOwner;
      _configuredStationCount = stations.length;
      _configuredFirstStation = stations.isEmpty ? null : stations.first;
      _configuredMiddleStation = middleStation;
      _configuredLastStation = stations.isEmpty ? null : stations.last;
      _configuredForBackground = _useBackgroundWorker;
      _configuredDynamicNative = _dynamicNativeOwner;
      if (sameLayout && previousStations != null) {
        if (_nativeOwner) {
          _detectionOwner!.rebind(stations);
        }
        for (var i = 0; i < stations.length; i++) {
          if (identical(stations[i], previousStations[i])) continue;
          if (!_nativeOwner) {
            stations[i].adoptDetectionHold(
              previousStations[i],
              _handleStationExpired,
            );
          }
          stations[i].defaultExpireSeconds =
              previousStations[i].defaultExpireSeconds;
          stations[i].expireSeconds = previousStations[i].expireSeconds;
        }
        _startExpireCheck();
        return;
      }
      _lastStationSignature = signature;
      _stationExpiryRefreshTimer?.cancel();
      _stationExpiryRefreshTimer = null;
      for (final station in previousStations ?? <NiedStation>[]) {
        station.activeTimer?.cancel();
        station.isActive = false;
        station.detectState = 0;
        station.detectReason = '';
      }
      _backgroundExpireApplied = false;
      if (_useBackgroundWorker) {
        _disposeDetectionOwner();
        _backgroundDetectorInit = NiedBackgroundWorker.instance
            .configureDetector(
              signature: signature,
              stations: [
                for (final station in stations)
                  [
                    station.id,
                    station.coordinate.latitude,
                    station.coordinate.longitude,
                    station.code,
                  ],
              ],
            );
        _adjStationIds = [];
        _distMatrix = [];
      } else if (_nativeOwner) {
        if (_sourceId != 'nied' ||
            _minimumJointStations != 0 ||
            !_allowActiveRiseShortcut) {
          throw StateError('Native NIED detector policy mismatch');
        }
        _disposeDetectionOwner();
        _detectionOwner = NativeNiedDetectionOwner(
          stations,
          onUpdate: _bindNativeDetection,
          useSrev: _useSrev,
        );
        for (var i = 0; i < stations.length; i++) {
          stations[i]
            ..defaultExpireSeconds = NiedStation.kaExpireSeconds
            ..expireSeconds = NiedStation.kaExpireSeconds;
        }
        _adjStationIds = [];
        _distMatrix = [];
        _backgroundDetectorInit = null;
      } else {
        _disposeDetectionOwner();
        _backgroundDetectorInit = null;
        _buildAdjacency();
      }
      _gridCells.clear();
      _gridDecimal = const [0.0, 0.0];
      _prevMaxShindo = -1;
      _alertGate.reset();
      _lastSnapshotKey = '';
      _shake1Notified = false;
      _shake2Notified = false;
      _focused = false;
      _legacyEventDetector.reset();
    }
    _startExpireCheck();
  }

  static bool _sameStationLayout(
    List<NiedStation>? previous,
    List<NiedStation> next,
  ) {
    if (previous == null || previous.length != next.length) return false;
    for (var i = 0; i < next.length; i++) {
      final a = previous[i];
      final b = next[i];
      if (identical(a, b)) continue;
      if (a.id != b.id ||
          a.code != b.code ||
          a.coordinate.latitude != b.coordinate.latitude ||
          a.coordinate.longitude != b.coordinate.longitude ||
          a.pixelClusterId != b.pixelClusterId ||
          a.name != b.name) {
        return false;
      }
    }
    return true;
  }

  /// Releases a previously configured native owner before a mode switch
  /// (e.g. hosted background -> foreground sync detection) leaks the Rust
  /// session across repeated transitions.
  void _disposeDetectionOwner() {
    if (_detectionOwner == null) return;
    _nativeGeneration++;
    _detectionOwner!.dispose();
    _detectionOwner = null;
  }

  void _clearStationRuntimeState({required bool clearValues}) {
    final stations = _stations;
    if (stations == null) return;
    for (final station in stations) {
      station.activeTimer?.cancel();
      station.isActive = false;
      station.detectState = 0;
      station.detectReason = '';
      station.ascend = 0;
      station.activity = 0;
      station.abnormalUpdateCount = null;
      station.recentLevel.clear();
      station.expireSeconds = station.defaultExpireSeconds;
      if (clearValues) {
        station.level = -1;
      }
    }
  }

  void setSensitivity(int level) {
    _sensitivity = level.clamp(1, 3);
  }

  List<dynamic> srevSourceRows = const [];
  bool solveSrev = false;

  void processUpdate({bool background = false}) {
    if (_nativeOwner) {
      _processNativeOwnedUpdate();
      return;
    }
    if (background &&
        _useBackgroundWorker &&
        NiedBackgroundWorker.instance.supported) {
      if (_backgroundDetectionRunning) {
        _backgroundDetectionPending = true;
        return;
      }
      unawaited(_processUpdateInBackground());
      return;
    }
    _processUpdateSync();
  }

  void _processNativeOwnedUpdate() {
    final stations = _stations;
    if (stations == null || stations.isEmpty) return;
    final owner = _detectionOwner;
    if (owner == null) throw StateError('NIED native detector not configured');
    srevSourceRows = const [];
    owner.process(stations, _sensitivity, solveSrev: solveSrev);
    owner.rebind(stations);
  }

  // This path only binds prepared native views and dispatches native effects.
  // It does not run the legacy detector, aggregate grids, or create hold timers.
  void _bindNativeDetection(List<dynamic> result) {
    final stations = _stations;
    if (stations == null) return;
    if (result.length > 4) srevSourceRows = result[4] as List;
    final generation = _nativeGeneration;
    for (final row in result[0] as List) {
      stations[row[0] as int]
        ..isActive = row[1] as bool
        ..detectState = row[2] as int
        ..detectReason = row[3] as String;
      if (row.length > 4) stations[row[0] as int].triggerStamp = row[4] as int;
    }
    for (final action in result[1] as List) {
      switch (action[0] as int) {
        case 0:
          onShakeDetected?.call(action[1] as int);
        case 1:
          onNotification?.call(action[1] as String, action[2] as String);
        case 2:
          onFocusWindow?.call();
        case 3:
          onShakeExpired?.call();
      }
      if (generation != _nativeGeneration) return;
    }
    final view = result[2] as List?;
    if (view == null) return;
    final stage = ShakeDetectStage.values[view[0] as int];
    final entries = <DetectedStationEntry>[
      for (final row in view[5] as List)
        DetectedStationEntry(
          code: stations[row[0] as int].code,
          prefecture: stations[row[0] as int].prefecture,
          level: row[1] as int,
          jmaShindo: row[2] as int,
          detectState: row[3] as int,
          detectReason: row[4] as String,
        ),
    ];
    _gridCells
      ..clear()
      ..addEntries([
        for (final row in view[6] as List)
          MapEntry(
            row[0] as String,
            NiedDetectionGridCell(
              center: LatLng(
                (row[1] as num).toDouble(),
                (row[2] as num).toDouble(),
              ),
              level: row[3] as int,
              shindo: (row[4] as num).toDouble(),
            ),
          ),
      ]);
    _prevMaxShindo = view[4] as int;
    final snapshot = ShakeDetectionSnapshot(
      stage: stage,
      weakCount: view[1] as int,
      detectedCount: view[2] as int,
      strongCount: view[3] as int,
      maxShindo: view[4] as int,
      detectedStations: entries,
      gridCells: Map<String, NiedDetectionGridCell>.from(_gridCells),
    );
    final observedAt = DateTime.fromMicrosecondsSinceEpoch(
      view[7] as int,
      isUtc: view[8] as bool,
    );
    final start = view[9] as List?;
    final startedAt = start == null
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(
            start[0] as int,
            isUtc: start[1] as bool,
          );
    final state = EventDetectionState.values[view[10] as int];
    final event = EventDetection(
      detectorId: _useSrev
          ? 'srev_nied_detection_adapter'
          : 'legacy_shake_detection_adapter',
      sourceId: _sourceId,
      eventId: startedAt == null
          ? null
          : '$_sourceId-${startedAt.toIso8601String()}',
      state: state,
      observedAt: observedAt,
      startedAt: startedAt,
      updatedAt: state == EventDetectionState.idle ? null : observedAt,
      endedAt: state == EventDetectionState.ended ? observedAt : null,
      memberStationIds: List<String>.unmodifiable(
        entries.map((entry) => entry.code),
      ),
      detectionScore: (view[11] as num).toDouble(),
      maxIntensity: snapshot.maxShindo,
      reasonCodes: state == EventDetectionState.idle
          ? const {}
          : {'legacy_stage_${stage.name}'},
      metadata: {
        'legacy_stage': stage.name,
        'legacy_max_shindo': snapshot.maxShindo,
        'legacy_grid_cell_count': _gridCells.length,
      },
    );
    NiedReplayLogger.instance.logDetection(snapshot);
    onDetectionSnapshotChanged?.call(snapshot);
    if (generation == _nativeGeneration) onEventDetectionChanged?.call(event);
  }

  void _processUpdateSync() {
    final stations = _stations;
    if (stations == null || stations.isEmpty) return;
    if (_adjStationIds.length != stations.length) {
      _buildAdjacency();
    }

    for (final station in stations) {
      if (!station.isActive) {
        station.detectState = 0;
        station.detectReason = '';
      }
    }

    final hadActiveGrid = _gridCells.isNotEmpty;
    final possibleStations = <int>[];
    for (var i = 0; i < stations.length; i++) {
      if (stations[i].activity > 0) possibleStations.add(i);
    }
    final dedupedPossibleStations = _dedupeStationIds(
      possibleStations,
      stations,
    );

    final activeStations = <int>{};
    final checkedStations = <int>{};
    final stationPairAbnormalCache = <String, bool>{};

    bool hasAbnormalStationPair(List<int> stationIds) {
      for (var i = 0; i < stationIds.length - 1; i++) {
        for (var j = i + 1; j < stationIds.length; j++) {
          final firstId = stationIds[i];
          final secondId = stationIds[j];
          final lowId = math.min(firstId, secondId);
          final highId = math.max(firstId, secondId);
          final key = '$lowId-$highId';
          final isAbnormal = stationPairAbnormalCache.putIfAbsent(
            key,
            () => isNiedAbnormalStationPair(
              firstTriggerStamp: stations[firstId].triggerStamp,
              secondTriggerStamp: stations[secondId].triggerStamp,
              distanceKm: _distMatrix[firstId][secondId],
            ),
          );
          if (isAbnormal) return true;
        }
      }
      return false;
    }

    for (final index in dedupedPossibleStations) {
      final station = stations[index];
      if (checkedStations.contains(index)) {
        continue;
      }

      if (_allowActiveRiseShortcut && station.isActive && station.ascend > 0) {
        _chainActivate(index, activeStations, checkedStations);
        continue;
      }

      final nearbyStationIds = _dedupeStationIds(
        _adjStationIds[index]
            .where((id) => id >= 0 && id < stations.length)
            .where((id) => stations[id].kaLevel > -1)
            .toList(growable: false),
        stations,
      );
      if (nearbyStationIds.isEmpty) continue;

      final possibleNearbyStationIds = _dedupeStationIds(
        nearbyStationIds
            .where((id) => stations[id].activity > 0)
            .toList(growable: false),
        stations,
      );
      final weakRiseCount = possibleNearbyStationIds
          .where((id) => stations[id].ascend <= 1 && !stations[id].isActive)
          .length;
      final nearbyActiveNum =
          possibleNearbyStationIds.length - weakRiseCount / 2.0;

      final nearbyCount = nearbyStationIds.length.clamp(0, nearbyLength);
      final numThres = math.max(
        _minimumJointStations.toDouble(),
        niedStationCountThreshold(_sensitivity, nearbyCount),
      );
      var activityThres = niedActivityThreshold(_sensitivity, nearbyCount);

      if (nearbyActiveNum >= numThres) {
        final abnormalCandidates = nearbyStationIds
            .where((id) => !stations[id].isActive && stations[id].ascend > 2)
            .toList(growable: false);
        if (hasAbnormalStationPair(abnormalCandidates)) {
          activityThres *= 2;
        }
        final numActivity = nearbyActiveNum * (nearbyActiveNum + 1) / 2.0;
        var nearbyActivity = numActivity;
        for (final nearbyId in nearbyStationIds) {
          nearbyActivity += stations[nearbyId].activity;
        }
        if (nearbyActivity >= activityThres) {
          _chainActivate(index, activeStations, checkedStations);
        }
      }
    }

    if (!hadActiveGrid && activeStations.isNotEmpty) {
      final strongest = activeStations
          .map((id) => stations[id])
          .reduce((a, b) => a.kaLevel >= b.kaLevel ? a : b);
      _gridDecimal = [
        niedDetectionGridDecimalPart(strongest.coordinate.latitude),
        niedDetectionGridDecimalPart(strongest.coordinate.longitude),
      ];
    }

    for (final index in activeStations) {
      final station = stations[index];
      final jmaShindo = station.kaLevel >= 0
          ? JpShindoScale.jmaNumberFromKanameishiLevel(station.kaLevel)
          : -1;
      station.detectState = jmaShindo >= 4
          ? 6
          : jmaShindo >= 1
          ? 5
          : jmaShindo >= 0
          ? 1
          : 0;
      station.detectReason = 'kanameishi-chain';
      station.setActive(_handleStationExpired);
    }

    _refreshDetectionGrids();
    _checkShakeNotification();
  }

  Future<void> _processUpdateInBackground() async {
    final stations = _stations;
    if (stations == null || stations.isEmpty) return;
    _backgroundDetectionRunning = true;
    try {
      do {
        _backgroundDetectionPending = false;
        final currentStations = _stations;
        if (currentStations == null || currentStations.isEmpty) return;
        final signature = _lastStationSignature;
        try {
          final expireSeconds = await _backgroundDetectorInit;
          if (!_backgroundExpireApplied &&
              expireSeconds != null &&
              expireSeconds.isNotEmpty &&
              expireSeconds.length == currentStations.length) {
            for (var i = 0; i < currentStations.length; i++) {
              final expire = expireSeconds[i];
              currentStations[i]
                ..defaultExpireSeconds = expire
                ..expireSeconds = expire;
            }
            _backgroundExpireApplied = true;
          }
          if (signature != _lastStationSignature ||
              !identical(currentStations, _stations)) {
            continue;
          }

          for (final station in currentStations) {
            if (!station.isActive) {
              station.detectState = 0;
              station.detectReason = '';
            }
          }
          final result = await NiedBackgroundWorker.instance.detect(
            stations: [
              for (final station in currentStations)
                NiedDetectionInput(
                  kaLevel: station.kaLevel,
                  activity: station.activity,
                  ascend: station.ascend,
                  isActive: station.isActive,
                  continuousShindo: station.continuousShindo,
                  triggerStamp: station.triggerStamp,
                ),
            ],
            sensitivity: _sensitivity,
            hadActiveGrid: _gridCells.isNotEmpty,
          );
          if (result == null ||
              signature != _lastStationSignature ||
              !identical(currentStations, _stations)) {
            _processUpdateSync();
            continue;
          }

          final strongestIndex = result.strongestIndex;
          if (strongestIndex != null &&
              strongestIndex >= 0 &&
              strongestIndex < currentStations.length) {
            final strongest = currentStations[strongestIndex];
            _gridDecimal = [
              niedDetectionGridDecimalPart(strongest.coordinate.latitude),
              niedDetectionGridDecimalPart(strongest.coordinate.longitude),
            ];
          }
          for (final index in result.activeIndices) {
            if (index < 0 || index >= currentStations.length) continue;
            final station = currentStations[index];
            final jmaShindo = station.kaLevel >= 0
                ? JpShindoScale.jmaNumberFromKanameishiLevel(station.kaLevel)
                : -1;
            station.detectState = jmaShindo >= 4
                ? 6
                : jmaShindo >= 1
                ? 5
                : jmaShindo >= 0
                ? 1
                : 0;
            station.detectReason = 'kanameishi-chain';
            station.setActive(_handleStationExpired);
          }
          _refreshDetectionGrids();
          _checkShakeNotification();
        } catch (_) {
          _processUpdateSync();
        }
      } while (_backgroundDetectionPending);
    } finally {
      _backgroundDetectionRunning = false;
      if (_backgroundDetectionPending) {
        _backgroundDetectionPending = false;
        unawaited(_processUpdateInBackground());
      }
    }
  }

  void _buildAdjacency() {
    final stations = _stations;
    if (stations == null || stations.isEmpty) return;

    final n = stations.length;
    _adjStationIds = List.generate(n, (_) => <int>[]);
    _distMatrix = List.generate(n, (_) => List.filled(n, 0.0));
    final latLngs = stations.map((s) => s.coordinate).toList(growable: false);

    for (var i = 0; i < n; i++) {
      final distances = <({int id, double distance})>[];
      ({int id, double distance})? candidate;

      for (var j = 0; j < n; j++) {
        final distance = j < i
            ? _distMatrix[j][i]
            : j == i
            ? 0.0
            : _haversine(latLngs[i], latLngs[j]);
        _distMatrix[i][j] = distance;

        if (distance <= _denseNearbyKm) {
          distances.add((id: j, distance: distance));
        } else if (distance <= _sparseFallbackNearbyKm &&
            (candidate == null || distance <= candidate.distance)) {
          candidate = (id: j, distance: distance);
        }
      }

      if (distances.length <= 1 && candidate != null) {
        distances.add(candidate);
      }
      distances.sort((a, b) => a.distance.compareTo(b.distance));
      if (distances.length > nearbyLength) {
        distances.removeRange(nearbyLength, distances.length);
      }

      _adjStationIds[i] = distances.map((d) => d.id).toList(growable: false);
      stations[i]
        ..defaultExpireSeconds = NiedStation.kaExpireSeconds
        ..expireSeconds = NiedStation.kaExpireSeconds;
    }
  }

  void _chainActivate(
    int startIndex,
    Set<int> activeStations,
    Set<int> checkedStations,
  ) {
    final stations = _stations;
    if (stations == null) return;

    final pendingStations = <int>{startIndex};
    while (pendingStations.isNotEmpty) {
      final currentIndex = pendingStations.first;
      pendingStations.remove(currentIndex);
      checkedStations.add(currentIndex);

      final currentStation = stations[currentIndex];
      if (currentStation.activity > 0) {
        activeStations.add(currentIndex);
        final neighborIds = _dedupeStationIds(
          _adjStationIds[currentIndex]
              .where((id) => id >= 0 && id < stations.length)
              .toList(growable: false),
          stations,
        );
        for (final neighborIndex in neighborIds) {
          if (!checkedStations.contains(neighborIndex)) {
            pendingStations.add(neighborIndex);
          }
        }
      }
    }
  }

  void _refreshDetectionGrids() {
    final stations = _stations;
    if (stations == null) return;

    final next = <String, NiedDetectionGridCell>{};
    for (final station in stations.where((s) => s.isActive)) {
      // kanameishi-dev builds grids from every active station and then maps the
      // resulting max level to JMA shindo, so level<=7 must remain as a real
      // "震度0" detect grid instead of being dropped here.
      if (station.kaLevel < 0) continue;
      final lat = _sourceId == "palert"
          ? station.coordinate.latitude.floor() + 0.5
          : niedDetectionGridAxisCenter(
              niedDetectionGridAxisIndex(
                station.coordinate.latitude,
                _gridDecimal[0],
              ),
              _gridDecimal[0],
            );
      final lng = _sourceId == "palert"
          ? station.coordinate.longitude.floor() + 0.5
          : niedDetectionGridAxisCenter(
              niedDetectionGridAxisIndex(
                station.coordinate.longitude,
                _gridDecimal[1],
              ),
              _gridDecimal[1],
            );
      final key = '$lat,$lng';
      final existing = next[key];
      final level = existing == null || station.kaLevel > existing.level
          ? station.kaLevel
          : existing.level;
      next[key] = NiedDetectionGridCell(
        center: LatLng(lat, lng),
        level: level,
        shindo: (level + 0.5 - 7) / 2,
      );
    }

    _gridCells
      ..clear()
      ..addAll(next);
    if (_gridCells.isEmpty) {
      _gridDecimal = const [0.0, 0.0];
    }
  }

  void _emitDetectionSnapshot() {
    final stations = _stations;
    if (stations == null) return;

    final activeStations = stations.where((s) => s.isActive).toList();
    var maxDetectLevel = -1;
    var strong = 0;
    var weak = 0;
    var detected = 0;
    final entries = <DetectedStationEntry>[];

    for (final station in activeStations) {
      if (station.kaLevel > maxDetectLevel) {
        maxDetectLevel = station.kaLevel;
      }
      final jmaShindo = station.kaLevel >= 0
          ? JpShindoScale.jmaNumberFromKanameishiLevel(station.kaLevel)
          : -1;
      if (jmaShindo >= 4) strong++;
      if (jmaShindo >= 1 && jmaShindo <= 3) {
        detected++;
      } else if (jmaShindo == 0) {
        weak++;
      }
      entries.add(
        DetectedStationEntry(
          code: station.code,
          prefecture: station.prefecture,
          level: station.level,
          jmaShindo: jmaShindo,
          detectState: station.detectState,
          detectReason: station.detectReason,
        ),
      );
    }

    entries.sort((a, b) {
      final levelCmp = b.level.compareTo(a.level);
      if (levelCmp != 0) return levelCmp;
      return a.code.compareTo(b.code);
    });

    final maxShindo = maxDetectLevel >= 0
        ? JpShindoScale.jmaNumberFromKanameishiLevel(maxDetectLevel)
        : -1;
    // Formal detection should be governed by the detector itself rather than
    // by post-mapping display shindo thresholds.
    final stage = activeStations.isEmpty
        ? ShakeDetectStage.idle
        : strong > 0
        ? ShakeDetectStage.strong
        : detected > 0
        ? ShakeDetectStage.detected
        : ShakeDetectStage.weak;
    final observedAt =
        stations
            .map((s) => s.lastDataTime ?? s.lastUpdate)
            .whereType<DateTime>()
            .fold<DateTime?>(null, (latest, value) {
              if (latest == null || value.isAfter(latest)) {
                return value;
              }
              return latest;
            }) ??
        DateTime.now();
    final eventDetection = _legacyEventDetector.ingestLegacyState(
      stageName: stage.name,
      observedAt: observedAt,
      stationIds: entries.map((entry) => entry.code),
      maxIntensity: maxShindo,
      weakCount: weak,
      detectedCount: detected,
      strongCount: strong,
      metadata: {
        'legacy_stage': stage.name,
        'legacy_max_shindo': maxShindo,
        'legacy_grid_cell_count': _gridCells.length,
      },
    );
    final gridKey = _gridCells.entries
        .map((e) => '${e.key}:${e.value.level}')
        .join(',');
    final stationKey = entries
        .map((e) => '${e.code}:${e.level}:${e.jmaShindo}:${e.detectState}')
        .join(',');
    final key =
        '${stage.name}|${entries.length}|$strong|$maxShindo|$gridKey|$stationKey';
    if (key == _lastSnapshotKey) return;
    _lastSnapshotKey = key;

    final snapshot = ShakeDetectionSnapshot(
      stage: stage,
      weakCount: weak,
      detectedCount: detected,
      strongCount: strong,
      maxShindo: maxShindo,
      detectedStations: entries,
      gridCells: Map<String, NiedDetectionGridCell>.from(_gridCells),
    );
    if (_sourceId == 'nied') NiedReplayLogger.instance.logDetection(snapshot);
    onDetectionSnapshotChanged?.call(snapshot);
    onEventDetectionChanged?.call(eventDetection);
  }

  void _checkShakeNotification() {
    // A real input frame/periodic check already includes every expired hold.
    // Do not publish that same state again from a queued expiry refresh.
    _stationExpiryRefreshTimer?.cancel();
    _stationExpiryRefreshTimer = null;
    _refreshDetectionGrids();
    final currentMaxShindo = _currentMaxShindo();

    if (_alertGate.accept(currentMaxShindo)) {
      onShakeDetected?.call(currentMaxShindo);

      if (currentMaxShindo >= 1 && currentMaxShindo <= 3 && !_shake1Notified) {
        onNotification?.call('揺れを検出', '揺れに注意してください。');
        _shake1Notified = true;
      } else if (currentMaxShindo >= 4 && !_shake2Notified) {
        onNotification?.call('強い揺れを検出', '強い揺れに警戒してください。');
        _shake1Notified = true;
        _shake2Notified = true;
      }

      if (currentMaxShindo >= 1 && !_focused) {
        onFocusWindow?.call();
        _focused = true;
      }
    } else if (currentMaxShindo == -1 && _prevMaxShindo >= 0) {
      onShakeExpired?.call();
      _shake1Notified = false;
      _shake2Notified = false;
      _focused = false;
    }

    _prevMaxShindo = currentMaxShindo;
    _emitDetectionSnapshot();
  }

  int _currentMaxShindo() {
    final maxLevel = _gridCells.values.fold<int>(
      -1,
      (maxLevel, cell) => cell.level > maxLevel ? cell.level : maxLevel,
    );
    return maxLevel >= 0
        ? JpShindoScale.jmaNumberFromKanameishiLevel(maxLevel)
        : -1;
  }

  void _handleStationExpired() {
    // Station holds still expire individually at their original deadlines.
    // Publish their combined state once per short UI interval: otherwise a
    // burst of 100+ expired holds rebuilds/captures the entire station network
    // 100+ times while an EEW is recording. This is not a new observation.
    _stationExpiryRefreshTimer ??= Timer(const Duration(milliseconds: 16), () {
      _stationExpiryRefreshTimer = null;
      _checkShakeNotification();
    });
  }

  void _startExpireCheck() {
    if (_nativeOwner) return;
    if (_expireCheckTimer != null) return;
    _expireCheckTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_prevMaxShindo >= 0) {
        _checkShakeNotification();
      }
    });
  }

  List<int> _dedupeStationIds(
    List<int> stationIds,
    List<NiedStation> stations,
  ) {
    // KA treats every mapped station as an independent observation, even
    // when two stations sample neighboring GIF pixels.
    return stationIds;
  }

  double _haversine(LatLng a, LatLng b) {
    const r = 6371.0;
    final dLat = _toRad(b.latitude - a.latitude);
    final dLng = _toRad(b.longitude - a.longitude);
    final lat1Rad = _toRad(a.latitude);
    final lat2Rad = _toRad(b.latitude);
    final sinDLat = math.sin(dLat / 2);
    final sinDLng = math.sin(dLng / 2);
    final h =
        sinDLat * sinDLat +
        sinDLng * sinDLng * math.cos(lat1Rad) * math.cos(lat2Rad);
    return 2 * r * math.asin(math.sqrt(h));
  }

  double _toRad(double deg) => deg * 0.017453292519943295;
}
