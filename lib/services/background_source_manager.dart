import 'dart:async';
import 'dart:isolate' show TransferableTypedData, ReceivePort;

import '../core/platform_info.dart';

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb, FlutterError, FlutterErrorDetails, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/quake_message.dart';
import '../models/station_history_frame.dart';
import '../models/snet_station.dart';
import 'sources/shindo_color_util.dart';
import 'station_history_capture.dart';
import '../core/app_edition.dart';
import '../core/background_api.dart';
import '../core/background_station_connection.dart';
import '../models/cenc_ir_data.dart';
import '../models/weather_alarm.dart';
import '../models/unified_quake_data.dart';
import '../models/tsunami_message.dart';
import '../models/source_status.dart';
import 'background_event_processor.dart';
import 'background_api_connections.dart';
import 'background_source_reload_plan.dart';
import 'edition_source_start.dart';
import '../core/mobile_weather_layers.dart';
import 'weather_map_source_requests.dart';
import 'epicenter_region_service.dart';
import 'location_service.dart';
import 'jian_auth_service.dart';
import 'ntp_service.dart';
import 'quake_event_adapter.dart';
import 'sources/emsc_eqlist_service.dart';
import 'sources/eqlist/cwa_eqlist_service.dart';
import 'sources/eqlist/cenc_eqlist_service.dart';
import 'sources/eqlist/jma_eqlist_service.dart';
import 'sources/global_quake_service.dart';
import 'sources/jian_icl_service.dart';
import 'sources/chinaeew_icl_service.dart';
import 'sources/mock_input_service.dart';
import 'sources/nowquake_cenc_intensity_service.dart';
import 'sources/p2pquake_service.dart';
import 'sources/source_manager.dart';
import 'sources/usgs_eqlist_service.dart';
import 'sources/wolfx_service.dart';
import 'hosted_source_lists.dart';
import 'sources/whews_service.dart';
import 'sources/jian_service.dart';
import 'sources/sasmex_service.dart';
import 'sources/kma_pews_eew_service.dart';
import 'sources/rhythm_jma_service.dart';
import 'sources/jian_station_service.dart';
import 'foreground_station_payload.dart';
import 'debug/map_drag_trace.dart';
import 'sources/nied_realtime_pipeline.dart';
import 'sources/nied_source_station_frame.dart';
import 'sources/hosted_nied_archive_queue.dart';
import 'sources/native_nied_hosted_archive_route.dart';
import 'sources/cwa_station_service.dart';
import 'sources/kma_monitor.dart';
import 'sources/hosted_station_source_worker.dart';
import 'sources/lmoni_image_service.dart';
import 'sources/nied_monitor.dart';
import 'sources/nied_background_worker.dart';
import 'sources/nied_yahoo_service.dart';
import 'sources/hosted_yahoo_source_worker.dart';
import 'sources/palert_service.dart';
import 'sources/native_station_runtime.dart';
import 'sources/seisjs_service.dart';
import 'sources/snet_service.dart';
import 'sources/whews_station_service.dart';
import 'sources/whews_socket_client.dart';
import 'sources/hosted_aux_parse.dart';
import 'sources/cenc_cmt_service.dart';
import 'sources/usgs_cmt_service.dart';
import 'sources/jma_cmt_service.dart';
import 'sources/fnet_cmt_service.dart';
import 'sources/hinet_aqua_cmt_service.dart';
import 'sources/lpgm_monitor_service.dart';
import 'sources/fdsn_station_service.dart';
import 'sources/fdsn_motion_service.dart';
import 'sources/fdsn_source_catalog.dart';
import 'sources/fan_radar_service.dart';
import 'sources/fan_satellite_cloud_service.dart';
import 'sources/jma_radar_service.dart';
import 'sources/jma_satellite_cloud_service.dart';
import 'sources/nsmc_satellite_cloud_service.dart';
import 'sources/jma_volcano_map_service.dart';
import 'sources/typhoon_service.dart';
import 'sources/cma_local_weather_service.dart';
import 'sources/jma_local_weather_service.dart';
import 'sources/jma_lpgm_service.dart';
import 'sources/jma_megaquake_advisory_service.dart';
import 'sources/china_weather_alert_service.dart';
import '../core/local_weather_region.dart';

final List<StreamSubscription> _backgroundSubscriptions = [];
final List<Timer> _backgroundTimers = [];
SourceManager? _backgroundManager;
BackgroundEventProcessor? _backgroundEventProcessor;
BackgroundApiConnections? _backgroundApiConnections;
bool get backgroundSourcesStarted =>
    _backgroundManager?.isStarted == true && _backgroundApiConnections != null;

void setBackgroundJmaVolcanoPushEnabled(bool enabled) {
  _backgroundEventProcessor?.jmaVolcanoPushEnabled = enabled;
  _backgroundSettings?[BackgroundEventProcessor
          .jmaVolcanoPushEnabledPreferenceKey] =
      enabled;
}

void reloadBackgroundJianCredentials() {
  _backgroundApiConnections?.forgetReadiness(BackgroundApi.jian);
  _backgroundManager?.getSource<JianService>()?.reloadCredentials();
}

/// Update only the selected aggregate connection; leave station owners alive.
void setBackgroundAggregateDefaultServer(String source, int index) {
  if (source == JianService.sourceName) {
    if (index < 0 || index >= JianService.serverOptions.length) return;
    _backgroundApiConnections?.forgetReadiness(BackgroundApi.jian);
    _backgroundManager?.getSource<JianService>()?.setDefaultServerIndex(index);
    _backgroundSettings?[JianService.defaultServerPreferenceKey] = index;
  } else if (source == 'WHEWS') {
    if (index < 0 || index >= WhewsService.serverOptions.length) return;
    _backgroundApiConnections?.forgetReadiness(BackgroundApi.whews);
    _backgroundManager?.getSource<WhewsService>()?.setDefaultServerIndex(index);
    _backgroundSettings?[WhewsService.defaultServerPreferenceKey] = index;
  }
}

SourceStatusUpdate? backgroundJianStatus() {
  final jian = _backgroundManager?.getSource<JianService>();
  return jian == null
      ? null
      : SourceStatusUpdate(
          jian.name,
          jian.connectionStatus,
          authenticationStatus: jian.authenticationStatus,
          credentialInfo: jian.credentialInfo,
        );
}

ReceivePort? _backgroundCatalogueEvents;
UsgsEqlistService? _backgroundOfficialUsgs;
EmscEqlistService? _backgroundOfficialEmsc;
CwaEqlistService? _backgroundOfficialCwa;
CencEqlistService? _backgroundOfficialCenc;
JmaEqlistService? _backgroundOfficialJma;
Timer? _backgroundSeenStatePersistTimer;
final List<StreamSubscription<dynamic>> _backgroundStationSubscriptions = [];
final List<StreamSubscription<dynamic>> _backgroundCmtSubscriptions = [];
final List<StreamSubscription<dynamic>> _backgroundAuxSubscriptions = [];
LmoniImageService? _backgroundLmoni;
NiedMonitorService? _backgroundNiedMonitor;
NiedYahooService? _backgroundYahoo;
HostedYahooSourceWorker? _hostedYahoo;
KmaMonitorService? _backgroundKma;
CwaStationService? _backgroundCwa;
HostedStationSourceWorker? _backgroundCwaWorker;
HostedStationSourceWorker? _backgroundKmaWorker;
HostedStationSourceWorker? _backgroundSeisJsWorker;
HostedStationSourceWorker? _backgroundPAlertWorker;
void Function()? _reportHostedPAlertUnavailable;

void updateHostedStationWorkerRecording(bool recording) {
  _backgroundCwaWorker?.setRecording(recording);
  _backgroundKmaWorker?.setRecording(recording);
  _backgroundSeisJsWorker?.setRecording(recording);
  _backgroundPAlertWorker?.setRecording(recording);
}

KmaMonitorService? _arrayKmaArchive;
String? _arrayKmaArchiveSource;
SnetService? _backgroundSnet;
SeisJsService? _backgroundSeisJs;
PAlertService? _backgroundPAlert;
WhewsStationService? _backgroundWhewsNied;
WhewsStationService? _backgroundWhewsSnet;
WhewsStationService? _backgroundWhewsKma;
JianStationService? _backgroundJianNied;
JianStationService? _backgroundJianSnet;
JianStationService? _backgroundJianKma;
CencCmtService? _backgroundCencCmt;
UsgsCmtService? _backgroundUsgsCmt;
JmaCmtService? _backgroundJmaCmt;
FnetCmtService? _backgroundFnetCmt;
HinetAquaCmtService? _backgroundHinetAquaCmt;
LpgmMonitorService? _backgroundLpgm;
final Map<String, FdsnStationService> _backgroundFdsnStations = {};
FdsnMotionService? _backgroundFdsnMotion;
FanRadarService? _backgroundFanRadar;
FanRadarService? _backgroundCmaPrecipitation;
FanSatelliteCloudService? _backgroundFanSatellite;
JmaRadarService? _backgroundJmaRadar;
JmaSatelliteCloudService? _backgroundJmaSatelliteCloud;
NsmcSatelliteCloudService? _backgroundNsmcSatelliteCloud;
JmaVolcanoMapService? _backgroundVolcanoMap;
TyphoonService? _backgroundTyphoon;
ChinaWeatherAlertService? _backgroundChinaWeather;
CmaLocalWeatherService? _backgroundCmaWeather;
JmaLocalWeatherService? _backgroundJmaWeather;
JmaLpgmService? _backgroundJmaLpgm;
JmaMegaquakeAdvisoryService? _backgroundJmaMegaquake;
Map<String, Object>? _backgroundSettings;
String _backgroundNiedSource = 'lmoni';

bool get _hostedNiedAndroid => !kIsWeb && Platform.isAndroid;
NiedRealtimePipeline? _hostedNiedOwner;
String? _hostedNiedSource;
int _hostedNiedGeneration = 0;
int _hostedNiedSequence = 0;
final _hostedNiedArchiveQueue=HostedNiedArchiveQueue();
Future<void> drainHostedNiedHistory() async {
  await _hostedNiedInputs;
  await _hostedNiedOutputs;
  await _hostedNiedArchiveQueue.drained;
}
NiedPipelineFrame? _hostedNiedSeed;
NativeNiedHostedArchiveRoute? _hostedNiedNativeArchive;
bool _hostedNiedNativeArchiveRequested = false;
int _hostedNiedSeedToken = 0;
Future<bool> Function(NiedPipelineFrame,{required bool strict})? _hostedNiedSeedWriter;

Future<void> seedLatestHostedNiedHistory({
  @visibleForTesting DateTime? nowForTest,
}) async {
  final seed=_hostedNiedSeed, write=_hostedNiedSeedWriter;
  if (seed == null || write == null) return;
  final now = nowForTest ?? DateTime.now();
  if (_hostedNiedNativeArchiveRequested) {
    final route = _hostedNiedNativeArchive;
    if (route == null) return; // Activation error was reported; no Dart fallback.
    final token = route.seed(now, currentSourceMatches: seed.source == _backgroundNiedSource);
    if (token == 0) return;
    if (token != _hostedNiedSeedToken) {
      throw StateError('NIED Rust hosted archive selected an expired host token');
    }
  } else {
    final received = seed.hostedReceipt;
    if (received == null || seed.source != _backgroundNiedSource) return;
    final age = now.difference(received);
    if (age.isNegative || age > const Duration(minutes: 3)) return;
  }
  await _hostedNiedArchiveQueue.enqueue(() async { await write(seed,strict:false); });
}
Future<void> _hostedNiedInputs = Future<void>.value();
Future<void> _hostedNiedOutputs = Future<void>.value();

void _stopHostedNied() {
  _backgroundNiedMonitor?.setPhysicalLayersEnabled(false);
  _hostedNiedGeneration++;
  _hostedNiedSource = null;
  _hostedNiedSeed=null;
  _hostedNiedSeedWriter=null;
  _hostedNiedNativeArchive?.dispose();
  _hostedNiedNativeArchive = null;
  _hostedNiedNativeArchiveRequested = false;
  _hostedNiedSeedToken = 0;
  _hostedNiedOwner?.dispose();
  _hostedNiedOwner = null;
  _hostedNiedInputs = Future<void>.value();
  _hostedNiedOutputs = Future<void>.value();
}

/// Use the actual hosted archive handoff with a local recorded array and
/// the same owner in test mode (no upstream sockets).
@visibleForTesting
Future<void> submitHostedNiedArchiveFrameForTest(
  WhewsStationFrame frame, {
  required String prefecturesJson,
  bool forceLegacyArchive = false,
  required bool Function() recording,
  required void Function(Map<String, dynamic>) publish,
  required Future<bool> Function(NiedPipelineFrame, {required bool strict}) archive,
  required void Function(Object, StackTrace) onFailure,
}) async {
  _backgroundNiedSource = frame.source;
  _submitHostedNied(
    frame.source, 2, recording, publish, archive,
    arrayFrame: frame,
    nativeArchiveForTest: !forceLegacyArchive,
    onArchiveFailureForTest: onFailure,
    ownerForTest: (gen) => NiedRealtimePipeline(
      externalIngress: true,
      testMode: true,
      testPrefecturesJson: prefecturesJson,
      yahooBridgeGeneration: gen,
    ),
    onFailure: onFailure,
  );
  await drainHostedNiedHistory();
}

