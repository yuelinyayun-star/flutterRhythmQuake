import 'dart:async';
import 'dart:collection';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:flutter/foundation.dart' show visibleForTesting, debugPrint;

import '../../models/weather_alarm.dart';
import '../../models/unified_quake_data.dart';
import '../../models/whews_catalog.dart';
import '../../models/volcano_event_data.dart';
import '../../models/source_status.dart';
import '../../models/tsunami_message.dart';
import '../quake_event_adapter.dart';
import '../native_jma_tsunami.dart';
import '../native_whews_connection.dart';
import '../live_display_time.dart';
import '../epicenter_region_service.dart';
import 'ashfall_native_unavailable.dart';
import 'base_source.dart';
import 'jma_ashfall_forecast_service.dart';
import 'native_whews_ashfall_enrichment.dart'
    if (dart.library.io) 'native_whews_ashfall_enrichment_io.dart';
import 'native_whews_ingress_stub.dart'
    if (dart.library.io) 'native_whews_ingress_io.dart';
import 'noaa_tsunami_area_service.dart';
import 'incois_tsunami_detail_service.dart';
import 'tsunami_bulletin_service.dart';
import 'whews_socket_client.dart';

class WhewsService extends BaseSourceService {
  WhewsService({
    String apiToken = '',
    JmaAshfallForecastService? ashfallForecastService,
    this.nativeAshfallEnrichmentForTest,
    NoaaTsunamiAreaService? noaaTsunamiAreaService,
    IncoisTsunamiDetailService? incoisTsunamiDetailService,
    TsunamiBulletinService? tsunamiBulletinService,
    DateTime Function()? now,
    this.socketFactory,
    String? loopbackUrlForTest,
    this.legacyIngressForTest = false,
    this.legacyLifecycleForTest = false,
    this.legacyEnvelopeForTest = false,
    this.legacyJmaProjectionForTest = false,
    this.legacyKmaProjectionForTest = false,
    this.legacyCwaProjectionForTest = false,
    this.legacyCeaProjectionForTest = false,
    this.legacySaProjectionForTest = false,
    this.legacyPtwcProjectionForTest = false,
    this.legacyNtwcProjectionForTest = false,
    this.legacyIncoisProjectionForTest = false,
    this.legacyCwaTsunamiProjectionForTest = false,
    this.legacyCatProjectionForTest = false,
    this.legacyNmefcSnapshotForTest = false,
    this.legacyInternationalSnapshotForTest = false,
    this.legacyPtwcDetailForTest = false,
    this.legacyNtwcDetailForTest = false,
    this.legacyIncoisDetailForTest = false,
    this.legacyIncoisRouteForTest = false,
    this.legacyNmefcDetailForTest = false,
    this.legacyWeatherAlarmForTest = false,
    this.legacyUsgsCatalogForTest = false,
    this.legacyJmaCatalogForTest = false,
    this.legacyEarlyEstCatalogForTest = false,
    this.legacyVa60ForTest = false,
    this.legacyVa53ForTest = false,
    this.legacyEmscCatalogForTest = false,
    this.legacyGsrasCatalogForTest = false,
    this.legacyGeoNetAfadCatalogForTest = false,
    this.legacyBmkgIgpNoaCatalogForTest = false,
    this.legacyRegionalCatalogForTest = false,
    this.legacyRemainingRegionalCatalogForTest = false,
    this.legacySgcFunvisisCatalogForTest = false,
    this.legacySpecializedCatalogForTest = false,
    this.legacyCencCatalogForTest = false,
    this.legacyKmaCatalogForTest = false,
    this.legacyCwaCatalogForTest = false,
    this.weatherClockForTest,
  }) : _now = now ?? DateTime.now,
       _apiToken = apiToken.trim(),
       _loopbackUrlForTest = _checkedLoopback(loopbackUrlForTest, apiToken),
       _ashfallForecastService =
           ashfallForecastService ?? JmaAshfallForecastService(),
       _noaaTsunamiAreaService =
           noaaTsunamiAreaService ?? NoaaTsunamiAreaService(),
       _incoisTsunamiDetailService =
           incoisTsunamiDetailService ?? IncoisTsunamiDetailService(),
       _tsunamiBulletinService =
           tsunamiBulletinService ?? TsunamiBulletinService();

  static const String enabledPreferenceKey = 'api_source_whews_enabled';
  // 当前国内站的 /ws/all 已合并 CEA/CEA-PR 与其他预警、情报源。
  // 测站仍按各自的专用路径由 BackgroundStationConnection 管理。
  static const String aggregateUrl = 'wss://api.2v8.cn/ws/all';
  static const nativeIngressExperiment =
      bool.fromEnvironment('RQ_NATIVE_WHEWS_LOOPBACK_INGRESS') ||
      WhewsSocketClient.nativeLoopbackOwner;
  static const defaultServerPreferenceKey = 'whews_default_server_index';
  static List<String> get serverOptions => [
    for (final url in NativeWhewsConnection.prepare({
      'op': 'endpoints',
      'url': aggregateUrl,
    }) as List)
      Uri.parse(url as String).host,
  ];
  static const int adapterOrigin = 3;
  static const Set<String> tsunamiSources = {
    'tsunami',
    'jma_tsunami',
    'ptwc',
    'ntwc',
    'incois',
    'cat_tsunami',
    'cwa_tsunami',
  };

  static String? _checkedLoopback(String? value, String credential) {
    if (value == null) return null;
    final uri = Uri.tryParse(value);
    if (credential.trim().isNotEmpty ||
        uri == null ||
        uri.scheme != 'ws' ||
        uri.host != '127.0.0.1' ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.path != '/ws/all' ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError('WHEWS fixture requires a credential-free loopback');
    }
    return uri.toString();
  }

  final String? _loopbackUrlForTest;
  @visibleForTesting
  final bool legacyIngressForTest;
  @visibleForTesting
  final bool legacyLifecycleForTest;
  @visibleForTesting
  final bool legacyEnvelopeForTest;
  @visibleForTesting
  final bool legacyJmaProjectionForTest;
  bool get _nativeJmaProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyJmaProjectionForTest;
  @visibleForTesting
  final bool legacyKmaProjectionForTest;
  bool get _nativeKmaProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyKmaProjectionForTest;
  @visibleForTesting
  final bool legacyCwaProjectionForTest;
  bool get _nativeCwaProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyCwaProjectionForTest;
  @visibleForTesting
  final bool legacyCeaProjectionForTest;
  bool get _nativeCeaProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyCeaProjectionForTest;
  @visibleForTesting
  final bool legacySaProjectionForTest;
  bool get _nativeSaProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacySaProjectionForTest;
  @visibleForTesting
  final bool legacyPtwcProjectionForTest;
  bool get _nativePtwcProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyPtwcProjectionForTest;
  @visibleForTesting
  final bool legacyNtwcProjectionForTest;
  bool get _nativeNtwcProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyNtwcProjectionForTest;
  @visibleForTesting
  final bool legacyIncoisProjectionForTest;
  bool get _nativeIncoisProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyIncoisProjectionForTest;
  @visibleForTesting
  final bool legacyCatProjectionForTest;
  bool get _nativeCatProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyCatProjectionForTest;
  @visibleForTesting
  final bool legacyCwaTsunamiProjectionForTest;
  bool get _nativeCwaTsunamiProjection => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyCwaTsunamiProjectionForTest;
  @visibleForTesting
  final bool legacyNmefcSnapshotForTest;
  bool get _nativeNmefcSnapshot => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyNmefcSnapshotForTest;
  @visibleForTesting
  final bool legacyInternationalSnapshotForTest;
  bool get _nativeInternationalSnapshot => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyInternationalSnapshotForTest;
  @visibleForTesting
  final bool legacyPtwcDetailForTest;
  bool get _nativePtwcDetail => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyPtwcDetailForTest;
  @visibleForTesting
  final bool legacyNtwcDetailForTest;
  bool get _nativeNtwcDetail => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyNtwcDetailForTest;
  @visibleForTesting
  final bool legacyIncoisDetailForTest;
  @visibleForTesting
  final bool legacyIncoisRouteForTest;
  bool get _nativeIncoisRoute => _nativeIncoisDetail && !legacyIncoisRouteForTest;
  @visibleForTesting
  final bool legacyNmefcDetailForTest;
  bool get _nativeNmefcDetail => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyNmefcDetailForTest;
  bool get _nativeIncoisDetail => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyIncoisDetailForTest;
  @visibleForTesting
  final bool legacyWeatherAlarmForTest;
  @visibleForTesting
  final DateTime Function()? weatherClockForTest;
  bool get _nativeWeatherAlarm => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyWeatherAlarmForTest;
  @visibleForTesting
  final bool legacyKmaCatalogForTest;
  bool get _nativeKmaCatalog =>
      _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyKmaCatalogForTest;

