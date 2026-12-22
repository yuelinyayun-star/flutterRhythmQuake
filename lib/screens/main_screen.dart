import 'package:flutter/material.dart';
import 'dart:ui';
import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart'
    show compute, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:provider/provider.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import '../services/debug/runtime_rendering_probe.dart';
import '../services/debug/ui_peak_profiler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/map_state_provider.dart';
import '../core/app_edition.dart';
import '../core/travel_time_service.dart';
import '../providers/quake_provider.dart';
import '../providers/notification_settings_provider.dart';
import '../services/notification_service.dart';
import '../widgets/map/quake_map_view.dart';
import '../widgets/ui/in_app_notification_overlay.dart';
import '../widgets/map/source_dashboard.dart';
import '../widgets/ui/alert_module.dart';
import '../widgets/ui/eqlist_panel.dart';
import '../widgets/ui/history_drawer.dart';
import '../widgets/ui/development_edition_label.dart';
import '../widgets/ui/top_status_bar.dart';
import '../widgets/ui/map_backdrop_cache.dart';
import '../widgets/ui/weather_marquee.dart';
import '../widgets/ui/settings_page.dart';
import '../widgets/ui/station_dashboard.dart';
import '../widgets/ui/cmt_sidebar_panel.dart';
import '../widgets/ui/jma_lpgm_sidebar_panel.dart';
import '../widgets/ui/jma_megaquake_sidebar_panel.dart';
import '../widgets/ui/jma_tsunami_sidebar.dart';
import '../widgets/ui/nmefc_coastal_map_panel.dart';
import '../widgets/ui/volcano_sidebar_panel.dart';
import '../widgets/ui/local_eew_sidebar_panel.dart';
import '../widgets/ui/ui_runtime_flags.dart';
import '../widgets/ui/ui_scale.dart';
import '../widgets/ui/mobile_sections.dart';
import '../widgets/ui/mobile_seismic_views.dart';
import '../widgets/ui/mobile_eew_card_host.dart' show mobileEewLocalIntensity;
import '../widgets/ui/mobile_eew_live_card.dart' show mobileEewSCountdown;
import '../state/active_alerts_selector.dart';
import '../state/seismic_feed.dart';
import '../state/seismic_map_scope.dart';
import '../state/seismic_view_controller.dart' show SeismicView;
import '../state/other_information.dart';
import '../widgets/ui/mobile_weather_home.dart';
import '../widgets/ui/desktop_weather_home.dart';
import '../widgets/ui/weather_home_bento.dart';
import '../widgets/ui/weather_status_entry.dart';
import '../widgets/ui/mobile_weather_map.dart';
import '../services/weather_playback_controller.dart';
import '../widgets/ui/mobile_weather_home_details.dart';
import '../core/source_estimation/source_estimation_models.dart';
import '../core/source_estimation/station_event_tracker.dart';
import '../services/sources/shake_detection_service.dart';
import '../services/sources/global_quake_service.dart';
import '../services/sources/jian_icl_service.dart';
import '../services/sources/chinaeew_icl_service.dart';
import '../core/local_weather_region.dart';
import '../services/sources/cma_local_weather_service.dart';
import '../services/sources/china_weather_hourly_service.dart';
import '../services/sources/jma_local_weather_service.dart';
import '../services/sources/jma_lpgm_service.dart';
import '../services/sources/jma_megaquake_advisory_service.dart';
import '../services/background_service.dart';
import '../services/foreground_station_payload.dart';
import '../services/location_service.dart';
import '../widgets/map/ka_shindo_marker_style.dart';
import '../models/tsunami_message.dart';
import '../services/native_jma_tsunami.dart';
import '../models/quake_message.dart';
import '../models/source_status.dart';
import '../models/unified_quake_data.dart';
import '../models/jma_lpgm_bulletin.dart';
import '../models/jma_megaquake_advisory.dart';

class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> with TickerProviderStateMixin {
  late final MapController _mapController;
  NotificationService? _notificationService;
  SeismicFeed? _seismicFeed;
  OtherInformationList? _otherInformation;

  StationSummaryData _stationData = StationSummaryData();
  final ValueNotifier<StationSummaryData> _stationDataNotifier =
      ValueNotifier<StationSummaryData>(StationSummaryData());
  final CmaLocalWeatherService _cmaWeatherService = CmaLocalWeatherService();
  final ChinaWeatherHourlyService _hourlyWeatherService =
      ChinaWeatherHourlyService();
  final JmaLocalWeatherService _jmaWeatherService = JmaLocalWeatherService();
  final JmaLpgmService _jmaLpgmService = JmaLpgmService();
  final JmaMegaquakeAdvisoryService _jmaMegaquakeService =
      JmaMegaquakeAdvisoryService();
  AppLifecycleListener? _advisoryLifecycle;
  StreamSubscription<Map<String, dynamic>>? _foregroundAuxSubscription;
  CmaLocalWeatherState _cmaWeatherState = const CmaLocalWeatherState();
  JmaLocalWeatherState _jmaWeatherState = const JmaLocalWeatherState();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final BackdropKey _rightPanelsBackdropKey = BackdropKey();
  final BackdropKey _actionButtonsBackdropKey = BackdropKey();
  final ValueNotifier<bool> _historyDrawerOpen = ValueNotifier(false);
  bool _showInfoDrawer = true;
  bool _cmaWeatherLayoutEnabled = false;
  MobileSection _mobileSection = MobileSection.seismic;
  bool _mobileWeatherMapOpen = false;
  bool _desktopWeatherOpen = false;
  final _weatherPlayback = WeatherPlaybackController();
  final ValueNotifier<Map<String, DateTime?>> _weatherMapFrameTimes =
      ValueNotifier(const {});
  MapViewport _mobileMapViewport = MapViewport.seismic;
  // The desktop top bar needs current weather even with its right panel closed.
  bool get _weatherVisible =>
      _cmaWeatherLayoutEnabled || _mobileSection == MobileSection.weather;
  bool _sideInfoSettingLoaded = false;
  bool _sideInfoAutoShowBeta = true;
  bool get _tsunamiSidebarVisible =>
      UiRuntimeFlags.tsunamiSidebarVisibleNotifier.value;
  void _onTsunamiSidebarChanged() {
    if (mounted) setState(() {});
  }

  bool _localEewDomestic = true;
  bool _localEewForeign = false;
  String? _lastAutoTriggerSignature;
  String _lastNiedInfoSignature = '-';
  String _lastLocalEewInfoSignature = '-';
  String _lastSnetInfoSignature = '-';
  String _lastJmaTsunamiInfoSignature = '-';
  String _lastNmefcTsunamiInfoSignature = '-';
  String _lastPtwcTsunamiInfoSignature = '-';
  String _lastNtwcTsunamiInfoSignature = '-';
  String _lastIncoisTsunamiInfoSignature = '-';
  String _lastCmtInfoSignature = '-';
  String _lastVolcanoInfoSignature = '-';
  String _lastJmaLpgmInfoSignature = '-';
  String _lastJmaLpgmEventId = '';
  String _lastJmaMegaquakeInfoSignature = '-';
  String? _pendingInfoPageKey;
  int _infoPageIndex = 0;
  Timer? _infoPageCarousel;
  List<String> _lastInfoPageKeys = const [];
  String _lastInfoPageKeysSignature = '';
  int _niedDetectPageIndex = 0;
  int _niedDetectPageCount = 0;
  String _niedDetectPageSignature = '';
  Timer? _niedDetectPageCarousel;
  String _lastStationDataUiSignature = '';

  static const double _refWidth = 1700.0;
  static const double _infoPanelHeight = 186.0;
  static const double _stationPanelWidth = 234.0;
  static const double _rightActionButtonSize = 52.0;
  static const double _rightActionButtonGap = 12.0;
  static const double _rightActionButtonBottom = 30.0;
  static const double _rightInfoPanelButtonGap = 10.0;
  static const String _sideInfoAutoShowBetaKey = 'side_info_auto_show_beta';
  static const String _infoPageNied = 'nied';
  static const String _infoPageLocalEew = 'localEew';
  static const String _infoPageSnet = 'snet';
  static const String _infoPageJmaTsunami = 'jmaTsunami';
  static const String _infoPageNmefcTsunami = 'nmefcTsunami';
  static const String _infoPagePtwcTsunami = 'ptwcTsunami';
  static const String _infoPageNtwcTsunami = 'ntwcTsunami';
  static const String _infoPageIncoisTsunami = 'incoisTsunami';
  final Map<TsunamiSource, String> _lastAdditionalTsunamiInfoSignatures = {};
  static const String _infoPageCmt = 'cmt';
  static const String _infoPageVolcano = 'volcano';
  static const String _infoPageJmaLpgm = 'jmaLpgm';
  static const String _infoPageJmaMegaquakeNankai = 'jmaMegaquakeNankai';
  static const String _infoPageJmaMegaquakeHokkaido = 'jmaMegaquakeHokkaido';

  double _scale(BuildContext c) {
    if (UiScale.isPhone(c)) return 1;
    return UiScale.factor(c, refWidth: _refWidth, min: 0.55);
  }

  double _s(double v, BuildContext c) => v * _scale(c);

  double _sideS(double v, BuildContext c) => UiScale.sc(c, v);

  double _sideWidthS(double v, BuildContext c) => UiScale.sidePanelWidth(c, v);

  double _infoPanelWidth(BuildContext context) {
    return _sideWidthS(_stationPanelWidth, context);
  }

  double _infoPanelHeightForLayout(BuildContext context) {
    return _sideS(_infoPanelHeight, context);
  }

  double _rightInfoPanelTop(BuildContext context) {
    return UiScale.topBarHeight(context) + _sideS(12 + 140, context);
  }

  double _rightInfoPanelBottom(BuildContext context, int count) {
    final buttonStackHeight =
        _rightActionButtonSize * count +
        _rightActionButtonGap * (count - 1);
    return _s(
      _rightActionButtonBottom + buttonStackHeight + _rightInfoPanelButtonGap,
      context,
    );
  }

  bool _hasFormalNiedDetect(StationSummaryData data) {
    final detect = data.niedDetect;
    if (detect == null) return false;
    return detect.stage != 'idle' &&
        (detect.visualGridCount > 0 ||
            detect.visualAreas.isNotEmpty ||
            detect.detectedStations.isNotEmpty);
  }

  bool _hasAutoInfoContent(StationSummaryData data, QuakeProvider provider) {
    final now = DateTime.now();
    return _hasFormalNiedDetect(data) ||
        _localEewEvent(provider) != null ||
        data.snetTopStations.isNotEmpty ||
        _activeCmtMapEvent(provider) != null ||
        _activeVolcanoEvent(provider) != null ||
        _activeJmaLpgmBulletin(provider) != null ||
        _activeJmaMegaquakeAdvisories().isNotEmpty ||
        (_tsunamiSidebarVisible &&
            ((provider.jmaTsunami?.isDisplayableAt(now) == true) ||
                (provider.nmefcTsunami?.isDisplayableAt(now) == true) ||
                (provider.ptwcTsunami?.isActive == true &&
                    provider.ptwcTsunami!.isDisplayableAt(now)) ||
                (provider.ntwcTsunami?.isActive == true &&
                    provider.ntwcTsunami!.isDisplayableAt(now)) ||
                (provider.incoisTsunami?.isActive == true &&
                    provider.incoisTsunami!.isDisplayableAt(now)) ||
                provider.additionalTsunamis.any(
                  (e) => e.isActive && e.isDisplayableAt(now),
                )));
  }

