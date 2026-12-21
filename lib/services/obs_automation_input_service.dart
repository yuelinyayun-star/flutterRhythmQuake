import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/event_detection/event_detection_models.dart';
import '../core/app_edition.dart';
import '../models/unified_quake_data.dart';
import '../models/tsunami_message.dart';
import 'native_obs_automation_policy.dart';

enum ObsAutomationInputKind { unifiedEvent, networkDetection, stationChange }

enum ObsAutomationInputFieldFamily { common, unified, station }

enum ObsAutomationInputValueType { text, number, boolean, choice }

class ObsAutomationInputFieldDefinition {
  const ObsAutomationInputFieldDefinition({
    required this.key,
    required this.label,
    required this.family,
    this.valueType = ObsAutomationInputValueType.text,
    this.options = const {},
  });

  final String key;
  final String label;
  final ObsAutomationInputFieldFamily family;
  final ObsAutomationInputValueType valueType;
  final Map<String, String> options;
}

const obsAutomationInputFields = <ObsAutomationInputFieldDefinition>[
  ObsAutomationInputFieldDefinition(
    key: 'inputKind',
    label: '输入类型',
    family: ObsAutomationInputFieldFamily.common,
    valueType: ObsAutomationInputValueType.choice,
    options: {
      'unifiedEvent': '统一 UI',
      'networkDetection': '台网检出',
      'stationChange': '单测站变化',
    },
  ),
  ObsAutomationInputFieldDefinition(
    key: 'phase',
    label: '输入阶段',
    family: ObsAutomationInputFieldFamily.common,
    valueType: ObsAutomationInputValueType.choice,
    options: {
      'added': '进入',
      'updated': '更新',
      'canceled': '取消',
      'removed': '结束或过期',
      'candidate': '候选',
      'confirmed': '确认',
      'enhanced': '增强',
      'strong': '强震',
      'weakened': '减弱',
      'ended': '结束或恢复',
      'rejected': '拒绝',
      'rising': '开始上升',
      'triggered': '首次触发',
      'intensityIncreased': '震度增强',
      'intensityDecreased': '震度减弱',
    },
  ),
  ObsAutomationInputFieldDefinition(
    key: 'occurredAt',
    label: '输入时间',
    family: ObsAutomationInputFieldFamily.common,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'eventId',
    label: '事件编号',
    family: ObsAutomationInputFieldFamily.common,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'network',
    label: '台网',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.choice,
    options: {
      'nied': 'NIED',
      'kma': 'KMA',
      'trem': 'TREM',
      'snet': 'S-Net',
      if (AppEdition.hasPAlertStations) 'palert': 'P-Alert',
      'fdsn': 'FDSN/SeedLink',
      'seisjs': 'Wolfx SeisJS',
    },
  ),
  ObsAutomationInputFieldDefinition(
    key: 'source',
    label: 'API 来源',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'agency',
    label: '发布机构',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.choice,
    options: {
      'jma': 'JMA',
      'cwa': 'CWA',
      'cea': 'CEA',
      'sichuan': '四川省地震局',
      'fujian': '福建省地震局',
      'chongqing': '重庆市地震局',
      if (AppEdition.hasIcl) 'icl': 'ICL',
      'kma': 'KMA',
      'shakeAlert': 'ShakeAlert',
      'sasmex': 'SASMEX（墨西哥）',
      if (AppEdition.hasGlobalQuake) 'globalQuake': 'GlobalQuake',
      'cenc': 'CENC',
      'usgs': 'USGS',
      'fssn': 'FSSN',
      'hko': 'HKO',
      'emsc': 'EMSC',
      'bcsf': 'BCSF',
      'gfz': 'GFZ',
      'usp': 'USP',
      'geonet': 'GeoNet',
      'bmkg': 'BMKG',
      'tmd': 'TMD',
      'ingv': 'INGV',
      'nrcan': 'NRCan',
      'mmd': 'MMD',
      'phivolcs': 'PHIVOLCS',
      'sgc': 'SGC',
      'ga': 'GA',
      'cenais': 'CENAIS',
      'gsras': 'GSRAS',
      'bgs': 'BGS',
      'ipma': 'IPMA',
      'ssn': 'SSN',
      'afad': 'AFAD',
      'sed': 'SED',
      'noa': 'NOA',
      'scsn': 'SCSN',
      'iag': 'IAG',
      'igp': 'IGP',
      'nepal': 'NEPAL',
      'ipgp': 'IPGP',
      'infp': 'INFP',
      'isc': 'ISC',
      'knmi': 'KNMI',
      'ncedc': 'NCEDC',
      'lmu': 'LMU',
      'koeri': 'KOERI',
      'csn': 'CSN',
      'igepn': 'IGEPN',
      'earlyEst': 'Early-est',
      'ningxia': '宁夏地震局',
      'guangxi': '广西地震局',
      'shanxi': '山西地震局',
      'beijing': '北京地震局',
      'yunnan': '云南地震局',
    },
  ),
  ObsAutomationInputFieldDefinition(
    key: 'reviewType',
    label: '测定类型',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.choice,
    options: {'automatic': '自动测定', 'reviewed': '正式测定'},
  ),
  ObsAutomationInputFieldDefinition(
    key: 'eventType',
    label: '事件类型',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.choice,
    options: {
      'eew': '地震预警',
      'earthquake': '地震信息',
      'tsunami': '海啸信息',
      'volcano': '火山信息',
      'ashfall': '降灰预报',
      'cmt': 'CMT',
    },
  ),
  ObsAutomationInputFieldDefinition(
    key: 'isEew',
    label: '是否 EEW',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.boolean,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'magnitude',
    label: '震级',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'estimatedIntensity',
    label: '最大震度/烈度',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'reportNumber',
    label: '报数',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'reportText',
    label: '报数/测定文字',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'title',
    label: '标题',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiTitle',
    label: 'UI 顶部标题',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiPrimaryText',
    label: 'UI 主文本',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiSecondaryText',
    label: 'UI 副文本',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiCompactSecondaryText',
    label: 'UI 紧凑副文本',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiTimeText',
    label: 'UI 时间',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiBadgeLabel',
    label: 'UI 徽章名称',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiBadgeValue',
    label: 'UI 徽章内容',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiApiTypeLabel',
    label: 'UI API 标识',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'uiNotificationBody',
    label: 'UI 完整文本',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'hypocenter',
    label: '震中名称',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'depth',
    label: '深度',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'latitude',
    label: '纬度',
    family: ObsAutomationInputFieldFamily.common,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'longitude',
    label: '经度',
    family: ObsAutomationInputFieldFamily.common,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'isFinal',
    label: '是否最终报',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.boolean,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'isCanceled',
    label: '是否取消报',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.boolean,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'isWarn',
    label: '是否警报',
    family: ObsAutomationInputFieldFamily.unified,
    valueType: ObsAutomationInputValueType.boolean,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'apiType',
    label: 'API 标识',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'originTime',
    label: '发震时间',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'reportTime',
    label: '发布时间',
    family: ObsAutomationInputFieldFamily.unified,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'stationId',
    label: '测站编号',
    family: ObsAutomationInputFieldFamily.station,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'stationName',
    label: '测站名称',
    family: ObsAutomationInputFieldFamily.station,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'currentStationIntensity',
    label: '当前测站震度',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'currentStationRawIntensity',
    label: '当前测站原始烈度',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'previousStationIntensity',
    label: '上一测站震度',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'previousStationRawIntensity',
    label: '上一测站原始烈度',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'detectedStationCount',
    label: '检出测站数',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'networkMaxIntensity',
    label: '台网最大震度',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
  ObsAutomationInputFieldDefinition(
    key: 'networkMaxRawIntensity',
    label: '台网原始最大烈度',
    family: ObsAutomationInputFieldFamily.station,
    valueType: ObsAutomationInputValueType.number,
  ),
];

enum ObsUnifiedEventPhase { added, updated, canceled, removed }

enum ObsNetworkDetectionPhase {
  candidate,
  confirmed,
  enhanced,
  strong,
  weakened,
  ended,
  rejected,
}

enum ObsStationChangePhase {
  rising,
  triggered,
  strong,
  intensityIncreased,
  intensityDecreased,
  ended,
}

class ObsStationInputSample {
  const ObsStationInputSample({
    required this.stationId,
    required this.stationName,
    required this.active,
    required this.intensityLevel,
    required this.observedAt,
    this.intensity,
    this.latitude,
    this.longitude,
    this.rising = false,
    this.strong = false,
  });

  final String stationId;
  final String stationName;
  final bool active;
  final int intensityLevel;
  final double? intensity;
  final double? latitude;
  final double? longitude;
  final DateTime observedAt;
  final bool rising;
  final bool strong;
}

class ObsAutomationInputEvent {
  const ObsAutomationInputEvent._({
    required this.kind,
    required this.occurredAt,
    this.unifiedPhase,
    this.unifiedEvent,
    this.tsunamiEvent,
    this.network,
    this.networkPhase,
    this.stationPhase,
    this.stationId,
    this.stationName,
    this.previousIntensityLevel,
    this.intensityLevel,
    this.previousIntensity,
    this.intensity,
    this.latitude,
    this.longitude,
    this.detectedStationCount,
    this.maxIntensity,
    this.eventId,
  });

  factory ObsAutomationInputEvent.unified({
    required ObsUnifiedEventPhase phase,
    required UnifiedQuakeData event,
    DateTime? occurredAt,
  }) {
    return ObsAutomationInputEvent._(
      kind: ObsAutomationInputKind.unifiedEvent,
      occurredAt: occurredAt ?? DateTime.now(),
      unifiedPhase: phase,
      unifiedEvent: event,
      eventId: event.eventId,
    );
  }

  /// OBS-only projection of an accepted receipt. The provider still updates
  /// all existing tsunami list/map entries using the unchanged original model.
  factory ObsAutomationInputEvent.tsunami(TsunamiMessage message) {
    final view = NativeObsAutomationPolicy.tsunamiProjection({
      'source': message.source.name,
      'id': message.id,
      'eventId': message.eventId,
      'originTime': message.originTime,
      'reportTime': message.reportTime,
      'timeZone': message.timeZone,
      'epicenterLat': message.epicenterLat,
      'epicenterLng': message.epicenterLng,
      'magnitude': message.magnitude,
      'depth': message.depth,
    });
    DateTime? instant(String field) => view[field] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            (view[field] as num).toInt(),
            isUtc: true,
          );
    return ObsAutomationInputEvent._(
      kind: ObsAutomationInputKind.unifiedEvent,
      occurredAt: DateTime.now(),
      unifiedPhase: ObsUnifiedEventPhase.updated,
      tsunamiEvent: message,
      eventId: view['eventId'] as String,
      unifiedEvent: UnifiedQuakeData(
        source: view['source'] as String,
        origin: -2,
        eventId: view['eventId'] as String,
        isEew: false,
        timeZone: 0,
        titleText: message.titleText.isEmpty
            ? message.title
            : message.titleText,
        reportNumText: message.reportNumber?.toString() ?? '',
        useShindo: false,
        maxIntensity: '-',
        className: message.className,
        hypocenter: message.epicenterName,
        originTime: instant('originUtcMs'),
        reportTime: instant('reportUtcMs'),
        lat: (view['latitude'] as num?)?.toDouble(),
        lng: (view['longitude'] as num?)?.toDouble(),
        magnitude: (view['magnitude'] as num?)?.toDouble() ?? -1,
        depth: (view['depth'] as num?)?.toDouble() ?? -1,
        sourcePayload: message.sourcePayload,
      ),
    );
  }

  factory ObsAutomationInputEvent.networkDetection({
    required String network,
    required ObsNetworkDetectionPhase phase,
    required DateTime occurredAt,
    String? eventId,
    int? detectedStationCount,
    int? maxIntensity,
  }) {
    return ObsAutomationInputEvent._(
      kind: ObsAutomationInputKind.networkDetection,
      occurredAt: occurredAt,
      network: network,
      networkPhase: phase,
      eventId: eventId,
      detectedStationCount: detectedStationCount,
      maxIntensity: maxIntensity,
    );
  }

  factory ObsAutomationInputEvent.stationChange({
    required String network,
    required ObsStationChangePhase phase,
    required ObsStationInputSample current,
    ObsStationInputSample? previous,
  }) {
    return ObsAutomationInputEvent._(
      kind: ObsAutomationInputKind.stationChange,
      occurredAt: current.observedAt,
      network: network,
      stationPhase: phase,
      stationId: current.stationId,
      stationName: current.stationName,
      previousIntensityLevel: previous?.intensityLevel,
      intensityLevel: current.intensityLevel,
      previousIntensity: previous?.intensity,
      intensity: current.intensity,
      latitude: current.latitude,
      longitude: current.longitude,
    );
  }

  final ObsAutomationInputKind kind;
  final DateTime occurredAt;
  final ObsUnifiedEventPhase? unifiedPhase;
  final UnifiedQuakeData? unifiedEvent;
  final TsunamiMessage? tsunamiEvent;
  final String? network;
  final ObsNetworkDetectionPhase? networkPhase;
  final ObsStationChangePhase? stationPhase;
  final String? stationId;
  final String? stationName;
  final int? previousIntensityLevel;
  final int? intensityLevel;
  final double? previousIntensity;
  final double? intensity;
  final double? latitude;
  final double? longitude;
  final int? detectedStationCount;
  final int? maxIntensity;
  final String? eventId;
}