@visibleForTesting
void stopHostedNiedArchiveForTest() {
  _stopHostedNied();
  _backgroundNiedSource = 'lmoni';
}

void _submitHostedNied(
  String source, int sensitivity, bool Function() recording,
  void Function(Map<String,dynamic>) publish,
  Future<bool> Function(NiedPipelineFrame,{required bool strict})? archive,
  {Map<String,dynamic>? payload, TransferableTypedData? rows, NiedSourceStationFrame? columns, WhewsStationFrame? arrayFrame,NiedRealtimePipeline Function(int)? ownerForTest,bool? nativeArchiveForTest,void Function(Object, StackTrace)? onArchiveFailureForTest,required void Function(Object,StackTrace) onFailure}
) {
  if (!NiedRealtimePipeline.supported || archive == null) {
    onFailure(StateError('NIED native owner or background recorder unavailable'),StackTrace.current);
    return;
  }
  if (_hostedNiedSource != source) {
    _stopHostedNied();
    _hostedNiedSource = source;
    _hostedNiedSeedWriter=archive;
    _hostedNiedNativeArchiveRequested = nativeArchiveForTest ?? _hostedNiedAndroid;
    void archiveFault(Object error, StackTrace stack) {
      if (onArchiveFailureForTest case final report?) {
        report(error, stack);
      } else {
        FlutterError.reportError(FlutterErrorDetails(
          exception: error, stack: stack, library: 'Android hosted NIED archive',
        ));
      }
    }
    if (_hostedNiedNativeArchiveRequested) {
      try {
        _hostedNiedNativeArchive = NativeNiedHostedArchiveRoute();
      } catch (error, stack) {
        // Reporting/data delivery is independent of the archive capability.
        archiveFault(error, stack);
      }
    }
    final gen = _hostedNiedGeneration;
    final owner = _hostedNiedOwner = ownerForTest?.call(gen) ??
        NiedRealtimePipeline(externalIngress:true,yahooBridgeGeneration:gen);
    owner.onError = (error) => onFailure(error,StackTrace.current);
    owner.onFrame = (frame) {
      _hostedNiedOutputs = _hostedNiedOutputs.then((_) async {
        if (gen != _hostedNiedGeneration || frame.source != _backgroundNiedSource) return;
        final prepared = frame.yahooDisplay;
        if (frame.hostedRows == null || (frame.dataTime != null && frame.stationCount > 0 && prepared == null)) {
          throw StateError('NIED owner produced an incomplete typed frame');
        }
        final seq=++_hostedNiedSequence;
        final event=frame.eventDetection;
        final motion = source == 'lmoni' || source == 'kmoni'
            ? _backgroundNiedMonitor?.motion ?? noNiedMotion
            : frame.motion;
        // Display is not conditional on a recorder window, ACK or disk IO.
        publish({
          'kind':'niedPrepared','source':source,'generation':gen,'sequence':seq,
          'dataTime':frame.dataTime?.toIso8601String(),'count':frame.stationCount,
          'rows':frame.hostedRows!,'signature':frame.layerSignature,
          'motion': [motion.$1, motion.$2, motion.$3],
          'catalogueVersion':frame.hostedCatalogueVersion,'catalogue':frame.hostedCatalogue!,
          if(prepared!=null) 'rqnd':prepared.$1, if(prepared!=null) 'rqdg':prepared.$2,
          if(event!=null) 'event':{
            'detector':event.detectorId,'source':event.sourceId,'id':event.eventId,'state':event.state.name,
            'observed':event.observedAt.toIso8601String(),'started':event.startedAt?.toIso8601String(),
            'updated':event.updatedAt?.toIso8601String(),'ended':event.endedAt?.toIso8601String(),
            'members':event.memberStationIds,'score':event.detectionScore,'max':event.maxIntensity,
            'reasons':event.reasonCodes.toList(),'metadata':event.metadata,
          },
        });
        MapDragTrace.mark('RQ/stations.background.niedPreparedPublish');
        if(frame.signals.isNotEmpty) publish({'kind':'niedAuthorityControl','source':source,
          'generation':gen,'sequence':seq,'signals':frame.signals});
        if (_hostedNiedNativeArchiveRequested) {
          final route = _hostedNiedNativeArchive;
          if (route == null) return;
          final int action;
          try {
            action = route.observe(
              token: seq,
              receipt: frame.hostedReceipt,
              hasDataTime: frame.dataTime != null,
              empty: frame.stationCount == 0,
              transition: frame.hostedTransitionAt != null,
              recording: recording(),
            );
          } catch (error, stack) {
            route.dispose();
            _hostedNiedNativeArchive = null;
            _hostedNiedSeed = null;
            _hostedNiedSeedToken = 0;
            archiveFault(error, stack);
            return;
          }
          if ((action & 1) != 0) {
            _hostedNiedSeed = frame;
            _hostedNiedSeedToken = seq;
          } else if ((action & 2) != 0) {
            _hostedNiedSeed = null;
            _hostedNiedSeedToken = 0;
          }
          if ((action & 4) != 0) {
            unawaited(_hostedNiedArchiveQueue.enqueue(() async {
              await archive(frame, strict: false);
            }).catchError(onFailure));
          }
        } else if(frame.hostedReceipt != null && frame.dataTime != null) {
          _hostedNiedSeed=frame;
          if(recording()) unawaited(_hostedNiedArchiveQueue.enqueue(() async {await archive(frame,strict:false);}).catchError(onFailure));
        } else if(frame.stationCount==0) {
          _hostedNiedSeed=null;
          if(frame.hostedTransitionAt!=null && recording()) unawaited(_hostedNiedArchiveQueue.enqueue(() async {await archive(frame,strict:false);}).catchError(onFailure));
        }
      }).catchError(onFailure);
    };
    _hostedNiedInputs = owner.start(source: source,replay:const NiedReplayConfig.disabled(),
      sensitivity:sensitivity,estimate:false).catchError(onFailure);
  }
  final gen=_hostedNiedGeneration;
  final owner=_hostedNiedOwner!;
  _hostedNiedInputs = _hostedNiedInputs.then((_) async {
    if(gen!=_hostedNiedGeneration || _backgroundNiedSource!=source) return;
    owner.setSensitivity(sensitivity);
    if(arrayFrame!=null) {
      await owner.acceptHostedArray(arrayFrame,recording:recording());
    } else if(columns!=null) {
      await owner.acceptHostedColumns(columns,recording:recording());
    } else {
      await owner.acceptExternalFrame(payload!,hostedRows:rows,hostedRecording:recording());
    }
    await _hostedNiedOutputs;
  }).catchError(onFailure);
}

bool _backgroundUiVisible = false;
Timer? _backgroundUiLayersResumeTimer;
Set<BackgroundStationConnection> _pausedBackgroundStations = {};
Timer? _backgroundFdsnStatusTimer;
void Function(Map<String, dynamic>)? _onBackgroundStationData;
void Function(String)? _onClearHostedStationSeed;
final _hostedArchiveRoutes = <String, (bool, String)>{};

void _syncHostedArchiveRoute(BackgroundStationConnection station, SharedPreferences prefs) {
  final (kind, enableKey, source) = switch (station) {
    BackgroundStationConnection.nied => ('nied','api_source_nied_monitor_enabled',prefs.getString('nied_data_source') ?? 'lmoni'),
    BackgroundStationConnection.snet => ('snet','api_source_snet_enabled',prefs.getString('snet_data_source') ?? 'msil'),
    BackgroundStationConnection.kma => ('kma','api_source_kma_pews_enabled',prefs.getString('kma_data_source') ?? 'pews'),
    BackgroundStationConnection.trem => ('cwa','trem_station_enabled','cwa'),
    BackgroundStationConnection.seisjs => ('seisjs','api_source_wolfx_seisjs_enabled','seisjs'),
    BackgroundStationConnection.palert => ('palert','api_source_palert_enabled','palert'),
    BackgroundStationConnection.lpgm => ('lpgm','api_source_nied_lpgm_enabled','lpgm'),
    _ => ('','',''),
  };
  if (kind.isEmpty) return;
  final route = (prefs.getBool(enableKey) ?? true, source == 'fan' && kind == 'kma' ? 'pews' : source);
  final previous = _hostedArchiveRoutes[kind];
  _hostedArchiveRoutes[kind] = route;
  if (previous != null && previous != route) {
    _onClearHostedStationSeed?.call(kind);
    if (kind == 'kma') {
      _arrayKmaArchive?.dispose();
      _arrayKmaArchive = null;
      _arrayKmaArchiveSource = null;
    }
  }
}

void setBackgroundPAlertDetectionSensitivity(int value) {
  _backgroundPAlert?.setSensitivity(value);
  _backgroundPAlertWorker?.setSensitivity(value);
}

Map<String, Object> _settingsSnapshot(SharedPreferences prefs) => {
  for (final key in prefs.getKeys())
    if (!BackgroundSourceReloadPlan.runtimeKeys.contains(key) &&
        prefs.get(key) != null)
      key: prefs.get(key)!,
};

/// Test-only callbacks for the same background-service reload entry. Tests
/// still go through SharedPreferences.reload, but never start real sources.
@visibleForTesting
typedef BackgroundReloadTestHost = ({
  Map<String, Object>? previous,
  Future<void> Function(Set<BackgroundStationConnection>) apply,
  void Function(Map<String, Object>) saveSnapshot,
});

/// Returns false when a non-station setting needs the established full reload.
Future<bool> reloadBackgroundStationSettings({
  @visibleForTesting BackgroundReloadTestHost? testHost,
}) async {
  final previous = testHost == null ? _backgroundSettings : testHost.previous;
  if (previous == null) return false;
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final next = _settingsSnapshot(prefs);
  final plan = BackgroundSourceReloadPlan(previous, next);
  if (plan.requiresFullReload) return false;
  final stations = {
    for (final station in BackgroundStationConnection.values)
      if (plan.stations.contains(station.name)) station,
  };
  if (testHost != null) {
    await testHost.apply(stations);
    testHost.saveSnapshot(next);
  } else {
    await _applyBackgroundStationConnections(prefs, stations, resetNiedWorker: true);
    _backgroundSettings = next;
  }
  return true;
}

/// Apply Android visibility preferences without resetting the event processor.
Future<void> syncBackgroundStationConnections({required bool uiVisible}) async {
  if (_backgroundSettings != null) ensureBackgroundStationVisibilityBackend();
  _backgroundUiVisible = uiVisible;
  if (!uiVisible) _backgroundNiedMonitor?.setPhysicalLayersEnabled(false);
  _backgroundUiLayersResumeTimer?.cancel();
  _backgroundUiLayersResumeTimer = null;
  if (_backgroundSettings == null) return;
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final apiConnections = _backgroundApiConnections;
  if (apiConnections != null) {
    await _configureBackgroundApis(prefs, apiConnections, uiVisible: uiVisible);
  }
  await applyBackgroundStationVisibility(
    previous: _pausedBackgroundStations,
    uiVisible: uiVisible,
    read: prefs.getBool,
    save: (paused) => _pausedBackgroundStations = paused,
    apply: (changed) => _applyBackgroundStationConnections(
      prefs, changed, skipStopBeforeStart: uiVisible,
    ),
  );
  if (!uiVisible) {
    _syncUiOnlyBackgroundLayers(prefs, uiVisible: false);
  } else {
    // Let EEW APIs and real-time stations claim DNS/sockets first on resume,
    // then bring up lower-priority radar/satellite/CMT overlays shortly after.
    _backgroundUiLayersResumeTimer = Timer(
      const Duration(milliseconds: 600),
      () {
        _backgroundUiLayersResumeTimer = null;
        if (!_backgroundUiVisible || _backgroundSettings == null) return;
        _syncUiOnlyBackgroundLayers(prefs, uiVisible: true);
      },
    );
  }
}

Future<bool> _hasBackgroundJianCredential() async {
  try {
    final credential = await JianCredentialStore().readCredential();
    return credential.token.isNotEmpty &&
        (credential.expiresAt?.isAfter(DateTime.now()) ?? true);
  } catch (error) {
    debugPrint('JIAN credential storage unavailable: ${error.runtimeType}.');
    return false;
  }
}

Future<void> _configureBackgroundApis(
  SharedPreferences prefs,
  BackgroundApiConnections connections, {
  required bool uiVisible,
}) async {
  final eligible = {...connections.enabledInForeground};
  if (!uiVisible &&
      eligible.contains(BackgroundApi.jian) &&
      !await _hasBackgroundJianCredential()) {
    eligible.remove(BackgroundApi.jian);
  }
  connections.configure(
    visible: uiVisible,
    automatic: prefs.getBool(BackgroundApi.automaticPreferenceKey) ?? true,
    manual: BackgroundApi.readManualSelection(
      prefs.getStringList(BackgroundApi.manualSelectionPreferenceKey),
    ),
    eligible: eligible,
  );
}