  UnifiedQuakeData? _localEewEvent(QuakeProvider provider) =>
      selectLocalEewSidebarEvent(
        provider.unifiedEvents,
        provider.currentUnifiedIndex,
        domesticEnabled: _localEewDomestic,
        foreignEnabled: _localEewForeign,
      );

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _advisoryLifecycle = AppLifecycleListener(
        onShow: _jmaMegaquakeService.recheckExpiry,
      );
    }
    _mapController = MapController();
    // Preload reference tables before replay or EEW sidebar display.
    unawaited(
      TravelTimeService().ensureLoaded().catchError((Object error) {
        debugPrint('S-wave travel time preload failed: $error');
      }),
    );
    _loadSideInfoAutoShowBeta();
    UiRuntimeFlags.tsunamiSidebarVisibleNotifier.addListener(
      _onTsunamiSidebarChanged,
    );
    UiRuntimeFlags.sideInfoAutoShowBetaNotifier.addListener(
      _onSideInfoAutoShowSettingChanged,
    );
    UiRuntimeFlags.localEewDomesticNotifier.addListener(
      _onLocalEewSettingChanged,
    );
    UiRuntimeFlags.localEewForeignNotifier.addListener(
      _onLocalEewSettingChanged,
    );
    _cmaWeatherService.stateNotifier.addListener(_onCmaWeatherStateChanged);
    _jmaWeatherService.stateNotifier.addListener(_onJmaWeatherStateChanged);
    _jmaLpgmService.latestNotifier.addListener(_onJmaLpgmChanged);
    LocationService().positionListenable.addListener(
      _onLocalWeatherPositionChanged,
    );
    _foregroundAuxSubscription = BackgroundService().onForegroundAuxData.listen(
      _onForegroundAuxData,
    );
    BackgroundService().connectionHostingNotifier.addListener(
      _onConnectionHostingChanged,
    );
    if (!BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _jmaLpgmService.start();
      _jmaMegaquakeService.start();
    }
    // 延迟关联控制器，确保 Provider 已准备好
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<MapStateProvider>().setController(_mapController, this);
      final mapState = context.read<MapStateProvider>();
      RuntimeRenderingProbe.bind(
        this,
        read: () => (
          latitude: _mapController.camera.center.latitude,
          longitude: _mapController.camera.center.longitude,
          zoom: _mapController.camera.zoom,
          autoFollow: mapState.canAutoFollow,
        ),
        move: (camera) {
          mapState.pauseAutoZoom(resumeAfter: const Duration(hours: 1));
          mapState.animatedMoveNoAnimate(
            LatLng(camera.latitude, camera.longitude),
            camera.zoom,
          );
        },
        restore: (camera) {
          mapState.animatedMoveNoAnimate(
            LatLng(camera.latitude, camera.longitude),
            camera.zoom,
          );
          if (camera.autoFollow) mapState.resumeAutoZoom();
        },
      );
      if (_notificationService == null) {
        final service = NotificationService.forApplication(
          context.read<QuakeProvider>(),
          context.read<NotificationSettingsProvider>(),
        );
        _notificationService = service;
        if (service.windowsRustError != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Rust 通知组件不可用，Windows 前台系统通知已停用。'),
            ),
          );
        }
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = !UiScale.isPhone(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncMobileMapViewport();
    });
    if (_cmaWeatherLayoutEnabled == enabled) return;
    _cmaWeatherLayoutEnabled = enabled;
    _syncLocalWeatherActivity();
  }

  void _syncMobileMapViewport() {
    context.read<QuakeProvider>().configureMobileEewCarousel(
      UiScale.isPhone(context),
    );
    context.read<MapStateProvider>().configureMobileViewport(
      enabled: UiScale.isPhone(context) || _desktopWeatherOpen,
      viewport: UiScale.isPhone(context)
          ? _mobileMapViewport
          : MapViewport.weather,
      visible:
          !UiScale.isPhone(context) || _mobileSection != MobileSection.settings,
    );
  }

  void _setDesktopWeather(bool open) {
    if (_desktopWeatherOpen == open) return;
    setState(() {
      _desktopWeatherOpen = open;
      _mobileWeatherMapOpen = false;
    });
    _syncMobileMapViewport();
    _syncLocalWeatherActivity();
  }

  Widget _buildDesktopWeatherEntry() =>
      ValueListenableBuilder<ChinaWeatherHourlyState>(
        valueListenable: _hourlyWeatherService.state,
        builder: (context, state, _) {
          final position = LocationService().currentPosition;
          final china =
              position != null &&
              LocalWeatherRegion.usesChina(
                position.latitude,
                position.longitude,
              );
          final japan =
              position != null &&
              LocalWeatherRegion.usesJapan(
                position.latitude,
                position.longitude,
              );
          return WeatherStatusEntry(
            state: china ? state : const ChinaWeatherHourlyState(),
            alerts: [
              if (china)
                for (final alarm in _cmaWeatherState.observation?.alarms ??
                    const <CmaWeatherAlarm>[])
                  (text: alarm.displayText, color: _cmaAlarmColor(alarm)),
              if (japan)
                for (final alarm in _jmaWeatherState.observation?.alarms ??
                    const <JmaWeatherAlarm>[])
                  (text: alarm.displayText, color: _jmaAlarmColor(alarm)),
            ],
            stationTemperature: china
                ? _cmaWeatherState.observation?.temperature
                : japan
                ? _jmaWeatherState.observation?.temperature
                : null,
            scale: UiScale.topChrome(context),
            onPressed: () => _setDesktopWeather(true),
          );
        },
      );

  @override
  void dispose() {
    _seismicFeed?.dispose();
    _otherInformation?.dispose();
    _advisoryLifecycle?.dispose();
    RuntimeRenderingProbe.unbind(this);
    UiRuntimeFlags.tsunamiSidebarVisibleNotifier.removeListener(
      _onTsunamiSidebarChanged,
    );
    UiRuntimeFlags.sideInfoAutoShowBetaNotifier.removeListener(
      _onSideInfoAutoShowSettingChanged,
    );
    UiRuntimeFlags.localEewDomesticNotifier.removeListener(
      _onLocalEewSettingChanged,
    );
    UiRuntimeFlags.localEewForeignNotifier.removeListener(
      _onLocalEewSettingChanged,
    );
    LocationService().positionListenable.removeListener(
      _onLocalWeatherPositionChanged,
    );
    _cmaWeatherService.stateNotifier.removeListener(_onCmaWeatherStateChanged);
    _jmaWeatherService.stateNotifier.removeListener(_onJmaWeatherStateChanged);
    _jmaLpgmService.latestNotifier.removeListener(_onJmaLpgmChanged);
    _cmaWeatherService.dispose();
    _hourlyWeatherService.dispose();
    _jmaWeatherService.dispose();
    _jmaLpgmService.dispose();
    _jmaMegaquakeService.dispose();
    _foregroundAuxSubscription?.cancel();
    BackgroundService().connectionHostingNotifier.removeListener(
      _onConnectionHostingChanged,
    );
    _infoPageCarousel?.cancel();
    _niedDetectPageCarousel?.cancel();
    _stationDataNotifier.dispose();
    _weatherMapFrameTimes.dispose();
    _weatherPlayback.dispose();
    _historyDrawerOpen.dispose();
    _notificationService?.dispose();
    super.dispose();
  }

  void _onJmaLpgmChanged() {
    if (!mounted) return;
    final bulletin = _jmaLpgmService.latest;
    final provider = context.read<QuakeProvider>();
    if (bulletin == null) {
      if (_lastJmaLpgmEventId.isNotEmpty) {
        provider.clearJmaLpgm(_lastJmaLpgmEventId);
        _lastJmaLpgmEventId = '';
      }
      return;
    }
    _lastJmaLpgmEventId = bulletin.eventId;
    // Forward live cancellations with their identity and clock. Only the
    // provider can coordinate speech with a simultaneous relay delivery.
    if ((kIsWeb && bulletin.isCanceled) ||
        (!bulletin.isCanceled && !bulletin.isActive())) {
      provider.clearJmaLpgm(bulletin.eventId);
      return;
    }
    provider.acceptJmaLpgm(bulletin);
  }

  @override
  Widget build(BuildContext context) {
    final isPhone = UiScale.isPhone(context);
    final desktopSeismic = !isPhone && !_desktopWeatherOpen;
    final actions = desktopSeismic ? _desktopActions(context) : const <Widget>[];
    return Scaffold(
      key: _scaffoldKey,
      drawerScrimColor: Colors.black.withValues(alpha: 0.22),
      drawer: HistoryDrawer(isOpen: _historyDrawerOpen),
      onDrawerChanged: (open) {
        if (mounted) _historyDrawerOpen.value = open;
      },
      body: _buildSectionBody(
        context,
        isPhone,
        Stack(
          children: [
            // 1. 地图视图
            MapBackdropSource(
              child: RuntimePaintGate(
                mapOnly: true,
                child: QuakeMapView(
                  mapController: _mapController,
                  weatherOnly:
                      !isPhone && _desktopWeatherOpen ||
                      isPhone && _mobileMapViewport == MapViewport.weather,
                  weatherMapVisible: _mobileWeatherMapOpen,
                  onWeatherFrameTimes: (times) {
                    if (mounted) _weatherMapFrameTimes.value = times;
                  },
                  weatherPlayback: _weatherPlayback.frame,
                  onStationDataChanged: _onStationDataChanged,
                ),
              ),
            ),

            if (isPhone && _mobileSection == MobileSection.seismic)
              const SourceDashboard(mobile: true),

            // 2. 顶部状态栏
            if (desktopSeismic)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: TopStatusBar(weatherEntry: _buildDesktopWeatherEntry()),
              ),

            // 3. 数据源状态面板
            if (desktopSeismic) const SourceDashboard(),

            // Station summary panel
            if (desktopSeismic)
              ValueListenableBuilder<StationSummaryData>(
                valueListenable: _stationDataNotifier,
                builder: (context, data, child) =>
                    StationDashboard(data: data, phoneMode: isPhone),
              ),

            if (desktopSeismic)
              Positioned(
                top: _rightInfoPanelTop(context),
                right: _sideS(20, context),
                bottom: _rightInfoPanelBottom(context, actions.length),
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 320),
                  curve: Curves.easeOutCubic,
                  offset: _showInfoDrawer ? Offset.zero : const Offset(1.05, 0),
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 260),
                    opacity: _showInfoDrawer ? 1 : 0,
                    child: IgnorePointer(
                      ignoring: !_showInfoDrawer,
                      child: ValueListenableBuilder<StationSummaryData>(
                        valueListenable: _stationDataNotifier,
                        builder: (context, data, child) {
                          return ValueListenableBuilder<JmaLpgmBulletin?>(
                            valueListenable: _jmaLpgmService.latestNotifier,
                            builder: (context, _, child) {
                              return ValueListenableBuilder<
                                List<JmaMegaquakeAdvisory>
                              >(
                                valueListenable:
                                    _jmaMegaquakeService.activeNotifier,
                                builder: (context, _, child) =>
                                    _buildRightInfoDrawer(),
                              );
                            },
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),

            // 3.5 天气预警跑马灯
            if (desktopSeismic)
              Positioned(
                top: UiScale.belowTopBar(context, 12),
                left: _s(20 + 420 + 10, context),
                right: _infoPanelWidth(context) + _s(20 + 10, context),
                child: const WeatherMarquee(),
              ),

            // 4. 左侧预警模块和地震列表
            if (desktopSeismic)
              Positioned(
                top: UiScale.belowTopBar(context, 12),
                left: _s(20, context),
                bottom: AppEdition.isPublic
                    ? _s(20, context)
                    : math.max(
                        _s(20, context),
                        MediaQuery.textScalerOf(context).scale(11) + 6,
                      ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const AlertModule(),
                    SizedBox(height: _s(12, context)),
                    Expanded(
                      child: EqlistPanel(
                        otherInformation: _otherInformationList(context),
                      ),
                    ),
                  ],
                ),
              ),

            if (desktopSeismic)
              const _NiedHypCurveOverlay()
            else if (isPhone && _mobileSection == MobileSection.seismic)
              // Station inference curves belong to the phone live view only.
              ValueListenableBuilder<SeismicMapScope?>(
                valueListenable: seismicMapScope,
                builder: (context, scope, child) => Visibility(
                  visible: scope?.showsStations ?? true,
                  maintainState: true,
                  child: child!,
                ),
                child: const _NiedHypCurveOverlay(),
              ),

            // 6. 功能按钮
            if (desktopSeismic)
              Positioned(
                bottom: _s(_rightActionButtonBottom, context),
                right: _s(20, context),
                child: BackdropGroup(
                  backdropKey: _actionButtonsBackdropKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    spacing: _s(_rightActionButtonGap, context),
                    children: actions,
                  ),
                ),
              ),
            if (isPhone)
              Positioned.fill(
                child: Offstage(
                  offstage: _mobileSection != MobileSection.seismic,
                  child: Stack(children: _buildPhoneOverlays(context)),
                ),
              ),
            if (desktopSeismic && !AppEdition.isPublic)
              Positioned(
                left: _s(20, context),
                bottom: 2,
                child: const DevelopmentEditionLabel(),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionBody(BuildContext context, bool isPhone, Widget mapPage) {
    return Stack(
      children: [
        if (isPhone)
          MobileSectionHost(
            seismic: mapPage,
            weather: _buildPhoneWeather(context),
            weatherMapVisible: _mobileWeatherMapOpen,
            onWeatherMapBack: () =>
                setState(() => _mobileWeatherMapOpen = false),
            onSectionChanged: (section) {
              setState(() {
                _mobileSection = section;
                _mobileWeatherMapOpen = false;
                if (section != MobileSection.settings) {
                  _mobileMapViewport = section == MobileSection.weather
                      ? MapViewport.weather
                      : MapViewport.seismic;
                }
              });
              _syncMobileMapViewport();
              _syncLocalWeatherActivity();
            },
            settingsBuilder: (onBack) =>
                SettingsPage(onBack: onBack, contentTopInset: 66),
          )
        else
          // Only the two separate 8px right panels join this group.
          MapBackdropCacheHost(
            child: BackdropGroup(
              backdropKey: _rightPanelsBackdropKey,
              child: PopScope(
                canPop: !_desktopWeatherOpen,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop) {
                    if (_mobileWeatherMapOpen) {
                      setState(() => _mobileWeatherMapOpen = false);
                    } else {
                      _setDesktopWeather(false);
                    }
                  }
                },
                child: DesktopWeatherWorkspace(
                  active: _desktopWeatherOpen,
                  mapVisible: _mobileWeatherMapOpen,
                  map: mapPage,
                  weather: _desktopWeatherOpen
                      ? _buildPhoneWeather(context, desktop: true)
                      : null,
                ),
              ),
            ),
          ),
        const InAppNotificationOverlay(),
      ],
    );
  }

  OtherInformationList _otherInformationList(BuildContext context) =>
      _otherInformation ??= OtherInformationList(
        megaquake: _jmaMegaquakeService.activeNotifier,
        quake: context.read<QuakeProvider>(),
      );

  SeismicFeed _phoneSeismicFeed(BuildContext context) {
    return _seismicFeed ??= () {
      final quake = context.read<QuakeProvider>();
      return SeismicFeed(
        quake: quake,
        map: context.read<MapStateProvider>(),
        shake: StationEventTracker.instance.currentNiedEvent,
        localIntensity: mobileEewLocalIntensity,
        otherInformation: _otherInformationList(context),
        selector: nativeActiveAlertSelector(
          localIntensity: mobileEewLocalIntensity,
          sCountdown: (event) => mobileEewSCountdown(quake, event),
        ),
      );
    }();
  }

  List<Widget> _buildPhoneOverlays(BuildContext context) {
    final feed = _phoneSeismicFeed(context);
    return [
      Positioned.fill(
        child: MobileSeismicViews(
          feed: feed,
          provider: context.read<QuakeProvider>(),
          stations: Tooltip(
            message: '数据源状态',
            child: GestureDetector(
              onTap: () => showDialog<void>(
                context: context,
                builder: (context) => Dialog(
                  backgroundColor: const Color(0xDD141416),
                  child: SizedBox(
                    height: MediaQuery.sizeOf(context).height * .6,
                    child: _buildPhoneStatusTab(context, (v) => v),
                  ),
                ),
              ),
              child: ValueListenableBuilder<StationSummaryData>(
                valueListenable: _stationDataNotifier,
                builder: (context, data, _) =>
                    StationDashboard(data: data, phoneMode: true),
              ),
            ),
          ),
          sidebarBuilder: (view) =>
              ValueListenableBuilder<StationSummaryData>(
                valueListenable: _stationDataNotifier,
                builder: (context, data, _) =>
                    ValueListenableBuilder<JmaLpgmBulletin?>(
                      valueListenable: _jmaLpgmService.latestNotifier,
                      builder: (context, _, _) =>
                          ValueListenableBuilder<List<JmaMegaquakeAdvisory>>(
                            valueListenable:
                                _jmaMegaquakeService.activeNotifier,
                            builder: (context, _, _) => _buildRightInfoDrawer(
                              include: (key) => _phoneDrawerPageIn(view, key),
                            ),
                          ),
                    ),
              ),
          actions: _buildPhoneActions(context),
          information: AlertModule(
            informationOnly: true,
            informationEvent: () => feed.selectedInformationEvent,
            informationListenable: feed,
            layoutBuilder: (content, strip) => MobileEventListLayout(
              alert: content,
              divider: strip,
              list: EqlistPanel(
                embedded: true,
                otherInformation: _otherInformationList(context),
              ),
              actions: const SizedBox.shrink(),
              initiallyExpanded: true,
            ),
          ),
        ),
      ),
    ];
  }

  Widget _buildPhoneWeather(BuildContext context, {bool desktop = false}) {
    final position = LocationService().currentPosition;
    final china =
        position != null &&
        LocalWeatherRegion.usesChina(position.latitude, position.longitude);
    final japan =
        position != null &&
        LocalWeatherRegion.usesJapan(position.latitude, position.longitude);
    return ValueListenableBuilder<ChinaWeatherHourlyState>(
      valueListenable: _hourlyWeatherService.state,
      builder: (context, state, _) {
        final map = MobileWeatherMap(
          desktop: desktop,
          onClose: desktop ? () => _setDesktopWeather(false) : null,
          playback: _weatherPlayback,
          onBack: () => setState(() => _mobileWeatherMapOpen = false),
          onLocate: () {
            if (!context.read<MapStateProvider>().moveWeatherToLocationView()) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('等待定位信息')));
            }
          },
          frameTimes: _weatherMapFrameTimes,
          station: china
              ? _buildCmaWeatherPanel(context)
              : japan
              ? _buildJmaWeatherPanel(context)
              : _buildWeatherStatus(context, '当地气象暂未覆盖'),
        );
        if (desktop && _mobileWeatherMapOpen) return map;
        final minuteRain = china && state.minuteRain != null
            ? WeatherMinuteRainData(
                headline: state.minuteRain!.headline,
                points: state.minuteRain!.points,
              )
            : null;
        if (desktop)
          return DesktopWeatherHome(
            minuteRain: minuteRain,
            state: china ? state : const ChinaWeatherHourlyState(),
            onBack: () => _setDesktopWeather(false),
            onMap: () => setState(() => _mobileWeatherMapOpen = true),
            onLocate: () {
              if (!context
                  .read<MapStateProvider>()
                  .moveWeatherToLocationView()) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('等待定位信息')));
              }
            },
            onLayers: () => showDialog<void>(
              context: context,
              builder: (_) => Dialog(
                backgroundColor: Colors.transparent,
                child: SizedBox(
                  width: 1080,
                  height: MediaQuery.sizeOf(context).height * .85,
                  child: const SettingsPage(weatherOnly: true),
                ),
              ),
            ),
            locationLabel: japan
                ? (_jmaWeatherState.station?.name ?? '日本当地天气')
                : '',
            stationTemperature: china
                ? _cmaWeatherState.observation?.temperature
                : japan
                ? _jmaWeatherState.observation?.temperature
                : null,
            stationLabel: china
                ? (_cmaWeatherState.station?.name ?? '')
                : japan
                ? (_jmaWeatherState.station?.name ?? '')
                : '',
            feelsLike: china ? _cmaWeatherState.observation?.feelsLike : null,
            station: china
                ? _buildCmaWeatherPanel(context, homeDesktop: desktop)
                : japan
                ? _buildJmaWeatherPanel(context, homeDesktop: desktop)
                : _buildWeatherStatus(
                    context,
                    position == null ? '等待定位信息' : '当地气象暂未覆盖',
                  ),
            details: china
                ? MobileWeatherHomeDetails(
                    state: state,
                    observation: _cmaWeatherState.observation,
                    showTopDivider: false,
                  )
                : const SizedBox.shrink(),
            advice: china
                ? MobileWeatherAdvice(state: state)
                : const SizedBox.shrink(),
            forecastMessage: china
                ? null
                : position == null
                ? '等待定位信息'
                : japan
                ? '日本气象厅预报见气象站信息'
                : '当地天气预报暂未覆盖',
            sourceText: china ? '数据来源：中国天气网、中国气象局' : null,
          );
        return MobileWeatherHome(
          minuteRain: minuteRain,
          sectionTopInset: MobileSectionHost.contentTopInset,
          state: china ? state : const ChinaWeatherHourlyState(),
          mapVisible: _mobileWeatherMapOpen,
          mapOverlay: map,
          onMap: () =>
              setState(() => _mobileWeatherMapOpen = !_mobileWeatherMapOpen),
          locationLabel: japan
              ? (_jmaWeatherState.station?.name ?? '日本当地天气')
              : '',
          stationTemperature: china
              ? _cmaWeatherState.observation?.temperature
              : japan
              ? _jmaWeatherState.observation?.temperature
              : null,
          stationTemperatureLabel: china
              ? (_cmaWeatherState.station?.name ?? '')
              : japan
              ? (_jmaWeatherState.station?.name ?? '')
              : '',
          feelsLike: china ? _cmaWeatherState.observation?.feelsLike : null,
          onLayers: () => showModalBottomSheet<void>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            backgroundColor: Colors.transparent,
            builder: (_) => const FractionallySizedBox(
              heightFactor: .85,
              child: SettingsPage(weatherOnly: true),
            ),
          ),
          onLocate: () {
            if (!context.read<MapStateProvider>().moveWeatherToLocationView()) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('等待定位信息')));
            }
          },
          sourceText: china ? '数据来源：中国天气网、中国气象局' : null,
          advice: china
              ? MobileWeatherAdvice(state: state, compact: true)
              : const SizedBox.shrink(),
          details: china
              ? MobileWeatherHomeDetails(
                  state: state,
                  observation: _cmaWeatherState.observation,
                )
              : const SizedBox.shrink(),
          forecastMessage: china
              ? null
              : position == null
              ? '等待定位信息'
              : japan
              ? '日本气象厅预报见下方气象站信息'
              : '当地天气预报暂未覆盖',
          station: china
              ? _buildCmaWeatherPanel(context, homeDesktop: desktop)
              : japan
              ? _buildJmaWeatherPanel(context, homeDesktop: desktop)
              : _buildWeatherStatus(
                  context,
                  position == null ? '等待定位信息' : '当地气象暂未覆盖',
                ),
        );
      },
    );
  }

  Widget _buildPhoneActions(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildPhoneActionButton(
          context,
          icon: Icons.my_location,
          tooltip: '回到中心',
          onPressed: () =>
              context.read<MapStateProvider>().moveToSystemDefaultView(),
        ),
        const SizedBox(width: 7),
        _buildPhoneActionButton(
          context,
          icon: Icons.history,
          tooltip: '查看历史',
          onPressed: () => _scaffoldKey.currentState?.openDrawer(),
        ),
      ],
    );
  }

  Widget _buildPhoneActionButton(
    BuildContext context, {
    required IconData icon,
    required VoidCallback onPressed,
    String? tooltip,
    Color color = Colors.blueAccent,
    double? buttonSize,
    double? iconSize,
  }) {
    final scale = UiScale.phone(context);
    double s(double value) => value * scale;
    final resolvedButtonSize = buttonSize ?? s(36);
    final resolvedIconSize = iconSize ?? s(20);
    return Tooltip(
      message: tooltip ?? '',
      child: RepaintBoundary(
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
            child: Material(
              color: const Color(0xD01A1A1A),
              shape: const CircleBorder(),
              child: InkWell(
                onTap: onPressed,
                customBorder: const CircleBorder(),
                child: SizedBox.square(
                  dimension: resolvedButtonSize,
                  child: Icon(icon, color: color, size: resolvedIconSize),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPhoneStatusTab(BuildContext context, double Function(double) s) {
    final provider = context.read<QuakeProvider>();
    return ValueListenableBuilder<int>(
      valueListenable: provider.sourceStatusListenable,
      builder: (context, _, child) {
        final globalQuakeEnabled = GlobalQuakeService().isEnabled;
        final jianIclEnabled =
            JianIclService().isEnabled ||
            provider.sourceStatuses[JianIclService.sourceName] != null &&
                provider.sourceStatuses[JianIclService.sourceName] !=
                    SourceStatus.disconnected;
        final chinaEewIclEnabled =
            ChinaEewIclService().isEnabled ||
            provider.sourceStatuses[ChinaEewIclService.sourceName] != null &&
                provider.sourceStatuses[ChinaEewIclService.sourceName] !=
                    SourceStatus.disconnected;
        final rows =
            provider.sourceStatuses.entries
                .where(
                  (entry) =>
                      entry.key != 'CENC' &&
                      entry.key != 'S-net' &&
                      (AppEdition.hasPAlertStations ||
                          entry.key != 'P-Alert') &&
                      (AppEdition.hasGlobalQuake ||
                          entry.key != 'GlobalQuake') &&
                      (AppEdition.hasIcl ||
                          (entry.key != JianIclService.sourceName &&
                              entry.key != ChinaEewIclService.sourceName)) &&
                      (entry.key != 'GlobalQuake' || globalQuakeEnabled) &&
                      (entry.key != JianIclService.sourceName ||
                          jianIclEnabled) &&
                      (entry.key != ChinaEewIclService.sourceName ||
                          chinaEewIclEnabled),
                )
                .toList()
              ..sort((a, b) => a.key.compareTo(b.key));
        return ListView.separated(
          padding: EdgeInsets.fromLTRB(s(14), s(10), s(14), s(24)),
          itemCount: rows.length,
          separatorBuilder: (_, _) => Divider(
            height: s(1),
            color: Colors.white.withValues(alpha: 0.08),
          ),
          itemBuilder: (context, index) {
            final entry = rows[index];
            final online = entry.value.name == 'connected';
            return Padding(
              padding: EdgeInsets.symmetric(vertical: s(9)),
              child: Row(
                children: [
                  Container(
                    width: s(8),
                    height: s(8),
                    decoration: BoxDecoration(
                      color: online ? const Color(0xFF00DC8C) : Colors.white38,
                      shape: BoxShape.circle,
                    ),
                  ),
                  SizedBox(width: s(10)),
                  Expanded(
                    child: Text(
                      entry.key,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.86),
                        fontSize: s(13),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Text(
                    entry.value.name.toUpperCase(),
                    style: TextStyle(
                      color: online
                          ? const Color(0xFF00DC8C)
                          : Colors.white.withValues(alpha: 0.45),
                      fontSize: s(10),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  List<Widget> _desktopActions(BuildContext context) => [
    _buildCircularButton(
      context: context,
      icon: Icons.settings,
      tooltip: '设置',
      onPressed: () {
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const SettingsPage()),
        );
      },
    ),
    _buildCircularButton(
      context: context,
      icon: Icons.history,
      tooltip: '查看历史',
      onPressed: () => _scaffoldKey.currentState?.openDrawer(),
    ),
    _buildCircularButton(
      context: context,
      icon: Icons.my_location,
      tooltip: '回到中心',
      onPressed: () {
        context.read<MapStateProvider>().moveToSystemDefaultView();
      },
    ),
  ];

  Widget _buildCircularButton({
    required BuildContext context,
    required IconData icon,
    required VoidCallback onPressed,
    String? tooltip,
    Color color = Colors.blueAccent,
  }) {
    return Tooltip(
      message: tooltip ?? "",
      child: RepaintBoundary(
        child: ClipOval(
          child: CachedMapBackdropFilter.grouped(
            filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
            child: Material(
              color: const Color(0xCC1A1A1A),
              shape: const CircleBorder(),
              elevation: 0,
              child: InkWell(
                onTap: onPressed,
                customBorder: const CircleBorder(),
                child: SizedBox.square(
                  dimension: _s(_rightActionButtonSize, context),
                  child: Center(
                    child: Icon(icon, color: color, size: _s(24, context)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Phone views split the drawer (plan section 8): the local estimate and
  /// station detection in ①, earthquake attachments and other information
  /// in ②; tsunami pages are replaced by the tsunami view ③.
  static bool _phoneDrawerPageIn(SeismicView view, String key) =>
      switch (view) {
        SeismicView.live =>
          key == _infoPageLocalEew || key == _infoPageNied || key == _infoPageSnet,
        // Plan section 8: CMT and LPGM belong to the selected earthquake;
        // megaquake advisories and volcano bulletins are "other
        // information" in ②'s list with their own detail page.
        SeismicView.information => key == _infoPageCmt || key == _infoPageJmaLpgm,
        SeismicView.tsunami =>
          key == _infoPageJmaTsunami ||
              key == _infoPageNmefcTsunami ||
              key == _infoPagePtwcTsunami ||
              key == _infoPageNtwcTsunami ||
              key == _infoPageIncoisTsunami,
      };

  Widget _buildRightInfoDrawer({bool Function(String key)? include}) {
    return Selector<QuakeProvider, int>(
      selector: (_, qp) {
        final jma = qp.jmaTsunami;
        final nmefc = qp.nmefcTsunami;
        final ptwc = qp.ptwcTsunami;
        final ntwc = qp.ntwcTsunami;
        final incois = qp.incoisTsunami;
        final cmt = _activeCmtMapEvent(qp);
        final volcano = _activeVolcanoEvent(qp);
        return Object.hashAll([
          _tsunamiSidebarVisible,
          qp.unifiedMapRevision,
          qp.currentUnifiedIndex,
          _localEewDomestic,
          _localEewForeign,
          jma,
          jma?.isDisplayableAt(DateTime.now()),
          nmefc,
          nmefc?.isDisplayableAt(DateTime.now()),
          ptwc?.id,
          ptwc?.reportTime,
          ptwc?.isDisplayableAt(DateTime.now()),
          ptwc?.warnAreaJson,
          ntwc?.id,
          ntwc?.reportTime,
          ntwc?.isDisplayableAt(DateTime.now()),
          ntwc?.warnAreaJson,
          incois?.id,
          incois?.reportTime,
          incois?.isDisplayableAt(DateTime.now()),
          incois?.warnAreaJson,
          ...qp.additionalTsunamis.map(
            (e) => Object.hash(e, e.isDisplayableAt(DateTime.now())),
          ),
          _cmtInfoSignature(cmt),
          _volcanoInfoSignature(volcano),
          _jmaLpgmInfoSignature(_activeJmaLpgmBulletin(qp)),
        ]);
      },
      builder: (context, _, child) {
        final provider = context.read<QuakeProvider>();
        final detect = _stationData.niedDetect;
        final hasNied = _hasFormalNiedDetect(_stationData);
        if (!hasNied) _stopNiedDetectPagination();
        final hasSnet = _stationData.snetTopStations.isNotEmpty;
        final jmaTsunami = provider.jmaTsunami;
        final hasJmaTsunami =
            _tsunamiSidebarVisible &&
            jmaTsunami != null &&
            jmaTsunami.isDisplayableAt(DateTime.now());
        final nmefc = provider.nmefcTsunami;
        final hasNmefc =
            _tsunamiSidebarVisible &&
            nmefc != null &&
            nmefc.isDisplayableAt(DateTime.now());
        final ptwc = provider.ptwcTsunami;
        final hasPtwc =
            _tsunamiSidebarVisible &&
            ptwc != null &&
            ptwc.isDisplayableAt(DateTime.now());
        final ntwc = provider.ntwcTsunami;
        final hasNtwc =
            _tsunamiSidebarVisible &&
            ntwc != null &&
            ntwc.isDisplayableAt(DateTime.now());
        final incois = provider.incoisTsunami;
        final hasIncois =
            _tsunamiSidebarVisible &&
            incois != null &&
            incois.isDisplayableAt(DateTime.now());
        final cmt = _activeCmtMapEvent(provider);
        final volcano = _activeVolcanoEvent(provider);
        final localEew = _localEewEvent(provider);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _handleAutoInfoPopup(_stationData, provider);
        });

        final mainPages = <_InfoDrawerPage>[];
        if (localEew != null) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageLocalEew,
              child: LocalEewSidebarPanel(
                event: localEew,
                scale: (value) => _s(value, context),
              ),
            ),
          );
        }
        if (cmt != null) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageCmt,
              child: CmtSidebarPanel(
                event: cmt,
                scale: (value) => _s(value, context),
              ),
            ),
          );
        }
        if (volcano != null) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageVolcano,
              child: VolcanoSidebarPanel(
                event: volcano,
                scale: (value) => _s(value, context),
              ),
            ),
          );
        }
        final jmaLpgm = _activeJmaLpgmBulletin(provider);
        if (jmaLpgm != null) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageJmaLpgm,
              child: JmaLpgmSidebarPanel(
                bulletin: jmaLpgm,
                scale: (value) => _s(value, context),
              ),
            ),
          );
        }
        for (final advisory in _activeJmaMegaquakeAdvisories()) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageKeyForMegaquake(advisory),
              child: JmaMegaquakeSidebarPanel(
                advisory: advisory,
                scale: (value) => _s(value, context),
              ),
            ),
          );
        }
        if (hasNied) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageNied,
              child: _buildDetectStationsArea(context, detect!),
            ),
          );
        }
        if (hasSnet) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageSnet,
              child: UiScale.isPhone(context)
                  ? SingleChildScrollView(child: _buildSnetSection(context))
                  : _buildSnetSection(context),
            ),
          );
        }
        if (hasJmaTsunami) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageJmaTsunami,
              child: _buildTsunamiSection(
                context,
                jmaTsunami,
                jmaTsunami.source.displayLabel,
              ),
            ),
          );
        }
        if (hasNmefc) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageNmefcTsunami,
              child: nmefc.coastalMapUrl.isEmpty
                  ? _buildTsunamiSection(context, nmefc, 'NMEFC')
                  : NmefcCoastalMapPanel(message: nmefc, scale: _s(1, context)),
            ),
          );
          if (nmefc.coastalMapUrl.isNotEmpty) {
            mainPages.add(
              _InfoDrawerPage(
                key: '${_infoPageNmefcTsunami}Data',
                child: _buildTsunamiSection(context, nmefc, 'NMEFC'),
              ),
            );
          }
        }
        if (hasPtwc) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPagePtwcTsunami,
              child: _buildTsunamiSection(context, ptwc, 'PTWC'),
            ),
          );
        }
        if (hasNtwc) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageNtwcTsunami,
              child: _buildTsunamiSection(context, ntwc, 'NTWC'),
            ),
          );
        }
        if (hasIncois) {
          mainPages.add(
            _InfoDrawerPage(
              key: _infoPageIncoisTsunami,
              child: _buildTsunamiSection(context, incois, 'INCOIS'),
            ),
          );
        }
        for (final tsunami in provider.additionalTsunamis) {
          if (!_tsunamiSidebarVisible ||
              !tsunami.isDisplayableAt(DateTime.now()))
            continue;
          mainPages.add(
            _InfoDrawerPage(
              key: '${tsunami.source.name}Tsunami',
              child: _buildTsunamiSection(
                context,
                tsunami,
                tsunami.source.displayLabel,
              ),
            ),
          );
        }
        if (include != null) {
          mainPages.removeWhere((page) => !include(page.key));
        }
        _syncInfoCarouselPages(mainPages);

        final showCarousel = mainPages.isNotEmpty;
        if (UiScale.isPhone(context) &&
            (!showCarousel || !_sideInfoAutoShowBeta)) {
          return const SizedBox.shrink();
        }
        if (showCarousel && _infoPageIndex >= mainPages.length) {
          _infoPageIndex = 0;
        }

        return RepaintBoundary(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(_s(10, context)),
            child: CachedMapBackdropFilter.grouped(
              filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
              child: Container(
                width: _infoPanelWidth(context),
                constraints: BoxConstraints(
                  minHeight: _infoPanelHeightForLayout(context),
                ),
                padding: EdgeInsets.fromLTRB(
                  _s(UiScale.isPhone(context) ? 6 : 12, context),
                  _s(10, context),
                  _s(UiScale.isPhone(context) ? 6 : 12, context),
                  _s(10, context),
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(_s(10, context)),
                  border: Border.all(
                    color: Colors.white12,
                    width: _s(0.5, context),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.max,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 380),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        layoutBuilder: (currentChild, previousChildren) {
                          return Stack(
                            fit: StackFit.expand,
                            children: [...previousChildren, ?currentChild],
                          );
                        },
                        transitionBuilder: (child, animation) {
                          final slide = Tween<Offset>(
                            begin: const Offset(0.08, 0),
                            end: Offset.zero,
                          ).animate(animation);
                          return FadeTransition(
                            opacity: animation,
                            child: SlideTransition(
                              position: slide,
                              child: child,
                            ),
                          );
                        },
                        child: SizedBox.expand(
                          key: ValueKey(
                            showCarousel
                                ? mainPages[_infoPageIndex].key
                                : 'weatherPlaceholder',
                          ),
                          child: _buildInfoSurface(
                            context,
                            showCarousel
                                ? mainPages[_infoPageIndex].child
                                : _buildWeatherPlaceholder(context),
                          ),
                        ),
                      ),
                    ),
                    SizedBox(height: _s(8, context)),
                    Container(
                      height: 1,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.18),
                      ),
                    ),
                    SizedBox(height: _s(6, context)),
                    NiedObservationFooter(
                      data: _stationData,
                      scale: _scale(context),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildInfoSurface(BuildContext context, Widget child) {
    return Container(
      width: double.infinity,
      height: double.infinity,
      padding: EdgeInsets.symmetric(
        horizontal: _s(UiScale.isPhone(context) ? 4 : 8, context),
        vertical: _s(7, context),
      ),
      child: child,
    );
  }

  Widget _buildSnetSection(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Text(
            '[S-Net 海底观测] ${_snetWindowText()}',
            style: TextStyle(
              color: Colors.white70,
              fontSize: _s(12, context),
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        SizedBox(height: _s(4, context)),
        ..._stationData.snetTopStations.map((s) {
          return Padding(
            padding: EdgeInsets.symmetric(vertical: _s(1, context)),
            child: Text(
              '${s.code} 震度 ${_jmaLabelFromIndex(s.jmaIndex)} (${s.shindo.toStringAsFixed(3)})',
              style: TextStyle(
                color: Colors.white,
                fontSize: _s(11, context),
                height: 1.2,
              ),
              maxLines: UiScale.isPhone(context) ? null : 1,
              overflow: UiScale.isPhone(context)
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
            ),
          );
        }),
      ],
    );
  }

  Widget _buildTsunamiSection(
    BuildContext context,
    TsunamiMessage tsunami,
    String sourceLabel,
  ) {
    if (tsunami.source == TsunamiSource.jma && NativeJmaTsunami.supported) {
      return ValueListenableBuilder(
        valueListenable: context.read<QuakeProvider>().jmaTsunamiListenable,
        builder: (context, groups, _) => LayoutBuilder(
          builder: (context, constraints) => JmaTsunamiSidebar(
            groups: groups,
            scale: _s(1, context),
            maxHeight: constraints.maxHeight,
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) => JmaTsunamiSidebar.international(
        message: tsunami,
        scale: _s(1, context),
        maxHeight: constraints.maxHeight,
      ),
    );
  }

  Widget _buildWeatherPlaceholder(BuildContext context) {
    final position = LocationService().currentPosition;
    if (position == null) {
      return _buildWeatherStatus(context, '等待定位信息');
    }
    if (LocalWeatherRegion.usesJapan(position.latitude, position.longitude)) {
      return _buildJmaWeatherPanel(context);
    }
    if (LocalWeatherRegion.usesChina(position.latitude, position.longitude)) {
      return SingleChildScrollView(
        key: const PageStorageKey('desktop-local-weather'),
        child: _buildCmaWeatherPanel(context),
      );
    }
    return _buildWeatherStatus(context, '当地气象暂未覆盖');
  }

  Widget _buildWeatherStatus(BuildContext context, String message) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '气象实况',
          style: TextStyle(
            color: Colors.white70,
            fontSize: _s(13, context),
            fontWeight: FontWeight.w700,
          ),
        ),
        SizedBox(height: _s(4, context)),
        Text(
          message,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.55),
            fontSize: _s(11.5, context),
            fontWeight: FontWeight.w600,
            height: 1.2,
          ),
        ),
      ],
    );
  }

  Widget _buildCmaWeatherPanel(BuildContext context, {bool? homeDesktop}) {
    final observation = _cmaWeatherState.observation;
    if (observation == null) {
      final message = switch (_cmaWeatherState.status) {
        CmaLocalWeatherStatus.noLocation => '等待定位信息',
        CmaLocalWeatherStatus.resolvingStation => '正在查找附近气象站...',
        CmaLocalWeatherStatus.loading => '正在获取气象实况...',
        CmaLocalWeatherStatus.failed => '气象实况暂不可用',
        CmaLocalWeatherStatus.idle || CmaLocalWeatherStatus.ready => '等待气象实况',
      };
      return _buildWeatherStatus(context, message);
    }

    final stationText = _cmaWeatherStationText(observation);
    final readings = <(String, String)>[
      if (_cmaHasNumber(observation.temperature))
        ('瞬时温度', _cmaWeatherNumber(observation.temperature, '℃')),
      if (_cmaHasNumber(observation.feelsLike))
        ('体感温度', _cmaWeatherNumber(observation.feelsLike, '℃')),
      if (_cmaHasNumber(observation.pressure))
        ('地面气压', _cmaWeatherNumber(observation.pressure, 'hPa')),
      if (_cmaHasNumber(observation.humidity))
        ('相对湿度', _cmaWeatherNumber(observation.humidity, '%', digits: 0)),
      if (_cmaHasWindDirection(observation))
        ('2分钟平均风向', _cmaWindDirectionText(observation)),
      if (_cmaHasNumber(observation.windSpeed) ||
          observation.windScale.trim().isNotEmpty)
        ('2分钟平均风速', _cmaWindSpeedText(observation)),
      if (_cmaHasNumber(observation.precipitation))
        ('1小时降水', _cmaWeatherNumber(observation.precipitation, 'mm')),
    ];
    if (homeDesktop != null) {
      String? valueFor(String label) {
        for (final reading in readings) {
          if (reading.$1 == label) return reading.$2;
        }
        return null;
      }
      final wind = [
        valueFor('2分钟平均风向'),
        valueFor('2分钟平均风速'),
      ].whereType<String>().join(' ');
      final rows = <(String, String?)>[
        (homeDesktop ? '瞬时温度' : '实况温', valueFor('瞬时温度')),
        if (homeDesktop) ('体感温度', valueFor('体感温度')),
        (homeDesktop ? '相对湿度' : '湿度', valueFor('相对湿度')),
        if (homeDesktop) ('地面气压', valueFor('地面气压')),
        if (homeDesktop && wind.isNotEmpty) ('2分钟风', wind),
        (homeDesktop ? '1小时降水' : '降水', valueFor('1小时降水')),
      ];
      return WeatherNearbyStation(
        stationText: stationText,
        stationId: observation.station.id,
        timeText: observation.observedAt == null
            ? ''
            : _cmaWeatherTime(observation.observedAt),
        readings: [for (final (label, value) in rows) if (value != null) (label, value)],
        desktop: homeDesktop,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '站点：$stationText（${observation.station.id}）',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.96),
            fontSize: _s(11.8, context),
            fontWeight: FontWeight.w800,
          ),
        ),
        SizedBox(height: _s(3, context)),
        Text(
          observation.observedAt == null
              ? '实况：'
              : '实况：${_cmaWeatherTime(observation.observedAt)}',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.9),
            fontSize: _s(11.5, context),
            fontWeight: FontWeight.w700,
            height: 1.2,
          ),
        ),
        for (final (label, value) in readings)
          _buildCmaWeatherRow(context, label, value),
        for (final alarm in observation.alarms)
          _buildCmaAlarmRow(context, alarm.displayText, _cmaAlarmColor(alarm)),
      ],
    );
  }

  Widget _buildJmaWeatherPanel(BuildContext context, {bool? homeDesktop}) {
    final observation = _jmaWeatherState.observation;
    if (observation == null) {
      final message = switch (_jmaWeatherState.status) {
        JmaLocalWeatherStatus.noLocation => '等待定位信息',
        JmaLocalWeatherStatus.resolvingStation => '正在查找附近观测站...',
        JmaLocalWeatherStatus.loading => '正在获取气象实况...',
        JmaLocalWeatherStatus.failed => '气象实况暂不可用',
        JmaLocalWeatherStatus.idle || JmaLocalWeatherStatus.ready => '等待气象实况',
      };
      return _buildWeatherStatus(context, message);
    }

    final readings = <(String, String)>[
      if (_cmaHasNumber(observation.temperature))
        ('瞬时温度', _cmaWeatherNumber(observation.temperature, '℃')),
      if (_cmaHasNumber(observation.pressure))
        ('地面气压', _cmaWeatherNumber(observation.pressure, 'hPa')),
      if (_cmaHasNumber(observation.humidity))
        ('相对湿度', _cmaWeatherNumber(observation.humidity, '%', digits: 0)),
      if (observation.windDirection.trim().isNotEmpty ||
          _cmaHasNumber(observation.windDirectionDegree))
        ('风向', _jmaWindDirectionText(observation)),
      if (_cmaHasNumber(observation.windSpeed))
        ('风速', _cmaWeatherNumber(observation.windSpeed, 'm/s')),
      if (_cmaHasNumber(observation.precipitation))
        ('1小时降水', _cmaWeatherNumber(observation.precipitation, 'mm')),
      if (_cmaHasNumber(observation.precipitation10m) &&
          observation.precipitation10m! > 0)
        ('10分钟降水', _cmaWeatherNumber(observation.precipitation10m, 'mm')),
      if (formatJmaVisibilityMeters(observation.visibility) case final visText?)
        ('能见度', visText),
      if (observation.forecastSummary.trim().isNotEmpty)
        ('预报', observation.forecastSummary),
    ];
    if (homeDesktop != null) {
      return WeatherNearbyStation(
        stationText: observation.station.name,
        stationId: observation.station.id,
        timeText: observation.observedAt == null
            ? ''
            : '${_cmaWeatherTime(observation.observedAt)} JST',
        readings: readings,
        desktop: homeDesktop,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '站点：${observation.station.name}（${observation.station.id}）',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.96),
            fontSize: _s(11.8, context),
            fontWeight: FontWeight.w800,
          ),
        ),
        SizedBox(height: _s(3, context)),
        Text(
          observation.observedAt == null
              ? '实况：'
              : '实况：${_cmaWeatherTime(observation.observedAt)} JST',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.9),
            fontSize: _s(11.5, context),
            fontWeight: FontWeight.w700,
            height: 1.2,
          ),
        ),
        for (final (label, value) in readings)
          _buildCmaWeatherRow(context, label, value),
        for (final alarm in observation.alarms)
          _buildCmaAlarmRow(context, alarm.displayText, _jmaAlarmColor(alarm)),
      ],
    );
  }

  Widget _buildCmaAlarmRow(
    BuildContext context,
    String value,
    Color valueColor,
  ) {
    final baseStyle = TextStyle(
      fontSize: _s(11.3, context),
      fontWeight: FontWeight.w600,
      height: 1.22,
    );
    return Padding(
      padding: EdgeInsets.only(top: _s(2, context)),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '预警：',
              style: baseStyle.copyWith(
                color: Colors.white.withValues(alpha: 0.86),
              ),
            ),
            TextSpan(
              text: value,
              style: baseStyle.copyWith(color: valueColor),
            ),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  Widget _buildCmaWeatherRow(
    BuildContext context,
    String label,
    String value, {
    bool muted = false,
  }) {
    return Padding(
      padding: EdgeInsets.only(top: _s(2, context)),
      child: Text(
        '$label：$value',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: muted
              ? Colors.white.withValues(alpha: 0.55)
              : Colors.white.withValues(alpha: 0.86),
          fontSize: _s(11.3, context),
          fontWeight: FontWeight.w600,
          height: 1.22,
        ),
      ),
    );
  }

  Color _cmaAlarmColor(CmaWeatherAlarm alarm) {
    switch (alarm.severity.trim().toUpperCase()) {
      case 'RED':
        return const Color(0xFFE74C3C);
      case 'ORANGE':
        return const Color(0xFFE67E22);
      case 'YELLOW':
        return const Color(0xFFEBC033);
      case 'BLUE':
        return const Color(0xFF3498DB);
    }
    switch (alarm.signalLevel.trim()) {
      case '红色':
        return const Color(0xFFE74C3C);
      case '橙色':
        return const Color(0xFFE67E22);
      case '黄色':
        return const Color(0xFFEBC033);
      case '蓝色':
        return const Color(0xFF3498DB);
      default:
        return Colors.white.withValues(alpha: 0.86);
    }
  }

  Color _jmaAlarmColor(JmaWeatherAlarm alarm) {
    switch (alarm.severityRank) {
      case 4:
        return const Color(0xFFAF0000);
      case 3:
        return const Color(0xFFE74C3C);
      case 2:
        return const Color(0xFFEBC033);
      default:
        return Colors.white.withValues(alpha: 0.86);
    }
  }

  String _cmaWeatherStationText(CmaLocalWeatherObservation observation) {
    final parts = observation.locationPath
        .split(RegExp(r'[,，]'))
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty && part != '中国')
        .toList(growable: false);
    return parts.isEmpty ? observation.station.name : parts.join();
  }

  bool _cmaHasNumber(double? value) => value != null && value.isFinite && value.abs() < 9000;

  bool _cmaHasWindDirection(CmaLocalWeatherObservation observation) {
    return observation.windDirection.trim().isNotEmpty ||
        _cmaHasNumber(observation.windDirectionDegree);
  }

  String _cmaWeatherNumber(double? value, String unit, {int digits = 1}) {
    if (value == null || !value.isFinite || value.abs() >= 9000) return '--';
    return '${value.toStringAsFixed(digits)} $unit';
  }

  String _cmaWindSpeedText(CmaLocalWeatherObservation observation) {
    final speed = _cmaHasNumber(observation.windSpeed)
        ? _cmaWeatherNumber(observation.windSpeed, 'm/s')
        : '';
    final scale = observation.windScale.trim();
    if (speed.isEmpty) return scale;
    if (scale.isEmpty) return speed;
    return '$speed（$scale）';
  }

  String _cmaWindDirectionText(CmaLocalWeatherObservation observation) {
    final direction = observation.windDirection.replaceFirst(RegExp(r'风$'), '');
    final label = direction.isEmpty ? '--' : direction;
    final abbreviation = _cmaWindDirectionAbbreviation(direction);
    if (abbreviation != null) return '$label($abbreviation)';
    final degree = observation.windDirectionDegree;
    if (degree == null || !degree.isFinite) return label;
    return '$label(${_cmaWindAbbreviationFromDegree(degree)})';
  }

  String _jmaWindDirectionText(JmaLocalWeatherObservation observation) {
    final direction = observation.windDirection.trim();
    final label = direction.isEmpty ? '--' : direction;
    final abbreviation = _jmaWindDirectionAbbreviation(direction);
    if (abbreviation != null) return '$label($abbreviation)';
    final degree = observation.windDirectionDegree;
    if (degree == null || !degree.isFinite) return label;
    return '$label(${_cmaWindAbbreviationFromDegree(degree)})';
  }

  String? _jmaWindDirectionAbbreviation(String direction) {
    return const {
      '北': 'N',
      '北北东': 'NNE',
      '北东': 'NE',
      '东北东': 'ENE',
      '东': 'E',
      '东南东': 'ESE',
      '南东': 'SE',
      '南南东': 'SSE',
      '南': 'S',
      '南南西': 'SSW',
      '南西': 'SW',
      '西南西': 'WSW',
      '西': 'W',
      '西北西': 'WNW',
      '北西': 'NW',
      '北北西': 'NNW',
    }[direction];
  }

  String? _cmaWindDirectionAbbreviation(String direction) {
    return const {
      '北': 'N',
      '东北': 'NE',
      '东': 'E',
      '东南': 'SE',
      '南': 'S',
      '西南': 'SW',
      '西': 'W',
      '西北': 'NW',
    }[direction];
  }

  String _cmaWindAbbreviationFromDegree(double degree) {
    const labels = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
    final normalized = ((degree % 360) + 360) % 360;
    return labels[((normalized + 22.5) ~/ 45) % labels.length];
  }

  String _cmaWeatherTime(DateTime? time) {
    if (time == null) return '--';
    final month = time.month.toString().padLeft(2, '0');
    final day = time.day.toString().padLeft(2, '0');
    final hour = time.hour.toString().padLeft(2, '0');
    final minute = time.minute.toString().padLeft(2, '0');
    return '$month/$day $hour:$minute';
  }

  String _snetWindowText() {
    final start = _stationData.snetWindowStart;
    final end = _stationData.snetWindowEnd;
    if (start == null || end == null) return '';
    String hm(DateTime t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return '${hm(start)}-${hm(end)}';
  }

  String _jmaLabelFromIndex(int idx) {
    const labels = ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7'];
    return labels[idx.clamp(0, labels.length - 1)];
  }

  Widget _buildDetectStationsArea(
    BuildContext context,
    NiedDetectSummary detect,
  ) {
    const jmaLabels = ['0', '1', '2', '3', '4', '5-', '5+', '6-', '6+', '7'];
    final visualAreas = detect.visualAreas.isNotEmpty
        ? detect.visualAreas
        : _visualAreasFromDetectedStations(detect.detectedStations);
    // Keep strong-detect areas separate from lower-level detected areas.
    final strong = visualAreas.where((s) => s.jmaShindo >= 4).toList();
    final detected = visualAreas
        .where((s) => s.jmaShindo >= 0 && s.jmaShindo < 4)
        .toList();

    Map<String, String> groupByPref(List<NiedDetectVisualArea> entries) {
      final prefMaxShindo = <String, int>{};
      for (final e in entries) {
        final pref = e.name;
        final current = prefMaxShindo[pref] ?? -1;
        if (e.jmaShindo > current) prefMaxShindo[pref] = e.jmaShindo;
      }
      return prefMaxShindo.map((pref, shindo) {
        final label = shindo >= 0 && shindo < jmaLabels.length
            ? jmaLabels[shindo]
            : '?';
        return MapEntry(pref, '$pref($label)');
      });
    }

    const colorStrong = Color(0xFFE74C3C);
    const colorDetected = Color(0xFFE67E22);
    final titleStyle = TextStyle(
      fontSize: _s(12, context),
      fontWeight: FontWeight.w700,
    );
    final textStyle = TextStyle(
      color: Colors.white,
      fontSize: _s(11, context),
      height: 1.35,
    );
    final sections = <_DetectSectionData>[
      if (strong.isNotEmpty)
        _DetectSectionData(
          title: '強い揺れを検出',
          color: colorStrong,
          labels: groupByPref(strong).values.toList(growable: false),
        ),
      if (detected.isNotEmpty)
        _DetectSectionData(
          title: '揺れを検出',
          color: colorDetected,
          labels: groupByPref(detected).values.toList(growable: false),
        ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : _s(180, context);
        final availableHeight = constraints.maxHeight.isFinite
            ? constraints.maxHeight
            : _s(120, context);
        final pages = _paginateDetectSections(
          context: context,
          sections: sections,
          maxWidth: availableWidth,
          maxHeight: availableHeight,
          titleStyle: titleStyle,
          textStyle: textStyle,
        );
        final signature = [
          for (final section in sections)
            '${section.title}:${section.labels.join(',')}',
          availableWidth.round(),
          availableHeight.round(),
          pages.length,
        ].join('|');
        _syncNiedDetectPagination(signature, pages.length);

        if (pages.isEmpty) return const SizedBox.expand();
        final pageIndex = _niedDetectPageIndex.clamp(0, pages.length - 1);
        final page = pages[pageIndex];
        return Stack(
          fit: StackFit.expand,
          children: [
            Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: _s(2, context)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < page.sections.length; i++) ...[
                      if (i > 0) SizedBox(height: _s(6, context)),
                      Center(
                        child: Text(
                          page.sections[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: titleStyle.copyWith(
                            color: page.sections[i].color,
                          ),
                        ),
                      ),
                      SizedBox(height: _s(2, context)),
                      for (final line in page.sections[i].lines)
                        Text(
                          line,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textStyle,
                        ),
                    ],
                  ],
                ),
              ),
            ),
            if (pages.length > 1)
              Positioned(
                right: 0,
                bottom: 0,
                child: Text(
                  '${pageIndex + 1}/${pages.length}',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.5),
                    fontSize: _s(9, context),
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  List<_DetectPageData> _paginateDetectSections({
    required BuildContext context,
    required List<_DetectSectionData> sections,
    required double maxWidth,
    required double maxHeight,
    required TextStyle titleStyle,
    required TextStyle textStyle,
  }) {
    if (sections.isEmpty || maxWidth <= 0 || maxHeight <= 0) return const [];

    final textScaler = MediaQuery.textScalerOf(context);
    double measuredHeight(String text, TextStyle style) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: 1,
      )..layout(maxWidth: maxWidth);
      return painter.height;
    }

    final titleHeight = measuredHeight('強い揺れを検出', titleStyle);
    final lineHeight = measuredHeight('東京都(4)', textStyle);
    final titleGap = _s(2, context);
    final sectionGap = _s(6, context);
    final pageIndicatorReserve = _s(13, context);
    final verticalPadding = _s(4, context);
    final pageHeight = math.max(
      titleHeight + titleGap + lineHeight,
      maxHeight - pageIndicatorReserve - verticalPadding,
    );

    final pages = <_DetectPageData>[];
    var currentSections = <_DetectPageSectionData>[];
    var remainingHeight = pageHeight;

    void commitPage() {
      if (currentSections.isEmpty) return;
      pages.add(_DetectPageData(sections: currentSections));
      currentSections = <_DetectPageSectionData>[];
      remainingHeight = pageHeight;
    }

    for (final section in sections) {
      final lines = _wrapDetectLabels(
        context: context,
        labels: section.labels,
        maxWidth: maxWidth,
        style: textStyle,
      );
      var lineIndex = 0;
      while (lineIndex < lines.length) {
        final leadingGap = currentSections.isEmpty ? 0.0 : sectionGap;
        final headerHeight = leadingGap + titleHeight + titleGap;
        if (currentSections.isNotEmpty &&
            remainingHeight < headerHeight + lineHeight) {
          commitPage();
          continue;
        }

        final lineCapacity = math.max(
          1,
          ((remainingHeight - headerHeight) / lineHeight).floor(),
        );
        final end = math.min(lines.length, lineIndex + lineCapacity);
        final pageLines = lines.sublist(lineIndex, end);
        currentSections.add(
          _DetectPageSectionData(
            title: section.title,
            color: section.color,
            lines: pageLines,
          ),
        );
        remainingHeight -= headerHeight + pageLines.length * lineHeight;
        lineIndex = end;
        if (lineIndex < lines.length) commitPage();
      }
    }
    commitPage();
    return pages;
  }

  List<String> _wrapDetectLabels({
    required BuildContext context,
    required List<String> labels,
    required double maxWidth,
    required TextStyle style,
  }) {
    if (labels.isEmpty) return const [];
    final textScaler = MediaQuery.textScalerOf(context);
    bool fits(String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: 1,
      )..layout(maxWidth: maxWidth);
      return !painter.didExceedMaxLines && painter.width <= maxWidth;
    }

    final lines = <String>[];
    var current = '';
    for (final label in labels) {
      if (UiScale.isPhone(context)) {
        if (current.isNotEmpty) {
          lines.add(current);
          current = '';
        }
        var line = '';
        for (final char in label.characters) {
          if (line.isNotEmpty && !fits('$line$char')) {
            lines.add(line);
            line = '';
          }
          line += char;
        }
        if (line.isNotEmpty) lines.add(line);
        continue;
      }
      final candidate = current.isEmpty ? label : '$current  $label';
      if (current.isNotEmpty && !fits(candidate)) {
        lines.add(current);
        current = label;
      } else {
        current = candidate;
      }
    }
    if (current.isNotEmpty) lines.add(current);
    return lines;
  }

  List<NiedDetectVisualArea> _visualAreasFromDetectedStations(
    List<DetectedStationEntry> stations,
  ) {
    final prefMax = <String, int>{};
    for (final station in stations) {
      final name = station.prefecture.isNotEmpty
          ? station.prefecture
          : station.code;
      final current = prefMax[name] ?? -1;
      if (station.jmaIndex > current) prefMax[name] = station.jmaIndex;
    }
    return prefMax.entries
        .map(
          (entry) =>
              NiedDetectVisualArea(name: entry.key, jmaShindo: entry.value),
        )
        .toList(growable: false);
  }

  Future<void> _loadSideInfoAutoShowBeta() async {
    final prefs = await SharedPreferences.getInstance();
    UiRuntimeFlags.restoreTsunamiSidebarVisible(prefs);
    final enabled = prefs.getBool(_sideInfoAutoShowBetaKey) ?? true;
    final domestic = prefs.getBool(UiRuntimeFlags.localEewDomesticKey) ?? true;
    final foreign = prefs.getBool(UiRuntimeFlags.localEewForeignKey) ?? false;
    if (!mounted) return;
    setState(() {
      _sideInfoSettingLoaded = true;
      _sideInfoAutoShowBeta = enabled;
      _localEewDomestic = domestic;
      _localEewForeign = foreign;
      _showInfoDrawer = enabled;
    });
    _syncLocalWeatherActivity();
    UiRuntimeFlags.sideInfoAutoShowBetaNotifier.value = enabled;
    UiRuntimeFlags.localEewDomesticNotifier.value = domestic;
    UiRuntimeFlags.localEewForeignNotifier.value = foreign;
  }

  void _onLocalEewSettingChanged() {
    if (!mounted) return;
    final domestic = UiRuntimeFlags.localEewDomesticNotifier.value;
    final foreign = UiRuntimeFlags.localEewForeignNotifier.value;
    if (_localEewDomestic == domestic && _localEewForeign == foreign) return;
    setState(() {
      _localEewDomestic = domestic;
      _localEewForeign = foreign;
    });
  }

  void _onSideInfoAutoShowSettingChanged() {
    if (!mounted) return;
    final enabled = UiRuntimeFlags.sideInfoAutoShowBetaNotifier.value;
    if (_sideInfoAutoShowBeta == enabled) return;
    setState(() {
      _sideInfoAutoShowBeta = enabled;
      _showInfoDrawer = enabled;
    });
    _syncLocalWeatherActivity();
  }

  void _onCmaWeatherStateChanged() {
    if (!mounted) return;
    final state = _cmaWeatherService.stateNotifier.value;
    setState(() {
      _cmaWeatherState = state;
    });
    context.read<QuakeProvider>().syncCmaStationWeatherAlarms(
      state.observation,
    );
  }

  void _onForegroundAuxData(Map<String, dynamic> payload) {
    if (!mounted ||
        !BackgroundService().isAndroidConnectionHostedByForegroundService) {
      return;
    }
    switch (payload['kind']) {
      case 'cmaWeather':
        _cmaWeatherService.ingestExternalState(
          ForegroundStationPayload.decodeCmaWeather(payload),
        );
      case 'jmaWeather':
        _jmaWeatherService.ingestExternalState(
          ForegroundStationPayload.decodeJmaWeather(payload),
        );
      case 'jmaLpgm':
        final raw = payload['bulletin'];
        _jmaLpgmService.ingestExternal(
          raw is Map
              ? JmaLpgmBulletin.fromMap(Map<dynamic, dynamic>.from(raw))
              : null,
        );
      case 'jmaMegaquake':
        final raw = payload['items'];
        if (raw is! List) return;
        _jmaMegaquakeService.ingestExternal(
          raw
              .whereType<Map>()
              .map(
                (item) => JmaMegaquakeAdvisory.fromMap(
                  Map<dynamic, dynamic>.from(item),
                ),
              )
              .toList(growable: false),
        );
    }
  }

  void _onConnectionHostingChanged() {
    if (!mounted) return;
    final hosted =
        BackgroundService().isAndroidConnectionHostedByForegroundService;
    if (hosted) {
      _jmaLpgmService.stop();
      _jmaMegaquakeService.stop();
    } else {
      _jmaLpgmService.start();
      _jmaMegaquakeService.start();
    }
    _syncLocalWeatherActivity();
  }

  void _onJmaWeatherStateChanged() {
    if (!mounted) return;
    final state = _jmaWeatherService.stateNotifier.value;
    setState(() {
      _jmaWeatherState = state;
    });
    context.read<QuakeProvider>().syncJmaStationWeatherAlarms(
      state.observation,
    );
  }

  void _onLocalWeatherPositionChanged() {
    _syncHourlyWeatherActivity();
    if (!_weatherVisible) return;
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      return;
    }
    final position = LocationService().currentPosition;
    if (position == null) {
      _cmaWeatherService.clearLocation();
      _jmaWeatherService.clearLocation();
      return;
    }
    final lat = position.latitude;
    final lng = position.longitude;
    if (LocalWeatherRegion.usesJapan(lat, lng)) {
      _cmaWeatherService.pause();
      unawaited(_jmaWeatherService.startForLocation(lat, lng));
      return;
    }
    if (LocalWeatherRegion.usesChina(lat, lng)) {
      _jmaWeatherService.pause();
      unawaited(_cmaWeatherService.startForLocation(lat, lng));
      return;
    }
    _cmaWeatherService.pause();
    _jmaWeatherService.pause();
  }

  void _syncLocalWeatherActivity() {
    _syncHourlyWeatherActivity();
    if (BackgroundService().isAndroidConnectionHostedByForegroundService) {
      _cmaWeatherService.pause(clearState: false);
      _jmaWeatherService.pause(clearState: false);
      if (_weatherVisible) BackgroundService().requestLocalWeatherState();
      return;
    }
    if (!_sideInfoSettingLoaded || !_weatherVisible) {
      _cmaWeatherService.pause();
      _jmaWeatherService.pause();
      return;
    }
    _onLocalWeatherPositionChanged();
  }

  void _syncHourlyWeatherActivity() {
    final position = LocationService().currentPosition;
    if (!_sideInfoSettingLoaded || !_weatherVisible) {
      _hourlyWeatherService.pause();
      return;
    }
    if (position == null ||
        !LocalWeatherRegion.usesChina(position.latitude, position.longitude)) {
      _hourlyWeatherService.pause(clear: true);
      return;
    }
    unawaited(
      _hourlyWeatherService.startForLocation(
        position.latitude,
        position.longitude,
      ),
    );
  }

  void _onStationDataChanged(StationSummaryData data) {
    UiPeakProfiler.begin('summary.onChanged');
    try {
      if (!mounted) return;
      final signature =
          data.preparedUiSignature ?? _stationDataUiSignature(data);
      if (signature != _lastStationDataUiSignature) {
        _lastStationDataUiSignature = signature;
        _stationData = data;
        _stationDataNotifier.value = data;
      } else {
        _stationData = data;
      }
      final provider = context.read<QuakeProvider>();
      _handleAutoInfoPopup(data, provider);
    } finally {
      UiPeakProfiler.end('summary.onChanged');
    }
  }

  String _stationDataUiSignature(StationSummaryData data) {
    final seis = data.seisJsStation;
    final seisMax = data.seisJsMaxStation;
    final nied = data.niedMaxStation;
    final trea = data.treaMaxStation;
    final kma = data.kmaMaxStation;
    final pAlert = data.pAlertMaxStation;
    final snetMax = data.snetTopStations.isEmpty
        ? -1
        : data.snetTopStations.first.jmaIndex;
    return [
      seis?.shindo ?? -1,
      seis?.maxIntensity.toStringAsFixed(2) ?? '-',
      seis?.pga.toStringAsFixed(1) ?? '-',
      seisMax?.intensity.toStringAsFixed(2) ?? '-',
      nied?.level ?? -1,
      trea?.currentIntensity.toStringAsFixed(1) ?? '-',
      kma?.intensity ?? -3,
      snetMax,
      pAlert?.shindoClass ?? -1,
      _niedDetectUiSignature(data.niedDetect),
      _snetUiSignature(data),
      data.niedMotion,
      data.lpgmMaxSva?.toStringAsFixed(3) ?? '-',
      data.lpgmMaxClass ?? -1,
    ].join('|');
  }

  String _niedDetectUiSignature(NiedDetectSummary? detect) {
    if (detect == null) return '-';
    final prefMax = <String, int>{};
    final visualAreas = detect.visualAreas.isNotEmpty
        ? detect.visualAreas
        : _visualAreasFromDetectedStations(detect.detectedStations);
    for (final entry in visualAreas) {
      final pref = entry.name;
      final current = prefMax[pref] ?? -1;
      if (entry.jmaShindo > current) prefMax[pref] = entry.jmaShindo;
    }
    final prefSignature =
        (prefMax.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))
            .map((entry) => '${entry.key}:${entry.value}')
            .join(',');
    return [
      detect.stage,
      detect.weakCount,
      detect.detectedCount,
      detect.strongCount,
      detect.maxShindo,
      detect.visualGridCount,
      visualAreas.length,
      prefSignature,
    ].join(',');
  }

  String _snetUiSignature(StationSummaryData data) {
    final topStations = data.snetTopStations
        .map((s) => '${s.code}:${s.jmaIndex}:${s.shindo.toStringAsFixed(3)}')
        .join(',');
    return [
      _hmSignature(data.snetWindowStart),
      _hmSignature(data.snetWindowEnd),
      topStations,
    ].join(',');
  }

  String _hmSignature(DateTime? time) {
    if (time == null) return '-';
    return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  }

  QuakeMessage? _activeCmtMapEvent(QuakeProvider provider) {
    final selected = provider.historyInfoDisplayEvent?.rawEvent;
    if (selected != null && _isCmtSource(selected.source)) return selected;
    final unified = provider.unifiedEvents;
    final mapEvents = provider.unifiedMapEvents;
    if (unified.isEmpty || unified.length != mapEvents.length) return null;

    final currentIndex = provider.currentUnifiedIndex;
    if (currentIndex >= 0 &&
        currentIndex < unified.length &&
        _isCmtSource(mapEvents[currentIndex].source)) {
      return mapEvents[currentIndex];
    }

    var selectedIndex = -1;
    DateTime? latestArrival;
    for (var index = 0; index < unified.length; index++) {
      if (!_isCmtSource(mapEvents[index].source)) continue;
      final arrivedAt = unified[index].arrivedAt ?? unified[index].originTime;
      if (selectedIndex < 0 ||
          (arrivedAt != null &&
              (latestArrival == null || arrivedAt.isAfter(latestArrival)))) {
        selectedIndex = index;
        latestArrival = arrivedAt;
      }
    }
    return selectedIndex < 0 ? null : mapEvents[selectedIndex];
  }

  bool _isCmtSource(QuakeSourceType source) {
    return source == QuakeSourceType.fssnCmt ||
        source == QuakeSourceType.cencCmt ||
        source == QuakeSourceType.usgsCmt ||
        source == QuakeSourceType.jmaCmt ||
        source == QuakeSourceType.fnetCmt ||
        source == QuakeSourceType.hinetAquaCmt;
  }

  String _cmtInfoSignature(QuakeMessage? event) {
    if (event == null) return '-';
    final metadata = event.cmtMetadata;
    return [
      event.source.name,
      event.eventId,
      event.nodalPlane1,
      event.nodalPlane2,
      event.centroidDepth,
      event.momentTensor?.toMap(),
      metadata?.toMap(),
    ].join('|');
  }

  UnifiedQuakeData? _activeVolcanoEvent(QuakeProvider provider) {
    return selectVolcanoSidebarEvent(
      provider.unifiedEvents,
      provider.currentUnifiedIndex,
    );
  }

  String _volcanoInfoSignature(UnifiedQuakeData? event) {
    final volcano = event?.volcanoEvent;
    if (event == null || volcano == null) return '-';
    return [
      event.eventId,
      volcano.kindCode,
      volcano.updates,
      volcano.infoTypeName,
      event.reportTime,
    ].join('|');
  }

  JmaLpgmBulletin? _activeJmaLpgmBulletin([QuakeProvider? provider]) {
    final quakeProvider = provider ?? context.read<QuakeProvider>();
    final candidates = <JmaLpgmBulletin>[
      if (_jmaLpgmService.latest case final JmaLpgmBulletin official
          when official.isActive() &&
              !quakeProvider.isCombinedJmaLpgm(official))
        official,
      for (final event in quakeProvider.unifiedEvents)
        if (event.isJmaLpgm &&
            event.jmaLpgmBulletin != null &&
            event.jmaLpgmBulletin!.isActive())
          event.jmaLpgmBulletin!,
    ];
    if (candidates.isEmpty) return null;
    // Prefer the most complete report of the latest earthquake. A relay
    // summary must not replace the official region/station observations.
    candidates.sort((left, right) {
      final time =
          (right.originTime ??
                  right.reportTime ??
                  DateTime.fromMillisecondsSinceEpoch(0))
              .compareTo(
                left.originTime ??
                    left.reportTime ??
                    DateTime.fromMillisecondsSinceEpoch(0),
              );
      if (time != 0) return time;
      final completeness = (right.stations.length * 10 + right.regions.length)
          .compareTo(left.stations.length * 10 + left.regions.length);
      if (completeness != 0) return completeness;
      return right.serial.compareTo(left.serial);
    });
    return candidates.first;
  }

  String _jmaLpgmInfoSignature(JmaLpgmBulletin? bulletin) {
    return bulletin?.signature ?? '-';
  }

  List<JmaMegaquakeAdvisory> _activeJmaMegaquakeAdvisories() {
    return _jmaMegaquakeService.active
        .where((advisory) => advisory.isActive())
        .toList();
  }

  String _jmaMegaquakeInfoSignature(List<JmaMegaquakeAdvisory> advisories) {
    if (advisories.isEmpty) return '-';
    return advisories.map((advisory) => advisory.signature).join('||');
  }

  String _infoPageKeyForMegaquake(JmaMegaquakeAdvisory advisory) {
    return switch (advisory.family) {
      JmaMegaquakeFamily.nankai => _infoPageJmaMegaquakeNankai,
      JmaMegaquakeFamily.hokkaidoSanriku => _infoPageJmaMegaquakeHokkaido,
    };
  }

  void _syncInfoCarouselPages(List<_InfoDrawerPage> pages) {
    final pageKeys = pages.map((p) => p.key).toList();
    final keysSignature = pageKeys.join('|');
    final pendingKey = _pendingInfoPageKey;
    final pendingIndex = pendingKey == null ? -1 : pageKeys.indexOf(pendingKey);
    if (keysSignature == _lastInfoPageKeysSignature && pendingIndex < 0) {
      return;
    }

    final currentKey =
        _infoPageIndex >= 0 && _infoPageIndex < _lastInfoPageKeys.length
        ? _lastInfoPageKeys[_infoPageIndex]
        : null;

    _infoPageCarousel?.cancel();
    if (pages.isEmpty) {
      _infoPageIndex = 0;
    } else if (pendingIndex >= 0) {
      _infoPageIndex = pendingIndex;
      _pendingInfoPageKey = null;
    } else if (pendingKey != null) {
      _pendingInfoPageKey = null;
      if (currentKey != null && pageKeys.contains(currentKey)) {
        _infoPageIndex = pageKeys.indexOf(currentKey);
      } else if (_infoPageIndex >= pages.length) {
        _infoPageIndex = 0;
      }
    } else if (currentKey != null && pageKeys.contains(currentKey)) {
      _infoPageIndex = pageKeys.indexOf(currentKey);
    } else if (_infoPageIndex >= pages.length) {
      _infoPageIndex = 0;
    }

    _lastInfoPageKeys = pageKeys;
    _lastInfoPageKeysSignature = keysSignature;
    if (pages.length > 1) {
      _infoPageCarousel = Timer.periodic(const Duration(seconds: 5), (_) {
        if (!mounted) return;
        setState(() {
          _infoPageIndex = (_infoPageIndex + 1) % pages.length;
        });
      });
    }
  }

  void _syncNiedDetectPagination(String signature, int pageCount) {
    if (!_showInfoDrawer) {
      _stopNiedDetectPagination();
      return;
    }
    if (_niedDetectPageSignature == signature &&
        _niedDetectPageCount == pageCount) {
      return;
    }

    _niedDetectPageCarousel?.cancel();
    _niedDetectPageCarousel = null;
    _niedDetectPageSignature = signature;
    _niedDetectPageCount = pageCount;
    _niedDetectPageIndex = 0;
    if (pageCount <= 1) return;

    _niedDetectPageCarousel = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || !_showInfoDrawer || _niedDetectPageCount <= 1) return;
      final currentInfoKey =
          _infoPageIndex >= 0 && _infoPageIndex < _lastInfoPageKeys.length
          ? _lastInfoPageKeys[_infoPageIndex]
          : null;
      if (currentInfoKey != _infoPageNied) return;
      setState(() {
        _niedDetectPageIndex =
            (_niedDetectPageIndex + 1) % _niedDetectPageCount;
      });
    });
  }

  void _stopNiedDetectPagination() {
    _niedDetectPageCarousel?.cancel();
    _niedDetectPageCarousel = null;
    _niedDetectPageSignature = '';
    _niedDetectPageCount = 0;
    _niedDetectPageIndex = 0;
  }

  void _handleAutoInfoPopup(StationSummaryData data, QuakeProvider provider) {
    if (!_sideInfoAutoShowBeta) return;

    final localEew = _localEewEvent(provider);
    final localEewSignature = localEew == null
        ? '-'
        : '${localEew.source}|${localEew.eventId}|${localEew.originTime}';
    final detectTriggered = _hasFormalNiedDetect(data);
    final snetTriggered = data.snetTopStations.isNotEmpty;
    final jmaTsunami = provider.jmaTsunami;
    final nmefcTsunami = provider.nmefcTsunami;
    final ptwcTsunami = provider.ptwcTsunami;
    final ntwcTsunami = provider.ntwcTsunami;
    final incoisTsunami = provider.incoisTsunami;
    final now = DateTime.now();
    final jmaTsunamiTriggered =
        _tsunamiSidebarVisible &&
        jmaTsunami != null &&
        jmaTsunami.isDisplayableAt(now);
    final nmefcTsunamiTriggered =
        _tsunamiSidebarVisible &&
        nmefcTsunami?.isActive == true &&
        nmefcTsunami!.isDisplayableAt(now);
    final ptwcTsunamiTriggered =
        _tsunamiSidebarVisible &&
        ptwcTsunami?.isActive == true &&
        ptwcTsunami!.isDisplayableAt(now);
    final ntwcTsunamiTriggered =
        _tsunamiSidebarVisible &&
        ntwcTsunami?.isActive == true &&
        ntwcTsunami!.isDisplayableAt(now);
    final incoisTsunamiTriggered =
        _tsunamiSidebarVisible &&
        incoisTsunami?.isActive == true &&
        incoisTsunami!.isDisplayableAt(now);
    final additionalTsunamis = provider.additionalTsunamis
        .where(
          (e) =>
              _tsunamiSidebarVisible &&
              e.isActive &&
              e.isDisplayableAt(now),
        )
        .toList();
    String additionalSignature(TsunamiMessage e) =>
        '${e.eventId}|${e.id}|${e.reportNumber}|${e.status}';
    final additionalTsunamiSignature = additionalTsunamis
        .map(additionalSignature)
        .join('|');
    final cmt = _activeCmtMapEvent(provider);
    final cmtSignature = _cmtInfoSignature(cmt);
    final cmtTriggered = cmt != null;
    final volcano = _activeVolcanoEvent(provider);
    final volcanoSignature = _volcanoInfoSignature(volcano);
    final volcanoTriggered = volcano != null;
    final jmaLpgm = _activeJmaLpgmBulletin(provider);
    final jmaLpgmSignature = _jmaLpgmInfoSignature(jmaLpgm);
    final jmaLpgmTriggered = jmaLpgm != null;
    final megaquakeAdvisories = _activeJmaMegaquakeAdvisories();
    final megaquakeSignature = _jmaMegaquakeInfoSignature(megaquakeAdvisories);
    final megaquakeTriggered = megaquakeAdvisories.isNotEmpty;
    final shouldShow = _hasAutoInfoContent(data, provider);

    if (!shouldShow) {
      _lastAutoTriggerSignature = null;
      _lastNiedInfoSignature = '-';
      _lastLocalEewInfoSignature = '-';
      _lastSnetInfoSignature = '-';
      _lastJmaTsunamiInfoSignature = '-';
      _lastNmefcTsunamiInfoSignature = '-';
      _lastPtwcTsunamiInfoSignature = '-';
      _lastNtwcTsunamiInfoSignature = '-';
      _lastIncoisTsunamiInfoSignature = '-';
      _lastAdditionalTsunamiInfoSignatures.clear();
      _lastCmtInfoSignature = '-';
      _lastVolcanoInfoSignature = '-';
      _lastJmaLpgmInfoSignature = '-';
      _lastJmaMegaquakeInfoSignature = '-';
      _pendingInfoPageKey = null;
      return;
    }

    final snetTopCode = data.snetTopStations.isEmpty
        ? '-'
        : data.snetTopStations.first.code;
    final snetTopJma = data.snetTopStations.isEmpty
        ? -1
        : data.snetTopStations.first.jmaIndex;
    final niedSignature = detectTriggered
        ? (data.preparedDetectUiSignature ??
              _niedDetectUiSignature(data.niedDetect))
        : '-';
    final snetSignature = snetTriggered
        ? '$snetTopCode|$snetTopJma|${data.snetTopStations.length}'
        : '-';
    final jmaTsunamiSignature = jmaTsunamiTriggered
        ? '${jmaTsunami.id}|${jmaTsunami.reportTime}|${jmaTsunami.grade.name}|${jmaTsunami.warnAreaJson}'
        : '-';
    final nmefcTsunamiSignature = nmefcTsunamiTriggered
        ? '${nmefcTsunami.id}|${nmefcTsunami.reportNumber}|${nmefcTsunami.reportTime}|${nmefcTsunami.status}|${nmefcTsunami.areas.length}|${nmefcTsunami.observations.length}'
        : '-';
    final ptwcTsunamiSignature = ptwcTsunamiTriggered
        ? '${ptwcTsunami.id}|${ptwcTsunami.status}|${ptwcTsunami.grade.name}'
        : '-';
    final ntwcTsunamiSignature = ntwcTsunamiTriggered
        ? '${ntwcTsunami.id}|${ntwcTsunami.status}|${ntwcTsunami.grade.name}'
        : '-';
    final incoisTsunamiSignature = incoisTsunamiTriggered
        ? '${incoisTsunami.id}|${incoisTsunami.status}|${incoisTsunami.grade.name}'
        : '-';
    final signature =
        '$localEewSignature|$niedSignature|$snetSignature|$jmaTsunamiSignature|$nmefcTsunamiSignature|$ptwcTsunamiSignature|$ntwcTsunamiSignature|$incoisTsunamiSignature|$additionalTsunamiSignature|$cmtSignature|$volcanoSignature|$jmaLpgmSignature|$megaquakeSignature';
    if (signature == _lastAutoTriggerSignature) {
      return;
    }
    _lastAutoTriggerSignature = signature;

    String? focusPageKey;
    if (detectTriggered && niedSignature != _lastNiedInfoSignature) {
      focusPageKey = _infoPageNied;
    }
    if (snetTriggered && snetSignature != _lastSnetInfoSignature) {
      focusPageKey = _infoPageSnet;
    }
    if (jmaTsunamiTriggered &&
        jmaTsunamiSignature != _lastJmaTsunamiInfoSignature) {
      focusPageKey = _infoPageJmaTsunami;
    }
    if (nmefcTsunamiTriggered &&
        nmefcTsunamiSignature != _lastNmefcTsunamiInfoSignature) {
      focusPageKey = _infoPageNmefcTsunami;
    }
    if (ptwcTsunamiTriggered &&
        ptwcTsunamiSignature != _lastPtwcTsunamiInfoSignature) {
      focusPageKey = _infoPagePtwcTsunami;
    }
    if (ntwcTsunamiTriggered &&
        ntwcTsunamiSignature != _lastNtwcTsunamiInfoSignature) {
      focusPageKey = _infoPageNtwcTsunami;
    }
    if (incoisTsunamiTriggered &&
        incoisTsunamiSignature != _lastIncoisTsunamiInfoSignature) {
      focusPageKey = _infoPageIncoisTsunami;
    }
    for (final tsunami in additionalTsunamis) {
      if (additionalSignature(tsunami) !=
          _lastAdditionalTsunamiInfoSignatures[tsunami.source]) {
        focusPageKey = '${tsunami.source.name}Tsunami';
      }
    }
    if (cmtTriggered && cmtSignature != _lastCmtInfoSignature) {
      focusPageKey = _infoPageCmt;
    }
    if (volcanoTriggered && volcanoSignature != _lastVolcanoInfoSignature) {
      focusPageKey = _infoPageVolcano;
    }
    if (jmaLpgmTriggered && jmaLpgmSignature != _lastJmaLpgmInfoSignature) {
      focusPageKey = _infoPageJmaLpgm;
    }
    if (megaquakeTriggered &&
        megaquakeSignature != _lastJmaMegaquakeInfoSignature) {
      focusPageKey = _infoPageKeyForMegaquake(megaquakeAdvisories.first);
    }
    if (localEew != null && localEewSignature != _lastLocalEewInfoSignature) {
      focusPageKey = _infoPageLocalEew;
    }
    _lastLocalEewInfoSignature = localEewSignature;
    _lastNiedInfoSignature = niedSignature;
    _lastSnetInfoSignature = snetSignature;
    _lastJmaTsunamiInfoSignature = jmaTsunamiSignature;
    _lastNmefcTsunamiInfoSignature = nmefcTsunamiSignature;
    _lastPtwcTsunamiInfoSignature = ptwcTsunamiSignature;
    _lastNtwcTsunamiInfoSignature = ntwcTsunamiSignature;
    _lastIncoisTsunamiInfoSignature = incoisTsunamiSignature;
    _lastAdditionalTsunamiInfoSignatures
      ..clear()
      ..addEntries(
        additionalTsunamis.map(
          (e) => MapEntry(e.source, additionalSignature(e)),
        ),
      );
    _lastCmtInfoSignature = cmtSignature;
    _lastVolcanoInfoSignature = volcanoSignature;
    _lastJmaLpgmInfoSignature = jmaLpgmSignature;
    _lastJmaMegaquakeInfoSignature = megaquakeSignature;

    if (focusPageKey != null && _pendingInfoPageKey != focusPageKey) {
      setState(() {
        _pendingInfoPageKey = focusPageKey;
      });
    }
  }
}