class ObsAutomationInputService {
  ObsAutomationInputService._(
    this._useRustNetworkInput, [
    this._useRustStationDebounce = false,
    this._stationTestClock,
    this._useRustStationEdges = false,
  ]) {
    _controller = StreamController<ObsAutomationInputEvent>.broadcast(
      sync: true,
      onCancel: _clearTrackingWhenUnused,
    );
  }

  static final ObsAutomationInputService _instance =
      ObsAutomationInputService._(
        NativeObsAutomationPolicy.windowsNetworkInput &&
            const bool.fromEnvironment(
              'RQ_WINDOWS_OBS_RUST_NETWORK_INPUT',
              defaultValue: true,
            ),
        NativeObsAutomationPolicy.windowsNetworkInput &&
            const bool.fromEnvironment(
              'RQ_WINDOWS_OBS_RUST_STATION_DEBOUNCE',
              defaultValue: true,
            ),
        null,
        NativeObsAutomationPolicy.windowsNetworkInput &&
            const bool.fromEnvironment(
              'RQ_WINDOWS_OBS_RUST_STATION_EDGES',
              defaultValue: true,
            ),
      );

  factory ObsAutomationInputService() => _instance;

  /// Runs the same stream entry independently for a functional reference.
  ObsAutomationInputService.forNetworkInputTest(bool useRust) : this._(useRust);