  @visibleForTesting
  final bool legacyCencCatalogForTest;
  bool get _nativeCencCatalog =>
      !legacyCencCatalogForTest && _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  @visibleForTesting
  final bool legacyJmaCatalogForTest;
  bool get _nativeJmaCatalog =>
      !legacyJmaCatalogForTest &&
      _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  @visibleForTesting
  final bool legacyEarlyEstCatalogForTest;
  bool get _nativeEarlyEstCatalog =>
      !legacyEarlyEstCatalogForTest &&
      _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  @visibleForTesting
  final bool legacyVa60ForTest;
  bool get _nativeVa60 =>
      !legacyVa60ForTest &&
      _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  @visibleForTesting
  final bool legacyVa53ForTest;
  static const _vaCatalogCandidate =
      bool.fromEnvironment('RQ_WHEWS_VA_CATALOG_RUST_CANDIDATE', defaultValue: true);
  bool get _nativeVaCatalog => _vaCatalogCandidate &&
      _nativeDataPlatform && _apiToken.isEmpty &&
      _loopbackUrlForTest == null && !legacyIngressForTest;
  bool? _vaCatalogAvailable;
  NativeWhewsIngress? _androidVaCatalogIngress;
  bool _androidVaUnavailable = false;
  bool get _androidProductApi => (NativeWhewsIngress.androidProductCandidate ||
          _androidAnonymousApiActive) &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  NativeWhewsIngress? _openAndroidVaCatalog() {
    if (!_androidProductApi) return null;
    if (_androidAnonymousApiActive) return _nativeIngress;
    if (_androidVaUnavailable) return null;
    if (_androidVaCatalogIngress != null) return _androidVaCatalogIngress;
    try {
      if (!NativeWhewsIngress.requireVaCatalog()) {
        throw StateError('Missing WHEWS VA catalogue v2');
      }
      return _androidVaCatalogIngress = NativeWhewsIngress();
    } on StateError catch (error) {
      _androidVaUnavailable = true;
      debugPrint('WHEWS Android VA unavailable; keeping the existing base warning: $error');
      return null;
    } on ArgumentError catch (error) {
      _androidVaUnavailable = true;
      debugPrint('WHEWS Android VA unavailable; keeping the existing base warning: $error');
      return null;
    }
  }

  bool get _nativeVa53 =>
      !legacyVa53ForTest && _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  @visibleForTesting
  final bool legacyEmscCatalogForTest;
  bool get _nativeEmscCatalog =>
      !legacyEmscCatalogForTest &&
      _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;

  @visibleForTesting
  final bool legacyGsrasCatalogForTest;
  @visibleForTesting
  final bool legacyGeoNetAfadCatalogForTest;
  @visibleForTesting
  final bool legacyBmkgIgpNoaCatalogForTest;
  @visibleForTesting
  final bool legacyRegionalCatalogForTest;
  @visibleForTesting
  final bool legacyRemainingRegionalCatalogForTest;
  @visibleForTesting
  final bool legacySgcFunvisisCatalogForTest;
  @visibleForTesting
  final bool legacySpecializedCatalogForTest;

  static const _specializedCatalogSources = {'hko', 'bcsf', 'gfz', 'usp', 'beijing', 'yunnan', 'ningxia'};
  bool get _nativeSpecializedCatalog => !legacySpecializedCatalogForTest &&
      _nativeDataPlatform && _apiToken.isEmpty &&
      _loopbackUrlForTest == null && !legacyIngressForTest;


  // Each promoted source has its own archived-WHEWS parity evidence.
  static const _nativeGenericCatalogSources = {
    'gsras', 'geonet', 'afad', 'bmkg', 'igp', 'noa',
    'ga', 'bgs', 'ipma', 'nrcan',
    'tmd', 'ingv', 'mmd', 'phivolcs', 'cenais',
    'ssn', 'sed', 'scsn', 'iag', 'nepal',
    'sgc', 'funvisis',
  };

  bool _usesNativeGenericCatalog(String source) =>
      _nativeGenericCatalogSources.contains(source) &&
      _nativeDataPlatform &&
      _apiToken.isEmpty &&
      _loopbackUrlForTest == null &&
      !legacyIngressForTest &&
      !(switch (source) {
        'gsras' => legacyGsrasCatalogForTest,
        'geonet' || 'afad' => legacyGeoNetAfadCatalogForTest,
        'bmkg' || 'igp' || 'noa' => legacyBmkgIgpNoaCatalogForTest,
        'ga' || 'bgs' || 'ipma' || 'nrcan' =>
          legacyRegionalCatalogForTest,
        'tmd' || 'ingv' || 'mmd' || 'phivolcs' || 'cenais' ||
        'ssn' || 'sed' || 'scsn' || 'iag' || 'nepal' =>
          legacyRemainingRegionalCatalogForTest,
        'sgc' || 'funvisis' => legacySgcFunvisisCatalogForTest,
        _ => false,
      });

  final bool legacyUsgsCatalogForTest;
  bool get _nativeUsgsCatalog => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyUsgsCatalogForTest;
  @visibleForTesting
  final bool legacyCwaCatalogForTest;
  bool get _nativeCwaCatalog => _nativeDataPlatform &&
      _apiToken.isEmpty && _loopbackUrlForTest == null &&
      !legacyIngressForTest && !legacyCwaCatalogForTest;
  NativeWhewsIngress? _ownedIngress;
  bool _androidAnonymousApiReady = false;
  bool get _androidAnonymousApiRequested =>
      NativeWhewsIngress.androidAnonymousApiCandidate &&
      _apiToken.isEmpty && _loopbackUrlForTest == null && !legacyIngressForTest;
  bool get _androidAnonymousApiActive =>
      _androidAnonymousApiReady && _androidAnonymousApiRequested;
  bool get _nativeDataPlatform =>
      NativeWhewsIngress.windowsDefault || _androidAnonymousApiActive;
  NativeWhewsIngress? get _nativeIngress =>
      _androidAnonymousApiReady && !_androidAnonymousApiActive ? null : _ownedIngress;
  @visibleForTesting
  bool get usesNativeIngressForTest => _nativeIngress != null;