class _InfoDrawerPage {
  final String key;
  final Widget child;

  const _InfoDrawerPage({required this.key, required this.child});
}

class _DetectSectionData {
  const _DetectSectionData({
    required this.title,
    required this.color,
    required this.labels,
  });

  final String title;
  final Color color;
  final List<String> labels;
}

class _DetectPageSectionData {
  const _DetectPageSectionData({
    required this.title,
    required this.color,
    required this.lines,
  });

  final String title;
  final Color color;
  final List<String> lines;
}

class _DetectPageData {
  const _DetectPageData({required this.sections});

  final List<_DetectPageSectionData> sections;
}

class _NiedHypCurveOverlay extends StatefulWidget {
  const _NiedHypCurveOverlay({super.key, this.prepareInBackground = true});

  final bool prepareInBackground;

  @override
  State<_NiedHypCurveOverlay> createState() => _NiedHypCurveOverlayState();
}

class _NiedHypCurveOverlayState extends State<_NiedHypCurveOverlay> {
  List<_NiedHypCurvePanelData> _panels = const [];
  String _signature = '';
  int _requestSerial = 0;
  bool _isActive = true;
  bool _trackingEventUpdates = false;

  bool get _isPanelVisible =>
      UiRuntimeFlags.niedHypCurvePanelVisibleNotifier.value;