  @visibleForTesting
  ObsAutomationInputService.forStationDebounceTest(
    bool useRust,
    int Function() clock,
  ) : this._(false, useRust, clock);

  @visibleForTesting
  ObsAutomationInputService.forStationEdgesTest(
    bool useRust,
    int Function() clock,
  ) : this._(false, true, clock, useRust);

  final bool _useRustStationEdges;
  final Map<int, ObsStationInputSample> _stationSamples = {};
  int _stationSampleToken = 0;
  Object? _stationEdgeFailure;

  @visibleForTesting
  Object? get stationEdgeFailure => _stationEdgeFailure;

  int _openRustStationInput() => _rustStationDebounceSession ??=
      NativeObsAutomationPolicy.programRequest({
            'op': 'openInputStationDebounceV1',
          })?['id']
          as int? ??
      (throw StateError('Rust OBS station capability unavailable'));

  void _rustStationEdges(
    String network,
    String operation, {
    Iterable<ObsStationInputSample>? samples,
    ObsStationInputSample? sample,
  }) {
    if (_stationEdgeFailure != null ||
        (samples == null &&
            sample == null &&
            _rustStationDebounceSession == null)) {
      return;
    }
    Map<String, Object> bind(ObsStationInputSample value) {
      final token = ++_stationSampleToken;
      _stationSamples[token] = value;
      return {
        'key': value.stationId.codeUnits,
        'token': token,
        'level': value.intensityLevel,
        'active': value.active,
        'rising': value.rising,
        'strong': value.strong,
      };
    }

    late final List<
      ({
        ObsStationChangePhase phase,
        ObsStationInputSample? current,
        ObsStationInputSample? prior,
      })
    >
    rows;
    try {
      final reply = NativeObsAutomationPolicy.programRequest({
        'op': 'stepGlobalQuakeRunnerV1',
        'id': _openRustStationInput(),
        'step': {
          'op': operation,
          'network': network.codeUnits,
          if (samples != null)
            'samples': samples.map(bind).toList(growable: false),
          if (sample != null) 'sample': bind(sample),
        },
      });
      if (reply == null || !reply.containsKey('edges')) {
        throw StateError('Rust OBS station edges unavailable');
      }
      ObsStationInputSample? payload(Object? token) => token == null
          ? null
          : _stationSamples[token] ??
                (throw StateError('Missing OBS station sample token'));
      rows = [
        for (final row in (reply['edges'] as List).cast<Map>())
          (
            phase: ObsStationChangePhase.values.byName(row['phase'] as String),
            current: payload(row['current']),
            prior: payload(row['previous']),
          ),
      ];
      for (final retired in (reply['retired'] as List).cast<int>()) {
        _stationSamples.remove(retired);
      }
    } catch (failure) {
      _stationEdgeFailure = failure;
      _stationSamples.clear();
      debugPrint('[OBS] immediate station input unavailable: $failure');
      return;
    }
    for (final row in rows) {
      final current = row.current ?? _endedStationSample(row.prior!);
      final event = ObsAutomationInputEvent.stationChange(
        network: network,
        phase: row.phase,
        current: current,
        previous: row.prior,
      );
      switch (row.phase) {
        case ObsStationChangePhase.intensityIncreased:
        case ObsStationChangePhase.intensityDecreased:
          _queueStationIntensity(network, current, event);
        default:
          _publishStationLifecycle(event);
      }
    }
  }