  String _apiToken;
  final DateTime Function() _now;
  final WebSocketChannel Function(Uri)? socketFactory;
  WhewsSocketClient? _aggregateClient;
  final LinkedHashSet<String> _seenFrames = LinkedHashSet<String>();
  final Map<String, WhewsSocketState> _states = {};
  final bool? nativeAshfallEnrichmentForTest;
  bool get _nativeAshfallEnrichment =>
      NativeWhewsAshfallEnrichment.supported &&
      (nativeAshfallEnrichmentForTest ?? NativeWhewsAshfallEnrichment.selectedByBuild);
  final JmaAshfallForecastService _ashfallForecastService;
  final NoaaTsunamiAreaService _noaaTsunamiAreaService;
  final IncoisTsunamiDetailService _incoisTsunamiDetailService;
  final TsunamiBulletinService _tsunamiBulletinService;
  final Map<String, Future<void>> _officialDetailFetches = {};
  final Map<TsunamiSource, Object> _officialDetailRevisions = {};
  final Map<TsunamiSource, TsunamiMessage> _officialDetailReports = {};
  final LinkedHashMap<String, List<VolcanoAshfallWindow>>
  _ashfallWindowsByRevision = LinkedHashMap();
  final Map<String, Future<void>> _ashfallFetches = {};
  final Map<String, String> _latestAshfallRevisionByEvent = {};
  bool _connectionRequested = false;
  bool _running = false;
  int _defaultServerIndex = 0;
  int _connectionGeneration = 0;

  void Function(WeatherAlarm alarm)? onWeatherAlarm;

  @override
  String get name => 'WHEWS';

  bool get hasFullEewCoverage =>
      _states[aggregateUrl] == WhewsSocketState.connected;

  void setDefaultServerIndex(int index) {
    if (index < 0 || index >= serverOptions.length) return;
    _defaultServerIndex = index;
    _aggregateClient?.setDefaultServerIndex(index);
  }

  void setApiToken(String apiToken, {bool retryRejected = false}) {
    final next = apiToken.trim();
    if (next == _apiToken) {
      if (retryRejected && _connectionRequested && next.isNotEmpty) {
        _closeClients();
        _openClients();
      }
      return;
    }
    _apiToken = next;
    if (next.isEmpty) {
      _closeClients();
      if (_connectionRequested) {
        onStatusChanged?.call(SourceStatus.error);
      }
      return;
    }
    _aggregateClient?.setApiToken(next);
    if (_connectionRequested && !_running) {
      _openClients();
    }
  }

  @override
  void connect() {
    _connectionRequested = true;
    if (_running) return;
    _openClients();
  }

  void _openClients() {
    if (_running) return;
    final client = _createClient(aggregateUrl);
    // Validate the explicit native bundle before creating ingress state or
    // reporting a connection in progress.
    client.validateNativeHost();
    if (_androidAnonymousApiRequested) {
      _prepareAndroidAnonymousApi();
    } else {
      _validateProductCapabilities();
      if (!legacyIngressForTest &&
          (NativeWhewsIngress.windowsDefault ||
              (nativeIngressExperiment &&
                  _loopbackUrlForTest != null &&
                  NativeWhewsIngress.supported))) {
        _ownedIngress = NativeWhewsIngress();
      }
    }
    _running = true;
    _connectionGeneration++;
    _states
      ..clear()
      ..[aggregateUrl] = WhewsSocketState.connecting;
    onStatusChanged?.call(SourceStatus.connecting);
    _aggregateClient = client;
    client.setDefaultServerIndex(_defaultServerIndex);
    client.start();
  }

  void _prepareAndroidAnonymousApi() {
    NativeWhewsIngress? candidate;
    _androidAnonymousApiReady = true;
    try {
      candidate = NativeWhewsIngress(requireSnapshot: true);
      _validateProductCapabilities();
      if (!NativeWhewsIngress.hasAggregateProductRoute() ||
          !NativeWhewsIngress.requireVaCatalog()) {
        throw StateError('missing WHEWS aggregate route or VA catalogue capability');
      }
      _ownedIngress = candidate;
      candidate = null;
    } on StateError catch (error) {
      _androidAnonymousApiReady = false;
      debugPrint('WHEWS Android aggregate API unavailable; retaining existing alerts: $error');
    } on ArgumentError catch (error) {
      _androidAnonymousApiReady = false;
      debugPrint('WHEWS Android aggregate API unavailable; retaining existing alerts: $error');
    } on FormatException catch (error) {
      _androidAnonymousApiReady = false;
      debugPrint('WHEWS Android aggregate API unavailable; retaining existing alerts: $error');
    } finally {
      candidate?.dispose();
    }
  }

  void _validateProductCapabilities() {
    if (_nativeJmaProjection) NativeWhewsIngress.requireJmaProjectionAbi();
    if (_nativeKmaProjection) NativeWhewsIngress.requireKmaProjectionAbi();
    if (_nativeCwaProjection) NativeWhewsIngress.requireCwaProjectionAbi();
    if (_nativeCeaProjection) NativeWhewsIngress.requireCeaProjectionAbi();
    if (_nativeSaProjection) NativeWhewsIngress.requireSaProjectionAbi();
    if (_nativePtwcProjection) NativeWhewsIngress.requirePtwcProjectionAbi();
    if (_nativeNtwcProjection) NativeWhewsIngress.requireNtwcProjectionAbi();
    if (_nativeIncoisProjection) NativeWhewsIngress.requireIncoisProjectionAbi();
    if (_nativeCatProjection) NativeWhewsIngress.requireCatProjectionAbi();
    if (_nativeCwaTsunamiProjection) {
      NativeWhewsIngress.requireCwaTsunamiProjectionAbi();
    }
    if (_nativeNmefcSnapshot) NativeWhewsIngress.requireNmefcSnapshotAbi();
    if (_nativeInternationalSnapshot) {
      NativeWhewsIngress.requireInternationalSnapshotAbi();
    }
    if (_nativePtwcDetail) NativeWhewsIngress.requirePtwcDetailAbi();
    if (_nativeNtwcDetail) NativeWhewsIngress.requireNtwcDetailAbi();
    if (_nativeIncoisDetail) NativeWhewsIngress.requireIncoisDetailAbi();
    if (_nativeNmefcDetail) NativeWhewsIngress.requireNmefcDetailAbi();
    if (_nativeIncoisRoute) {
      final owner = NativeWhewsIngress();
      try {
        if (owner.internationalDetailCommand(
          {'op': 'routePolicyVersion'},
          source: 'incois',
        )['version'] != 1) {
          throw StateError('Required native WHEWS INCOIS route ABI unavailable');
        }
      } finally {
        owner.dispose();
      }
    }
    if (_nativeWeatherAlarm) NativeWhewsIngress.requireWeatherAlarmAbi();
    if (_nativeJmaCatalog) NativeWhewsIngress.requireJmaCatalogAbi();
    if (_nativeEarlyEstCatalog) NativeWhewsIngress.requireEarlyEstCatalogAbi();
    if (_nativeVa60 || _nativeVa53) NativeWhewsIngress.requireVa60Abi();
    if (_nativeGenericCatalogSources.any(_usesNativeGenericCatalog)) {
      // All promoted generic catalogs, including GSRAS, use
      // rq_whews_generic_catalog_time_project_v1.
      // The legacy GSRAS export is not a runtime prerequisite.
      NativeWhewsIngress.requireGenericCatalogTimeAbi();
    }
    if (_nativeSpecializedCatalog || _nativeEmscCatalog) {
      NativeWhewsIngress.requireSpecializedCatalogAbi();
    }
    if (_nativeCencCatalog) {
      NativeWhewsIngress.requireCencCatalogAbi();
      QuakeEventAdapter.requireNativeCencDirectoryIdentityAbi();
    }
    if (_nativeKmaCatalog) NativeWhewsIngress.requireKmaCatalogAbi();
    if (_nativeUsgsCatalog) NativeWhewsIngress.requireUsgsCatalogAbi();
    if (_nativeCwaCatalog) NativeWhewsIngress.requireCwaCatalogAbi();
  }

  WhewsSocketClient _createClient(String url) {
    final nativeEnvelope = NativeWhewsIngress.windowsDefault &&
        _loopbackUrlForTest == null && !legacyEnvelopeForTest;
    return WhewsSocketClient(
      nativeAnonymousBatch: nativeEnvelope ? _handleInitialAggregate : null,
      nativeAnonymousOrdinary: nativeEnvelope ? _handleOrdinary : null,
      // The production route and socket/auth client remain unchanged.
      url: _loopbackUrlForTest ?? url,
      apiToken: _apiToken,
      socketFactory: socketFactory,
      rustAnonymousLifecycle: NativeWhewsConnection.windowsDefault &&
          _loopbackUrlForTest == null &&
          !legacyLifecycleForTest,
      onMessage: _handleMessage,
      onStateChanged: (state) => _handleState(url, state),
    );
  }