  @override
  void initState() {
    super.initState();
    UiRuntimeFlags.niedHypCurvePanelVisibleNotifier.addListener(
      _onVisibilityChanged,
    );
    _syncEventTracking();
    if (_isPanelVisible) {
      _scheduleUpdate();
    }
  }

  @override
  void deactivate() {
    _isActive = false;
    _requestSerial++;
    _syncEventTracking();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _isActive = true;
    _syncEventTracking();
    if (_isPanelVisible) {
      _signature = '';
      _scheduleUpdate();
    }
  }

  @override
  void dispose() {
    _isActive = false;
    _requestSerial++;
    _syncEventTracking();
    UiRuntimeFlags.niedHypCurvePanelVisibleNotifier.removeListener(
      _onVisibilityChanged,
    );
    super.dispose();
  }

  void _syncEventTracking() {
    final shouldTrack = mounted && _isActive && _isPanelVisible;
    if (shouldTrack && !_trackingEventUpdates) {
      StationEventTracker.instance.currentNiedEvent.addListener(
        _scheduleUpdate,
      );
      _trackingEventUpdates = true;
    } else if (!shouldTrack && _trackingEventUpdates) {
      StationEventTracker.instance.currentNiedEvent.removeListener(
        _scheduleUpdate,
      );
      _trackingEventUpdates = false;
    }
  }