  final bool _useRustStationDebounce;
  final int Function()? _stationTestClock;
  late final Stopwatch _stationClock = Stopwatch()..start();
  int get _stationNow =>
      _stationTestClock?.call() ?? _stationClock.elapsedMicroseconds;
  int? _rustStationDebounceSession;
  Object? _stationDebounceFailure;
  int _stationToken = 0;
  final Map<int, ObsAutomationInputEvent> _stationPayloads = {};

  @visibleForTesting
  bool get hasRustStationDebounceSession => _rustStationDebounceSession != null;

  @visibleForTesting
  Object? get stationDebounceFailure => _stationDebounceFailure;

  void _rustStationDebounce(
    String operation, {
    String? key,
    ObsAutomationInputEvent? event,
  }) {
    if (_stationDebounceFailure != null) return;
    if (event == null && _rustStationDebounceSession == null) return;
    late final List<ObsAutomationInputEvent> events;
    try {
      final id = _openRustStationInput();
      final token = event == null ? null : ++_stationToken;
      if (token != null) _stationPayloads[token] = event!;
      final reply = NativeObsAutomationPolicy.programRequest({
        'op': 'stepGlobalQuakeRunnerV1',
        'id': id,
        'step': {
          'op': operation,
          'nowUs': _stationNow,
          if (key != null) 'key': key.codeUnits,
          'token': ?token,
        },
      });
      if (reply == null) {
        throw StateError('Rust OBS station debounce did not reply');
      }
      for (final revoked in (reply['removed'] as List).cast<int>()) {
        _stationPayloads.remove(revoked);
      }
      events = <ObsAutomationInputEvent>[
        for (final selected in (reply['emitted'] as List).cast<int>())
          _stationPayloads.remove(selected) ??
              (throw StateError('Missing OBS station event token')),
      ];
      final deadline = reply['deadlineUs'] as int?;
      if (deadline != null && _stationIntensityFlushTimer == null) {
        final remaining = deadline - _stationNow;
        _stationIntensityFlushTimer = Timer(
          Duration(microseconds: remaining > 0 ? remaining : 0),
          _flushStationIntensityChanges,
        );
      }
    } catch (failure) {
      _stationDebounceFailure = failure;
      _stationPayloads.clear();
      _stationIntensityFlushTimer?.cancel();
      _stationIntensityFlushTimer = null;
      debugPrint('[OBS] delayed station input unavailable: $failure');
      return;
    }
    if (hasListeners) {
      for (final event in events) {
        _controller.add(event);
      }
    }
  }