  void _handleState(String url, WhewsSocketState state) {
    _states[url] = state;
    if (!_running) return;
    onStatusChanged?.call(whewsAggregateStatus(_states.values));
  }

  void _handleMessage(dynamic message, {bool isInitialSnapshot = false}) {
    if (message is List) {
      _handleInitialAggregate(message);
      return;
    }
    if (message is! Map) return;
    _handleOrdinary(message, isInitialSnapshot: isInitialSnapshot);
  }

  void _handleOrdinary(Map<dynamic, dynamic> message, {bool isInitialSnapshot = false}) {
    final frame = Map<String, dynamic>.from(message);
    if (_nativeIngress case final NativeWhewsIngress ingress) {
      if (!_observeNative(ingress, frame)) return;
    } else {
      final key = _frameKey(frame);
      if (key != null && _seenFrames.contains(key)) return;
      _rememberFrame(frame);
    }
    _dispatchFrame(frame, isInitialSnapshot: isInitialSnapshot);
  }

  void _handleInitialAggregate(List<dynamic> message) {
    final native = _nativeDataPlatform ? _nativeIngress : null;
    native?.beginSnapshot(message);
    try {
      _scanInitialAggregate(message, native);
    } finally {
      // A malformed pair may abort before finish: discard uncommitted rows.
      if (identical(native, _nativeIngress)) native?.beginSnapshot();
    }
  }

  void _scanInitialAggregate(
    List<dynamic> message,
    NativeWhewsIngress? native,
  ) {
    final jmaIndices = native == null && NativeJmaTsunami.supported
        ? (NativeJmaTsunami.prepare({
                    'op': 'snapshot',
                    'frames': message,
                  })['indices']
                  as List)
              .cast<int>()
              .toSet()
        : null;
    final selectNativeNmefc = native != null && _nativeNmefcSnapshot;
    // Only mixed malformed/non-canonical frames ever use Dart's historical
    // DateTime dialect; all pairwise selection still belongs to Rust.
    final needsNmefcClock = selectNativeNmefc && message.any(
      (row) => row is Map && row['source']?.toString().trim() == 'tsunami' &&
          (row['source'] != 'tsunami' || row['Data'] is! Map),
    );
    final snapshotDtos = <int, TsunamiMessage?>{};
    final latestTsunamiFrames = <String, Map<String, dynamic>>{};
    final allTsunamiFrames = <Map<String, dynamic>>[];
    for (var index = 0; index < message.length; index++) {
      final item = message[index];
      if (item is! Map) continue;
      final frame = Map<String, dynamic>.from(item);
      final source = frame['source']?.toString().trim() ?? '';
      if (source == 'jma_tsunami' && native != null) {
        if (native.visitJmaSnapshot(index, frame)) {
          _dispatchFrame(frame, isInitialSnapshot: true);
        }
        continue;
      }
      if (source == 'jma_tsunami' && jmaIndices != null) {
        if (jmaIndices.contains(index)) {
          _handleMessage(frame, isInitialSnapshot: true);
        } else {
          _rememberFrame(frame);
        }
        continue;
      }
      if (!tsunamiSources.contains(source)) {
        _handleMessage(frame, isInitialSnapshot: true);
        continue;
      }
      if (native != null) {
        final bulletinSource = _numberedSnapshotSource(source);
        final current = latestTsunamiFrames[source];
        final nmefc = selectNativeNmefc && source == 'tsunami';
        final internationalClock = _nativeInternationalSnapshot &&
            (source == 'ptwc' || source == 'ntwc' || source == 'incois');
        final legacyWinner = !nmefc && !internationalClock &&
            bulletinSource == null &&
            (current == null || _isLaterTsunamiFrame(frame, current));
        if (legacyWinner) latestTsunamiFrames[source] = frame;
        final dto = bulletinSource == null
            ? null
            : _snapshotReportDto(bulletinSource, frame['Data']);
        if (bulletinSource != null) snapshotDtos[index] = dto;
        native.addSnapshotRow(
          index: index,
          group: source,
          frame: frame,
          report: dto == null ? null : {
            'id': dto.eventId,
            'number': dto.reportNumber,
            'time': dto.reportInstantUtc?.microsecondsSinceEpoch,
          },
          legacyWinner: legacyWinner,
          numberedPreferred: frame['source'] == source,
          jmaKey: source == 'jma_tsunami' ? _frameKey(frame) : null,
          nativeInternationalClock: internationalClock ? {
            'clockUs': _tsunamiFrameInstant(frame)?.microsecondsSinceEpoch,
          } : null,
          nativeNmefc: nmefc ? {
            'exact': frame['source'] == 'tsunami',
            'payload': frame['Data'],
            if (needsNmefcClock)
              'clockUs': _tsunamiFrameInstant(frame)?.microsecondsSinceEpoch,
          } : null,
        );
        continue;
      }
      allTsunamiFrames.add(frame);
      final current = latestTsunamiFrames[source];
      if (current == null || _isLaterTsunamiFrame(frame, current)) {
        latestTsunamiFrames[source] = frame;
      }
    }

    if (native != null) {
      for (final index in native.finishSnapshot(message.length)) {
        if (snapshotDtos.containsKey(index)) {
          final dto = snapshotDtos[index];
          if (dto != null) emitTsunami(dto.copyWith(isInitialSnapshot: true));
          continue;
        }
        _dispatchFrame(
          Map<String, dynamic>.from(message[index] as Map),
          isInitialSnapshot: true,
        );
      }
      return;
    }
    final selectedKeys = latestTsunamiFrames.values
        .map(_frameKey)
        .whereType<String>()
        .toSet();
    final alreadySeenSelectedKeys = selectedKeys.where(_wasSeen).toSet();
    for (final frame in allTsunamiFrames) {
      _rememberFrame(frame);
    }
    for (final frame in latestTsunamiFrames.values) {
      final key = _frameKey(frame);
      if (key != null && alreadySeenSelectedKeys.contains(key)) continue;
      _dispatchFrame(frame, isInitialSnapshot: true);
    }
  }

  TsunamiSource? _numberedSnapshotSource(String source) => switch (source) {
    'cat_tsunami' => TsunamiSource.cat,
    'cwa_tsunami' => TsunamiSource.cwa,
    _ => null,
  };

  // The DTO is the same legacy projection. A malformed first row is harmless
  // until the original comparison actually encounters two maps in a group.
  TsunamiMessage? _snapshotReportDto(TsunamiSource source, Object? data) {
    if (data is! Map) return null;
    try {
      return _projectInternational(
        source,
        Map<String, dynamic>.from(data),
      );
    } catch (_) {
      return null;
    }
  }

  bool _isLaterTsunamiFrame(
    Map<String, dynamic> candidate,
    Map<String, dynamic> current,
  ) {
    if (candidate['source'] == 'tsunami' &&
        NativeJmaTsunami.supported &&
        candidate['Data'] is Map &&
        current['Data'] is Map) {
      final next = TsunamiMessage.parseNmefcTsunami(
        Map<String, dynamic>.from(candidate['Data'] as Map),
      );
      final previous = TsunamiMessage.parseNmefcTsunami(
        Map<String, dynamic>.from(current['Data'] as Map),
      );
      return NativeJmaTsunami.prepare({
            'op': 'nmefcAccept',
            'previous': previous.toMap(),
            'incoming': next.toMap(),
          })['accepted'] ==
          true;
    }
    final bulletinSource = _numberedSnapshotSource(candidate['source'] is String ? candidate['source'] as String : '');
    if (bulletinSource != null &&
        candidate['Data'] is Map &&
        current['Data'] is Map) {
      final next = _projectInternational(
        bulletinSource,
        Map<String, dynamic>.from(candidate['Data'] as Map),
      );
      final previous = _projectInternational(
        bulletinSource,
        Map<String, dynamic>.from(current['Data'] as Map),
      );
      final order = next.reportOrderComparedTo(previous);
      if (order != null) return order >= 0;
    }
    final candidateTime = _tsunamiFrameInstant(candidate);
    final currentTime = _tsunamiFrameInstant(current);
    if (candidateTime != null && currentTime != null) {
      return !candidateTime.isBefore(currentTime);
    }
    if (candidateTime != null) return true;
    return currentTime == null;
  }