Future<void> _applyBackgroundStationConnections(
  SharedPreferences prefs,
  Set<BackgroundStationConnection> stations, {
  bool initial = false,
  bool resetNiedWorker = false,
  bool skipStopBeforeStart = false,
}) async {
  for (final station in stations) {
    _syncHostedArchiveRoute(station, prefs);
    final enabled = !_pausedBackgroundStations.contains(station);
    final shouldStopFirst = !initial && !(skipStopBeforeStart && enabled);
    switch (station) {
      case BackgroundStationConnection.nied:
        if (shouldStopFirst) {
          _backgroundNiedMonitor!.stop();
          // Ordinary source changes retain the original worker reset. A
          // visibility change must leave the independently enabled LPGM alive.
          if (resetNiedWorker && enabled) NiedBackgroundWorker.instance.stop();
          _backgroundLmoni!.stop();
          _hostedYahoo?.stop();
          _backgroundYahoo!.stop();
          _backgroundWhewsNied!.stop();
          _backgroundJianNied!.stop();
        }
        final nextNiedSource = prefs.getString('nied_data_source') ?? 'lmoni';
        if (_hostedNiedAndroid &&
            _hostedNiedOwner != null &&
            (!enabled ||
                !(prefs.getBool('api_source_nied_monitor_enabled') ?? true) ||
                _backgroundNiedSource != nextNiedSource)) {
          _stopHostedNied();
        }
        _backgroundNiedSource = nextNiedSource;
        if (enabled &&
            (prefs.getBool('api_source_nied_monitor_enabled') ?? true)) {
          if (_backgroundNiedSource == 'yahoo') {
            if (_hostedYahoo != null && !(prefs.getBool('nied_replay_enabled') ?? false)) {
              _hostedYahoo!.start();
            } else { _backgroundYahoo!.start(); }
          } else if (_backgroundNiedSource != 'whews' &&
              _backgroundNiedSource != 'jian') {
            _backgroundNiedMonitor!.configureEndpoint(_backgroundNiedSource);
            _backgroundLmoni!.start();
            _backgroundNiedMonitor!.start();
          }
        }
      case BackgroundStationConnection.kma:
        if (shouldStopFirst) {
          await _backgroundKmaWorker?.stop();
          _backgroundKma!.disconnect();
          _backgroundWhewsKma!.stop();
          _backgroundJianKma!.stop();
        }
        final rawSource = prefs.getString('kma_data_source') ?? 'pews';
        final source = rawSource == 'fan' ? 'pews' : rawSource;
        if (enabled &&
            (prefs.getBool('api_source_kma_pews_enabled') ?? true) &&
            source != 'whews' &&
            source != 'jian') {
          _backgroundKma!.setConnectionSource(source);
          _backgroundKma!.setExternalInputEnabled(false);
          final worker = _backgroundKmaWorker;
          if (source == 'pews') {
            if (worker == null) throw StateError('Hosted KMA worker not initialized');
            await worker.start();
          } else {
            // The selected native PEWS-local feed, not a substitute on failure.
            _backgroundKma!.connect();
          }
        }
      case BackgroundStationConnection.snet:
        if (shouldStopFirst) {
          _backgroundSnet!.stopMonitoring();
          _backgroundWhewsSnet!.stop();
          _backgroundJianSnet!.stop();
        }
        if (enabled &&
            (prefs.getBool('api_source_snet_enabled') ?? true) &&
            !const {
              'whews',
              'jian',
            }.contains(prefs.getString('snet_data_source'))) {
          unawaited(_backgroundSnet!.startMonitoring());
        }
      case BackgroundStationConnection.trem:
        if (shouldStopFirst) {
          await _backgroundCwaWorker?.stop();
          _backgroundCwa!.stop();
        }
        if (enabled && (prefs.getBool('trem_station_enabled') ?? true)) {
          final worker = _backgroundCwaWorker;
          if (worker == null) throw StateError('Hosted CWA worker not initialized');
          await worker.start();
        }
      case BackgroundStationConnection.seisjs:
        if (shouldStopFirst) {
          if (_backgroundSeisJsWorker != null) { await _backgroundSeisJsWorker!.stop(); } else { _backgroundSeisJs!.disconnect(); }
        }
        if (enabled &&
            (prefs.getBool('api_source_wolfx_seisjs_enabled') ?? true)) {
          final worker = _backgroundSeisJsWorker;
          if (worker == null) throw StateError('Hosted SeisJS worker not initialized');
          await worker.start();
        }
      case BackgroundStationConnection.palert:
        if (shouldStopFirst) {
          if (_backgroundPAlertWorker != null) { await _backgroundPAlertWorker!.stop(); } else { _backgroundPAlert!.stop(); }
        }
        if (enabled &&
            AppEdition.hasPAlertStations &&
            (prefs.getBool('api_source_palert_enabled') ?? true)) {
          final worker = _backgroundPAlertWorker;
          if (worker == null || !NativeStationRuntime.supported) {
            _reportHostedPAlertUnavailable?.call();
          } else {
            await worker.start();
          }
        }
      case BackgroundStationConnection.lpgm:
        if (shouldStopFirst) _backgroundLpgm!.stop();
        if (enabled &&
            (prefs.getBool('api_source_nied_lpgm_enabled') ?? true)) {
          unawaited(
            _backgroundLpgm!.start(interval: const Duration(seconds: 15)),
          );
        }
      case BackgroundStationConnection.fdsn:
        _syncBackgroundFdsn(
          prefs,
          enabled: enabled,
          initial: initial || (skipStopBeforeStart && enabled),
        );
      case BackgroundStationConnection.fssn:
        // The map layer owns its separate socket.
        break;
    }
  }
  final arrayStations = {
    for (final station in stations)
      if (!_pausedBackgroundStations.contains(station) &&
          (station == BackgroundStationConnection.nied ||
              station == BackgroundStationConnection.snet ||
              station == BackgroundStationConnection.kma))
        station.name,
  };
  final whewsStations = arrayStations
      .where((station) => prefs.getString('${station}_data_source') == 'whews')
      .toSet();
  if (whewsStations.isNotEmpty) {
    _startBackgroundWhewsStations(
      prefs,
      whewsNied: _backgroundWhewsNied!,
      whewsKma: _backgroundWhewsKma!,
      whewsSnet: _backgroundWhewsSnet!,
      only: whewsStations,
    );
  }
  if (arrayStations.isNotEmpty) {
    _startBackgroundJianStations(
      prefs,
      nied: _backgroundJianNied!,
      snet: _backgroundJianSnet!,
      kma: _backgroundJianKma!,
      only: arrayStations,
    );
  }
}

void _syncBackgroundFdsn(
  SharedPreferences prefs, {
  required bool enabled,
  required bool initial,
}) {
  final motion = _backgroundFdsnMotion!;
  _backgroundFdsnStatusTimer?.cancel();
  _backgroundFdsnStatusTimer = null;
  if (!initial) {
    for (final service in _backgroundFdsnStations.values) {
      service.stop();
    }
    motion.disconnect();
  }
  if (!enabled ||
      !(prefs.getBool('api_source_fdsn_seedlink_enabled') ?? false)) {
    return;
  }
  final sources = {
    for (final source in FdsnSourceCatalog.sources)
      if (source.readEnabled(prefs.getBool)) source.name,
  };
  if (sources.isEmpty) return;
  for (final source in sources) {
    unawaited(_backgroundFdsnStations[source]!.start());
  }
  motion.connect(
    stationLimit:
        prefs.getInt(FdsnMotionService.stationLimitPreferenceKey) ??
        FdsnMotionService.defaultStationLimit,
    enabledSources: sources,
  );
  _backgroundFdsnStatusTimer = Timer.periodic(const Duration(seconds: 5), (_) {
    _onBackgroundStationData?.call(
      ForegroundStationPayload.fdsnStatus(motion.sourceStatusesNotifier.value),
    );
  });
}

Iterable<Map<String, dynamic>> backgroundLocalWeatherSnapshots() sync* {
  final cma = _backgroundCmaWeather;
  final jma = _backgroundJmaWeather;
  if (cma != null) {
    yield ForegroundStationPayload.cmaWeather(cma.stateNotifier.value);
  }
  if (jma != null) {
    yield ForegroundStationPayload.jmaWeather(jma.stateNotifier.value);
  }
}

Future<void> syncBackgroundSatelliteCloudLayers() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final required = _backgroundUiVisible
      ? requiredWeatherMapSources(prefs)
      : const <String>{};
  final jma = required.contains('jmaSatelliteCloudLayer');
  final nsmc = required.contains('nsmcSatelliteCloudLayer');
  if (jma) {
    _backgroundJmaSatelliteCloud?.start();
  } else {
    _backgroundJmaSatelliteCloud?.stop(clear: true);
  }
  if (nsmc) {
    _backgroundNsmcSatelliteCloud?.start();
  } else {
    _backgroundNsmcSatelliteCloud?.stop(clear: true);
  }
  for (final key in const [
    'map_overlay_jmaSatelliteCloudLayer',
    'map_overlay_nsmcSatelliteCloudLayer',
  ]) {
    final value = prefs.getBool(key);
    if (value == null) {
      _backgroundSettings?.remove(key);
    } else {
      _backgroundSettings?[key] = value;
    }
  }
}

Iterable<Map<String, dynamic>> backgroundSatelliteCloudSnapshots() sync* {
  final jma = _backgroundJmaSatelliteCloud;
  final nsmc = _backgroundNsmcSatelliteCloud;
  if (jma?.isRunning == true && jma!.latestFrame != null) {
    yield ForegroundStationPayload.jmaSatelliteCloud(jma.latestFrame!);
  }
  if (nsmc?.isRunning == true && nsmc!.latestFrame != null) {
    yield ForegroundStationPayload.nsmcSatelliteCloud(nsmc.latestFrame!);
  }
}

/// Pause UI-only map overlays and CMT pollers when the Android UI is hidden
/// so background mode does not waste bandwidth, CPU, or decoded image RAM.
void _syncUiOnlyBackgroundLayers(
  SharedPreferences prefs, {
  required bool uiVisible,
}) {
  if (!uiVisible) {
    _backgroundFanRadar?.stop(clear: true);
    _backgroundCmaPrecipitation?.stop(clear: true);
    _backgroundFanSatellite?.stop(clear: true);
    _backgroundJmaRadar?.stop(clear: true);
    _backgroundJmaSatelliteCloud?.stop(clear: true);
    _backgroundNsmcSatelliteCloud?.stop(clear: true);
    _backgroundVolcanoMap?.stop();
    _backgroundTyphoon?.stop();
    _backgroundCencCmt?.stop();
    _backgroundUsgsCmt?.stop();
    _backgroundJmaCmt?.stop();
    _backgroundFnetCmt?.stop();
    _backgroundHinetAquaCmt?.stop();
    return;
  }

  final required = requiredWeatherMapSources(prefs);
  if (required.contains('radarChinaLayer')) {
    _backgroundFanRadar?.start(
      interval: FanRadarService.refreshInterval,
      retainDecodedImage: false,
    );
  } else {
    _backgroundFanRadar?.stop(clear: true);
  }
  if (required.contains('precipitationChinaLayer')) {
    _backgroundCmaPrecipitation?.start(
      interval: FanRadarService.precipitationRefreshInterval,
      retainDecodedImage: false,
    );
  } else {
    _backgroundCmaPrecipitation?.stop(clear: true);
  }
  if (required.contains('jmaRadarLayer')) {
    _backgroundJmaRadar?.start(interval: JmaRadarService.refreshInterval);
  } else {
    _backgroundJmaRadar?.stop(clear: true);
  }
  if (required.contains('jmaSatelliteCloudLayer')) {
    _backgroundJmaSatelliteCloud?.start(
      interval: JmaSatelliteCloudService.refreshInterval,
    );
  } else {
    _backgroundJmaSatelliteCloud?.stop(clear: true);
  }
  if (required.contains('nsmcSatelliteCloudLayer')) {
    _backgroundNsmcSatelliteCloud?.start(
      interval: NsmcSatelliteCloudService.refreshInterval,
    );
  } else {
    _backgroundNsmcSatelliteCloud?.stop(clear: true);
  }
  if (required.contains('satelliteCloudLayer')) {
    _backgroundFanSatellite?.start(interval: const Duration(minutes: 30));
  } else {
    _backgroundFanSatellite?.stop(clear: true);
  }
  if (prefs.getBool('map_overlay_volcanoLayer') ?? false) {
    _backgroundVolcanoMap?.start();
  } else {
    _backgroundVolcanoMap?.stop();
  }
  if (required.contains('typhoonLayer')) {
    if (_backgroundTyphoon?.isRunning != true) _backgroundTyphoon?.start();
  } else {
    _backgroundTyphoon?.stop();
  }

  void configureCmt(
    String source,
    void Function()? start,
    void Function()? stop,
  ) {
    if (prefs.getBool('api_source_${source}_cmt_enabled') ?? true) {
      start?.call();
    } else {
      stop?.call();
    }
  }

  configureCmt('cenc', _backgroundCencCmt?.startHosted, _backgroundCencCmt?.stop);
  configureCmt('usgs', _backgroundUsgsCmt?.start, _backgroundUsgsCmt?.stop);
  configureCmt('jma', _backgroundJmaCmt?.start, _backgroundJmaCmt?.stop);
  configureCmt('fnet', _backgroundFnetCmt?.startHosted, _backgroundFnetCmt?.stop);
  configureCmt(
    'hinet_aqua',
    _backgroundHinetAquaCmt?.startHosted,
    _backgroundHinetAquaCmt?.stop,
  );
}