  void _closeRustStationDebounce() {
    final id = _rustStationDebounceSession;
    _rustStationDebounceSession = null;
    _stationDebounceFailure = null;
    _stationEdgeFailure = null;
    _stationSamples.clear();
    _stationPayloads.clear();
    if (id == null) return;
    try {
      NativeObsAutomationPolicy.programRequest({
        'op': 'closeGlobalQuakeRunnerV1',
        'id': id,
      });
    } catch (failure) {
      debugPrint('[OBS] closing station debounce failed: $failure');
    }
  }

  final bool _useRustNetworkInput;
  int? _rustNetworkInputSession;
  Object? _networkInputFailure;

  Object? get networkInputFailure => _networkInputFailure;

  @visibleForTesting
  bool get hasRustNetworkSession => _rustNetworkInputSession != null;

  ObsNetworkDetectionPhase? _rustNetworkEdge(
    String network,
    String operation, [
    Map<String, Object?> parameters = const {},
  ]) {
    if (_networkInputFailure != null) return null;
    try {
      final id = _rustNetworkInputSession ??=
          NativeObsAutomationPolicy.programRequest({
                'op': 'openInputNetworkV1',
              })?['id']
              as int? ??
          (throw StateError('Rust OBS network input capability unavailable'));
      final reply = NativeObsAutomationPolicy.programRequest({
        'op': 'stepGlobalQuakeRunnerV1',
        'id': id,
        'step': {'op': operation, 'network': network.codeUnits, ...parameters},
      });
      if (reply == null || !reply.containsKey('phase')) {
        throw StateError('Rust OBS network input did not reply');
      }
      final name = reply['phase'];
      return name == null
          ? null
          : ObsNetworkDetectionPhase.values.byName(name as String);
    } catch (failure) {
      _networkInputFailure = failure;
      // This only disables network inputs; the recorder/station stream stays live.
      debugPrint('[OBS] network input unavailable: $failure');
      return null;
    }
  }