  TsunamiMessage _projectInternational(
    TsunamiSource source, Map<String, dynamic> data,
  ) {
    final enabled = switch (source) {
      TsunamiSource.ptwc => _nativePtwcProjection,
      TsunamiSource.ntwc => _nativeNtwcProjection,
      TsunamiSource.incois => _nativeIncoisProjection,
      TsunamiSource.cwa => _nativeCwaTsunamiProjection,
      TsunamiSource.cat => _nativeCatProjection,
      _ => false,
    };
    if (!enabled) {
      return TsunamiMessage.parseInternationalTsunami(source, data);
    }
    final ingress = _nativeIngress;
    if (ingress == null) throw StateError('Missing native WHEWS international owner');
    return TsunamiMessage.fromMap(
      ingress.projectInternationalReport(data, source: source.name),
    ).prepareWaveData();
  }

  DateTime? _tsunamiFrameInstant(Map<String, dynamic> frame) {
    final source = frame['source']?.toString().trim() ?? '';
    final rawData = frame['Data'];
    if (rawData is! Map) return null;
    final data = Map<String, dynamic>.from(rawData);
    try {
      return switch (source) {
        'tsunami' => TsunamiMessage.parseNmefcTsunami(data).reportInstantUtc,
        'jma_tsunami' => TsunamiMessage.parseWhewsJmaTsunami(
          data,
        ).reportInstantUtc,
        'ptwc' => _projectInternational(
          TsunamiSource.ptwc,
          data,
        ).reportInstantUtc,
        'ntwc' => _projectInternational(
          TsunamiSource.ntwc,
          data,
        ).reportInstantUtc,
        'incois' => _projectInternational(
          TsunamiSource.incois,
          data,
        ).reportInstantUtc,
        'cat_tsunami' => _projectInternational(
          TsunamiSource.cat,
          data,
        ).reportInstantUtc,
        'cwa_tsunami' => _projectInternational(
          TsunamiSource.cwa,
          data,
        ).reportInstantUtc,
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }

  static const _routeCandidate =
      bool.fromEnvironment('RQ_WHEWS_AGGREGATE_PRODUCT_ROUTE_RUST_CANDIDATE', defaultValue: true);
  bool? _routeAbiAvailable;

  int? _nativeAggregateRoute(String raw, String normalized, Map<String, dynamic> data) {
    final windowsRoute = _routeCandidate && _nativeIngress != null &&
        NativeWhewsIngress.windowsDefault && _apiToken.isEmpty &&
        _loopbackUrlForTest == null && !legacyIngressForTest;
    if (!windowsRoute && !_androidProductApi) return null;
    if (_routeAbiAvailable == null) {
      _routeAbiAvailable = NativeWhewsIngress.hasAggregateProductRoute();
      if (_routeAbiAvailable != true) {
        debugPrint('WHEWS aggregate route ABI unavailable; preserving existing alert dispatch');
      }
    }
    if (_routeAbiAvailable != true) return null;
    return NativeWhewsIngress.aggregateProductRoute({
      'raw': raw,
      'normalized': normalized,
      'jmaVxse53': (data['telegramType'] ?? data['telegram']) == 'VXSE53' &&
          data['title'] != '震度速報',
      'gates': {
        'jmaEew': _nativeJmaProjection, 'kmaEew': _nativeKmaProjection,
        'cwaEew': _nativeCwaProjection, 'cea': _nativeCeaProjection,
        'sa': _nativeSaProjection, 'kma': _nativeKmaCatalog,
        'jma': _nativeJmaCatalog, 'earlyEst': _nativeEarlyEstCatalog,
        'vaLegacySubtype': (_nativeVa60 && data['kindCode'] == 'VFVO60') ||
            (_nativeVa53 && data['kindCode'] == 'VFVO53'),
        'vaFull': _nativeVaCatalog || _androidProductApi, 'emsc': _nativeEmscCatalog,
        'specialized': _nativeSpecializedCatalog &&
            _specializedCatalogSources.contains(normalized),
        'generic': _usesNativeGenericCatalog(normalized),
        'cenc': _nativeCencCatalog, 'usgs': _nativeUsgsCatalog,
        'cwa': _nativeCwaCatalog,
      },
    });
  }

  void _dispatchFrame(
    Map<String, dynamic> frame, {
    required bool isInitialSnapshot,
  }) {
    final source = frame['source']?.toString().trim() ?? '';
    final rawData = frame['Data'];
    if (source.isEmpty || rawData is! Map) return;
    final data = Map<String, dynamic>.from(rawData);
    final normalized = _normalizedFrameSource(frame);
    final route = _nativeAggregateRoute(source, normalized, data);
    bool routed(int selected, bool Function() old) =>
        route == null ? old() : route == selected;
    if (routed(1, () => source == 'weatheralarm')) {
      try {
        if (_nativeWeatherAlarm) {
          final owner = _nativeIngress;
          if (owner == null) throw StateError('Missing native WHEWS weather alarm owner');
          final received = (weatherClockForTest?.call() ?? DateTime.now()).toUtc();
          final dto = owner.projectWeatherAlarm(data, {
            'receivedUs': received.microsecondsSinceEpoch,
            'receivedAtUtc': received.toIso8601String(),
            'lifetimeUs': liveDisplayLifetime(LiveDisplayLifetime.weatherWithoutExpiry).inMicroseconds,
            'clocks': {
              for (final key in const ['effective','expires','expireTime','endTime'])
                if (data[key] != null)
                  key: WeatherAlarm.parseSourceClockUtc(data[key].toString())?.microsecondsSinceEpoch,
            },
            'nowUs': (weatherClockForTest?.call() ?? DateTime.now()).microsecondsSinceEpoch,
          });
          if (dto != null) onWeatherAlarm?.call(WeatherAlarm.fromMap(dto));
        } else {
          final alarm = WeatherAlarm.fromFanJson(
            data,
            source: WeatherAlarmSource.whews,
            receivedAtUtc: weatherClockForTest?.call(),
          );
          if (!alarm.isExpired(weatherClockForTest?.call())) onWeatherAlarm?.call(alarm);
        }
      } catch (_) {
        // Keep malformed weather frames out of the existing alarm pipeline.
      }
      return;
    }
    if (routed(2, () => source == 'tsunami')) {
      final generation = _connectionGeneration;
      unawaited(
        TsunamiMessage.parseNmefcTsunamiAsync(data)
            .then((message) {
              if (generation == _connectionGeneration) {
                final event = message.copyWith(
                  isInitialSnapshot: isInitialSnapshot,
                );
                if (_nativeNmefcDetail) {
                  _dispatchNativeInternationalDetail(event, event.htmlUrl);
                  return;
                }
                final previous = _officialDetailReports[event.source];
                if (previous != null &&
                    NativeJmaTsunami.supported &&
                    NativeJmaTsunami.prepare({
                          'op': 'nmefcAccept',
                          'previous': previous.toMap(),
                          'incoming': event.toMap(),
                        })['accepted'] !=
                        true) {
                  return;
                }
                final revision = Object();
                _officialDetailRevisions[event.source] = revision;
                _officialDetailReports[event.source] = event;
                emitTsunami(event);
                if (NativeJmaTsunami.supported &&
                    event.isDisplayableAt(_now())) {
                  _enrichOfficialTsunamiDetail(event, event.htmlUrl, revision);
                }
              }
            })
            .catchError((Object error) {
              debugPrint('WHEWS NMEFC 海啸解析失败: $error');
            }),
      );
      return;
    }
    if (routed(3, () => source == 'jma_tsunami')) {
      final generation = _connectionGeneration;
      unawaited(
        TsunamiMessage.parseJmaSourceAsync('whews', data)
            .then((message) {
              if (generation == _connectionGeneration) {
                emitTsunami(
                  message.copyWith(isInitialSnapshot: isInitialSnapshot),
                );
              }
            })
            .catchError((Object error) {
              debugPrint('WHEWS JMA 海啸解析失败: $error');
            }),
      );
      return;
    }
    final internationalSource = route == null
        ? switch (source) {
            'ptwc' => TsunamiSource.ptwc,
            'ntwc' => TsunamiSource.ntwc,
            'incois' => TsunamiSource.incois,
            'cat_tsunami' => TsunamiSource.cat,
            'cwa_tsunami' => TsunamiSource.cwa,
            _ => null,
          }
        : switch (route) {
            4 => TsunamiSource.ptwc,
            5 => TsunamiSource.ntwc,
            6 => TsunamiSource.incois,
            7 => TsunamiSource.cat,
            8 => TsunamiSource.cwa,
            _ => null,
          };
    if (internationalSource != null) {
      try {
        final event = _projectInternational(
          internationalSource,
          data,
        ).copyWith(isInitialSnapshot: isInitialSnapshot);
        if ((internationalSource == TsunamiSource.ptwc && _nativePtwcDetail) ||
            (internationalSource == TsunamiSource.ntwc && _nativeNtwcDetail) ||
            (internationalSource == TsunamiSource.incois && _nativeIncoisDetail)) {
          final key = internationalSource == TsunamiSource.incois ? 'detailUrl' : 'jsonUrl';
          _dispatchNativeInternationalDetail(event, data[key]?.toString() ?? '');
          return;
        }
        final isNoaa =
            internationalSource == TsunamiSource.ptwc ||
            internationalSource == TsunamiSource.ntwc;
        final hasOfficialDetail =
            isNoaa || internationalSource == TsunamiSource.incois;
        if (hasOfficialDetail &&
            NativeJmaTsunami.supported &&
            NativeJmaTsunami.prepare({
                  'op': 'noaaIsCurrent',
                  'previous': _officialDetailReports[internationalSource]
                      ?.toMap(),
                  'incoming': event.toMap(),
                })['current'] !=
                true) {
          return;
        }
        final revision = Object();
        if (hasOfficialDetail) {
          _officialDetailRevisions[internationalSource] = revision;
          _officialDetailReports[internationalSource] = event;
        }
        emitTsunami(event);
        if (event.isDisplayableAt(_now()) && hasOfficialDetail) {
          _enrichOfficialTsunamiDetail(
            event,
            data[isNoaa ? 'jsonUrl' : 'detailUrl']?.toString() ?? '',
            revision,
          );
        }
      } catch (_) {
        // Keep malformed international tsunami frames out of the pipeline.
      }
      return;
    }
    final ingress = _nativeIngress;
    if (ingress != null && routed(9, () => _nativeJmaProjection && normalized == 'jma_eew')) {
      final projection = ingress.projectJmaReport(data);
      switch (projection['kind']) {
        case 'training':
          return;
        case 'cancel':
        case 'ordinary':
        case 'invalidString':
        case 'invalidDepth':
          _emitUnifiedWithAshfallEnrichment(
            QuakeEventAdapter.materializeWhewsJmaReport(projection, data),
          );
          return;
        default:
          throw StateError('Unknown native WHEWS JMA projection state');
      }
    }
    if (ingress != null && routed(10, () => _nativeKmaProjection && normalized == 'kma_eew')) {
      final projection = ingress.projectKmaReport(data);
      final event = QuakeEventAdapter.materializeWhewsKmaReport(
        projection,
        data,
        lookupPlace: (latitude, longitude, fallback) {
          final regions = EpicenterRegionService.instance;
          if (!regions.isLoaded) unawaited(regions.load());
          final ready = regions.nativeLookupReady;
          return ingress.projectKmaFePlace(
            latitude,
            longitude,
            fallback,
            nativeDetailReady: ready,
            customDetail: ready ? null : regions.lookup(latitude, longitude),
          );
        },
      );
      _emitUnifiedWithAshfallEnrichment(event.copyWith(isSnapshot: isInitialSnapshot));
      return;
    }
    if (ingress != null && routed(11, () => _nativeCwaProjection && normalized == 'cwa_eew')) {
      _emitUnifiedWithAshfallEnrichment(
        QuakeEventAdapter.materializeWhewsCwaReport(
          ingress.projectCwaReport(data),
          data,
        ),
      );
      return;
    }
    if (ingress != null && routed(12, () =>
        _nativeCeaProjection && const {'cea', 'cea_pr'}.contains(normalized))) {
      _emitUnifiedWithAshfallEnrichment(
        QuakeEventAdapter.materializeWhewsCeaReport(
          ingress.projectCeaReport(data),
          data,
        ),
      );
      return;
    }
    if (ingress != null && routed(13, () => _nativeSaProjection && normalized == 'sa_eew')) {
      _emitUnifiedWithAshfallEnrichment(
        QuakeEventAdapter.materializeWhewsSaReport(
          ingress.projectSaReport(data),
          data,
        ),
      );
      return;
    }
    if (ingress != null && routed(14, () => _nativeKmaCatalog && normalized == 'kma')) {
      final event = QuakeEventAdapter.materializeWhewsKmaCatalog(
        ingress.projectKmaCatalog(data),
        data,
        lookupPlace: (latitude, longitude, fallback) {
          final regions = EpicenterRegionService.instance;
          if (!regions.isLoaded) unawaited(regions.load());
          final ready = regions.nativeLookupReady;
          return ingress.projectKmaFePlace(
            latitude,
            longitude,
            fallback,
            nativeDetailReady: ready,
            customDetail: ready ? null : regions.lookup(latitude, longitude),
          );
        },
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (ingress != null && routed(15, () =>
        _nativeJmaCatalog && normalized == 'jma' &&
        (data['telegramType'] ?? data['telegram']) == 'VXSE53' &&
        data['title'] != '震度速報')) {
      final event = QuakeEventAdapter.materializeWhewsJmaCatalog(
        ingress.projectJmaCatalog(data), data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (ingress != null && routed(16, () => _nativeEarlyEstCatalog && normalized == 'early_est')) {
      final event = QuakeEventAdapter.materializeWhewsEarlyEstCatalog(
        ingress.projectEarlyEstCatalog(data), data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (ingress != null && routed(17, () => normalized == 'va' &&
        ((_nativeVa60 && data['kindCode'] == 'VFVO60') ||
         (_nativeVa53 && data['kindCode'] == 'VFVO53')))) {
      final event = QuakeEventAdapter.materializeWhewsVolcano(
        ingress.projectVa60(data), data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (routed(18, () => (_nativeVaCatalog || _androidProductApi) && normalized == 'va')) {
      final NativeWhewsIngress? vaOwner;
      if (_androidProductApi) {
        vaOwner = _openAndroidVaCatalog();
      } else {
        if (_vaCatalogAvailable == null) {
          _vaCatalogAvailable = NativeWhewsIngress.requireVaCatalog();
          if (_vaCatalogAvailable != true) {
            debugPrint('WHEWS full VA catalogue ABI unavailable; preserving prior basic volcano warning');
          }
        }
        vaOwner = _vaCatalogAvailable == true ? ingress : null;
      }
      if (vaOwner != null) {
        _emitUnifiedWithAshfallEnrichment(
          QuakeEventAdapter.materializeWhewsVolcano(
            vaOwner.projectVaCatalog(data), data,
          ),
        );
        return;
      }
    }
    if (ingress != null && routed(19, () => _nativeEmscCatalog && normalized == 'emsc')) {
      final event = QuakeEventAdapter.materializeWhewsSpecializedCatalog(
        ingress.projectSpecializedCatalog('emsc', data), data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    final genericSource = normalized;
    if (routed(20, () => _nativeSpecializedCatalog && _specializedCatalogSources.contains(genericSource))) {
      final owner = ingress ??
          (throw StateError('Native WHEWS specialized catalog owner unavailable'));
      final event = QuakeEventAdapter.materializeWhewsSpecializedCatalog(
        owner.projectSpecializedCatalog(genericSource, data), data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (routed(21, () => _usesNativeGenericCatalog(genericSource))) {
      final catalogIngress = ingress ??
          (throw StateError('Native WHEWS generic catalog owner unavailable'));
      final event = QuakeEventAdapter.materializeWhewsGenericCatalog(
        genericSource,
        catalogIngress.projectGenericCatalog(data),
        data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (ingress != null && routed(22, () => _nativeCencCatalog && normalized == 'cenc')) {
      final event = QuakeEventAdapter.materializeWhewsCencCatalog(
        ingress.projectCencCatalog(data), data,
      );
      _emitUnifiedWithAshfallEnrichment(
        unifiedCatalogSources.containsKey(event.source)
            ? event.copyWith(isSnapshot: isInitialSnapshot)
            : event,
      );
      return;
    }
    if (ingress != null && routed(23, () => _nativeUsgsCatalog && normalized == 'usgs')) {
      emitUnified(QuakeEventAdapter.materializeWhewsUsgsCatalog(
        ingress.projectUsgsCatalog(data), data,
      ));
      return;
    }
    if (ingress != null && routed(24, () => _nativeCwaCatalog && normalized == 'cwa')) {
      emitUnified(QuakeEventAdapter.materializeWhewsCwaCatalog(
        ingress.projectCwaCatalog(data), data,
      ));
      return;
    }
    final event = QuakeEventAdapter.convertWhews(source, data);
    if (event == null) return;
    _emitUnifiedWithAshfallEnrichment(
      event.source == 'kmaEew' ||
              unifiedCatalogSources.containsKey(event.source)
          ? event.copyWith(isSnapshot: isInitialSnapshot)
          : event,
    );
  }

  void _dispatchNativeInternationalDetail(TsunamiMessage event, String jsonUrl) {
    final owner = _nativeIngress;
    if (owner == null) throw StateError('Missing native WHEWS international detail owner');
    final decision = owner.internationalDetailCommand({
      'op': 'offer',
      'report': event.toMap(),
      'issuedUs': event.reportInstantUtc?.microsecondsSinceEpoch,
      'expiresUs': event.explicitExpiryInstantUtc?.microsecondsSinceEpoch,
      'nowUs': _now().microsecondsSinceEpoch,
      'jsonUrl': jsonUrl,
    }, source: event.source.name);
    if (decision['admitted'] != true) return;
    emitTsunami(event);
    if (decision['ticket'] case final int ticket) {
      unawaited(_loadNativeInternationalDetail(
        owner, event, jsonUrl, ticket,
        Duration(milliseconds: decision['timeoutMs'] as int),
      ));
    }
  }

  Future<void> _loadNativeInternationalDetail(
    NativeWhewsIngress owner, TsunamiMessage event, String jsonUrl,
    int ticket, Duration timeout,
  ) async {
    final bulletinFuture = _tsunamiBulletinService.fetchWithTimeout(event, timeout);
    final isIncois = event.source == TsunamiSource.incois;
    final detail = isIncois || event.source == TsunamiSource.nmefc ? null :
        await _noaaTsunamiAreaService.fetchDetailWithTimeout(jsonUrl, timeout);
    final raw = isIncois ?
        await _incoisTsunamiDetailService.fetchWithTimeout(
          jsonUrl,
          timeout,
          authorize: !_nativeIncoisRoute ? null : (uri) =>
              owner.internationalDetailCommand({
                'op': 'authorizeRoute',
                'host': uri.host,
                'path': uri.path,
                'segments': uri.pathSegments,
              }, source: 'incois')['allowed'] == true,
        ) :
        detail?.raw;
    final bulletin = await bulletinFuture;
    final completion = owner.internationalDetailCommand({
      'op': 'complete',
      'ticket': ticket,
      'raw': raw,
      'areas': detail?.areas.map((area) => area.toJson()).toList(),
      'bulletin': bulletin,
    }, source: event.source.name);
    if (completion['publish'] != true) return;
    final areas = completion['areas'] as List?;
    emitTsunami(event.copyWith(
      areas: areas == null ? event.areas : [
        for (final area in areas) TsunamiAreaInfo.fromJson(area as Map<String, dynamic>),
      ],
      officialDetail: completion['officialDetail'] as Map<String, dynamic>,
    ));
  }

  void _enrichOfficialTsunamiDetail(
    TsunamiMessage event,
    String jsonUrl,
    Object revision,
  ) {
    if (jsonUrl.isEmpty) return;
    final key =
        '${event.source.name}|${event.id}|${event.reportTime}|${identityHashCode(revision)}';
    if (_officialDetailFetches.containsKey(key)) return;
    final generation = _connectionGeneration;
    final fetch = _fetchOfficialTsunamiDetail(
      event,
      jsonUrl,
      generation,
      revision,
    );
    _officialDetailFetches[key] = fetch;
    unawaited(
      fetch.whenComplete(() {
        if (identical(_officialDetailFetches[key], fetch)) {
          _officialDetailFetches.remove(key);
        }
      }),
    );
  }

  Future<void> _fetchOfficialTsunamiDetail(
    TsunamiMessage event,
    String jsonUrl,
    int generation,
    Object revision,
  ) async {
    final isIncois = event.source == TsunamiSource.incois;
    final isNoaa =
        event.source == TsunamiSource.ptwc ||
        event.source == TsunamiSource.ntwc;
    final bulletinFuture = _tsunamiBulletinService.fetch(event);
    final detail = isNoaa
        ? await _noaaTsunamiAreaService.fetchDetail(jsonUrl)
        : null;
    final raw = isIncois
        ? await _incoisTsunamiDetailService.fetch(jsonUrl)
        : detail?.raw;
    final bulletin = await bulletinFuture;
    if ((raw == null && bulletin == null) ||
        generation != _connectionGeneration ||
        !identical(_officialDetailRevisions[event.source], revision)) {
      return;
    }
    emitTsunami(
      event.copyWith(
        areas: detail == null || detail.areas.isEmpty
            ? event.areas
            : detail.areas,
        officialDetail: {...?raw, ...?bulletin},
      ),
    );
  }

  void _emitUnifiedWithAshfallEnrichment(UnifiedQuakeData event) {
    final volcano = event.volcanoEvent;
    if (volcano == null) {
      emitUnified(event);
      return;
    }
    final native = _nativeAshfallEnrichment;
    final bool eligible;
    try {
      eligible = native
          ? NativeWhewsAshfallEnrichment.eligible(
              true, volcano.isAshfallForecast, volcano.isCanceled)
          : volcano.isAshfallForecast && !volcano.isCanceled;
    } on AshfallNativeUnavailable catch (error) {
      debugPrint('WHEWS optional ashfall unavailable: $error');
      emitUnified(event);
      return;
    }
    final revisionKey = _ashfallRevisionKey(event, volcano);
    if (!eligible) {
      _latestAshfallRevisionByEvent[event.eventId] = 'ineligible|$revisionKey|${volcano.isCanceled}';
      emitUnified(event);
      return;
    }

    _latestAshfallRevisionByEvent[event.eventId] = revisionKey;
    final cached = _ashfallWindowsByRevision[revisionKey];
    if ((native ? NativeWhewsAshfallEnrichment.useCache(cached != null) : cached != null)
        && cached != null) {
      emitUnified(
        event.copyWith(volcanoEvent: volcano.copyWith(ashfallWindows: cached)),
      );
      return;
    }

    // The WHEWS frame must remain responsive while the official JMA document
    // is fetched. A same-report correction below is deliberately side-effect
    // free in QuakeProvider.
    emitUnified(event);
    final inFlight = _ashfallFetches.containsKey(revisionKey);
    if (!(native ? NativeWhewsAshfallEnrichment.startFetch(inFlight) : !inFlight)) return;
    final generation = _connectionGeneration;
    final fetch = _enrichAshfall(event, revisionKey, generation);
    _ashfallFetches[revisionKey] = fetch;
    unawaited(
      fetch.whenComplete(() {
        final ownsFetch = identical(_ashfallFetches[revisionKey], fetch);
        if (native ? NativeWhewsAshfallEnrichment.releaseFetch(ownsFetch) : ownsFetch) {
          _ashfallFetches.remove(revisionKey);
        }
      }),
    );
  }

  Future<void> _enrichAshfall(
    UnifiedQuakeData event,
    String revisionKey,
    int generation,
  ) async {
    final volcano = event.volcanoEvent;
    if (volcano == null) return;
    final List<VolcanoAshfallWindow> windows;
    try {
      windows = await _ashfallForecastService.fetchFor(volcano);
    } on AshfallNativeUnavailable catch (error) {
      debugPrint('WHEWS optional ashfall detail unavailable: $error');
      return;
    }
    final nonEmpty = windows.isNotEmpty;
    if (!(_nativeAshfallEnrichment
        ? NativeWhewsAshfallEnrichment.publish(nonEmpty, generation, _connectionGeneration)
        : nonEmpty && generation == _connectionGeneration)) return;
    if (_latestAshfallRevisionByEvent[event.eventId] != revisionKey) return;
    _rememberAshfallWindows(revisionKey, windows);
    emitUnified(
      event.copyWith(volcanoEvent: volcano.copyWith(ashfallWindows: windows)),
    );
  }

  static String _ashfallRevisionKey(
    UnifiedQuakeData event,
    VolcanoEventData volcano,
  ) {
    return '${event.eventId}|${volcano.volcanoCode.trim()}|'
        '${volcano.kindCode.trim().toUpperCase()}|${volcano.updates}|'
        '${volcano.reportTime?.toIso8601String() ?? ''}|'
        '${volcano.targetTime?.toIso8601String() ?? ''}';
  }

  void _rememberAshfallWindows(
    String revisionKey,
    List<VolcanoAshfallWindow> windows,
  ) {
    _ashfallWindowsByRevision.remove(revisionKey);
    _ashfallWindowsByRevision[revisionKey] = List.unmodifiable(windows);
    final native = _nativeAshfallEnrichment;
    while (native
        ? NativeWhewsAshfallEnrichment.evict(_ashfallWindowsByRevision.length)
        : _ashfallWindowsByRevision.length > 128) {
      _ashfallWindowsByRevision.remove(_ashfallWindowsByRevision.keys.first);
    }
  }

  @visibleForTesting
  void emitUnifiedWithAshfallForTesting(UnifiedQuakeData event) =>
      _emitUnifiedWithAshfallEnrichment(event);

  @visibleForTesting
  void handleMessageForTesting(dynamic message) => _handleMessage(message);

  bool _wasSeen(String key) =>
      _nativeIngress?.seen(key) ?? _seenFrames.contains(key);

  bool _observeNative(NativeWhewsIngress ingress, Map<String, dynamic> frame) =>
      _normalizedFrameSource(frame) == 'jma_tsunami'
      ? ingress.observeJmaTsunami(_frameKey(frame))
      : ingress.observe(frame);

  void _rememberFrame(Map<String, dynamic> frame) {
    if (_nativeIngress case final NativeWhewsIngress ingress) {
      _observeNative(ingress, frame);
      return;
    }
    final key = _frameKey(frame);
    if (key == null) return;
    _seenFrames.add(key);
    while (_seenFrames.length > 1024) {
      _seenFrames.remove(_seenFrames.first);
    }
  }

  String _normalizedFrameSource(Map<String, dynamic> frame) =>
      frame['source']?.toString().trim().toLowerCase().replaceAll('-', '_') ??
      '';

  String? _frameKey(Map<String, dynamic> frame) {
    final source = _normalizedFrameSource(frame);
    if (source.isEmpty) return null;
    if (source == 'jma_tsunami' && NativeJmaTsunami.supported) {
      return NativeJmaTsunami.prepare({'op': 'frameKey', 'frame': frame})['key']
          as String?;
    }
    final rawData = frame['Data'];
    final cancellation =
        source == 'jma_eew' &&
        rawData is Map &&
        (rawData['isCancel'] == true || rawData['cancel'] == true);
    final statusKey = source == 'jma_eew' ? '|cancel=$cancellation' : '';
    final md5 = frame['md5']?.toString().trim() ?? '';
    if (md5.isNotEmpty) return '$source|$md5$statusKey';
    final data = frame['Data'];
    if (data is! Map) return null;
    final id =
        (data['id'] ?? data['eventId'] ?? data['EventID'] ?? data['ID'])
            ?.toString()
            .trim() ??
        '';
    if (id.isEmpty) return null;
    final updates =
        (data['updates'] ??
                data['serial'] ??
                data['Serial'] ??
                data['ReportNum'] ??
                data['reportNumber'])
            ?.toString() ??
        '';
    final updateTime =
        (data['updateTime'] ??
                data['createTime'] ??
                data['reportTime'] ??
                data['ReportTime'])
            ?.toString() ??
        '';
    return '$source|$id|$updates|$updateTime$statusKey';
  }

  @override
  void disconnect() {
    _connectionRequested = false;
    _closeClients();
    onStatusChanged?.call(SourceStatus.disconnected);
  }

  void _closeClients() {
    _connectionGeneration++;
    _running = false;
    _aggregateClient?.dispose();
    _aggregateClient = null;
    _states.clear();
    _ownedIngress?.dispose();
    _ownedIngress = null;
    _androidAnonymousApiReady = false;
    _androidVaCatalogIngress?.dispose();
    _androidVaCatalogIngress = null;
    _androidVaUnavailable = false;
    _seenFrames.clear();
    _ashfallFetches.clear();
    _ashfallWindowsByRevision.clear();
    _latestAshfallRevisionByEvent.clear();
    _officialDetailFetches.clear();
    _officialDetailRevisions.clear();
    _officialDetailReports.clear();
  }

  @override
  void dispose() {
    disconnect();
    super.dispose();
  }
}

@visibleForTesting
SourceStatus whewsAggregateStatus(Iterable<WhewsSocketState> states) {
  final values = states.toList(growable: false);
  if (values.isEmpty) return SourceStatus.disconnected;
  if (values.every((item) => item == WhewsSocketState.connected)) {
    return SourceStatus.connected;
  }
  final hasLiveSocket = values.any(
    (item) => item == WhewsSocketState.connected,
  );
  final hasFailedSocket = values.any(
    (item) =>
        item == WhewsSocketState.error ||
        item == WhewsSocketState.disconnected ||
        item == WhewsSocketState.unauthorized,
  );
  // One endpoint confirmed while a sibling failed: degraded but still usable.
  if (hasLiveSocket && hasFailedSocket) {
    return SourceStatus.connecting;
  }
  // A slow sibling still handshaking must not flash yellow once the other
  // socket is already heartbeat-confirmed.
  if (hasLiveSocket) {
    return SourceStatus.connected;
  }
  if (values.any((item) => item == WhewsSocketState.connecting)) {
    return SourceStatus.connecting;
  }
  return SourceStatus.error;
}