/// Targeted weather refresh: never tears down EEW, earthquake or station feeds.
Future<void> syncBackgroundWeatherMapLayers() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final required = _backgroundUiVisible
      ? requiredWeatherMapSources(prefs)
      : const <String>{};
  if (required.contains('radarChinaLayer')) {
    _backgroundFanRadar?.start(
      interval: FanRadarService.refreshInterval,
      retainDecodedImage: false,
    );
  } else {
    _backgroundFanRadar?.stop(clear: true);
  }
  if (required.contains('precipitationChinaLayer')) {
    _backgroundCmaPrecipitation?.start(
      interval: FanRadarService.precipitationRefreshInterval,
      retainDecodedImage: false,
    );
  } else {
    _backgroundCmaPrecipitation?.stop(clear: true);
  }
  if (required.contains('jmaRadarLayer')) {
    _backgroundJmaRadar?.start();
  } else {
    _backgroundJmaRadar?.stop(clear: true);
  }
  if (required.contains('satelliteCloudLayer')) {
    _backgroundFanSatellite?.start();
  } else {
    _backgroundFanSatellite?.stop(clear: true);
  }
  if (required.contains('typhoonLayer')) {
    if (_backgroundTyphoon?.isRunning != true) _backgroundTyphoon?.start();
  } else {
    _backgroundTyphoon?.stop();
  }
  await syncBackgroundSatelliteCloudLayers();
  for (final key in [mobileWeatherPreferenceKey, mobileWeatherStationModeKey]) {
    final value = prefs.get(key);
    if (value == null) {
      _backgroundSettings?.remove(key);
    } else {
      _backgroundSettings?[key] = value;
    }
  }
}

Iterable<Map<String, dynamic>> backgroundWeatherMapSnapshots() sync* {
  final radar = _backgroundFanRadar;
  final rain = _backgroundCmaPrecipitation;
  final jma = _backgroundJmaRadar;
  final satellite = _backgroundFanSatellite;
  if (radar?.latestFrame case final frame?)
    yield ForegroundStationPayload.fanRadar(frame);
  if (rain?.latestFrame case final frame?)
    yield ForegroundStationPayload.cmaPrecipitation(frame);
  if (jma?.latestFrame case final frame?)
    yield ForegroundStationPayload.jmaRadar(frame);
  if (satellite?.latestFrame case final frame?)
    yield ForegroundStationPayload.fanSatellite(frame);
  yield* backgroundSatelliteCloudSnapshots();
}

Map<String, dynamic>? backgroundWeatherMapTyphoonSnapshot() {
  final source = _backgroundTyphoon;
  if (source == null || !source.isRunning) return null;
  return {
    'kind': 'typhoon',
    'items': source.latestSnapshot
        .map((item) => item.toMap())
        .toList(growable: false),
  };
}