  void _closeRustNetworkInput() {
    final id = _rustNetworkInputSession;
    _rustNetworkInputSession = null;
    _networkInputFailure = null;
    if (id == null) return;
    try {
      NativeObsAutomationPolicy.programRequest({
        'op': 'closeGlobalQuakeRunnerV1',
        'id': id,
      });
    } catch (failure) {
      debugPrint('[OBS] closing network input failed: $failure');
    }
  }

  late final StreamController<ObsAutomationInputEvent> _controller;
  final Map<String, Map<String, ObsStationInputSample>> _stationStates = {};
  final Map<String, EventDetection> _networkDetections = {};
  final Map<String, int> _legacyNetworkMaxIntensity = {};
  final Map<String, ObsAutomationInputEvent> _pendingStationIntensity = {};
  Timer? _stationIntensityFlushTimer;

  Stream<ObsAutomationInputEvent> get events => _controller.stream;
  bool get hasListeners => _controller.hasListener;

  void emitUnifiedEvent(UnifiedQuakeData event, ObsUnifiedEventPhase phase) {
    if (!hasListeners) return;
    _controller.add(
      ObsAutomationInputEvent.unified(phase: phase, event: event),
    );
  }

  void emitTsunamiEvent(TsunamiMessage message) {
    if (!hasListeners || message.isInitialSnapshot) return;
    _controller.add(ObsAutomationInputEvent.tsunami(message));
  }

  void ingestEventDetection(String network, EventDetection detection) {
    if (!hasListeners) return;
    final normalizedNetwork = _normalizeNetwork(network);
    final ObsNetworkDetectionPhase? phase;
    if (_useRustNetworkInput) {
      phase = _rustNetworkEdge(normalizedNetwork, 'hostNetworkInputV1', {
        'max': detection.maxIntensity,
        'state': detection.state.name,
        'count': detection.memberStationIds.length,
        'active': detection.hasActiveEvent,
      });
    } else {
      final previous = _networkDetections[normalizedNetwork];
      _networkDetections[normalizedNetwork] = detection;
      phase = _networkPhaseFor(detection, previous);
    }
    if (phase == null) return;
    _controller.add(
      ObsAutomationInputEvent.networkDetection(
        network: normalizedNetwork,
        phase: phase,
        occurredAt: detection.observedAt,
        eventId: detection.eventId,
        detectedStationCount: detection.memberStationIds.length,
        maxIntensity: detection.maxIntensity,
      ),
    );
  }

  void ingestLegacyNetworkDetection({
    required String network,
    required int maxIntensity,
    required DateTime observedAt,
  }) {
    if (!hasListeners) return;
    final normalizedNetwork = _normalizeNetwork(network);
    final phase = _useRustNetworkInput
        ? _rustNetworkEdge(normalizedNetwork, 'hostLegacyNetworkInputV1', {
            'max': maxIntensity,
          })
        : _legacyNetworkPhase(normalizedNetwork, maxIntensity);
    if (phase == null) return;
    _controller.add(
      ObsAutomationInputEvent.networkDetection(
        network: normalizedNetwork,
        phase: phase,
        occurredAt: observedAt,
        maxIntensity: maxIntensity,
      ),
    );
  }

  ObsNetworkDetectionPhase? _legacyNetworkPhase(
    String network,
    int maxIntensity,
  ) {
    final previous = _legacyNetworkMaxIntensity[network];
    _legacyNetworkMaxIntensity[network] = maxIntensity;
    return previous == null
        ? (maxIntensity >= 4
              ? ObsNetworkDetectionPhase.strong
              : ObsNetworkDetectionPhase.confirmed)
        : maxIntensity >= 4 && previous < 4
        ? ObsNetworkDetectionPhase.strong
        : maxIntensity > previous
        ? ObsNetworkDetectionPhase.enhanced
        : maxIntensity < previous
        ? ObsNetworkDetectionPhase.weakened
        : null;
  }