  void _onVisibilityChanged() {
    if (!mounted) return;
    _requestSerial++;
    _syncEventTracking();
    if (_isPanelVisible) {
      _signature = '';
      setState(() {});
      _scheduleUpdate();
      return;
    }
    if (_panels.isNotEmpty) {
      setState(() => _panels = const []);
    }
  }

  void _scheduleUpdate() {
    if (!mounted || !_isActive || !_isPanelVisible) {
      return;
    }
    final event = StationEventTracker.instance.currentNiedEvent.value;
    final estimate = event?.estimate;
    final rawPanels = estimate?.diagnostics['travel_time_curve_panels'];
    final signature = _curveSignature(event);
    if (signature == _signature) return;
    _signature = signature;
    final serial = ++_requestSerial;
    if (rawPanels is! Iterable || signature.isEmpty) {
      if (_panels.isNotEmpty && mounted && _isActive) {
        setState(() => _panels = const []);
      }
      return;
    }
    final rawPayload = rawPanels.cast<Object?>().toList(growable: false);
    if (!widget.prepareInBackground) {
      final payload = _prepareNiedHypCurvePayload(rawPayload);
      if (!mounted || !_isActive || serial != _requestSerial) return;
      setState(() {
        _panels = _NiedHypCurvePanelData.fromPrepared(payload);
      });
      return;
    }
    compute<List<Object?>, List<Map<String, Object?>>>(
          _prepareNiedHypCurvePayload,
          rawPayload,
        )
        .then((payload) {
          if (!mounted || !_isActive || serial != _requestSerial) return;
          setState(() {
            _panels = _NiedHypCurvePanelData.fromPrepared(payload);
          });
        })
        .catchError((Object error, StackTrace stack) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stack,
              library: 'NiedHypCurveOverlay',
              context: ErrorDescription('while preparing curve payload'),
            ),
          );
        });
  }

  static String _curveSignature(SeismicActiveEvent? event) {
    final estimate = event?.estimate;
    if (estimate == null) return '';
    final rawPanels = estimate.diagnostics['travel_time_curve_panels'];
    if (rawPanels is! Iterable) return '';
    Map<Object?, Object?>? selectedPanel;
    for (final rawPanel in rawPanels) {
      if (rawPanel is Map && rawPanel['selected'] == true) {
        selectedPanel = rawPanel;
        break;
      }
    }
    selectedPanel ??= rawPanels.whereType<Map>().firstOrNull;
    final samples = selectedPanel?['samples'];
    final sampleCount = samples is Iterable ? samples.length : 0;
    return <Object?>[
      event!.eventId,
      estimate.method,
      estimate.diagnostics['travel_time_curve_revision'],
      estimate.latitude,
      estimate.longitude,
      estimate.depthKm,
      estimate.originTime?.microsecondsSinceEpoch,
      selectedPanel?['latitude'],
      selectedPanel?['longitude'],
      selectedPanel?['depth_km'],
      selectedPanel?['origin_time'],
      selectedPanel?['error_level'],
      sampleCount,
      identityHashCode(rawPanels),
    ].join('|');
  }

  @override
  Widget build(BuildContext context) {
    if (!_isPanelVisible || _panels.isEmpty) {
      return const SizedBox.shrink();
    }
    final scale = UiScale.compact(context);
    final isPhone = UiScale.isPhone(context);
    final viewport = MediaQuery.sizeOf(context);
    final maxSide = math.max(
      1.0,
      math.min(
        viewport.width - 24.0,
        viewport.height - (isPhone ? 112.0 : 48.0),
      ),
    );
    final preferredSide = isPhone ? 240.0 : 300.0 * scale.clamp(0.85, 1.0);
    final side = math.min(preferredSide, maxSide);
    final right = isPhone ? 12.0 : 92.0 * scale.clamp(0.75, 1.0);
    final bottom = isPhone ? 96.0 : 24.0;

    return Positioned(
      right: right,
      bottom: bottom,
      child: IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
            key: const ValueKey('nied-hyp-curve-canvas'),
            size: Size.square(side),
            painter: _NiedHypCurvePainter(panels: _panels),
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
Widget buildNiedHypCurveOverlayForTesting({
  Key? key,
  bool prepareInBackground = false,
}) => _NiedHypCurveOverlay(key: key, prepareInBackground: prepareInBackground);

List<Map<String, Object?>> _prepareNiedHypCurvePayload(
  List<Object?> rawPanels,
) {
  final panels = <Map<String, Object?>>[];
  for (final raw in rawPanels) {
    if (raw is! Map) continue;
    final samples = <Map<String, Object?>>[];
    final rawSamples = raw['samples'];
    if (rawSamples is Iterable) {
      for (final item in rawSamples) {
        if (item is! Map) continue;
        final distance = _niedCurveDiagDouble(item['distance_km']);
        final observed = _niedCurveDiagDouble(item['observed_s']);
        final predicted = _niedCurveDiagDouble(item['predicted_s']);
        final residual = _niedCurveDiagDouble(item['residual_s']);
        if (distance == null ||
            observed == null ||
            predicted == null ||
            residual == null) {
          continue;
        }
        samples.add({
          'code': item['code']?.toString() ?? '',
          'distance_km': distance,
          'epicentral_distance_km':
              _niedCurveDiagDouble(item['epicentral_distance_km']) ?? distance,
          'hypocentral_distance_km': _niedCurveDiagDouble(
            item['hypocentral_distance_km'],
          ),
          'observed_s': observed,
          'predicted_s': predicted,
          'residual_s': residual,
          'weight': _niedCurveDiagDouble(item['weight']) ?? 0.0,
          'level': _niedCurveDiagInt(item['level']),
          'wave': item['wave']?.toString() == 'S' ? 'S' : 'P',
        });
      }
    }

    final curve = <Map<String, Object?>>[];
    final rawCurve = raw['p_curve'] ?? raw['curve'];
    if (rawCurve is Iterable) {
      for (final item in rawCurve) {
        if (item is! Map) continue;
        final distance = _niedCurveDiagDouble(item['distance_km']);
        final arrival = _niedCurveDiagDouble(item['arrival_s']);
        if (distance == null || arrival == null) continue;
        curve.add({'distance_km': distance, 'arrival_s': arrival});
      }
    }

    final sCurve = <Map<String, Object?>>[];
    final rawSCurve = raw['s_curve'];
    if (rawSCurve is Iterable) {
      for (final item in rawSCurve) {
        if (item is! Map) continue;
        final distance = _niedCurveDiagDouble(item['distance_km']);
        final arrival = _niedCurveDiagDouble(item['arrival_s']);
        if (distance == null || arrival == null) continue;
        sCurve.add({'distance_km': distance, 'arrival_s': arrival});
      }
    }

    if (samples.isEmpty || curve.length < 2) continue;
    final latitude = _niedCurveDiagDouble(raw['latitude']);
    final longitude = _niedCurveDiagDouble(raw['longitude']);
    final depthKm = _niedCurveDiagDouble(raw['depth_km']);
    final score = _niedCurveDiagDouble(raw['score']);
    final rmse = _niedCurveDiagDouble(raw['rmse']);
    final errorLevel = _niedCurveDiagDouble(raw['error_level']);
    final activeTimingRmse = _niedCurveDiagDouble(raw['active_timing_rmse']);
    final inactivePenalty = _niedCurveDiagDouble(raw['inactive_penalty']);
    final weightSum = _niedCurveDiagDouble(raw['weight_sum']);
    final stationScale = _niedCurveDiagDouble(raw['station_scale']);
    final waveCountPenaltyMultiplier = _niedCurveDiagDouble(
      raw['wave_count_penalty_multiplier'],
    );
    final pWaveCount = _niedCurveDiagInt(raw['p_wave_count']);
    final sWaveCount = _niedCurveDiagInt(raw['s_wave_count']);
    final effectiveStationCount = _niedCurveDiagInt(
      raw['effective_station_count'],
    );
    final observedMinS = _niedCurveDiagDouble(raw['observed_min_s']);
    final observedMaxS = _niedCurveDiagDouble(raw['observed_max_s']);
    final distanceMaxKm = _niedCurveDiagDouble(raw['distance_max_km']);
    if (latitude == null ||
        longitude == null ||
        depthKm == null ||
        score == null ||
        rmse == null ||
        errorLevel == null ||
        activeTimingRmse == null ||
        inactivePenalty == null ||
        weightSum == null ||
        stationScale == null ||
        waveCountPenaltyMultiplier == null ||
        pWaveCount == null ||
        sWaveCount == null ||
        effectiveStationCount == null ||
        observedMinS == null ||
        observedMaxS == null ||
        distanceMaxKm == null) {
      continue;
    }

    panels.add({
      'label': raw['label']?.toString() ?? '-',
      'selected': raw['selected'] == true,
      'latitude': latitude,
      'longitude': longitude,
      'depth_km': depthKm,
      'origin_time': raw['origin_time']?.toString(),
      'time_reference': raw['time_reference']?.toString(),
      'time_reference_model': raw['time_reference_model']?.toString(),
      'distance_axis_model': raw['distance_axis_model']?.toString(),
      'travel_time_model': raw['travel_time_model']?.toString(),
      'score': score,
      'rmse': rmse,
      'error_level': errorLevel,
      'active_timing_rmse': activeTimingRmse,
      'inactive_penalty': inactivePenalty,
      'weight_sum': weightSum,
      'station_scale': stationScale,
      'wave_count_penalty_multiplier': waveCountPenaltyMultiplier,
      'p_wave_count': pWaveCount,
      's_wave_count': sWaveCount,
      'effective_station_count': effectiveStationCount,
      'observed_min_s': observedMinS,
      'observed_max_s': observedMaxS,
      'distance_max_km': distanceMaxKm,
      'samples': _niedCurveDisplaySamplesPayload(samples),
      'curve': curve,
      's_curve': sCurve,
    });
  }

  panels.sort((a, b) {
    final aSelected = a['selected'] == true;
    final bSelected = b['selected'] == true;
    if (aSelected != bSelected) return aSelected ? -1 : 1;
    final aScore = _niedCurveDiagDouble(a['score']) ?? double.infinity;
    final bScore = _niedCurveDiagDouble(b['score']) ?? double.infinity;
    return aScore.compareTo(bScore);
  });
  return panels.take(4).toList(growable: false);
}

double? _niedCurveDiagDouble(Object? value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value);
  return null;
}

int? _niedCurveDiagInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

List<Map<String, Object?>> _niedCurveDisplaySamplesPayload(
  List<Map<String, Object?>> samples,
) {
  final weighted = samples
      .where((sample) => (_niedCurveDiagDouble(sample['weight']) ?? 0) > 0)
      .toList(growable: false);
  final background = samples
      .where((sample) => (_niedCurveDiagDouble(sample['weight']) ?? 0) <= 0)
      .toList(growable: false);
  return [...weighted, ...background];
}

class _NiedHypCurvePanelData {
  const _NiedHypCurvePanelData({
    required this.label,
    required this.selected,
    required this.latitude,
    required this.longitude,
    required this.depthKm,
    required this.originTime,
    required this.timeReference,
    required this.score,
    required this.rmse,
    required this.errorLevel,
    required this.activeTimingRmse,
    required this.inactivePenalty,
    required this.weightSum,
    required this.stationScale,
    required this.waveCountPenaltyMultiplier,
    required this.pWaveCount,
    required this.sWaveCount,
    required this.observedMinSeconds,
    required this.observedMaxSeconds,
    required this.distanceMaxKm,
    required this.weightedSampleCount,
    required this.samples,
    required this.curve,
    required this.sCurve,
  });

  final String label;
  final bool selected;
  final double latitude;
  final double longitude;
  final double depthKm;
  final DateTime? originTime;
  final DateTime? timeReference;
  final double score;
  final double rmse;
  final double errorLevel;
  final double activeTimingRmse;
  final double inactivePenalty;
  final double weightSum;
  final double stationScale;
  final double waveCountPenaltyMultiplier;
  final int pWaveCount;
  final int sWaveCount;
  final double observedMinSeconds;
  final double observedMaxSeconds;
  final double distanceMaxKm;
  final int weightedSampleCount;
  final List<_NiedHypCurveSample> samples;
  final List<_NiedHypCurvePoint> curve;
  final List<_NiedHypCurvePoint> sCurve;

  static List<_NiedHypCurvePanelData> fromPrepared(
    List<Map<String, Object?>> rawPanels,
  ) {
    final panels = <_NiedHypCurvePanelData>[];
    for (final raw in rawPanels) {
      final samples = <_NiedHypCurveSample>[];
      final rawSamples = raw['samples'];
      if (rawSamples is Iterable) {
        for (final item in rawSamples) {
          if (item is! Map) continue;
          final distance = _diagDouble(item['distance_km']);
          final observed = _diagDouble(item['observed_s']);
          final predicted = _diagDouble(item['predicted_s']);
          final residual = _diagDouble(item['residual_s']);
          if (distance == null ||
              observed == null ||
              predicted == null ||
              residual == null) {
            continue;
          }
          samples.add(
            _NiedHypCurveSample(
              code: item['code']?.toString() ?? '',
              distanceKm: distance,
              observedSeconds: observed,
              predictedSeconds: predicted,
              residualSeconds: residual,
              weight: _diagDouble(item['weight']) ?? 0.0,
              level: _diagInt(item['level']),
              wave: item['wave']?.toString() == 'S' ? 'S' : 'P',
            ),
          );
        }
      }
      final curve = <_NiedHypCurvePoint>[];
      final rawCurve = raw['curve'];
      if (rawCurve is Iterable) {
        for (final item in rawCurve) {
          if (item is! Map) continue;
          final distance = _diagDouble(item['distance_km']);
          final arrival = _diagDouble(item['arrival_s']);
          if (distance == null || arrival == null) continue;
          curve.add(_NiedHypCurvePoint(distanceKm: distance, seconds: arrival));
        }
      }
      final sCurve = <_NiedHypCurvePoint>[];
      final rawSCurve = raw['s_curve'];
      if (rawSCurve is Iterable) {
        for (final item in rawSCurve) {
          if (item is! Map) continue;
          final distance = _diagDouble(item['distance_km']);
          final arrival = _diagDouble(item['arrival_s']);
          if (distance == null || arrival == null) continue;
          sCurve.add(
            _NiedHypCurvePoint(distanceKm: distance, seconds: arrival),
          );
        }
      }
      if (samples.isEmpty || curve.length < 2) continue;
      final latitude = _diagDouble(raw['latitude']);
      final longitude = _diagDouble(raw['longitude']);
      final depthKm = _diagDouble(raw['depth_km']);
      final score = _diagDouble(raw['score']);
      final rmse = _diagDouble(raw['rmse']);
      final errorLevel = _diagDouble(raw['error_level']);
      final activeTimingRmse = _diagDouble(raw['active_timing_rmse']);
      final inactivePenalty = _diagDouble(raw['inactive_penalty']);
      final weightSum = _diagDouble(raw['weight_sum']);
      final stationScale = _diagDouble(raw['station_scale']);
      final waveCountPenaltyMultiplier = _diagDouble(
        raw['wave_count_penalty_multiplier'],
      );
      final pWaveCount = _diagInt(raw['p_wave_count']);
      final sWaveCount = _diagInt(raw['s_wave_count']);
      final observedMinS = _diagDouble(raw['observed_min_s']);
      final observedMaxS = _diagDouble(raw['observed_max_s']);
      final distanceMaxKm = _diagDouble(raw['distance_max_km']);
      final weightedSampleCount = _diagInt(raw['effective_station_count']);
      if (latitude == null ||
          longitude == null ||
          depthKm == null ||
          score == null ||
          rmse == null ||
          errorLevel == null ||
          activeTimingRmse == null ||
          inactivePenalty == null ||
          weightSum == null ||
          stationScale == null ||
          waveCountPenaltyMultiplier == null ||
          pWaveCount == null ||
          sWaveCount == null ||
          observedMinS == null ||
          observedMaxS == null ||
          distanceMaxKm == null ||
          weightedSampleCount == null) {
        continue;
      }
      panels.add(
        _NiedHypCurvePanelData(
          label: raw['label']?.toString() ?? '-',
          selected: raw['selected'] == true,
          latitude: latitude,
          longitude: longitude,
          depthKm: depthKm,
          originTime: DateTime.tryParse(raw['origin_time']?.toString() ?? ''),
          timeReference: DateTime.tryParse(
            raw['time_reference']?.toString() ?? '',
          ),
          score: score,
          rmse: rmse,
          errorLevel: errorLevel,
          activeTimingRmse: activeTimingRmse,
          inactivePenalty: inactivePenalty,
          weightSum: weightSum,
          stationScale: stationScale,
          waveCountPenaltyMultiplier: waveCountPenaltyMultiplier,
          pWaveCount: pWaveCount,
          sWaveCount: sWaveCount,
          observedMinSeconds: observedMinS,
          observedMaxSeconds: observedMaxS,
          distanceMaxKm: distanceMaxKm,
          weightedSampleCount: weightedSampleCount,
          samples: samples,
          curve: curve,
          sCurve: sCurve,
        ),
      );
    }
    return panels;
  }

  static double? _diagDouble(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }

  static int? _diagInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }
}