/// 前台服务 isolate 中运行的 EEW/信息数据源管理
///
/// 与主 isolate 隔离，不共享 SourceManager 单例状态。
/// 仅负责在 Android 前台服务期间保持关键数据源连接并直接弹出系统通知。
///
/// 重新初始化 SourceManager 与相关源，订阅统一事件流，满足阈值时直接弹出通知。
Future<void> startBackgroundSources({
  required void Function(UnifiedQuakeData event, bool isUpdate) onUnifiedEvent,
  required void Function(QuakeMessage event) onQuakeEvent,
  required void Function(String source, List<QuakeMessage> events) onSourceList,
  HostedListWriter? catalogueWriter,
  required void Function(CencIrData data) onCencIrData,
  required void Function(String source, List<Map<String, dynamic>> items)
  onCencIrList,
  required void Function(WeatherAlarm alarm) onWeatherAlarm,
  required void Function(TsunamiMessage event) onTsunamiEvent,
  required void Function(SourceStatusUpdate update) onSourceStatus,
  required void Function(Map<String, dynamic> payload) onStationData,
  required void Function(Map<String, dynamic>, StationHistoryFrame?)
  onManagedStationData,
  void Function(String)? onClearHostedStationSeed,
  required void Function(HostedStationWorkerFrame) onHostedStationWorkerFrame,
  required void Function(String source, List<Map<String, dynamic>> items)
  onCmtList,
  required void Function(Map<String, dynamic> payload) onAuxData,
  required bool Function() isStationUiVisible,
  bool Function(int generation)? niedPhysicalRequested,
  bool Function()? isStationHistoryRecording,
  Future<bool> Function(NiedPipelineFrame, {required bool strict})? writeNiedPreparedHistory,
  void Function(String title, String content)? onForegroundNotificationChanged,
}) async {
  if (kIsWeb || !Platform.isAndroid) return;
  ensureBackgroundStationVisibilityBackend();
  HostedAuxParse.enabled = true;
  bool recording() => isStationHistoryRecording?.call() ?? false;

  await stopBackgroundSources();

  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  _onBackgroundStationData = onStationData;
  _onClearHostedStationSeed = onClearHostedStationSeed;
  await FdsnSourceCatalog.initializePreferences(prefs.getBool, prefs.setBool);
  await EpicenterRegionService.instance.load();
  final initialSettings = _settingsSnapshot(prefs);

  // 恢复用户位置（与主 isolate 一致）
  final savedLat = prefs.getDouble('map_view_lat');
  final savedLng = prefs.getDouble('map_view_lng');
  if (savedLat != null && savedLng != null) {
    LocationService().setCurrentLatLng(savedLat, savedLng);
  } else {
    // 没有手动设置位置时，尝试获取一次当前位置（IP 兜底）
    unawaited(LocationService().requestCurrentPosition());
  }

  // 启动时间同步
  NtpService().startPeriodicSync();

  // 加载源震级过滤设置，与主 isolate 保持一致
  final sourceMagFilters = <String, double>{};
  const magFilterPrefix = 'source_mag_filter_';
  for (final entry in prefs.getKeys().where(
    (k) => k.startsWith(magFilterPrefix),
  )) {
    sourceMagFilters[entry] = prefs.getDouble(entry) ?? 0.0;
  }
  late final BackgroundEventProcessor processor;
  processor = BackgroundEventProcessor(
    sourceInfoMagFilters: sourceMagFilters,
    jmaVolcanoPushEnabled:
        prefs.getBool(
          BackgroundEventProcessor.jmaVolcanoPushEnabledPreferenceKey,
        ) ??
        true,
    infoActionWhitelist:
        prefs.getString(
          BackgroundEventProcessor.infoActionWhitelistPreferenceKey,
        ) ??
        '',
    seenUsgsInfoBodyKeys: _readSeenRows(
      prefs,
      BackgroundEventProcessor.seenUsgsInfoBodyKeysPreferenceKey,
      const Duration(hours: 24),
    ),
    seenEmscInfoBodyKeys: _readSeenRows(
      prefs,
      BackgroundEventProcessor.seenEmscInfoBodyKeysPreferenceKey,
      const Duration(hours: 24),
    ),
    seenCwaInfoBodyKeys: _readSeenRows(
      prefs,
      BackgroundEventProcessor.seenCwaInfoBodyKeysPreferenceKey,
      const Duration(hours: 24),
    ),
    seenNoUpdateInfoEvents: _readSeenRows(
      prefs,
      BackgroundEventProcessor.seenNoUpdateInfoEventsPreferenceKey,
      const Duration(hours: 48),
    ),
    seenUnifiedInfoEvents: _readSeenRows(
      prefs,
      BackgroundEventProcessor.seenUnifiedInfoEventsPreferenceKey,
      const Duration(hours: 48),
    ),
    acceptedEewReportNums: _readAcceptedEewRows(prefs),
    canceledEewEvents: _readSeenRows(
      prefs,
      BackgroundEventProcessor.canceledEewEventsPreferenceKey,
      const Duration(hours: 24),
    ),
    onSeenStateChanged: () {
      _backgroundSeenStatePersistTimer?.cancel();
      _backgroundSeenStatePersistTimer = Timer(
        const Duration(milliseconds: 250),
        () => unawaited(_persistBackgroundSeenState(prefs, processor)),
      );
    },
  );

  _backgroundEventProcessor = processor;

  // 创建新的源实例（isolate 内为独立对象，避免与主 isolate 共享状态）
  final cencListEnabled = _isInfoSourceEnabled(prefs, QuakeSourceType.cenc);
  final catalogueEpoch = catalogueWriter == null ? 0 : hostedListEpoch;
  final wolfx = WolfxService(hostedCenc: cencListEnabled,
    hostedList: catalogueWriter == null ? null : (key, bytes) {
      unawaited(catalogueWriter.sendEncoded(catalogueEpoch,key,bytes).catchError(
        (Object error, StackTrace stack) => FlutterError.reportError(
          FlutterErrorDetails(exception:error,stack:stack))));
    });
  final whews = WhewsService();
  final nowQuakeCencIr = NowQuakeCencIntensityService();
  final jian = JianService();
  whews.setDefaultServerIndex(
    prefs.getInt(WhewsService.defaultServerPreferenceKey) ?? 0,
  );
  jian.setDefaultServerIndex(
    prefs.getInt(JianService.defaultServerPreferenceKey) ?? 0,
  );
  final nowQuakeCencIrEnabled =
      prefs.getBool(NowQuakeCencIntensityService.preferenceKey) ?? true;
  final p2p = P2PQuakeService();
  final mock = MockInputService();
  final globalQuake = GlobalQuakeService();
  final jianIcl = JianIclService();
  final chinaEewIcl = ChinaEewIclService();
  final officialUsgs = UsgsEqlistService();
  final officialEmsc = EmscEqlistService();
  final officialCwa = CwaEqlistService();
  final officialCenc = CencEqlistService();
  final officialJma = JmaEqlistService();
  final cencCmt = CencCmtService();
  final usgsCmt = UsgsCmtService();
  final jmaCmt = JmaCmtService();
  final fnetCmt = FnetCmtService();
  final hinetAquaCmt = HinetAquaCmtService();
  final lpgm = LpgmMonitorService();
  final fdsnStations = FdsnStationService.sources;
  final fdsnMotion = FdsnMotionService();
  final fanRadar = FanRadarService();
  final precipitation = FanRadarService.precipitation();
  final fanSatellite = FanSatelliteCloudService();
  final jmaRadar = JmaRadarService();
  final jmaSatelliteCloud = JmaSatelliteCloudService();
  final nsmcSatelliteCloud = NsmcSatelliteCloudService();
  final volcanoMap = JmaVolcanoMapService();
  final typhoon = TyphoonService();
  final chinaWeather = ChinaWeatherAlertService();
  final cmaWeather = CmaLocalWeatherService();
  final jmaWeather = JmaLocalWeatherService();
  final jmaLpgm = JmaLpgmService();
  final jmaMegaquake = JmaMegaquakeAdvisoryService();
  _backgroundFanRadar = fanRadar;
  _backgroundCmaPrecipitation = precipitation;
  _backgroundFanSatellite = fanSatellite;
  _backgroundJmaRadar = jmaRadar;
  _backgroundJmaSatelliteCloud = jmaSatelliteCloud;
  _backgroundNsmcSatelliteCloud = nsmcSatelliteCloud;
  _backgroundVolcanoMap = volcanoMap;
  _backgroundTyphoon = typhoon;
  _backgroundChinaWeather = chinaWeather;
  _backgroundCmaWeather = cmaWeather;
  _backgroundJmaWeather = jmaWeather;
  _backgroundJmaLpgm = jmaLpgm;
  _backgroundJmaMegaquake = jmaMegaquake;
  _backgroundFdsnStations.addAll(fdsnStations);
  _backgroundFdsnMotion = fdsnMotion;
  _backgroundLpgm = lpgm;
  _backgroundCencCmt = cencCmt;
  _backgroundUsgsCmt = usgsCmt;
  _backgroundJmaCmt = jmaCmt;
  _backgroundFnetCmt = fnetCmt;
  _backgroundHinetAquaCmt = hinetAquaCmt;
  final lmoni = LmoniImageService();
  final niedMonitor = NiedMonitorService();
  niedMonitor.hostedPhysicalRequest = () =>
      isStationUiVisible() &&
      _hostedNiedOwner != null &&
      niedPhysicalRequested?.call(_hostedNiedGeneration) == true;
  final niedSource = prefs.getString('nied_data_source') ?? 'lmoni';
  _backgroundNiedSource = niedSource;
  final yahoo = NiedYahooService();
  final kma = KmaMonitorService()
    ..managedRelayRecording = () => true;
  final cwa = CwaStationService();
  final snet = SnetService();
  final seisJs = SeisJsService();
  final pAlert = PAlertService();
  pAlert.setSensitivity(prefs.getInt('shake_sensitivity') ?? 2);
  final whewsNied = WhewsStationService(
    kind: WhewsStationKind.nied,
    apiToken: '',
  );
  final whewsSnet = WhewsStationService(
    kind: WhewsStationKind.snet,
    apiToken: '',
  );
  final whewsKma = WhewsStationService(
    kind: WhewsStationKind.kma,
    apiToken: '',
  );
  final jianNied = JianStationService(kind: WhewsStationKind.nied);
  final jianSnet = JianStationService(kind: WhewsStationKind.snet);
  final jianKma = JianStationService(kind: WhewsStationKind.kma);
  _backgroundLmoni = lmoni;
  _backgroundNiedMonitor = niedMonitor;
  _backgroundYahoo = yahoo;
  _backgroundKma = kma;
  _backgroundCwa = cwa;
  _backgroundSnet = snet;
  _backgroundSeisJs = seisJs;
  _backgroundPAlert = pAlert;
  _backgroundWhewsNied = whewsNied;
  _backgroundWhewsSnet = whewsSnet;
  _backgroundWhewsKma = whewsKma;
  _backgroundJianNied = jianNied;
  _backgroundJianSnet = jianSnet;
  _backgroundJianKma = jianKma;
  globalQuake.configureServers(
    primaryHost:
        prefs.getString(GlobalQuakeService.primaryHostPreferenceKey) ??
        GlobalQuakeService.defaultPrimaryHost,
    primaryPort:
        prefs.getInt(GlobalQuakeService.primaryPortPreferenceKey) ??
        GlobalQuakeService.defaultPort,
    secondaryHost:
        prefs.getString(GlobalQuakeService.secondaryHostPreferenceKey) ??
        GlobalQuakeService.defaultSecondaryHost,
    secondaryPort:
        prefs.getInt(GlobalQuakeService.secondaryPortPreferenceKey) ??
        GlobalQuakeService.defaultPort,
  );
  globalQuake.configureFirstReportMagnitudeFilter(
    prefs.getDouble(
          GlobalQuakeService.firstReportMagnitudeThresholdPreferenceKey,
        ) ??
        0,
  );

  // 注册到 isolate 内的 SourceManager（新的单例实例）
  final manager = SourceManager();
  _backgroundManager = manager;
  if (cencListEnabled) {
    wolfx.onCencEqlistUpdated = (items) => onSourceList('cenc', items);
  }
  wolfx.onJmaEqlistUpdated = (items) => onSourceList('jma', items);
  wolfx.onJmaSpecialEqUpdated = jmaMegaquake.ingestWolfxSnapshot;
  nowQuakeCencIr.onCencIrData = onCencIrData;
  nowQuakeCencIr.onCencIrListUpdated = (items) =>
      onCencIrList('nowquake', items);
  whews.onWeatherAlarm = onWeatherAlarm;
  manager.registerSource(wolfx);
  manager.registerSource(whews);
  manager.registerSource(jian);
  manager.registerSource(nowQuakeCencIr);
  manager.registerSource(p2p);
  manager.registerSource(mock);
  final sasmex = SasmexService();
  final pewsEew = KmaPewsEewService();
  final rhythmKmaEew = RhythmKmaEewService();
  final rhythmJmaEew = RhythmJmaService();
  final rhythmJmaInformation = RhythmJmaService(information: true);
  final rhythmEnabled =
      prefs.getBool(SasmexService.enabledPreferenceKey) ?? true;
  manager.registerSource(sasmex);
  manager.registerSource(pewsEew);
  manager.registerSource(rhythmKmaEew);
  manager.registerSource(rhythmJmaEew);
  manager.registerSource(rhythmJmaInformation);
  if (AppEdition.hasGlobalQuake) manager.registerSource(globalQuake);
  if (AppEdition.hasIcl) {
    manager.registerSource(jianIcl);
    manager.registerSource(chinaEewIcl);
  }
  final whewsEnabled =
      prefs.getBool(WhewsService.enabledPreferenceKey) ?? false;
  final apiConnections = BackgroundApiConnections(
    sources: {
      BackgroundApi.wolfx: [wolfx.name],
      BackgroundApi.jian: [jian.name],
      BackgroundApi.whews: [whews.name],
      BackgroundApi.rhythm: [
        sasmex.name,
        rhythmKmaEew.name,
        rhythmJmaEew.name,
        rhythmJmaInformation.name,
      ],
      BackgroundApi.kmaPews: [pewsEew.name],
      BackgroundApi.p2p: [p2p.name],
      BackgroundApi.nowQuake: [nowQuakeCencIr.name],
      if (AppEdition.hasGlobalQuake)
        BackgroundApi.globalQuake: [globalQuake.name],
      if (AppEdition.hasIcl) ...{
        BackgroundApi.jianIcl: [jianIcl.name],
        BackgroundApi.chinaEewIcl: [chinaEewIcl.name],
      },
    },
    enabledInForeground: {
      if (prefs.getBool('api_source_wolfx_enabled') ?? true)
        BackgroundApi.wolfx,
      if (prefs.getBool(JianService.enabledPreferenceKey) ?? false)
        BackgroundApi.jian,
      if (whewsEnabled) BackgroundApi.whews,
      if (rhythmEnabled) BackgroundApi.rhythm,
      if (prefs.getBool(KmaPewsEewService.enabledPreferenceKey) ?? true)
        BackgroundApi.kmaPews,
      if (prefs.getBool('api_source_p2pquake_enabled') ?? true)
        BackgroundApi.p2p,
      if (nowQuakeCencIrEnabled) BackgroundApi.nowQuake,
      if (AppEdition.hasGlobalQuake &&
          (prefs.getBool(GlobalQuakeService.enabledPreferenceKey) ?? false))
        BackgroundApi.globalQuake,
      if (AppEdition.hasIcl &&
          (prefs.getBool(JianIclService.enabledPreferenceKey) ?? false))
        BackgroundApi.jianIcl,
      if (AppEdition.hasIcl &&
          (prefs.getBool(ChinaEewIclService.enabledPreferenceKey) ?? false))
        BackgroundApi.chinaEewIcl,
    },
    setSourceEnabled: manager.setSourceEnabled,
    whewsCoverageReady: () => whews.hasFullEewCoverage,
    onActiveStatusChanged: onForegroundNotificationChanged == null
        ? null
        : () {
            final active = _backgroundApiConnections?.activeApiStatuses;
            if (active == null) return;
            final formatted = formatForegroundServiceNotification(active);
            onForegroundNotificationChanged(formatted.title, formatted.content);
          },
  );
  _backgroundApiConnections = apiConnections;
  await _configureBackgroundApis(
    prefs,
    apiConnections,
    uiVisible: isStationUiVisible(),
  );

  _backgroundSubscriptions.add(
    manager.onStatusUpdate.listen((update) {
      apiConnections.onStatus(update);
      onSourceStatus(update);
    }),
  );
  _backgroundSubscriptions.add(manager.onQuakeEvent.listen(onQuakeEvent));

  // 先桥接所有事件，再连接基础 API；测站和地图图层不应阻塞列表获取。
  for (final stream in [
    jian.onUnifiedEvent,
    wolfx.onUnifiedEvent,
    whews.onUnifiedEvent,
    nowQuakeCencIr.onUnifiedEvent,
    p2p.onUnifiedEvent,
    mock.onUnifiedEvent,
    sasmex.onUnifiedEvent,
    pewsEew.onUnifiedEvent,
    rhythmKmaEew.onUnifiedEvent,
    rhythmJmaEew.onUnifiedEvent,
    rhythmJmaInformation.onUnifiedEvent,
    if (AppEdition.hasGlobalQuake) globalQuake.onUnifiedEvent,
    if (AppEdition.hasIcl) jianIcl.onUnifiedEvent,
    if (AppEdition.hasIcl) chinaEewIcl.onUnifiedEvent,
  ]) {
    _backgroundSubscriptions.add(
      stream.listen(
        (event) => _handleUnifiedEvent(event, processor, onUnifiedEvent),
      ),
    );
  }
  for (final stream in [
    wolfx.onTsunamiEvent,
    p2p.onTsunamiEvent,
    whews.onTsunamiEvent,
    jian.onTsunamiEvent,
    mock.onTsunamiEvent,
  ]) {
    _backgroundSubscriptions.add(stream.listen(onTsunamiEvent));
  }
  manager.startAll();
  debugPrint('[BackgroundSources] API manager started, visible=${isStationUiVisible()}');

  void handleOfficialCurrent(String source, Map<String, dynamic> data) {
    final event = QuakeEventAdapter.convert(source, data, 0);
    if (event != null) {
      _handleUnifiedEvent(event, processor, onUnifiedEvent);
    }
  }

  if (catalogueWriter != null) {
    final rx = _backgroundCatalogueEvents = ReceivePort();
    rx.listen((dynamic message) {
      if (rx != _backgroundCatalogueEvents || hostedListEpoch != catalogueEpoch) return;
      if (message is (String, UnifiedQuakeData) && message.$1 == 'current') {
        _handleUnifiedEvent(message.$2, processor, onUnifiedEvent);
      } else if (message is (String, SourceStatus) && message.$1 == 'status') {
        onSourceStatus(SourceStatusUpdate('EMSC',message.$2));
      } else {
        FlutterError.reportError(FlutterErrorDetails(exception:StateError('hosted list producer: $message')));
      }
    });
    await catalogueWriter.startPollers({
      if (_isInfoSourceEnabled(prefs, QuakeSourceType.usgs)) 'usgs',
      if (_isInfoSourceEnabled(prefs, QuakeSourceType.emsc)) 'emsc',
      if (_isInfoSourceEnabled(prefs, QuakeSourceType.cwa)) 'cwa',
      if (cencListEnabled) 'cenc',
      if (_isInfoSourceEnabled(prefs, QuakeSourceType.jma_fan)) 'jma',
    }, rx.sendPort);
  } else {
  if (_isInfoSourceEnabled(prefs, QuakeSourceType.usgs)) {
    _backgroundOfficialUsgs = officialUsgs;
    officialUsgs.onListUpdated = (items) => onSourceList('usgs', items);
    officialUsgs.onCurrentUpdated = (data) =>
        handleOfficialCurrent('usgsEqlist', data);
    officialUsgs.start();
  }
  if (_isInfoSourceEnabled(prefs, QuakeSourceType.emsc)) {
    _backgroundOfficialEmsc = officialEmsc;
    officialEmsc.onListUpdated = (items) => onSourceList('emsc', items);
    officialEmsc.onCurrentUpdated = (data) =>
        handleOfficialCurrent('emsc', data);
    officialEmsc.onStatusChanged = (connected) => onSourceStatus(
      SourceStatusUpdate(
        'EMSC',
        connected
            ? SourceStatus.connected
            : officialEmsc.isRunning
            ? SourceStatus.error
            : SourceStatus.disconnected,
      ),
    );
    officialEmsc.start();
  }
  if (_isInfoSourceEnabled(prefs, QuakeSourceType.cwa)) {
    _backgroundOfficialCwa = officialCwa;
    officialCwa.onListUpdated = (items) => onSourceList('cwa', items);
    officialCwa.onCurrentUpdated = (data) =>
        handleOfficialCurrent('cwaEqlist', data);
    officialCwa.start();
  }
  if (cencListEnabled) {
    _backgroundOfficialCenc = officialCenc;
    officialCenc.onListUpdated = (items) => onSourceList('cenc', items);
    officialCenc.start();
  }
  if (_isInfoSourceEnabled(prefs, QuakeSourceType.jma_fan)) {
    _backgroundOfficialJma = officialJma;
    officialJma.onListUpdated = (items) => onSourceList('jma', items);
    officialJma.start();
  }
  }

  void stationStatus(String source, bool connected) {
    onSourceStatus(
      SourceStatusUpdate(
        source,
        connected ? SourceStatus.connected : SourceStatus.error,
      ),
    );
  }

  lmoni.onStatusChanged = (connected) => stationStatus('NIED', connected);
  yahoo.onStatusChanged = (connected) => stationStatus('NIED', connected);
  kma.onStatusChanged = (connected) => stationStatus('KMA', connected);
  cwa.onStatusChanged = (connected) => stationStatus('TREM', connected);
  snet.onStatusChanged = (connected) => stationStatus('S-net', connected);
  seisJs.onStatusChanged = (connected) => stationStatus('SeisJS', connected);
  pAlert.onStatusChanged = (connected) => stationStatus('P-Alert', connected);
  kma.onShakeDetected = (value) => onStationData({
    'kind': 'signal',
    'source': 'kma',
    'action': 'detected',
    'value': value,
    'detectedAt': DateTime.now().toUtc().toIso8601String(),
  });
  kma.onShakeExpired = () =>
      onStationData({'kind': 'signal', 'source': 'kma', 'action': 'expired'});
  cwa.onShakeDetected = (value) => onStationData({
    'kind': 'signal',
    'source': 'trem',
    'action': 'detected',
    'value': value,
    'detectedAt': DateTime.now().toUtc().toIso8601String(),
  });
  cwa.onShakeExpired = () =>
      onStationData({'kind': 'signal', 'source': 'trem', 'action': 'expired'});
  pAlert.onShakeDetected = (value) => onStationData({
    'kind': 'signal',
    'source': 'palert',
    'action': 'detected',
    'value': value,
    'detectedAt': DateTime.now().toUtc().toIso8601String(),
  });
  pAlert.onShakeExpired = () => onStationData({
    'kind': 'signal',
    'source': 'palert',
    'action': 'expired',
  });
  whewsNied.stateNotifier.addListener(() {
    onSourceStatus(SourceStatusUpdate('NIED', _whewsState(whewsNied)));
  });
  whewsSnet.stateNotifier.addListener(() {
    onSourceStatus(SourceStatusUpdate('S-net', _whewsState(whewsSnet)));
  });
  whewsKma.stateNotifier.addListener(() {
    onSourceStatus(SourceStatusUpdate('KMA', _whewsState(whewsKma)));
  });
  jianNied.stateNotifier.addListener(() {
    if (prefs.getString('nied_data_source') == 'jian') {
      onSourceStatus(
        SourceStatusUpdate(
          'NIED',
          _stationSocketState(jianNied.stateNotifier.value),
        ),
      );
    }
  });
  jianSnet.stateNotifier.addListener(() {
    if (prefs.getString('snet_data_source') == 'jian') {
      onSourceStatus(
        SourceStatusUpdate(
          'S-net',
          _stationSocketState(jianSnet.stateNotifier.value),
        ),
      );
    }
  });
  jianKma.stateNotifier.addListener(() {
    if (prefs.getString('kma_data_source') == 'jian') {
      onSourceStatus(
        SourceStatusUpdate(
          'KMA',
          _stationSocketState(jianKma.stateNotifier.value),
        ),
      );
    }
  });

  void reportNiedFailure(Object error, StackTrace stack) {
    MapDragTrace.mark('RQ/stations.background.niedOwnerError');
    onSourceStatus(SourceStatusUpdate('NIED', SourceStatus.error));
    FlutterError.reportError(FlutterErrorDetails(exception:error,stack:stack,library:'Android hosted NIED'));
  }

  final columnEncoder=NiedSourceStationEncoder();
  void routeNiedStations(List<NiedStation> stations,String source,{
    bool fromYahoo=false,bool catalogueOnly=false,Map<String,dynamic>? hostedPayload,
    TransferableTypedData? hostedRows,
  }) {
    if(!_hostedNiedAndroid) {
      final payload=hostedPayload??ForegroundStationPayload.nied(stations,source:source,includeTrackingHistory:false);
      onStationData(catalogueOnly?{...payload,'catalogueOnly':true}:payload);
      return;
    }
    if(source!=_backgroundNiedSource || fromYahoo!=(source=='yahoo') ||
        (source!='yahoo' && source!='lmoni' && source!='kmoni')) return;
    if(catalogueOnly) {
      final payload=hostedPayload??ForegroundStationPayload.nied(stations,source:source,includeTrackingHistory:false);
      _hostedNiedInputs=_hostedNiedInputs.then((_) {
        if(source==_backgroundNiedSource) onStationData({...payload,'catalogueOnly':true});
      }).catchError(reportNiedFailure);
      return;
    }
    _submitHostedNied(source,prefs.getInt('shake_sensitivity')??2,recording,onStationData,
      writeNiedPreparedHistory,payload:hostedPayload,rows:hostedRows,
      columns:hostedRows==null ? columnEncoder.capture(stations,includeCatalogue:true) : null,
      onFailure:reportNiedFailure);
  }

  void routeNiedArray(WhewsStationFrame frame) {
    if(!_hostedNiedAndroid) { onStationData(_whewsNiedPayload(frame)); return; }
    if(frame.source!=_backgroundNiedSource) return;
    _submitHostedNied(frame.source,prefs.getInt('shake_sensitivity')??2,recording,onStationData,
      writeNiedPreparedHistory,arrayFrame:frame,onFailure:reportNiedFailure);
  }

  _backgroundStationSubscriptions.add(
    lmoni.stationStream.listen((stations) {
      if (stations != null) routeNiedStations(stations, _backgroundNiedSource);
    }),
  );
  if (_hostedNiedAndroid) {
    _hostedYahoo = HostedYahooSourceWorker(
      (payload, catalogue, rows) => routeNiedStations(const [], 'yahoo', fromYahoo: true,
          catalogueOnly: catalogue, hostedPayload: payload, hostedRows: rows),
      (connected) => stationStatus('NIED', connected),
      () { if (_backgroundNiedSource == 'yahoo') reportNiedFailure(StateError('Yahoo source worker stopped'),StackTrace.current); },
    );
  }
  _backgroundStationSubscriptions.add(
    yahoo.stationEvents.listen((event) {
      routeNiedStations(
        event.stations,
        'yahoo',
        fromYahoo: true,
        catalogueOnly: event.catalogueOnly,
      );
    }),
  );
  void routeManagedStations(
    Map<String, dynamic> payload, {
    required bool native,
    bool palertDetectionChange = false,
    StationHistoryFrame? relayArchive,
    DateTime? receivedAt,
    bool displayOnly = false,
  }) {
    final forward = onManagedStationData;
    final kind = payload['kind'] as String;
    StationHistoryFrame? archive = relayArchive;
    try {
      if (kind == 'palert') {
        displayOnly = hostedPAlertCatalogueOnly(payload,
            transition: palertDetectionChange);
        final original = payload['originalJson'];
        final snapshot = Map<String, dynamic>.of(payload)
          ..remove('originalJson')
          ..remove('layerSignature');
        final receiptText = payload['receivedTime'];
        final receipt = receiptText is String
            ? DateTime.tryParse(receiptText)
            : null;
        // The same data tick can have a separate detection/expiry transition.
        // Its arrival is this callback; preserve the underlying source time
        // and receipt inside the payload, rather than re-key the data frame.
        final receivedAt = palertDetectionChange ? DateTime.now() : receipt;
        if (receivedAt != null) {
          archive = StationHistoryFrame(
            receivedAt: receivedAt,
            snapshot: snapshot,
            originalJson: original is Map<String, dynamic> ? original : null,
          );
        }
      } else if (receivedAt != null && archive == null) {
        archive = StationHistoryFrame(receivedAt: receivedAt, snapshot: payload);
      } else if (native && archive == null) {
        final prepared = StationHistoryCapture.instance.latestFor(kind);
        if (prepared != null &&
            StationHistoryCapture.matchesDisplayFrame(prepared, payload)) {
          archive = prepared;
        }
      }
    } on Object catch (error) {
      debugPrint('[Managed station archive unavailable] $error');
    }
    forward(displayOnly ? {...payload, 'archiveDisplayOnly': true} : payload, archive);
  }

  _backgroundStationSubscriptions.add(
    kma.stationStream.listen((stations) {
      final relayArchive = kma.relayArchiveFor(stations);
      routeManagedStations(
        relayArchive?.snapshot ??
            ForegroundStationPayload.kma(
              stations,
              dataTime: kma.dataTimeNotifier.value,
              layerSignature: kma.nativeLayerSignature,
            ),
        native: kma.nativeActive,
        relayArchive: relayArchive,
      );
    }),
  );
  _backgroundStationSubscriptions.add(
    cwa.stationStream.listen((stations) {
      routeManagedStations(
        ForegroundStationPayload.cwa(
          stations,
          dataTime: cwa.dataTimeNotifier.value,
          includeOriginalJson: true,
          layerSignature: cwa.nativeLayerSignature,
        ),
        native: cwa.nativeActive,
      );
    }),
  );
  _backgroundStationSubscriptions.add(
    snet.stationStreamFromCallback.listen((stations) {
      routeManagedStations(ForegroundStationPayload.snet(stations),
        native: false, receivedAt: snet.receiptFor(stations) ?? snet.transitionFor(stations),
        displayOnly: stations.isEmpty && snet.transitionFor(stations) == null);
    }),
  );
  _backgroundStationSubscriptions.add(
    seisJs.stationStream.listen((stations) {
      routeManagedStations(
        ForegroundStationPayload.seisjs(
          stations,
          dataTime: seisJs.dataTimeNotifier.value,
          includeOriginalJson: true,
          layerSignature: seisJs.nativeLayerSignature,
        ),
        native: seisJs.nativeActive,
      );
    }),
  );
  _backgroundStationSubscriptions.add(
    pAlert.stationStream.listen((stations) {
      final snapshot = pAlert.historySnapshot(includeOriginalJson: true);
      final signature = pAlert.nativeLayerSignature;
      routeManagedStations(
        signature.isNotEmpty
            ? {...snapshot, 'layerSignature': signature}
            : snapshot,
        native: pAlert.nativeActive,
      );
    }),
  );
  pAlert.onDetectionChanged = (snapshot) {
    final payload = pAlert.historySnapshot(includeOriginalJson: true);
    final signature = pAlert.nativeLayerSignature;
    routeManagedStations(
      signature.isNotEmpty
          ? {...payload, 'layerSignature': signature}
          : payload,
      native: pAlert.nativeActive,
      palertDetectionChange: true,
    );
  };
  // WHEWS/Jian aliases keep the selected wire identity used by the UI.
  // Archive keys and station schema stay canonical for replay.
  void routeArrayKmaSnet(WhewsStationFrame frame) {
    final isKma = frame.kind == WhewsStationKind.kma;
    final payload = isKma ? _whewsKmaPayload(frame) : _whewsSnetPayload(frame);
    final forward = onManagedStationData;
    if (prefs.getString(isKma ? 'kma_data_source' : 'snet_data_source') != frame.source) return;
    final receipt = frame.receivedAt;
    final clear = frame.coordinates.isEmpty && frame.values.isEmpty;
    StationHistoryFrame? archive;
    if (isKma) {
      // Run the exact external KMA hold/history policy even between recording
      // windows. This owner never opens a socket or registers UI listeners.
      if (_arrayKmaArchiveSource != frame.source) {
        _arrayKmaArchive?.dispose();
        _arrayKmaArchive = KmaMonitorService.externalArchive()
          ..setExternalInputEnabled(true);
        _arrayKmaArchiveSource = frame.source;
      }
      final projection = _arrayKmaArchive!;
      if (clear) {
        projection.resetRealtimeState();
      } else {
        projection.setIntensityHoldFrames(prefs.getInt('kma_intensity_hold_frames') ?? 1);
        final before = projection.dataTimeNotifier.value;
        projection.ingestExternalFrame(timestamp: frame.dataTime,
          coordinates: frame.coordinates, values: frame.values);
        if (before == projection.dataTimeNotifier.value) {
          // The existing KMA consumer rejects stale/invalid frames as well.
          if (recording()) debugPrint('[Managed KMA] source frame rejected by KMA projection');
        } else if (receipt != null) {
          archive = StationHistoryFrame(receivedAt: receipt,
            snapshot: ForegroundStationPayload.kma(projection.stations, dataTime: frame.dataTime),
            originalJson: frame.originalJson);
        }
      }
    } else if (!clear && receipt != null) {
      if (frame.coordinates.length != frame.values.length) {
        throw const FormatException('S-net array coordinate/value length mismatch');
      }
      final rows = List.generate(frame.coordinates.length, (i) {
        final raw = frame.values[i];
        final active = whewsNiedSnetValueIsValid(raw);
        final code = frame.codes.length == frame.coordinates.length
            ? frame.codes[i] : 'WHEWS-SNET-${i + 1}';
        return SnetStation(code: code, name: code, coordinate: frame.coordinates[i],
          depth: 0, network: frame.source == 'jian' ? 'Jian' : 'WHEWS', type: 'velocity')
          ..shindo = active ? raw : -3.0
          ..intensity = active ? raw : null
          ..level = active ? ShindoColorUtil.shindoToRawLevel(raw) : -1
          ..isActive = active
          ..lastUpdate = frame.dataTime;
      }, growable: false);
      archive = StationHistoryFrame(receivedAt: receipt,
        snapshot: ForegroundStationPayload.snet(rows), originalJson: frame.originalJson);
    }
    final clearAt = frame.transitionAt;
    if (clear && clearAt != null) {
      archive = StationHistoryFrame(receivedAt: clearAt,
        snapshot: isKma ? ForegroundStationPayload.kma(const [], dataTime:null)
            : ForegroundStationPayload.snet(const []));
    }
    if (isKma) {
      // Late UI subscribers render the background owner's hold-adjusted view.
      // Refeeding a cached original into the live detector would replay alerts.
      payload['initialStations'] = archive?.snapshot['stations'] ??
          ForegroundStationPayload.kma(_arrayKmaArchive!.stations,
            dataTime: _arrayKmaArchive!.dataTimeNotifier.value)['stations'];
    }
    forward(clear && receipt == null && clearAt == null ? {...payload, 'archiveDisplayOnly': true} : payload, archive);
  }

  _backgroundStationSubscriptions.add(
    whewsNied.frameStream.listen(routeNiedArray),
  );
  _backgroundStationSubscriptions.add(
    whewsSnet.frameStream.listen(routeArrayKmaSnet),
  );
  _backgroundStationSubscriptions.add(
    whewsKma.frameStream.listen(routeArrayKmaSnet),
  );
  _backgroundStationSubscriptions.add(
    jianNied.frameStream.listen(
      routeNiedArray,
    ),
  );
  _backgroundStationSubscriptions.add(
    jianSnet.frameStream.listen(routeArrayKmaSnet),
  );
  _backgroundStationSubscriptions.add(
    jianKma.frameStream.listen(routeArrayKmaSnet),
  );

  _backgroundAuxSubscriptions.add(
    lpgm.snapshotStream.listen((snapshot) {
      routeManagedStations(ForegroundStationPayload.lpgm(snapshot),
        native: false, receivedAt: lpgm.receiptFor(snapshot));
    }),
  );
  for (final entry in fdsnStations.entries) {
    _backgroundAuxSubscriptions.add(
      entry.value.stationStream.listen((stations) {
        onStationData(
          ForegroundStationPayload.fdsnStations(entry.key, stations),
        );
      }),
    );
  }
  _backgroundAuxSubscriptions.add(
    fdsnMotion.sampleStream.listen((sample) {
      onStationData(ForegroundStationPayload.fdsnMotion(sample));
    }),
  );
  _backgroundAuxSubscriptions.add(
    fanRadar.frameStream.listen((frame) {
      if (frame != null)
        onStationData(ForegroundStationPayload.fanRadar(frame));
    }),
  );
  _backgroundAuxSubscriptions.add(
    fanSatellite.frameStream.listen((frame) {
      if (frame != null) {
        onStationData(ForegroundStationPayload.fanSatellite(frame));
      }
    }),
  );
  _backgroundAuxSubscriptions.add(
    jmaRadar.frameStream.listen((frame) {
      if (frame != null)
        onStationData(ForegroundStationPayload.jmaRadar(frame));
    }),
  );
  _backgroundAuxSubscriptions.add(
    jmaSatelliteCloud.frameStream.listen((frame) {
      if (frame != null) {
        onStationData(ForegroundStationPayload.jmaSatelliteCloud(frame));
      }
    }),
  );
  _backgroundAuxSubscriptions.add(
    nsmcSatelliteCloud.frameStream.listen((frame) {
      if (frame != null) {
        onStationData(ForegroundStationPayload.nsmcSatelliteCloud(frame));
      }
    }),
  );
  _backgroundAuxSubscriptions.add(
    precipitation.frameStream.listen((frame) {
      if (frame != null) {
        onStationData(ForegroundStationPayload.cmaPrecipitation(frame));
      }
    }),
  );
  volcanoMap.onSitesUpdated = (sites) {
    onStationData(ForegroundStationPayload.volcanoSites(sites));
  };
  typhoon.onActiveTyphoonsChanged = (items) {
    onAuxData({
      'kind': 'typhoon',
      'items': items.map((item) => item.toMap()).toList(growable: false),
    });
  };
  cmaWeather.stateNotifier.addListener(() {
    onAuxData(
      ForegroundStationPayload.cmaWeather(cmaWeather.stateNotifier.value),
    );
  });
  chinaWeather.onLocalAlarmChanged = (alarm) {
    onAuxData({'kind': 'chinaWeatherAlarm', 'alarm': alarm?.toMap()});
  };
  jmaWeather.stateNotifier.addListener(() {
    onAuxData(
      ForegroundStationPayload.jmaWeather(jmaWeather.stateNotifier.value),
    );
  });
  jmaLpgm.latestNotifier.addListener(() {
    onAuxData({'kind': 'jmaLpgm', 'bulletin': jmaLpgm.latest?.toMap()});
  });
  jmaMegaquake.activeNotifier.addListener(() {
    onAuxData({
      'kind': 'jmaMegaquake',
      'items': jmaMegaquake.active
          .map((item) => item.toMap())
          .toList(growable: false),
    });
  });
  _reportHostedPAlertUnavailable = () {
    onSourceStatus(SourceStatusUpdate('P-Alert', SourceStatus.error));
    MapDragTrace.mark('RQ/stations.hosted.palert.nativeUnavailable');
    debugPrint('[Hosted P-Alert] native worker unavailable; not starting a Dart connection');
  };
  {
    HostedStationSourceWorker makeWorker({
      required String kind,
      required String signalSource,
      required String statusSource,
    }) => HostedStationSourceWorker(
      kind: kind,
      onFrame: onHostedStationWorkerFrame,
      onStatus: (connected) => stationStatus(statusSource, connected),
      onSignal: (level, occurredAt) => onStationData({
        'kind': 'signal',
        'source': signalSource,
        'action': level == null ? 'expired' : 'detected',
        if (level != null) 'value': level,
        if (occurredAt != null) 'detectedAt': occurredAt,
      }),
      onFailure: () {
        onSourceStatus(SourceStatusUpdate(statusSource, SourceStatus.error));
        MapDragTrace.mark('RQ/stations.hosted.$kind.workerError');
        debugPrint('[Hosted station] $kind worker exited unexpectedly; no legacy connection started');
      },
    )..setRecording(recording());

    _backgroundSeisJsWorker = makeWorker(kind: 'seisjs', signalSource: 'seisjs',
        statusSource: 'SeisJS');
    if (AppEdition.hasPAlertStations && NativeStationRuntime.supported) {
      _backgroundPAlertWorker = makeWorker(kind: 'palert', signalSource: 'palert',
          statusSource: 'P-Alert')
          ..setSensitivity(prefs.getInt('shake_sensitivity') ?? 2);
    }
    _backgroundCwaWorker = makeWorker(
      kind: 'cwa',
      signalSource: 'trem',
      statusSource: 'TREM',
    );
    _backgroundKmaWorker = makeWorker(
      kind: 'kma',
      signalSource: 'kma',
      statusSource: 'KMA',
    );
  }
  _backgroundUiVisible = isStationUiVisible();
  _pausedBackgroundStations = backgroundStationVisibilityPlan(
    previous: const {},
    uiVisible: _backgroundUiVisible,
    read: prefs.getBool,
  ).paused;
  await _applyBackgroundStationConnections(
    prefs,
    BackgroundStationConnection.values.toSet(),
    initial: true,
  );

  cencCmt.onListUpdated = (items) => onCmtList('cencCmt', items);
  usgsCmt.onListUpdated = (items) => onCmtList('usgsCmt', items);
  jmaCmt.onListUpdated = (items) => onCmtList('jmaCmt', items);
  fnetCmt.onListUpdated = (items) => onCmtList('fnetCmt', items);
  hinetAquaCmt.onListUpdated = (items) => onCmtList('hinetAquaCmt', items);
  _syncUiOnlyBackgroundLayers(prefs, uiVisible: _backgroundUiVisible);
  jmaLpgm.start();
  jmaMegaquake.start();

  if (savedLat != null && savedLng != null) {
    if (LocalWeatherRegion.usesJapan(savedLat, savedLng)) {
      unawaited(jmaWeather.startForLocation(savedLat, savedLng));
    } else if (LocalWeatherRegion.usesChina(savedLat, savedLng)) {
      unawaited(cmaWeather.startForLocation(savedLat, savedLng));
      chinaWeather.setLocalAnchor(savedLat, savedLng);
      chinaWeather.setAdminLevel(
        switch (prefs.getString('weather_alarm_local_level') ?? 'county') {
          'province' => ChinaWeatherAdminLevel.province,
          'city' => ChinaWeatherAdminLevel.city,
          _ => ChinaWeatherAdminLevel.county,
        },
      );
      if (prefs.getBool('weather_alarm_local_only') ?? true) {
        chinaWeather.start(intervalSeconds: 90);
      }
    }
  }

  // 定期清理过期 slot，避免内存无限增长
  _backgroundTimers.add(
    Timer.periodic(const Duration(minutes: 1), (_) {
      processor.prune();
    }),
  );

  dispatchEditionSources(
    hasGlobalQuake: AppEdition.hasGlobalQuake,
    hasIcl: AppEdition.hasIcl,
    isEnabled: (source) => manager.isSourceEnabled(switch (source) {
      EditionSourceStart.globalQuake => globalQuake.name,
      EditionSourceStart.jianIcl => jianIcl.name,
      EditionSourceStart.chinaEewIcl => chinaEewIcl.name,
    }),
    connect: (source) {
      switch (source) {
        case EditionSourceStart.globalQuake:
          globalQuake.connect();
        case EditionSourceStart.jianIcl:
          jianIcl.connect();
        case EditionSourceStart.chinaEewIcl:
          chinaEewIcl.connect();
      }
    },
  );

  _backgroundSettings = initialSettings;
}