  void endLegacyNetworkDetection({
    required String network,
    required DateTime observedAt,
  }) {
    if (!hasListeners) return;
    final normalizedNetwork = _normalizeNetwork(network);
    if (_useRustNetworkInput) {
      if (_rustNetworkEdge(normalizedNetwork, 'hostLegacyNetworkEndV1') ==
          null) {
        return;
      }
    } else if (_legacyNetworkMaxIntensity.remove(normalizedNetwork) == null) {
      return;
    }
    _controller.add(
      ObsAutomationInputEvent.networkDetection(
        network: normalizedNetwork,
        phase: ObsNetworkDetectionPhase.ended,
        occurredAt: observedAt,
      ),
    );
  }

  void ingestStationSnapshot(
    String network,
    Iterable<ObsStationInputSample> samples,
  ) {
    if (!hasListeners) return;
    final normalizedNetwork = _normalizeNetwork(network);
    if (_useRustStationEdges) {
      _rustStationEdges(
        normalizedNetwork,
        'hostStationSnapshotV1',
        samples: samples,
      );
      return;
    }
    final current = <String, ObsStationInputSample>{};
    for (final sample in samples) {
      current[sample.stationId] = sample;
    }

    final previous = _stationStates[normalizedNetwork];
    _stationStates[normalizedNetwork] = current;
    if (previous == null) return;

    for (final entry in current.entries) {
      final oldSample = previous[entry.key];
      if (oldSample == null) {
        if (entry.value.active) {
          _publishStationLifecycle(
            ObsAutomationInputEvent.stationChange(
              network: normalizedNetwork,
              phase: entry.value.strong
                  ? ObsStationChangePhase.strong
                  : entry.value.rising
                  ? ObsStationChangePhase.rising
                  : ObsStationChangePhase.triggered,
              current: entry.value,
            ),
          );
        }
        continue;
      }
      _emitStationEdge(normalizedNetwork, oldSample, entry.value);
    }

    for (final entry in previous.entries) {
      if (current.containsKey(entry.key) || !entry.value.active) continue;
      final ended = _endedStationSample(entry.value);
      _publishStationLifecycle(
        ObsAutomationInputEvent.stationChange(
          network: normalizedNetwork,
          phase: ObsStationChangePhase.ended,
          current: ended,
          previous: entry.value,
        ),
      );
    }
  }

  ObsStationInputSample _endedStationSample(ObsStationInputSample previous) =>
      ObsStationInputSample(
        stationId: previous.stationId,
        stationName: previous.stationName,
        active: false,
        intensityLevel: -1,
        latitude: previous.latitude,
        longitude: previous.longitude,
        observedAt: DateTime.now(),
      );

  void ingestStationSample(String network, ObsStationInputSample sample) {
    if (!hasListeners) return;
    final normalizedNetwork = _normalizeNetwork(network);
    if (_useRustStationEdges) {
      _rustStationEdges(
        normalizedNetwork,
        'hostStationSampleV1',
        sample: sample,
      );
      return;
    }
    final states = _stationStates.putIfAbsent(
      normalizedNetwork,
      () => <String, ObsStationInputSample>{},
    );
    final previous = states[sample.stationId];
    states[sample.stationId] = sample;
    if (previous == null) return;
    _emitStationEdge(normalizedNetwork, previous, sample);
  }

  void clearStationNetwork(String network) {
    final normalizedNetwork = _normalizeNetwork(network);
    if (_useRustStationEdges) {
      _rustStationEdges(normalizedNetwork, 'hostStationClearV1');
    } else {
      _stationStates.remove(normalizedNetwork);
    }
    if (_useRustNetworkInput) {
      if (_rustNetworkInputSession != null) {
        _rustNetworkEdge(normalizedNetwork, 'hostNetworkClearV1');
      }
    } else {
      _legacyNetworkMaxIntensity.remove(normalizedNetwork);
      _networkDetections.remove(normalizedNetwork);
    }
    if (_useRustStationDebounce) {
      _rustStationDebounce(
        'hostStationDebounceClearV1',
        key: '$normalizedNetwork:',
      );
    } else {
      _pendingStationIntensity.removeWhere(
        (key, _) => key.startsWith('$normalizedNetwork:'),
      );
    }
  }

