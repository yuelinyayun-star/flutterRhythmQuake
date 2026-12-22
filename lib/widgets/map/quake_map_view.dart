import '../../services/debug/replay_source_estimation.dart';
import '../../services/debug/ui_peak_profiler.dart';
import '../../services/ntp_service.dart';
import '../../services/debug/map_drag_trace.dart';
import '../../services/debug/runtime_rendering_probe.dart';
import '../ui/map_backdrop_cache.dart';

// 地震地图视图组件
//
// 鏈粍浠舵槸搴旂敤鐨勬牳蹇冨湴鍥捐鍥撅紝闆嗘垚浜嗗绉嶅湴闇囩洃娴嬫暟鎹浘灞傘€?// 閲囩敤 FlutterMap 浣滀负搴曞眰鍦板浘寮曟搸锛屾敮鎸佸绉嶆暟鎹簮鍙犲姞鏄剧ず銆?//
// ## 涓昏鍔熻兘
//
// - **底图显示**: 使用 Petal 主题瓦片作为底图
// - **NIED 强震数据**: 显示日本 K-NET/KiK-net 测站实时震度
// - **KMA 娴嬬珯鏁版嵁**: 鏄剧ず闊╁浗姘旇薄鍘呮祴绔欏疄鏃堕渿搴?// - **S-net 娴峰簳鏁版嵁**: 鏄剧ず鏃ユ湰娴峰簳鍦伴渿瑙傛祴缃戞暟鎹?// - **CENC 浠櫒鐑堝害**: 鏄剧ず涓浗鍦伴渿鍙扮綉涓績浠櫒鐑堝害鍒嗗竷
// - **鍦伴渿娉㈠姩鐢?*: 鏄剧ず棰勮鍦伴渿娉紶鎾姩鐢?// - **鍘嗗彶鍦伴渿鏍囪**: 鏄剧ず閫変腑鐨勫巻鍙插湴闇囦綅缃?//
// ## 鏁版嵁娴?//
// 1. 鍚勭洃娴嬫湇鍔＄嫭绔嬭繍琛岋紝閫氳繃鍥炶皟鏇存柊鐘舵€?// 2. 鐘舵€佸彉鍖栬Е鍙?UI 閲嶇粯
// 3. 鏂伴璀︿簨浠惰Е鍙戝湴鍥捐嚜鍔ㄥ畾浣?//
// ## 图层叠加顺序
//
// 1. 搴曞浘鐡︾墖灞?// 2. NIED 闇囧害灞?// 3. KMA 闇囧害灞?// 4. S-net 娴峰簳灞?// 5. CENC 浠櫒鐑堝害灞?// 6. 鍦伴渿娉㈠姩鐢诲眰
// 7. 鍘嗗彶鍦伴渿鏍囪灞?
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:maplibre/maplibre.dart' as ml;

import 'vector_basemap_gpu_overlays.dart';
import 'cut17_tsunami_native_markers.dart' show TsunamiNativeMarkerLayer, TsunamiNativeSprite;

import 'background_map_graphics.dart';
import 'map_fdsn_motion_cache.dart';
import 'map_overlay_service_sync_coordinator.dart';
import 'map_provider_binding_coordinator.dart';

import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        defaultTargetPlatform,
        kIsWeb,
        listEquals,
        setEquals,
        mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/platform_info.dart';
import '../../core/mobile_weather_layers.dart';
import 'unified_event_wave_layers.dart';
export 'unified_event_wave_layers.dart' show unifiedMapLayerKey;
import 'sasmex_map_layer.dart';
import 'user_location_layer.dart';
import 'nied_intensity_layer.dart';
import 'nied_display_catalogue.dart';
import 'nied_station_paint_equivalence.dart';
import 'nied_resident_station_dots.dart' show niedResidentDotsEnabled;
import '../../services/nied_display_frame.dart';
import '../../services/nied_display_detection_frame.dart';
import 'dart:typed_data' show Uint8List;
import '../../services/sources/nied_source_station_frame.dart' show HostedNiedRows;
import '../../core/event_detection/event_detection_models.dart' show EventDetection, EventDetectionState;
import 'kma_intensity_layer.dart';
import 'cwa_station_layer.dart';
import 'palert_station_layer.dart';
import 'cenc_ir_layer.dart';
import 'history_marker_layer.dart';
import 'snet_layer.dart';
import 'volcano_layer.dart';
import 'volcano_ashfall_layer.dart';
import 'volcano_info_focus.dart';
import '../../core/utils/volcano_icon_assets.dart';
import 'seisjs_layer.dart';
import 'fdsn_station_layer.dart';
import 'fdsn_map_station_store.dart';
import '../../core/seedlink_station_style.dart';
import '../../core/fdsn_intensity.dart';
import '../../core/app_edition.dart';
import 'fssn_cmt_layer.dart';
import 'intensity_fill_layer.dart';
import 'information_event_fill_layer.dart';
import 'jma_lpgm_station_layer.dart' show JmaLpgmStationLayer;
import 'jma_lpgm_region_fill_layer.dart';
import '../../models/jma_lpgm_bulletin.dart';
import 'jma_region_value_label.dart';
import 'information_fill_geometry.dart';
import '../../models/unified_event_presentation.dart';
import 'station_dot_painter_layer.dart';
import 'tsunami_layer.dart';
import 'tsunami_region_layer.dart';
import 'tsunami_gauge_layer.dart';
import '../../services/native_jma_tsunami.dart';
import 'international_tsunami_layer.dart';
import 'nmefc_tsunami_layer.dart';
import 'typhoon_layer.dart';
import 'fan_radar_layer.dart';
import 'usgs_shakemap_layer.dart';
import 'usgs_shakemap_focus.dart';
import 'information_camera_group.dart';
import 'native_jma_tile_provider.dart';
import 'usgs_dyfi_focus.dart';
import '../../models/usgs_shakemap.dart';
import '../../models/usgs_dyfi.dart';
import '../../models/history_map_product.dart';
import '../../models/station_history_frame.dart';
import 'usgs_dyfi_layer.dart';
import 'jma_radar_layer.dart';
import 'jma_satellite_cloud_layer.dart';
import 'nsmc_satellite_cloud_layer.dart';
import 'gfs_wind_layer.dart';
import 'global_temperature_layer.dart';
import 'fan_satellite_cloud_layer.dart';
import 'weather_station_map_layer.dart';
import 'weather_alert_map_layer.dart';
import '../../models/weather_alert_map_item.dart';
import '../../services/sources/china_weather_alert_map_service.dart';
import 'eew_wave_camera_follow_gate.dart';
import 'eew_information_focus.dart';
import 'cenc_ir_focus.dart';
import 'information_focus_anchor.dart';
import '../../core/utils/cenc_ir_region_intensities.dart';
import '../../core/utils/topojson_loader.dart';
import 'desktop_event_camera_focus.dart';
import 'station_detection_focus.dart';
import '../ui/ui_scale.dart';
import 'jma_info_focus.dart';
import 'finite_camera_constraint.dart';
import 'allow_any_cert_tile_provider.dart';
import 'basemap_tile_cache.dart';
import 'map_config.dart';

import 'package:provider/provider.dart';

import '../../providers/quake_provider.dart';
import '../../providers/map_state_provider.dart';
import '../../state/seismic_map_scope.dart';
import '../../state/station_shake_detections.dart';
import '../../state/seismic_view_controller.dart' show SeismicView;
import '../../services/background_service.dart';
import '../../services/weather_playback_controller.dart';
import '../../services/obs_automation_input_service.dart';
import '../../services/sources/cma_local_weather_service.dart';
import '../../services/sources/lmoni_image_service.dart';
import '../../services/sources/lpgm_monitor_service.dart';
import '../../services/sources/nied_monitor.dart';
import '../../services/sources/nied_gif_observation.dart';
import '../../services/sources/nied_background_worker.dart';
import '../../services/sources/nied_source_estimation_worker.dart';
import '../../services/sources/native_nied_detection_owner.dart';
import '../../services/sources/nied_realtime_pipeline.dart';
import '../../services/sources/native_station_runtime.dart';
import '../../services/foreground_station_payload.dart';
import '../../services/sources/hosted_station_source_worker.dart';
import '../../services/nied_history_snapshot.dart';
import '../../services/station_history_capture.dart';
import '../../services/debug/replay_station_display.dart';
import '../../services/sources/nied_yahoo_service.dart';
import '../../services/sources/jp_shindo_scale.dart';
import '../../services/sources/shindo_color_util.dart';
import '../../services/sources/jma_volcano_map_service.dart';
import '../../services/sources/fan_radar_service.dart';
import '../../services/sources/jma_radar_service.dart';
import '../../services/sources/jma_satellite_cloud_service.dart';
import '../../services/sources/nsmc_satellite_cloud_service.dart';
import '../../services/sources/fan_satellite_cloud_service.dart';
import '../../services/sources/shake_detection_service.dart';
import '../../services/sources/kma_monitor.dart';
import '../../services/sources/cwa_station_service.dart';
import '../../services/sources/palert_service.dart';
import '../../services/sources/palert_detection_grid.dart';
import '../../services/sources/palert_source_driver.dart';
import '../../services/sources/palert_source_state.dart';
import 'palert_source_visibility.dart';
import '../ui/ui_runtime_flags.dart';
import '../../services/sources/seisjs_service.dart';
import '../../services/live_display_time.dart';
import '../../services/sources/fdsn_station_service.dart';
import '../../services/sources/fdsn_motion_service.dart';
import '../../services/sources/fdsn_realtime_pipeline.dart';
import '../../services/sources/fdsn_source_catalog.dart';
import '../../services/sources/snet_service.dart';
import '../../services/sources/whews_socket_client.dart';
import '../../services/sources/whews_station_service.dart';
import '../../services/sources/jian_station_service.dart';
import '../../services/sources/whews_nied_station_metadata.dart';
import 'china_fault_layer.dart';
import 'japan_fault_layer.dart';
import 'direct_maplibre_host.dart';
import 'vector_basemap_layer.dart';
import '../../services/location_service.dart';
import '../../core/calculator.dart';
import '../../core/source_estimation/jma2001_travel_time_approximation.dart';
import '../../core/source_estimation/source_estimation_models.dart';
import 'nied_wave_elapsed_clock.dart';
import 'history_product_camera_gate.dart';
import '../../core/source_estimation/source_station_phase_classifier.dart';
import '../../core/source_estimation/station_event_tracker.dart';
import '../../core/source_estimation/kotoho7_js_receiver_bridge.dart';
import '../../core/event_animation_clock.dart';
import '../../services/sound_effect_service.dart';
import '../../models/source_status.dart';
import '../../models/quake_message.dart';
import '../../models/jma_volcano_site.dart';
import '../../models/snet_station.dart';
import '../../models/unified_quake_data.dart';
import '../../models/cenc_ir_data.dart';
import '../../models/tsunami_message.dart';
import '../ui/station_dashboard.dart';
import 'station_summary_projection.dart';
import 'station_summary_worker.dart';
import '../../services/sources/nied_array_observation_processor.dart';

part 'inference_native_layer.dart';

({double pRadiusKm, double sRadiusKm}) niedWaveRadiiFromEstimate(
  SourceEstimate estimate, {
  double? algorithmElapsedSeconds,
}) {
  double? value(Object? raw) {
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw);
    return null;
  }

  if (estimate.method == 'nied_srev_hyp_rust_v1') {
    // SREV owns the radius and its hidden/empty sentinels. Do not reuse
    // the old RQ HYP cap or advance a hidden wave using wall-clock time.
    return (
      pRadiusKm: value(estimate.diagnostics['srev_p_radius_km']) ?? 0,
      sRadiusKm: value(estimate.diagnostics['srev_s_radius_km']) ?? 0,
    );
  }
  final bestSource = estimate.diagnostics['best_source'];
  final bestSourceMap = bestSource is Map ? bestSource : null;
  final frozen = (
    pRadiusKm:
        value(estimate.diagnostics['best_source_p_radius_km']) ??
        value(bestSourceMap?['pRadiusKm']) ??
        0,
    sRadiusKm:
        value(estimate.diagnostics['best_source_s_radius_km']) ??
        value(bestSourceMap?['sRadiusKm']) ??
        0,
  );
  final depthKm = estimate.depthKm;
  final radiusCapKm = value(estimate.diagnostics['wave_radius_cap_km']);
  if (estimate.method != 'nied_dart_hyp_v1' ||
      algorithmElapsedSeconds == null ||
      depthKm == null ||
      radiusCapKm == null) {
    return frozen;
  }
  const hiddenRadius = 999999.0;
  final elapsedSeconds = math.max(0.0, algorithmElapsedSeconds);
  if (elapsedSeconds >= 300.0) {
    return (pRadiusKm: hiddenRadius, sRadiusKm: hiddenRadius);
  }
  return (
    pRadiusKm: math.min(
      Jma2001TravelTimeApproximation.epicentralRadiusKm(
        elapsedSeconds: elapsedSeconds,
        depthKm: depthKm,
        pWave: true,
      ),
      radiusCapKm,
    ),
    sRadiusKm: math.min(
      Jma2001TravelTimeApproximation.epicentralRadiusKm(
        elapsedSeconds: elapsedSeconds,
        depthKm: depthKm,
        pWave: false,
      ),
      radiusCapKm,
    ),
  );
}

/// 地震地图视图组件
///
/// 搴旂敤鐨勬牳蹇冨湴鍥捐鍥撅紝璐熻矗闆嗘垚鍜屾樉绀烘墍鏈夊湴闇囩洃娴嬫暟鎹浘灞傘€?
class QuakeMapView extends StatefulWidget {
  /// 鍦板浘鎺у埗鍣?  ///
  /// 鐢ㄤ簬鎺у埗鍦板浘鐨勭Щ鍔ㄣ€佺缉鏀剧瓑鎿嶄綔銆?  /// 鐢辩埗缁勪欢浼犲叆锛屾敮鎸佸閮ㄦ帶鍒躲€?
  final MapController mapController;

  final void Function(StationSummaryData)? onStationDataChanged;
  final bool weatherOnly;
  final bool weatherMapVisible;
  final ValueChanged<Map<String, DateTime?>>? onWeatherFrameTimes;
  final ValueNotifier<WeatherPlaybackFrame?>? weatherPlayback;

  @visibleForTesting
  static Map<String, Object?>? debugDiagnosticsFor(State state) {
    if (state is! _QuakeMapViewState) return null;
    final bindings = state._providerBindings.diagnostics;
    final sync = state._overlayServiceSync.diagnostics;
    return <String, Object?>{
      'quakeProviderBindCount': bindings.quakeProviderBindCount,
      'quakeProviderUnbindCount': bindings.quakeProviderUnbindCount,
      'mapStateBindCount': bindings.mapStateBindCount,
      'mapStateUnbindCount': bindings.mapStateUnbindCount,
      'backgroundBindCount': bindings.backgroundBindCount,
      'backgroundUnbindCount': bindings.backgroundUnbindCount,
      'totalActiveListeners': bindings.totalActiveListeners,
      'bindingsDisposed': bindings.disposed,
      'overlaySyncAppliedCount': sync.appliedCount,
      'overlaySyncSkippedCount': sync.skippedNoOpCount,
      'cameraPolicyQueueCount': state._cameraPolicyQueueCount,
      'cameraPolicyCoalescedCount': state._cameraPolicyCoalescedCount,
      'buildCount': state._buildCount,
      'blinkClockActive': state._blinkClockLease != null,
      'fdsnCacheLength': state._fdsnMotionCache.length,
      'fdsnCacheEvictedCount': state._fdsnMotionCache.evictedCount,
      'selectedWeatherAlertId': state._selectedWeatherAlert.value?.id,
    };
  }

  @visibleForTesting
  static void debugSetSelectedWeatherAlert(
    State state,
    WeatherAlertMapItem? item,
  ) {
    if (state is _QuakeMapViewState) {
      state._selectedWeatherAlert.value = item;
    }
  }

  /// NIED 鏁版嵁婧愬垏鎹㈤€氱煡鍣?

  static final ValueNotifier<String> niedSourceNotifier = ValueNotifier(
    'lmoni',
  );

  /// Bumped after NIED GIF inject ends so the map clears inject residue and
  /// restarts the previously selected live NIED/GIF source.
  static final ValueNotifier<int> niedLiveRestoreNotifier = ValueNotifier<int>(
    0,
  );

  /// Clear inject residue and restart live NIED (lmoni/kmoni/yahoo/…).
  static void restoreNiedLiveSource([String? source]) {
    if (source != null && source.trim().isNotEmpty) {
      niedSourceNotifier.value = source.trim();
    }
    niedLiveRestoreNotifier.value++;
  }

  static const String kmaDataSourcePreferenceKey = 'kma_data_source';
  static const String snetDataSourcePreferenceKey = 'snet_data_source';
  static final ValueNotifier<String> kmaSourceNotifier = ValueNotifier('pews');
  static final ValueNotifier<String> snetSourceNotifier = ValueNotifier('msil');
  static final ValueNotifier<NiedReplayConfig> niedReplayNotifier =
      ValueNotifier(const NiedReplayConfig.disabled());
  static final ValueNotifier<int> shakeSensitivityNotifier = ValueNotifier<int>(
    2,
  );
  static final ValueNotifier<int> fdsnStationLimitNotifier = ValueNotifier<int>(
    FdsnMotionService.defaultStationLimit,
  );
  static const String tremStationEnabledPreferenceKey = 'trem_station_enabled';
  static const String displayShindo0PreferenceKey = 'station_display_shindo0';
  static const String kmaIntensityHoldPreferenceKey =
      'kma_intensity_hold_frames';
  static final ValueNotifier<DateTime?> niedArrayFrameTimeNotifier =
      ValueNotifier<DateTime?>(null);

  static final ValueNotifier<bool> tremStationEnabledNotifier =
      ValueNotifier<bool>(true);
  static final ValueNotifier<bool> displayShindo0Notifier = ValueNotifier<bool>(
    false,
  );
  static final ValueNotifier<int> kmaIntensityHoldNotifier = ValueNotifier<int>(
    1,
  );
  static const String fanEnabledPreferenceKey = 'api_source_fan_enabled';
  static const String wolfxEnabledPreferenceKey = 'api_source_wolfx_enabled';
  static const String wolfxSeisJsEnabledPreferenceKey =
      'api_source_wolfx_seisjs_enabled';
  static const String p2pquakeEnabledPreferenceKey =
      'api_source_p2pquake_enabled';
  static const String kmaPewsEnabledPreferenceKey =
      'api_source_kma_pews_enabled';
  static const String pAlertEnabledPreferenceKey = 'api_source_palert_enabled';
  static const String niedMonitorEnabledPreferenceKey =
      'api_source_nied_monitor_enabled';
  static const String niedLpgmEnabledPreferenceKey =
      'api_source_nied_lpgm_enabled';
  static const String snetEnabledPreferenceKey = 'api_source_snet_enabled';
  static const String fdsnSeedLinkEnabledPreferenceKey =
      'api_source_fdsn_seedlink_enabled';
  static const String whewsNiedEnabledPreferenceKey =
      WhewsStationService.niedEnabledPreferenceKey;
  static const String whewsSnetEnabledPreferenceKey =
      WhewsStationService.snetEnabledPreferenceKey;
  static const String whewsKmaEnabledPreferenceKey =
      WhewsStationService.kmaEnabledPreferenceKey;
  static final ValueNotifier<bool> kmaPewsEnabledNotifier = ValueNotifier<bool>(
    true,
  );
  static final ValueNotifier<bool> pAlertEnabledNotifier = ValueNotifier<bool>(
    AppEdition.hasPAlertStations,
  );
  static final ValueNotifier<bool> wolfxSeisJsEnabledNotifier =
      ValueNotifier<bool>(true);
  static final ValueNotifier<bool> niedMonitorEnabledNotifier =
      ValueNotifier<bool>(true);
  static final ValueNotifier<bool> niedLpgmEnabledNotifier =
      ValueNotifier<bool>(true);
  static final ValueNotifier<bool> snetEnabledNotifier = ValueNotifier<bool>(
    true,
  );
  static final ValueNotifier<bool> fdsnSeedLinkEnabledNotifier =
      ValueNotifier<bool>(false);
  static final ValueNotifier<bool> whewsNiedEnabledNotifier =
      ValueNotifier<bool>(false);
  static final ValueNotifier<bool> whewsSnetEnabledNotifier =
      ValueNotifier<bool>(false);
  static final ValueNotifier<bool> whewsKmaEnabledNotifier =
      ValueNotifier<bool>(false);
  const QuakeMapView({
    super.key,
    required this.mapController,
    this.onStationDataChanged,
    this.weatherOnly = false,
    this.weatherMapVisible = false,
    this.onWeatherFrameTimes,
    this.weatherPlayback,
  });

  @override
  State<QuakeMapView> createState() => _QuakeMapViewState();
}

/// 鍦伴渿鍦板浘瑙嗗浘鐘舵€佺被
///
/// 绠＄悊鍚勭洃娴嬫湇鍔＄殑鐢熷懡鍛ㄦ湡鍜屾暟鎹闃呫€?
class _QuakeMapViewState extends State<QuakeMapView> {
  static const double _splitUnifiedFocusDistanceKm =
      informationCameraSplitDistanceKm;

  ({String tileKey, String tileUrl}) _baseTileState(MapStateProvider mapState) {
    return (tileKey: mapState.tileKey, tileUrl: mapState.tileUrl);
  }

  final _weatherAlertLayerKey = GlobalKey<WeatherAlertMapLayerState>();
  int _weatherAlertPickRevision = 0;

  final GlobalKey _mapOverlayTreeKey = GlobalKey(
    debugLabel: 'quakeMapOverlayTree',
  );

  /// NIED 强震监测服务实例 (lmoni 图片解析算法)
  final LmoniImageService _lmoniService = LmoniImageService();

  /// NIED Yahoo CDN 鏈嶅姟瀹炰緥 (JSON 鏁版嵁婧?

  final NiedYahooService _yahooService = NiedYahooService();

  /// 鎽囨檭妫€娴嬫湇鍔″疄渚?

  final ShakeDetectionService _shakeDetection = ShakeDetectionService();
  final ObsAutomationInputService _obsAutomationInputs =
      ObsAutomationInputService();
  final NiedSourceEstimationWorker _niedSourceEstimationDriver =
      NiedSourceEstimationWorker(
        useSrevHyp: NativeNiedDetectionOwner.supported,
      );
  bool get _nativeNiedPipeline =>
      NiedRealtimePipeline.supported &&
      !BackgroundService().isAndroidConnectionHostedByForegroundService;
  late final NiedRealtimePipeline _niedPipeline = NiedRealtimePipeline()
    ..onFrame = _acceptPreparedNiedFrame
    ..onEstimate = (result) {
      if (mounted && _showNiedEstimatedEpicenter && _niedMonitorEnabled)
        result.publish();
    }
    ..onStatus = (status) {
      if (mounted) _updateWhewsStationStatus('NIED', status);
    }
    ..onError = (error) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          library: 'NIED realtime data owner',
        ),
      );
    };

  /// 鏄惁浣跨敤 Yahoo CDN 鏁版嵁婧?

  bool _useYahooSource = false;
  String _niedSource = 'lmoni';
  String _kmaSource = 'pews';
  String _snetSource = 'msil';

  /// 当前地图上选中的气象预警条目（驱动 WeatherAlertMapLayer 弹窗）
  final ValueNotifier<WeatherAlertMapItem?> _selectedWeatherAlert =
      ValueNotifier<WeatherAlertMapItem?>(null);
  DateTime? _popupClosedAt;

  /// KMA 监测服务实例

  final KmaMonitorService _kmaService = KmaMonitorService();

  /// S-net 海底观测服务实例

  final SnetService _snetService = SnetService();
  final WhewsStationService _whewsNiedService = WhewsStationService(
    kind: WhewsStationKind.nied,
    apiToken: '',
  );
  final WhewsStationService _whewsSnetService = WhewsStationService(
    kind: WhewsStationKind.snet,
    apiToken: '',
  );
  final WhewsStationService _whewsKmaService = WhewsStationService(
    kind: WhewsStationKind.kma,
    apiToken: '',
  );
  final JianStationService _jianNiedService = JianStationService(
    kind: WhewsStationKind.nied,
  );
  final JianStationService _jianSnetService = JianStationService(
    kind: WhewsStationKind.snet,
  );
  final JianStationService _jianKmaService = JianStationService(
    kind: WhewsStationKind.kma,
  );
  final LpgmMonitorService _lpgmService = LpgmMonitorService();

  /// KMA 图层是否可见

  final bool _kmaVisible = true;

  /// S-net 图层是否可见

  final bool _snetVisible = true;

  /// KMA 测站数据订阅
  StreamSubscription? _kmaStationSubscription;
  StreamSubscription? _whewsNiedSubscription;
  StreamSubscription? _whewsSnetSubscription;
  StreamSubscription? _whewsKmaSubscription;
  StreamSubscription? _jianNiedSubscription;
  StreamSubscription? _jianSnetSubscription;
  StreamSubscription? _jianKmaSubscription;
  StreamSubscription<Map<String, dynamic>>? _foregroundStationSubscription;
  NiedDisplayCatalogue? _niedTypedCatalogue;
  (String,int,int,int)? _niedCatalogueIdentity;
  int? _niedBusEpoch;
  NiedDisplayView? _niedTypedView;
  int? _niedExclusiveGeneration;
  int _niedLastSignal = 0;
  int _niedLastPreparedSequence = 0;
  NiedDisplayView? _niedRenderedView;
  Map<String,NiedDetectionGridCell>? _niedRenderedGrid;

  /// NIED lmoni 测站数据订阅
  StreamSubscription? _lmoniStationSub;
  StreamSubscription? _yahooStationSub;

  /// NIED 娴嬬珯鍒楄〃 (浠?lmoni 鍥剧墖瑙ｆ瀽)

  List<NiedStation> _niedStations = [];
  NiedMotionPeaks? _preparedNiedMotion;

  NiedMotionPeaks? get _displayNiedMotion {
    if (_stationReplayActive) return null;
    if (_niedStations.isEmpty) return noNiedMotion;
    if (_nativeNiedPipeline || _niedExclusiveGeneration != null) {
      return _preparedNiedMotion ?? noNiedMotion;
    }
    if (_usesArrayNied) return null;
    return NiedMonitorService().motion;
  }
  final List<LatLng> _niedGridCellCenters = []; // kanameishi: 宸茬敾鏍煎瓙涓績鐐?
  final List<LatLng> _kmaGridCellCenters = []; // kanameishi: KMA 宸茬敾鏍煎瓙涓績鐐?
  /// KMA 测站列表
  List<KmaStation> _kmaStations = [];
  final _niedArrayObservations = NiedArrayObservationProcessor();
  List<NiedStation> get _whewsNiedStations => _niedArrayObservations.stations;
  set _whewsNiedStations(List<NiedStation> stations) =>
      _niedArrayObservations.configure(stations);
  DateTime? _lastWhewsNiedDataTime;
  int _whewsNiedFrameSerial = 0;
  List<SnetStation> _whewsSnetStations = [];

  /// CWA 测站服务实例

  final CwaStationService _cwaService = CwaStationService();
  final PAlertService _pAlertService = PAlertService();
  late final PAlertSourceDriver _pAlertSourceDriver = PAlertSourceDriver(
    onChanged: () {
      if (mounted) _queueCameraPolicyRefresh();
    },
  );

  /// CWA 测站数据订阅
  StreamSubscription? _cwaStationSubscription;
  StreamSubscription? _pAlertStationSubscription;

  /// CWA 测站列表

  List<CwaStation> _cwaStations = [];
  List<PAlertStation> _pAlertStations = [];
  final PAlertDetectionGrid _pAlertDetectionGrid = PAlertDetectionGrid();
  bool _wolfxSeisJsEnabled = true;
  bool _kmaPewsEnabled = true;
  bool _pAlertEnabled = AppEdition.hasPAlertStations;
  bool _tremStationEnabled = true;
  bool _displayShindo0 = false;
  int _kmaIntensityHoldFrames = 1;
  bool _niedMonitorEnabled = true;
  bool _niedLpgmEnabled = true;
  bool _snetEnabled = true;
  bool _fdsnSeedLinkEnabled = false;
  bool _whewsNiedEnabled = false;
  bool _whewsSnetEnabled = false;
  bool _whewsKmaEnabled = false;

  bool get _usesWhewsNied => _whewsNiedEnabled && _niedSource == 'whews';
  bool get _usesWhewsSnet => _whewsSnetEnabled && _snetSource == 'whews';
  bool get _usesWhewsKma => _whewsKmaEnabled && _kmaSource == 'whews';
  bool get _usesArrayNied => _usesWhewsNied || _niedSource == 'jian';
  bool get _usesYahooData => _useYahooSource;

  bool get _usesArraySnet => _usesWhewsSnet || _snetSource == 'jian';
  bool get _usesArrayKma => _usesWhewsKma || _kmaSource == 'jian';

  /// CWA 图层是否可见

  final bool _cwaVisible = true;

  /// SeisJS 测站服务实例

  final SeisJsService _seisjsService = SeisJsService();

  /// SeisJS 测站数据订阅
  StreamSubscription? _seisjsSubscription;
  StreamSubscription? _lpgmSnapshotSubscription;

  /// SeisJS 测站列表

  List<SeisJsStation> _seisjsStations = [];
  List<SeisJsStation>? _resumedSeisJsStations;
  AppLifecycleListener? _displayExpiryLifecycle;
  bool _awaitingSeisJsResumeSnapshot = false;

  /// SeisJS 图层是否可见

  final bool _seisjsVisible = true;

  final Map<String, StreamSubscription> _fdsnStationSubscriptions = {};
  final FdsnMotionService _fdsnMotionService = FdsnMotionService();
  StreamSubscription? _fdsnMotionSubscription;
  final _fdsnStationStore = FdsnMapStationStore();
  bool get _nativeFdsnPipeline =>
      FdsnRealtimePipeline.supported &&
      !BackgroundService().isAndroidConnectionHostedByForegroundService;
  List<FdsnStation> _preparedFdsnStations = const [];
  Set<String> _preparedFdsnSources = const {};
  bool? _preparedFdsnConnected;
  late final _fdsnPipeline = FdsnRealtimePipeline()
    ..onFrame = _acceptPreparedFdsnFrame
    ..onError = (error) {
      if (mounted) {
        FlutterError.reportError(
          FlutterErrorDetails(exception: error, library: 'FDSN data owner'),
        );
      }
    };
  final ValueNotifier<int> _niedLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _kmaLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _cwaLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _pAlertLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _seisJsLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _snetLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> _fdsnLayerRevision = ValueNotifier<int>(0);
  final ValueNotifier<bool> _blinkNotifier = ValueNotifier<bool>(true);
  // Once a direct GPU host fails, this map instance stays on the existing
  // full CPU compatibility host. Never mount a FlutterMap around live GPU.
  late final bool _directGpuSupported =
      !VectorBasemapLayer.shouldUseCpuCanvas(
        preferCpuCanvas: false,
        hasInjectedService: false,
      );
  bool _directGpuFailed = false;

  bool _fdsnServicesActive = false;
  String _lastForegroundFdsnConfig = '';
  final Map<String, FdsnMotionSample> _pendingFdsnMotionSamples = {};
  final Map<String, FdsnMotionSample> _pendingFdsnMeasuredSamples = {};
  final MapFdsnMotionCache _fdsnMotionCache = MapFdsnMotionCache();
  Timer? _fdsnMotionFlushTimer;
  Timer? _fdsnMotionRestartTimer;

  /// NIED 图层是否可见

  final bool _niedLayerVisible = true;

  /// EEW 鏃舵槸鍚﹂殣钘忚娴嬬綉鏍?

  bool _hideGridOnEew = false;

  /// EEW 鏍囪闂儊鐘舵€?

  bool get _blinkOn => _blinkNotifier.value;
  EventAnimationLease? _blinkClockLease;
  int _cameraPolicyQueueCount = 0;
  int _cameraPolicyCoalescedCount = 0;
  int _buildCount = 0;
  EventAnimationLease? _waveAutoZoomClockLease;
  LatLng? _preferredViewCenter;
  double? _preferredDefaultZoom;

  /// 涓婃棰勮浜嬩欢鏁伴噺 (鐢ㄤ簬妫€娴嬫柊浜嬩欢)

  /// 涓婃淇℃伅浜嬩欢鏁伴噺 (鐢ㄤ簬妫€娴嬫柊浜嬩欢)

  LpgmSnapshot? _latestLpgmSnapshot;
  final JmaVolcanoMapService _volcanoMapService = JmaVolcanoMapService();
  List<JmaVolcanoSite> _volcanoSites = [];
  final FanRadarService _fanRadarService = FanRadarService();
  final FanRadarService _precipitationService = FanRadarService.precipitation();
  StreamSubscription<FanRadarFrame?>? _precipitationSubscription;
  FanRadarFrame? _latestPrecipitationFrame;
  final ValueNotifier<int> _precipitationLayerRevision = ValueNotifier<int>(0);
  StreamSubscription<FanRadarFrame?>? _fanRadarSubscription;
  FanRadarFrame? _latestFanRadarFrame;
  final ValueNotifier<int> _fanRadarLayerRevision = ValueNotifier<int>(0);
  final JmaRadarService _jmaRadarService = JmaRadarService();
  StreamSubscription<JmaRadarFrame?>? _jmaRadarSubscription;
  JmaRadarFrame? _latestJmaRadarFrame;
  final ValueNotifier<int> _jmaRadarLayerRevision = ValueNotifier<int>(0);
  final JmaSatelliteCloudService _jmaSatelliteCloudService =
      JmaSatelliteCloudService();
  StreamSubscription<JmaSatelliteCloudFrame?>? _jmaSatelliteCloudSubscription;
  JmaSatelliteCloudFrame? _latestJmaSatelliteCloudFrame;
  final ValueNotifier<int> _jmaSatelliteCloudLayerRevision = ValueNotifier<int>(
    0,
  );
  final NsmcSatelliteCloudService _nsmcSatelliteCloudService =
      NsmcSatelliteCloudService();
  StreamSubscription<NsmcSatelliteCloudFrame?>? _nsmcSatelliteCloudSubscription;
  NsmcSatelliteCloudFrame? _latestNsmcSatelliteCloudFrame;
  final ValueNotifier<int> _nsmcSatelliteCloudLayerRevision =
      ValueNotifier<int>(0);
  final FanSatelliteCloudService _fanSatelliteCloudService =
      FanSatelliteCloudService();
  StreamSubscription<FanSatelliteCloudFrame?>? _fanSatelliteCloudSubscription;
  FanSatelliteCloudFrame? _latestFanSatelliteCloudFrame;
  final ValueNotifier<int> _fanSatelliteCloudLayerRevision = ValueNotifier<int>(
    0,
  );

  /// Android 前台服务当前托管的低频图层连接。
  ///
  /// 这些图层仍由主 isolate 绘制，但请求和刷新由前台服务负责；集合用于
  /// 防止地图开关变化时重复启动前台服务重载。
  final Set<String> _foregroundHostedOverlayKeys = <String>{};
  int _lastTyphoonUpdateRevision = 0;
  ShakeDetectionSnapshot _latestDetectSnapshot = const ShakeDetectionSnapshot(
    stage: ShakeDetectStage.idle,
    weakCount: 0,
    detectedCount: 0,
    strongCount: 0,
    maxShindo: -1,
  );
  SeismicActiveEvent? _latestNiedSourceEvent;
  final _sourceDisplay = ValueNotifier<SeismicActiveEvent?>(null);
  String? _lastNiedStationFocusSignature;
  DateTime? _lastNiedStationFocusAt;
  LatLng? _niedDetectEpicenter;
  String? _niedSourceWaveEventId;
  String _lastNiedSourceEstimateSignature = 'none';
  EventAnimationLease? _niedWaveClockLease;
  final _niedWaveElapsedClock = NiedWaveElapsedClock();
  final ValueNotifier<int> _waveTick = ValueNotifier<int>(0);
  final SourceStationPhaseClassifier _sourceStationPhaseClassifier =
      const SourceStationPhaseClassifier();
  LatLng? _lastEpicenterFocus;
  String? _lastEpicenterSourceEventId;
  String? _lastKmaStationFocusSignature;
  DateTime? _lastKmaStationFocusAt;
  String? _lastTremStationFocusSignature;
  DateTime? _lastTremStationFocusAt;
  String? _lastPAlertStationFocusSignature;
  DateTime? _lastPAlertStationFocusAt;
  String _lastNiedLayerSignature = '';
  String _lastKmaLayerSignature = '';
  String _lastCwaLayerSignature = '';
  String _lastPAlertLayerSignature = '';
  String _lastSeisJsLayerSignature = '';
  String _lastSnetLayerSignature = '';
  String? _lastOrdinaryInformationSignature;
  int? _lastInformationCameraSignature;
  Set<String> _publishedInformationSignatures = {};
  String _lastCameraDatasetKey = '';
  bool _cameraPolicyQueued = false;
  bool _cameraPolicyForce = false;
  QuakeMessage? _preferredEventFocus;
  UnifiedQuakeData? _preferredUnifiedInfoFocus;
  int? _lastCameraCarouselIndex;
  final _desktopEventCameraFocus = DesktopEventCameraFocus();
  final _informationCameraGroups = InformationCameraGroups();
  final _informationFillExtents =
      <String, ({int revision, List<LatLng> points})>{};
  UnifiedQuakeData? _paintedManualInformation;
  bool _manualInformationHasPaintedRegions = false;
  final _historyProductCameraGate = HistoryProductCameraGate();
  final _desktopEewCameraGates = <String, EewWaveCameraFollowGate>{};
  List<LatLng> _preferredEventFocusPoints = const [];
  String? _preferredEventFocusSignature;
  Timer? _preferredEventFocusTimer;
  final _preferredInfoFillRevision = ValueNotifier<String?>(null);
  final EewWaveCameraFollowGate _eewWaveCameraFollowGate =
      EewWaveCameraFollowGate();
  Set<String> _activeCameraEewKeys = {};
  String? _lastSelectedHistoryCameraKey;
  int? _lastHistoryProductCameraKey;
  bool _pendingNiedStationFocus = false;
  bool _pendingKmaStationFocus = false;
  bool _pendingTremStationFocus = false;
  bool _pendingPAlertStationFocus = false;
  QuakeProvider? _quakeProvider;
  final _replayStations = ReplayStationDisplay();
  StationHistoryFrame? _pendingReplayNiedFrame;
  bool _replayNiedDecodeRunning = false;
  int _replayNiedDecodeGeneration = 0;
  bool _lastStationReplayActive = false;
  bool get _stationReplayActive =>
      _quakeProvider?.historyReplay.active == true &&
      !_quakeProvider!.unifiedEvents.any((e) => e.isEew && !e.isReplay);
  List<NiedStation> get _displayNied =>
      _stationReplayActive ? _replayStations.nied : _niedStations;
  List<KmaStation> get _displayKma =>
      _stationReplayActive ? _replayStations.kma : _kmaStations;
  List<CwaStation> get _displayCwa =>
      _stationReplayActive ? _replayStations.cwa : _cwaStations;
  List<PAlertStation> get _displayPalert =>
      _stationReplayActive ? _replayStations.palert : _pAlertStations;
  List<SeisJsStation> get _displaySeisjs => _stationReplayActive
      ? _replayStations.seisjs
      : _resumedSeisJsStations ?? _seisjsStations;
  List<SnetStation> get _displaySnet => _stationReplayActive
      ? _replayStations.snet
      : (_usesArraySnet ? _whewsSnetStations : _snetService.stations);

  void _onStationReplayChanged() {
    if (!mounted) return;
    _checkNiedAuthorityEligibility();
    final modeChanged = _lastStationReplayActive != _stationReplayActive;
    _lastStationReplayActive = _stationReplayActive;
    if (modeChanged) _refreshNiedSourceEventFromTracker();
    final frames = _quakeProvider!.historyReplay.stationSnapshots.value;
    final changed = _replayStations.update(frames, decodeNied: false);
    if (modeChanged) _notifyLayer(_niedLayerRevision);
    if (frames['nied'] case final niedFrame?) {
      if (changed.contains('nied')) _queueReplayNiedDecode(niedFrame);
    } else if (changed.contains('nied')) {
      _pendingReplayNiedFrame = null;
      _replayNiedDecodeGeneration++;
      _notifyLayer(_niedLayerRevision);
    }
    for (final entry in {
      'nied': _niedLayerRevision,
      'kma': _kmaLayerRevision,
      'cwa': _cwaLayerRevision,
      'palert': _pAlertLayerRevision,
      'seisjs': _seisJsLayerRevision,
      'snet': _snetLayerRevision,
    }.entries) {
      if (entry.key == 'nied') continue;
      if (modeChanged ||
          (_stationReplayActive && changed.contains(entry.key))) {
        _notifyLayer(entry.value);
      }
    }
    _emitStationSummary(changed: modeChanged ? null : changed);
  }

  void _queueReplayNiedDecode(StationHistoryFrame frame) {
    _pendingReplayNiedFrame = frame;
    if (_replayNiedDecodeRunning) return;
    _replayNiedDecodeRunning = true;
    final generation = _replayNiedDecodeGeneration;
    unawaited(_drainReplayNiedDecode(generation));
  }

  Future<void> _drainReplayNiedDecode(int generation) async {
    try {
      while (mounted && generation == _replayNiedDecodeGeneration) {
        final frame = _pendingReplayNiedFrame;
        if (frame == null) return;
        _pendingReplayNiedFrame = null;
        final decoded = await _replayStations.decodeNied(frame);
        if (!mounted || generation != _replayNiedDecodeGeneration) return;
        final latest =
            _quakeProvider?.historyReplay.stationSnapshots.value['nied'];
        if (!identical(frame, latest)) continue;
        _replayStations.applyNied(frame, decoded);
        if (_stationReplayActive) {
          _notifyLayer(_niedLayerRevision);
          _emitStationSummary(changed: const {'nied'});
        }
      }
    } catch (error, stackTrace) {
      debugPrint('[Replay] NIED display decode failed: $error\n$stackTrace');
    } finally {
      _replayNiedDecodeRunning = false;
      if (mounted && _pendingReplayNiedFrame != null) {
        _queueReplayNiedDecode(_pendingReplayNiedFrame!);
      }
    }
  }

  void _syncStationHistoryCaptureSettings() {
    final capture = StationHistoryCapture.instance;
    capture.setEnabled('nied', _niedMonitorEnabled);
    capture.setEnabled('snet', _snetEnabled);
    capture.setEnabled('kma', _kmaPewsEnabled);
    capture.setEnabled('cwa', _tremStationEnabled);
    capture.setEnabled('seisjs', _wolfxSeisJsEnabled);
    capture.setEnabled(
      'palert',
      _pAlertEnabled && AppEdition.hasPAlertStations,
    );
    capture.setEnabled('lpgm', _niedLpgmEnabled);
  }

  void _captureStationFrame(String kind, {bool backgroundRecorded = false}) {
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    if (hosted && StationHistoryFrame.kinds.contains(kind)) {
      // The ingress owner is the only archive producer. A display-only
      // catalogue is not a request to build a new UI receipt.
      MapDragTrace.mark('RQ/stations.managedArchive.$kind.uiCaptureSkipped');
      return;
    }
    if (backgroundRecorded ||
        (kind == 'kma' && _kmaService.nativeActive) ||
        (kind == 'cwa' && _cwaService.nativeActive) ||
        (kind == 'seisjs' && _seisjsService.nativeActive)) return;
    if (!hosted && const {'cwa', 'seisjs', 'palert'}.contains(kind)) return;
    final lpgmSnapshot = _latestLpgmSnapshot;
    if (kind == 'lpgm' && lpgmSnapshot == null) return;
    Map<String, dynamic> snapshot() => switch (kind) {
      'nied' => niedHistorySnapshot(
        _niedStations,
        _niedSource,
        _latestDetectSnapshot,
      ),
      'kma' => ForegroundStationPayload.kma(
        _kmaStations,
        dataTime: _kmaService.dataTimeNotifier.value,
      ),
      'cwa' => ForegroundStationPayload.cwa(
        _cwaStations,
        dataTime: _cwaService.dataTimeNotifier.value,
      ),
      'snet' => ForegroundStationPayload.snet(
        _usesArraySnet ? _whewsSnetStations : _snetService.stations,
      ),
      'seisjs' => ForegroundStationPayload.seisjs(
        _seisjsStations,
        dataTime: _seisjsService.dataTimeNotifier.value,
      ),
      'palert' => ForegroundStationPayload.palert(
        _pAlertStations,
        dataTime: _pAlertService.dataTimeNotifier.value,
        receivedTime: _pAlertService.receivedTimeNotifier.value,
        detection: _pAlertService.detectionSnapshot,
      ),
      'lpgm' => ForegroundStationPayload.lpgm(lpgmSnapshot!),
      _ => throw StateError('Unsupported station kind'),
    };
    final source = switch (kind) {
      'nied' => _usesArrayNied ? '$_niedSource.nied' : null,
      'snet' => _usesArraySnet ? '$_snetSource.snet' : null,
      'kma' => _usesArrayKma ? '$_kmaSource.kma' : null,
      'cwa' || 'seisjs' || 'palert' => kind,
      _ => null,
    };
    StationHistoryCapture.instance.publish(kind, snapshot, source: source);
  }

  MapStateProvider? _mapStateProvider;
  late final MapProviderBindingCoordinator _providerBindings;
  final MapOverlayServiceSyncCoordinator _overlayServiceSync =
      MapOverlayServiceSyncCoordinator();
  bool _mapDataServicesStarted = false;
  // 初始设为 true，保证第一次 _resumeMapDataServices 会真正启动数据源。
  // 进入后台时 _pauseMapDataServices 会将其置回 true，回到前台再恢复。
  bool _backgroundPaused = true;
  bool _initialCameraPolicyApplied = false;
  bool _lastCanAutoFollow = true;
  final AllowAnyCertTileProvider _tileProvider = AllowAnyCertTileProvider();
  late final TileProvider _jmaRadarTileProvider =
      _jmaRadarService.usesNativeBackend
      ? NativeJmaTileProvider(_jmaRadarService.loadNativeTile)
      : _tileProvider;
  late final TileProvider _jmaSatelliteTileProvider =
      _jmaSatelliteCloudService.usesNativeBackend
      ? NativeJmaTileProvider(_jmaSatelliteCloudService.loadNativeTile)
      : _tileProvider;
  final AllowAnyCertTileProvider _basemapTileProvider =
      AllowAnyCertTileProvider(cachingProvider: BasemapTileCache.shared);
  late final _backgroundMapGraphics = BackgroundMapGraphics(
    onRetentionChanged: _onMapGraphicsRetentionChanged,
  );
  final StreamController<void> _tileResetController =
      StreamController<void>.broadcast();

  void _handleTileLoadError(
    TileImage tile,
    Object error,
    StackTrace? stackTrace,
  ) {
    // 瓦片底层 RetryClient 已在 HTTP 层面进行 3 次重试。
    // 避免在此处调用全局 _tileResetController.add(null) 导致全图重置风暴（销毁所有已加载瓦片）。
    debugPrint('[MapTile] tile load error (${tile.coordinates}): $error');
  }

  bool get _showNiedEstimatedEpicenter =>
      _mapStateProvider?.showEstimatedEpicenter ?? false;

  SourceEstimate? get _latestNiedSourceEstimate =>
      _latestNiedSourceEvent?.estimate;

  bool get _hasNiedSourceEstimate =>
      _latestNiedSourceEstimate != null ||
      (_latestNiedSourceEvent != null &&
          _niedPublishedSourceEstimates(_latestNiedSourceEvent!).isNotEmpty);

  /// 涓存椂淇℃伅浜嬩欢瀹氫綅璁℃椂鍣?

  /// 鍒濆鍖栫姸鎬?  ///
  /// 鍚姩鎵€鏈夌洃娴嬫湇鍔″苟璁㈤槄鏁版嵁娴併€?  @override
  void initState() {
    super.initState();
    _providerBindings = MapProviderBindingCoordinator(
      onStationReplayChanged: _onStationReplayChanged,
      onQuakeProviderChanged: _onQuakeProviderChanged,
      onTyphoonListenableChanged: _onTyphoonListenableChanged,
      onMapStateChanged: _onMapStateChanged,
      onAllEventsExpired: () {
        if (!mounted) return;
        _queueCameraPolicyRefresh(force: false);
      },
      onWireStatusCallbacks: _wireStatusCallbacksFor,
      onUnwireStatusCallbacks: _unwireStatusCallbacks,
      onQuakeProviderBound: (provider) {
        _lastTyphoonUpdateRevision = provider.typhoonUpdateRevision;
      },
    );
    widget.weatherPlayback?.addListener(_onWeatherPlaybackChanged);
    seismicMapScope.addListener(_onSeismicMapScope);
    unawaited(_loadCencIrCameraGeography());
    _loadCameraDefaults();
    _volcanoSites = _volcanoMapService.sites;
    _volcanoMapService.onSitesUpdated = (items) {
      if (!mounted) return;
      setState(() => _volcanoSites = items);
    };
    _latestFanRadarFrame = _fanRadarService.latestFrame;
    _latestPrecipitationFrame = _precipitationService.latestFrame;
    _precipitationSubscription = _precipitationService.frameStream.listen((
      frame,
    ) {
      if (!mounted) return;
      _latestPrecipitationFrame = frame;
      _notifyLayer(_precipitationLayerRevision);
    });
    _fanRadarSubscription = _fanRadarService.frameStream.listen((frame) {
      if (!mounted) return;
      _latestFanRadarFrame = frame;
      _notifyLayer(_fanRadarLayerRevision);
    });
    _latestJmaRadarFrame = _jmaRadarService.latestFrame;
    _jmaRadarSubscription = _jmaRadarService.frameStream.listen((frame) {
      if (!mounted) return;
      _latestJmaRadarFrame = frame;
      _notifyLayer(_jmaRadarLayerRevision);
    });
    _latestJmaSatelliteCloudFrame = _jmaSatelliteCloudService.latestFrame;
    _jmaSatelliteCloudSubscription = _jmaSatelliteCloudService.frameStream
        .listen((frame) {
          if (!mounted) return;
          _latestJmaSatelliteCloudFrame = frame;
          _notifyLayer(_jmaSatelliteCloudLayerRevision);
        });
    _latestNsmcSatelliteCloudFrame = _nsmcSatelliteCloudService.latestFrame;
    _nsmcSatelliteCloudSubscription = _nsmcSatelliteCloudService.frameStream
        .listen((frame) {
          if (!mounted) return;
          _latestNsmcSatelliteCloudFrame = frame;
          _notifyLayer(_nsmcSatelliteCloudLayerRevision);
        });
    _latestFanSatelliteCloudFrame = _fanSatelliteCloudService.latestFrame;
    _fanSatelliteCloudSubscription = _fanSatelliteCloudService.frameStream
        .listen((frame) {
          if (!mounted) return;
          _latestFanSatelliteCloudFrame = frame;
          _notifyLayer(_fanSatelliteCloudLayerRevision);
        });
    QuakeMapView.fdsnStationLimitNotifier.addListener(
      _onFdsnStationLimitChanged,
    );
    QuakeMapView.tremStationEnabledNotifier.addListener(
      _onTremStationEnabledChanged,
    );
    QuakeMapView.displayShindo0Notifier.addListener(_onDisplayShindo0Changed);
    QuakeMapView.kmaIntensityHoldNotifier.addListener(
      _onKmaIntensityHoldChanged,
    );
    QuakeMapView.wolfxSeisJsEnabledNotifier.addListener(
      _onWolfxSeisJsEnabledChanged,
    );
    QuakeMapView.kmaPewsEnabledNotifier.addListener(_onKmaPewsEnabledChanged);
    QuakeMapView.kmaSourceNotifier.addListener(_onKmaSourceChanged);
    QuakeMapView.pAlertEnabledNotifier.addListener(_onPAlertEnabledChanged);
    UiRuntimeFlags.hideGridOnEewNotifier.addListener(_onHideGridOnEewChanged);
    QuakeMapView.niedMonitorEnabledNotifier.addListener(
      _onNiedMonitorEnabledChanged,
    );
    QuakeMapView.niedLpgmEnabledNotifier.addListener(_onNiedLpgmEnabledChanged);
    QuakeMapView.snetEnabledNotifier.addListener(_onSnetEnabledChanged);
    QuakeMapView.snetSourceNotifier.addListener(_onSnetSourceChanged);
    QuakeMapView.fdsnSeedLinkEnabledNotifier.addListener(
      _onFdsnSeedLinkEnabledChanged,
    );
    QuakeMapView.whewsNiedEnabledNotifier.addListener(
      _onWhewsNiedEnabledChanged,
    );
    QuakeMapView.whewsSnetEnabledNotifier.addListener(
      _onWhewsSnetEnabledChanged,
    );
    QuakeMapView.whewsKmaEnabledNotifier.addListener(_onWhewsKmaEnabledChanged);
    LocationService().positionListenable.addListener(_onUserLocationChanged);
    _latestNiedSourceEvent = _displayNiedSourceEvent;
    _sourceDisplay.value = _latestNiedSourceEvent;
    ReplaySourceEstimation.instance.addListener(_onReplaySourceChanged);
    StationEventTracker.instance.currentNiedEvent.addListener(
      _onNiedSourceEventChanged,
    );
    _kmaStationSubscription = _kmaService.stationStream.listen((stations) {
      if (!mounted) return;
      if (_kmaService.nativeActive) {
        if (_obsAutomationInputs.hasListeners) {
          _obsAutomationInputs.ingestStationSnapshot(
            'kma',
            _kmaService.nativeAutomationSamples,
          );
        }
      } else {
        _ingestKmaAutomationStations(stations);
      }
      final signature = _kmaService.nativeActive
          ? _kmaService.nativeLayerSignature
          : _kmaLayerSignature(stations);
      if (signature != _lastKmaLayerSignature) {
        _lastKmaLayerSignature = signature;
        _kmaStations = stations;
        _notifyLayer(_kmaLayerRevision);
      } else {
        _kmaStations = stations;
      }
      if (_pendingKmaStationFocus) {
        _pendingKmaStationFocus = false;
        _requestKmaStationFocus(force: true);
      }
      _syncActivityTimers();
      if (!_usesArrayKma) _captureStationFrame('kma');
      _emitStationSummary(changed: const {'kma'});
    });
    _whewsNiedSubscription = _whewsNiedService.frameStream.listen(
      _onWhewsNiedFrame,
    );
    _whewsSnetSubscription = _whewsSnetService.frameStream.listen(
      _onWhewsSnetFrame,
    );
    _whewsKmaSubscription = _whewsKmaService.frameStream.listen(
      _onWhewsKmaFrame,
    );
    _jianNiedSubscription = _jianNiedService.frameStream.listen(
      _onWhewsNiedFrame,
    );
    _jianSnetSubscription = _jianSnetService.frameStream.listen(
      _onWhewsSnetFrame,
    );
    _jianKmaSubscription = _jianKmaService.frameStream.listen(_onWhewsKmaFrame);
    _whewsNiedService.stateNotifier.addListener(_onWhewsNiedStateChanged);
    _whewsSnetService.stateNotifier.addListener(_onWhewsSnetStateChanged);
    _whewsKmaService.stateNotifier.addListener(_onWhewsKmaStateChanged);
    _jianNiedService.stateNotifier.addListener(_onJianNiedStateChanged);
    _jianSnetService.stateNotifier.addListener(_onJianSnetStateChanged);
    _jianKmaService.stateNotifier.addListener(_onJianKmaStateChanged);
    _foregroundStationSubscription = BackgroundService().onForegroundStationData
        .listen(_onForegroundStationData);
    _cwaStationSubscription = _cwaService.stationStream.listen((stations) {
      if (!mounted) return;
      if (_cwaService.nativeActive) {
        if (_obsAutomationInputs.hasListeners) {
          _obsAutomationInputs.ingestStationSnapshot(
            'trem',
            _cwaService.nativeAutomationSamples,
          );
        }
      } else {
        _ingestTremAutomationStations(stations);
      }
      final signature = _cwaService.nativeActive
          ? _cwaService.nativeLayerSignature
          : _cwaLayerSignature(stations);
      if (signature != _lastCwaLayerSignature) {
        _lastCwaLayerSignature = signature;
        _cwaStations = stations;
        _notifyLayer(_cwaLayerRevision);
      } else {
        _cwaStations = stations;
      }
      if (_pendingTremStationFocus) {
        _pendingTremStationFocus = false;
        _requestTremStationFocus(force: true);
      }
      _syncActivityTimers();
      _captureStationFrame('cwa');
      _emitStationSummary(changed: const {'cwa'});
    });
    _pAlertStationSubscription = _pAlertService.stationStream.listen((
      stations,
    ) {
      if (!mounted) return;
      if (_pAlertService.nativeActive) {
        final enabled =
            PAlertService.sourceEstimationAvailable &&
            _pAlertEnabled &&
            _showNiedEstimatedEpicenter;
        _pAlertService.setInferenceEnabled(enabled);
        if (enabled) {
          final events = _pAlertService.nativeSourceEvents;
          if (events.isNotEmpty || PAlertSourceState.events.value.isNotEmpty) {
            PAlertSourceState.events.value = events;
            _queueCameraPolicyRefresh();
          }
        }
      } else {
        _processPAlertSourceEstimation(stations, {
          for (final entry in _pAlertService.detectionSnapshot.detectedStations)
            entry.code,
        });
      }
      if (_pAlertService.nativeActive) {
        if (_obsAutomationInputs.hasListeners) {
          _obsAutomationInputs.ingestStationSnapshot(
            'palert',
            _pAlertService.nativeAutomationSamples,
          );
        }
      } else {
        _ingestPAlertAutomationStations(stations);
      }
      final signature = _pAlertService.nativeActive
          ? _pAlertService.nativeLayerSignature
          : _pAlertLayerSignature(stations);
      if (signature != _lastPAlertLayerSignature) {
        _lastPAlertLayerSignature = signature;
        _pAlertStations = stations;
        _notifyLayer(_pAlertLayerRevision);
      } else {
        _pAlertStations = stations;
      }
      _captureStationFrame('palert');
      _emitStationSummary(changed: const {'palert'});
    });
    _seisjsSubscription = _seisjsService.stationStream.listen((stations) {
      if (!mounted) return;
      if (_seisjsService.nativeActive) {
        if (_obsAutomationInputs.hasListeners) {
          _obsAutomationInputs.ingestStationSnapshot(
            'seisjs',
            _seisjsService.nativeAutomationSamples,
          );
        }
      } else {
        _ingestSeisJsAutomationStations(stations);
      }
      final signature = _seisjsService.nativeActive
          ? _seisjsService.nativeLayerSignature
          : _seisJsLayerSignature(stations);
      final recheck =
          _awaitingSeisJsResumeSnapshot || _resumedSeisJsStations != null;
      _awaitingSeisJsResumeSnapshot = false;
      _seisjsStations = stations;
      if (recheck) _recheckSeisJsResumeDisplay();
      if (recheck || signature != _lastSeisJsLayerSignature) {
        _lastSeisJsLayerSignature = signature;
        _notifyLayer(_seisJsLayerRevision);
      }
      _captureStationFrame('seisjs');
      _emitStationSummary(changed: const {'seisjs'});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _startMapDataServices();
    });
    if (BackgroundService().isBackgroundHandlingEnabled) {
      _providerBindings.bindMapUiVisibility(
        BackgroundService().mapUiVisibility,
        _onMapUiVisibilityChanged,
      );
    }
    if (Platform.isAndroid) {
      _displayExpiryLifecycle = AppLifecycleListener(
        onShow: _recheckStationDisplayExpiry,
      );
      _backgroundMapGraphics.setWindowVisible(
        BackgroundService().mapUiVisibility.value,
      );
    }
    _providerBindings.bindConnectionHosting(
      BackgroundService().connectionHostingNotifier,
      _onConnectionHostingChanged,
    );
  }

  void _onConnectionHostingChanged() {
    if (!mounted) return;
    _checkNiedAuthorityEligibility();
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _pauseMapDataServices();
    } else {
      _resumeMapDataServices();
    }
  }

  NiedDisplayView? get _niedOverlayDisplay =>
      !_stationReplayActive && _niedLayerVisible && _niedMonitorEnabled ? _niedTypedView : null;

  void _checkNiedAuthorityEligibility() {
    if(!BackgroundService().isAndroidConnectionHostedByForegroundService ||
        _niedCatalogueIdentity?.$1 != _niedSource || !_niedMonitorEnabled) {
      _releaseNiedAuthority(reason:'RQ/niedAuthority.release.eligibility');
    }
  }

  void _releaseNiedAuthority({bool repaint=true,bool clearCatalogue=false,required String reason}) {
    if (_niedExclusiveGeneration != null) {
      _syncHostedPhysicalLayers(false);
      _preparedNiedMotion = null;
    }
    final hadView=_niedTypedView!=null;
    _niedTypedView=null;
    _niedRenderedView=null;
    _niedRenderedGrid=null;
    _niedExclusiveGeneration=null;
    _niedBusEpoch=null;
    _niedLastSignal=0;
    _niedLastPreparedSequence=0;
    if(clearCatalogue || _niedCatalogueIdentity?.$1!=_niedSource){
      _niedCatalogueIdentity=null; _niedTypedCatalogue=null;
    }
    if(hadView && repaint && mounted) {
      _lastNiedLayerSignature='';
      _notifyLayer(_niedLayerRevision);
      _emitStationSummary(changed:const {'nied','detection'});
    }
  }

  // Transients travel in their own ordered FIFO packets; never replayed as initial state.
  void _onNiedAuthorityControl(Map<String,dynamic> m) {
    if(widget.weatherOnly || !_niedMonitorEnabled || m['source']!=_niedSource || m['hostedInitialView']==true) return;
    final seq=m['sequence'], gen=m['generation'], signals=m['signals'];
    if(seq is! int || gen is! int || signals is! List || signals.any((s)=>s!=null && s is! int)) {
      throw const FormatException('Malformed hosted NIED signals');
    }
    if(_niedBusEpoch!=m['hostedBusEpoch'] || _niedExclusiveGeneration!=gen || seq<=_niedLastSignal) return;
    _niedLastSignal=seq;
    for(final s in signals){ if(s==null){ _onNiedShakeExpired(); } else { _onNiedShakeDetected(s as int); } }
  }

  void _acceptHostedPreparedNied(Map<String,dynamic> m) {
    if(widget.weatherOnly || !_niedMonitorEnabled || m['source']!=_niedSource) return;
    final gen=m['generation'] as int,seq=m['sequence'] as int,count=m['count'] as int;
    final epoch=m['hostedBusEpoch'] as int;
    if(_niedBusEpoch==epoch && _niedExclusiveGeneration==gen && seq<=_niedLastPreparedSequence) return;
    final initial=m['hostedInitialView']==true;
    final catalogue=m['catalogue'] as Uint8List;
    final rows=HostedNiedRows(m['rows'] as Uint8List,count,catalogue:catalogue);
    final rawStamp=m['dataTime'] as String?;
    final stamp=rawStamp==null?null:DateTime.parse(rawStamp);
    final hasDisplay=m['rqnd']!=null;
    final key=(_niedSource,epoch,gen,m['catalogueVersion'] as int);
    NiedDisplayView? view;
    var det=ShakeDetectionService.idleSnapshot;
    if(hasDisplay){
      final obs=NiedDisplayFrame.decode(m['rqnd'] as Uint8List);
      final grid=NiedDisplayDetectionFrame.decode(m['rqdg'] as Uint8List);
      if(obs==null || grid==null || obs.count!=count || stamp==null ||
          obs.frameStampMicros!=stamp.microsecondsSinceEpoch || gen!=obs.generation ||
          !grid.matchesStationFrame(obs)) throw const FormatException('Mismatched hosted RQND/RQDG');
      if(_niedCatalogueIdentity!=key) {
        _niedTypedCatalogue=NiedDisplayCatalogue.fromOwnerBytes(catalogue,obs);
        _niedCatalogueIdentity=key;
      }
      view=_niedTypedCatalogue?.bind(obs,generation:gen,
        acceptedFrameStampMicros:stamp.microsecondsSinceEpoch,authoritativeLiveVisible:true);
      if(view==null) throw const FormatException('Hosted NIED catalogue identity mismatch');
      det=unpackNiedDisplayDetection(grid);
    }else if(stamp!=null && count>0) {
      throw const FormatException('Missing hosted NIED observation frame');
    }else{
      _niedCatalogueIdentity=null;
      _niedTypedCatalogue=null;
    }
    if(_niedBusEpoch!=epoch || _niedExclusiveGeneration!=gen){
      _shakeDetection.reset(clearStationState:true,clearStationValues:false,detachStations:true,emitSnapshot:false);
      _niedLastSignal=0;
    }
    final reuse = view!=null && _niedBusEpoch==epoch && _niedExclusiveGeneration==gen && !niedResidentDotsEnabled &&
        _niedRenderedView!=null && _niedRenderedGrid!=null &&
        sameNiedTypedStationPaint(_niedRenderedView!,view) &&
        sameNiedGridPaint(_niedRenderedGrid!,det.gridCells);
    _niedExclusiveGeneration=gen;
    _niedBusEpoch=epoch;
    _niedLastPreparedSequence=seq;
    _niedStations=rows;
    final motion = m['motion'];
    _preparedNiedMotion = motion is List && motion.length == 3
        ? ((motion[0] as num?)?.toDouble(), (motion[1] as num?)?.toDouble(),
            (motion[2] as num?)?.toDouble())
        : noNiedMotion;
    if (!_showNiedEstimatedEpicenter) _syncHostedPhysicalLayers(false);
    _niedTypedView=view;
    _latestDetectSnapshot=det;
    if(_usesArrayNied){ QuakeMapView.niedArrayFrameTimeNotifier.value=stamp; }
    else if(_useYahooSource){_yahooService.dataFrameTime.value=stamp;}
    else{ NiedMonitorService().dataFrameTime.value=stamp;
      if(QuakeMapView.niedReplayNotifier.value.enabled) NiedMonitorService().replayFrameTime.value=stamp;}
    if(!initial && _obsAutomationInputs.hasListeners){
      final e=m['event'];
      if(e is Map){
        DateTime? date(String k) => e[k]==null ? null : DateTime.parse(e[k] as String);
        _obsAutomationInputs.ingestEventDetection('nied',EventDetection(
          detectorId:e['detector'] as String,sourceId:e['source'] as String,eventId:e['id'] as String?,
          state:EventDetectionState.values.byName(e['state'] as String),observedAt:date('observed')!,
          startedAt:date('started'),updatedAt:date('updated'),endedAt:date('ended'),
          memberStationIds:List<String>.from(e['members'] as List),detectionScore:(e['score'] as num).toDouble(),
          maxIntensity:e['max'] as int,reasonCodes:Set<String>.from(e['reasons'] as List),
          metadata:Map<String,Object?>.from(e['metadata'] as Map)));
      }
      _ingestNiedAutomationStations(rows);
    }
    if(!initial && _showNiedEstimatedEpicenter) {
      unawaited(_processNiedSourceEstimation(rows,hostedNativeInput:NativeNiedDetectionOwner.supported));
    }
    if(reuse){ _niedRenderedView=view; MapDragTrace.mark('RQ/niedDots.visualSkip'); }
    else{ _notifyLayer(_niedLayerRevision); }
    _requestNiedStationFocus();
    _emitStationSummary(changed:const {'nied','detection'});
    _syncActivityTimers();
    MapDragTrace.mark('RQ/niedAuthority.applied');
  }

  void _onForegroundStationData(Map<String, dynamic> payload) {
    final trace = MapDragTrace.begin(switch (payload['kind']) {
      'signal' => 'RQ/stations.foreground.signal',
      'nied' => 'RQ/stations.foreground.nied',
      'niedAuthorityControl' => 'RQ/niedAuthority.control',
      'kma' => 'RQ/stations.foreground.kma',
      'cwa' => 'RQ/stations.foreground.cwa',
      'snet' => 'RQ/stations.foreground.snet',
      'seisjs' => 'RQ/stations.foreground.seisjs',
      'palert' => 'RQ/stations.foreground.palert',
      'lpgm' => 'RQ/stations.foreground.lpgm',
      'fdsnStations' => 'RQ/stations.foreground.fdsnStations',
      'fdsnMotion' => 'RQ/stations.foreground.fdsnMotion',
      'fdsnStatus' => 'RQ/stations.foreground.fdsnStatus',
      'volcanoSites' => 'RQ/stations.foreground.volcanoSites',
      'fanRadar' => 'RQ/stations.foreground.fanRadar',
      'jmaRadar' => 'RQ/stations.foreground.jmaRadar',
      'jmaSatelliteCloud' => 'RQ/stations.foreground.jmaSatelliteCloud',
      'nsmcSatelliteCloud' => 'RQ/stations.foreground.nsmcSatelliteCloud',
      'cmaPrecipitation' => 'RQ/stations.foreground.cmaPrecipitation',
      'fanSatellite' => 'RQ/stations.foreground.fanSatellite',
      'whewsNied' => 'RQ/stations.foreground.whewsNied',
      'whewsSnet' => 'RQ/stations.foreground.whewsSnet',
      'whewsKma' => 'RQ/stations.foreground.whewsKma',
      _ => 'RQ/stations.foreground.other',
    });
    try {
      _acceptForegroundStationData(payload);
    } finally {
      MapDragTrace.end(trace);
    }
  }

  void _acceptForegroundStationData(Map<String, dynamic> payload) {
    if (!mounted ||
        !BackgroundService().isAndroidConnectionHostedByForegroundService) {
      return;
    }
    final live = payload['hostedInitialView'] != true;
    final kind = payload['kind']?.toString();
    if (kind == 'niedPrepared') {
      _acceptHostedPreparedNied(payload);
      return;
    }
    if (kind == 'niedAuthorityControl') {
      _onNiedAuthorityControl(payload);
      return;
    }
    if (kind == 'nied' &&
        payload['source'] == 'yahoo' &&
        payload['catalogueOnly'] == true) {
      _acceptHostedYahooCatalogue(payload['stations']);
      return;
    }
    final original = payload['originalJson'];
    if (original is Map) {
      final source = switch (kind) {
        'whewsNied' => '${payload['source'] ?? 'whews'}.nied',
        'whewsSnet' => '${payload['source'] ?? 'whews'}.snet',
        'whewsKma' => '${payload['source'] ?? 'whews'}.kma',
        _ => kind,
      };
      if (source != null)
        StationHistoryCapture.instance.restoreOriginal(source, original);
    }
    if (kind == 'signal') {
      _handleForegroundStationSignal(payload);
      return;
    }
    final rawStations = payload['stations'];
    switch (kind) {
      case 'nied':
        throw StateError('Android NIED observation must arrive as niedPrepared');
      case 'kma':
        if (_usesArrayKma || !_kmaPewsEnabled) return;
        _kmaService.dataTimeNotifier.value = ForegroundStationPayload.frameTime(
          payload,
        );
        final stations = ForegroundStationPayload.decodeKma(rawStations);
        _kmaStations = stations;
        if (live) _ingestKmaAutomationStations(stations);
        final kmaPayloadSig = payload['layerSignature']?.toString() ?? '';
        final signature = kmaPayloadSig.isNotEmpty
            ? kmaPayloadSig
            : _kmaLayerSignature(stations);
        if (signature != _lastKmaLayerSignature) {
          _lastKmaLayerSignature = signature;
          _notifyLayer(_kmaLayerRevision);
        }
        if (live) _requestKmaStationFocus(force: true);
        if (live) _syncActivityTimers();
        if (live) _captureStationFrame(
          'kma',
          backgroundRecorded: payload['backgroundRecorded'] == true,
        );
        _emitStationSummary(changed: const {'kma'});
      case 'cwa':
        if (!_tremStationEnabled) return;
        _cwaService.dataTimeNotifier.value = ForegroundStationPayload.frameTime(
          payload,
        );
        final stations = ForegroundStationPayload.decodeCwa(rawStations);
        _cwaStations = stations;
        if (live) _ingestTremAutomationStations(stations);
        final cwaPayloadSig = payload['layerSignature']?.toString() ?? '';
        final signature = cwaPayloadSig.isNotEmpty
            ? cwaPayloadSig
            : _cwaLayerSignature(stations);
        if (signature != _lastCwaLayerSignature) {
          _lastCwaLayerSignature = signature;
          _notifyLayer(_cwaLayerRevision);
        }
        if (live) _requestTremStationFocus(force: true);
        if (live) _syncActivityTimers();
        if (live) _captureStationFrame(
          'cwa',
          backgroundRecorded: payload['backgroundRecorded'] == true,
        );
        _emitStationSummary(changed: const {'cwa'});
      case 'snet':
        if (_usesArraySnet || !_snetEnabled) return;
        final stations = ForegroundStationPayload.decodeSnet(rawStations);
        _snetService.ingestExternalStations(stations, notify: live);
        final snetSignature = _snetLayerSignature(stations);
        if (snetSignature != _lastSnetLayerSignature) {
          _lastSnetLayerSignature = snetSignature;
          _notifyLayer(_snetLayerRevision);
        }
        if (live) _captureStationFrame('snet');
        _emitStationSummary(changed: const {'snet'});
      case 'seisjs':
        if (!_wolfxSeisJsEnabled) return;
        _seisjsService.dataTimeNotifier.value =
            ForegroundStationPayload.frameTime(payload);
        final stations = ForegroundStationPayload.decodeSeisJs(rawStations);
        final recheckResumedFrame =
            _awaitingSeisJsResumeSnapshot || _resumedSeisJsStations != null;
        _awaitingSeisJsResumeSnapshot = false;
        _seisjsStations = stations;
        if (recheckResumedFrame) _recheckSeisJsResumeDisplay();
        if (live) _ingestSeisJsAutomationStations(stations);
        final seisJsPayloadSig = payload['layerSignature']?.toString() ?? '';
        final signature = seisJsPayloadSig.isNotEmpty
            ? seisJsPayloadSig
            : _seisJsLayerSignature(stations);
        if (recheckResumedFrame || signature != _lastSeisJsLayerSignature) {
          _lastSeisJsLayerSignature = signature;
          _notifyLayer(_seisJsLayerRevision);
        }
        _emitStationSummary(changed: const {'seisjs'});
        if (live) _captureStationFrame(
          'seisjs',
          backgroundRecorded: payload['backgroundRecorded'] == true,
        );
      case 'palert':
        if (!_pAlertEnabled) return;
        final decoded = payload[HostedPAlertPreparedDisplay.payloadKey];
        final prepared = decoded is HostedPAlertPreparedDisplay ? decoded : null;
        _pAlertService.dataTimeNotifier.value = prepared != null
            ? prepared.dataTime
            : ForegroundStationPayload.frameTime(payload);
        _pAlertService.receivedTimeNotifier.value = prepared != null
            ? prepared.receivedTime
            : DateTime.tryParse(payload['receivedTime']?.toString() ?? '');
        final stations = prepared?.stations ??
            ForegroundStationPayload.decodePAlert(
              rawStations,
              nativeDisplay: payload['nativeDisplay'] == true,
            );
        final detectionSuperseded = prepared != null &&
            payload[HostedPAlertPreparedDisplay.detectionSupersededKey] == true;
        if (live && !detectionSuperseded) {
          _processPAlertSourceEstimation(
            stations,
            ForegroundStationPayload.decodePAlertDetectedStationIds(
              payload,
              now: DateTime.now(),
            ),
          );
        }
        _pAlertStations = stations;
        if (live) _ingestPAlertAutomationStations(stations);
        if (!detectionSuperseded && (live || payload['hostedDetectionStateCurrent'] == true)) {
          _updatePAlertDetectionGrid(
            ForegroundStationPayload.decodePAlertDetection(
              payload,
              now: DateTime.now(),
            ),
            displayOnly: !live,
          );
        }
        final pAlertPayloadSig = payload['layerSignature']?.toString() ?? '';
        final signature = pAlertPayloadSig.isNotEmpty
            ? pAlertPayloadSig
            : _pAlertLayerSignature(stations);
        if (signature != _lastPAlertLayerSignature) {
          _lastPAlertLayerSignature = signature;
          _notifyLayer(_pAlertLayerRevision);
        }
        _emitStationSummary(changed: const {'palert'});
        if (live) _captureStationFrame(
          'palert',
          backgroundRecorded: payload['backgroundRecorded'] == true,
        );
      case 'lpgm':
        if (!_niedLpgmEnabled) return;
        final snapshot = ForegroundStationPayload.decodeLpgm(payload);
        if (snapshot == null) return;
        _latestLpgmSnapshot = snapshot;
        if (live) _captureStationFrame('lpgm');
        _emitStationSummary(changed: const {'lpgm'});
      case 'fdsnStations':
        final source = payload['source']?.toString();
        final stations = ForegroundStationPayload.decodeFdsnStations(
          rawStations,
        );
        final config = source == null ? null : FdsnSourceCatalog.find(source);
        if (_fdsnSeedLinkEnabled &&
            config != null &&
            _mapStateProvider?.isOverlayEnabled(config.overlayKey) == true) {
          final updated = _applyLatestFdsnMotionToStations(stations);
          _fdsnStationStore.setSource(source!, updated);
          _notifyLayer(_fdsnLayerRevision);
        }
      case 'fdsnMotion':
        final sample = ForegroundStationPayload.decodeFdsnMotion(payload);
        if (sample != null) _handleFdsnMotionSample(sample);
      case 'fdsnStatus':
        if (!_fdsnSeedLinkEnabled) return;
        _fdsnMotionService.acceptSourceStatuses(
          ForegroundStationPayload.decodeFdsnStatus(payload)
              .where((status) {
                final config = FdsnSourceCatalog.find(status.source);
                return config != null &&
                    _mapStateProvider?.isOverlayEnabled(config.overlayKey) ==
                        true;
              })
              .toList(growable: false),
        );
      case 'volcanoSites':
        _volcanoMapService.acceptSitesSnapshot(
          ForegroundStationPayload.decodeVolcanoSites(payload['sites']),
        );
      case 'fanRadar':
        final frame = ForegroundStationPayload.decodeFanRadar(payload);
        if (frame != null) {
          _latestFanRadarFrame = frame;
          _notifyLayer(_fanRadarLayerRevision);
        }
      case 'jmaRadar':
        final frame = ForegroundStationPayload.decodeJmaRadar(payload);
        if (frame != null) {
          _latestJmaRadarFrame = frame;
          _notifyLayer(_jmaRadarLayerRevision);
        }
      case 'jmaSatelliteCloud':
        if (_mapStateProvider?.isOverlayEnabled('jmaSatelliteCloudLayer') !=
            true)
          return;
        final frame = ForegroundStationPayload.decodeJmaSatelliteCloud(payload);
        if (frame != null) {
          _latestJmaSatelliteCloudFrame = frame;
          _notifyLayer(_jmaSatelliteCloudLayerRevision);
        }
      case 'nsmcSatelliteCloud':
        if (_mapStateProvider?.isOverlayEnabled('nsmcSatelliteCloudLayer') !=
            true)
          return;
        final frame = ForegroundStationPayload.decodeNsmcSatelliteCloud(
          payload,
        );
        if (frame != null) {
          _latestNsmcSatelliteCloudFrame = frame;
          _notifyLayer(_nsmcSatelliteCloudLayerRevision);
        }
      case 'cmaPrecipitation':
        if (_mapStateProvider?.isOverlayEnabled('precipitationChinaLayer') !=
            true)
          return;
        final frame = ForegroundStationPayload.decodeFanRadar(payload);
        if (frame != null) {
          _latestPrecipitationFrame = frame;
          _notifyLayer(_precipitationLayerRevision);
        }
      case 'fanSatellite':
        final frame = ForegroundStationPayload.decodeFanSatellite(payload);
        if (frame != null) {
          _latestFanSatelliteCloudFrame = frame;
          _notifyLayer(_fanSatelliteCloudLayerRevision);
        }
      case 'whewsNied':
        if (!_usesArrayNied ||
            !_niedMonitorEnabled ||
            (payload['source'] ?? 'whews') != _niedSource)
          return;
        final frame = _decodeForegroundWhewsFrame(payload);
        if (frame != null) _onWhewsNiedFrame(frame);
      case 'whewsSnet':
        if (!_usesArraySnet ||
            !_snetEnabled ||
            (payload['source'] ?? 'whews') != _snetSource)
          return;
        final frame = _decodeForegroundWhewsFrame(payload);
        if (frame != null) _onWhewsSnetFrame(frame, live: live);
      case 'whewsKma':
        if (!_usesArrayKma ||
            !_kmaPewsEnabled ||
            (payload['source'] ?? 'whews') != _kmaSource)
          return;
        if (!live) {
          _kmaStations = ForegroundStationPayload.decodeKma(payload['initialStations']);
          _kmaService.dataTimeNotifier.value = ForegroundStationPayload.frameTime(payload);
          final signature = _kmaLayerSignature(_kmaStations);
          if (signature != _lastKmaLayerSignature) {
            _lastKmaLayerSignature = signature;
            _notifyLayer(_kmaLayerRevision);
          }
          _emitStationSummary(changed: const {'kma'});
          return;
        }
        final frame = _decodeForegroundWhewsFrame(payload);
        if (frame != null) _onWhewsKmaFrame(frame);
    }
  }

  WhewsStationFrame? _decodeForegroundWhewsFrame(Map<String, dynamic> payload) {
    final dataTime = DateTime.tryParse(payload['dataTime']?.toString() ?? '');
    final rawCoordinates = payload['coordinates'];
    final rawValues = payload['values'];
    if (dataTime == null || rawCoordinates is! List || rawValues is! List) {
      return null;
    }
    final coordinates = <LatLng>[];
    for (final raw in rawCoordinates.whereType<Map>()) {
      final lat = _foregroundNumber(raw['lat']);
      final lng = _foregroundNumber(raw['lng']);
      if (lat == null || lng == null) return null;
      coordinates.add(LatLng(lat, lng));
    }
    final values = rawValues
        .map(_foregroundNumber)
        .whereType<double>()
        .toList();
    if (coordinates.length != values.length) return null;
    final pga = _foregroundNumbers(payload['pga']);
    final pgv = _foregroundNumbers(payload['pgv']);
    return WhewsStationFrame(
      kind: WhewsStationKind.nied,
      dataTime: dataTime,
      coordinates: coordinates,
      values: values,
      source: payload['source']?.toString() ?? 'whews',
      codes:
          (payload['codes'] as List?)?.map((v) => v.toString()).toList() ??
          const [],
      names:
          (payload['names'] as List?)?.map((v) => v.toString()).toList() ??
          const [],
      regions:
          (payload['regions'] as List?)?.map((v) => v.toString()).toList() ??
          const [],
      stationTypes:
          (payload['stationTypes'] as List?)
              ?.map((v) => v.toString())
              .toList() ??
          const [],
      pga: pga,
      pgv: pgv,
      originalJson: payload['originalJson'] is Map
          ? Map<String, dynamic>.from(payload['originalJson'] as Map)
          : null,
    );
  }

  void _handleForegroundStationSignal(Map<String, dynamic> payload) {
    final source = payload['source']?.toString();
    final action = payload['action']?.toString();
    final value = _foregroundNumber(payload['value']);
    final detectedAt = DateTime.tryParse(
      payload['detectedAt']?.toString() ?? '',
    );
    if (source == 'kma') {
      if (action == 'detected' && value != null) {
        final intensity = value.round();
        _obsAutomationInputs.ingestLegacyNetworkDetection(
          network: 'kma',
          maxIntensity: intensity,
          observedAt: DateTime.now(),
        );
        _onKmaShakeDetected(intensity, detectedAt: detectedAt);
      } else if (action == 'expired') {
        _obsAutomationInputs.endLegacyNetworkDetection(
          network: 'kma',
          observedAt: DateTime.now(),
        );
        _onKmaShakeExpired();
      }
    } else if (source == 'trem') {
      if (action == 'detected' && value != null) {
        final intensity = value.round();
        _obsAutomationInputs.ingestLegacyNetworkDetection(
          network: 'trem',
          maxIntensity: intensity,
          observedAt: DateTime.now(),
        );
        _onTremShakeDetected(intensity, detectedAt: detectedAt);
      } else if (action == 'expired') {
        _obsAutomationInputs.endLegacyNetworkDetection(
          network: 'trem',
          observedAt: DateTime.now(),
        );
        _onTremShakeExpired();
      }
    } else if (source == 'palert') {
      if (action == 'detected' && value != null) {
        final intensity = value.round();
        _obsAutomationInputs.ingestLegacyNetworkDetection(
          network: 'palert',
          maxIntensity: intensity,
          observedAt: DateTime.now(),
        );
        _onPAlertShakeDetected(intensity, detectedAt: detectedAt);
      } else if (action == 'expired') {
        _obsAutomationInputs.endLegacyNetworkDetection(
          network: 'palert',
          observedAt: DateTime.now(),
        );
        _onPAlertShakeExpired();
      }
    }
  }

  static double? _foregroundNumber(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '');
  }

  static List<double> _foregroundNumbers(dynamic value) {
    if (value is! List) return const [];
    return value.map(_foregroundNumber).whereType<double>().toList();
  }

  Future<void> _startMapDataServices() async {
    if (!mounted || _mapDataServicesStarted) return;
    _mapDataServicesStarted = true;
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    _tremStationEnabled =
        prefs.getBool(QuakeMapView.tremStationEnabledPreferenceKey) ?? true;
    _displayShindo0 =
        prefs.getBool(QuakeMapView.displayShindo0PreferenceKey) ?? false;
    _kmaIntensityHoldFrames =
        prefs.getInt(QuakeMapView.kmaIntensityHoldPreferenceKey) ?? 1;
    _wolfxSeisJsEnabled =
        prefs.getBool(QuakeMapView.wolfxSeisJsEnabledPreferenceKey) ?? true;
    _kmaPewsEnabled =
        prefs.getBool(QuakeMapView.kmaPewsEnabledPreferenceKey) ?? true;
    final savedKmaSource = prefs.getString(
      QuakeMapView.kmaDataSourcePreferenceKey,
    );
    _kmaSource = switch (savedKmaSource) {
      'pews_local' => 'pews_local',
      'whews' => 'whews',
      'jian' => 'jian',
      _ => 'pews',
    };
    if (savedKmaSource == 'fan') {
      unawaited(
        prefs.setString(QuakeMapView.kmaDataSourcePreferenceKey, _kmaSource),
      );
    }
    _pAlertEnabled =
        AppEdition.hasPAlertStations &&
        (prefs.getBool(QuakeMapView.pAlertEnabledPreferenceKey) ?? true);
    _niedMonitorEnabled =
        prefs.getBool(QuakeMapView.niedMonitorEnabledPreferenceKey) ?? true;
    _niedLpgmEnabled =
        prefs.getBool(QuakeMapView.niedLpgmEnabledPreferenceKey) ?? true;
    _snetEnabled = prefs.getBool(QuakeMapView.snetEnabledPreferenceKey) ?? true;
    _snetSource = switch (prefs.getString(
      QuakeMapView.snetDataSourcePreferenceKey,
    )) {
      'whews' => 'whews',
      'jian' => 'jian',
      _ => 'msil',
    };
    _fdsnSeedLinkEnabled =
        !kIsWeb &&
        (prefs.getBool(QuakeMapView.fdsnSeedLinkEnabledPreferenceKey) ?? false);
    SeedLinkStationStyle.shape.value = SeedLinkStationStyle.parseMode(
      prefs.getString(SeedLinkStationStyle.preferenceKey),
    );
    FdsnIntensity.scale.value = FdsnIntensity.parseScale(
      prefs.getString(FdsnIntensity.preferenceKey),
    );
    _whewsNiedEnabled =
        (prefs.getBool(QuakeMapView.whewsNiedEnabledPreferenceKey) ?? false);
    _whewsSnetEnabled =
        (prefs.getBool(QuakeMapView.whewsSnetEnabledPreferenceKey) ?? false);
    _whewsKmaEnabled =
        (prefs.getBool(QuakeMapView.whewsKmaEnabledPreferenceKey) ?? false);
    if (_kmaSource == 'whews' && !_whewsKmaEnabled) {
      _kmaSource = 'pews';
      unawaited(
        prefs.setString(QuakeMapView.kmaDataSourcePreferenceKey, _kmaSource),
      );
    }
    if (_snetSource == 'whews' && !_whewsSnetEnabled) {
      _snetSource = 'msil';
      unawaited(
        prefs.setString(QuakeMapView.snetDataSourcePreferenceKey, _snetSource),
      );
    }
    _syncStationHistoryCaptureSettings();
    QuakeMapView.tremStationEnabledNotifier.value = _tremStationEnabled;
    QuakeMapView.displayShindo0Notifier.value = _displayShindo0;
    QuakeMapView.kmaIntensityHoldNotifier.value = _kmaIntensityHoldFrames;
    _kmaService.setIntensityHoldFrames(_kmaIntensityHoldFrames);
    QuakeMapView.wolfxSeisJsEnabledNotifier.value = _wolfxSeisJsEnabled;
    QuakeMapView.kmaPewsEnabledNotifier.value = _kmaPewsEnabled;
    QuakeMapView.kmaSourceNotifier.value = _kmaSource;
    QuakeMapView.pAlertEnabledNotifier.value = _pAlertEnabled;
    QuakeMapView.niedMonitorEnabledNotifier.value = _niedMonitorEnabled;
    QuakeMapView.niedLpgmEnabledNotifier.value = _niedLpgmEnabled;
    QuakeMapView.snetEnabledNotifier.value = _snetEnabled;
    QuakeMapView.snetSourceNotifier.value = _snetSource;
    QuakeMapView.fdsnSeedLinkEnabledNotifier.value = _fdsnSeedLinkEnabled;
    QuakeMapView.whewsNiedEnabledNotifier.value = _whewsNiedEnabled;
    QuakeMapView.whewsSnetEnabledNotifier.value = _whewsSnetEnabled;
    QuakeMapView.whewsKmaEnabledNotifier.value = _whewsKmaEnabled;
    // 托管连接也需要源选择和检知监听，不能依赖可被取消的网络启动定时器。
    await _initNiedBindings();
    if (!mounted) return;
    _resumeMapDataServices();
  }

  Timer? _staggeredStartupTimerT1;
  Timer? _staggeredStartupTimerT2;

  void _cancelStaggeredStartupTimers() {
    _staggeredStartupTimerT1?.cancel();
    _staggeredStartupTimerT1 = null;
    _staggeredStartupTimerT2?.cancel();
    _staggeredStartupTimerT2 = null;
  }

  /// 地图窗口可见性变化回调
  void _onMapUiVisibilityChanged() {
    if (!mounted) return;
    final visible = BackgroundService().mapUiVisibility.value;
    if (Platform.isAndroid) _backgroundMapGraphics.setWindowVisible(visible);
    _checkNiedAuthorityEligibility();
    if (visible) {
      _resumeMapDataServices();
    } else {
      _pauseMapDataServices();
    }
  }

  void _recheckStationDisplayExpiry() {
    _awaitingSeisJsResumeSnapshot = _wolfxSeisJsEnabled;
    if (_recheckSeisJsResumeDisplay()) {
      _notifyLayer(_seisJsLayerRevision);
      _emitStationSummary(changed: const {'seisjs'});
    }
    _pAlertSourceDriver.recheckExpiry();
    if (_pAlertDetectionGrid.cells.isNotEmpty &&
        PAlertService.isFrameStale(
          _pAlertService.receivedTimeNotifier.value,
          DateTime.now(),
        )) {
      _onPAlertShakeExpired();
    }
  }

  /// Revalidate the held map snapshot without changing any history or input.
  bool _recheckSeisJsResumeDisplay() {
    final stations = _seisjsStations;
    final previous = _resumedSeisJsStations ?? stations;
    if (stations.isEmpty) {
      _resumedSeisJsStations = null;
      return previous.isNotEmpty;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final maxAgeMs = liveDisplayLifetime(LiveDisplayLifetime.seisJsStation)
        .inMilliseconds;
    final fresh = <SeisJsStation>[];
    for (final station in stations) {
      final stamp = station.lastUpdate?.millisecondsSinceEpoch;
      if (stamp == null || nowMs - stamp < maxAgeMs) fresh.add(station);
    }
    _resumedSeisJsStations = fresh.length == stations.length ? null : fresh;
    return !listEquals(previous, fresh);
  }

  void _onMapGraphicsRetentionChanged(bool retained) {
    if (!mounted) return;
    if (!retained) _basemapTileProvider.evictActiveDecodedTiles();
    setState(() {});
    // A hidden Flutter view does not get vsync frames. Finalize the layer
    // removal now so disposal does not wait until the app is visible again.
    final binding = WidgetsBinding.instance;
    if (!retained && !binding.framesEnabled) binding.scheduleWarmUpFrame();
  }

  /// 进入后台时暂停地图/测站等高功耗数据源
  void _pauseMapDataServices() {
    if (_nativeNiedPipeline) _niedPipeline.stop();
    if (_nativeFdsnPipeline) _fdsnPipeline.stop();
    _cancelStaggeredStartupTimers();
    if (_backgroundPaused) return;
    _backgroundPaused = true;
    _overlayServiceSync.invalidateAll();
    _kmaService.disconnect();
    _seisjsService.disconnect();
    _pAlertService.stop();
    _lmoniService.stop();
    _yahooService.stop();
    NiedMonitorService().stop();
    NiedBackgroundWorker.instance.stop();
    _lpgmService.stop();
    _snetService.stopMonitoring();
    _cwaService.stop();
    _fdsnMotionService.disconnect();
    _volcanoMapService.stop();
    _fanRadarService.stop();
    _precipitationService.stop();
    _jmaRadarService.stop();
    _jmaSatelliteCloudService.stop();
    _nsmcSatelliteCloudService.stop();
    _fanSatelliteCloudService.stop();
    _whewsNiedService.stop();
    _whewsSnetService.stop();
    _whewsKmaService.stop();
    _jianNiedService.stop();
    _jianSnetService.stop();
    _jianKmaService.stop();
  }

  /// 回到前台或启动时根据当前设置阶梯化恢复地图/测站数据源（Staggered Loading，彻底消除启动峰值）
  void _resumeMapDataServices() {
    if (!_backgroundPaused) return;
    if (Platform.isAndroid && !BackgroundService().mapUiVisibility.value) {
      return;
    }
    _backgroundPaused = false;
    if (!mounted) return;
    _cancelStaggeredStartupTimers();

    // 【T0 首屏：0ms】立即接入核心活跃地震测站（NIED, S-net, KMA, CWA），无卡顿
    _syncNiedMonitorService();
    _syncSnetService();
    _syncKmaPewsService();
    _syncTremStationService();

    // 【T1 核心测站网络接入：700ms】在首屏完全稳定就绪后，接入 NIED 图像切片解析与次级测站
    _staggeredStartupTimerT1 = Timer(const Duration(milliseconds: 700), () {
      if (!mounted || _backgroundPaused) return;
      _syncLpgmMonitorService();
      _syncPAlertService();
      _syncWolfxSeisJsService();
    });

    // 【T2 重型气象与辅助环境数据：1800ms】平滑接入雷达、云图、火山与天气切片
    _staggeredStartupTimerT2 = Timer(const Duration(milliseconds: 1800), () {
      if (!mounted || _backgroundPaused) return;
      _syncVolcanoMapServiceWithOverlay();
      _syncFanRadarServiceWithOverlay();
      _syncPrecipitationServiceWithOverlay();
      _syncJmaRadarServiceWithOverlay();
      _syncJmaSatelliteCloudServiceWithOverlay();
      _syncNsmcSatelliteCloudServiceWithOverlay();
      _syncFanSatelliteCloudServiceWithOverlay();
      _syncFdsnServicesWithOverlay();
    });
  }

  void _onTremStationEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.tremStationEnabledNotifier.value;
    if (_tremStationEnabled == enabled) return;
    _tremStationEnabled = enabled;
    _syncTremStationService();
  }

  void _onDisplayShindo0Changed() {
    if (!mounted) return;
    final enabled = QuakeMapView.displayShindo0Notifier.value;
    if (_displayShindo0 == enabled) return;
    _displayShindo0 = enabled;
    _notifyLayer(_niedLayerRevision);
    _notifyLayer(_kmaLayerRevision);
    _notifyLayer(_cwaLayerRevision);
    _notifyLayer(_pAlertLayerRevision);
  }

  void _onKmaIntensityHoldChanged() {
    final frames = QuakeMapView.kmaIntensityHoldNotifier.value.clamp(1, 60);
    if (_kmaIntensityHoldFrames == frames) return;
    _kmaIntensityHoldFrames = frames;
    _kmaService.setIntensityHoldFrames(frames);
  }

  void _onWolfxSeisJsEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.wolfxSeisJsEnabledNotifier.value;
    if (_wolfxSeisJsEnabled == enabled) return;
    _wolfxSeisJsEnabled = enabled;
    _syncWolfxSeisJsService();
  }

  void _onKmaPewsEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.kmaPewsEnabledNotifier.value;
    if (_kmaPewsEnabled == enabled) return;
    _kmaPewsEnabled = enabled;
    _syncKmaPewsService();
  }

  void _onKmaSourceChanged() {
    if (!mounted) return;
    var source = QuakeMapView.kmaSourceNotifier.value;
    if (source == 'whews' && !_whewsKmaEnabled) {
      source = 'pews';
      QuakeMapView.kmaSourceNotifier.value = source;
    }
    if (_kmaSource == source) return;
    _kmaSource = source;
    _kmaService.disconnect();
    _whewsKmaService.stop();
    _jianKmaService.stop();
    if (source != 'whews' && source != 'jian') {
      _kmaService.setConnectionSource(source);
    }
    _kmaService.setExternalInputEnabled(_usesArrayKma);
    _clearKmaDisplayState();
    _syncKmaPewsService();
  }

  void _onPAlertEnabledChanged() {
    if (!mounted) return;
    final enabled =
        AppEdition.hasPAlertStations &&
        QuakeMapView.pAlertEnabledNotifier.value;
    if (_pAlertEnabled == enabled) return;
    _pAlertEnabled = enabled;
    _syncPAlertService();
  }

  void _onNiedMonitorEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.niedMonitorEnabledNotifier.value;
    if (_niedMonitorEnabled == enabled) return;
    _niedMonitorEnabled = enabled;
    _syncNiedMonitorService();
  }

  void _onNiedLpgmEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.niedLpgmEnabledNotifier.value;
    if (_niedLpgmEnabled == enabled) return;
    _niedLpgmEnabled = enabled;
    _syncLpgmMonitorService();
  }

  void _onSnetEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.snetEnabledNotifier.value;
    if (_snetEnabled == enabled) return;
    _snetEnabled = enabled;
    _syncSnetService();
  }

  void _onSnetSourceChanged() {
    if (!mounted) return;
    var source = QuakeMapView.snetSourceNotifier.value;
    if (source == 'whews' && !_whewsSnetEnabled) {
      source = 'msil';
      QuakeMapView.snetSourceNotifier.value = source;
    }
    if (_snetSource == source) return;
    _snetSource = source;
    _obsAutomationInputs.clearStationNetwork('snet');
    _snetService.stopMonitoring();
    _whewsSnetService.stop();
    _jianSnetService.stop();
    _whewsSnetStations = [];
    _lastSnetLayerSignature = '';
    _syncSnetService();
    _notifyLayer(_snetLayerRevision);
    _emitStationSummary();
  }

  void _onFdsnSeedLinkEnabledChanged() {
    if (!mounted) return;
    final enabled = QuakeMapView.fdsnSeedLinkEnabledNotifier.value;
    if (_fdsnSeedLinkEnabled == enabled) return;
    _fdsnSeedLinkEnabled = enabled;
    _syncFdsnServicesWithOverlay();
  }

  void _onWhewsNiedEnabledChanged() {
    if (!mounted) return;
    _whewsNiedEnabled = QuakeMapView.whewsNiedEnabledNotifier.value;
    _syncNiedMonitorService();
  }

  void _onWhewsSnetEnabledChanged() {
    if (!mounted) return;
    _whewsSnetEnabled = QuakeMapView.whewsSnetEnabledNotifier.value;
    _syncSnetService();
  }

  void _onWhewsKmaEnabledChanged() {
    if (!mounted) return;
    _whewsKmaEnabled = QuakeMapView.whewsKmaEnabledNotifier.value;
    _syncKmaPewsService();
  }

  void _onWhewsNiedStateChanged() {
    if (_nativeNiedPipeline) return;
    if (!_usesWhewsNied) return;
    _updateWhewsStationStatus('NIED', _whewsNiedService.stateNotifier.value);
  }

  void _onWhewsSnetStateChanged() {
    if (!_usesWhewsSnet) return;
    _updateWhewsStationStatus('S-net', _whewsSnetService.stateNotifier.value);
  }

  void _onWhewsKmaStateChanged() {
    if (!_usesWhewsKma) return;
    _updateWhewsStationStatus('KMA', _whewsKmaService.stateNotifier.value);
  }

  void _onJianNiedStateChanged() {
    if (_nativeNiedPipeline) return;
    if (_niedSource == 'jian') {
      _updateWhewsStationStatus('NIED', _jianNiedService.stateNotifier.value);
    }
  }

  void _onJianSnetStateChanged() {
    if (_snetSource == 'jian') {
      _updateWhewsStationStatus('S-net', _jianSnetService.stateNotifier.value);
    }
  }

  void _onJianKmaStateChanged() {
    if (_kmaSource == 'jian') {
      _updateWhewsStationStatus('KMA', _jianKmaService.stateNotifier.value);
    }
  }

  void _updateWhewsStationStatus(String source, WhewsSocketState state) {
    final status = switch (state) {
      WhewsSocketState.connected => SourceStatus.connected,
      WhewsSocketState.connecting => SourceStatus.connecting,
      WhewsSocketState.disconnected => SourceStatus.disconnected,
      WhewsSocketState.unauthorized ||
      WhewsSocketState.error => SourceStatus.error,
    };
    _quakeProvider?.updateSourceStatus(source, status);
  }

  void _syncKmaPewsService() {
    StationHistoryCapture.instance.setEnabled('kma', _kmaPewsEnabled);
    if (!_kmaPewsEnabled) {
      _kmaService.disconnect();
      _whewsKmaService.stop();
      _jianKmaService.stop();
      _kmaService.resetRealtimeState();
      _clearKmaDisplayState();
      _quakeProvider?.updateSourceStatus('KMA', SourceStatus.disconnected);
      if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
        unawaited(BackgroundService().requestSourceReload());
      }
      return;
    }

    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _kmaService.disconnect();
      _whewsKmaService.stop();
      _jianKmaService.stop();
      _kmaService.setExternalInputEnabled(_usesArrayKma);
      unawaited(BackgroundService().requestSourceReload());
      return;
    }

    if (NativeStationRuntime.supported) {
      _whewsKmaService.stop();
      _jianKmaService.stop();
      _kmaService.startNativeSource(_kmaSource, '');
      return;
    }

    if (_usesWhewsKma) {
      _kmaService.disconnect();
      _kmaService.setExternalInputEnabled(true);
      _jianKmaService.stop();
      _whewsKmaService.start();
      return;
    }

    if (_kmaSource == 'jian') {
      _kmaService.disconnect();
      _kmaService.setExternalInputEnabled(true);
      _whewsKmaService.stop();
      _jianKmaService.start();
      return;
    }

    _whewsKmaService.stop();
    _jianKmaService.stop();
    _kmaService.setConnectionSource(_kmaSource);
    _kmaService.setExternalInputEnabled(false);
    _kmaService.connect();
  }

  void _clearKmaDisplayState() {
    _obsAutomationInputs.clearStationNetwork('kma');
    _kmaStations = const [];
    _kmaGridCellCenters.clear();
    _lastKmaLayerSignature = '';
    _lastKmaStationFocusSignature = null;
    _lastKmaStationFocusAt = null;
    _pendingKmaStationFocus = false;
    _notifyLayer(_kmaLayerRevision);
    _emitStationSummary();
  }

  void _syncWolfxSeisJsService() {
    StationHistoryCapture.instance.setEnabled('seisjs', _wolfxSeisJsEnabled);
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _seisjsService.disconnect();
      if (_wolfxSeisJsEnabled) {
        unawaited(BackgroundService().requestSourceReload());
      } else {
        _resumedSeisJsStations = null;
        _awaitingSeisJsResumeSnapshot = false;
        _obsAutomationInputs.clearStationNetwork('seisjs');
        _seisjsStations = const [];
        _notifyLayer(_seisJsLayerRevision);
        _emitStationSummary();
      }
      return;
    }
    if (_wolfxSeisJsEnabled) {
      _seisjsService.connect();
      return;
    }
    _seisjsService.disconnect();
    _resumedSeisJsStations = null;
    _awaitingSeisJsResumeSnapshot = false;
    _obsAutomationInputs.clearStationNetwork('seisjs');
    _seisjsStations = const [];
    _lastSeisJsLayerSignature = '';
    _notifyLayer(_seisJsLayerRevision);
    _quakeProvider?.updateSourceStatus('SeisJS', SourceStatus.disconnected);
    _emitStationSummary();
  }

  void _syncPAlertService() {
    StationHistoryCapture.instance.setEnabled(
      'palert',
      _pAlertEnabled && AppEdition.hasPAlertStations,
    );
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _pAlertService.stop();
      if (_pAlertEnabled && AppEdition.hasPAlertStations) {
        unawaited(BackgroundService().requestSourceReload());
      } else {
        _obsAutomationInputs.clearStationNetwork('palert');
        _pAlertStations = const [];
        _clearPAlertStationFocus();
        _notifyLayer(_pAlertLayerRevision);
        _emitStationSummary();
      }
      return;
    }
    if (_pAlertEnabled && AppEdition.hasPAlertStations) {
      _quakeProvider?.updateSourceStatus('P-Alert', SourceStatus.connecting);
      _pAlertService.start();
      return;
    }
    _pAlertService.stop();
    _obsAutomationInputs.clearStationNetwork('palert');
    _pAlertStations = const [];
    _lastPAlertLayerSignature = '';
    _clearPAlertStationFocus();
    _notifyLayer(_pAlertLayerRevision);
    _quakeProvider?.updateSourceStatus('P-Alert', SourceStatus.disconnected);
    _emitStationSummary();
  }

  void _syncNiedMonitorService() {
    if (_nativeNiedPipeline) {
      StationHistoryCapture.instance.setEnabled('nied', _niedMonitorEnabled);
      _lmoniService.stop();
      _yahooService.stop();
      NiedMonitorService().stop();
      _whewsNiedService.stop();
      _jianNiedService.stop();
      if (!_niedMonitorEnabled || _backgroundPaused) {
        _niedPipeline.stop();
        _clearNiedMonitorState();
      } else {
        unawaited(
          _niedPipeline.start(
            source: _niedSource,
            replay: QuakeMapView.niedReplayNotifier.value,
            sensitivity: QuakeMapView.shakeSensitivityNotifier.value,
            estimate: _showNiedEstimatedEpicenter,
          ),
        );
      }
      return;
    }
    _niedArrayObservations.resetClock();
    StationHistoryCapture.instance.setEnabled('nied', _niedMonitorEnabled);
    _whewsNiedFrameSerial++;
    if (!_niedMonitorEnabled) {
      NiedMonitorService().setPhysicalLayersEnabled(false);
      _lmoniService.stop();
      _yahooService.stop();
      NiedMonitorService().stop();
      _whewsNiedService.stop();
      _jianNiedService.stop();
      _lastWhewsNiedDataTime = null;
      _clearNiedMonitorState();
      if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
        unawaited(BackgroundService().requestSourceReload());
      }
      return;
    }

    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      NiedMonitorService().stop();
      _lmoniService.stop();
      _yahooService.stop();
      _whewsNiedService.stop();
      _jianNiedService.stop();
      _lastWhewsNiedDataTime = null;
      unawaited(BackgroundService().requestSourceReload());
      return;
    }

    if (_usesWhewsNied) {
      NiedMonitorService().setPhysicalLayersEnabled(false);
      _lmoniService.stop();
      _yahooService.stop();
      NiedMonitorService().stop();
      _lastWhewsNiedDataTime = null;
      _jianNiedService.stop();
      _whewsNiedService.start();
      return;
    }

    if (_niedSource == 'jian') {
      NiedMonitorService().setPhysicalLayersEnabled(false);
      _lmoniService.stop();
      _yahooService.stop();
      NiedMonitorService().stop();
      _whewsNiedService.stop();
      _lastWhewsNiedDataTime = null;
      _jianNiedService.start();
      return;
    }

    _whewsNiedService.stop();
    _jianNiedService.stop();
    _whewsNiedStations = [];
    _lastWhewsNiedDataTime = null;
    if (_usesYahooData) {
      NiedMonitorService().setPhysicalLayersEnabled(false);
      _lmoniService.stop();
      NiedMonitorService().stop();
      _yahooService.start();
    } else {
      _yahooService.stop();
      _lmoniService.start();
      NiedMonitorService().start();
    }
  }

  void _clearNiedMonitorState() {
    _niedStations = const [];
    _whewsNiedStations = [];
    _lastWhewsNiedDataTime = null;
    QuakeMapView.niedArrayFrameTimeNotifier.value = null;
    _niedGridCellCenters.clear();
    _lastNiedLayerSignature = '';
    _resetNiedDetectionState(detachStations: true);
    NiedBackgroundWorker.instance.stop();
    _notifyLayer(_niedLayerRevision);
    _quakeProvider?.updateSourceStatus('NIED', SourceStatus.disconnected);
    _emitStationSummary();
  }

  void _syncLpgmMonitorService() {
    StationHistoryCapture.instance.setEnabled('lpgm', _niedLpgmEnabled);
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _lpgmService.stop();
      _lpgmSnapshotSubscription?.cancel();
      _lpgmSnapshotSubscription = null;
      _latestLpgmSnapshot = null;
      _emitStationSummary();
      if (_niedLpgmEnabled) {
        unawaited(BackgroundService().requestSourceReload());
      }
      return;
    }
    if (_niedLpgmEnabled) {
      unawaited(_initLpgmMonitor());
      return;
    }
    _lpgmSnapshotSubscription?.cancel();
    _lpgmSnapshotSubscription = null;
    _lpgmService.stop();
    _latestLpgmSnapshot = null;
    _emitStationSummary();
  }

  void _syncSnetService() {
    StationHistoryCapture.instance.setEnabled('snet', _snetEnabled);
    if (!_snetEnabled) {
      _obsAutomationInputs.clearStationNetwork('snet');
      _snetService.stopMonitoring();
      _whewsSnetService.stop();
      _jianSnetService.stop();
      _whewsSnetStations = [];
      _snetService.clearStations();
      _lastSnetLayerSignature = '';
      _notifyLayer(_snetLayerRevision);
      _quakeProvider?.updateSourceStatus('S-net', SourceStatus.disconnected);
      _emitStationSummary();
      if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
        unawaited(BackgroundService().requestSourceReload());
      }
      return;
    }

    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _snetService.stopMonitoring();
      _whewsSnetService.stop();
      _jianSnetService.stop();
      _whewsSnetStations = [];
      unawaited(BackgroundService().requestSourceReload());
      return;
    }

    if (_usesWhewsSnet) {
      _snetService.stopMonitoring();
      _jianSnetService.stop();
      _whewsSnetService.start();
      return;
    }

    if (_snetSource == 'jian') {
      _snetService.stopMonitoring();
      _whewsSnetService.stop();
      _jianSnetService.start();
      return;
    }

    _whewsSnetService.stop();
    _jianSnetService.stop();
    _whewsSnetStations = [];
    unawaited(_initSnet());
  }

  void _syncTremStationService() {
    if (!mounted) return;
    StationHistoryCapture.instance.setEnabled('cwa', _tremStationEnabled);
    final provider = context.read<QuakeProvider>();
    if (!_tremStationEnabled) {
      _cwaService.stop();
      _obsAutomationInputs.clearStationNetwork('trem');
      _cwaStations = const [];
      _lastCwaLayerSignature = '';
      _lastTremStationFocusSignature = null;
      _lastTremStationFocusAt = null;
      _pendingTremStationFocus = false;
      _notifyLayer(_cwaLayerRevision);
      _emitStationSummary();
      provider.updateSourceStatus('TREM', SourceStatus.disconnected);
      if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
        unawaited(BackgroundService().requestSourceReload());
      }
      return;
    }
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _cwaService.stop();
      unawaited(BackgroundService().requestSourceReload());
      return;
    }
    if (!_cwaService.isRunning) {
      _cwaService.start();
    }
  }

  void _refreshNiedLayerIfNeeded(List<NiedStation>? stations) {
    if (!mounted) return;
    final target = stations ?? _niedStations;
    final prepared = identical(target, _niedStations)
        ? _shakeDetection.preparedLayerSignature
        : null;
    final signature = prepared != null && prepared.isNotEmpty
        ? prepared
        : _niedLayerSignature(target);
    if (signature == _lastNiedLayerSignature) return;
    _lastNiedLayerSignature = signature;
    _notifyLayer(_niedLayerRevision);
  }

  void _acceptPreparedNiedFrame(NiedPipelineFrame frame) {
    UiPeakProfiler.begin('nied.preparedFrame');
    try {
      if (!mounted ||
          !_nativeNiedPipeline ||
          !_niedMonitorEnabled ||
          frame.source != _niedSource)
        return;
      _niedStations = frame.stations;
      _preparedNiedMotion = frame.motion;
      _latestDetectSnapshot = frame.detection;
      if (frame.source == 'jian' || frame.source == 'whews') {
        QuakeMapView.niedArrayFrameTimeNotifier.value = frame.dataTime;
      } else if (frame.source == 'yahoo') {
        _yahooService.dataFrameTime.value = frame.dataTime;
      } else {
        NiedMonitorService().dataFrameTime.value = frame.dataTime;
        if (QuakeMapView.niedReplayNotifier.value.enabled) {
          NiedMonitorService().replayFrameTime.value = frame.dataTime;
        }
      }
      final eventDetection = frame.eventDetection;
      if (eventDetection != null)
        _obsAutomationInputs.ingestEventDetection('nied', eventDetection);
      _obsAutomationInputs.ingestStationSnapshot(
        'nied',
        frame.automationSamples,
      );
      for (final signal in frame.signals) {
        if (signal == null) {
          _onNiedShakeExpired();
        } else {
          _onNiedShakeDetected(signal);
        }
      }
      _requestNiedStationFocus();
      if (_lastNiedLayerSignature != frame.layerSignature) {
        _lastNiedLayerSignature = frame.layerSignature;
        _notifyLayer(_niedLayerRevision);
      }
      _emitStationSummary(changed: const {'nied', 'detection'});
      _syncActivityTimers();
    } finally {
      UiPeakProfiler.end('nied.preparedFrame');
    }
  }

  void _acceptHostedYahooCatalogue(Object? rawStations) {
    if (!_niedMonitorEnabled ||
        _usesArrayNied ||
        !_useYahooSource ||
        _niedTypedView != null ||
        _yahooService.dataFrameTime.value != null) {
      return;
    }
    final trace = MapDragTrace.begin('RQ/stations.niedCatalogueOnly');
    try {
      final stations = ForegroundStationPayload.decodeNied(rawStations);
      if (stations.isEmpty) return;
      _niedStations = stations;
      // A catalogue can populate initial layers, but it is not a time
      // sample and cannot change detector, authority or history state.
      final signature = _niedLayerSignature(stations);
      if (signature != _lastNiedLayerSignature) {
        _lastNiedLayerSignature = signature;
        _notifyLayer(_niedLayerRevision);
      }
      _emitStationSummary(changed: const {'nied'});
    } finally {
      MapDragTrace.end(trace);
    }
  }

  void _acceptNiedStations(
    List<NiedStation>? stations, {
    bool hostedNativeInput = false,
    bool backgroundRecorded = false,
  }) {
    final trace = MapDragTrace.begin('RQ/stations.acceptNied');
    UiPeakProfiler.begin('nied.acceptStations');
    try {
      if (stations != null) {
        if (stations.isEmpty) {
          _niedStations = const [];
          _resetNiedDetectionState(detachStations: true);
        } else {
          _niedStations = stations;
          final detectionTrace = MapDragTrace.begin('RQ/stations.niedDetector');
          try {
            _shakeDetection.setStations(stations, background: true);
            _shakeDetection.processUpdate(background: true);
          } finally {
            MapDragTrace.end(detectionTrace);
          }
          _ingestNiedAutomationStations(stations);
          unawaited(
            _processNiedSourceEstimation(
              stations,
              hostedNativeInput: hostedNativeInput,
            ),
          );
          _requestNiedStationFocus();
        }
      }
      _refreshNiedLayerIfNeeded(stations);
      final recording = StationHistoryCapture.instance;
      if (backgroundRecorded) {
        _captureStationFrame('nied', backgroundRecorded: true);
      } else if (recording.recording && recording.isEnabled('nied')) {
        final captureTrace = MapDragTrace.begin('RQ/stations.capture.nied');
        try {
          _captureStationFrame('nied');
        } finally {
          MapDragTrace.end(captureTrace);
        }
      } else {
        _captureStationFrame('nied');
      }
      _emitStationSummary(changed: const {'nied'});
    } finally {
      UiPeakProfiler.end('nied.acceptStations');
      MapDragTrace.end(trace);
    }
  }

  void _ingestNiedAutomationStations(List<NiedStation> stations) {
    if (!_obsAutomationInputs.hasListeners) return;
    _obsAutomationInputs.ingestStationSnapshot(
      'nied',
      stations.where((station) => station.isActive).map((station) {
        final level = JpShindoScale.jmaIndexFromKanameishiLevel(
          station.kaLevel,
        );
        return ObsStationInputSample(
          stationId: station.code,
          stationName: station.name,
          active: true,
          intensityLevel: level,
          intensity: JpShindoScale.rawShindoFromKanameishiLevel(
            station.kaLevel,
          ),
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt:
              station.lastDataTime ?? station.lastUpdate ?? DateTime.now(),
          rising: station.detectState == 1,
          strong: station.detectState >= 6,
        );
      }),
    );
  }

  void _ingestKmaAutomationStations(List<KmaStation> stations) {
    if (!_obsAutomationInputs.hasListeners) return;
    _obsAutomationInputs.ingestStationSnapshot(
      'kma',
      stations.where((station) => station.isActive).map((station) {
        final intensityLevel = KmaMonitorService.shindoFromLevel(
          station.holdLevel,
        );
        return ObsStationInputSample(
          stationId: station.id.toString(),
          stationName: station.id.toString(),
          active: true,
          intensityLevel: intensityLevel,
          intensity: station.heldIntensity.toDouble(),
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt: station.lastUpdate ?? DateTime.now(),
          strong: intensityLevel >= 4,
        );
      }),
    );
  }

  void _ingestTremAutomationStations(List<CwaStation> stations) {
    if (!_obsAutomationInputs.hasListeners) return;
    _obsAutomationInputs.ingestStationSnapshot(
      'trem',
      stations.where((station) => station.hasAlert).map((station) {
        final rawLevel = CwaStationService.gridLevelFromInstShindo(
          station.currentIntensity,
        );
        final intensityLevel = JpShindoScale.jmaIndexFromKanameishiLevel(
          rawLevel,
        );
        return ObsStationInputSample(
          stationId: station.id,
          stationName: station.code.toString(),
          active: true,
          intensityLevel: intensityLevel,
          intensity: station.currentIntensity,
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt: station.lastUpdate ?? DateTime.now(),
          strong: intensityLevel >= 4,
        );
      }),
    );
  }

  void _ingestSnetAutomationStations(List<SnetStation> stations) {
    if (!_obsAutomationInputs.hasListeners) return;
    _obsAutomationInputs.ingestStationSnapshot(
      'snet',
      stations.where((station) => station.isActive).map((station) {
        final intensityLevel = JpShindoScale.jmaIndexFromKanameishiLevel(
          station.level,
        );
        return ObsStationInputSample(
          stationId: station.code,
          stationName: station.name,
          active: true,
          intensityLevel: intensityLevel,
          intensity: station.shindo,
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt: station.lastUpdate ?? DateTime.now(),
          strong: intensityLevel >= 4,
        );
      }),
    );
  }

  void _ingestPAlertAutomationStations(List<PAlertStation> stations) {
    if (!_obsAutomationInputs.hasListeners) return;
    _obsAutomationInputs.ingestStationSnapshot(
      'palert',
      stations.where((station) => station.hasRealtime).map((station) {
        final intensityLevel = station.displayCwaIntensityIndex ?? -1;
        return ObsStationInputSample(
          stationId: station.id,
          stationName: station.name,
          active: true,
          intensityLevel: intensityLevel,
          intensity: intensityLevel >= 0 ? intensityLevel.toDouble() : null,
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt: station.dataTime ?? DateTime.now(),
          strong: intensityLevel >= 4,
        );
      }),
    );
  }

  void _ingestSeisJsAutomationStations(List<SeisJsStation> stations) {
    if (!_obsAutomationInputs.hasListeners) return;
    _obsAutomationInputs.ingestStationSnapshot(
      'seisjs',
      stations.map((station) {
        final intensityLevel = station.shindo;
        return ObsStationInputSample(
          stationId: station.id,
          stationName: station.region,
          active: true,
          intensityLevel: intensityLevel,
          intensity: station.intensity,
          latitude: station.coordinate.latitude,
          longitude: station.coordinate.longitude,
          observedAt: station.lastUpdate ?? DateTime.now(),
          strong: intensityLevel >= 4,
        );
      }),
    );
  }

  void _notifyLayer(ValueNotifier<int> notifier) {
    notifier.value = notifier.value + 1;
    if (widget.weatherOnly &&
        [
          _fanRadarLayerRevision,
          _precipitationLayerRevision,
          _jmaRadarLayerRevision,
          _jmaSatelliteCloudLayerRevision,
          _nsmcSatelliteCloudLayerRevision,
          _fanSatelliteCloudLayerRevision,
        ].contains(notifier))
      _publishWeatherFrameTimes();
  }

  Map<String, DateTime?> _publishedWeatherFrameTimes = const {};
  void _publishWeatherFrameTimes() {
    if (!mounted || !widget.weatherOnly || widget.onWeatherFrameTimes == null)
      return;
    final times = <String, DateTime?>{
      'radarChinaLayer': _latestFanRadarFrame?.time,
      'precipitationChinaLayer': _latestPrecipitationFrame?.time,
      'jmaRadarLayer': _latestJmaRadarFrame?.time,
      'jmaSatelliteCloudLayer': _latestJmaSatelliteCloudFrame?.time,
      'nsmcSatelliteCloudLayer': _latestNsmcSatelliteCloudFrame?.time,
      'satelliteCloudLayer': _latestFanSatelliteCloudFrame?.time,
    };
    if (mapEquals(times, _publishedWeatherFrameTimes)) return;
    _publishedWeatherFrameTimes = Map.unmodifiable(times);
    widget.onWeatherFrameTimes!(_publishedWeatherFrameTimes);
  }

  @override
  void didUpdateWidget(covariant QuakeMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_syncProviderBindings()) {
      _syncActivityTimers();
      _syncAllOverlayServices();
    }
    if (oldWidget.weatherPlayback != widget.weatherPlayback) {
      oldWidget.weatherPlayback?.removeListener(_onWeatherPlaybackChanged);
      widget.weatherPlayback?.addListener(_onWeatherPlaybackChanged);
    }
    if (widget.weatherOnly && !oldWidget.weatherOnly) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _publishWeatherFrameTimes();
      });
    }
  }

  // Display override only. Live source frames and their timestamps stay intact.
  T? _weatherDisplayFrame<T>(String key, T? live) {
    final selected = widget.weatherPlayback?.value;
    return widget.weatherOnly && selected?.source == key
        ? selected!.data as T
        : live;
  }

  void _onWeatherPlaybackChanged() {
    final previous = _previousWeatherPlayback;
    _previousWeatherPlayback = widget.weatherPlayback?.value;
    _evictWeatherPlaybackCloud(previous);
    if (!mounted || !widget.weatherOnly) return;
    for (final key in {previous?.source, _previousWeatherPlayback?.source}) {
      final revision = switch (key) {
        'radarChinaLayer' => _fanRadarLayerRevision,
        'precipitationChinaLayer' => _precipitationLayerRevision,
        'jmaRadarLayer' => _jmaRadarLayerRevision,
        'jmaSatelliteCloudLayer' => _jmaSatelliteCloudLayerRevision,
        'nsmcSatelliteCloudLayer' => _nsmcSatelliteCloudLayerRevision,
        _ => null,
      };
      if (revision != null) revision.value++;
    }
  }

  WeatherPlaybackFrame? _previousWeatherPlayback;
  void _evictWeatherPlaybackCloud(WeatherPlaybackFrame? previous) {
    final data = previous?.data;
    if (data is NsmcSatelliteCloudFrame &&
        !identical(previous, _previousWeatherPlayback)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        PaintingBinding.instance.imageCache.evict(MemoryImage(data.imageBytes));
      });
    }
  }

  void _requestHostedWeatherSourceSync() {
    if (_mapStateProvider?.hasMobileWeatherLayerProfile == true) {
      BackgroundService().syncWeatherMapLayers();
    } else {
      unawaited(BackgroundService().requestSourceReload());
    }
  }

  SeismicActiveEvent? get _displayNiedSourceEvent => _stationReplayActive
      ? ReplaySourceEstimation.instance.nied
      : StationEventTracker.instance.currentNiedEvent.value;

  void _onReplaySourceChanged() {
    if (!mounted) return;
    _refreshNiedSourceEventFromTracker();
    _queueCameraPolicyRefresh();
  }

  void _onNiedSourceEventChanged() {
    _refreshNiedSourceEventFromTracker();
  }

  void _refreshNiedSourceEventFromTracker() {
    if (!mounted) return;
    if (!_showNiedEstimatedEpicenter) {
      _clearNiedSourceEstimationState();
      return;
    }
    final previousEventId = _latestNiedSourceEvent?.eventId;
    final previousEstimateSignature = _lastNiedSourceEstimateSignature;
    _latestNiedSourceEvent = _displayNiedSourceEvent;
    _sourceDisplay.value = _latestNiedSourceEvent;
    final changed = _syncNiedSourceEstimateState(
      previousEventId: previousEventId,
      previousEstimateSignature: previousEstimateSignature,
    );
    _syncActivityTimers();
    if (changed) {
      _queueCameraPolicyRefresh(
        force: previousEventId != _latestNiedSourceEvent?.eventId,
      );
      setState(() {});
    }
  }

  void _clearNiedSourceEstimationState() {
    _niedSourceEstimationDriver.reset();
    if (StationEventTracker.instance.currentNiedEvent.value != null ||
        StationEventTracker.instance.niedEventHistory.value.isNotEmpty) {
      StationEventTracker.instance.resetNied();
    }
    _clearNiedSourceDisplayState();
  }

  void _clearNiedSourceDisplayState() {
    final hadState =
        _latestNiedSourceEvent != null ||
        _niedDetectEpicenter != null ||
        _niedSourceWaveEventId != null ||
        _lastNiedSourceEstimateSignature != 'none';
    _latestNiedSourceEvent = null;
    _sourceDisplay.value = null;
    _niedDetectEpicenter = null;
    _niedSourceWaveEventId = null;
    _lastNiedSourceEstimateSignature = 'none';
    _clearNiedWaveElapsedAnchor();
    _lastEpicenterFocus = null;
    _lastEpicenterSourceEventId = null;
    _stopNiedWaveClock();
    if (hadState && mounted) {
      setState(() {});
      _queueCameraPolicyRefresh(force: true);
    }
  }

  void _syncHostedPhysicalLayers(bool enabled) {
    final generation = _niedExclusiveGeneration;
    final epoch = _niedBusEpoch;
    if (generation == null || epoch == null ||
        (_niedSource != 'kmoni' && _niedSource != 'lmoni')) return;
    BackgroundService().setNiedPhysicalLayers(epoch, generation, enabled);
  }

  Future<void> _processNiedSourceEstimation(
    List<NiedStation> stations, {
    required bool hostedNativeInput,
  }) async {
    if (!_showNiedEstimatedEpicenter) {
      NiedMonitorService().setPhysicalLayersEnabled(false);
      _clearNiedSourceEstimationState();
      return;
    }
    final generation = _niedExclusiveGeneration;
    final epoch = _niedBusEpoch;
    final source = _niedSource;
    NiedSourceEstimationResult? result;
    try {
      Future<NiedSourceEstimationResult?> submit() => hostedNativeInput
          ? _niedSourceEstimationDriver.processHostedStations(stations)
          : _niedSourceEstimationDriver.processStations(stations);
      result = await (MapDragTrace.enabled
          ? MapDragTrace.measure('RQ/stations.niedEstimateSubmit', submit)
          : submit());
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'NIED source estimation',
          context: ErrorDescription(
            'while processing a station frame off the UI isolate',
          ),
        ),
      );
      return;
    }
    if (!mounted || !_showNiedEstimatedEpicenter || result == null) return;
    final detection = result.detection;
    // The detector gates physical observations for inference only. Sidebar
    // peaks follow the live NIED station connection independently.
    if ((_niedSource == 'lmoni' || _niedSource == 'kmoni') &&
        _niedMonitorEnabled) {
      if (source == _niedSource && generation == _niedExclusiveGeneration &&
          epoch == _niedBusEpoch) {
        if (generation != null) {
          _syncHostedPhysicalLayers(detection.hasActiveEvent);
        } else {
          NiedMonitorService().setPhysicalLayersEnabled(detection.hasActiveEvent);
        }
      }
    }
    // Publishing notifies the existing map/card listeners once per result.
    result.publish();
  }

  bool _syncNiedSourceEstimateState({
    required String? previousEventId,
    required String previousEstimateSignature,
  }) {
    final event = _latestNiedSourceEvent;
    final estimate = event?.estimate;
    if (estimate == null) {
      final hadEstimateState =
          _niedDetectEpicenter != null || _niedSourceWaveEventId != null;
      _niedDetectEpicenter = null;
      _niedSourceWaveEventId = null;
      _lastNiedSourceEstimateSignature = 'none';
      _clearNiedWaveElapsedAnchor();
      _stopNiedWaveClock();
      return hadEstimateState || previousEstimateSignature != 'none';
    }

    final estimateSignature = _estimateSignature(estimate, event);
    final point = LatLng(estimate.latitude, estimate.longitude);
    if (!QuakeCalculator.isUsableMapCoordinate(
      point.latitude,
      point.longitude,
    )) {
      final hadEstimateState =
          _niedDetectEpicenter != null || _niedSourceWaveEventId != null;
      _niedDetectEpicenter = null;
      _niedSourceWaveEventId = null;
      _lastNiedSourceEstimateSignature = 'none';
      _clearNiedWaveElapsedAnchor();
      _stopNiedWaveClock();
      return hadEstimateState || previousEstimateSignature != 'none';
    }
    final eventId = event?.eventId;
    final firstEstimate = eventId != _niedSourceWaveEventId;
    if (firstEstimate) {
      _clearNiedWaveElapsedAnchor();
      _niedSourceWaveEventId = eventId;
      _startNiedWaveClock();
    }
    _niedWaveElapsedClock.sync(_niedPublishedSourceEstimates(event!));

    final needsDistanceUpdate =
        firstEstimate ||
        _niedDetectEpicenter == null ||
        _haversine(point, _niedDetectEpicenter!) > 10.0;
    if (needsDistanceUpdate) {
      _niedDetectEpicenter = point;
    }
    _lastNiedSourceEstimateSignature = estimateSignature;

    return firstEstimate ||
        needsDistanceUpdate ||
        previousEventId != eventId ||
        previousEstimateSignature != estimateSignature;
  }

  String _estimateSignature(
    SourceEstimate? estimate,
    SeismicActiveEvent? event,
  ) {
    if (estimate == null) return 'none';
    if (estimate.method == 'nied_gif_kotoho7_js_receiver_v1') {
      final error = _metadataDouble(estimate.diagnostics['best_source_error']);
      final frame = estimate.diagnostics['best_source_frame'];
      final pRadius = _metadataDouble(
        estimate.diagnostics['best_source_p_radius_km'],
      );
      final sRadius = _metadataDouble(
        estimate.diagnostics['best_source_s_radius_km'],
      );
      return '${estimate.latitude.toStringAsFixed(4)},'
          '${estimate.longitude.toStringAsFixed(4)},'
          '${(estimate.depthKm ?? -1).toStringAsFixed(1)},'
          '${error?.toStringAsFixed(3) ?? 'null'},'
          '${pRadius?.toStringAsFixed(1) ?? 'null'},'
          '${sRadius?.toStringAsFixed(1) ?? 'null'},'
          '$frame,'
          '${event?.updatedAt.millisecondsSinceEpoch ?? 0}';
    }
    final sourceSignature = event == null
        ? ''
        : _niedPublishedSourceEstimates(event)
              .map(
                (source) =>
                    '${source.diagnostics['selected_detection_id']}:'
                    '${source.latitude.toStringAsFixed(3)}:'
                    '${source.longitude.toStringAsFixed(3)}:'
                    '${(source.depthKm ?? -1).toStringAsFixed(0)}:'
                    '${source.diagnostics['srev_hyp_state']}:'
                    '${source.diagnostics['srev_hyp_report_num']}:'
                    '${source.diagnostics['srev_p_radius_km']}:'
                    '${source.diagnostics['srev_s_radius_km']}',
              )
              .join('|');
    return '${estimate.latitude.toStringAsFixed(4)},'
        '${estimate.longitude.toStringAsFixed(4)},'
        '${(estimate.depthKm ?? -1).toStringAsFixed(1)},'
        '${estimate.confidence.toStringAsFixed(2)},'
        '${estimate.method},'
        '$sourceSignature,'
        '${event?.updatedAt.millisecondsSinceEpoch ?? 0}';
  }

  List<SourceEstimate> _niedPublishedSourceEstimates(SeismicActiveEvent event) {
    final primary = event.estimate;
    final rawSources = event.metadata['nied_dart_hyp_sources'];
    if (rawSources is! Iterable) {
      return primary == null ? const [] : [primary];
    }
    final sources = <SourceEstimate>[];
    var includedPrimary = false;
    for (final rawSource in rawSources) {
      if (rawSource is! Map) continue;
      final selected = rawSource['selected'] == true;
      if (selected && primary != null) {
        sources.add(primary);
        includedPrimary = true;
        continue;
      }
      final latitude = _metadataDouble(rawSource['latitude']);
      final longitude = _metadataDouble(rawSource['longitude']);
      final confidence = _metadataDouble(rawSource['confidence']);
      if (latitude == null || longitude == null || confidence == null) {
        continue;
      }
      final rawDiagnostics = rawSource['diagnostics'];
      final diagnostics = <String, Object?>{
        if (rawDiagnostics is Map)
          for (final entry in rawDiagnostics.entries)
            entry.key.toString(): entry.value,
        'nied_dart_hyp_selected': selected,
      };
      sources.add(
        SourceEstimate(
          latitude: latitude,
          longitude: longitude,
          depthKm: _metadataDouble(rawSource['depth_km']),
          magnitude: _metadataDouble(rawSource['magnitude']),
          originTime: DateTime.tryParse(
            rawSource['origin_time']?.toString() ?? '',
          ),
          confidence: confidence,
          method: rawSource['method']?.toString() ?? 'nied_dart_hyp_v1',
          supportingStationCount:
              (rawSource['supporting_station_count'] as num?)?.toInt() ?? 0,
          diagnostics: diagnostics,
        ),
      );
    }
    if (!includedPrimary && primary != null) sources.insert(0, primary);
    return List<SourceEstimate>.unmodifiable(sources);
  }

  String _niedLayerSignature(List<NiedStation> stations) {
    final buffer = StringBuffer();
    buffer.write(stations.length);
    buffer.write('|');
    buffer.write(_niedDetectionLayerSignature());
    for (final station in stations) {
      buffer
        ..write('|')
        ..write(station.id)
        ..write(':')
        ..write(station.level)
        ..write(':')
        ..write(station.detectState);
      if (station.isRealtimeObservationMissing) buffer.write(':missing');
    }
    return buffer.toString();
  }

  String _niedDetectionLayerSignature() {
    final snapshot = _latestDetectSnapshot;
    final cells = snapshot.gridCells.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final buffer = StringBuffer()
      ..write(snapshot.stage.name)
      ..write(':')
      ..write(snapshot.weakCount)
      ..write(':')
      ..write(snapshot.detectedCount)
      ..write(':')
      ..write(snapshot.strongCount)
      ..write(':')
      ..write(snapshot.maxShindo);
    for (final cell in cells) {
      buffer
        ..write(':')
        ..write(cell.key)
        ..write('=')
        ..write(cell.value.level);
    }
    return buffer.toString();
  }

  String _kmaLayerSignature(List<KmaStation> stations) {
    final buffer = StringBuffer()..write(stations.length);
    for (final station in stations) {
      buffer
        ..write('|')
        ..write(station.id)
        ..write(':')
        ..write(station.intensity)
        ..write(':')
        ..write(station.activityLevel)
        ..write(':')
        ..write(station.holdLevel)
        ..write(':')
        ..write(station.ascend)
        ..write(':')
        ..write(station.isActive ? 1 : 0);
    }
    return buffer.toString();
  }

  String _cwaLayerSignature(List<CwaStation> stations) {
    final buffer = StringBuffer()..write(stations.length);
    for (final station in stations) {
      final level =
          station.preparedGridLevel ??
          CwaStationService.gridLevelFromInstShindo(station.currentIntensity);
      buffer
        ..write('|')
        ..write(station.id)
        ..write(':')
        ..write(level)
        ..write(':')
        ..write(station.hasAlert ? 1 : 0)
        ..write(':')
        ..write(station.work ? 1 : 0);
    }
    return buffer.toString();
  }

  String _pAlertLayerSignature(List<PAlertStation> stations) {
    final buffer = StringBuffer()..write(stations.length);
    final nowUtc = DateTime.now().toUtc();
    for (final station in stations) {
      final level = station.gridLevel;
      final recent =
          level >= 0 &&
          (station.preparedMapRecent ??
              (station.receivedAt != null &&
                  nowUtc.difference(station.receivedAt!.toUtc()) <=
                      const Duration(seconds: 12)));
      buffer
        ..write('|')
        ..write(station.id)
        ..write(':')
        ..write(level)
        ..write(':')
        ..write(recent ? 1 : 0);
    }
    return buffer.toString();
  }

  String _seisJsLayerSignature(List<SeisJsStation> stations) {
    final buffer = StringBuffer()..write(stations.length);
    for (final station in stations) {
      final active =
          station.preparedMapActive ??
          (station.intensity.isFinite && station.intensity >= 0);
      final level = active
          ? (station.preparedMapLevel ??
                seisJsMapIntensityLevel(station.intensity))
          : -1;
      buffer
        ..write('|')
        ..write(station.id)
        ..write(':')
        ..write(active ? 1 : 0)
        ..write(':')
        ..write(level);
    }
    return buffer.toString();
  }

  String _snetLayerSignature(List<SnetStation> stations) {
    final buffer = StringBuffer()..write(stations.length);
    for (final station in stations) {
      final active = station.isActive && station.level >= 0;
      buffer
        ..write('|')
        ..write(station.code)
        ..write(':')
        ..write(active ? station.level : -1)
        ..write(':')
        ..write(active ? 1 : 0);
    }
    return buffer.toString();
  }

  int _unifiedMapUiSignature(QuakeProvider provider) {
    final unifiedEvents = provider.unifiedEvents;
    final mapEvents = provider.unifiedMapEvents;
    return Object.hash(
      provider.unifiedMapRevision,
      identityHashCode(provider.cencIrData),
      identityHashCode(provider.shakeMapFrame),
      identityHashCode(provider.dyfiMapFrame),
      identityHashCode(provider.selectedInformationMapEvent),
      Object.hashAll(unifiedEvents.map((event) => event.hashCode)),
      Object.hashAll(mapEvents.map(_quakeMessageVisualSignature)),
    );
  }

  int _quakeMessageVisualSignature(QuakeMessage event) {
    return Object.hash(
      event.source,
      event.eventId,
      event.reportNumber,
      event.magnitude,
      event.depth,
      event.latitude,
      event.longitude,
      event.originTime,
      event.maxIntensity,
      event.isWarn,
      event.isCanceled,
    );
  }

  bool _hasEewSource(QuakeProvider provider, String source) {
    return _hideGridOnEew &&
        provider.unifiedEvents.any(
          (event) => event.source == source && event.isEew,
        );
  }

  Widget _buildWeatherStationLayer() {
    return Selector<MapStateProvider, (bool, String)>(
      selector: (context, mapState) {
        final showTemperatureStations =
            widget.weatherOnly &&
            widget.weatherMapVisible &&
            mapState.isOverlayEnabled(globalTemperatureLayerKey) &&
            mapState.mobileWeatherTemperatureStations;
        return (
          showTemperatureStations ||
              mapState.isOverlayEnabled('weatherStationLayer'),
          showTemperatureStations ? 'temperature' : mapState.weatherStationMode,
        );
      },
      builder: (context, tuple, child) {
        final (enabled, modeKey) = tuple;
        if (!enabled) return const SizedBox.shrink();
        if (CmaLocalWeatherService.stationDirectoryNotifier.value.isEmpty) {
          unawaited(CmaLocalWeatherService.ensureStationDirectoryLoaded());
        }
        return ValueListenableBuilder<List<CmaStationSummary>>(
          valueListenable: CmaLocalWeatherService.stationDirectoryNotifier,
          builder: (context, stations, child) {
            if (stations.isEmpty) return const SizedBox.shrink();
            return WeatherStationMapLayer(
              stations: stations,
              mode: WeatherStationDisplayMode.fromKey(modeKey),
            );
          },
        );
      },
    );
  }

  Widget _buildWeatherAlertMapLayer() {
    return Selector<MapStateProvider, bool>(
      selector: (context, mapState) =>
          mapState.isOverlayEnabled('weatherAlertLayer'),
      builder: (context, enabled, child) {
        if (!enabled) {
          // 图层关闭时清除选中状态
          ChinaWeatherAlertMapService().stop();
          if (_selectedWeatherAlert.value != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _selectedWeatherAlert.value = null;
            });
          }
          return const SizedBox.shrink();
        }
        if (!ChinaWeatherAlertMapService().isRunning) {
          ChinaWeatherAlertMapService().start();
        }
        return ValueListenableBuilder<List<WeatherAlertMapItem>>(
          valueListenable: ChinaWeatherAlertMapService.alertItemsNotifier,
          builder: (context, alerts, child) {
            if (alerts.isEmpty) return const SizedBox.shrink();
            return ValueListenableBuilder<WeatherAlertMapItem?>(
              valueListenable: _selectedWeatherAlert,
              builder: (context, selectedAlert, _) {
                return WeatherAlertMapLayer(
                  key: _weatherAlertLayerKey,
                  alerts: alerts,
                  selectedAlert: selectedAlert,
                  onDismiss: () {
                    _weatherAlertPickRevision++;
                    _popupClosedAt = DateTime.now();
                    _selectedWeatherAlert.value = null;
                  },
                );
              },
            );
          },
        );
      },
    );
  }

  bool _isJmaP2pInformationForNiedDots(UnifiedQuakeData event) =>
      !event.isEew &&
      !event.isJmaLpgm &&
      !event.isVolcanoEvent &&
      (event.source == 'jmaEqlist' || event.source == 'p2pJmaEqlist');

  bool _hasPaintedJmaInformationForNiedDots(QuakeProvider provider) {
    final manual = provider.selectedInformationMapEvent;
    if (manual != null && InformationEventFillLayer.supports(manual)) {
      return _isJmaP2pInformationForNiedDots(manual) &&
          identical(_paintedManualInformation, manual) &&
          _manualInformationHasPaintedRegions;
    }
    final events = provider.unifiedEvents;
    final hasEew = events.any((event) => event.isEew);
    final focus = _activePreferredInfoFocusSignature();
    return events.any(
      (event) =>
          _isJmaP2pInformationForNiedDots(event) &&
          _shouldDrawIntensityForEvent(event, hasEew, focus) &&
          _informationFillPoints(event).isNotEmpty,
    );
  }

  Widget _buildNiedStationLayer() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _niedLayerRevision,
        _preferredInfoFillRevision,
      ]),
      builder: (context, child) {
        return Selector<
          QuakeProvider,
          ({bool hideGrid, bool informationFocusDotsOnly})
        >(
          selector: (context, provider) => (
            hideGrid: _hasEewSource(provider, 'jmaEew'),
            informationFocusDotsOnly: _hasPaintedJmaInformationForNiedDots(
              provider,
            ),
          ),
          builder: (context, state, child) {
            if (!_niedLayerVisible) return const SizedBox.shrink();
            final prepared = _niedOverlayDisplay;
            final gridCells = _stationReplayActive
                ? _replayStations.niedDetection.gridCells
                : _latestDetectSnapshot.gridCells;
            _niedRenderedView = prepared;
            _niedRenderedGrid = gridCells;
            return NiedIntensityLayer(
              stations: prepared == null ? _displayNied : null,
              preparedDisplay: prepared,
              hideGrid: state.hideGrid,
              blinkListenable: _blinkNotifier,
              displayShindo0: _displayShindo0,
              informationFocusDotsOnly: state.informationFocusDotsOnly,
              detectionGridCells: gridCells,
              onGridCellsChanged: (centers) {
                _niedGridCellCenters
                  ..clear()
                  ..addAll(centers);
                _queueCameraPolicyRefresh();
                if (_pendingNiedStationFocus) {
                  _pendingNiedStationFocus = false;
                  _requestNiedStationFocus(force: true);
                } else {
                  _requestNiedStationFocus();
                }
              },
            );
          },
        );
      },
    );
  }

  Widget _buildKmaStationLayer() {
    return ValueListenableBuilder<int>(
      valueListenable: _kmaLayerRevision,
      builder: (context, revision, child) {
        return Selector<QuakeProvider, bool>(
          selector: (context, provider) => _hasEewSource(provider, 'kmaEew'),
          builder: (context, hideGrid, child) {
            if (!_kmaVisible || _displayKma.isEmpty) {
              return const SizedBox.shrink();
            }
            return KmaIntensityLayer(
              stations: _displayKma,
              preparedGrids: !_stationReplayActive && _kmaService.nativeActive
                  ? _kmaService.nativeGrids
                  : null,
              hideGrid: hideGrid,
              blinkListenable: _blinkNotifier,
              displayShindo0: _displayShindo0,
              onGridCellsChanged: (centers) {
                _kmaGridCellCenters
                  ..clear()
                  ..addAll(centers);
                _queueCameraPolicyRefresh();
                if (_pendingKmaStationFocus) {
                  _pendingKmaStationFocus = false;
                  _requestKmaStationFocus(force: true);
                } else {
                  _requestKmaStationFocus();
                }
              },
            );
          },
        );
      },
    );
  }

  Widget _buildCwaStationLayer() {
    return ValueListenableBuilder<int>(
      valueListenable: _cwaLayerRevision,
      builder: (context, revision, child) {
        return Selector<QuakeProvider, bool>(
          selector: (context, provider) => _hasEewSource(provider, 'cwaEew'),
          builder: (context, hideGrid, child) {
            if (!_cwaVisible || _displayCwa.isEmpty) {
              return const SizedBox.shrink();
            }
            return CwaStationLayer(
              stations: _displayCwa,
              preparedGrids: !_stationReplayActive && _cwaService.nativeActive
                  ? _cwaService.nativeGrids
                  : null,
              hideGrid: hideGrid,
              blinkListenable: _blinkNotifier,
              displayShindo0: _displayShindo0,
              onGridCellsChanged: (_) {
                _queueCameraPolicyRefresh();
                if (_pendingTremStationFocus) {
                  _pendingTremStationFocus = false;
                  _requestTremStationFocus(force: true);
                } else {
                  _requestTremStationFocus();
                }
              },
            );
          },
        );
      },
    );
  }

  Widget _buildPAlertStationLayer() {
    return ValueListenableBuilder<int>(
      valueListenable: _pAlertLayerRevision,
      builder: (context, revision, child) {
        if (!_pAlertEnabled || _displayPalert.isEmpty) {
          return const SizedBox.shrink();
        }
        return Selector<QuakeProvider, bool>(
          selector: (context, provider) => _hasEewSource(provider, 'cwaEew'),
          builder: (context, hideGrid, child) => PAlertStationLayer(
            stations: _displayPalert,
            preparedGrids: !_stationReplayActive && _pAlertService.nativeActive
                ? _pAlertService.nativeGrids
                : null,
            observationTime: _stationReplayActive
                ? _quakeProvider!.historyReplay.position
                : null,
            displayShindo0: _displayShindo0,
            detectionGridCells: _stationReplayActive
                ? _replayStations.palertGrid
                : _pAlertDetectionGrid.cells,
            hideGrid: hideGrid,
            blinkListenable: _blinkNotifier,
          ),
        );
      },
    );
  }

  /// Phone views (plan step 6): hide a layer the current view does not
  /// draw, keeping its state. Desktop (no scope) always shows it.
  Widget _seismicScopeGate(
    bool Function(SeismicMapScope scope) show,
    Widget child,
  ) {
    return ValueListenableBuilder<SeismicMapScope?>(
      valueListenable: seismicMapScope,
      child: child,
      builder: (context, scope, child) => Visibility(
        visible: scope == null || show(scope),
        maintainState: true,
        child: child!,
      ),
    );
  }

  Widget _buildUnifiedIntensityLayerStack() {
    return ValueListenableBuilder<SeismicMapScope?>(
      valueListenable: seismicMapScope,
      builder: (context, _, _) => _buildUnifiedIntensityLayerStackInner(),
    );
  }

  Widget _buildUnifiedIntensityLayerStackInner() {
    return ValueListenableBuilder<String?>(
      valueListenable: _preferredInfoFillRevision,
      builder: (context, _, child) => Selector<QuakeProvider, int>(
        selector: (context, provider) => _unifiedMapUiSignature(provider),
        builder: (context, signature, child) {
          final provider = context.read<QuakeProvider>();
          final layers = _buildUnifiedIntensityLayers(context, provider);
          if (layers.isEmpty) return const SizedBox.shrink();
          return Stack(children: layers);
        },
      ),
    );
  }

  Widget _buildManualCencEstimate(
    BuildContext context,
    CencIrData report,
    InformationEventFillLayer estimate,
  ) {
    if (CencIrLayer.hasContourFill(context, report)) {
      return const SizedBox.shrink();
    }
    final stations = report.instrumentIntensities;
    if (stations.isEmpty) return estimate;

    Widget estimateIfUnpainted(TopoJsonData? geography) {
      if (geography != null &&
          CencIrRegionIntensities.filledBounds(
            geography,
            stations,
          ).isNotEmpty) {
        return const SizedBox.shrink();
      }
      return estimate;
    }

    final geography = TopoJsonLoader.cnData;
    if (geography != null) return estimateIfUnpainted(geography);
    // Both polygon layers need this geometry. Decide before either can paint.
    return FutureBuilder<TopoJsonData?>(
      future: TopoJsonLoader.loadCnEew(),
      builder: (_, snapshot) => snapshot.connectionState == ConnectionState.done
          ? estimateIfUnpainted(snapshot.data)
          : const SizedBox.shrink(),
    );
  }

  static (List<UnifiedQuakeData>, List<QuakeMessage>) _scopedUnifiedEvents(
    SeismicMapScope? scope,
    List<UnifiedQuakeData> events,
    List<QuakeMessage> mapEvents,
  ) {
    if (scope == null) return (events, mapEvents);
    final count = math.min(events.length, mapEvents.length);
    final keptEvents = <UnifiedQuakeData>[];
    final keptMap = <QuakeMessage>[];
    for (var i = 0; i < count; i++) {
      if (!scope.includes(events[i])) continue;
      keptEvents.add(events[i]);
      keptMap.add(mapEvents[i]);
    }
    return (keptEvents, keptMap);
  }

  List<Widget> _buildUnifiedIntensityLayers(
    BuildContext context,
    QuakeProvider provider,
  ) {
    final scope = seismicMapScope.value;
    if (scope != null && scope.showsTsunami) return const [];
    final selected = scope == null
        ? provider.selectedInformationMapEvent
        : scope.showsInformation &&
              provider.selectedInformationMapEvent?.isEew == false
        ? provider.selectedInformationMapEvent
        : null;
    if (selected != null && InformationEventFillLayer.supports(selected)) {
      final information = InformationEventFillLayer(
        key: ValueKey(
          'manual_information_fill_${selected.source}_${selected.eventId}',
        ),
        event: provider.associatedJmaInformationFor(selected),
        showLongPeriodRegions: provider.showJmaLpgmRegionsFor(selected),
        onInformationGeometry: (regions) {
          if (!mounted ||
              !identical(provider.selectedInformationMapEvent, selected)) {
            return;
          }
          final painted = regions.isNotEmpty;
          if (identical(_paintedManualInformation, selected) &&
              _manualInformationHasPaintedRegions == painted) {
            return;
          }
          _paintedManualInformation = selected;
          _manualInformationHasPaintedRegions = painted;
          // Preserve the existing JMA-fill/NIED-dot visual binding only.
          // Manual geometry does not change the camera or live fill cache.
          _notifyLayer(_niedLayerRevision);
        },
      );
      // The main map already mounts the matched report in its CENC IR layer.
      final report = selected.source == 'cencEqlist'
          ? provider.cencIrData
          : null;
      return [
        if (report == null)
          information
        else
          _buildManualCencEstimate(context, report, information),
      ];
    }
    final allUnifiedEvents = provider.unifiedEvents;
    final infoKeys = allUnifiedEvents
        .where((e) => !e.isEew)
        .map(_informationFillKey)
        .toSet();
    _informationFillExtents.removeWhere((key, _) => !infoKeys.contains(key));
    if (allUnifiedEvents.isEmpty) return const [];

    // Phone views draw only their own events; desktop keeps every event.
    final (unifiedEvents, mapEvents) = _scopedUnifiedEvents(
      scope,
      allUnifiedEvents,
      provider.unifiedMapEvents,
    );
    if (unifiedEvents.isEmpty) return const [];
    final lpgmCandidates =
        unifiedEvents
            .map(provider.activeJmaLpgmFor)
            .whereType<JmaLpgmBulletin>()
            .where((bulletin) => bulletin.isActive(now: NtpService().now))
            .toList()
          ..sort((left, right) {
            final a = left;
            final b = right;
            final originCompare =
                (b.originTime ??
                        b.reportTime ??
                        DateTime.fromMillisecondsSinceEpoch(0))
                    .compareTo(
                      a.originTime ??
                          a.reportTime ??
                          DateTime.fromMillisecondsSinceEpoch(0),
                    );
            if (originCompare != 0) return originCompare;
            return b.stations.length.compareTo(a.stations.length);
          });
    final lpgm = lpgmCandidates.firstOrNull;
    final hasEew = unifiedEvents.any((e) => e.isEew);
    final activeInfoFocusSignature = _activePreferredInfoFocusSignature();
    final layers = <Widget>[];
    // Ordinary JMA information remains the owner of a linked VXSE62 preview.
    // Its normal regions resume when the native display window ends.
    final combinedJmaIntensity = _combinedJmaIntensityLayerData(
      unifiedEvents,
      mapEvents,
      hasEew,
      activeInfoFocusSignature,
    );
    if (combinedJmaIntensity != null) {
      final event = combinedJmaIntensity.event;
      layers.add(
        IntensityFillLayer(
          key: ValueKey('intensity_jma_combined_${combinedJmaIntensity.key}'),
          magnitude: event.magnitude,
          depth: event.depth,
          hypoLat: event.latitude,
          hypoLng: event.longitude,
          source: 'jp',
          mode: IntensityFillMode.jma,
          minIntensity: 1.0,
          opacity: 0.55,
          enabled: true,
          warnAreaJson: combinedJmaIntensity.warnAreaJson,
          showRegionValues: combinedJmaIntensity.informationEvents.any(
            showJmaInformationRegionValues,
          ),
          informationGeometryKey: Object.hashAll(
            combinedJmaIntensity.informationEvents.map(
              (e) => (_informationFillKey(e), _informationFillRevision(e)),
            ),
          ),
          onInformationGeometry: combinedJmaIntensity.informationEvents.isEmpty
              ? null
              : (regions) => _onInformationFillGeometry(
                  combinedJmaIntensity.informationEvents
                      .where((e) => !provider.showJmaLpgmRegionsFor(e))
                      .toList(growable: false),
                  regions,
                  namedRegions: true,
                  representativeKey: combinedJmaIntensity.warnAreaJson.isEmpty
                      ? combinedJmaIntensity.representativeKey
                      : null,
                ),
        ),
      );
    }

    final layerCount = math.min(unifiedEvents.length, mapEvents.length);
    final longPeriodRegions =
        <String, ({JmaLpgmBulletin bulletin, List<UnifiedQuakeData> events})>{};
    for (int i = 0; i < layerCount; i++) {
      final u = unifiedEvents[i];
      if (u.isVolcanoEvent) continue;
      if ((u.isJmaLpgm || provider.showJmaLpgmRegionsFor(u)) &&
          _shouldDrawIntensityForEvent(u, hasEew, activeInfoFocusSignature)) {
        final bulletin = provider.activeJmaLpgmFor(u);
        if (bulletin != null) {
          final group = longPeriodRegions.putIfAbsent(
            bulletin.eventId,
            () => (bulletin: bulletin, events: <UnifiedQuakeData>[]),
          );
          group.events.add(u);
        }
      }
      if (u.isJmaLpgm) continue;
      final qm = mapEvents[i];
      final layerKey = unifiedMapLayerKey(
        source: qm.source,
        eventId: u.eventId,
        isEew: u.isEew,
        index: i,
      );

      final source = qm.source;
      String regionSource;
      bool useJma;

      switch (source) {
        case QuakeSourceType.wolfx:
        case QuakeSourceType.jma_fan:
        case QuakeSourceType.p2p:
          regionSource = 'jp';
          useJma = true;
          break;
        case QuakeSourceType.kma_eew_fan:
        case QuakeSourceType.kma_eq:
          regionSource = 'kr';
          useJma = true;
          break;
        case QuakeSourceType.cwa_eew:
        case QuakeSourceType.cwa:
          regionSource = 'tw';
          useJma = false;
          break;
        case QuakeSourceType.cea:
        case QuakeSourceType.cea_pr:
        case QuakeSourceType.sc_eew:
        case QuakeSourceType.fj_eew:
        case QuakeSourceType.cq_eew:
        case QuakeSourceType.cenc:
          regionSource = 'cn';
          useJma = false;
          break;
        default:
          regionSource = '';
          useJma = false;
      }

      final drawIntensity =
          !_isJmaIntensityMapEvent(qm) &&
          _shouldDrawIntensityForEvent(u, hasEew, activeInfoFocusSignature);

      if (drawIntensity &&
          provider.shouldDrawUnifiedIntensityFill(u) &&
          regionSource.isNotEmpty &&
          qm.magnitude > 0) {
        layers.add(
          IntensityFillLayer(
            key: ValueKey('intensity_$layerKey'),
            magnitude: qm.magnitude,
            depth: qm.depth,
            hypoLat: qm.latitude,
            hypoLng: qm.longitude,
            source: regionSource,
            mode: regionSource == 'tw'
                ? u.isEew || !cwaObservedFillAvailable(u)
                      ? IntensityFillMode.cwa
                      : IntensityFillMode.cwaObserved
                : useJma
                ? IntensityFillMode.jma
                : IntensityFillMode.csis,
            cwaForecast: regionSource == 'tw' ? cwaForecastForEvent(u) : null,
            minIntensity: 1.0,
            opacity: 0.55,
            enabled: true,
            warnAreaJson: u.warnArea,
            informationGeometryKey: (
              _informationFillKey(u),
              _informationFillRevision(u),
            ),
            onInformationGeometry: u.isEew
                ? null
                : (regions) => _onInformationFillGeometry(
                    [u],
                    regions,
                    namedRegions: false,
                  ),
          ),
        );
      }
    }

    for (final group in longPeriodRegions.values) {
      layers.add(
        JmaLpgmRegionFillLayer(
          key: ValueKey('jma_lpgm_regions_${group.bulletin.eventId}'),
          bulletin: group.bulletin,
          informationGeometryKey: Object.hashAll(
            group.events.map(
              (e) => (_informationFillKey(e), _informationFillRevision(e)),
            ),
          ),
          onInformationGeometry: (regions) => _onInformationFillGeometry(
            group.events
                .where(
                  (e) =>
                      (e.isJmaLpgm || provider.showJmaLpgmRegionsFor(e)) &&
                      provider.activeJmaLpgmFor(e)?.signature ==
                          group.bulletin.signature,
                )
                .toList(growable: false),
            regions,
            namedRegions: false,
          ),
        ),
      );
    }

    if (lpgm != null) {
      layers.add(
        JmaLpgmStationLayer(
          key: ValueKey('jma_lpgm_stations_${lpgm.signature}'),
          bulletin: lpgm,
        ),
      );
    }
    return layers;
  }

  Widget _buildSeisJsStationLayer() {
    return ValueListenableBuilder<int>(
      valueListenable: _seisJsLayerRevision,
      builder: (context, revision, child) {
        if (!_seisjsVisible || _displaySeisjs.isEmpty) {
          return const SizedBox.shrink();
        }
        return SeisJsLayer(stations: _displaySeisjs);
      },
    );
  }

  Widget _buildSnetStationLayer() {
    return ValueListenableBuilder<int>(
      valueListenable: _snetLayerRevision,
      builder: (context, revision, child) {
        if (!_snetVisible) return const SizedBox.shrink();
        final stations = _displaySnet;
        return SnetLayer(stations: stations);
      },
    );
  }

  Widget _buildFdsnStationLayer() {
    return Selector<MapStateProvider, Set<String>>(
      selector: (context, mapState) =>
          FdsnSourceCatalog.enabledSources(mapState.isOverlayEnabled),
      builder: (context, sources, child) {
        if (sources.isEmpty) return const SizedBox.shrink();
        return ValueListenableBuilder<int>(
          valueListenable: _fdsnLayerRevision,
          builder: (context, revision, child) {
            final currentStations = _nativeFdsnPipeline
                ? _preparedFdsnStations
                : _fdsnStationStore.displayStations(sources);
            if (currentStations.isEmpty) return const SizedBox.shrink();
            return FdsnStationLayer(stations: currentStations);
          },
        );
      },
    );
  }

  void _tickBlinkFromClock() {
    if (!mounted) return;
    if (!_needsBlinkRepaint) {
      _syncBlinkTimer();
      return;
    }
    _blinkNotifier.value = EventAnimationClock.instance.blink2Fps.value.isEven;
  }

  void _syncActivityTimers() {
    if (!mounted) return;
    _syncBlinkTimer();
    _syncWaveAutoZoomTimer();
  }

  void _syncBlinkTimer() {
    final shouldRun = _needsBlinkRepaint;
    if (shouldRun) {
      if (_blinkClockLease == null) {
        EventAnimationClock.instance.blink2Fps.addListener(_tickBlinkFromClock);
        _blinkClockLease = EventAnimationClock.instance.acquire();
      }
      return;
    }
    if (_blinkClockLease != null) {
      EventAnimationClock.instance.blink2Fps.removeListener(
        _tickBlinkFromClock,
      );
      _blinkClockLease?.dispose();
      _blinkClockLease = null;
    }
    if (!_blinkOn) {
      _blinkNotifier.value = true;
    }
  }

  void _syncWaveAutoZoomTimer() {
    final shouldRun =
        (_mapStateProvider?.isSeismicViewportVisible ?? true) &&
        _hasActiveCameraPolicyWork &&
        (_mapStateProvider?.canAutoFollow ?? false);
    if (shouldRun) {
      if (_waveAutoZoomClockLease == null) {
        EventAnimationClock.instance.second1Fps.addListener(_syncWaveAutoZoom);
        _waveAutoZoomClockLease = EventAnimationClock.instance.acquire();
      }
      return;
    }
    if (_waveAutoZoomClockLease != null) {
      EventAnimationClock.instance.second1Fps.removeListener(_syncWaveAutoZoom);
      _waveAutoZoomClockLease?.dispose();
      _waveAutoZoomClockLease = null;
    }
  }

  void _startNiedWaveClock() {
    if (_niedWaveClockLease != null) return;
    EventAnimationClock.instance.blink2Fps.addListener(_tickNiedWave);
    _niedWaveClockLease = EventAnimationClock.instance.acquire();
  }

  void _stopNiedWaveClock() {
    if (_niedWaveClockLease == null) return;
    EventAnimationClock.instance.blink2Fps.removeListener(_tickNiedWave);
    _niedWaveClockLease?.dispose();
    _niedWaveClockLease = null;
  }

  void _tickNiedWave() {
    if (mounted) _waveTick.value++;
  }

  void _clearNiedWaveElapsedAnchor() {
    _niedWaveElapsedClock.clear();
  }

  void _onQuakeProviderChanged() {
    if (!mounted) return;
    var needCameraRefresh = false;
    final productKey = Object.hash(
      identityHashCode(_quakeProvider?.cencIrData),
      identityHashCode(_quakeProvider?.shakeMapFrame),
      identityHashCode(_quakeProvider?.dyfiMapFrame),
    );
    if (_lastHistoryProductCameraKey != productKey) {
      _lastHistoryProductCameraKey = productKey;
      needCameraRefresh = true;
    }
    if (_stationReplayActive != _lastStationReplayActive) {
      _onStationReplayChanged();
    }
    _syncActivityTimers();
    _syncVolcanoMapServiceWithOverlay();
    if (PAlertSourceState.events.value.isNotEmpty) {
      needCameraRefresh = true;
    }
    final provider = _quakeProvider;
    if (provider != null &&
        _lastCameraCarouselIndex != provider.currentUnifiedIndex) {
      _lastCameraCarouselIndex = provider.currentUnifiedIndex;
      needCameraRefresh = true;
    }
    if (needCameraRefresh) {
      _queueCameraPolicyRefresh();
    }
  }

  void _onTyphoonListenableChanged() {
    final typhoonRevision = _quakeProvider?.typhoonUpdateRevision ?? 0;
    if (typhoonRevision != _lastTyphoonUpdateRevision) {
      _lastTyphoonUpdateRevision = typhoonRevision;
      _refreshFanSatelliteCloudOnTyphoonUpdate();
    }
  }

  bool get _needsBlinkRepaint {
    final provider = _quakeProvider;
    if (provider?.unifiedEvents.any((e) => e.isEew) == true) return true;
    if (provider?.jmaTsunami?.isActive == true &&
        provider!.jmaTsunami!.isDisplayableAt(DateTime.now())) {
      return true;
    }
    if (provider?.nmefcTsunami?.isActive == true &&
        provider!.nmefcTsunami!.isDisplayableAt(DateTime.now()))
      return true;
    if (provider?.ptwcTsunami?.isActive == true) return true;
    if (provider?.ntwcTsunami?.isActive == true) return true;
    if (provider?.incoisTsunami?.isActive == true) return true;
    if (_latestDetectSnapshot.stage != ShakeDetectStage.idle) return true;
    if (_pAlertDetectionGrid.cells.isNotEmpty) return true;
    if (_kmaStations.any((s) => s.isActive)) return true;
    if (_cwaStations.any((s) => s.hasAlert)) {
      return true;
    }
    return false;
  }

  bool _syncProviderBindings() {
    final provider = context.read<QuakeProvider>();
    final mapState = context.read<MapStateProvider>();
    _quakeProvider = provider;
    _mapStateProvider = mapState;
    final quakeChanged = _providerBindings.bindQuakeProvider(provider);
    final mapStateChanged = _providerBindings.bindMapStateProvider(mapState);
    if (!quakeChanged && !mapStateChanged) return false;
    _overlayServiceSync.invalidateAll();
    return true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncProviderBindings();
    _syncActivityTimers();
    _syncAllOverlayServices();
  }

  void _syncAllOverlayServices() {
    _syncVolcanoMapServiceWithOverlay();
    _syncFdsnServicesWithOverlay();
    _syncTyphoonLayerServiceWithOverlay();
    _syncFanRadarServiceWithOverlay();
    _syncPrecipitationServiceWithOverlay();
    _syncJmaRadarServiceWithOverlay();
    _syncJmaSatelliteCloudServiceWithOverlay();
    _syncNsmcSatelliteCloudServiceWithOverlay();
    _syncFanSatelliteCloudServiceWithOverlay();
  }

  void _handleFdsnMotionSample(FdsnMotionSample sample) {
    if (!mounted) return;
    final config = FdsnSourceCatalog.find(sample.source);
    if (!_fdsnSeedLinkEnabled ||
        config == null ||
        _mapStateProvider?.isOverlayEnabled(config.overlayKey) != true) {
      return;
    }
    if (!sample.hasMeasurement && !sample.active) return;
    _fdsnMotionService.recordDataTime(sample.timestamp);
    final key = '${sample.source}:${sample.code}';
    final previous = _fdsnMotionCache.latestSample(key);
    if (previous != null && sample.timestamp.isBefore(previous.timestamp))
      return;
    if (!sample.hasMeasurement &&
        sample.activity == null &&
        previous?.hasMeasurement == true) {
      return;
    }
    // Keep calibrated observations separate: new ratio-only data must neither
    // erase an OBS trigger nor relabel old PGA/PGV as a new measurement.
    if (sample.hasMeasurement && _obsAutomationInputs.hasListeners) {
      _pendingFdsnMeasuredSamples[key] = sample;
    }
    if (!sample.hasMeasurement && previous?.hasMeasurement == true) {
      sample = FdsnMotionSample(
        source: sample.source,
        network: sample.network,
        station: sample.station,
        channel: sample.channel,
        timestamp: sample.timestamp,
        active: sample.active,
        activity: sample.activity,
        pga: previous!.pga,
        pgv: previous.pgv,
        intensity: previous.intensity,
        sensorType: previous.sensorType,
      );
    }
    _pendingFdsnMotionSamples[key] = sample;
    _fdsnMotionCache.recordSample(key, sample, DateTime.now());
    _fdsnMotionFlushTimer ??= Timer(
      const Duration(seconds: 1),
      _flushFdsnMotionSamples,
    );
  }

  void _acceptPreparedFdsnFrame(FdsnDisplayFrame frame) {
    if (!mounted || !_nativeFdsnPipeline || !_fdsnServicesActive) return;
    if (frame.stations case final stations?) {
      _preparedFdsnStations = stations;
      _notifyLayer(_fdsnLayerRevision);
    }
    _fdsnMotionService.linkedStationCountNotifier.value = frame.linked;
    _fdsnMotionService.targetStationLimitNotifier.value = frame.limit;
    _fdsnMotionService.dataTimeNotifier.value = frame.dataTime;
    _fdsnMotionService.acceptSourceStatuses(frame.statuses);
    if (_preparedFdsnConnected != frame.connected) {
      _preparedFdsnConnected = frame.connected;
      _fdsnMotionService.onStatusChanged?.call(frame.connected);
    }
    if (_obsAutomationInputs.hasListeners) {
      for (final sample in frame.automation) {
        _obsAutomationInputs.ingestStationSample('fdsn', sample);
      }
    }
  }

  void _flushFdsnMotionSamples() {
    _fdsnMotionFlushTimer = null;
    if (!mounted || _pendingFdsnMotionSamples.isEmpty) return;
    final samples = Map<String, FdsnMotionSample>.from(
      _pendingFdsnMotionSamples,
    );
    _pendingFdsnMotionSamples.clear();
    final flushNow = DateTime.now();
    _fdsnMotionCache.pruneExpired(flushNow);
    if (_obsAutomationInputs.hasListeners) {
      for (final sample in _pendingFdsnMeasuredSamples.values) {
        final intensityLevel = sample.intensity?.floor() ?? -1;
        _obsAutomationInputs.ingestStationSample(
          'fdsn',
          ObsStationInputSample(
            stationId: sample.code,
            stationName: sample.code,
            active: sample.active,
            intensityLevel: intensityLevel,
            intensity: sample.intensity,
            observedAt: sample.timestamp,
            strong: intensityLevel >= 5,
          ),
        );
      }
    }

    _pendingFdsnMeasuredSamples.clear();
    var changed = false;
    for (final entry in samples.entries) {
      final sample = entry.value;
      final station = _fdsnStationStore.find(sample.source, sample.code);
      if (station == null) continue;
      final now = _fdsnMotionCache.receivedAt(entry.key) ?? flushNow;
      final sameValues =
          station.pga == (sample.pga ?? station.pga) &&
          station.pgv == (sample.pgv ?? station.pgv) &&
          station.intensity == (sample.intensity ?? station.intensity) &&
          (!sample.hasMeasurement || station.sensorType == sample.sensorType) &&
          station.activity == (sample.activity ?? station.activity);
      final lastUiUpdate = _fdsnMotionCache.lastUiUpdateAt(entry.key);
      if (sameValues &&
          station.lastMotionUpdate != null &&
          lastUiUpdate != null &&
          now.difference(lastUiUpdate) < const Duration(seconds: 10)) {
        continue;
      }
      _fdsnMotionCache.markUiUpdated(entry.key, now);
      _fdsnStationStore.update(
        station.copyWith(
          pga: sample.pga,
          pgv: sample.pgv,
          intensity: sample.intensity,
          lastMotionUpdate: sample.timestamp,
          sensorType: sample.hasMeasurement ? sample.sensorType : null,
          activity: sample.activity,
        ),
      );
      changed = true;
    }
    if (changed) _notifyLayer(_fdsnLayerRevision);
  }

  List<FdsnStation> _applyLatestFdsnMotionToStations(
    List<FdsnStation> stations,
  ) {
    if (_fdsnMotionCache.isEmpty) return stations;
    var changed = false;
    final updated = stations
        .map((station) {
          final key = '${station.source}:${station.code}';
          final sample = _fdsnMotionCache.latestSample(key);
          if (sample == null) return station;
          changed = true;
          return station.copyWith(
            pga: sample.pga,
            pgv: sample.pgv,
            intensity: sample.intensity,
            lastMotionUpdate: sample.timestamp,
            sensorType: sample.hasMeasurement ? sample.sensorType : null,
            activity: sample.activity,
          );
        })
        .toList(growable: false);
    return changed ? updated : stations;
  }

  bool? _lastMobileWeatherViewport;
  void _onMapStateChanged() {
    _checkNiedAuthorityEligibility();
    final mapState = _mapStateProvider;
    if (mapState?.hasMobileWeatherLayerProfile == true &&
        _lastMobileWeatherViewport != mapState!.isMobileWeatherViewport) {
      _lastMobileWeatherViewport = mapState.isMobileWeatherViewport;
      BackgroundService().syncWeatherMapLayers();
    }
    final canAutoFollow = mapState?.canAutoFollow ?? false;
    final selectedHistoryCameraKey = _historyCameraKey(
      mapState?.selectedHistoryEvent,
      product: mapState?.selectedHistoryProduct,
    );
    _syncAllOverlayServices();
    _syncWaveAutoZoomTimer();
    if (_nativeNiedPipeline)
      _niedPipeline.setEstimateEnabled(_showNiedEstimatedEpicenter);
    if (_pAlertService.nativeActive) {
      _pAlertService.setInferenceEnabled(
        PAlertService.sourceEstimationAvailable &&
            _pAlertEnabled &&
            _showNiedEstimatedEpicenter,
      );
    }
    if (!_showNiedEstimatedEpicenter) {
      _syncHostedPhysicalLayers(false);
      _clearNiedSourceDisplayState();
      _clearPAlertSourceEstimation();
    }
    var needCameraRefresh = false;
    var forceCameraRefresh = false;
    if (!_lastCanAutoFollow && canAutoFollow) {
      _informationCameraGroups.leave();
      needCameraRefresh = true;
    }
    _lastCanAutoFollow = canAutoFollow;
    if (mapState != null &&
        !mapState.isGestureAutoFollowPaused &&
        _cameraPolicyForce) {
      needCameraRefresh = true;
      forceCameraRefresh = true;
    }
    if (_lastSelectedHistoryCameraKey != selectedHistoryCameraKey) {
      _lastSelectedHistoryCameraKey = selectedHistoryCameraKey;
      _historyProductCameraGate.select(_informationCameraOwnerKey);
      _quakeProvider?.selectHistoryMapProducts(
        mapState?.selectedHistoryEvent,
        product:
            mapState?.selectedHistoryProduct ?? HistoryMapProduct.earthquake,
      );
      needCameraRefresh = true;
    }
    if (!_initialCameraPolicyApplied && mapState?.mapController != null) {
      _initialCameraPolicyApplied = true;
      needCameraRefresh = true;
    }
    if (needCameraRefresh) {
      _queueCameraPolicyRefresh(force: forceCameraRefresh);
    }
  }

  void _handleMapEvent(MapEvent event) {
    final manual = _isManualCameraEvent(event);
    if (!manual) return;
    MapBackdropCacheHost.cameraMoved(context);
    context.read<MapStateProvider>().pauseAutoZoomForGesture();
  }

  bool _isManualCameraEvent(MapEvent event) {
    return switch (event.source) {
      MapEventSource.dragStart ||
      MapEventSource.onDrag ||
      MapEventSource.dragEnd ||
      MapEventSource.multiFingerGestureStart ||
      MapEventSource.onMultiFinger ||
      MapEventSource.multiFingerEnd ||
      MapEventSource.scrollWheel ||
      MapEventSource.doubleTap ||
      MapEventSource.doubleTapHold ||
      MapEventSource.keyboard => true,
      _ => false,
    };
  }

  void _onFdsnStationLimitChanged() {
    if (!_fdsnServicesActive) return;
    _fdsnMotionRestartTimer?.cancel();
    _fdsnMotionRestartTimer = Timer(
      const Duration(milliseconds: 350),
      _restartFdsnMotionService,
    );
  }

  void _syncFdsnServicesWithOverlay() {
    if (_nativeFdsnPipeline && _backgroundPaused) return;
    final mapState = _mapStateProvider;
    final enabledSources = _fdsnSeedLinkEnabled
        ? FdsnSourceCatalog.enabledSources(
            (key) => mapState?.isOverlayEnabled(key) == true,
          )
        : const <String>{};
    final sortedSources = enabledSources.toList()..sort();
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (
      _fdsnSeedLinkEnabled,
      hosted,
      sortedSources.join('|'),
      QuakeMapView.fdsnStationLimitNotifier.value,
    );
    _overlayServiceSync.syncIfChanged(MapOverlayServiceKey.fdsn, snapshot, () {
      if (!_fdsnSeedLinkEnabled) {
        _stopFdsnServices(clearStations: true);
        _lastForegroundFdsnConfig = '';
        return;
      }
      if (enabledSources.isNotEmpty) {
        if (hosted) {
          _stopFdsnServices(clearStations: false);
          final signature = sortedSources.join('|');
          if (_lastForegroundFdsnConfig != signature) {
            _lastForegroundFdsnConfig = signature;
            unawaited(BackgroundService().requestSourceReload());
          }
          return;
        }
        _lastForegroundFdsnConfig = '';
        _startFdsnServices(enabledSources);
      } else {
        _stopFdsnServices(clearStations: true);
        if (hosted) {
          _lastForegroundFdsnConfig = 'none';
          unawaited(BackgroundService().requestSourceReload());
        }
      }
    });
  }

  void _syncVolcanoMapServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final overlayEnabled =
        mapState != null && mapState.isOverlayEnabled('volcanoLayer');
    final hasVolcanoEvent =
        _quakeProvider?.unifiedEvents.any((event) => event.isVolcanoEvent) ==
        true;
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (
      _backgroundPaused,
      overlayEnabled,
      hasVolcanoEvent,
      hosted,
    );
    _overlayServiceSync.syncIfChanged(MapOverlayServiceKey.volcano, snapshot, () {
      if (_backgroundPaused) {
        _volcanoMapService.stop();
        return;
      }
      if (hosted) {
        if (overlayEnabled && !_foregroundHostedOverlayKeys.contains('volcano')) {
          _foregroundHostedOverlayKeys.add('volcano');
          unawaited(BackgroundService().requestSourceReload());
        } else if (!overlayEnabled) {
          _foregroundHostedOverlayKeys.remove('volcano');
        }
        // The host supplies overlay snapshots; hidden-layer event badges still
        // need standing warnings, without restarting all background sources.
        if (hasVolcanoEvent && !overlayEnabled) {
          _volcanoMapService.start();
        } else {
          _volcanoMapService.stop();
        }
        return;
      }
      if (overlayEnabled || hasVolcanoEvent) {
        _volcanoMapService.start();
      } else {
        _volcanoMapService.stop();
      }
    });
  }

  List<JmaVolcanoSite> _volcanoSitesForEvents(List<UnifiedQuakeData> events) {
    final officialByCode = <String, JmaVolcanoSite>{
      for (final site in _volcanoSites) site.code: site,
    };
    final latestByLocation = <String, UnifiedQuakeData>{};
    for (final event in events) {
      final volcano = event.volcanoEvent;
      if (volcano == null) continue;
      final code = volcano.volcanoCode.trim();
      final key = code.isEmpty ? 'event:${event.eventId}' : 'code:$code';
      final existing = latestByLocation[key];
      final eventTime = event.reportTime ?? event.arrivedAt;
      final existingTime = existing?.reportTime ?? existing?.arrivedAt;
      if (existing == null ||
          (eventTime != null &&
              (existingTime == null || eventTime.isAfter(existingTime)))) {
        latestByLocation[key] = event;
      }
    }

    final sites = <JmaVolcanoSite>[];
    for (final event in latestByLocation.values) {
      final volcano = event.volcanoEvent!;
      final official = officialByCode[volcano.volcanoCode.trim()];
      if (official != null) {
        var site = official;
        if (volcano.isProvisionalCommentary) {
          site = site.copyWith(hasProvisionalInfo: true);
        }
        site = site.copyWith(
          alertLevel: VolcanoIconAssets.levelForVolcanoEvent(
            volcano,
            officialSite: official,
          ),
        );
        sites.add(site);
        continue;
      }
      if (!volcano.hasMapLocation) continue;
      sites.add(
        JmaVolcanoSite(
          code: volcano.volcanoCode.trim().isEmpty
              ? event.eventId
              : volcano.volcanoCode.trim(),
          nameJp: volcano.volcanoName,
          nameEn: '',
          latitude: volcano.latitude!,
          longitude: volcano.longitude!,
          levelOperation: false,
          alertLevel: VolcanoIconAssets.levelForVolcanoEvent(volcano),
          hasWarning: false,
          hasRecentInfo: volcano.isCommentaryInfo,
          hasRecentEruption: false,
          hasProvisionalInfo: volcano.isProvisionalCommentary,
        ),
      );
    }
    return sites;
  }

  void _syncTyphoonLayerServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final provider = _quakeProvider;
    if (mapState == null || provider == null) return;
    final enabled = mapState.isOverlayEnabled('typhoonLayer');
    final snapshot = (enabled, identityHashCode(provider));
    _overlayServiceSync.syncIfChanged(MapOverlayServiceKey.typhoon, snapshot, () {
      provider.setTyphoonLayerEnabled(enabled);
    });
  }

  void _syncFanRadarServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final shouldRun =
        mapState != null && mapState.isOverlayEnabled('radarChinaLayer');
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (shouldRun, hosted);
    _overlayServiceSync.syncIfChanged(MapOverlayServiceKey.fanRadar, snapshot, () {
      if (hosted) {
        _fanRadarService.stop(clear: false);
        if (shouldRun && !_foregroundHostedOverlayKeys.contains('fanRadar')) {
          _foregroundHostedOverlayKeys.add('fanRadar');
          _requestHostedWeatherSourceSync();
        } else if (!shouldRun) {
          _foregroundHostedOverlayKeys.remove('fanRadar');
          if (_latestFanRadarFrame != null) {
            _latestFanRadarFrame = null;
            _notifyLayer(_fanRadarLayerRevision);
          }
        }
        return;
      }
      if (shouldRun) {
        _fanRadarService.start(interval: FanRadarService.refreshInterval);
      } else {
        _fanRadarService.stop(clear: true);
      }
    });
  }

  void _syncPrecipitationServiceWithOverlay() {
    final shouldRun =
        _mapStateProvider?.isOverlayEnabled('precipitationChinaLayer') == true;
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (shouldRun, hosted);
    _overlayServiceSync.syncIfChanged(
      MapOverlayServiceKey.precipitation,
      snapshot,
      () {
        if (hosted) {
          _precipitationService.stop(clear: false);
          if (shouldRun &&
              !_foregroundHostedOverlayKeys.contains('cmaPrecipitation')) {
            _foregroundHostedOverlayKeys.add('cmaPrecipitation');
            _requestHostedWeatherSourceSync();
          } else if (!shouldRun) {
            _foregroundHostedOverlayKeys.remove('cmaPrecipitation');
            if (_latestPrecipitationFrame != null) {
              _latestPrecipitationFrame = null;
              _notifyLayer(_precipitationLayerRevision);
            }
          }
          return;
        }
        if (shouldRun) {
          _precipitationService.start(
            interval: FanRadarService.precipitationRefreshInterval,
          );
        } else {
          _precipitationService.stop(clear: true);
        }
      },
    );
  }

  void _syncJmaRadarServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final shouldRun =
        mapState != null && mapState.isOverlayEnabled('jmaRadarLayer');
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (shouldRun, hosted);
    _overlayServiceSync.syncIfChanged(MapOverlayServiceKey.jmaRadar, snapshot, () {
      if (hosted) {
        _jmaRadarService.stop(clear: false);
        if (shouldRun && !_foregroundHostedOverlayKeys.contains('jmaRadar')) {
          _foregroundHostedOverlayKeys.add('jmaRadar');
          _requestHostedWeatherSourceSync();
        } else if (!shouldRun) {
          _foregroundHostedOverlayKeys.remove('jmaRadar');
          if (_latestJmaRadarFrame != null) {
            _latestJmaRadarFrame = null;
            _notifyLayer(_jmaRadarLayerRevision);
          }
        }
        return;
      }
      if (shouldRun) {
        _jmaRadarService.start(interval: JmaRadarService.refreshInterval);
      } else {
        _jmaRadarService.stop(clear: true);
      }
    });
  }

  void _syncJmaSatelliteCloudServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final shouldRun =
        mapState != null && mapState.isOverlayEnabled('jmaSatelliteCloudLayer');
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (shouldRun, hosted);
    _overlayServiceSync.syncIfChanged(
      MapOverlayServiceKey.jmaSatelliteCloud,
      snapshot,
      () {
        if (hosted) {
          _jmaSatelliteCloudService.stop(clear: false);
          if (shouldRun &&
              !_foregroundHostedOverlayKeys.contains('jmaSatelliteCloud')) {
            _foregroundHostedOverlayKeys.add('jmaSatelliteCloud');
            BackgroundService().syncSatelliteCloudLayers();
          } else if (!shouldRun) {
            if (_foregroundHostedOverlayKeys.remove('jmaSatelliteCloud')) {
              BackgroundService().syncSatelliteCloudLayers();
            }
            if (_latestJmaSatelliteCloudFrame != null) {
              _latestJmaSatelliteCloudFrame = null;
              _notifyLayer(_jmaSatelliteCloudLayerRevision);
            }
          }
          return;
        }
        _foregroundHostedOverlayKeys.remove('jmaSatelliteCloud');
        if (shouldRun) {
          _jmaSatelliteCloudService.start(
            interval: JmaSatelliteCloudService.refreshInterval,
          );
        } else {
          _jmaSatelliteCloudService.stop(clear: true);
        }
      },
    );
  }

  void _syncNsmcSatelliteCloudServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final shouldRun =
        mapState != null &&
        mapState.isOverlayEnabled('nsmcSatelliteCloudLayer');
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (shouldRun, hosted);
    _overlayServiceSync.syncIfChanged(
      MapOverlayServiceKey.nsmcSatelliteCloud,
      snapshot,
      () {
        if (hosted) {
          _nsmcSatelliteCloudService.stop(clear: false);
          if (shouldRun &&
              !_foregroundHostedOverlayKeys.contains('nsmcSatelliteCloud')) {
            _foregroundHostedOverlayKeys.add('nsmcSatelliteCloud');
            BackgroundService().syncSatelliteCloudLayers();
          } else if (!shouldRun) {
            if (_foregroundHostedOverlayKeys.remove('nsmcSatelliteCloud')) {
              BackgroundService().syncSatelliteCloudLayers();
            }
            if (_latestNsmcSatelliteCloudFrame != null) {
              _latestNsmcSatelliteCloudFrame = null;
              _notifyLayer(_nsmcSatelliteCloudLayerRevision);
            }
          }
          return;
        }
        _foregroundHostedOverlayKeys.remove('nsmcSatelliteCloud');
        if (shouldRun) {
          _nsmcSatelliteCloudService.start(
            interval: NsmcSatelliteCloudService.refreshInterval,
          );
        } else {
          _nsmcSatelliteCloudService.stop(clear: true);
        }
      },
    );
  }

  void _syncFanSatelliteCloudServiceWithOverlay() {
    final mapState = _mapStateProvider;
    final shouldRun =
        mapState != null && mapState.isOverlayEnabled('satelliteCloudLayer');
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    final snapshot = (shouldRun, hosted);
    _overlayServiceSync.syncIfChanged(
      MapOverlayServiceKey.fanSatelliteCloud,
      snapshot,
      () {
        if (hosted) {
          _fanSatelliteCloudService.stop(clear: false);
          if (shouldRun &&
              !_foregroundHostedOverlayKeys.contains('fanSatellite')) {
            _foregroundHostedOverlayKeys.add('fanSatellite');
            _requestHostedWeatherSourceSync();
          } else if (!shouldRun) {
            _foregroundHostedOverlayKeys.remove('fanSatellite');
            if (_latestFanSatelliteCloudFrame != null) {
              _latestFanSatelliteCloudFrame = null;
              _notifyLayer(_fanSatelliteCloudLayerRevision);
            }
          }
          return;
        }
        if (shouldRun) {
          _fanSatelliteCloudService.start(
            interval: const Duration(minutes: 30),
          );
        } else {
          _fanSatelliteCloudService.stop(clear: true);
        }
      },
    );
  }

  void _refreshFanSatelliteCloudOnTyphoonUpdate() {
    final mapState = _mapStateProvider;
    if (mapState?.isOverlayEnabled('satelliteCloudLayer') != true) return;
    if (!_fanSatelliteCloudService.isRunning) {
      _fanSatelliteCloudService.start(interval: const Duration(minutes: 30));
      return;
    }
    unawaited(_fanSatelliteCloudService.fetchNow());
  }

  void _startFdsnServices(Set<String> enabledSources) {
    if (_nativeFdsnPipeline) {
      _fdsnServicesActive = true;
      if (!setEquals(_preparedFdsnSources, enabledSources)) {
        _preparedFdsnSources = Set.unmodifiable(enabledSources);
        _preparedFdsnStations = const [];
        _notifyLayer(_fdsnLayerRevision);
      }
      unawaited(
        _fdsnPipeline.connect(
          stationLimit: QuakeMapView.fdsnStationLimitNotifier.value,
          sources: enabledSources,
        ),
      );
      return;
    }
    if (_fdsnServicesActive) {
      _syncFdsnStationSources(enabledSources);
      _fdsnMotionService.connect(
        stationLimit: QuakeMapView.fdsnStationLimitNotifier.value,
        enabledSources: enabledSources,
      );
      return;
    }
    _fdsnServicesActive = true;
    _syncFdsnStationSources(enabledSources);
    _fdsnMotionService.connect(
      stationLimit: QuakeMapView.fdsnStationLimitNotifier.value,
      enabledSources: enabledSources,
    );
    _fdsnMotionSubscription = _fdsnMotionService.sampleStream.listen(
      _handleFdsnMotionSample,
    );
  }

  void _syncFdsnStationSources(Set<String> enabledSources) {
    for (final entry in FdsnStationService.sources.entries) {
      final source = entry.key;
      final service = entry.value;
      if (enabledSources.contains(source)) {
        if (!_fdsnStationSubscriptions.containsKey(source)) {
          _fdsnStationSubscriptions[source] = service.stationStream.listen((
            stations,
          ) {
            if (!mounted) return;
            final updated = _applyLatestFdsnMotionToStations(stations);
            _fdsnStationStore.setSource(source, updated);
            _notifyLayer(_fdsnLayerRevision);
          });
          unawaited(service.start());
        }
      } else {
        _fdsnStationSubscriptions.remove(source)?.cancel();
        service.stop();
        _fdsnMotionCache.removeSource(source);
        if (_fdsnStationStore.removeSource(source)) {
          _notifyLayer(_fdsnLayerRevision);
        }
      }
    }
  }

  void _restartFdsnMotionService() {
    _fdsnMotionRestartTimer = null;
    if (!_fdsnServicesActive || !_fdsnSeedLinkEnabled) return;
    final enabledSources = FdsnSourceCatalog.enabledSources(
      (key) => _mapStateProvider?.isOverlayEnabled(key) == true,
    );
    if (enabledSources.isEmpty) {
      _stopFdsnServices(clearStations: true);
      return;
    }
    if (_nativeFdsnPipeline) {
      unawaited(
        _fdsnPipeline.connect(
          stationLimit: QuakeMapView.fdsnStationLimitNotifier.value,
          sources: enabledSources,
        ),
      );
      return;
    }
    _fdsnMotionSubscription?.cancel();
    _fdsnMotionSubscription = null;
    _fdsnMotionFlushTimer?.cancel();
    _fdsnMotionFlushTimer = null;
    _pendingFdsnMotionSamples.clear();
    _fdsnMotionService.disconnect();
    _pendingFdsnMeasuredSamples.clear();
    _fdsnMotionService.connect(
      stationLimit: QuakeMapView.fdsnStationLimitNotifier.value,
      enabledSources: enabledSources,
    );
    _fdsnMotionSubscription = _fdsnMotionService.sampleStream.listen(
      _handleFdsnMotionSample,
    );
  }

  void _stopFdsnServices({bool clearStations = false}) {
    _fdsnServicesActive = false;
    if (_nativeFdsnPipeline) {
      _fdsnPipeline.stop();
      _preparedFdsnConnected = null;
      if (clearStations && _preparedFdsnStations.isNotEmpty) {
        _preparedFdsnStations = const [];
        if (mounted) _notifyLayer(_fdsnLayerRevision);
      }
      if (clearStations) _preparedFdsnSources = const {};
    }
    _obsAutomationInputs.clearStationNetwork('fdsn');
    for (final subscription in _fdsnStationSubscriptions.values) {
      subscription.cancel();
    }
    _fdsnStationSubscriptions.clear();
    _fdsnMotionSubscription?.cancel();
    _fdsnMotionSubscription = null;
    _fdsnMotionRestartTimer?.cancel();
    _fdsnMotionRestartTimer = null;
    _fdsnMotionFlushTimer?.cancel();
    _fdsnMotionFlushTimer = null;
    _pendingFdsnMotionSamples.clear();
    if (clearStations) {
      _fdsnMotionCache.clear();
    }
    _pendingFdsnMeasuredSamples.clear();
    _fdsnMotionService.disconnect(
      clearSourceStatuses:
          clearStations ||
          !BackgroundService().isAndroidConnectionHostedByForegroundService,
    );
    for (final service in FdsnStationService.sources.values) {
      service.stop();
    }

    if (clearStations && mounted && _fdsnStationStore.isNotEmpty) {
      _fdsnStationStore.clear();
      _notifyLayer(_fdsnLayerRevision);
    }
  }

  /// 缁戝畾鎵€鏈変簨浠惰繃鏈熷洖璋?



  /// 澶勭悊鏂伴璀︿簨浠?  ///
  /// 单预警：定位到震中，zoom=6.0
  /// Animated EEW views follow waves; information groups reuse their fitted view.
  void _syncWaveAutoZoom() {
    if (!mounted) return;
    if (!_hasActiveCameraPolicyWork) {
      _syncWaveAutoZoomTimer();
      return;
    }
    final mapState = _mapStateProvider;
    if (mapState == null) return;
    if (!mapState.canAutoFollow) {
      _syncWaveAutoZoomTimer();
      return;
    }
    _queueCameraPolicyRefresh();
  }

  bool get _hasActiveCameraPolicyWork {
    final provider = _quakeProvider;
    if (provider == null) return false;
    if (provider.unifiedEvents.isNotEmpty) return true;
    if (_stationDetectionFocus().points.isNotEmpty) return true;
    if (_preferredEventFocusTimer != null) return true;
    return _hasNiedSourceEstimate;
  }

  Future<void> _loadCameraDefaults() async {
    final prefs = await SharedPreferences.getInstance();
    final lat = prefs.getDouble('map_view_lat');
    final lng = prefs.getDouble('map_view_lng');
    final zoom = prefs.getDouble('map_default_zoom');
    if (lat != null && lng != null) {
      _preferredViewCenter = LatLng(lat, lng);
    }
    if (zoom != null && zoom >= 3.0 && zoom <= 12.0) {
      _preferredDefaultZoom = zoom;
    }
    if (mounted) {
      _queueCameraPolicyRefresh(force: false);
    }
  }

  void _onUserLocationChanged() {
    final pos = LocationService().currentPosition;
    if (pos != null) {
      _preferredViewCenter = LatLng(pos.latitude, pos.longitude);
    }
    if (mounted) {
      _queueCameraPolicyRefresh(force: true);
    }
  }

  List<QuakeMessage> _unifiedEewMapEvents(QuakeProvider provider) {
    final unifiedEvents = provider.unifiedEvents;
    final mapEvents = provider.unifiedMapEvents;
    final waveEvents = <QuakeMessage>[];
    for (int i = 0; i < unifiedEvents.length && i < mapEvents.length; i++) {
      if (unifiedEvents[i].isEew) {
        waveEvents.add(mapEvents[i]);
      }
    }
    return waveEvents;
  }

  /// 临时显示信息事件位置
  ///
  /// 褰撴湁棰勮鏃舵敹鍒颁俊鎭簨浠讹紝璺宠浆鍒颁俊鎭簨浠朵綅缃?绉掑悗鍥炲埌棰勮浣嶇疆
  bool _shouldSplitDistantUnifiedFocus(List<QuakeMessage> events) {
    if (events.length < 2) return false;
    var maxDistanceKm = 0.0;
    for (var i = 0; i < events.length; i++) {
      final a = events[i];
      if (!QuakeCalculator.isUsableMapCoordinate(a.latitude, a.longitude)) {
        continue;
      }
      for (var j = i + 1; j < events.length; j++) {
        final b = events[j];
        if (!QuakeCalculator.isUsableMapCoordinate(b.latitude, b.longitude)) {
          continue;
        }
        final distance = QuakeCalculator.haversineDistance(
          a.latitude,
          a.longitude,
          b.latitude,
          b.longitude,
        );
        if (distance > maxDistanceKm) {
          maxDistanceKm = distance;
        }
      }
    }
    return maxDistanceKm > _splitUnifiedFocusDistanceKm;
  }

  QuakeMessage? _currentEewFocusEvent(
    QuakeProvider provider,
    List<QuakeMessage> eewEvents,
  ) {
    if (eewEvents.isEmpty) return null;
    final index = provider.currentUnifiedIndex;
    final unifiedEvents = provider.unifiedEvents;
    final mapEvents = provider.unifiedMapEvents;
    if (index >= 0 &&
        index < unifiedEvents.length &&
        index < mapEvents.length &&
        unifiedEvents[index].isEew) {
      return mapEvents[index];
    }
    return eewEvents[index % eewEvents.length];
  }

  int _currentEewFocusIndex(QuakeProvider provider) {
    final events = provider.unifiedEvents;
    if (events.isEmpty) return -1;
    final requested = provider.currentUnifiedIndex;
    if (requested >= 0 &&
        requested < events.length &&
        events[requested].isEew) {
      return requested;
    }
    final eewIndices = <int>[
      for (var i = 0; i < events.length; i++)
        if (events[i].isEew) i,
    ];
    if (eewIndices.isEmpty) return -1;
    return eewIndices[requested % eewIndices.length];
  }

  QuakeMessage? _currentInfoFocusEvent(
    QuakeProvider provider,
    List<QuakeMessage> infoEvents,
  ) {
    if (infoEvents.isEmpty) return null;
    final index = provider.currentUnifiedIndex;
    final unifiedEvents = provider.unifiedEvents;
    final mapEvents = infoEvents;
    if (index >= 0 &&
        index < unifiedEvents.length &&
        index < mapEvents.length &&
        !unifiedEvents[index].isEew) {
      return mapEvents[index];
    }
    return infoEvents[index % infoEvents.length];
  }

  String _cameraEventTag(QuakeMessage event) {
    final id = event.eventId.isEmpty ? 'noid' : event.eventId;
    final report = event.reportNumber?.toString() ?? 'r0';
    return '${event.source.name}:$id:$report';
  }

  DesktopCameraCandidate? _selectDesktopCameraFocus(
    QuakeProvider provider,
    MapStateProvider mapState, {
    required bool isEew,
  }) {
    final events = provider.unifiedEvents;
    final mapEvents = provider.unifiedMapEvents;
    final candidates = <DesktopCameraCandidate>[];
    for (var i = 0; i < events.length && i < mapEvents.length; i++) {
      final event = events[i];
      if (event.isEew != isEew) continue;
      final mapEvent = mapEvents[i];
      final points = isEew
          ? const <LatLng>[]
          : _unifiedInfoFocusPoints(provider, event, mapEvent);
      final candidate = DesktopCameraCandidate.fromEvent(
        event,
        index: i,
        focusPoints: points,
      );
      if (candidate != null) candidates.add(candidate);
    }
    final padding = cencIrViewportPadding(context)!;
    return _desktopEventCameraFocus.select(
      candidates: candidates,
      requestedIndex: provider.currentUnifiedIndex,
      isVisible: (point) =>
          mapState.isPointInEventViewport(point, padding: padding),
    );
  }

  bool _applySharedInformationFocus(
    QuakeProvider provider,
    MapStateProvider mapState,
    bool force,
  ) {
    final selected = provider.currentUnifiedEvent;
    final camera = mapState.mapController?.camera;
    if (selected == null) _informationCameraGroups.clear();
    if (selected == null ||
        selected.isEew ||
        selected.isVolcanoEvent ||
        camera == null) {
      return false;
    }
    final events = provider.unifiedEvents;
    final mapEvents = provider.unifiedMapEvents;
    final shakeMap = provider.usgsShakeMap.automaticFrame;
    final dyfi = provider.usgsDyfi.automaticFrame;
    // Only geometry invalidates a shared extent. A carousel turn, new magnitude,
    // report number or time must not parse areas or fit the same map again.
    final geometry = <String>[
      for (final event in events)
        if (!event.isEew && !event.isVolcanoEvent)
          '${event.source}:${event.eventId}:${event.lat}:${event.lng}:'
              '${event.warnArea.hashCode}:'
              '${_informationFillCameraKey(event)}:'
              '${event.source == 'nowQuakeCencIr' ? identityHashCode(provider.realtimeCencIrData) : 0}:'
              '${event.source == 'usgsShakeMap' ? identityHashCode(shakeMap) : 0}:'
              '${event.source == 'usgsDyfi' ? identityHashCode(dyfi) : 0}',
    ]..sort();
    _informationCameraGroups.update(geometry.join('|'), () {
      final candidates = <DesktopCameraCandidate>[];
      for (var i = 0; i < events.length && i < mapEvents.length; i++) {
        final event = events[i];
        if (event.isEew || event.isVolcanoEvent) continue;
        final points =
            event.source == 'usgsShakeMap' &&
                shakeMap?.event.eventId == event.eventId
            ? shakeMapFocusPoints(shakeMap!)
            : event.source == 'usgsDyfi' && dyfi?.event.eventId == event.eventId
            ? dyfi!.focusPoints
            : _unifiedInfoFocusPoints(provider, event, mapEvents[i]);
        final candidate = DesktopCameraCandidate.fromEvent(
          event,
          index: i,
          focusPoints: points,
        );
        if (candidate != null) candidates.add(candidate);
      }
      return candidates;
    });
    final group = _informationCameraGroups.sharedGroup(
      '${selected.source}:${selected.eventId}',
    );
    if (group == null) return false;
    provider.setMobileCameraInfoFocus(selected);
    return _informationCameraGroups.focus(
      context: context,
      mapState: mapState,
      group: group,
      dyfi: dyfi,
      force: force,
    );
  }

  UnifiedQuakeData _desktopCameraCardEvent(
    QuakeProvider provider,
    MapStateProvider mapState,
    DesktopCameraCandidate owner,
  ) {
    final events = provider.unifiedEvents;
    final current = provider.currentUnifiedEvent;
    final ownerEvent = events[owner.index];
    final requested = current != null && current.isEew == ownerEvent.isEew
        ? DesktopCameraCandidate.fromEvent(
            current,
            index: provider.currentUnifiedIndex,
          )
        : null;
    final card = DesktopEventCameraFocus.cardInViewport(
      owner: owner,
      requested: requested,
      isVisible: (point) => mapState.isPointInEventViewport(
        point,
        padding: cencIrViewportPadding(context)!,
      ),
    );
    return events[card.index];
  }

  bool _applyDesktopInfoFocusPolicy(
    QuakeProvider provider,
    MapStateProvider mapState,
    bool force,
  ) {
    final target = _selectDesktopCameraFocus(provider, mapState, isEew: false);
    if (target == null) return false;
    final event = provider.unifiedEvents[target.index];
    provider.setMobileCameraInfoFocus(
      _desktopCameraCardEvent(provider, mapState, target),
    );
    if (_focusAutomaticInfoProduct(provider, mapState, event)) return true;
    final mapEvent = provider.unifiedMapEvents[target.index];
    final points = _unifiedInfoFocusPoints(provider, event, mapEvent);
    final padding = cencIrViewportPadding(context)!;
    final stationFit = event.source == 'nowQuakeCencIr' && points.length > 1;
    // JMA intensity regions need the same viewport fit as station/ash areas;
    // degree padding plus integer zoom buckets can frame all of East Asia.
    final areaFit = points.length > 1;
    final screenOffset = Offset(
      (padding.left - padding.right) / 2,
      (padding.top - padding.bottom) / 2,
    );
    if (points.isNotEmpty) {
      mapState.smartMoveToPoints(
        points,
        padding: 0.8,
        minZoom: 3,
        maxZoom: stationFit ? 12 : 8,
        viewportPadding: areaFit ? padding : null,
        focusAnchor: areaFit
            ? informationFocusAnchor(
                event,
                mapEvent,
                hasInformationFill: _informationFillPoints(event).isNotEmpty,
              )
            : null,
        screenOffset: areaFit ? Offset.zero : screenOffset,
        sourceTag:
            'policy-desktop-info-area-${target.key}-${_informationFillCameraKey(event)}',
        force: force,
        minInterval: const Duration(milliseconds: 1200),
      );
    } else {
      mapState.smartMoveToEvents(
        [mapEvent],
        padding: 1,
        minZoom: 3,
        screenOffset: screenOffset,
        sourceTag: 'policy-desktop-info-${target.key}',
        force: force,
        minInterval: const Duration(milliseconds: 1200),
      );
    }
    return true;
  }

  String _eewWaveCameraEventKey(QuakeMessage event) {
    final eventId = event.eventId.isEmpty
        ? '${event.latitude.toStringAsFixed(4)},${event.longitude.toStringAsFixed(4)}'
        : event.eventId;
    return '${event.source.name}:$eventId';
  }

  int _latestUnifiedInfoIndex(List<UnifiedQuakeData> events) {
    var bestIndex = -1;
    DateTime? bestTime;
    for (var i = 0; i < events.length; i++) {
      final event = events[i];
      if (event.isEew || event.isVolcanoEvent) continue;
      final time = event.arrivedAt ?? event.reportTime ?? event.originTime;
      if (bestIndex < 0 ||
          (time != null && (bestTime == null || time.isAfter(bestTime)))) {
        bestIndex = i;
        bestTime = time;
      }
    }
    return bestIndex;
  }

  String _unifiedInfoFocusSignature(
    UnifiedQuakeData event, {
    CencIrData? cencIrData,
  }) {
    final time =
        event.reportTime ?? event.originTime ?? event.arrivedAt ?? DateTime(0);
    return [
      'eew-info',
      event.source,
      event.eventId,
      event.titleText,
      event.reportNumText,
      event.reviewType,
      event.maxIntensity,
      event.warnArea.hashCode,
      if (event.source == 'nowQuakeCencIr') identityHashCode(cencIrData),
      time.millisecondsSinceEpoch,
    ].join(':');
  }

  void _onNiedShakeDetected(int shindo) {
    if (!mounted) return;
    SoundEffectService().playShindo(shindo, source: 'nied');
    if (shindo < 1) return;
    if (!_requestNiedStationFocus(force: true)) {
      _pendingNiedStationFocus = true;
    }
  }

  void _onNiedShakeExpired() {
    if (!mounted) return;
    _lastNiedStationFocusSignature = null;
    _lastNiedStationFocusAt = null;
    _pendingNiedStationFocus = false;
    _niedGridCellCenters.clear();
    _latestDetectSnapshot = ShakeDetectionService.idleSnapshot;
    _emitStationSummary();
    _queueCameraPolicyRefresh(force: true);
  }

  void _resetNiedDetectionState({
    bool detachStations = false,
    bool clearStationValues = true,
  }) {
    _releaseNiedAuthority(clearCatalogue: true, reason: 'RQ/niedAuthority.release.detectorReset');
    _niedArrayObservations.resetState();
    _obsAutomationInputs.clearStationNetwork('nied');
    _shakeDetection.reset(
      clearStationState: true,
      clearStationValues: clearStationValues,
      detachStations: detachStations,
      emitSnapshot: false,
    );
    _latestDetectSnapshot = ShakeDetectionService.idleSnapshot;
    _niedGridCellCenters.clear();
    _lastNiedStationFocusSignature = null;
    _lastNiedStationFocusAt = null;
    _pendingNiedStationFocus = false;
    _lastNiedLayerSignature = '';
    _clearNiedSourceEstimationState();
    _emitStationSummary();
    _syncActivityTimers();
    _notifyLayer(_niedLayerRevision);
  }

  void _onKmaShakeExpired() {
    if (!mounted) return;
    _lastKmaStationFocusSignature = null;
    _lastKmaStationFocusAt = null;
    _pendingKmaStationFocus = false;
    _onShakeExpired();
  }

  void _onTremShakeExpired() {
    if (!mounted) return;
    _lastTremStationFocusSignature = null;
    _lastTremStationFocusAt = null;
    _pendingTremStationFocus = false;
    _onShakeExpired();
  }

  void _onHideGridOnEewChanged() {
    _hideGridOnEew = UiRuntimeFlags.hideGridOnEewNotifier.value;
    if (mounted) {
      setState(() {});
      _queueCameraPolicyRefresh();
    }
  }

  List<SeismicActiveEvent> _visiblePAlertSources() {
    if (!PAlertService.sourceEstimationAvailable) return const [];
    if (!_showNiedEstimatedEpicenter || !_pAlertEnabled) return const [];
    final sources = _stationReplayActive
        ? ReplaySourceEstimation.instance.palert
        : PAlertSourceState.events.value;
    return sources
        .where(
          (event) =>
              event.estimate != null &&
              shouldShowPAlertSource(
                event.estimate!,
                _quakeProvider?.unifiedEvents ?? const [],
                hideOnMatchingEew: _hideGridOnEew,
                replay: _stationReplayActive,
              ),
        )
        .toList(growable: false);
  }

  void _clearPAlertSourceEstimation() {
    if (_pAlertService.nativeActive) {
      _pAlertService.setInferenceEnabled(
        PAlertService.sourceEstimationAvailable &&
            _pAlertEnabled &&
            _showNiedEstimatedEpicenter,
      );
      if (PAlertSourceState.events.value.isNotEmpty)
        PAlertSourceState.events.value = const [];
      return;
    }
    _pAlertSourceDriver.clear(
      releaseWorker:
          !PAlertService.sourceEstimationAvailable ||
          !_pAlertEnabled ||
          !_showNiedEstimatedEpicenter,
    );
  }

  Future<void> _processPAlertSourceEstimation(
    List<PAlertStation> stations,
    Set<String> confirmedIds,
  ) async {
    if (!PAlertService.sourceEstimationAvailable ||
        !mounted ||
        !_pAlertEnabled ||
        !_showNiedEstimatedEpicenter)
      return;
    await _pAlertSourceDriver.process(stations, confirmedIds);
  }

  void _onPAlertShakeExpired() {
    if (!mounted) return;
    _clearPAlertStationFocus();
    _onShakeExpired();
  }

  void _clearPAlertStationFocus() {
    _clearPAlertSourceEstimation();
    _pAlertDetectionGrid.clear();
    _lastPAlertStationFocusSignature = null;
    _lastPAlertStationFocusAt = null;
    _pendingPAlertStationFocus = false;
    _syncActivityTimers();
    _notifyLayer(_pAlertLayerRevision);
  }

  void _requestEventPointFocus(
    QuakeMessage event,
    String signature, {
    required Duration hold,
    required List<LatLng> focusPoints,
    required UnifiedQuakeData unifiedInfo,
  }) {
    _preferredEventFocus = event;
    _preferredUnifiedInfoFocus = unifiedInfo;
    _preferredEventFocusPoints = List.unmodifiable(focusPoints);
    _preferredEventFocusSignature = signature;
    _preferredEventFocusTimer?.cancel();
    _preferredEventFocusTimer = Timer(hold, () {
      if (!mounted) return;
      _clearPreferredEventFocus();
      _quakeProvider?.setMobileCameraInfoFocus(null);
      _queueCameraPolicyRefresh(force: true);
      setState(() {});
    });
    _queueCameraPolicyRefresh(force: true);
  }

  bool _isActiveCameraInformation(UnifiedQuakeData info) =>
      _quakeProvider?.unifiedEvents.any(
        (event) =>
            event.source == info.source &&
            event.eventId == info.eventId &&
            !event.isCanceled,
      ) ??
      false;

  void _syncInformationCameraDelivery(
    QuakeProvider provider,
    List<UnifiedQuakeData> events,
    int snapshotSignature,
  ) {
    if (_lastInformationCameraSignature == snapshotSignature) return;
    _lastInformationCameraSignature = snapshotSignature;
    final currentSignatures = <String>{};
    final changedInformation = <int>[];
    for (var i = 0; i < events.length; i++) {
      final event = events[i];
      if (event.isEew || event.isVolcanoEvent) continue;
      final signature = _unifiedInfoFocusSignature(
        event,
        cencIrData: provider.cencIrData,
      );
      currentSignatures.add(signature);
      if (!_publishedInformationSignatures.contains(signature)) {
        changedInformation.add(i);
      }
    }
    _publishedInformationSignatures = currentSignatures;

    final eewKeys = {
      for (final event in events)
        if (event.isEew && !event.isCanceled) provider.cameraEewEventKey(event),
    };
    final newEew = eewKeys.difference(_activeCameraEewKeys).isNotEmpty;
    _activeCameraEewKeys = eewKeys;
    final interrupted = newEew && _preferredEventFocus != null;
    if (newEew) {
      _clearPreferredEventFocus();
      _queueCameraPolicyRefresh(force: true);
    }

    final index = _latestUnifiedInfoIndex(events);
    if (index < 0) {
      _lastOrdinaryInformationSignature = null;
      return;
    }
    final latestInfo = events[index];
    final signature = _unifiedInfoFocusSignature(
      latestInfo,
      cencIrData: provider.cencIrData,
    );
    final newOrdinaryFocus = signature != _lastOrdinaryInformationSignature;
    _lastOrdinaryInformationSignature = signature;
    if (eewKeys.isNotEmpty) {
      // An already displayed bulletin may not immediately reclaim the
      // viewport when the same snapshot introduces a new EEW.
      if (interrupted) return;
      final focus = selectEewInformationFocus(events, changedInformation);
      if (focus == null) return;
      final mapEvents = provider.unifiedMapEvents;
      if (focus.index >= mapEvents.length) return;
      final info = events[focus.index];
      final mapEvent = mapEvents[focus.index];
      _requestEventPointFocus(
        mapEvent,
        _unifiedInfoFocusSignature(info, cencIrData: provider.cencIrData),
        hold: focus.hold,
        focusPoints: _unifiedInfoFocusPoints(provider, info, mapEvent),
        unifiedInfo: info,
      );
      return;
    }

    if (!newOrdinaryFocus) return;
    final mapEvents = provider.unifiedMapEvents;
    if (index < mapEvents.length &&
        _unifiedInfoFocusPoints(
          provider,
          latestInfo,
          mapEvents[index],
        ).isNotEmpty) {
      _queueCameraPolicyRefresh(force: true);
    }
  }

  void _clearPreferredEventFocus() {
    _preferredEventFocusTimer?.cancel();
    _preferredEventFocusTimer = null;
    _preferredEventFocus = null;
    _preferredUnifiedInfoFocus = null;
    _preferredEventFocusPoints = const [];
    _preferredEventFocusSignature = null;
  }

  String? _activePreferredInfoFocusSignature() => _preferredEventFocusSignature;

  bool _shouldDrawIntensityForEvent(
    UnifiedQuakeData event,
    bool hasEew,
    String? activeInfoFocusSignature,
  ) {
    if (!hasEew) return true;
    if (activeInfoFocusSignature != null) {
      return !event.isEew &&
          _unifiedInfoFocusSignature(
                event,
                cencIrData: _quakeProvider?.cencIrData,
              ) ==
              activeInfoFocusSignature;
    }
    return event.isEew;
  }

  bool _isJmaIntensityMapEvent(QuakeMessage event) {
    return event.source == QuakeSourceType.wolfx ||
        event.source == QuakeSourceType.jma_fan ||
        event.source == QuakeSourceType.p2p;
  }

  List<LatLng> _p2pJmaInfoFocusPoints(
    UnifiedQuakeData event,
    QuakeMessage mapEvent,
  ) {
    final isP2p =
        !event.isEew &&
        ((event.source == 'jmaEqlist' && event.origin == 2) ||
            event.source == 'p2pJmaEqlist');
    if (!isP2p) return const [];
    return jmaInfoFocusPoints(
      warnAreaJson: event.warnArea,
      epicenterLatitude: mapEvent.latitude,
      epicenterLongitude: mapEvent.longitude,
    );
  }

  List<LatLng> _cencIrInfoFocusPoints(
    QuakeProvider provider,
    UnifiedQuakeData event,
    QuakeMessage mapEvent,
  ) {
    if (event.isEew || event.source != 'nowQuakeCencIr') return const [];
    final data = provider.realtimeCencIrData;
    if (data == null) return const [];
    return cencIrFocusPoints(
      data: data,
      eventId: event.eventId,
      epicenterLatitude: mapEvent.latitude,
      epicenterLongitude: mapEvent.longitude,
    );
  }

  Future<void> _loadCencIrCameraGeography() async {
    final data = await TopoJsonLoader.loadCnEew();
    if (!mounted || data == null) return;
    _informationCameraGroups.clear();
    _queueCameraPolicyRefresh(force: true);
  }

  List<LatLng> _unifiedInfoFocusPoints(
    QuakeProvider provider,
    UnifiedQuakeData event,
    QuakeMessage mapEvent,
  ) {
    final volcano = event.volcanoEvent;
    if (volcano != null) return volcanoInfoFocusPoints(volcano);
    final cenc = _cencIrInfoFocusPoints(provider, event, mapEvent);
    if (cenc.isNotEmpty) return cenc;
    final jmaPoints = _p2pJmaInfoFocusPoints(event, mapEvent);
    final fill = _informationFillPoints(event);
    if (fill.isEmpty) return jmaPoints;
    return [
      if (QuakeCalculator.isUsableMapCoordinate(
        mapEvent.latitude,
        mapEvent.longitude,
      ))
        LatLng(mapEvent.latitude, mapEvent.longitude),
      ...jmaPoints,
      ...fill,
    ];
  }

  String _informationFillKey(UnifiedQuakeData e) => '${e.source}:${e.eventId}';
  int _informationFillRevision(UnifiedQuakeData e) => Object.hash(
    e.source,
    e.eventId,
    e.magnitude,
    e.depth,
    e.lat,
    e.lng,
    e.warnArea,
    e.jmaLpgmBulletin?.signature,
    e.source == 'jmaEqlist' || e.source == 'p2pJmaEqlist'
        ? _quakeProvider?.showJmaLpgmRegionsFor(e)
        : null,
    e.source == 'jmaEqlist' || e.source == 'p2pJmaEqlist'
        ? _quakeProvider?.activeJmaLpgmFor(e)?.signature
        : null,
  );
  List<LatLng> _informationFillPoints(UnifiedQuakeData? e) {
    if (e == null || e.isEew) return const [];
    final stored = _informationFillExtents[_informationFillKey(e)];
    return stored?.revision == _informationFillRevision(e)
        ? stored!.points
        : const [];
  }

  int _informationFillCameraKey(UnifiedQuakeData? e) => Object.hashAll(
    _informationFillPoints(e).map((p) => (p.latitude, p.longitude)),
  );

  void _onInformationFillGeometry(
    List<UnifiedQuakeData> captured,
    List<TopoJsonRegion> regions, {
    required bool namedRegions,
    String? representativeKey,
  }) {
    if (!mounted) return;
    final active = _quakeProvider?.unifiedEvents ?? const <UnifiedQuakeData>[];
    final matching = captured
        .where(
          (e) =>
              !e.isEew &&
              active.any(
                (current) =>
                    !current.isEew &&
                    _informationFillKey(current) == _informationFillKey(e) &&
                    _informationFillRevision(current) ==
                        _informationFillRevision(e),
              ),
        )
        .toList();
    if (matching.isEmpty) return;
    final geometry = InformationFillGeometry(regions);
    var changed = false;
    for (final e in matching) {
      final points = geometry.forEvent(
        e,
        namedRegions: namedRegions,
        representative: representativeKey == _informationFillKey(e),
      );
      final old = _informationFillPoints(e);
      final same =
          old.length == points.length &&
          Iterable<int>.generate(old.length).every(
            (i) =>
                old[i].latitude == points[i].latitude &&
                old[i].longitude == points[i].longitude,
          );
      _informationFillExtents[_informationFillKey(e)] = (
        revision: _informationFillRevision(e),
        points: points,
      );
      changed = changed || !same;
    }
    if (!changed) return;
    if (matching.any(_isJmaP2pInformationForNiedDots)) {
      // Match the actual painted JMA regions, independently of card/camera focus.
      _notifyLayer(_niedLayerRevision);
    }
    final info = _preferredUnifiedInfoFocus;
    final focus = _preferredEventFocus;
    final provider = _quakeProvider;
    if (info != null && focus != null && provider != null)
      _preferredEventFocusPoints = _unifiedInfoFocusPoints(
        provider,
        info,
        focus,
      );
    // Keep group identity/last fit intact: only changed geometry can invalidate
    // its signature. A carousel turn within the same geometry performs no fit.
    _queueCameraPolicyRefresh();
    WidgetsBinding.instance.scheduleFrame();
  }

  ({
    QuakeMessage event,
    String warnAreaJson,
    String key,
    List<UnifiedQuakeData> informationEvents,
    String representativeKey,
  })?
  _combinedJmaIntensityLayerData(
    List<UnifiedQuakeData> unifiedEvents,
    List<QuakeMessage> mapEvents,
    bool hasEew,
    String? activeInfoFocusSignature,
  ) {
    final warnAreaItems = <dynamic>[];
    final keyParts = <String>[];
    final informationEvents = <UnifiedQuakeData>[];
    var hasJmaEew = false;
    QuakeMessage? representative;
    final count = math.min(unifiedEvents.length, mapEvents.length);

    for (var i = 0; i < count; i++) {
      final unified = unifiedEvents[i];
      final mapEvent = mapEvents[i];
      if (!_isJmaIntensityMapEvent(mapEvent)) continue;
      if (_quakeProvider?.showJmaLpgmRegionsFor(unified) == true) continue;
      if (!_shouldDrawIntensityForEvent(
        unified,
        hasEew,
        activeInfoFocusSignature,
      )) {
        continue;
      }

      representative ??= mapEvent;
      keyParts.add('${unified.source}:${unified.eventId}');
      if (unified.isEew) {
        hasJmaEew = true;
      } else {
        informationEvents.add(unified);
      }

      final warnArea = unified.warnArea.trim();
      if (warnArea.isEmpty) continue;
      try {
        final decoded = json.decode(warnArea);
        if (decoded is List) {
          warnAreaItems.addAll(decoded);
        }
      } catch (_) {}
    }

    final event = representative;
    if (event == null) return null;
    // Ordinary JMA information owns only its reported regional intensities.
    // Keep the JMA EEW estimate path unchanged when an EEW is present.
    if (informationEvents.isNotEmpty && !hasJmaEew && warnAreaItems.isEmpty) {
      return null;
    }
    if (warnAreaItems.isEmpty && event.magnitude <= 0) return null;
    return (
      event: event,
      warnAreaJson: warnAreaItems.isEmpty ? '' : json.encode(warnAreaItems),
      key: keyParts.join('|'),
      informationEvents: informationEvents,
      representativeKey: keyParts.first,
    );
  }

  void _onKmaShakeDetected(int maxShindo, {DateTime? detectedAt}) {
    if (!mounted) return;
    SoundEffectService().playShindo(
      maxShindo,
      source: 'kma',
      detectedAt: detectedAt,
    );
    if (!_requestKmaStationFocus(force: true)) {
      _pendingKmaStationFocus = true;
    }
  }

  void _onTremShakeDetected(int maxShindo, {DateTime? detectedAt}) {
    if (!mounted) return;
    SoundEffectService().playShindo(
      maxShindo,
      source: 'trem',
      detectedAt: detectedAt,
    );
    if (!_requestTremStationFocus(force: true)) {
      _pendingTremStationFocus = true;
    }
  }

  void _onPAlertShakeDetected(int maxShindo, {DateTime? detectedAt}) {
    if (!mounted) return;
    SoundEffectService().playShindo(
      maxShindo,
      source: 'palert',
      detectedAt: detectedAt,
    );
    if (!_requestPAlertStationFocus(force: true)) {
      _pendingPAlertStationFocus = true;
    }
  }

  bool _requestNiedStationFocus({bool force = false}) {
    if (!mounted) return false;
    final provider = context.read<QuakeProvider>();
    if (provider.unifiedEvents.any((e) => e.isEew)) return false;

    final focusPoints = _niedFocusPoints();
    if (focusPoints.isEmpty) {
      _lastNiedStationFocusSignature = null;
      _lastNiedStationFocusAt = null;
      return false;
    }

    final signature = _niedGridFocusSignature(focusPoints);
    final now = DateTime.now();
    final lastAt = _lastNiedStationFocusAt;
    if (!force) {
      if (signature == _lastNiedStationFocusSignature) return false;
      if (lastAt != null &&
          now.difference(lastAt) < const Duration(seconds: 5)) {
        return false;
      }
    }

    _lastNiedStationFocusSignature = signature;
    _lastNiedStationFocusAt = now;
    _queueCameraPolicyRefresh(force: force);
    return true;
  }

  SeismicView? _lastScopeView;

  /// Phone view switch: let the camera policy frame the new view's content.
  void _onSeismicMapScope() {
    final view = seismicMapScope.value?.view;
    if (view == _lastScopeView) return;
    _lastScopeView = view;
    _queueCameraPolicyRefresh();
  }

  /// Phone only: share the station networks' detections with SeismicFeed.
  void _publishStationShakeDetections() {
    final focus = _stationDetectionFocus();
    final next = <String, int>{};
    for (final network in focus.sources) {
      if (network == 'nied') continue;
      final points = switch (network) {
        'kma' => _kmaFocusPoints().length,
        'trem' => _tremFocusStations().length,
        'palert' => _pAlertDetectionGrid.centers.length,
        _ => 1,
      };
      next[network] = points == 0 ? 1 : points;
    }
    if (!mapEquals(next, stationShakeDetections.value)) {
      stationShakeDetections.value = Map.unmodifiable(next);
    }
  }

  void _queueCameraPolicyRefresh({bool force = false}) {
    if (!mounted) return;
    if (seismicMapScope.value != null) _publishStationShakeDetections();
    _cameraPolicyForce = _cameraPolicyForce || force;
    if (!(_mapStateProvider?.isSeismicViewportVisible ?? true)) {
      _syncWaveAutoZoomTimer();
      return;
    }
    if (_cameraPolicyQueued) {
      _cameraPolicyCoalescedCount++;
      return;
    }
    _syncWaveAutoZoomTimer();
    _cameraPolicyQueued = true;
    _cameraPolicyQueueCount++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _cameraPolicyQueued = false;
      if (!mounted) return;
      final useForce = _cameraPolicyForce;
      _cameraPolicyForce = false;
      _applyCameraPolicy(force: useForce);
      // Focus is selected by the wave layer after the independent fill layer
      // builds. Publish after the frame so that fill follows the same focus
      // even when the accepted event objects themselves have not changed.
      _preferredInfoFillRevision.value = _activePreferredInfoFocusSignature();
    });
  }

  bool _focusHistoryProduct(QuakeProvider provider, MapStateProvider mapState) {
    final dyfi = provider.usgsDyfi.frame;
    final frame = provider.usgsShakeMap.frame;
    if (dyfi != null &&
        mapState.selectedHistoryProduct == HistoryMapProduct.dyfi) {
      focusUsgsDyfi(context: context, mapState: mapState, frame: dyfi);
      return true;
    }
    if (frame != null &&
        mapState.selectedHistoryProduct != HistoryMapProduct.dyfi) {
      focusUsgsShakeMap(context: context, mapState: mapState, frame: frame);
      return true;
    }
    final selected = mapState.selectedHistoryEvent;
    final ir = provider.cencIrData;
    if (selected == null || ir == null) return false;
    final points = cencIrFocusPoints(
      data: ir,
      eventId: ir.reportId,
      epicenterLatitude: selected.latitude,
      epicenterLongitude: selected.longitude,
    );
    if (points.isEmpty) return false;
    mapState.smartMoveToPoints(
      points,
      padding: 0.8,
      minZoom: 3.0,
      maxZoom: 12.0,
      viewportPadding:
          cencIrViewportPadding(context) ?? const EdgeInsets.all(50),
      focusAnchor: LatLng(selected.latitude, selected.longitude),
      screenOffset: Offset.zero,
      sourceTag: 'policy-history-cenc-ir-${ir.reportId}-${ir.gmtCreate}',
      minInterval: Duration.zero,
    );
    return true;
  }

  String? get _informationCameraOwnerKey {
    final event =
        _preferredUnifiedInfoFocus ?? _quakeProvider?.currentUnifiedEvent;
    return event == null ? null : '${event.source}:${event.eventId}';
  }

  bool _focusAutomaticInfoProduct(
    QuakeProvider provider,
    MapStateProvider mapState,
    UnifiedQuakeData? event,
  ) {
    if (event?.source == 'usgsDyfi') {
      final frame = provider.usgsDyfi.automaticFrame;
      if (frame != null && frame.event.eventId == event!.eventId) {
        focusUsgsDyfi(context: context, mapState: mapState, frame: frame);
        return true;
      }
    }
    if (event?.source == 'usgsShakeMap') {
      final frame = provider.usgsShakeMap.automaticFrame;
      if (frame != null && frame.event.eventId == event!.eventId) {
        focusUsgsShakeMap(context: context, mapState: mapState, frame: frame);
        return true;
      }
    }
    return false;
  }

  void _applyCameraPolicy({bool force = false}) {
    if (!mounted) return;
    if (RuntimeRenderingProbe.cameraFrozen) return;
    final mapState = _mapStateProvider;
    if (mapState == null || !mapState.isSeismicViewportVisible) return;
    final info = _preferredUnifiedInfoFocus;
    if (info != null && !_isActiveCameraInformation(info)) {
      _clearPreferredEventFocus();
    }
    if (mapState.isGestureAutoFollowPaused) {
      _cameraPolicyForce = _cameraPolicyForce || force;
      return;
    }
    if (force &&
        mapState.isHistoryEventSelected &&
        mapState.selectedHistoryEvent?.source != QuakeSourceType.usgs) {
      mapState.clearSelectedHistoryEvent();
    }
    if (!force && !mapState.canAutoFollow) return;
    if (force && !mapState.canAutoFollow) {
      mapState.resumeAutoZoom();
    }
    final provider = _quakeProvider;
    if (provider == null) return;
    final now = DateTime.now();

    final mapEvents = provider.unifiedMapEvents;
    final eewEvents = _unifiedEewMapEvents(provider);

    final desktop = !UiScale.isPhone(context);
    if (eewEvents.isNotEmpty ||
        mapState.isHistoryEventSelected ||
        _stationDetectionFocus().points.isNotEmpty) {
      _informationCameraGroups.leave();
    }
    final activeEewKeys = eewEvents.map(_eewWaveCameraEventKey).toSet();
    _desktopEewCameraGates.removeWhere(
      (key, _) => !activeEewKeys.contains(key),
    );

    final selectedHistory = mapState.selectedHistoryEvent;
    if (selectedHistory != null &&
        (selectedHistory.source != QuakeSourceType.usgs ||
            _historyProductCameraGate.canFollow(_informationCameraOwnerKey)) &&
        QuakeCalculator.isUsableMapCoordinate(
          selectedHistory.latitude,
          selectedHistory.longitude,
        )) {
      provider.setMobileCameraInfoFocus(null);
      if (_focusHistoryProduct(provider, mapState)) return;
      mapState.smartMoveToCenter(
        LatLng(selectedHistory.latitude, selectedHistory.longitude),
        zoom: 7.0,
        sourceTag: 'policy-history-${_cameraEventTag(selectedHistory)}',
        force: true,
        minInterval: Duration.zero,
      );
      return;
    }

    // Phone tsunami view (plan step 6): frame the bulletin's epicenter at a
    // coastal scale instead of following EEW or information.
    if (seismicMapScope.value?.showsTsunami ?? false) {
      final now = DateTime.now();
      final tsunami = [
        provider.jmaTsunami,
        provider.nmefcTsunami,
        provider.ptwcTsunami,
        provider.ntwcTsunami,
        provider.incoisTsunami,
        ...provider.additionalTsunamis,
      ].whereType<TsunamiMessage>().where(
        (m) =>
            m.isDisplayableAt(now) &&
            QuakeCalculator.isUsableMapCoordinate(
              m.epicenterLat ?? double.nan,
              m.epicenterLng ?? double.nan,
            ),
      ).fold<TsunamiMessage?>(
        null,
        (best, m) =>
            best == null || m.grade.index > best.grade.index ? m : best,
      );
      if (tsunami != null) {
        mapState.smartMoveToCenter(
          LatLng(tsunami.epicenterLat!, tsunami.epicenterLng!),
          zoom: 5.0,
          sourceTag: 'policy-tsunami-${tsunami.source.name}-${tsunami.id}',
          force: force,
          minInterval: Duration.zero,
        );
      }
      return;
    }

    if (eewEvents.isNotEmpty) {
      if (_preferredEventFocus != null) {
        final focus = _preferredEventFocus!;
        provider.setMobileCameraInfoFocus(_preferredUnifiedInfoFocus);
        if (_preferredEventFocusPoints.isNotEmpty) {
          final focusAnchor = _preferredEventFocusPoints.length > 1
              ? informationFocusAnchor(
                  _preferredUnifiedInfoFocus,
                  focus,
                  hasInformationFill: _informationFillPoints(
                    _preferredUnifiedInfoFocus,
                  ).isNotEmpty,
                )
              : null;
          final viewportPadding =
              focusAnchor != null && _preferredEventFocusPoints.length > 1
              ? cencIrViewportPadding(context) ?? const EdgeInsets.all(50)
              : null;
          mapState.smartMoveToPoints(
            _preferredEventFocusPoints,
            padding: 0.8,
            minZoom: 4.5,
            maxZoom: 7.5,
            viewportPadding: viewportPadding,
            focusAnchor: focusAnchor,
            screenOffset: _eventFocusOffset(),
            sourceTag:
                'policy-event-area-focus-${_informationFillCameraKey(_preferredUnifiedInfoFocus)}',
            force: force,
            minInterval: const Duration(milliseconds: 1200),
          );
          return;
        }
        if (!QuakeCalculator.isUsableMapCoordinate(
          focus.latitude,
          focus.longitude,
        )) {
          return;
        }
        mapState.smartMoveToEvents(
          [focus],
          padding: 0.8,
          minZoom: 4.5,
          maxZoom: 7.5,
          screenOffset: _eventFocusOffset(),
          sourceTag: 'policy-event-focus',
          force: force,
          minInterval: const Duration(milliseconds: 1200),
        );
        return;
      }

      _clearPreferredEventFocus();

      final desktopFocus = desktop
          ? _selectDesktopCameraFocus(provider, mapState, isEew: true)
          : null;
      final focusedEewIndex =
          desktopFocus?.index ?? _currentEewFocusIndex(provider);
      if (focusedEewIndex >= 0 &&
          focusedEewIndex < provider.unifiedEvents.length) {
        provider.setMobileCameraInfoFocus(
          desktopFocus == null
              ? provider.unifiedEvents[focusedEewIndex]
              : _desktopCameraCardEvent(provider, mapState, desktopFocus),
        );
      }
      final splitDistantEewFocus = desktop
          ? desktopFocus != null
          : _shouldSplitDistantUnifiedFocus(eewEvents);
      final currentEewFocus = desktopFocus != null
          ? mapEvents[desktopFocus.index]
          : splitDistantEewFocus
          ? focusedEewIndex >= 0 && focusedEewIndex < mapEvents.length
                ? mapEvents[focusedEewIndex]
                : _currentEewFocusEvent(provider, eewEvents)
          : null;
      final focusedEewEvents = eewCameraFocusEvents(
        events: eewEvents,
        splitDistant: splitDistantEewFocus,
        currentEvent: currentEewFocus,
      );
      final waveGate = desktop && currentEewFocus != null
          ? _desktopEewCameraGates.putIfAbsent(
              _eewWaveCameraEventKey(currentEewFocus),
              EewWaveCameraFollowGate.new,
            )
          : _eewWaveCameraFollowGate;
      final eewWaveCameraReleased = waveGate.syncEvents(
        (desktop ? focusedEewEvents : eewEvents).map(_eewWaveCameraEventKey),
        now,
      );

      if (eewWaveCameraReleased) {
        mapState.smartMoveToEvents(
          focusedEewEvents,
          padding: 0.0,
          minZoom: 4.5,
          maxZoom: 8.0,
          screenOffset: _eventFocusOffset(),
          sourceTag: splitDistantEewFocus && currentEewFocus != null
              ? 'policy-unified-eew-split-epicenter-${_cameraEventTag(currentEewFocus)}'
              : 'policy-unified-eew-epicenters',
          force: force,
          minInterval: const Duration(milliseconds: 1500),
        );
        return;
      }

      if (splitDistantEewFocus && currentEewFocus != null) {
        final focusedEvents = focusedEewEvents;
        final targetZoom = mapState.smartMoveToEvents(
          focusedEvents,
          waveEvents: focusedEvents,
          padding: 0.8,
          minZoom: 4.5,
          maxZoom: desktop ? 8.0 : 7.0,
          screenOffset: _eventFocusOffset(),
          sourceTag:
              'policy-unified-eew-split-${_cameraEventTag(currentEewFocus)}',
          force: force,
          minInterval: const Duration(milliseconds: 900),
          continuousFollow: true,
        );
        waveGate.noteTargetZoom(
          targetZoom: targetZoom ?? double.infinity,
          minimumZoom: 4.5,
          now: now,
        );
        return;
      }

      final targetZoom = mapState.smartMoveToEvents(
        eewEvents,
        waveEvents: eewEvents,
        padding: 0.8,
        minZoom: 4.5,
        screenOffset: _eventFocusOffset(),
        sourceTag: 'policy-unified-eew',
        force: force,
        minInterval: const Duration(milliseconds: 900),
        continuousFollow: true,
      );
      waveGate.noteTargetZoom(
        targetZoom: targetZoom ?? double.infinity,
        minimumZoom: 4.5,
        now: now,
      );
      return;
    }

    _clearPreferredEventFocus();

    _eewWaveCameraFollowGate.syncEvents(const [], now);
    // Multiple networks share one extent, including when NIED has an estimate.
    final stationFocus = _stationDetectionFocus();
    if (stationFocus.isCombined &&
        _applyStationFocusPolicy(mapState, force: force, focus: stationFocus)) {
      _lastEpicenterFocus = null;
      _lastEpicenterSourceEventId = null;
      provider.setCameraSourceFocus(_stationSourceCardKeys());
      return;
    }
    if (_applyNiedSourceFocusPolicy(mapState, force: force)) {
      _informationCameraGroups.leave();
      provider.setCameraSourceFocus([_sourceCardKey(_latestNiedSourceEvent!)]);
      return;
    }

    if (_applyStationFocusPolicy(mapState, force: force, focus: stationFocus)) {
      provider.setCameraSourceFocus(_stationSourceCardKeys());
      return;
    }

    if (_applySharedInformationFocus(provider, mapState, force)) return;
    _informationCameraGroups.leave();
    if (desktop && _applyDesktopInfoFocusPolicy(provider, mapState, force)) {
      return;
    }

    final selectedInfo = provider.currentUnifiedEvent;
    if (!desktop &&
        _focusAutomaticInfoProduct(provider, mapState, selectedInfo)) {
      provider.setMobileCameraInfoFocus(selectedInfo);
      return;
    }
    final hasVolcanoInfo = provider.unifiedEvents.any(
      (event) => event.isVolcanoEvent,
    );
    final latestInfoIndex =
        !desktop && selectedInfo != null && !selectedInfo.isEew
        ? provider.currentUnifiedIndex
        : _latestUnifiedInfoIndex(provider.unifiedEvents);
    if (latestInfoIndex >= 0 && latestInfoIndex < mapEvents.length) {
      final infoFocusPoints = _unifiedInfoFocusPoints(
        provider,
        provider.unifiedEvents[latestInfoIndex],
        mapEvents[latestInfoIndex],
      );
      if (infoFocusPoints.isNotEmpty) {
        final isCencIrFocus =
            provider.unifiedEvents[latestInfoIndex].source == 'nowQuakeCencIr';
        final focusAnchor = infoFocusPoints.length > 1
            ? informationFocusAnchor(
                provider.unifiedEvents[latestInfoIndex],
                mapEvents[latestInfoIndex],
                hasInformationFill: _informationFillPoints(
                  provider.unifiedEvents[latestInfoIndex],
                ).isNotEmpty,
              )
            : null;
        final viewportPadding =
            (isCencIrFocus || focusAnchor != null) && infoFocusPoints.length > 1
            ? cencIrViewportPadding(context) ?? const EdgeInsets.all(50)
            : null;
        provider.setMobileCameraInfoFocus(
          provider.unifiedEvents[latestInfoIndex],
        );
        mapState.smartMoveToPoints(
          infoFocusPoints,
          padding: 0.8,
          minZoom: 3.0,
          maxZoom: isCencIrFocus ? 12.0 : 8.0,
          viewportPadding: viewportPadding,
          focusAnchor: focusAnchor,
          screenOffset: isCencIrFocus ? Offset.zero : _eventFocusOffset(),
          sourceTag:
              'policy-info-area-${_cameraEventTag(mapEvents[latestInfoIndex])}-${_informationFillCameraKey(provider.unifiedEvents[latestInfoIndex])}',
          force: force,
          minInterval: const Duration(milliseconds: 1200),
        );
        return;
      }
    }

    if (mapEvents.isNotEmpty) {
      if (hasVolcanoInfo || _shouldSplitDistantUnifiedFocus(mapEvents)) {
        final focusInfo = _currentInfoFocusEvent(provider, mapEvents);
        if (focusInfo != null) {
          final focusIndex = mapEvents.indexOf(focusInfo);
          provider.setMobileCameraInfoFocus(provider.unifiedEvents[focusIndex]);
          mapState.smartMoveToEvents(
            [focusInfo],
            padding: 1.0,
            minZoom: 3.0,
            screenOffset: _eventFocusOffset(),
            sourceTag:
                'policy-unified-info-split-${_cameraEventTag(focusInfo)}',
            force: force,
            minInterval: const Duration(milliseconds: 1500),
          );
          return;
        }
      }

      final selected = provider.currentUnifiedEvent;
      provider.setMobileCameraInfoFocus(
        selected != null && !selected.isEew ? selected : null,
      );
      mapState.smartMoveToEvents(
        mapEvents,
        padding: 1.0,
        minZoom: 3.0,
        screenOffset: _eventFocusOffset(),
        sourceTag: 'policy-unified',
        force: force,
        minInterval: const Duration(milliseconds: 1500),
      );
      return;
    }

    provider.setMobileCameraInfoFocus(null);
    _lastEpicenterFocus = null;
    _lastEpicenterSourceEventId = null;

    final fallback = _defaultFallbackCenter();
    mapState.smartMoveToCenter(
      fallback,
      zoom: _defaultFallbackZoom(),
      sourceTag: 'policy-default',
      force: false,
      minInterval: const Duration(milliseconds: 1200),
    );
  }

  bool _applyNiedSourceFocusPolicy(
    MapStateProvider mapState, {
    required bool force,
  }) {
    if (!_showNiedEstimatedEpicenter) return false;
    final event = _latestNiedSourceEvent;
    final estimate = event?.estimate;
    if (event == null || estimate == null) return false;

    final epicenter = LatLng(estimate.latitude, estimate.longitude);
    if (!QuakeCalculator.isUsableMapCoordinate(
      epicenter.latitude,
      epicenter.longitude,
    )) {
      return false;
    }
    final sameEvent = event.eventId == _lastEpicenterSourceEventId;
    final movedFar =
        _lastEpicenterFocus == null ||
        _haversine(epicenter, _lastEpicenterFocus!) > 50;
    if (!force && sameEvent && !movedFar) return true;

    _lastEpicenterFocus = epicenter;
    _lastEpicenterSourceEventId = event.eventId;

    final supportPoints = _sourceFocusPoints(event, epicenter);
    if (supportPoints.isEmpty) return false;
    if (supportPoints.length >= 2) {
      mapState.smartMoveToPoints(
        supportPoints,
        padding: 0.75,
        minZoom: 4.5,
        maxZoom: 7.2,
        screenOffset: _eventFocusOffset(),
        sourceTag: 'policy-nied-source-${event.eventId}',
        force: force,
        minInterval: const Duration(milliseconds: 1500),
      );
    } else {
      mapState.smartMoveToCenter(
        epicenter,
        zoom: 6.5,
        screenOffset: _eventFocusOffset(),
        sourceTag: 'policy-nied-source-${event.eventId}',
        force: force,
        minInterval: const Duration(milliseconds: 1500),
      );
    }
    return true;
  }

  List<LatLng> _sourceFocusPoints(SeismicActiveEvent event, LatLng epicenter) {
    final points = <LatLng>[];
    if (QuakeCalculator.isUsableMapCoordinate(
      epicenter.latitude,
      epicenter.longitude,
    )) {
      points.add(epicenter);
    }
    for (final estimate in _niedPublishedSourceEstimates(event)) {
      if (!QuakeCalculator.isUsableMapCoordinate(
        estimate.latitude,
        estimate.longitude,
      )) {
        continue;
      }
      final point = LatLng(estimate.latitude, estimate.longitude);
      if (points.any((existing) => _haversine(existing, point) < 1.0)) {
        continue;
      }
      points.add(point);
    }
    final phases = _sourceStationPhaseClassifier.classify(event);
    final ordered = phases.stations.toList(growable: false)
      ..sort((a, b) {
        final ar = a.residualSeconds ?? double.infinity;
        final br = b.residualSeconds ?? double.infinity;
        final residualCmp = ar.compareTo(br);
        if (residualCmp != 0) return residualCmp;
        return a.stationCode.compareTo(b.stationCode);
      });
    for (final item in ordered.take(18)) {
      final coordinate = item.coordinate;
      if (!QuakeCalculator.isUsableMapCoordinate(
        coordinate.latitude,
        coordinate.longitude,
      )) {
        continue;
      }
      if (QuakeCalculator.isLikelyUninitializedCoordinate(
        coordinate.latitude,
        coordinate.longitude,
      )) {
        continue;
      }
      points.add(coordinate);
    }
    return points;
  }

  StationDetectionFocus _stationDetectionFocus() {
    return StationDetectionFocus({
      if (_niedLayerVisible) 'nied': _niedFocusPoints(),
      if (_kmaVisible) 'kma': _kmaFocusPoints(),
      if (_cwaVisible)
        'trem': _tremFocusStations().map((s) => s.coordinate).toList(),
      if (_pAlertEnabled)
        'palert': [
          ..._pAlertDetectionGrid.centers,
          for (final event in _visiblePAlertSources())
            LatLng(event.estimate!.latitude, event.estimate!.longitude),
        ],
    });
  }

  String _sourceCardKey(SeismicActiveEvent event) {
    final source = event.sourceId == 'palert'
        ? 'palert_source_estimation'
        : 'nied_source_estimation';
    final id = _stationReplayActive
        ? '${ReplaySourceEstimation.instance.session}:${event.eventId}'
        : event.eventId;
    return '$source:$id';
  }

  List<String> _stationSourceCardKeys() => [
    if (_niedLayerVisible &&
        _showNiedEstimatedEpicenter &&
        _latestNiedSourceEvent?.estimate != null)
      _sourceCardKey(_latestNiedSourceEvent!),
    for (final event in _visiblePAlertSources()) _sourceCardKey(event),
  ];

  bool _applyStationFocusPolicy(
    MapStateProvider mapState, {
    required bool force,
    required StationDetectionFocus focus,
  }) {
    return focus.moveCamera(
      mapState,
      force: force,
      combinedPadding: focus.isCombined ? cencIrViewportPadding(context) : null,
    );
  }

  String _cameraDatasetKey(QuakeProvider provider) {
    final unified = provider.unifiedEvents
        .map((e) => '${e.eventId}:${e.reportNumText}:${e.isEew ? 1 : 0}')
        .join('|');
    final niedSig = _lastNiedStationFocusSignature ?? '';
    final kmaSig = _lastKmaStationFocusSignature ?? '';
    final tremSig = _lastTremStationFocusSignature ?? '';
    final pAlertSig = _lastPAlertStationFocusSignature ?? '';
    final stationFocus = _stationDetectionFocus().signature;
    return 'u[$unified]-n[$niedSig]-k[$kmaSig]-c[$tremSig]-p[$pAlertSig]-s[$stationFocus]';
  }

  String? _historyCameraKey(QuakeMessage? event, {HistoryMapProduct? product}) {
    if (event == null) return null;
    return '${product?.name ?? 'earthquake'}:${event.source.name}:${event.eventId}:'
        '${event.latitude.toStringAsFixed(5)}:'
        '${event.longitude.toStringAsFixed(5)}';
  }

  // ignore: unused_element
  List<NiedStation> _niedFocusStations() {
    // kanameishi: 鐩存帴鏌ュ凡鐢绘牸瀛? 鏍煎瓙涓績鐐瑰綋浣滆仛鐒︾洰鏍?
    if (_niedGridCellCenters.isEmpty) return const [];
    // 浠庢牸瀛愪腑蹇冪偣鎵惧埌鏈€杩戠殑鍘熺珯 (鐢ㄤ簬闇囧害璇勭骇鎺掑簭)
    final gridSet = _niedGridCellCenters.toSet();
    return _niedStations.where((s) => gridSet.contains(s.coordinate)).toList()
      ..sort((a, b) => b.level.compareTo(a.level));
  }

  // ignore: unused_element
  String _niedFocusGridSignature(List<NiedStation> stations) {
    final keys =
        stations
            .map((s) {
              final lat = s.coordinate.latitude.floor();
              final lng = s.coordinate.longitude.floor();
              final jma = JpShindoScale.jmaIndexFromKanameishiLevel(s.level);
              return '$lat,$lng:$jma';
            })
            .toSet()
            .toList()
          ..sort();
    return keys.join('|');
  }

  List<LatLng> _niedFocusPoints() {
    if (_niedGridCellCenters.isEmpty) return const [];
    final deduped = _niedGridCellCenters.toSet().toList()
      ..sort((a, b) {
        final latCompare = a.latitude.compareTo(b.latitude);
        if (latCompare != 0) return latCompare;
        return a.longitude.compareTo(b.longitude);
      });
    return deduped;
  }

  String _niedGridFocusSignature(List<LatLng> points) {
    final snapshotKeys =
        _latestDetectSnapshot.gridCells.entries
            .map((entry) => '${entry.key}:${entry.value.level}')
            .toList()
          ..sort();
    if (snapshotKeys.isNotEmpty) {
      return snapshotKeys.join('|');
    }
    final keys =
        points
            .map(
              (p) =>
                  '${p.latitude.toStringAsFixed(3)},${p.longitude.toStringAsFixed(3)}',
            )
            .toList()
          ..sort();
    return keys.join('|');
  }

  bool _requestKmaStationFocus({bool force = false}) {
    if (!mounted) return false;
    final provider = context.read<QuakeProvider>();
    if (provider.unifiedEvents.any((e) => e.isEew)) return false;

    final focusPoints = _kmaFocusPoints();
    if (focusPoints.isEmpty) {
      _lastKmaStationFocusSignature = null;
      _lastKmaStationFocusAt = null;
      return false;
    }

    final signature = _kmaGridFocusSignature(focusPoints);
    final now = DateTime.now();
    final lastAt = _lastKmaStationFocusAt;
    if (!force) {
      if (signature == _lastKmaStationFocusSignature) return false;
      if (lastAt != null &&
          now.difference(lastAt) < const Duration(seconds: 5)) {
        return false;
      }
    }

    _lastKmaStationFocusSignature = signature;
    _lastKmaStationFocusAt = now;
    _queueCameraPolicyRefresh(force: force);
    return true;
  }

  List<LatLng> _kmaFocusPoints() {
    // kanameishi: 鐩存帴鏌ュ凡鐢绘牸瀛?
    if (_kmaGridCellCenters.isEmpty) return const [];
    final deduped = _kmaGridCellCenters.toSet().toList()
      ..sort((a, b) {
        final latCompare = a.latitude.compareTo(b.latitude);
        if (latCompare != 0) return latCompare;
        return a.longitude.compareTo(b.longitude);
      });
    return deduped;
  }

  String _kmaGridFocusSignature(List<LatLng> points) {
    final keys =
        points
            .map(
              (p) =>
                  '${p.latitude.toStringAsFixed(3)},${p.longitude.toStringAsFixed(3)}',
            )
            .toSet()
            .toList()
          ..sort();
    return keys.join('|');
  }

  bool _requestTremStationFocus({bool force = false}) {
    if (!mounted) return false;
    final provider = context.read<QuakeProvider>();
    if (provider.unifiedEvents.any((e) => e.isEew)) return false;

    final focusStations = _tremFocusStations();
    if (focusStations.isEmpty) {
      _lastTremStationFocusSignature = null;
      _lastTremStationFocusAt = null;
      return false;
    }

    final signature = _tremFocusGridSignature(focusStations);
    final now = DateTime.now();
    final lastAt = _lastTremStationFocusAt;
    if (!force) {
      if (signature == _lastTremStationFocusSignature) return false;
      if (lastAt != null &&
          now.difference(lastAt) < const Duration(seconds: 5)) {
        return false;
      }
    }

    _lastTremStationFocusSignature = signature;
    _lastTremStationFocusAt = now;
    _queueCameraPolicyRefresh(force: force);
    return true;
  }

  List<CwaStation> _tremFocusStations() {
    final active = _cwaStations.where((s) => s.hasAlert).toList();
    if (active.isEmpty) return const [];

    final positive = active.where((s) => s.alertIntensity >= 1).toList();
    final candidates = positive.isNotEmpty ? positive : active;
    final maxIntensity = candidates
        .map((s) => s.alertIntensity)
        .reduce((a, b) => a > b ? a : b);

    final threshold = _stationFocusThreshold(maxIntensity.toDouble());
    final focused =
        candidates.where((s) => s.alertIntensity >= threshold).toList()
          ..sort((a, b) => b.alertIntensity.compareTo(a.alertIntensity));

    if (focused.length <= 1) return focused;
    return _localStationCluster(
      focused,
      (s) => s.coordinate,
      (s) => s.alertIntensity.toDouble(),
    );
  }

  String _tremFocusGridSignature(List<CwaStation> stations) {
    final keys =
        stations
            .map((s) {
              final lat = s.coordinate.latitude.floor();
              final lng = s.coordinate.longitude.floor();
              return '$lat,$lng:${_stationFocusLevel(s.alertIntensity.toDouble())}';
            })
            .toSet()
            .toList()
          ..sort();
    return keys.join('|');
  }

  bool _requestPAlertStationFocus({bool force = false}) {
    if (!mounted) return false;
    final provider = context.read<QuakeProvider>();
    if (provider.unifiedEvents.any((event) => event.isEew)) return false;

    if (_pAlertDetectionGrid.cells.isEmpty) {
      _lastPAlertStationFocusSignature = null;
      _lastPAlertStationFocusAt = null;
      return false;
    }

    final signature = _pAlertDetectionGrid.signature;
    final now = DateTime.now();
    final lastAt = _lastPAlertStationFocusAt;
    if (!force) {
      if (signature == _lastPAlertStationFocusSignature) return false;
      if (lastAt != null &&
          now.difference(lastAt) < const Duration(seconds: 5)) {
        return false;
      }
    }

    _lastPAlertStationFocusSignature = signature;
    _lastPAlertStationFocusAt = now;
    _queueCameraPolicyRefresh(force: force);
    return true;
  }

  void _updatePAlertDetectionGrid(Iterable<PAlertDetectionGridCell> cells, {bool displayOnly = false}) {
    final hadGrid = _pAlertDetectionGrid.cells.isNotEmpty;
    final previousSignature = _pAlertDetectionGrid.signature;
    _pAlertDetectionGrid.update(cells);
    if (previousSignature != _pAlertDetectionGrid.signature) {
      _notifyLayer(_pAlertLayerRevision);
    }
    if (displayOnly) return;
    if (_pAlertDetectionGrid.cells.isEmpty) {
      if (hadGrid) _onPAlertShakeExpired();
    } else {
      final force = _pendingPAlertStationFocus || !hadGrid;
      if (_requestPAlertStationFocus(force: force)) {
        _pendingPAlertStationFocus = false;
      }
    }
    _syncActivityTimers();
  }

  /// 閫氱敤娴嬬珯鍦扮悊鑱氱被锛屼笌 [_localNiedFocusCluster] 鍚岄€昏緫

  List<T> _localStationCluster<T>(
    List<T> stations,
    LatLng Function(T) coordOf,
    double Function(T) valueOf,
  ) {
    if (stations.length <= 1) return stations;
    final anchor = stations.first;
    final anchorVal = valueOf(anchor);
    final radiusKm = _stationFocusClusterRadiusKm(anchorVal);
    final cluster =
        stations
            .where((s) => _distanceKm(coordOf(anchor), coordOf(s)) <= radiusKm)
            .toList()
          ..sort((a, b) => valueOf(b).compareTo(valueOf(a)));

    if (cluster.length >= 2 || stations.length <= 2) return cluster;
    return stations.take(2).toList();
  }

  double _stationFocusThreshold(double maxValue) {
    if (maxValue >= 1.5) return maxValue - 1.5;
    if (maxValue >= 0) return 0.0;
    return maxValue - 0.6;
  }

  int _stationFocusLevel(double value) {
    if (value < 0) return -1;
    return value.floor();
  }

  double _stationFocusClusterRadiusKm(double anchorValue) {
    if (anchorValue >= 3.5) return 160.0;
    if (anchorValue >= 1.0) return 130.0;
    return 90.0;
  }

  double _distanceKm(LatLng a, LatLng b) {
    const earthRadiusKm = 6371.0;
    final dLat = _toRadians(b.latitude - a.latitude);
    final dLng = _toRadians(b.longitude - a.longitude);
    final lat1 = _toRadians(a.latitude);
    final lat2 = _toRadians(b.latitude);
    final h =
        math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return earthRadiusKm * 2 * math.atan2(math.sqrt(h), math.sqrt(1 - h));
  }

  double _toRadians(double degree) => degree * math.pi / 180.0;

  Offset _eventFocusOffset() {
    return Offset.zero;
  }

  LatLng _defaultFallbackCenter() {
    final mapState = _mapStateProvider;
    if (mapState != null && mapState.preferredViewMode != null) {
      return mapState.defaultCenter;
    }
    if (_preferredViewCenter != null) return _preferredViewCenter!;
    final pos = LocationService().currentPosition;
    if (pos != null) {
      return LatLng(pos.latitude, pos.longitude);
    }
    return MapStateProvider.fallbackCenter;
  }

  double _defaultFallbackZoom() {
    final mapState = _mapStateProvider;
    if (mapState != null && mapState.preferredViewMode != null) {
      return mapState.defaultZoom;
    }
    return _preferredDefaultZoom ?? MapStateProvider.fallbackZoom;
  }

  void _onShakeExpired() {
    if (!mounted) return;
    // Shake end should never force a default-view reset.
    // The center button owns explicit default-view navigation.
    _queueCameraPolicyRefresh(force: false);
  }

  /// 杩炴帴鐘舵€佸洖璋冪粦瀹?  ///
  /// 灏嗗悇鐩戞祴鏈嶅姟鐨勭姸鎬佸彉鍖栧洖璋冪粦瀹氬埌 QuakeProvider銆?  /// 褰撴湇鍔¤繛鎺ユ垨鏂紑鏃讹紝鏇存柊鍏ㄥ眬鐘舵€併€?
  void _unwireStatusCallbacks() {
    _lmoniService.onStatusChanged = null;
    _yahooService.onStatusChanged = null;
    _kmaService.onStatusChanged = null;
    _cwaService.onStatusChanged = null;
    _seisjsService.onStatusChanged = null;
    _snetService.onStatusChanged = null;
    _pAlertService.onStatusChanged = null;
  }

  void _wireStatusCallbacksFor(QuakeProvider provider) {
    bool isActiveProvider() => mounted && identical(_quakeProvider, provider);

    void updateNiedStatus(bool connected) {
      if (!isActiveProvider()) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!isActiveProvider()) return;
        provider.updateSourceStatus(
          'NIED',
          connected ? SourceStatus.connected : SourceStatus.error,
        );
      });
    }

    _lmoniService.onStatusChanged = (connected) {
      if (_nativeNiedPipeline || _usesArrayNied || _usesYahooData) return;
      updateNiedStatus(connected);
    };
    _yahooService.onStatusChanged = (connected) {
      if (_nativeNiedPipeline || _usesArrayNied || !_usesYahooData) return;
      updateNiedStatus(connected);
    };
    _kmaService.onStatusChanged = (connected) {
      if (_usesArrayKma && !_kmaService.nativeActive) return;
      final status =
          _kmaService.nativeActive && _kmaService.nativeStatus == 'connecting'
          ? SourceStatus.connecting
          : connected
          ? SourceStatus.connected
          : SourceStatus.error;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isActiveProvider()) {
          provider.updateSourceStatus('KMA', status);
        }
      });
    };
    _cwaService.onStatusChanged = (connected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isActiveProvider()) {
          provider.updateSourceStatus(
            'TREM',
            connected ? SourceStatus.connected : SourceStatus.error,
          );
        }
      });
    };
    _seisjsService.onStatusChanged = (connected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isActiveProvider()) {
          provider.updateSourceStatus(
            'SeisJS',
            connected ? SourceStatus.connected : SourceStatus.error,
          );
        }
      });
    };
    _snetService.onStatusChanged = (connected) {
      if (_usesArraySnet) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isActiveProvider()) {
          provider.updateSourceStatus(
            'S-net',
            connected ? SourceStatus.connected : SourceStatus.error,
          );
        }
      });
    };
    _pAlertService.onStatusChanged = (connected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isActiveProvider()) {
          provider.updateSourceStatus(
            'P-Alert',
            connected
                ? SourceStatus.connected
                : (_pAlertEnabled
                      ? SourceStatus.error
                      : SourceStatus.disconnected),
          );
        }
      });
    };
  }

  StationSummaryWorker? _stationSummaryWorker;
  bool? _stationSummaryReplayMode;
  int _stationSummaryGeneration = 0;
  bool _stationSummaryInFlight = false;
  bool _stationSummaryPendingAll = false;
  Set<String>? _stationSummaryPendingChanged;
  Timer? _stationSummaryCoalesceTimer;

  static bool get _isWidgetTestBinding {
    final name = WidgetsBinding.instance.runtimeType.toString();
    return name.contains('TestWidgetsFlutterBinding') ||
        name.contains('AutomatedTestWidgetsFlutterBinding');
  }

  void _emitStationSummary({Set<String>? changed}) {
    if (widget.onStationDataChanged == null || !mounted) return;
    if (_stationSummaryInFlight) {
      if (changed == null) {
        _stationSummaryPendingAll = true;
        _stationSummaryPendingChanged = null;
      } else if (!_stationSummaryPendingAll) {
        (_stationSummaryPendingChanged ??= <String>{}).addAll(changed);
      }
      return;
    }
    if (!_stationReplayActive &&
        !_isWidgetTestBinding &&
        changed != null &&
        changed.isNotEmpty) {
      if (!_stationSummaryPendingAll) {
        (_stationSummaryPendingChanged ??= <String>{}).addAll(changed);
      }
      _stationSummaryCoalesceTimer ??= Timer(
        const Duration(milliseconds: 220),
        () {
          _stationSummaryCoalesceTimer = null;
          if (!mounted) return;
          final flushAll = _stationSummaryPendingAll;
          final flushChanged = _stationSummaryPendingChanged;
          _stationSummaryPendingAll = false;
          _stationSummaryPendingChanged = null;
          _emitStationSummaryNow(changed: flushAll ? null : flushChanged);
        },
      );
      return;
    }
    _stationSummaryCoalesceTimer?.cancel();
    _stationSummaryCoalesceTimer = null;
    if (changed == null) {
      _stationSummaryPendingAll = false;
      _stationSummaryPendingChanged = null;
    }
    _emitStationSummaryNow(changed: changed);
  }

  void _emitStationSummaryNow({Set<String>? changed}) {
    if (widget.onStationDataChanged == null || !mounted) return;
    if (!StationSummaryProjection.supported) {
      _emitPortableStationSummary();
      return;
    }
    if (_stationSummaryReplayMode != _stationReplayActive) {
      _stationSummaryWorker?.dispose();
      _stationSummaryWorker = null;
      _stationSummaryGeneration++;
      _stationSummaryReplayMode = _stationReplayActive;
      changed = null;
    }
    if (_stationSummaryWorker?.isDisposed == true) {
      _stationSummaryWorker = null;
      _stationSummaryGeneration++;
      changed = null;
    }
    final owner = _stationSummaryWorker ??= StationSummaryWorker();
    final generation = _stationSummaryGeneration;
    bool update(String source) => changed == null || changed.contains(source);
    final typedNied = update('nied') && _niedExclusiveGeneration != null
        ? _niedOverlayDisplay
        : null;
    final request = StationSummaryRequest(
      nied: update('nied') && typedNied == null ? _displayNied : const [],
      niedDisplay: typedNied,
      niedMotion: _displayNiedMotion,
      // Strip producer-only hold timers at the view transport boundary.
      kma: update('kma')
          ? [
              for (final station in _displayKma)
                KmaStation.displaySnapshot(station),
            ]
          : const [],
      cwa: update('cwa') ? _displayCwa : const [],
      palert:
          update('palert') &&
              (_stationReplayActive || !_pAlertService.nativeActive)
          ? _displayPalert
          : const [],
      palertSummary: !_stationReplayActive && _pAlertService.nativeActive
          ? _pAlertService.nativeSummary
          : null,
      seisjs:
          update('seisjs') &&
              (_stationReplayActive ||
                  !_seisjsService.nativeActive ||
                  _resumedSeisJsStations != null)
          ? _displaySeisjs
          : const [],
      seisjsSummary:
          !_stationReplayActive &&
              _seisjsService.nativeActive &&
              _resumedSeisJsStations == null
          ? _seisjsService.nativeSummary
          : null,
      snet: update('snet') ? _displaySnet : const [],
      detection: _stationReplayActive
          ? _replayStations.niedDetection
          : _latestDetectSnapshot,
      lpgm: update('lpgm')
          ? (_stationReplayActive ? _replayStations.lpgm : _latestLpgmSnapshot)
          : null,
      windowEnd: _stationReplayActive
          ? _quakeProvider!.historyReplay.position
          : DateTime.now(),
      changed: changed,
    );
    _stationSummaryInFlight = true;
    UiPeakProfiler.begin('summary.requestBuild');
    final projectFuture = owner.project(request);
    UiPeakProfiler.end('summary.requestBuild', reportThresholdMs: 4);
    unawaited(
      projectFuture
          .then(
            (summary) {
              if (!mounted ||
                  summary == null ||
                  generation != _stationSummaryGeneration ||
                  _stationSummaryReplayMode != _stationReplayActive)
                return;
              widget.onStationDataChanged?.call(summary);
            },
            onError: (Object error, StackTrace stack) {
              if (!mounted || generation != _stationSummaryGeneration) return;
              FlutterError.reportError(
                FlutterErrorDetails(
                  exception: error,
                  stack: stack,
                  library: 'Station summary data owner',
                ),
              );
            },
          )
          .whenComplete(() {
            if (!mounted) return;
            _stationSummaryInFlight = false;
            if (_stationSummaryPendingAll ||
                (_stationSummaryPendingChanged?.isNotEmpty ?? false)) {
              final pendingAll = _stationSummaryPendingAll;
              final pendingChanged = _stationSummaryPendingChanged;
              _stationSummaryPendingAll = false;
              _stationSummaryPendingChanged = null;
              _emitStationSummary(changed: pendingAll ? null : pendingChanged);
            }
          }),
    );
  }

  // Existing non-native platform implementation. Windows never runs it.
  void _emitPortableStationSummary() {
    if (widget.onStationDataChanged == null || !mounted) return;
    final summary = StationSummaryData();
    summary.niedMotion = _displayNiedMotion ?? niedMotionPeaks(_displayNied);

    for (final s in _displaySeisjs) {
      if (s.region.contains('六分街') || s.region.contains('新艾利都')) {
        summary.seisJsStation = s;
        break;
      }
    }
    summary.seisJsMaxStation = selectSeisJsCurrentMaxStation(_displaySeisjs);

    double niedMax = -1;
    for (final s in _displayNied) {
      if (s.level >= 0 && s.level > niedMax) {
        niedMax = s.level.toDouble();
        summary.niedMaxStation = s;
      }
    }

    double treaMax = -1;
    for (final s in _displayCwa) {
      final intensity = s.currentIntensity;
      if (intensity > treaMax) {
        treaMax = intensity;
        summary.treaMaxStation = s;
      }
    }

    int kmaMaxLevel = -1;
    for (final s in _displayKma) {
      if (s.holdLevel > kmaMaxLevel) {
        kmaMaxLevel = s.holdLevel;
        summary.kmaMaxStation = s;
      }
    }

    var pAlertMax = -1;
    for (final station in _displayPalert) {
      final level = station.gridLevel;
      if (level > pAlertMax) {
        pAlertMax = level;
        summary.pAlertMaxStation = station;
      }
    }

    final snetStations = _displaySnet;
    final snetTopStations = selectSnetSidebarTopStations(snetStations);
    if (snetTopStations.isNotEmpty) {
      summary.snetWindowEnd = _stationReplayActive
          ? _quakeProvider!.historyReplay.position
          : DateTime.now();
      summary.snetWindowStart = summary.snetWindowEnd!.subtract(
        const Duration(minutes: 10),
      );
      summary.snetTopStations = snetTopStations;
    } else {
      summary.snetTopStations = const [];
      summary.snetWindowStart = null;
      summary.snetWindowEnd = null;
    }

    final niedDetection = _stationReplayActive
        ? _replayStations.niedDetection
        : _latestDetectSnapshot;
    summary.niedDetect = NiedDetectSummary(
      stage: niedDetection.stage.name,
      weakCount: niedDetection.weakCount,
      detectedCount: niedDetection.detectedCount,
      strongCount: niedDetection.strongCount,
      maxShindo: niedDetection.maxShindo,
      visualGridCount: niedDetection.gridCells.length,
      detectedStations: niedDetection.detectedStations,
      visualAreas: _niedDetectVisualAreas(),
    );

    final lpgm = _stationReplayActive
        ? _replayStations.lpgm
        : _latestLpgmSnapshot;
    if (lpgm != null) {
      summary.lpgmTime = lpgm.dataTime;
      summary.lpgmMaxSva = lpgm.maxSva;
      summary.lpgmMaxClass = lpgm.maxClass;
      summary.lpgmTopStations = lpgm.topStations
          .map(
            (s) => LpgmTopStation(
              code: s.code,
              sva: s.sva,
              lpgmClass: s.lpgmClass,
            ),
          )
          .toList(growable: false);
    } else {
      summary.lpgmTopStations = const [];
      summary.lpgmMaxSva = null;
      summary.lpgmMaxClass = null;
      summary.lpgmTime = null;
    }

    widget.onStationDataChanged!(summary);
  }

  List<NiedDetectVisualArea> _niedDetectVisualAreas() {
    final cells = _stationReplayActive
        ? _replayStations.niedDetection.gridCells
        : _latestDetectSnapshot.gridCells;
    if (cells.isEmpty) return const [];

    final prefMax = <String, int>{};
    final activeStations = _displayNied
        .where((s) => s.isActive && s.level >= 0)
        .toList(growable: false);
    final buckets = <(int, int), List<NiedStation>>{};
    for (final station in activeStations) {
      final key = (
        station.coordinate.latitude.floor(),
        station.coordinate.longitude.floor(),
      );
      (buckets[key] ??= <NiedStation>[]).add(station);
    }

    Iterable<NiedStation> nearbyStations(LatLng center) sync* {
      final latBucket = center.latitude.floor();
      final lngBucket = center.longitude.floor();
      for (var lat = latBucket - 1; lat <= latBucket + 1; lat++) {
        for (var lng = lngBucket - 1; lng <= lngBucket + 1; lng++) {
          yield* buckets[(lat, lng)] ?? const <NiedStation>[];
        }
      }
    }

    void updatePref(String pref, int jmaShindo) {
      final name = pref.trim();
      if (name.isEmpty) return;
      final current = prefMax[name] ?? -1;
      if (jmaShindo > current) prefMax[name] = jmaShindo;
    }

    for (final cell in cells.values) {
      final jmaShindo = cell.level < 0
          ? -1
          : JpShindoScale.jmaIndexFromKanameishiLevel(cell.level);
      final prefs = <String>{};
      final nearby = nearbyStations(cell.center).toList(growable: false);
      for (final station in nearby) {
        if (_stationInNiedVisualCell(station, cell.center)) {
          prefs.add(
            station.prefecture.trim().isNotEmpty
                ? station.prefecture
                : station.code,
          );
        }
      }
      if (prefs.isEmpty) {
        NiedStation? nearest;
        var nearestDistance = double.infinity;
        for (final station in nearby) {
          final distance = _haversine(cell.center, station.coordinate);
          if (distance < nearestDistance) {
            nearestDistance = distance;
            nearest = station;
          }
        }
        if (nearest != null) {
          prefs.add(
            nearest.prefecture.trim().isNotEmpty
                ? nearest.prefecture
                : nearest.code,
          );
        }
      }
      for (final pref in prefs) {
        updatePref(pref, jmaShindo);
      }
    }

    final areas =
        prefMax.entries
            .map(
              (entry) =>
                  NiedDetectVisualArea(name: entry.key, jmaShindo: entry.value),
            )
            .toList(growable: false)
          ..sort((a, b) {
            final shindoCompare = b.jmaShindo.compareTo(a.jmaShindo);
            if (shindoCompare != 0) return shindoCompare;
            return a.name.compareTo(b.name);
          });
    return areas;
  }

  bool _stationInNiedVisualCell(NiedStation station, LatLng center) {
    const halfCell = 0.500001;
    return (station.coordinate.latitude - center.latitude).abs() <= halfCell &&
        (station.coordinate.longitude - center.longitude).abs() <= halfCell;
  }

  /// 鍒濆鍖?NIED 鏈嶅姟 (鍥剧墖鐩存帴鑾峰彇 鈫?瑙ｆ瀽 鈫?鍥惧眰)

  bool _niedBindingsInitialized = false;

  Future<void> _initNiedBindings() async {
    if (_niedBindingsInitialized) return;
    _niedBindingsInitialized = true;
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    var niedSource = prefs.getString('nied_data_source') ?? 'lmoni';
    if (niedSource == 'whews' && !_whewsNiedEnabled) {
      niedSource = 'lmoni';
      unawaited(prefs.setString('nied_data_source', niedSource));
    }
    _niedSource = niedSource;
    _useYahooSource = niedSource == 'yahoo';
    QuakeMapView.niedSourceNotifier.value = niedSource;
    if (niedSource == 'lmoni' || niedSource == 'kmoni') {
      NiedMonitorService().configureEndpoint(niedSource);
    }
    final replayConfig = _niedReplayConfigFromPrefs(prefs);
    QuakeMapView.niedReplayNotifier.value = replayConfig;
    NiedMonitorService().configureReplay(replayConfig);
    _yahooService.configureReplay(replayConfig);
    final sensitivity = prefs.getInt('shake_sensitivity') ?? 2;
    QuakeMapView.shakeSensitivityNotifier.value = sensitivity;
    _shakeDetection.setSensitivity(sensitivity);
    _niedSourceEstimationDriver.setSensitivity(sensitivity);
    _kmaService.setSensitivity(sensitivity);
    _pAlertService.setSensitivity(sensitivity);
    _hideGridOnEew = prefs.getBool('hide_grid_on_eew') ?? false;
    UiRuntimeFlags.hideGridOnEewNotifier.value = _hideGridOnEew;

    QuakeMapView.niedSourceNotifier.addListener(_onNiedSourceChanged);
    QuakeMapView.niedLiveRestoreNotifier.addListener(
      _onNiedLiveRestoreRequested,
    );
    QuakeMapView.niedReplayNotifier.addListener(_onNiedReplayChanged);
    QuakeMapView.shakeSensitivityNotifier.addListener(
      _onShakeSensitivityChanged,
    );

    _lmoniStationSub =
        (_nativeNiedPipeline
                ? _lmoniService.externalStationStream
                : _lmoniService.stationStream)
            .listen((stations) {
              if (!mounted || _usesYahooData || _usesArrayNied) return;
              if (_nativeNiedPipeline) {
                if (stations != null)
                  unawaited(
                    _niedPipeline.importStations(
                      ForegroundStationPayload.nied(stations),
                    ),
                  );
                return;
              }
              _acceptNiedStations(stations);
            });

    _yahooStationSub = _yahooService.stationStream.listen((stations) {
      if (!mounted || _nativeNiedPipeline || !_usesYahooData || _usesArrayNied)
        return;
      _acceptNiedStations(stations);
    });

    _shakeDetection.onNotification = (title, body) {
      debugPrint('ShakeDetection: $title - $body');
    };
    _shakeDetection.onFocusWindow = () {
      debugPrint('ShakeDetection: focus window requested');
    };
    _shakeDetection.onShakeDetected = (shindo) {
      if (_niedExclusiveGeneration != null) return;
      debugPrint('ShakeDetection: shindo $shindo detected');
      _onNiedShakeDetected(shindo);
    };
    _shakeDetection.onShakeExpired = () {
      if (_niedExclusiveGeneration != null) return;
      debugPrint('ShakeDetection: shake expired');
      _onNiedShakeExpired();
    };
    _shakeDetection.onDetectionSnapshotChanged = (snapshot) {
      if (_niedExclusiveGeneration != null) return;
      final oldStage = _latestDetectSnapshot.stage;
      _latestDetectSnapshot = snapshot;
      _captureStationFrame('nied');
      _syncActivityTimers();
      _emitStationSummary(changed: const {'detection'});
      _refreshNiedLayerIfNeeded(_niedStations);

      if (oldStage != snapshot.stage) {
        debugPrint(
          'NIED Detect: ${snapshot.stage.name} weak=${snapshot.weakCount} detected=${snapshot.detectedCount} strong=${snapshot.strongCount} max=${snapshot.maxShindo}',
        );
      }
      // SourceEventTracker's listenable rebuilds the estimated epicenter;
      // _niedLayerRevision already updates detection grids and station styles.
    };
    _shakeDetection.onEventDetectionChanged = (detection) {
      if (_niedExclusiveGeneration != null) return;
      _obsAutomationInputs.ingestEventDetection('nied', detection);
    };

    _kmaService.onShakeDetected = (maxShindo) {
      debugPrint('KMA ShakeDetection: shindo $maxShindo detected');
      _obsAutomationInputs.ingestLegacyNetworkDetection(
        network: 'kma',
        maxIntensity: maxShindo,
        observedAt: _kmaService.dataTimeNotifier.value ?? DateTime.now(),
      );
      _onKmaShakeDetected(maxShindo);
    };
    _kmaService.onShakeExpired = () {
      debugPrint('KMA ShakeDetection: shake expired');
      _obsAutomationInputs.endLegacyNetworkDetection(
        network: 'kma',
        observedAt: _kmaService.dataTimeNotifier.value ?? DateTime.now(),
      );
      _onKmaShakeExpired();
    };

    _cwaService.onShakeDetected = (maxShindo) {
      debugPrint('TREM ShakeDetection: shindo $maxShindo detected');
      _obsAutomationInputs.ingestLegacyNetworkDetection(
        network: 'trem',
        maxIntensity: maxShindo,
        observedAt: _cwaService.dataTimeNotifier.value ?? DateTime.now(),
      );
      _onTremShakeDetected(maxShindo);
    };
    _cwaService.onShakeExpired = () {
      debugPrint('TREM ShakeDetection: shake expired');
      _obsAutomationInputs.endLegacyNetworkDetection(
        network: 'trem',
        observedAt: _cwaService.dataTimeNotifier.value ?? DateTime.now(),
      );
      _onTremShakeExpired();
    };

    _pAlertService.onDetectionChanged = (snapshot) {
      if (!mounted ||
          !_pAlertEnabled ||
          BackgroundService().isAndroidConnectionHostedByForegroundService) {
        return;
      }
      _updatePAlertDetectionGrid(
        snapshot.gridCells.values.map(PAlertDetectionGridCell.fromDetection),
      );
      if (!_pAlertService.processingInBackground) {
        StationHistoryCapture.instance.publish(
          'palert',
          () => _pAlertService.historySnapshot(),
          source: 'palert',
        );
      }
    };
    _pAlertService.onShakeDetected = (maxShindo) {
      debugPrint('P-Alert ShakeDetection: shindo $maxShindo detected');
      _obsAutomationInputs.ingestLegacyNetworkDetection(
        network: 'palert',
        maxIntensity: maxShindo,
        observedAt: _pAlertService.dataTimeNotifier.value ?? DateTime.now(),
      );
      _onPAlertShakeDetected(maxShindo);
    };
    _pAlertService.onShakeExpired = () {
      debugPrint('P-Alert ShakeDetection: shake expired');
      _obsAutomationInputs.endLegacyNetworkDetection(
        network: 'palert',
        observedAt: _pAlertService.dataTimeNotifier.value ?? DateTime.now(),
      );
      _onPAlertShakeExpired();
    };
  }

  void _onNiedSourceChanged() {
    var newSource = QuakeMapView.niedSourceNotifier.value;
    if (newSource == 'whews' && !_whewsNiedEnabled) {
      QuakeMapView.niedSourceNotifier.value = 'lmoni';
      return;
    }
    final useYahoo = newSource == 'yahoo';
    if (newSource == _niedSource) return;

    _resetNiedDetectionState(detachStations: true);
    NiedMonitorService().setPhysicalLayersEnabled(false);
    _lmoniService.stop();
    NiedMonitorService().stop();
    _yahooService.stop();
    _whewsNiedService.stop();
    _jianNiedService.stop();
    _lastWhewsNiedDataTime = null;
    if (newSource == 'lmoni' || newSource == 'kmoni') {
      NiedMonitorService().configureEndpoint(newSource);
    }

    _niedSource = newSource;
    QuakeMapView.niedArrayFrameTimeNotifier.value = null;
    _useYahooSource = useYahoo;
    _niedStations = [];
    _whewsNiedStations = [];
    _lastWhewsNiedDataTime = null;
    _lastNiedLayerSignature = '';
    _syncNiedMonitorService();
    _notifyLayer(_niedLayerRevision);
    _emitStationSummary();
    debugPrint('NIED 数据源切换为: ${_niedSourceLabel(newSource)}');
  }

  void _onNiedLiveRestoreRequested() {
    if (!mounted) return;
    var source = QuakeMapView.niedSourceNotifier.value;
    if (source == 'whews' && !_whewsNiedEnabled) {
      source = 'lmoni';
      QuakeMapView.niedSourceNotifier.value = source;
    }

    _resetNiedDetectionState(detachStations: true);
    NiedMonitorService().setPhysicalLayersEnabled(false);
    NiedBackgroundWorker.instance.stop();
    _lmoniService.stop();
    NiedMonitorService().stop();
    _yahooService.stop();
    _whewsNiedService.stop();
    _jianNiedService.stop();
    _lastWhewsNiedDataTime = null;
    _niedGridCellCenters.clear();
    _niedStations = const [];
    _whewsNiedStations = [];
    _lastNiedLayerSignature = '';
    Kotoho7JsReceiverBridge.clearSessions();
    unawaited(Kotoho7JsReceiverBridge.disposePersistentRuntime());
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
    if (source == 'lmoni' || source == 'kmoni') {
      NiedMonitorService().configureEndpoint(source);
    }
    _niedSource = source;
    QuakeMapView.niedArrayFrameTimeNotifier.value = null;
    _useYahooSource = source == 'yahoo';
    _syncNiedMonitorService();
    _notifyLayer(_niedLayerRevision);
    _emitStationSummary();
    debugPrint(
      '[NIED] live source restored after GIF inject: ${_niedSourceLabel(source)}',
    );
  }

  String _niedSourceLabel(String source) {
    switch (source) {
      case 'yahoo':
        return 'Yahoo CDN JSON';
      case 'kmoni':
        return 'KMONI GIF';
      case 'whews':
        return 'WHEWS API';
      case 'jian':
        return 'Jian Kmoni';
      default:
        return 'Lmoni GIF';
    }
  }

  void _onNiedReplayChanged() {
    _checkNiedAuthorityEligibility();
    if (_nativeNiedPipeline) {
      _resetNiedDetectionState(detachStations: true);
      _syncNiedMonitorService();
      return;
    }
    final config = QuakeMapView.niedReplayNotifier.value;
    NiedMonitorService().configureReplay(config);
    _yahooService.configureReplay(config);
    if (_niedSource == 'lmoni' || _niedSource == 'kmoni') {
      _lmoniService.stop();
      _lmoniService.start();
    }
    _resetNiedDetectionState(detachStations: false);
  }

  void _onShakeSensitivityChanged() {
    final sensitivity = QuakeMapView.shakeSensitivityNotifier.value;
    if (_nativeNiedPipeline) _niedPipeline.setSensitivity(sensitivity);
    _shakeDetection.setSensitivity(sensitivity);
    _niedSourceEstimationDriver.setSensitivity(sensitivity);
    _kmaService.setSensitivity(sensitivity);
    _pAlertService.setSensitivity(sensitivity);
    BackgroundService().updatePAlertDetectionSensitivity(sensitivity);
  }

  NiedReplayConfig _niedReplayConfigFromPrefs(SharedPreferences prefs) {
    final enabled = prefs.getBool('nied_replay_enabled') ?? false;
    final startText = prefs.getString('nied_replay_start_jst') ?? '';
    final startJst = _parseNiedReplayTime(startText);
    final stepSeconds = prefs.getInt('nied_replay_step_seconds') ?? 1;
    if (!enabled || startJst == null) {
      return const NiedReplayConfig.disabled();
    }
    return NiedReplayConfig(
      enabled: true,
      startJst: startJst,
      stepSeconds: stepSeconds,
    );
  }

  DateTime? _parseNiedReplayTime(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return null;
    final normalized = trimmed.replaceAll('/', '-').replaceFirst(' ', 'T');
    try {
      return DateTime.parse(normalized);
    } catch (_) {
      return null;
    }
  }

  /// 鍒濆鍖?S-net 鏈嶅姟
  ///
  /// 璁剧疆鏁版嵁鏇存柊鍥炶皟骞跺惎鍔ㄥ畾鏈熺洃娴嬨€?
  Future<void> _onWhewsNiedFrame(WhewsStationFrame frame) async {
    if (_nativeNiedPipeline) return;
    if (!mounted ||
        !_usesArrayNied ||
        frame.source != _niedSource ||
        !_niedMonitorEnabled)
      return;
    if (frame.source == 'jian' &&
        frame.coordinates.isNotEmpty &&
        (frame.codes.length != frame.coordinates.length ||
            frame.names.length != frame.coordinates.length ||
            frame.regions.length != frame.coordinates.length ||
            frame.stationTypes.length != frame.coordinates.length ||
            frame.codes.any((code) => code.trim().isEmpty))) {
      return;
    }
    final serial = ++_whewsNiedFrameSerial;
    final now = DateTime.now();
    if (!_matchesNiedCoordinates(_whewsNiedStations, frame.coordinates)) {
      if (frame.coordinates.isNotEmpty) {
        try {
          await loadWhewsNiedPrefectures();
        } catch (error) {
          debugPrint(
            'WHEWS NIED prefecture map unavailable: ${error.runtimeType}',
          );
        }
        if (!mounted ||
            !_usesArrayNied ||
            frame.source != _niedSource ||
            !_niedMonitorEnabled ||
            serial != _whewsNiedFrameSerial) {
          return;
        }
      }
      _resetNiedDetectionState(detachStations: true);
      _lastWhewsNiedDataTime = null;
      _whewsNiedStations = buildWhewsNiedStations(
        frame.coordinates,
        source: frame.source,
        codes: frame.codes,
        names: frame.names,
        regions: frame.regions,
        stationTypes: frame.stationTypes,
      );
    }
    if (!_niedArrayObservations.apply(frame, receivedAt: now)) {
      // Existing path for platforms whose native backend is not yet shipped.
      _applyWhewsNiedFrameGap(frame.dataTime);
      for (var index = 0; index < _whewsNiedStations.length; index++) {
        final raw = frame.values[index];
        final station = _whewsNiedStations[index];
        station
          ..lastUpdate = frame.dataTime
          ..lastDataTime = frame.dataTime
          ..lastReceivedAt = now;
        if (whewsNiedSnetValueIsValid(raw)) {
          station.updateFromContinuousShindo(raw);
        } else {
          station.updateFromContinuousShindo(null);
        }
        if (frame.pga.length == _whewsNiedStations.length) {
          station.updateGifObservation(
            NiedGifObservation(
              layer: NiedGifLayer.peakAcceleration,
              pga: frame.pga[index],
            ),
          );
        } else {
          station.clearGifObservation(
            NiedGifLayer.peakAcceleration,
            qualityFlag: 'whews_missing_or_invalid',
          );
        }
        if (frame.pgv.length == _whewsNiedStations.length) {
          station.updateGifObservation(
            NiedGifObservation(
              layer: NiedGifLayer.peakVelocity,
              pgv: frame.pgv[index],
            ),
          );
        } else {
          station.clearGifObservation(
            NiedGifLayer.peakVelocity,
            qualityFlag: 'whews_missing_or_invalid',
          );
        }
      }
    }
    QuakeMapView.niedArrayFrameTimeNotifier.value = frame.dataTime;
    if (frame.originalJson != null) {
      StationHistoryCapture.instance.restoreOriginal(
        '${frame.source}.nied',
        frame.originalJson!,
      );
    }
    _acceptNiedStations(_whewsNiedStations);
  }

  void _applyWhewsNiedFrameGap(DateTime dataTime) {
    final previous = _lastWhewsNiedDataTime;
    _lastWhewsNiedDataTime = dataTime;
    if (previous == null) return;

    final diffMs = dataTime.difference(previous).inMilliseconds;
    if (diffMs <= 1000) return;

    var missingFrames = (diffMs / 1000).round() - 1;
    if (missingFrames <= 0) return;
    if (missingFrames > NiedStation.maxExpireSeconds) {
      missingFrames = NiedStation.maxExpireSeconds;
    }

    final noData = List<int>.filled(missingFrames, -1);
    final stale = diffMs > 10000;
    for (final station in _whewsNiedStations) {
      station.recentLevel.insertAll(0, noData);
      if (station.recentLevel.length > NiedStation.maxExpireSeconds) {
        station.recentLevel = station.recentLevel.sublist(
          0,
          NiedStation.maxExpireSeconds,
        );
      }
      if (stale) station.isActive = false;
    }
  }

  void _onWhewsSnetFrame(WhewsStationFrame frame, {bool live = true}) {
    if (!mounted ||
        !_usesArraySnet ||
        frame.source != _snetSource ||
        !_snetEnabled)
      return;
    if (!_matchesSnetCoordinates(_whewsSnetStations, frame.coordinates)) {
      _whewsSnetStations = List.generate(frame.coordinates.length, (index) {
        return SnetStation(
          code: frame.codes.length == frame.coordinates.length
              ? frame.codes[index]
              : 'WHEWS-SNET-${index + 1}',
          name: frame.codes.length == frame.coordinates.length
              ? frame.codes[index]
              : 'WHEWS-SNET-${index + 1}',
          coordinate: frame.coordinates[index],
          depth: 0,
          network: frame.source == 'jian' ? 'Jian' : 'WHEWS',
          type: 'velocity',
        );
      });
    }
    for (var index = 0; index < _whewsSnetStations.length; index++) {
      final raw = frame.values[index];
      final valid = whewsNiedSnetValueIsValid(raw);
      final station = _whewsSnetStations[index];
      station
        ..shindo = valid ? raw : -3.0
        ..intensity = valid ? raw : null
        ..level = valid ? ShindoColorUtil.shindoToRawLevel(raw) : -1
        ..isActive = valid
        ..lastUpdate = frame.dataTime;
    }
    if (live) _ingestSnetAutomationStations(_whewsSnetStations);
    final signature = _snetLayerSignature(_whewsSnetStations);
    if (frame.originalJson != null) {
      StationHistoryCapture.instance.restoreOriginal(
        '${frame.source}.snet',
        frame.originalJson!,
      );
    }
    _captureStationFrame('snet');
    if (signature != _lastSnetLayerSignature) {
      _lastSnetLayerSignature = signature;
      _notifyLayer(_snetLayerRevision);
    }
    _emitStationSummary(changed: const {'snet'});
  }

  void _onWhewsKmaFrame(WhewsStationFrame frame) {
    if (!mounted ||
        !_usesArrayKma ||
        frame.source != _kmaSource ||
        !_kmaPewsEnabled)
      return;
    if (frame.coordinates.isEmpty) {
      _kmaService.resetRealtimeState();
      _clearKmaDisplayState();
      _captureStationFrame('kma');
      return;
    }
    _kmaService.ingestExternalFrame(
      timestamp: frame.dataTime,
      coordinates: frame.coordinates,
      values: frame.values,
    );
    if (_kmaService.dataTimeNotifier.value != frame.dataTime) return;
    if (frame.originalJson != null) {
      StationHistoryCapture.instance.restoreOriginal(
        '${frame.source}.kma',
        frame.originalJson!,
      );
    }
    _kmaStations = _kmaService.stations;
    _captureStationFrame('kma');
  }

  bool _matchesNiedCoordinates(
    List<NiedStation> stations,
    List<LatLng> coordinates,
  ) {
    if (stations.length != coordinates.length) return false;
    for (var i = 0; i < stations.length; i++) {
      if (stations[i].coordinate != coordinates[i]) return false;
    }
    return true;
  }

  bool _matchesSnetCoordinates(
    List<SnetStation> stations,
    List<LatLng> coordinates,
  ) {
    if (stations.length != coordinates.length) return false;
    for (var i = 0; i < stations.length; i++) {
      if (stations[i].coordinate != coordinates[i]) return false;
    }
    return true;
  }

  Future<void> _initSnet() async {
    if (!_snetEnabled || _usesArraySnet) return;
    _snetService.onDataUpdated = (stations) {
      if (!mounted || !_snetEnabled || _usesArraySnet) return;
      _ingestSnetAutomationStations(stations);
      _captureStationFrame('snet');
      _emitStationSummary(changed: const {'snet'});
      final signature = _snetLayerSignature(stations);
      if (signature == _lastSnetLayerSignature) return;
      _lastSnetLayerSignature = signature;
      _notifyLayer(_snetLayerRevision);
    };
    await _snetService.fetchLatestData();
    if (!mounted || !_snetEnabled || _usesArraySnet) {
      _snetService.stopMonitoring();
      return;
    }
    if (mounted) {
      final signature = _snetLayerSignature(_snetService.stations);
      if (signature != _lastSnetLayerSignature) {
        _lastSnetLayerSignature = signature;
        _notifyLayer(_snetLayerRevision);
      }
    }
    _startSnetMonitoring();
  }

  Future<void> _initLpgmMonitor() async {
    await _lpgmService.start(interval: _lpgmPollingInterval);
    // The service is stopped and restarted across app background transitions,
    // but its broadcast stream subscription should remain singleton-owned by
    // this map widget. Reusing the existing subscription prevents duplicate
    // station-summary emissions after repeated foreground/background cycles.
    if (!mounted || !_niedLpgmEnabled || _lpgmSnapshotSubscription != null) {
      return;
    }
    _lpgmSnapshotSubscription = _lpgmService.snapshotStream.listen((snapshot) {
      _latestLpgmSnapshot = snapshot;
      _captureStationFrame('lpgm');
      _emitStationSummary(changed: const {'lpgm'});
      if (snapshot.maxClass >= 1) {
        debugPrint(
          '[LPGM] maxClass=${snapshot.maxClass} maxSva=${snapshot.maxSva.toStringAsFixed(3)} top=${snapshot.topStations.map((e) => '${e.code}:${e.sva.toStringAsFixed(3)}').join(', ')}',
        );
      }
    });
  }

  Duration get _lpgmPollingInterval {
    if (kIsWeb) return const Duration(seconds: 1);
    return switch (defaultTargetPlatform) {
      TargetPlatform.android ||
      TargetPlatform.iOS => const Duration(seconds: 15),
      _ => const Duration(seconds: 1),
    };
  }

  /// 启动 S-net 定期监测
  ///
  /// 姣?15 绉掕幏鍙栦竴娆℃渶鏂版暟鎹€?
  void _startSnetMonitoring() {
    _snetService.startMonitoring(intervalSeconds: 15);
  }

  /// 閲婃斁璧勬簮
  ///
  /// 鍙栨秷璁㈤槄骞跺仠姝㈡墍鏈夌洃娴嬫湇鍔°€?  @override
  void dispose() {
    _releaseNiedAuthority(repaint: false, clearCatalogue: true, reason: 'RQ/niedAuthority.release.dispose');
    _displayExpiryLifecycle?.dispose();
    seismicMapScope.removeListener(_onSeismicMapScope);
    widget.weatherPlayback?.removeListener(_onWeatherPlaybackChanged);
    final previous = _previousWeatherPlayback;
    _previousWeatherPlayback = null;
    _evictWeatherPlaybackCloud(previous);
    _stationSummaryCoalesceTimer?.cancel();
    _stationSummaryCoalesceTimer = null;
    _stationSummaryWorker?.dispose();
    _stationSummaryInFlight = false;
    _stationSummaryPendingAll = false;
    _stationSummaryPendingChanged = null;
    if (NiedRealtimePipeline.supported) _niedPipeline.dispose();
    if (FdsnRealtimePipeline.supported) _fdsnPipeline.dispose();
    _niedArrayObservations.dispose();
    _providerBindings.dispose();
    _overlayServiceSync.invalidateAll();
    EventAnimationClock.instance.blink2Fps.removeListener(_tickBlinkFromClock);
    _blinkClockLease?.dispose();
    _blinkClockLease = null;
    EventAnimationClock.instance.second1Fps.removeListener(_syncWaveAutoZoom);
    _waveAutoZoomClockLease?.dispose();
    _stopNiedWaveClock();
    _waveTick.dispose();
    _kmaStationSubscription?.cancel();
    _whewsNiedSubscription?.cancel();
    _whewsSnetSubscription?.cancel();
    _whewsKmaSubscription?.cancel();
    _jianNiedSubscription?.cancel();
    _jianSnetSubscription?.cancel();
    _jianKmaSubscription?.cancel();
    _foregroundStationSubscription?.cancel();
    _whewsNiedService.stateNotifier.removeListener(_onWhewsNiedStateChanged);
    _whewsSnetService.stateNotifier.removeListener(_onWhewsSnetStateChanged);
    _whewsKmaService.stateNotifier.removeListener(_onWhewsKmaStateChanged);
    _jianNiedService.stateNotifier.removeListener(_onJianNiedStateChanged);
    _jianSnetService.stateNotifier.removeListener(_onJianSnetStateChanged);
    _jianKmaService.stateNotifier.removeListener(_onJianKmaStateChanged);
    _cwaStationSubscription?.cancel();
    _lmoniStationSub?.cancel();
    _yahooStationSub?.cancel();
    QuakeMapView.niedSourceNotifier.removeListener(_onNiedSourceChanged);
    QuakeMapView.niedLiveRestoreNotifier.removeListener(
      _onNiedLiveRestoreRequested,
    );
    QuakeMapView.niedReplayNotifier.removeListener(_onNiedReplayChanged);
    QuakeMapView.shakeSensitivityNotifier.removeListener(
      _onShakeSensitivityChanged,
    );
    QuakeMapView.fdsnStationLimitNotifier.removeListener(
      _onFdsnStationLimitChanged,
    );
    QuakeMapView.tremStationEnabledNotifier.removeListener(
      _onTremStationEnabledChanged,
    );
    QuakeMapView.displayShindo0Notifier.removeListener(
      _onDisplayShindo0Changed,
    );
    QuakeMapView.kmaIntensityHoldNotifier.removeListener(
      _onKmaIntensityHoldChanged,
    );
    QuakeMapView.wolfxSeisJsEnabledNotifier.removeListener(
      _onWolfxSeisJsEnabledChanged,
    );
    QuakeMapView.kmaPewsEnabledNotifier.removeListener(
      _onKmaPewsEnabledChanged,
    );
    QuakeMapView.kmaSourceNotifier.removeListener(_onKmaSourceChanged);
    QuakeMapView.pAlertEnabledNotifier.removeListener(_onPAlertEnabledChanged);
    QuakeMapView.niedMonitorEnabledNotifier.removeListener(
      _onNiedMonitorEnabledChanged,
    );
    QuakeMapView.niedLpgmEnabledNotifier.removeListener(
      _onNiedLpgmEnabledChanged,
    );
    QuakeMapView.snetEnabledNotifier.removeListener(_onSnetEnabledChanged);
    QuakeMapView.snetSourceNotifier.removeListener(_onSnetSourceChanged);
    QuakeMapView.fdsnSeedLinkEnabledNotifier.removeListener(
      _onFdsnSeedLinkEnabledChanged,
    );
    QuakeMapView.whewsNiedEnabledNotifier.removeListener(
      _onWhewsNiedEnabledChanged,
    );
    QuakeMapView.whewsSnetEnabledNotifier.removeListener(
      _onWhewsSnetEnabledChanged,
    );
    QuakeMapView.whewsKmaEnabledNotifier.removeListener(
      _onWhewsKmaEnabledChanged,
    );
    LocationService().positionListenable.removeListener(_onUserLocationChanged);
    ReplaySourceEstimation.instance.removeListener(_onReplaySourceChanged);
    _sourceDisplay.dispose();
    StationEventTracker.instance.currentNiedEvent.removeListener(
      _onNiedSourceEventChanged,
    );
    _niedSourceEstimationDriver.dispose();
    _pAlertSourceDriver.dispose();
    UiRuntimeFlags.hideGridOnEewNotifier.removeListener(
      _onHideGridOnEewChanged,
    );
    _kmaService.disconnect();
    _cwaService.stop();
    _pAlertStationSubscription?.cancel();
    _pAlertService.stop();
    _seisjsSubscription?.cancel();
    _lpgmSnapshotSubscription?.cancel();
    _seisjsService.disconnect();
    _preferredEventFocusTimer?.cancel();
    _preferredEventFocusTimer = null;
    _preferredInfoFillRevision.dispose();
    _stopFdsnServices(clearStations: true);
    _fanRadarSubscription?.cancel();
    _precipitationSubscription?.cancel();
    _precipitationService.stop(clear: false);
    _fanRadarService.stop(clear: false);
    _jmaSatelliteCloudSubscription?.cancel();
    _nsmcSatelliteCloudSubscription?.cancel();
    _nsmcSatelliteCloudService.stop(clear: false);
    _jmaSatelliteCloudService.stop(clear: false);
    _jmaRadarSubscription?.cancel();
    _jmaRadarService.stop(clear: false);
    _fanSatelliteCloudSubscription?.cancel();
    _fanSatelliteCloudService.stop(clear: false);
    _shakeDetection.onEventDetectionChanged = null;
    _shakeDetection.reset(
      clearStationState: true,
      clearStationValues: true,
      detachStations: true,
      emitSnapshot: false,
    );
    _lmoniService.stop();
    NiedMonitorService().stop();
    _yahooService.stop();
    // SnetService is a process-wide singleton; stop monitoring instead of
    // permanently closing its StreamController / http.Client on map unmount.
    _snetService.onDataUpdated = null;
    _snetService.stopMonitoring();
    _whewsNiedService.dispose();
    _whewsSnetService.dispose();
    _whewsKmaService.dispose();
    _jianNiedService.dispose();
    _jianSnetService.dispose();
    _jianKmaService.dispose();
    _lpgmService.stop();
    NiedBackgroundWorker.instance.stop();
    _volcanoMapService.onSitesUpdated = null;
    _volcanoMapService.stop();
    _replayStations.dispose();
    _niedLayerRevision.dispose();
    _kmaLayerRevision.dispose();
    _cwaLayerRevision.dispose();
    _pAlertLayerRevision.dispose();
    _seisJsLayerRevision.dispose();
    _snetLayerRevision.dispose();
    _fdsnLayerRevision.dispose();
    _fanRadarLayerRevision.dispose();
    _precipitationLayerRevision.dispose();
    _jmaRadarLayerRevision.dispose();
    _jmaSatelliteCloudLayerRevision.dispose();
    _nsmcSatelliteCloudLayerRevision.dispose();
    _fanSatelliteCloudLayerRevision.dispose();
    _blinkNotifier.dispose();
    _selectedWeatherAlert.dispose();
    _cancelStaggeredStartupTimers();
    _backgroundMapGraphics.dispose();
    _tileResetController.close();
    super.dispose();
  }

  /// 构建地图视图
  ///
  /// 鎸夊浘灞傞『搴忓彔鍔犳樉绀哄悇鏁版嵁灞傘€?  @override
  Widget build(BuildContext context) {
    // Subscribe only to instance changes. A parent can replace either
    // provider while reusing exactly the same map widget and GlobalKey.
    context.select<QuakeProvider, QuakeProvider>((provider) => provider);
    context.select<MapStateProvider, MapStateProvider>((state) => state);
    _buildCount++;
    return Stack(
      children: [
        Container(
          color: const Color(0xFF152238),
          child: Selector<MapStateProvider, ({String tileKey, String tileUrl})>(
            selector: (context, mapState) => _baseTileState(mapState),
            builder: (context, tileState, child) {
              final keepBasemapGraphics = _backgroundMapGraphics.retained;
              final vectorBasemap =
                  tileState.tileKey == MapConfig.vectorBasemapKey ||
                  tileState.tileUrl.isEmpty;
              final mapboxBase =
                  tileState.tileKey == MapConfig.mapboxEewceDarkKey &&
                  MapConfig.hasMapboxAccessToken;
              final overlayTree = _buildMapOverlayTree(
                context,
                keepBasemapGraphics: keepBasemapGraphics,
                vectorBasemap: vectorBasemap,
              );
               final options = MapOptions(
                        backgroundColor: const Color(0xFF152238),
                        initialCenter: context
                            .read<MapStateProvider>()
                            .defaultCenter,
                        initialZoom: context
                            .read<MapStateProvider>()
                            .defaultZoom,
                        initialRotation: 0,
                        maxZoom: 18.0,
                        minZoom: 3.0,
                        // 某些 Android 设备在快速双指缩放时会产生包含 NaN
                        // 坐标的瞬时相机更新。约束会在 flutter_map 提交更新前
                        // 丢弃该帧，保留上一帧有效相机，避免瓦片投影异常。
                        cameraConstraint: const FiniteCameraConstraint(),
                        interactionOptions: InteractionOptions(
                          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                          cursorKeyboardRotationOptions:
                              CursorKeyboardRotationOptions.disabled(),
                          keyboardOptions: const KeyboardOptions(
                            enableQERotating: false,
                          ),
                        ),
                        onMapEvent: _handleMapEvent,
                        onTap: (tapPosition, latLng) async {
                          // 0. 关闭防穿透：刚点击关闭按钮 350ms 内忽略地图穿透事件
                          if (_popupClosedAt != null &&
                              DateTime.now()
                                      .difference(_popupClosedAt!)
                                      .inMilliseconds <
                                  350) {
                            return;
                          }

                          // 气象预警图层点击命中测试
                          // 必须从 MapOptions.onTap 处理，避免 FlutterMap 手势竞技场抢占
                          final mapState = context.read<MapStateProvider>();
                          if (!mapState.isOverlayEnabled('weatherAlertLayer'))
                            return;
                          final alerts = ChinaWeatherAlertMapService
                              .alertItemsNotifier
                              .value;
                          if (alerts.isEmpty) return;
                          final overlayContext =
                              _mapOverlayTreeKey.currentContext;
                          final camera =
                              (overlayContext == null
                                  ? null
                                  : MapInheritedModel.readCamera(
                                      overlayContext,
                                    )) ??
                              widget.mapController.camera;
                          final offset = tapPosition.relative ?? Offset.zero;

                          // 检查是否点击在当前打开的弹窗卡片矩形区域内
                          final currentSelectedAlert =
                              _selectedWeatherAlert.value;
                          final cardRect =
                              WeatherAlertMapLayer.getPopupCardRect(
                                currentSelectedAlert,
                                camera,
                              );
                          if (cardRect != null &&
                              cardRect.inflate(4.0).contains(offset)) {
                            return; // 弹窗卡片内点击直接拦截
                          }

                          final layer = _weatherAlertLayerKey.currentState;
                          if (layer == null) return;
                          final revision = ++_weatherAlertPickRevision;
                          final hit = await layer.pick(offset, camera);
                          if (!mounted ||
                              revision != _weatherAlertPickRevision ||
                              !identical(layer, _weatherAlertLayerKey.currentState)) {
                            return;
                          }
                          if (hit != null) {
                            if (hit.id != _selectedWeatherAlert.value?.id) {
                              _selectedWeatherAlert.value = hit;
                            }
                          } else if (_selectedWeatherAlert.value != null) {
                            _selectedWeatherAlert.value = null;
                          }
                        },
                      );
               if (vectorBasemap && _directGpuSupported && !_directGpuFailed) {
                 return ExcludeSemantics(
                   child: DirectMapLibreHost(
                     controller: widget.mapController as MapControllerImpl,
                     options: options,
                     child: VectorBasemapLayer(
                       retainGraphics: keepBasemapGraphics,
                       overlayChild: overlayTree,
                       directNativeHost: true,
                       onDirectGpuUnavailable: () {
                         if (mounted && !_directGpuFailed) {
                           setState(() => _directGpuFailed = true);
                         }
                       },
                     ),
                   ),
                 );
               }
              return Stack(
                fit: StackFit.expand,
                children: [
                  ExcludeSemantics(
                    child: FlutterMap(
                      mapController: widget.mapController,
                      options: options,

                      children: [
                        if (vectorBasemap)
                          VectorBasemapLayer(
                            retainGraphics: keepBasemapGraphics,
                            preferCpuCanvas: true,
                            overlayChild: overlayTree,
                          )
                        else ...[
                          if (keepBasemapGraphics)
                            TileLayer(
                              key: ValueKey(tileState.tileKey),
                              urlTemplate: tileState.tileUrl,
                              subdomains: MapConfig.subdomainsByKey(
                                tileState.tileKey,
                              ),
                              userAgentPackageName: 'flutterrhythmquake/1.0',
                              tileProvider: _basemapTileProvider,
                              tileDimension: mapboxBase ? 512 : 256,
                              maxNativeZoom: MapConfig.maxNativeZoomByKey(
                                tileState.tileKey,
                              ),
                              zoomOffset: mapboxBase ? -1 : 0,
                              tms: MapConfig.isTmsTileKey(tileState.tileKey),
                              panBuffer:
                                  MapConfig.isJianTileKey(tileState.tileKey)
                                  ? 0
                                  : 1,
                              keepBuffer: 4,
                              evictErrorTileStrategy:
                                  EvictErrorTileStrategy.dispose,
                              reset: _tileResetController.stream,
                              errorTileCallback: _handleTileLoadError,
                              tileDisplay: const TileDisplay.instantaneous(),
                            ),
                          if (keepBasemapGraphics &&
                              tileState.tileKey ==
                                  MapConfig.jianSatelliteRoadsKey)
                            TileLayer(
                              key: const ValueKey('jianTransportation'),
                              urlTemplate: MapConfig.jianTransportation,
                              userAgentPackageName: 'flutterrhythmquake/1.0',
                              tileProvider: _basemapTileProvider,
                              maxNativeZoom:
                                  MapConfig.jianTransportationMaxNativeZoom,
                              panBuffer: 0,
                              keepBuffer: 4,
                              evictErrorTileStrategy:
                                  EvictErrorTileStrategy.dispose,
                              reset: _tileResetController.stream,
                              errorTileCallback: _handleTileLoadError,
                              tileDisplay: const TileDisplay.instantaneous(),
                            ),
                          overlayTree,
                        ],
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        // NIED 回放状态叠加层
        if (!widget.weatherOnly) _buildReplayOverlay(),
      ],
    );
  }

  Widget _buildMapOverlayTree(
    BuildContext context, {
    required bool keepBasemapGraphics,
    required bool vectorBasemap,
  }) {
    return KeyedSubtree(
      key: _mapOverlayTreeKey,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (widget.weatherOnly && widget.weatherMapVisible)
            Selector<MapStateProvider, bool>(
              selector: (context, mapState) =>
                  mapState.isOverlayEnabled(globalTemperatureLayerKey),
              builder: (context, enabled, child) => enabled
                  ? const GlobalTemperatureLayer()
                  : const SizedBox.shrink(),
            ),
          if (keepBasemapGraphics && vectorBasemap)
            const VectorBasemapLabels()
          else
            const SizedBox.shrink(),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('windLayer'),
            builder: (context, enabled, child) =>
                enabled ? const GfsWindLayer() : const SizedBox.shrink(),
          ),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('jmaSatelliteCloudLayer'),
            builder: (context, visible, child) {
              if (!visible) return const SizedBox.shrink();
              return ValueListenableBuilder<int>(
                valueListenable: _jmaSatelliteCloudLayerRevision,
                builder: (context, revision, child) {
                  return JmaSatelliteCloudLayer(
                    frame: _weatherDisplayFrame(
                      'jmaSatelliteCloudLayer',
                      _latestJmaSatelliteCloudFrame,
                    ),
                    tileProvider: _jmaSatelliteTileProvider,
                    reset: _tileResetController.stream,
                    errorTileCallback: _handleTileLoadError,
                  );
                },
              );
            },
          ),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('nsmcSatelliteCloudLayer'),
            builder: (context, visible, child) {
              if (!visible) return const SizedBox.shrink();
              return ValueListenableBuilder<int>(
                valueListenable: _nsmcSatelliteCloudLayerRevision,
                builder: (context, revision, child) {
                  return NsmcSatelliteCloudLayer(
                    frame: _weatherDisplayFrame(
                      'nsmcSatelliteCloudLayer',
                      _latestNsmcSatelliteCloudFrame,
                    ),
                  );
                },
              );
            },
          ),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('jmaRadarLayer'),
            builder: (context, visible, child) {
              if (!visible) return const SizedBox.shrink();
              return ValueListenableBuilder<int>(
                valueListenable: _jmaRadarLayerRevision,
                builder: (context, revision, child) {
                  return RuntimePaintGate(
                    mapOnly: false,
                    hideWhen: ProbePainting.withoutRadar,
                    child: JmaRadarLayer(
                      frame: _weatherDisplayFrame(
                        'jmaRadarLayer',
                        _latestJmaRadarFrame,
                      ),
                      tileProvider: _jmaRadarTileProvider,
                      reset: _tileResetController.stream,
                      errorTileCallback: _handleTileLoadError,
                    ),
                  );
                },
              );
            },
          ),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('radarChinaLayer'),
            builder: (context, visible, child) {
              if (!visible) return const SizedBox.shrink();
              return ValueListenableBuilder<int>(
                valueListenable: _fanRadarLayerRevision,
                builder: (context, revision, child) {
                  return RuntimePaintGate(
                    mapOnly: false,
                    hideWhen: ProbePainting.withoutRadar,
                    child: FanRadarLayer(
                      frame: _weatherDisplayFrame(
                        'radarChinaLayer',
                        _latestFanRadarFrame,
                      ),
                    ),
                  );
                },
              );
            },
          ),
          Selector<MapStateProvider, (bool, bool)>(
            selector: (context, mapState) => (
              mapState.isOverlayEnabled('precipitationChinaLayer'),
              widget.weatherOnly &&
                  widget.weatherMapVisible &&
                  mapState.mobileWeatherPrecipitationStations,
            ),
            builder: (context, layers, child) {
              if (!layers.$1) return const SizedBox.shrink();
              return ValueListenableBuilder<int>(
                valueListenable: _precipitationLayerRevision,
                builder: (context, revision, child) {
                  final frame = _weatherDisplayFrame(
                    'precipitationChinaLayer',
                    _latestPrecipitationFrame,
                  );
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      FanRadarLayer(frame: frame),
                      if (layers.$2 && frame != null)
                        PrecipitationStationsLayer(time: frame.time),
                    ],
                  );
                },
              );
            },
          ),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('satelliteCloudLayer'),
            builder: (context, visible, child) {
              if (!visible) return const SizedBox.shrink();
              return ValueListenableBuilder<int>(
                valueListenable: _fanSatelliteCloudLayerRevision,
                builder: (context, revision, child) {
                  return FanSatelliteCloudLayer(
                    frame: _latestFanSatelliteCloudFrame,
                  );
                },
              );
            },
          ),
          Selector<MapStateProvider, bool>(
            selector: (context, mapState) =>
                mapState.isOverlayEnabled('typhoonLayer'),
            builder: (context, visible, child) {
              if (!visible) return const SizedBox.shrink();
              final provider = context.read<QuakeProvider>();
              return ValueListenableBuilder<int>(
                valueListenable: provider.typhoonListenable,
                builder: (context, _, child) {
                  return RuntimePaintGate(
                    mapOnly: false,
                    hideWhen: ProbePainting.withoutTyphoon,
                    child: TyphoonLayer(typhoons: provider.activeTyphoons),
                  );
                },
              );
            },
          ),
          _buildWeatherStationLayer(),
          if (widget.weatherOnly) const UserLocationLayer(),
          if (!widget.weatherOnly) ...[
            _buildUnifiedIntensityLayerStack(),
            Selector<MapStateProvider, bool>(
              selector: (context, mapState) =>
                  mapState.isOverlayEnabled('cnFault'),
              builder: (context, visible, child) =>
                  visible ? const ChinaFaultLayer() : const SizedBox.shrink(),
            ),
            Selector<MapStateProvider, bool>(
              selector: (context, mapState) =>
                  mapState.isOverlayEnabled('jpFault'),
              builder: (context, visible, child) =>
                  visible ? const JapanFaultLayer() : const SizedBox.shrink(),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              additionalHideWhen: ProbePainting.withoutNiedStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildNiedStationLayer(),
              ),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              additionalHideWhen: ProbePainting.withoutKmaStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildKmaStationLayer(),
              ),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildCwaStationLayer(),
              ),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildPAlertStationLayer(),
              ),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildSeisJsStationLayer(),
              ),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              additionalHideWhen: ProbePainting.withoutSnetStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildSnetStationLayer(),
              ),
            ),
            RuntimePaintGate(
              mapOnly: false,
              hideWhen: ProbePainting.withoutStations,
              child: _seismicScopeGate(
                (scope) => scope.showsStations,
                _buildFdsnStationLayer(),
              ),
            ),
            Selector<QuakeProvider, (UsgsShakeMapFrame?, String?)>(
              selector: (context, provider) =>
                  (provider.shakeMapFrame, provider.usgsShakeMap.status),
              builder: (context, value, child) => _seismicScopeGate(
                (scope) => scope.showsInformation,
                UsgsShakeMapLayer(
                  frame: value.$1,
                  status: value.$2,
                  showLegend: false,
                ),
              ),
            ),
            Selector<QuakeProvider, (UsgsDyfiFrame?, String?)>(
              selector: (_, provider) =>
                  (provider.dyfiMapFrame, provider.usgsDyfi.status),
              builder: (_, value, _) => _seismicScopeGate(
                (scope) => scope.showsInformation,
                UsgsDyfiLayer(frame: value.$1, status: value.$2),
              ),
            ),
            Selector<QuakeProvider, CencIrData?>(
              selector: (context, provider) => provider.cencIrData,
              builder: (context, irData, child) {
                if (irData == null) return const SizedBox.shrink();
                return _seismicScopeGate(
                  (scope) => scope.showsInformation,
                  CencIrLayer(data: irData),
                );
              },
            ),
            const UserLocationLayer(),
            ListenableBuilder(
              listenable: Listenable.merge([
                PAlertSourceState.events,
                ReplaySourceEstimation.instance,
                UiRuntimeFlags.hideGridOnEewNotifier,
                context.read<MapStateProvider>(),
                context.read<QuakeProvider>(),
              ]),
              builder: (context, child) {
                final palertSources = _visiblePAlertSources();
                return _seismicScopeGate(
                  (scope) => scope.showsStations,
                  buildPAlertInferenceMapLayers(palertSources),
                );
              },
            ),
            Selector<MapStateProvider, bool>(
              selector: (context, mapState) => mapState.showEstimatedEpicenter,
              builder: (context, visible, child) {
                if (!visible) return const SizedBox.shrink();
                return ValueListenableBuilder<SeismicActiveEvent?>(
                  valueListenable: _sourceDisplay,
                  builder: (context, liveEvent, child) {
                    final sourceEvent = _displayNiedSourceEvent;
                    if (sourceEvent == null) {
                      return const SizedBox.shrink();
                    }
                    return _InferencePaintGate(
                      child: _seismicScopeGate(
                        (scope) => scope.showsStations,
                        Stack(
                        children: [
                          _buildSourceCandidateRegionLayer(sourceEvent),
                          _buildNiedHypAlgorithmCandidateLayer(sourceEvent),
                          _buildEstimatedEpicenterMarkers(sourceEvent),
                          _buildSourceTriggerStationLayer(sourceEvent),
                        ],
                      ),
                      ),
                    );
                  },
                );
              },
            ),
            Selector<QuakeProvider, List<UnifiedQuakeData>>(
              selector: (context, provider) => provider.unifiedEvents
                  .where((event) => event.isVolcanoEvent)
                  .toList(growable: false),
              builder: (context, volcanoEvents, child) => _seismicScopeGate(
                (scope) => !scope.showsTsunami,
                Builder(builder: (context) {
                // API-pushed volcano events (WHEWS etc.) are not
                // tied to the JMA volcano-site overlay switch.
                if (volcanoEvents.isNotEmpty) {
                  return Stack(
                    children: [
                      VolcanoAshfallLayer(events: volcanoEvents),
                      VolcanoLayer(
                        sites: _volcanoSitesForEvents(volcanoEvents),
                      ),
                    ],
                  );
                }
                return Selector<MapStateProvider, bool>(
                  selector: (context, mapState) =>
                      mapState.isOverlayEnabled('volcanoLayer'),
                  builder: (context, visible, child) {
                    if (!visible) {
                      return const SizedBox.shrink();
                    }
                    return VolcanoLayer(sites: _volcanoSites);
                  },
                );
                }),
              ),
            ),
            ValueListenableBuilder<SeismicMapScope?>(
              valueListenable: seismicMapScope,
              builder: (context, _, _) => Selector<QuakeProvider, int>(
              selector: (context, provider) => _unifiedMapUiSignature(provider),
              builder: (context, signature, child) {
                final provider = context.read<QuakeProvider>();
                final unifiedEvents = provider.unifiedEvents;
                final hasUnified = unifiedEvents.isNotEmpty;
                final cameraDatasetKey = _cameraDatasetKey(provider);
                if (cameraDatasetKey != _lastCameraDatasetKey) {
                  _lastCameraDatasetKey = cameraDatasetKey;
                  _queueCameraPolicyRefresh();
                }

                _syncInformationCameraDelivery(
                  provider,
                  unifiedEvents,
                  signature,
                );
                if (!hasUnified) {
                  return const SizedBox.shrink();
                }

                final allLayers = <Widget>[];
                final sasmexEvents = unifiedEvents
                    .where((event) => event.source == 'sasmex')
                    .toList(growable: false);
                final scope = seismicMapScope.value;
                if (sasmexEvents.isNotEmpty && (scope?.showsEew ?? true)) {
                  allLayers.add(SasmexMapLayer(
                    events: sasmexEvents,
                    nativeMask: provider.nativeWaveDisplay?.sasmexState,
                  ));
                }
                final userPos = LocationService().currentPosition;
                final userLatLng = userPos != null
                    ? LatLng(userPos.latitude, userPos.longitude)
                    : null;
                if (hasUnified) {
                  allLayers.add(
                    UnifiedEventWaveLayers(
                      events: unifiedEvents,
                      mapEvents: provider.unifiedMapEvents,
                      nativeWaves: provider.nativeWaveDisplay,
                      userPosition: userLatLng,
                      blinkOn: _blinkNotifier.value,
                      blinkListenable: _blinkNotifier,
                      waveColor: _unifiedWaveColor,
                      scope: scope,
                    ),
                  );
                }

                // P/S wave circles now drawn at estimated epicenter

                return Stack(children: allLayers);
              },
            ),
            ),
            Selector<QuakeProvider, int>(
              selector: (context, provider) => _unifiedMapUiSignature(provider),
              builder: (context, signature, child) {
                final provider = context.read<QuakeProvider>();
                final selectedCmt = context
                    .watch<MapStateProvider>()
                    .selectedHistoryEvent;
                final cmts = provider.unifiedMapEvents
                    .where(
                      (e) =>
                          e.source == QuakeSourceType.fssnCmt ||
                          e.source == QuakeSourceType.cencCmt ||
                          e.source == QuakeSourceType.usgsCmt ||
                          e.source == QuakeSourceType.jmaCmt ||
                          e.source == QuakeSourceType.fnetCmt ||
                          e.source == QuakeSourceType.hinetAquaCmt,
                    )
                    .where(
                      (e) =>
                          selectedCmt?.eventId != e.eventId ||
                          selectedCmt?.source != e.source,
                    )
                    .map(FssnCmtMarker.fromQuakeMessage)
                    .toList();
                return _seismicScopeGate(
                  (scope) => scope.showsInformation,
                  FssnCmtLayer(markers: cmts),
                );
              },
            ),
            Selector<MapStateProvider, (QuakeMessage?, HistoryMapProduct)>(
              selector: (context, mapProvider) => (
                mapProvider.selectedHistoryEvent,
                mapProvider.selectedHistoryProduct,
              ),
              builder: (context, selection, child) {
                return _seismicScopeGate(
                  (scope) => scope.showsInformation,
                  HistoryMarkerLayer(event: selection.$1),
                );
              },
            ),
            Selector<
              QuakeProvider,
              ({
                TsunamiMessage? jma,
                TsunamiMessage? nmefc,
                TsunamiMessage? ptwc,
                TsunamiMessage? ntwc,
                TsunamiMessage? incois,
                TsunamiMessage? cat,
                TsunamiMessage? cwa,
              })
            >(
              selector: (context, provider) {
                final now = DateTime.now();
                TsunamiMessage? visible(TsunamiMessage? message) =>
                    message?.isDisplayableAt(now) == true ? message : null;
                return (
                  jma: visible(provider.jmaTsunami),
                  nmefc: visible(provider.nmefcTsunami),
                  ptwc: visible(provider.ptwcTsunami),
                  ntwc: visible(provider.ntwcTsunami),
                  incois: visible(provider.incoisTsunami),
                  cat: visible(provider.catTsunami),
                  cwa: visible(provider.cwaTsunami),
                );
              },
              builder: (context, tsunamiData, child) {
                final jma = tsunamiData.jma;
                final nmefc = tsunamiData.nmefc;
                final ptwc = tsunamiData.ptwc;
                final ntwc = tsunamiData.ntwc;
                final incois = tsunamiData.incois;
                final cat = tsunamiData.cat;
                final cwa = tsunamiData.cwa;
                if (jma == null &&
                    nmefc == null &&
                    ptwc == null &&
                    ntwc == null &&
                    incois == null &&
                    cat == null &&
                    cwa == null) {
                  return const SizedBox.shrink();
                }
                return _seismicScopeGate(
                  (scope) => scope.showsTsunami,
                  Stack(
                  children: [
                    if (ptwc != null)
                      InternationalTsunamiLayer(
                        key: const ValueKey('tsunami_ptwc'),
                        tsunami: ptwc,
                        showObservations: !NativeJmaTsunami.supported,
                      ),
                    if (ntwc != null)
                      InternationalTsunamiLayer(
                        key: const ValueKey('tsunami_ntwc'),
                        tsunami: ntwc,
                        showObservations: !NativeJmaTsunami.supported,
                      ),
                    if (incois != null)
                      InternationalTsunamiLayer(
                        key: const ValueKey('tsunami_incois'),
                        tsunami: incois,
                        showObservations: !NativeJmaTsunami.supported,
                      ),
                    if (cat != null)
                      InternationalTsunamiLayer(
                        key: const ValueKey('tsunami_cat'),
                        tsunami: cat,
                        showObservations: !NativeJmaTsunami.supported,
                      ),
                    if (cwa != null)
                      InternationalTsunamiLayer(
                        key: const ValueKey('tsunami_cwa'),
                        tsunami: cwa,
                        showObservations: !NativeJmaTsunami.supported,
                      ),
                    for (final message in [nmefc, ptwc, ntwc, incois, cat, cwa])
                      if (message != null &&
                          message.isDisplayableAt(DateTime.now()))
                        TsunamiRegionLayer(
                          key: ValueKey(
                            'tsunami_regions_${message.source.name}',
                          ),
                          tsunami: message,
                        ),
                    if (jma != null)
                      TsunamiLayer(
                        key: const ValueKey('tsunami_jma'),
                        tsunami: jma,
                        source: 'jp',
                      ),
                    if (jma != null && NativeJmaTsunami.supported)
                      TsunamiGaugeLayer(
                        key: const ValueKey('tsunami_jma_gauges'),
                        tsunami: jma,
                      ),
                    if (nmefc != null && !NativeJmaTsunami.supported)
                      NmefcTsunamiLayer(
                        key: const ValueKey('tsunami_nmefc'),
                        tsunami: nmefc,
                      ),
                  ],
                ),
                );
              },
            ),
          ],
          _buildWeatherAlertMapLayer(),
          // Metadata must be above every geographic fill, and
          // follows the product's visibility in the live camera.
          if (!widget.weatherOnly)
            Selector<QuakeProvider, (UsgsShakeMapFrame?, String?)>(
              selector: (_, provider) =>
                  (provider.shakeMapFrame, provider.usgsShakeMap.status),
              builder: (context, value, _) {
                final selected = context
                    .watch<MapStateProvider>()
                    .selectedHistoryEvent;
                return UsgsShakeMapLegend(
                  frame: value.$1,
                  status: value.$2,
                  statusEvent: selected?.source == QuakeSourceType.usgs
                      ? selected
                      : null,
                );
              },
            ),
        ],
      ),
    );
  }

  /// NIED 鍥炴斁鐘舵€佸彔鍔犲眰锛堝彸涓嬭灏忓瓧锛?

  Widget _buildReplayOverlay() {
    final config = QuakeMapView.niedReplayNotifier.value;
    if (!config.enabled) return const SizedBox.shrink();

    return Positioned(
      bottom: 6,
      right: 6,
      child: ValueListenableBuilder<DateTime?>(
        valueListenable: NiedMonitorService().replayFrameTime,
        builder: (context, frameTime, _) {
          final stepText = '${config.stepSeconds}s/步';
          final timeText = frameTime != null
              ? '${frameTime.year}-${_pad2(frameTime.month)}-${_pad2(frameTime.day)} '
                    '${_pad2(frameTime.hour)}:${_pad2(frameTime.minute)}:${_pad2(frameTime.second)}'
              : '加载中...';

          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              '回放  $timeText  $stepText',
              style: const TextStyle(
                color: Color(0xCC66C8FF),
                fontSize: 11,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w500,
              ),
            ),
          );
        },
      ),
    );
  }

  static String _pad2(int n) => n.toString().padLeft(2, '0');

  static String _niedHypMapSourceDetail(SourceEstimate estimate) {
    final currentErrorLevel = _metadataDouble(
      estimate.diagnostics['error_level'],
    );
    final depthStatus = estimate.diagnostics['depth_status']?.toString();
    final horizontalStatus = estimate.diagnostics['horizontal_status']
        ?.toString();
    var detail = estimate.depthKm == null
        ? '--'
        : (estimate.method == 'palert_route_a_v1' &&
                  (depthStatus == 'weak' || horizontalStatus == 'weak')
              ? '约${estimate.depthKm!.round()}km(弱)'
              : '${estimate.depthKm!.round()}km');
    if (currentErrorLevel != null) {
      detail += ' 误差${currentErrorLevel.toStringAsFixed(2)}';
    }
    return detail;
  }

  Widget _buildNiedHypAlgorithmCandidateLayer(SeismicActiveEvent event) {
    return buildNiedHypSourceMarkerLayer(
      _niedPublishedSourceEstimates(event),
      primary: event.estimate,
      eventId: event.eventId,
    );
  }

  /// 推算震中标记：实时 P/S 波圈与中心点。

  Widget _buildEstimatedEpicenterMarkers(SeismicActiveEvent event) {
    final estimates = _niedPublishedSourceEstimates(event);
    if (estimates.isEmpty) return const SizedBox.shrink();
    // The wave clock repaints only this dynamic overlay. It must not mark the
    // map's other display lists dirty on every pulse.
    return RepaintBoundary(
      child: Stack(
        children: [
          for (final estimate in estimates)
            _buildEstimatedEpicenterMarker(event, estimate),
        ],
      ),
    );
  }

  Widget _buildEstimatedEpicenterMarker(
    SeismicActiveEvent event,
    SourceEstimate estimate,
  ) {
    if (!QuakeCalculator.isUsableMapCoordinate(
      estimate.latitude,
      estimate.longitude,
    )) {
      return const SizedBox.shrink();
    }
    return Builder(
      builder: (context) {
        final maxShindo = _sourceEstimateDisplayMaxShindo(event, estimate);
        final accent = _estimateAccentColor(maxShindo);
        final waveColor = _niedDetectionThresholdColor(maxShindo);

        return ValueListenableBuilder<int>(
          valueListenable: _waveTick,
          builder: (context, tick, child) {
            return buildNiedEstimateMapLayers(
              estimate: estimate,
              maxShindo: maxShindo,
              accent: accent,
              waveColor: waveColor,
              eventId: event.eventId,
              algorithmElapsedSeconds: _displayNiedWaveElapsedForEstimate(
                estimate,
              ),
            );
          },
        );
      },
    );
  }

  double? _displayNiedWaveElapsedForEstimate(SourceEstimate estimate) {
    if (_stationReplayActive) {
      final elapsed = _metadataDouble(estimate.diagnostics['wave_elapsed_s']);
      final received = ReplaySourceEstimation.instance.niedFrameReceivedAt;
      if (elapsed == null || received == null) return null;
      return elapsed +
          math.max(
                0,
                _quakeProvider!.historyReplay.position
                    .difference(received)
                    .inMilliseconds,
              ) /
              1000.0;
    }
    if (QuakeMapView.niedReplayNotifier.value.enabled) return null;
    return _niedWaveElapsedClock.elapsedFor(estimate);
  }

  static Color _estimateAccentColor(int maxShindo) {
    return _niedDetectionThresholdColor(maxShindo);
  }

  static int _sourceEstimateDisplayMaxShindo(
    SeismicActiveEvent event,
    SourceEstimate estimate,
  ) {
    if (estimate.method == 'nied_gif_kotoho7_js_receiver_v1') {
      return _metadataDouble(estimate.diagnostics['js_map_max_shindo_class'])
              ?.floor() ??
          -1;
    }
    return event.maxShindo;
  }

  static Color _niedDetectionThresholdColor(int maxShindo) {
    if (maxShindo >= 6) return const Color(0xFFFF0000);
    if (maxShindo >= 4) return const Color(0xFFFFFF00);
    return const Color(0xFF39F29A);
  }

  static Color _unifiedWaveColor(String className) {
    switch (className) {
      case 'purple':
        return const Color(0xFFAF00AF);
      case 'dark-red':
      case 'red':
        return const Color(0xFFFF0000);
      case 'dark-orange':
      case 'orange':
        return const Color(0xFFFFA500);
      case 'yellow':
        return const Color(0xFFFFFF1F);
      case 'green':
        return const Color(0xFF4FF77F);
      case 'blue':
      case 'sky-blue':
        return const Color(0xFF1F8FFF);
      case 'dark-gray':
      case 'gray':
      default:
        return const Color(0xFFB7B7B7);
    }
  }

  Widget _buildSourceCandidateRegionLayer(SeismicActiveEvent? event) {
    final candidateRegion = event?.metadata['candidate_region'];
    if (candidateRegion is! Map) return const SizedBox.shrink();
    if (candidateRegion['production_coordinate_switch_allowed'] == true) {
      return const SizedBox.shrink();
    }
    final latitude = _metadataDouble(candidateRegion['latitude']);
    final longitude = _metadataDouble(candidateRegion['longitude']);
    if (latitude == null || longitude == null) {
      return const SizedBox.shrink();
    }
    if (!QuakeCalculator.isUsableMapCoordinate(latitude, longitude)) {
      return const SizedBox.shrink();
    }

    final status = candidateRegion['status']?.toString() ?? 'pending';
    final color = _candidateRegionColor(status);
    final point = LatLng(latitude, longitude);
    final radiusKm = math.max(
      30.0,
      _metadataDouble(candidateRegion['cluster_distance_km']) ?? 0.0,
    );

    return Stack(
      children: [
        _InferenceShapes(
          slot: VectorBasemapGpuLayerSlot.niedInferenceCandidate,
          eventId: event!.eventId,
          circles: [
            CircleMarker(
              point: point,
              radius: radiusKm * 1000,
              useRadiusInMeter: true,
              color: color.withValues(alpha: 0.10),
              borderColor: color.withValues(alpha: 0.75),
              borderStrokeWidth: 2.0,
            ),
          ],
        ),
        _InferenceMarkers(
          slot: VectorBasemapGpuLayerSlot.niedInferenceCandidateLabel,
          eventIds: [event.eventId],
          candidateLabel: _candidateRegionMapLabel(status),
          markers: [
            Marker(
              width: 108,
              height: 32,
              point: point,
              alignment: Alignment.topCenter,
              child: IgnorePointer(
                child: Transform.translate(
                  offset: const Offset(0, -30),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0xCC111820),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: color.withValues(alpha: 0.70),
                        width: 1,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      child: Text(
                        _candidateRegionMapLabel(status),
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: color,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          height: 1,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  static Color _candidateRegionColor(String status) => switch (status) {
    'confirmedDelayed' || 'confirmedImmediate' => const Color(0xFF72F5B2),
    'expired' => const Color(0xFF9AA4B2),
    _ => const Color(0xFFFFC857),
  };

  static String _candidateRegionMapLabel(String status) => switch (status) {
    'confirmedDelayed' => '\u5019\u9009\u5ef6\u8fdf\u786e\u8ba4',
    'confirmedImmediate' => '\u5019\u9009\u5df2\u786e\u8ba4',
    'expired' => '\u5019\u9009\u5df2\u8fc7\u671f',
    _ => '\u5019\u9009\u533a\u57df',
  };

  static double? _metadataDouble(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }

  double _haversine(LatLng a, LatLng b) {
    const r = 6371.0;
    final dLat = (b.latitude - a.latitude) * math.pi / 180;
    final dLng = (b.longitude - a.longitude) * math.pi / 180;
    final sinDLat = math.sin(dLat / 2);
    final sinDLng = math.sin(dLng / 2);
    final h =
        sinDLat * sinDLat +
        math.cos(a.latitude * math.pi / 180) *
            math.cos(b.latitude * math.pi / 180) *
            sinDLng *
            sinDLng;
    return 2 * r * math.atan2(math.sqrt(h), math.sqrt(1 - h));
  }

  Widget _buildSourceTriggerStationLayer(SeismicActiveEvent event) {
    final phases = _sourceStationPhaseClassifier.classify(event);
    if (phases.stations.isEmpty) return const SizedBox.shrink();

    final radius = _sourcePhaseStationRadius(context);
    final borderWidth = _sourcePhaseStationBorderWidth(context);
    return Semantics(
      label:
          '推算触发 ${phases.stations.length}站 '
          'P ${phases.count(EstimatedStationPhase.p)} '
          'S ${phases.count(EstimatedStationPhase.s)} '
          'O ${phases.count(EstimatedStationPhase.other)}',
      child: _InferenceShapes(
        slot: VectorBasemapGpuLayerSlot.niedInferencePhases,
        eventId: event.eventId,
        dots: [
          for (final item in phases.stations)
            StationDot(
              coordinate: item.coordinate,
              color: _sourcePhaseColor(item.phase),
              radius: radius,
              fillOpacity: 0.08,
              borderOpacity: 0.92,
              borderWidth: borderWidth,
            ),
        ],
      ),
    );
  }

  static double _sourcePhaseStationRadius(BuildContext context) {
    final zoom = MapInheritedModel.maybeZoomOf(context) ?? 4.0;
    final dotSize = (0.9 + (zoom - 3) * 0.95).clamp(0.9, 7.5).toDouble();
    return dotSize / 2;
  }

  static double _sourcePhaseStationBorderWidth(BuildContext context) {
    final zoom = MapInheritedModel.maybeZoomOf(context) ?? 4.0;
    final overview = ((zoom - 3.2) / 3.8).clamp(0.0, 1.0).toDouble();
    return (0.45 + overview * 0.70).clamp(0.45, 1.15).toDouble();
  }

  static Color _sourcePhaseColor(EstimatedStationPhase phase) =>
      switch (phase) {
        EstimatedStationPhase.p => const Color(0xFF35B8FF),
        EstimatedStationPhase.s => const Color(0xFF39F29A),
        EstimatedStationPhase.other => const Color(0xFFFFC857),
      };
}

// Reuse the existing HYP display for SREV; no extra status or algorithm text
// is attached to the map marker. The report state belongs to the card.
Widget buildNiedHypSourceMarkerLayer(
  Iterable<SourceEstimate> sources, {
  SourceEstimate? primary,
  String eventId = '',
}) {
  final estimates = sources
      .where(
        (estimate) =>
            (estimate.method == 'nied_dart_hyp_v1' ||
                estimate.method == 'nied_srev_hyp_rust_v1') &&
            QuakeCalculator.isUsableMapCoordinate(
              estimate.latitude,
              estimate.longitude,
            ),
      )
      .toList(growable: false);
  if (estimates.isEmpty) return const SizedBox.shrink();
  bool selected(SourceEstimate estimate) =>
      estimate.diagnostics['nied_dart_hyp_selected'] == true ||
      (estimate.method == 'nied_srev_hyp_rust_v1' &&
          identical(estimate, primary));
  String details(SourceEstimate estimate) {
    final raw =
        estimate.diagnostics[estimate.method == 'nied_srev_hyp_rust_v1'
            ? 'srev_error'
            : 'error_level'];
    final error = raw is num
        ? raw.toDouble()
        : double.tryParse(raw?.toString() ?? '');
    final depthStatus = estimate.diagnostics['depth_status']?.toString();
    final horizontalStatus = estimate.diagnostics['horizontal_status']
        ?.toString();
    var detail = estimate.depthKm == null
        ? '--'
        : (estimate.method == 'palert_route_a_v1' &&
                  (depthStatus == 'weak' || horizontalStatus == 'weak')
              ? '约${estimate.depthKm!.round()}km(弱)'
              : '${estimate.depthKm!.round()}km');
    if (error != null && error.isFinite)
      detail += ' 误差${error.toStringAsFixed(2)}';
    return detail;
  }

  return RepaintBoundary(
    child: Semantics(
      label: '震源算法有效震源',
      child: _InferenceMarkers(
        slot: VectorBasemapGpuLayerSlot.niedInferenceHyp,
        eventIds: [for (final _ in estimates) eventId],
        markers: [
          for (final estimate in estimates)
            Marker(
              width: 220,
              height: 56,
              point: LatLng(estimate.latitude, estimate.longitude),
              alignment: Alignment.center,
              child: _NiedHypMapCandidateMarkerVisual(
                label: selected(estimate)
                    ? '当前'
                    : '震源 ${estimate.diagnostics['selected_detection_id'] ?? ''}',
                depthText: details(estimate),
                color: const Color(0xFFFFA000),
                temporary: false,
                selected: selected(estimate),
              ),
            ),
        ],
      ),
    ),
  );
}

class _NiedHypMapCandidateMarkerVisual extends StatelessWidget {
  const _NiedHypMapCandidateMarkerVisual({
    required this.label,
    required this.depthText,
    required this.color,
    required this.temporary,
    required this.selected,
    this.renderDiameter,
  });

  final double? renderDiameter;
  static double diameterAt(double z) =>
      (5.0 + (z - 3.0) * 1.2).clamp(6.0, 13.0).toDouble();
  final String label;
  final String depthText;
  final Color color;
  final bool temporary;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final diameter =
        renderDiameter ??
        diameterAt(MapInheritedModel.maybeZoomOf(context) ?? 4.0);
    final cross = Icon(
      Icons.close,
      size: selected || temporary ? diameter + 8 : diameter + 5,
      color: color,
      shadows: const [
        Shadow(color: Colors.black, blurRadius: 4),
        Shadow(color: Colors.black, blurRadius: 2),
      ],
    );
    return IgnorePointer(
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          if (selected || temporary)
            Container(
              width: diameter + 13,
              height: diameter + 13,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: color, width: 1.4),
              ),
            ),
          cross,
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Text(
              '$label $depthText',
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.visible,
              style: TextStyle(
                color: color,
                fontSize: 9,
                fontWeight: FontWeight.w800,
                height: 1,
                shadows: const [
                  Shadow(color: Colors.black, blurRadius: 4),
                  Shadow(color: Colors.black, blurRadius: 2),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// Shared production overlay; exercised directly with FlutterMap in tests.
Widget buildNiedEstimateMapLayers({
  required SourceEstimate estimate,
  required int maxShindo,
  required Color accent,
  required Color waveColor,
  bool palert = false,
  String eventId = '',
  double? algorithmElapsedSeconds,
}) {
  if (!QuakeCalculator.isUsableMapCoordinate(
    estimate.latitude,
    estimate.longitude,
  )) {
    return const SizedBox.shrink();
  }
  final point = LatLng(estimate.latitude, estimate.longitude);
  final circles = <CircleMarker<Object>>[];
  final radii = niedWaveRadiiFromEstimate(
    estimate,
    algorithmElapsedSeconds: algorithmElapsedSeconds,
  );
  var pRadiusKm = radii.pRadiusKm;
  var sRadiusKm = radii.sRadiusKm;

  if (pRadiusKm >= 999000) pRadiusKm = 0;
  if (sRadiusKm >= 999000) sRadiusKm = 0;

  final pRadiusM = pRadiusKm > 0 ? pRadiusKm * 1000 : 0.0;
  final sRadiusM = sRadiusKm > 0 ? sRadiusKm * 1000 : 0.0;

  if (pRadiusM > 0) {
    circles.add(
      CircleMarker(
        point: point,
        radius: pRadiusM,
        useRadiusInMeter: true,
        color: Colors.transparent,
        borderColor: waveColor.withValues(alpha: 0.58),
        borderStrokeWidth: 1.6,
      ),
    );
  }
  if (sRadiusM > 0) {
    circles.add(
      CircleMarker(
        point: point,
        radius: sRadiusM,
        useRadiusInMeter: true,
        color: Colors.transparent,
        borderColor: waveColor.withValues(alpha: 0.92),
        borderStrokeWidth: 2.2,
      ),
    );
  }

  return Stack(
    children: [
      _InferenceShapes(
        slot: palert
            ? VectorBasemapGpuLayerSlot.palertInferenceWave
            : VectorBasemapGpuLayerSlot.niedInferenceWave,
        circles: circles,
        eventId: eventId,
      ),
      _InferenceMarkers(
        slot: palert
            ? VectorBasemapGpuLayerSlot.palertInferenceEpicenter
            : VectorBasemapGpuLayerSlot.niedInferenceEpicenter,
        eventIds: [eventId],
        markers: [
          Marker(
            width: 156,
            height: 28,
            point: point,
            alignment: Alignment.center,
            child: _EstimatedEpicenterMarkerVisual(
              color: accent,
              maxShindo: maxShindo,
              depthKm: estimate.depthKm,
              sourceError: double.tryParse(
                (estimate.diagnostics['best_source_error'] ?? '').toString(),
              ),
              visible:
                  estimate.method != 'nied_dart_hyp_v1' &&
                  estimate.method != 'nied_srev_hyp_rust_v1' &&
                  estimate.method != 'palert_route_a_v1',
            ),
          ),
        ],
      ),
    ],
  );
}

class _EstimatedEpicenterMarkerVisual extends StatelessWidget {
  final Color color;
  final int maxShindo;
  final double? depthKm;
  final double? sourceError;
  final bool visible;
  final double? renderDiameter;
  static double diameterAt(double z) =>
      (1.8 + (z - 3) * 1.35).clamp(3.0, 10.0).toDouble();

  const _EstimatedEpicenterMarkerVisual({
    required this.color,
    required this.maxShindo,
    required this.depthKm,
    required this.sourceError,
    this.visible = true,
    this.renderDiameter,
  });

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final dotDiameter =
        renderDiameter ??
        diameterAt(MapInheritedModel.maybeZoomOf(context) ?? 4.0);
    const markerWidth = 156.0;
    final textLeft = markerWidth / 2 + dotDiameter / 2 + 4.0;
    final errorText = sourceError == null
        ? '误差--'
        : '误差${sourceError!.toStringAsFixed(2)}';
    final depthText = depthKm == null ? '--' : '${depthKm!.round()}km';
    final shindoText = maxShindo < 0 ? '--' : '$maxShindo';

    return IgnorePointer(
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Container(
            width: dotDiameter,
            height: dotDiameter,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
          Positioned(
            left: textLeft,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  shindoText,
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    fontWeight: FontWeight.w900,
                    height: 1,
                    shadows: [
                      Shadow(
                        color: Colors.black.withValues(alpha: 0.95),
                        blurRadius: 4,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  '$depthText  $errorText',
                  maxLines: 1,
                  overflow: TextOverflow.visible,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    height: 1,
                    shadows: [
                      Shadow(
                        color: Colors.black.withValues(alpha: 0.95),
                        blurRadius: 4,
                      ),
                      Shadow(
                        color: color.withValues(alpha: 0.65),
                        blurRadius: 8,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