class _NiedHypCurveSample {
  const _NiedHypCurveSample({
    required this.code,
    required this.distanceKm,
    required this.observedSeconds,
    required this.predictedSeconds,
    required this.residualSeconds,
    required this.weight,
    required this.level,
    required this.wave,
  });

  final String code;
  final double distanceKm;
  final double observedSeconds;
  final double predictedSeconds;
  final double residualSeconds;
  final double weight;
  final int? level;
  final String wave;
}

class _NiedHypCurvePoint {
  const _NiedHypCurvePoint({required this.distanceKm, required this.seconds});

  final double distanceKm;
  final double seconds;
}

({double minX, double maxX, double minY, double maxY})
niedHypCurveDisplayExtent({
  required double distanceMaxKm,
  required double observedMinSeconds,
  required double observedMaxSeconds,
}) {
  final maxX = distanceMaxKm.isFinite && distanceMaxKm > 0
      ? distanceMaxKm
      : 1.0;
  final minY = observedMinSeconds.isFinite ? observedMinSeconds : 0.0;
  final rawMaxY = observedMaxSeconds.isFinite ? observedMaxSeconds : minY;
  final maxY = rawMaxY > minY ? rawMaxY : minY + 1.0;
  return (minX: 0.0, maxX: maxX, minY: minY, maxY: maxY);
}