/// 停止前台服务 isolate 中的所有连接，供服务退出和设置重载使用。
Future<void> stopBackgroundSources() async {
  _backgroundCatalogueEvents?.close();
  _backgroundCatalogueEvents = null;
  if (_hostedNiedAndroid) _stopHostedNied();
  _backgroundSettings = null;
  _backgroundUiVisible = false;
  _backgroundUiLayersResumeTimer?.cancel();
  _backgroundUiLayersResumeTimer = null;
  _backgroundApiConnections?.dispose();
  _backgroundApiConnections = null;
  _pausedBackgroundStations = {};
  _backgroundFdsnStatusTimer?.cancel();
  _backgroundFdsnStatusTimer = null;
  for (final kind in _hostedArchiveRoutes.keys) { _onClearHostedStationSeed?.call(kind); }
  _hostedArchiveRoutes.clear();
  _onClearHostedStationSeed = null;
  _reportHostedPAlertUnavailable = null;
  _onBackgroundStationData = null;
  _backgroundSeenStatePersistTimer?.cancel();
  _backgroundSeenStatePersistTimer = null;
  for (final timer in _backgroundTimers) {
    timer.cancel();
  }
  _backgroundTimers.clear();
  for (final subscription in _backgroundSubscriptions) {
    await subscription.cancel();
  }
  _backgroundSubscriptions.clear();
  for (final subscription in _backgroundStationSubscriptions) {
    await subscription.cancel();
  }
  _backgroundStationSubscriptions.clear();
  for (final subscription in _backgroundCmtSubscriptions) {
    await subscription.cancel();
  }
  _backgroundCmtSubscriptions.clear();
  for (final subscription in _backgroundAuxSubscriptions) {
    await subscription.cancel();
  }
  _backgroundAuxSubscriptions.clear();
  _backgroundNiedMonitor?.hostedPhysicalRequest = null;
  _backgroundNiedMonitor?.stop();
  if (_backgroundNiedMonitor != null) NiedBackgroundWorker.instance.stop();
  _backgroundLmoni?.stop();
  _hostedYahoo?.stop();
  _hostedYahoo = null;
  _backgroundYahoo?.stop();
  await _backgroundKmaWorker?.stop();
  await _backgroundCwaWorker?.stop();
  _backgroundKmaWorker = null;
  _backgroundCwaWorker = null;
  await _backgroundSeisJsWorker?.stop();
  await _backgroundPAlertWorker?.stop();
  _backgroundSeisJsWorker = null;
  _backgroundPAlertWorker = null;
  _backgroundKma?.disconnect();
  _backgroundCwa?.stop();
  _backgroundSnet?.stopMonitoring();
  _backgroundSeisJs?.disconnect();
  _backgroundPAlert?.stop();
  _backgroundWhewsNied?.stop();
  _backgroundWhewsSnet?.stop();
  _backgroundWhewsKma?.stop();
  _backgroundJianNied?.dispose();
  _backgroundJianSnet?.dispose();
  _backgroundJianKma?.dispose();
  _backgroundCencCmt?.stop();
  _backgroundUsgsCmt?.stop();
  _backgroundJmaCmt?.stop();
  _backgroundFnetCmt?.stop();
  _backgroundHinetAquaCmt?.stop();
  _backgroundLpgm?.stop();
  for (final service in _backgroundFdsnStations.values) {
    service.stop();
  }
  _backgroundFdsnMotion?.disconnect();
  _backgroundFanRadar?.stop();
  _backgroundCmaPrecipitation?.stop();
  _backgroundFanSatellite?.stop();
  _backgroundJmaRadar?.stop();
  _backgroundJmaSatelliteCloud?.stop(clear: true);
  _backgroundNsmcSatelliteCloud?.stop(clear: true);
  _backgroundVolcanoMap?.stop();
  _backgroundTyphoon?.stop();
  _backgroundChinaWeather?.stop();
  _backgroundCmaWeather?.dispose();
  _backgroundJmaWeather?.dispose();
  _backgroundJmaLpgm?.dispose();
  _backgroundJmaMegaquake?.dispose();
  _backgroundLmoni = null;
  _backgroundNiedMonitor = null;
  _backgroundYahoo = null;
  _arrayKmaArchive?.dispose();
  _arrayKmaArchive = null;
  _arrayKmaArchiveSource = null;
  _backgroundKma = null;
  _backgroundCwa = null;
  _backgroundSnet = null;
  _backgroundSeisJs = null;
  _backgroundPAlert = null;
  _backgroundWhewsNied = null;
  _backgroundWhewsSnet = null;
  _backgroundWhewsKma = null;
  _backgroundJianNied = null;
  _backgroundJianSnet = null;
  _backgroundJianKma = null;
  _backgroundCencCmt = null;
  _backgroundUsgsCmt = null;
  _backgroundJmaCmt = null;
  _backgroundFnetCmt = null;
  _backgroundHinetAquaCmt = null;
  _backgroundLpgm = null;
  _backgroundFdsnStations.clear();
  _backgroundFdsnMotion = null;
  _backgroundFanRadar = null;
  _backgroundCmaPrecipitation = null;
  _backgroundFanSatellite = null;
  _backgroundJmaRadar = null;
  _backgroundJmaSatelliteCloud = null;
  _backgroundNsmcSatelliteCloud = null;
  _backgroundVolcanoMap = null;
  _backgroundTyphoon = null;
  _backgroundChinaWeather = null;
  _backgroundCmaWeather = null;
  _backgroundJmaWeather = null;
  _backgroundJmaLpgm = null;
  _backgroundJmaMegaquake = null;
  _backgroundOfficialUsgs?.stop();
  _backgroundOfficialUsgs?.onCurrentUpdated = null;
  _backgroundOfficialUsgs?.onListUpdated = null;
  _backgroundOfficialEmsc?.stop();
  _backgroundOfficialEmsc?.onCurrentUpdated = null;
  _backgroundOfficialEmsc?.onListUpdated = null;
  _backgroundOfficialEmsc?.onStatusChanged = null;
  _backgroundOfficialCwa?.stop();
  _backgroundOfficialCwa?.onCurrentUpdated = null;
  _backgroundOfficialCwa?.onListUpdated = null;
  _backgroundOfficialCenc?.stop();
  _backgroundOfficialCenc?.onListUpdated = null;
  _backgroundOfficialJma?.stop();
  _backgroundOfficialJma?.onListUpdated = null;
  _backgroundOfficialUsgs = null;
  _backgroundOfficialEmsc = null;
  _backgroundOfficialCwa = null;
  _backgroundOfficialCenc = null;
  _backgroundOfficialJma = null;
  _backgroundManager?.getSource<JianService>()?.dispose();
  _backgroundManager?.getSource<JianIclService>()?.disconnect();
  _backgroundManager?.getSource<ChinaEewIclService>()?.disconnect();
  _backgroundManager?.reset();
  _backgroundManager = null;
  _backgroundEventProcessor = null;
}