  void _emitStationEdge(
    String network,
    ObsStationInputSample previous,
    ObsStationInputSample current,
  ) {
    if (!previous.active && current.active) {
      _publishStationLifecycle(
        ObsAutomationInputEvent.stationChange(
          network: network,
          phase: current.strong
              ? ObsStationChangePhase.strong
              : current.rising
              ? ObsStationChangePhase.rising
              : ObsStationChangePhase.triggered,
          current: current,
          previous: previous,
        ),
      );
      return;
    }
    if (previous.active && !current.active) {
      _publishStationLifecycle(
        ObsAutomationInputEvent.stationChange(
          network: network,
          phase: ObsStationChangePhase.ended,
          current: current,
          previous: previous,
        ),
      );
      return;
    }
    if (!current.active) return;
    if (!previous.strong && current.strong) {
      _publishStationLifecycle(
        ObsAutomationInputEvent.stationChange(
          network: network,
          phase: ObsStationChangePhase.strong,
          current: current,
          previous: previous,
        ),
      );
      return;
    }
    if (current.intensityLevel == previous.intensityLevel) return;
    final phase = current.intensityLevel > previous.intensityLevel
        ? ObsStationChangePhase.intensityIncreased
        : ObsStationChangePhase.intensityDecreased;
    final event = ObsAutomationInputEvent.stationChange(
      network: network,
      phase: phase,
      current: current,
      previous: previous,
    );
    _queueStationIntensity(network, current, event);
  }

  void _queueStationIntensity(
    String network,
    ObsStationInputSample current,
    ObsAutomationInputEvent event,
  ) {
    final key = '$network:${current.stationId}';
    if (_useRustStationDebounce) {
      _rustStationDebounce(
        'hostStationDebounceQueueV1',
        key: key,
        event: event,
      );
      return;
    }
    _pendingStationIntensity[key] = event;
    _stationIntensityFlushTimer ??= Timer(
      const Duration(milliseconds: 500),
      _flushStationIntensityChanges,
    );
  }

  void _publishStationLifecycle(ObsAutomationInputEvent event) {
    final key = '${event.network}:${event.stationId}';
    if (_useRustStationDebounce) {
      _rustStationDebounce('hostStationDebounceDropV1', key: key);
    } else {
      _pendingStationIntensity.remove(key);
    }
    _controller.add(event);
  }

  void _flushStationIntensityChanges() {
    _stationIntensityFlushTimer = null;
    if (_useRustStationDebounce) {
      _rustStationDebounce('hostStationDebounceFlushV1');
      return;
    }
    if (!hasListeners) {
      _pendingStationIntensity.clear();
      return;
    }
    final pending = _pendingStationIntensity.values.toList(growable: false);
    _pendingStationIntensity.clear();
    for (final event in pending) {
      _controller.add(event);
    }
  }

  ObsNetworkDetectionPhase? _networkPhaseFor(
    EventDetection current,
    EventDetection? previous,
  ) {
    final direct = switch (current.state) {
      EventDetectionState.candidate => ObsNetworkDetectionPhase.candidate,
      EventDetectionState.confirmed => ObsNetworkDetectionPhase.confirmed,
      EventDetectionState.strong => ObsNetworkDetectionPhase.strong,
      EventDetectionState.ended => ObsNetworkDetectionPhase.ended,
      EventDetectionState.rejected => ObsNetworkDetectionPhase.rejected,
      EventDetectionState.idle => null,
    };
    if (previous == null || previous.state != current.state) return direct;
    if (!current.hasActiveEvent) return null;
    if (current.maxIntensity > previous.maxIntensity ||
        current.memberStationIds.length > previous.memberStationIds.length) {
      return ObsNetworkDetectionPhase.enhanced;
    }
    if (current.maxIntensity < previous.maxIntensity ||
        current.memberStationIds.length < previous.memberStationIds.length) {
      return ObsNetworkDetectionPhase.weakened;
    }
    return null;
  }

  String _normalizeNetwork(String network) => network.trim().toLowerCase();

  void _clearTrackingWhenUnused() {
    if (hasListeners) return;
    _stationIntensityFlushTimer?.cancel();
    _stationIntensityFlushTimer = null;
    _stationStates.clear();
    _closeRustNetworkInput();
    _closeRustStationDebounce();
    _networkDetections.clear();
    _legacyNetworkMaxIntensity.clear();
    _pendingStationIntensity.clear();
  }

  void resetForTest() {
    _stationIntensityFlushTimer?.cancel();
    _stationIntensityFlushTimer = null;
    _stationStates.clear();
    _closeRustNetworkInput();
    _closeRustStationDebounce();
    _networkDetections.clear();
    _legacyNetworkMaxIntensity.clear();
    _pendingStationIntensity.clear();
  }
}