class _NiedHypCurvePainter extends CustomPainter {
  const _NiedHypCurvePainter({required this.panels});

  final List<_NiedHypCurvePanelData> panels;

  @override
  void paint(Canvas canvas, Size size) {
    final bg = Paint()..color = const Color(0xEAF8F8F8);
    canvas.drawRect(Offset.zero & size, bg);
    if (panels.length == 1) {
      _drawPanel(
        canvas,
        Rect.fromLTWH(10, 12, size.width - 20, size.height - 24),
        panels.first,
        large: true,
      );
      return;
    }
    final mainW = size.width * 0.42;
    final gap = 10.0;
    final mainRect = Rect.fromLTWH(10, 12, mainW - 16, size.height - 24);
    _drawPanel(canvas, mainRect, panels.first, large: true);

    final smallPanels = panels.skip(1).take(2).toList(growable: false);
    final rightX = mainW + gap;
    final smallW = (size.width - rightX - 12 - gap) / 2;
    final smallH = (size.height - 30) / 2;
    for (var i = 0; i < smallPanels.length; i++) {
      final row = i ~/ 2;
      final col = i % 2;
      final rect = Rect.fromLTWH(
        rightX + col * (smallW + gap),
        14 + row * (smallH + 8),
        smallW,
        smallH,
      );
      _drawPanel(canvas, rect, smallPanels[i], large: false);
    }
  }