SourceStatus _whewsState(WhewsStationService service) {
  return _stationSocketState(service.stateNotifier.value);
}

SourceStatus _stationSocketState(WhewsSocketState state) {
  return switch (state) {
    WhewsSocketState.connected => SourceStatus.connected,
    WhewsSocketState.connecting => SourceStatus.connecting,
    WhewsSocketState.disconnected => SourceStatus.disconnected,
    WhewsSocketState.unauthorized ||
    WhewsSocketState.error => SourceStatus.error,
  };
}

Map<String, dynamic> _whewsNiedPayload(WhewsStationFrame frame) => {
  if (frame.originalJson != null) 'originalJson': frame.originalJson,
  'kind': 'whewsNied',
  'source': frame.source,
  'codes': frame.codes,
  'names': frame.names,
  'regions': frame.regions,
  'stationTypes': frame.stationTypes,
  'dataTime': frame.dataTime.toIso8601String(),
  'coordinates': frame.coordinates
      .map((value) => {'lat': value.latitude, 'lng': value.longitude})
      .toList(growable: false),
  'values': frame.values,
  'pga': frame.pga,
  'pgv': frame.pgv,
};

Map<String, dynamic> _whewsSnetPayload(WhewsStationFrame frame) => {
  if (frame.originalJson != null) 'originalJson': frame.originalJson,
  'kind': 'whewsSnet',
  'source': frame.source,
  'codes': frame.codes,
  'dataTime': frame.dataTime.toIso8601String(),
  'coordinates': frame.coordinates
      .map((value) => {'lat': value.latitude, 'lng': value.longitude})
      .toList(growable: false),
  'values': frame.values,
};

Map<String, dynamic> _whewsKmaPayload(WhewsStationFrame frame) => {
  if (frame.originalJson != null) 'originalJson': frame.originalJson,
  'kind': 'whewsKma',
  'source': frame.source,
  'dataTime': frame.dataTime.toIso8601String(),
  'coordinates': frame.coordinates
      .map((value) => {'lat': value.latitude, 'lng': value.longitude})
      .toList(growable: false),
  'values': frame.values,
};

void _startBackgroundJianStations(
  SharedPreferences prefs, {
  required JianStationService nied,
  required JianStationService snet,
  required JianStationService kma,
  Set<String> only = const {'nied', 'snet', 'kma'},
}) {
  if (only.contains('nied') &&
      (prefs.getBool('api_source_nied_monitor_enabled') ?? true) &&
      prefs.getString('nied_data_source') == 'jian') {
    nied.start();
  }
  if (only.contains('snet') &&
      (prefs.getBool('api_source_snet_enabled') ?? true) &&
      prefs.getString('snet_data_source') == 'jian') {
    snet.start();
  }
  if (only.contains('kma') &&
      (prefs.getBool('api_source_kma_pews_enabled') ?? true) &&
      prefs.getString('kma_data_source') == 'jian') {
    kma.start();
  }
}

void _startBackgroundWhewsStations(
  SharedPreferences prefs, {
  required WhewsStationService whewsNied,
  required WhewsStationService whewsSnet,
  required WhewsStationService whewsKma,
  Set<String> only = const {'nied', 'snet', 'kma'},
}) {
  final apiEnabled = prefs.getBool(WhewsService.enabledPreferenceKey) ?? false;
  if (only.contains('nied') &&
      apiEnabled &&
      (prefs.getBool('api_source_nied_monitor_enabled') ?? true) &&
      prefs.getString('nied_data_source') == 'whews' &&
      (prefs.getBool('api_source_whews_nied_enabled') ?? false)) {
    whewsNied.start();
  }
  if (only.contains('snet') &&
      apiEnabled &&
      (prefs.getBool('api_source_snet_enabled') ?? true) &&
      prefs.getString('snet_data_source') == 'whews' &&
      (prefs.getBool('api_source_whews_snet_enabled') ?? false)) {
    whewsSnet.start();
  }
  if (only.contains('kma') &&
      apiEnabled &&
      (prefs.getBool('api_source_kma_pews_enabled') ?? true) &&
      prefs.getString('kma_data_source') == 'whews' &&
      (prefs.getBool('api_source_whews_kma_station_enabled') ?? false)) {
    whewsKma.start();
  }
}

bool _isInfoSourceEnabled(SharedPreferences prefs, QuakeSourceType source) {
  return (prefs.getDouble('source_mag_filter_${source.name}') ?? 0) >= 0;
}

Map<String, DateTime> _readSeenRows(
  SharedPreferences prefs,
  String preferenceKey,
  Duration ttl,
) {
  final now = DateTime.now().toUtc();
  final result = <String, DateTime>{};
  for (final row in prefs.getStringList(preferenceKey) ?? const <String>[]) {
    final separator = row.lastIndexOf('|');
    if (separator <= 0 || separator >= row.length - 1) continue;
    final seenMilliseconds = int.tryParse(row.substring(separator + 1));
    if (seenMilliseconds == null) continue;
    final seenAt = DateTime.fromMillisecondsSinceEpoch(
      seenMilliseconds,
      isUtc: true,
    );
    if (now.difference(seenAt) <= ttl) {
      result[row.substring(0, separator)] = seenAt;
    }
  }
  return result;
}

Future<void> _persistBackgroundSeenState(
  SharedPreferences prefs,
  BackgroundEventProcessor processor,
) async {
  // SharedPreferences 在不同 isolate 中各自缓存，合并前必须刷新磁盘状态。
  await prefs.reload();
  await _persistSeenRows(
    prefs,
    BackgroundEventProcessor.seenUsgsInfoBodyKeysPreferenceKey,
    processor.seenUsgsInfoBodyKeys,
    const Duration(hours: 24),
  );
  await _persistSeenRows(
    prefs,
    BackgroundEventProcessor.seenEmscInfoBodyKeysPreferenceKey,
    processor.seenEmscInfoBodyKeys,
    const Duration(hours: 24),
  );
  await _persistSeenRows(
    prefs,
    BackgroundEventProcessor.seenCwaInfoBodyKeysPreferenceKey,
    processor.seenCwaInfoBodyKeys,
    const Duration(hours: 24),
  );
  await _persistSeenRows(
    prefs,
    BackgroundEventProcessor.seenNoUpdateInfoEventsPreferenceKey,
    processor.seenNoUpdateInfoEvents,
    const Duration(hours: 48),
    maxEntries: 500,
  );
  await _persistSeenRows(
    prefs,
    BackgroundEventProcessor.seenUnifiedInfoEventsPreferenceKey,
    processor.seenUnifiedInfoEvents,
    const Duration(hours: 48),
    maxEntries: 1000,
  );
  await _persistAcceptedEewRows(prefs, processor.acceptedEewReportNums);
  await _persistSeenRows(
    prefs,
    BackgroundEventProcessor.canceledEewEventsPreferenceKey,
    processor.canceledEewEvents,
    const Duration(hours: 24),
    maxEntries: 200,
  );
}

Future<void> _persistSeenRows(
  SharedPreferences prefs,
  String preferenceKey,
  Map<String, DateTime> processorValues,
  Duration ttl, {
  int? maxEntries,
}) async {
  final merged = _readSeenRows(prefs, preferenceKey, ttl)
    ..addAll(processorValues);
  var entries = merged.entries.toList()
    ..sort((a, b) => a.value.compareTo(b.value));
  if (maxEntries != null && entries.length > maxEntries) {
    entries = entries.sublist(entries.length - maxEntries);
  }
  await prefs.setStringList(
    preferenceKey,
    entries
        .map((entry) => '${entry.key}|${entry.value.millisecondsSinceEpoch}')
        .toList(growable: false),
  );
}

Map<String, int> _readAcceptedEewRows(SharedPreferences prefs) {
  return _readAcceptedEewStates(prefs)
      .map((key, value) => MapEntry(key, value.reportNum));
}

Map<String, _AcceptedEewState> _readAcceptedEewStates(SharedPreferences prefs) {
  final now = DateTime.now().toUtc();
  final result = <String, _AcceptedEewState>{};
  final rows =
      prefs.getStringList(
        BackgroundEventProcessor.acceptedEewReportNumsPreferenceKey,
      ) ??
      const <String>[];
  for (final row in rows) {
    final timeSeparator = row.lastIndexOf('|');
    if (timeSeparator <= 0 || timeSeparator >= row.length - 1) continue;
    final reportSeparator = row.lastIndexOf('|', timeSeparator - 1);
    if (reportSeparator <= 0) continue;
    final reportNum = int.tryParse(
      row.substring(reportSeparator + 1, timeSeparator),
    );
    final seenMilliseconds = int.tryParse(row.substring(timeSeparator + 1));
    if (reportNum == null || seenMilliseconds == null) continue;
    final seenAt = DateTime.fromMillisecondsSinceEpoch(
      seenMilliseconds,
      isUtc: true,
    );
    if (now.difference(seenAt) <= const Duration(hours: 24)) {
      final key = row.substring(0, reportSeparator);
      final previous = result[key];
      if (previous == null ||
          reportNum > previous.reportNum ||
          (reportNum == previous.reportNum &&
              seenAt.isAfter(previous.seenAt))) {
        result[key] = _AcceptedEewState(reportNum, seenAt);
      }
    }
  }
  return result;
}

Future<void> _persistAcceptedEewRows(
  SharedPreferences prefs,
  Map<String, int> processorValues,
) async {
  final merged = _readAcceptedEewStates(prefs);
  final now = DateTime.now().toUtc();
  for (final entry in processorValues.entries) {
    final previous = merged[entry.key];
    if (previous == null || entry.value > previous.reportNum) {
      merged[entry.key] = _AcceptedEewState(entry.value, now);
    }
  }
  final entries = merged.entries.toList()
    ..sort((a, b) => a.value.seenAt.compareTo(b.value.seenAt));
  if (entries.length > 100) {
    entries.removeRange(0, entries.length - 100);
  }
  await prefs.setStringList(
    BackgroundEventProcessor.acceptedEewReportNumsPreferenceKey,
    entries
        .map(
          (entry) =>
              '${entry.key}|${entry.value.reportNum}|${entry.value.seenAt.millisecondsSinceEpoch}',
        )
        .toList(growable: false),
  );
}

class _AcceptedEewState {
  const _AcceptedEewState(this.reportNum, this.seenAt);

  final int reportNum;
  final DateTime seenAt;
}

/// 处理统一事件：先经过 [BackgroundEventProcessor] 统一过滤/合并，
/// 只把已接纳结果交给服务回调；后台系统通知由服务处理，UI 效果交给主 isolate。
void _handleUnifiedEvent(
  UnifiedQuakeData event,
  BackgroundEventProcessor processor,
  void Function(UnifiedQuakeData event, bool isUpdate) onUnifiedEvent,
) {
  if (!AppEdition.allowsUnifiedSource(event.source)) return;
  final result = processor.process(event);
  if (result.type == BackgroundEventResultType.dropped ||
      result.event == null) {
    return;
  }

  onUnifiedEvent(result.event!, result.isUpdate);
}