  void _drawPanel(
    Canvas canvas,
    Rect rect,
    _NiedHypCurvePanelData panel, {
    required bool large,
  }) {
    final compactSquare = large && rect.width < 400;
    final border = Paint()
      ..color = panel.selected
          ? const Color(0xFF5B3BE8)
          : const Color(0xFF989898)
      ..style = PaintingStyle.stroke
      ..strokeWidth = large ? 1.6 : 1.1;
    final axis = Paint()
      ..color = const Color(0xFF8A8A8A)
      ..strokeWidth = 1.0;
    final grid = Paint()
      ..color = const Color(0xFFD8D8D8)
      ..strokeWidth = 0.6;
    canvas.drawRect(rect, border);

    final plot = Rect.fromLTRB(
      rect.left + (large ? 38 : 26),
      rect.top + (large ? (compactSquare ? 86 : 72) : 34),
      rect.right - 10,
      rect.bottom - (large ? 24 : 16),
    );
    final ext = _extent(panel);
    canvas.drawLine(
      Offset(plot.left, plot.bottom),
      Offset(plot.right, plot.bottom),
      axis,
    );
    canvas.drawLine(
      Offset(plot.left, plot.top),
      Offset(plot.left, plot.bottom),
      axis,
    );
    canvas.drawLine(
      Offset(plot.left, (plot.top + plot.bottom) / 2),
      Offset(plot.right, (plot.top + plot.bottom) / 2),
      grid,
    );

    canvas.save();
    canvas.clipRect(plot);
    _drawTravelTimeCurve(
      canvas,
      plot,
      ext,
      panel.curve,
      color: panel.selected ? const Color(0xFF2457D6) : const Color(0xFF00A5B8),
      strokeWidth: large ? 3.2 : 2.4,
    );
    if (panel.samples.any((sample) => sample.wave == 'S')) {
      _drawTravelTimeCurve(
        canvas,
        plot,
        ext,
        panel.sCurve,
        color: panel.selected
            ? const Color(0xFFD93636)
            : const Color(0xFFD96B36),
        strokeWidth: large ? 3.2 : 2.4,
      );
    }
    _drawStationResiduals(canvas, plot, ext, panel.samples, large: large);
    canvas.restore();

    for (final sample in panel.samples) {
      final point = _toPlot(
        plot,
        ext,
        sample.distanceKm,
        sample.observedSeconds,
      );
      final activeWeight = sample.weight > 0;
      final radius = activeWeight ? (large ? 4.0 : 3.0) : (large ? 2.5 : 2.0);
      _drawSampleMarker(
        canvas,
        point,
        radius: radius,
        color: _sampleColor(
          sample.level,
        ).withValues(alpha: activeWeight ? 0.88 : 0.22),
        shadowColor: Colors.black.withValues(alpha: activeWeight ? 0.18 : 0.06),
        sWave: sample.wave == 'S',
      );
      if (activeWeight && large && sample.weight >= 1.0) {
        canvas.drawCircle(
          point,
          radius + 1.4,
          Paint()
            ..color = const Color(0xFF202020).withValues(alpha: 0.55)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 0.8,
        );
      }
    }

    _drawText(
      canvas,
      large
          ? compactSquare
                ? '当前震源 ${panel.latitude.toStringAsFixed(3)}, ${panel.longitude.toStringAsFixed(3)}'
                : '当前震源 ${panel.latitude.toStringAsFixed(3)}, ${panel.longitude.toStringAsFixed(3)}  深${panel.depthKm.toStringAsFixed(0)}km'
          : '${panel.label} ${panel.score.toStringAsFixed(2)}',
      Offset(rect.left + 8, rect.top + 6),
      color: panel.selected ? const Color(0xFFD92323) : Colors.black87,
      size: large ? (compactSquare ? 12.5 : 17) : 12,
      weight: FontWeight.w800,
      maxWidth: rect.width - 16,
    );
    _drawText(
      canvas,
      large
          ? compactSquare
                ? '深${panel.depthKm.toStringAsFixed(0)}km  误差 ${panel.errorLevel.toStringAsFixed(2)}  点RMSE ${panel.activeTimingRmse.toStringAsFixed(2)}s'
                : '发生 ${_formatOriginTime(panel.originTime)}  搜索分值 ${panel.score.toStringAsFixed(3)}'
          : '点RMSE ${panel.activeTimingRmse.toStringAsFixed(2)}s',
      Offset(rect.left + 8, rect.top + (large ? 28 : 18)),
      color: Colors.black87,
      size: large ? (compactSquare ? 9 : 10) : 8,
      weight: FontWeight.w600,
      maxWidth: rect.width - 16,
    );
    if (large) {
      _drawText(
        canvas,
        compactSquare
            ? '发生 ${_formatOriginTime(panel.originTime)}  t0 ${_formatOriginTime(panel.timeReference)}'
            : '误差水平 ${panel.errorLevel.toStringAsFixed(2)}  点RMSE ${panel.activeTimingRmse.toStringAsFixed(2)}s  含未着RMSE ${panel.rmse.toStringAsFixed(2)}s',
        Offset(rect.left + 8, rect.top + 42),
        color: Colors.black87,
        size: compactSquare ? 8.5 : 9,
        weight: FontWeight.w600,
        maxWidth: rect.width - 16,
      );
      _drawText(
        canvas,
        compactSquare
            ? '分值${panel.score.toStringAsFixed(3)}  总RMSE${panel.rmse.toStringAsFixed(2)}s  未着${panel.inactivePenalty.toStringAsFixed(0)}  使用${panel.weightedSampleCount}站'
            : '未着 ${panel.inactivePenalty.toStringAsFixed(2)}  使用 ${panel.weightedSampleCount}站',
        Offset(rect.left + 8, rect.top + 56),
        color: Colors.black87,
        size: compactSquare ? 7.5 : 9,
        weight: FontWeight.w600,
        maxWidth: rect.width - 16,
      );
      if (compactSquare) {
        _drawText(
          canvas,
          'P${panel.pWaveCount} S${panel.sWaveCount}  S系数${panel.waveCountPenaltyMultiplier.toStringAsFixed(2)}  权重${panel.weightSum.toStringAsFixed(1)}  尺度${panel.stationScale.toStringAsFixed(1)}',
          Offset(rect.left + 8, rect.top + 70),
          color: Colors.black87,
          size: 7.5,
          weight: FontWeight.w600,
          maxWidth: rect.width - 16,
        );
      }
    }
    _drawAxisValue(
      canvas,
      _axisValue(ext.minX),
      Offset(plot.left, plot.bottom + 2),
      align: TextAlign.left,
      large: large,
    );
    _drawAxisValue(
      canvas,
      '${_axisValue(ext.maxX)}km',
      Offset(plot.right, plot.bottom + 2),
      align: TextAlign.right,
      large: large,
    );
    _drawAxisValue(
      canvas,
      '${_axisValue(ext.minY)}s',
      Offset(plot.left - 3, plot.bottom - (large ? 10 : 8)),
      align: TextAlign.right,
      large: large,
    );
    _drawAxisValue(
      canvas,
      '${_axisValue(ext.maxY)}s',
      Offset(plot.left - 3, plot.top - 1),
      align: TextAlign.right,
      large: large,
    );
  }

  String _formatOriginTime(DateTime? value) {
    if (value == null) return '--:--:--.---';
    String two(int number) => number.toString().padLeft(2, '0');
    final millis = value.millisecond.toString().padLeft(3, '0');
    return '${two(value.hour)}:${two(value.minute)}:${two(value.second)}.$millis';
  }

  void _drawStationResiduals(
    Canvas canvas,
    Rect plot,
    ({double minX, double maxX, double minY, double maxY}) ext,
    List<_NiedHypCurveSample> samples, {
    required bool large,
  }) {
    final paint = Paint()
      ..color = const Color(0xFF333333).withValues(alpha: 0.42)
      ..strokeWidth = large ? 1.25 : 0.9
      ..strokeCap = StrokeCap.round;
    final predictedPaint = Paint()
      ..color = const Color(0xFF333333).withValues(alpha: 0.55)
      ..style = PaintingStyle.stroke
      ..strokeWidth = large ? 0.9 : 0.7;
    for (final sample in samples) {
      if (sample.weight <= 0) continue;
      final residualAlpha = (0.28 + sample.residualSeconds.abs() / 6.0).clamp(
        0.28,
        0.72,
      );
      paint.color = const Color(0xFF333333).withValues(alpha: residualAlpha);
      final observed = _toPlot(
        plot,
        ext,
        sample.distanceKm,
        sample.observedSeconds,
        clamp: false,
      );
      final predicted = _toPlot(
        plot,
        ext,
        sample.distanceKm,
        sample.predictedSeconds,
        clamp: false,
      );
      canvas.drawLine(predicted, observed, paint);
      canvas.drawCircle(predicted, large ? 1.7 : 1.2, predictedPaint);
    }
  }

  void _drawSampleMarker(
    Canvas canvas,
    Offset point, {
    required double radius,
    required Color color,
    required Color shadowColor,
    required bool sWave,
  }) {
    if (!sWave) {
      canvas.drawCircle(
        point.translate(1.2, 1.2),
        radius,
        Paint()..color = shadowColor,
      );
      canvas.drawCircle(point, radius, Paint()..color = color);
      return;
    }
    Path diamond(Offset center) => Path()
      ..moveTo(center.dx, center.dy - radius - 1)
      ..lineTo(center.dx + radius + 1, center.dy)
      ..lineTo(center.dx, center.dy + radius + 1)
      ..lineTo(center.dx - radius - 1, center.dy)
      ..close();

    canvas.drawPath(
      diamond(point.translate(1.2, 1.2)),
      Paint()..color = shadowColor,
    );
    canvas.drawPath(diamond(point), Paint()..color = color);
    canvas.drawPath(
      diamond(point),
      Paint()
        ..color = const Color(0xFFD93636)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
  }

  void _drawTravelTimeCurve(
    Canvas canvas,
    Rect plot,
    ({double minX, double maxX, double minY, double maxY}) ext,
    List<_NiedHypCurvePoint> curve, {
    required Color color,
    required double strokeWidth,
  }) {
    if (curve.length < 2) return;
    final path = Path();
    for (var i = 0; i < curve.length; i++) {
      final point = _toPlot(
        plot,
        ext,
        curve[i].distanceKm,
        curve[i].seconds,
        clamp: false,
      );
      if (i == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..strokeWidth = strokeWidth
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round,
    );
  }

  ({double minX, double maxX, double minY, double maxY}) _extent(
    _NiedHypCurvePanelData panel,
  ) {
    return niedHypCurveDisplayExtent(
      distanceMaxKm: panel.distanceMaxKm,
      observedMinSeconds: panel.observedMinSeconds,
      observedMaxSeconds: panel.observedMaxSeconds,
    );
  }

  String _axisValue(double value) {
    if ((value - value.roundToDouble()).abs() < 1e-6) {
      return value.round().toString();
    }
    return value.toStringAsFixed(value.abs() >= 100 ? 1 : 2);
  }

  void _drawAxisValue(
    Canvas canvas,
    String text,
    Offset anchor, {
    required TextAlign align,
    required bool large,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: Colors.black54,
          fontSize: large ? 8 : 6.5,
          fontWeight: FontWeight.w600,
          fontFamily: 'JetBrainsMono',
          letterSpacing: 0,
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: align,
      maxLines: 1,
    )..layout();
    final dx = align == TextAlign.right ? anchor.dx - painter.width : anchor.dx;
    painter.paint(canvas, Offset(dx, anchor.dy));
  }

  Offset _toPlot(
    Rect plot,
    ({double minX, double maxX, double minY, double maxY}) ext,
    double x,
    double y, {
    bool clamp = true,
  }) {
    var tx = (x - ext.minX) / (ext.maxX - ext.minX);
    var ty = (y - ext.minY) / (ext.maxY - ext.minY);
    if (clamp) {
      tx = tx.clamp(0.0, 1.0);
      ty = ty.clamp(0.0, 1.0);
    }
    return Offset(plot.left + tx * plot.width, plot.bottom - ty * plot.height);
  }

  Color _sampleColor(int? level) {
    return KaShindoMarkerStyle.colorForLevel(level ?? -1);
  }

  void _drawText(
    Canvas canvas,
    String text,
    Offset offset, {
    required Color color,
    required double size,
    required FontWeight weight,
    double maxWidth = 360,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: size,
          fontWeight: weight,
          fontFamily: 'JetBrainsMono',
          letterSpacing: 0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '...',
    )..layout(maxWidth: maxWidth);
    painter.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant _NiedHypCurvePainter oldDelegate) =>
      oldDelegate.panels != panels;
}
