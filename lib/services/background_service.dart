/// 后台服务与系统通知
///
/// 负责：
/// - 监听应用生命周期（前台 / 后台，仅移动端）
/// - 初始化并调度系统本地通知
/// - 发布地图窗口的可见状态，供地图和测站组件响应
/// - 在后台收到 EEW / 信息事件时弹出系统通知
/// - 在 Android 上启动前台服务，保证切后台后 EEW / 信息源仍能连接
library;

import 'dart:async';

import 'hosted_source_lists.dart';
import 'hosted_source_retry.dart';
import 'hosted_source_reload_request.dart';
import 'hosted_notification_dispatch.dart';
import 'hosted_station_bus_stub.dart'
    if (dart.library.ffi) 'hosted_station_bus_io.dart';


import '../core/platform_info.dart';

import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart'
    show ValueListenable, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show
        AndroidFlutterLocalNotificationsPlugin,
        AndroidInitializationSettings,
        AndroidNotificationChannel,
        AndroidNotificationDetails,
        DarwinInitializationSettings,
        DarwinNotificationDetails,
        FlutterLocalNotificationsPlugin,
        Importance,
        InitializationSettings,
        LinuxInitializationSettings,
        LinuxNotificationDetails,
        LinuxNotificationUrgency,
        NotificationDetails,
        Priority;

import 'package:local_notifier/local_notifier.dart' as local;

import '../models/unified_quake_data.dart';
import '../models/station_history_frame.dart';
import 'sources/nied_realtime_pipeline.dart';
import 'sources/hosted_station_source_worker.dart';
import '../models/unified_event_presentation.dart';
import '../core/app_edition.dart';
import '../models/quake_message.dart';
import '../models/cenc_ir_data.dart';
import '../models/weather_alarm.dart';
import '../models/tsunami_message.dart';
import '../models/source_status.dart';
import '../models/source_credential_info.dart';
import '../providers/background_settings_provider.dart';
import 'sources/source_manager.dart';
import 'background_source_manager.dart';
import 'background_accepted_event_buffer.dart';
import 'background_station_history_recorder.dart';
import 'foreground_station_bridge_coalescer.dart';
import 'debug/map_drag_trace.dart';
import 'hosted_station_fanout.dart';

import 'history_storage.dart';
import '../core/calculator.dart';
import '../core/intensity_calculator.dart';
import 'location_service.dart';
import 'kma_eew_local_intensity.dart';
import 'native_core_bootstrap.dart';
import 'android_eew_notification.dart';

// A whitelist, not a default transport. Unknown product types must fail visibly;
// never let a new station kind leak into the Java map-auxiliary channel.
const _mapAuxKinds = {
  'fdsnStations',
  'fdsnMotion',
  'fdsnStatus',
  'volcanoSites',
  'fanRadar',
  'fanSatellite',
  'jmaRadar',
  'jmaSatelliteCloud',
  'nsmcSatelliteCloud',
  'cmaPrecipitation',
  'cmaWeather',
  'jmaWeather',
};
const _stationBusKinds = {
  'nied',
  'snet',
  'kma',
  'cwa',
  'seisjs',
  'palert',
  'lpgm',
  'whewsNied',
  'whewsSnet',
  'whewsKma',
  'signal',
  'niedAuthorityControl',
  'niedPrepared',
  'hostedSourceReset',
};
void _stationFailure(String phase, Object error, [StackTrace? stack]) {
  MapDragTrace.mark('RQ/stations.transport.error.$phase');
  FlutterError.reportError(
    FlutterErrorDetails(
      exception: error,
      stack: stack,
      library: 'RhythmQuake hosted stations',
      context: ErrorDescription(phase),
    ),
  );
}

void _reportBackgroundNotificationFailure(
  String phase,
  Object error,
  StackTrace stack,
) {
  debugPrint('[BackgroundEvent] $phase: $error\n$stack');
  FlutterError.reportError(
    FlutterErrorDetails(
      exception: error,
      stack: stack,
      library: 'RhythmQuake background notifications',
      context: ErrorDescription(phase),
    ),
  );
}

/// EEW 历史存储偏好键（与 QuakeProvider._eewHistoryPreferenceKey 一致）。
const String _backgroundEewHistoryPreferenceKey = 'unified_eew_history';

/// 应用前后台状态
enum AppLifecycleStateExt {
  /// 用户正在与应用交互
  foreground,

  /// 应用不可见，但进程仍在运行
  background,

  /// 状态未知或尚未初始化
  unknown,
}

class BackgroundService {
  static final BackgroundService _instance = BackgroundService._internal();
  factory BackgroundService() => _instance;
  BackgroundService._internal();

  final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();
  static const MethodChannel _systemSettingsChannel = MethodChannel(
    'flutterrhythmquake/system_settings',
  );

  /// 当前是否处于后台
  AppLifecycleStateExt _state = AppLifecycleStateExt.unknown;
  AppLifecycleStateExt get state => _state;
  bool get isInBackground => _state == AppLifecycleStateExt.background;

  final _mapUiVisibility = ValueNotifier<bool>(!Platform.isAndroid);
  ValueListenable<bool> get mapUiVisibility => _mapUiVisibility;
  final _windowsForegroundReadiness = ValueNotifier<bool>(false);
  ValueListenable<bool> get windowsForegroundReadiness =>
      _windowsForegroundReadiness;

  BackgroundSettingsProvider? _settings;
  final ValueNotifier<bool> connectionHostingNotifier = ValueNotifier(false);

  bool _initialized = false;
  int _notificationId = 0;

  // Android 前台服务相关状态
  bool _foregroundServiceConfigured = false;
  bool _isForegroundServiceRunning = false;
  bool _foregroundNotificationsReady = false;
  String? _foregroundNotificationError;
  String? get foregroundNotificationError => _foregroundNotificationError;
  bool get foregroundNotificationsReady =>
      isAndroidConnectionHostedByForegroundService &&
      _foregroundNotificationsReady;

  /// Test-only overrides for the Android notification boundary. Production
  /// leaves both null and uses the real platform and background-service plugin.
  @visibleForTesting
  bool? debugAndroidOverride;

  @visibleForTesting
  FlutterBackgroundService? debugBackgroundServiceOverride;

  bool get _isAndroid => debugAndroidOverride ?? Platform.isAndroid;

  FlutterBackgroundService get _backgroundService =>
      debugBackgroundServiceOverride ?? FlutterBackgroundService();

  @visibleForTesting
  bool get debugHasForegroundUnifiedListener =>
      _foregroundUnifiedController.hasListener;

  /// Android hosted Rust owns background-notification decisions and posts,
  /// including its explicit unavailable state; the main isolate must not
  /// silently decide or post them in Dart.
  bool get backgroundNotificationsOwnedByHostedRust =>
      HostedNotificationDispatch.usesRustFor(
        isWeb: kIsWeb,
        isAndroid: _isAndroid,
      );

  StreamSubscription<Map<String, dynamic>?>? _foregroundEventSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundQuakeSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundListSubscription;
  final _typedListController = StreamController<HostedListDelivery>.broadcast();
  Stream<HostedListDelivery> get onTypedForegroundSourceList =>
      _typedListController.stream;
  late final _hostedListReceiver = HostedListReceiver(
    open: (onReady) => readHostedListDeliveries(onReady: onReady),
    onData: (delivery) {
      MapDragTrace.mark(
        'RQ/sourceList.bus.consumed.${hostedListTraceTag(delivery.frame.$1)}',
      );
      _typedListController.add(delivery);
    },
    onFault: (e, st) =>
        FlutterError.reportError(FlutterErrorDetails(exception: e, stack: st)),
    onReconnect: () =>
        _backgroundService.invoke('requestHostedSourceLists'),
  );
  StreamSubscription<Map<String, dynamic>?>? _foregroundCencIrSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundCencIrListSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundWeatherSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundTsunamiSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundStatusSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundStationSubscription;
  StreamSubscription<Map<String, dynamic>?>?
  _foregroundStationHistoryEndedSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundCmtSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundAuxSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundBufferedSubscription;
  StreamSubscription<Map<String, dynamic>?>? _foregroundReadySubscription;
  final _foregroundUnifiedController =
      StreamController<UnifiedQuakeData>.broadcast();
  final _foregroundQuakeController = StreamController<QuakeMessage>.broadcast();
  final _foregroundListController =
      StreamController<Map<String, dynamic>>.broadcast();
  final _foregroundCencIrController = StreamController<CencIrData>.broadcast();
  final _foregroundCencIrListController =
      StreamController<Map<String, dynamic>>.broadcast();
  final _foregroundWeatherController =
      StreamController<WeatherAlarm>.broadcast();
  final _foregroundTsunamiController =
      StreamController<TsunamiMessage>.broadcast();
  final _foregroundStatusController =
      StreamController<SourceStatusUpdate>.broadcast();
  final _foregroundStationController = HostedStationFanout();
  final _pAlertForegroundDecoder = HostedPAlertForegroundDecoder();
  Future<void> _pAlertDecodeQueue = Future<void>.value();
  int _pAlertSignalVersion = 0;
  int _pAlertRouteVersion = 0;
  int _pAlertDecodePending = 0;
  final _foregroundStationHistoryEndedController =
      StreamController<Map<String, dynamic>>.broadcast();
  final _foregroundCmtController =
      StreamController<Map<String, dynamic>>.broadcast();
  final _foregroundAuxController =
      StreamController<Map<String, dynamic>>.broadcast();
  final _foregroundBufferedController =
      StreamController<UnifiedQuakeData>.broadcast();
  ForegroundStationBridgeCoalescer? _stationBridgeCoalescer;
  bool _stationHistoryRecording = false;
  final _sourceReloadRequests = HostedSourceReloadRequest((force) async {
    final service = FlutterBackgroundService();
    if (await service.isRunning()) {
      service.invoke('reloadSources', {'force': force});
    }
  });

  static const String _foregroundChannelId = 'rhythmquake_foreground_service';
  static const String _foregroundNotificationTitle = 'RhythmQuake 后台运行中';
  static const String _foregroundNotificationContent = '正在连接地震预警与信息源';

  /// Android 前台服务是否正在运行（由主 isolate 维护）。
  bool get isAndroidForegroundServiceActive => _isForegroundServiceRunning;

  /// Android 前台服务已实际运行并接管连接时，主 isolate 不应再启动相同数据源。
  Timer? _stationPoll;
  HostedStationBus? _stationReader;
  bool _stationDrainActive = false;
  bool _stationReadFault = false;
  int _lastStationEpoch = 0;
  void _syncStationReader(bool hosted) {
    if (!hosted) {
      _stationPoll?.cancel();
      _stationPoll = null;
      _stationReader?.close();
      _stationReader = null;
      _stationReadFault = false;
      _foregroundStationController.clear();
      return;
    }
    if (_stationPoll != null || _stationReadFault) return;
    final reader = _stationReader = HostedStationBus.reader();
    _stationPoll = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_stationDrainActive || !_foregroundStationController.hasListener)
        return;
      _stationDrainActive = true;
      unawaited(
        _drainStationBus(reader)
            .whenComplete(() => _stationDrainActive = false),
      );
    });
  }

  Future<void> _drainStationBus(HostedStationBus reader) async {
    // Limit work per event-loop turn, without latest-only eviction.
    for (var i = 0; i < 4 && identical(reader, _stationReader); i++) {
      Uint8List? packet;
      try {
        packet = reader.next();
      } on Object catch (e, st) {
        _stationReadFault = true;
        _stationPoll?.cancel();
        _stationPoll = null;
        _stationFailure('read', e, st);
        return;
      }
      final epoch = reader.lastEpoch;
      if (epoch != _lastStationEpoch) {
        _lastStationEpoch = epoch;
        _foregroundStationController.clear();
      }
      if (packet == null) return;
      try {
        final bytes = ByteData.sublistView(packet);
        if (isHostedPAlertBinaryPacket(bytes)) {
          // The private decode FIFO owns only displays. Alarms and expiry cannot
          // wait behind an inflight station catalogue/large snapshot decode.
          if (_pAlertDecodePending >= 256)
            throw StateError('P-Alert decoder over capacity');
          final signal = _pAlertSignalVersion, route = _pAlertRouteVersion;
          _pAlertDecodePending++;
          _pAlertDecodeQueue = _pAlertDecodeQueue
              .then((_) async {
                final decoded = await _pAlertForegroundDecoder.decode(bytes);
                if (!identical(reader, _stationReader) ||
                    epoch != reader.currentEpoch ||
                    route != _pAlertRouteVersion)
                  return;
                if (signal != _pAlertSignalVersion) {
                  decoded[HostedPAlertPreparedDisplay.detectionSupersededKey] =
                      true;
                }
                decoded['hostedBusEpoch'] = epoch;
                _foregroundStationController.add(decoded);
                MapDragTrace.mark('RQ/stations.bus.consume.palert');
              })
              .catchError((Object e, StackTrace st) {
                _stationFailure('decode.palert', e, st);
              })
              .whenComplete(() {
                _pAlertDecodePending--;
              });
          continue;
        }
        final payload = HostedStationWorkerFrame.decodeDisplay(bytes);
        if (!identical(reader, _stationReader) || epoch != reader.currentEpoch)
          return;
        if (!_stationBusKinds.contains(payload['kind']))
          throw FormatException(
            'Unknown hosted station kind: ${payload['kind']}',
          );
        if (payload['kind'] == 'hostedSourceReset') {
          _foregroundStationController.invalidate(payload['source'] as String);
          if (payload['source'] == 'palert') _pAlertRouteVersion++;
          continue;
        }
        if (payload['kind'] == 'signal' && payload['source'] == 'palert')
          _pAlertSignalVersion++;
        payload['hostedBusEpoch'] = epoch;
        _foregroundStationController.add(payload);
        MapDragTrace.mark('RQ/stations.bus.consume.${payload['kind']}');
      } on Object catch (e, st) {
        _stationFailure('decode', e, st);
      }
    }
  }

  bool get isAndroidConnectionHostedByForegroundService =>
      !kIsWeb &&
      _isAndroid &&
      (_settings?.enabled ?? false) &&
      _isForegroundServiceRunning;

  void _onSettingsChanged() {
    _syncConnectionHostingState();
    if (!_initialized || !_isAndroid) return;
    final enabled = _settings?.enabled ?? false;
    final exclude = _settings == null ? false : _settings!.excludeFromRecents;
    if (exclude != null) {
      unawaited(setExcludeFromRecents(exclude));
    } else if (_settings != null) {
      debugPrint('[BackgroundService] Rust recents policy unavailable');
    }
    if (enabled) {
      unawaited(_startForegroundServiceIfNeededSafely());
    } else {
      unawaited(stopForegroundService(force: true));
    }
  }

  void _syncConnectionHostingState() {
    final next = isAndroidConnectionHostedByForegroundService;
    if (!kIsWeb && Platform.isAndroid) {
      _syncStationReader(next);
      if (next) {
        _hostedListReceiver.attach();
      } else {
        unawaited(_hostedListReceiver.detach());
      }
    }
    if (!next) _pAlertRouteVersion++;
    if (connectionHostingNotifier.value != next) {
      connectionHostingNotifier.value = next;
    }
  }

  Stream<UnifiedQuakeData> get onForegroundUnifiedEvent =>
      _foregroundUnifiedController.stream;
  Stream<QuakeMessage> get onForegroundQuakeEvent =>
      _foregroundQuakeController.stream;
  Stream<Map<String, dynamic>> get onForegroundSourceList =>
      _foregroundListController.stream;
  Stream<CencIrData> get onForegroundCencIrData =>
      _foregroundCencIrController.stream;
  Stream<Map<String, dynamic>> get onForegroundCencIrList =>
      _foregroundCencIrListController.stream;
  Stream<WeatherAlarm> get onForegroundWeatherAlarm =>
      _foregroundWeatherController.stream;
  Stream<TsunamiMessage> get onForegroundTsunamiEvent =>
      _foregroundTsunamiController.stream;
  Stream<SourceStatusUpdate> get onForegroundSourceStatus =>
      _foregroundStatusController.stream;
  Stream<Map<String, dynamic>> get onForegroundStationData =>
      _foregroundStationController.stream;
  Stream<Map<String, dynamic>> get onStationHistoryRecordingEnded =>
      _foregroundStationHistoryEndedController.stream;
  Stream<Map<String, dynamic>> get onForegroundCmtList =>
      _foregroundCmtController.stream;
  Stream<Map<String, dynamic>> get onForegroundAuxData =>
      _foregroundAuxController.stream;
  Stream<UnifiedQuakeData> get onForegroundBufferedEvent =>
      _foregroundBufferedController.stream;

  void requestBufferedEvents() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('requestBufferedEvents');
  }

  void requestInitialSourceState() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    if (!kIsWeb && Platform.isAndroid)
      _hostedListReceiver.attach();
    _backgroundService.invoke('requestInitialSourceState');
  }

  void setNiedPhysicalLayers(int epoch, int generation, bool enabled) {
    if (enabled && !_mapUiVisibility.value) return;
    _stationReader?.requestNiedPhysical(epoch, generation, enabled);
  }

  void requestSourceStatuses() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('requestSourceStatuses');
  }

  void _sendAppVisibility({bool sendHistoryState = true}) {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('appVisibility', {
      'visible': _state == AppLifecycleStateExt.foreground,
      'stationUiVisible': _mapUiVisibility.value,
    });
    if (sendHistoryState) _sendStationHistoryRecording();
  }

  void updateStationHistoryRecording(
    bool recording, {
    List<Map<String, dynamic>> groups = const [],
    List<String>? enabledKinds,
  }) {
    _stationHistoryRecording = recording;
    _stationHistoryRecordingGroups = List.of(groups);
    _stationHistoryEnabledKinds = enabledKinds == null
        ? null
        : List.of(enabledKinds);
    _sendStationHistoryRecording();
  }

  List<Map<String, dynamic>> _stationHistoryRecordingGroups = const [];
  List<String>? _stationHistoryEnabledKinds;

  void _sendStationHistoryRecording() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('stationHistoryRecording', {
      'recording': _stationHistoryRecording,
      'groups': _stationHistoryRecordingGroups,
      if (_stationHistoryEnabledKinds != null)
        'enabledKinds': _stationHistoryEnabledKinds,
    });
  }

  /// Android 系统是否允许本应用发送通知。
  ///
  /// Android 13 及以上对应 POST_NOTIFICATIONS 运行时权限；旧版本对应
  /// 系统设置中的应用通知总开关。其他平台返回 null。
  Future<bool?> areNotificationsEnabled() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _notificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.areNotificationsEnabled();
    } catch (e) {
      debugPrint('[NotificationPermission] query failed: $e');
      return null;
    }
  }

  /// 请求 Android 13 及以上的通知权限；旧版本由插件返回当前可用状态。
  Future<bool?> requestNotificationPermission() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _notificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
    } catch (e) {
      debugPrint('[NotificationPermission] request failed: $e');
      return null;
    }
  }

  /// 更新 Android 多任务最近任务栏中是否隐藏本应用卡片。
  Future<bool> setExcludeFromRecents(bool exclude) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _systemSettingsChannel.invokeMethod<bool>(
            'setExcludeFromRecents',
            {'exclude': exclude},
          ) ??
          false;
    } catch (e) {
      debugPrint('[BackgroundService] setExcludeFromRecents failed: $e');
      return false;
    }
  }

  /// 打开 Android 当前应用的系统通知设置页。
  Future<bool> openNotificationSettings() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _systemSettingsChannel.invokeMethod<bool>(
            'openNotificationSettings',
          ) ??
          false;
    } catch (e) {
      debugPrint('[NotificationPermission] open settings failed: $e');
      return false;
    }
  }

  /// 初始化通知渠道与生命周期监听
  ///
  /// Web 平台不初始化。Windows 使用 local_notifier；Android / iOS / macOS /
  /// Linux 使用 flutter_local_notifications。
  Future<void> initialize(
    WidgetsBinding binding, {
    BackgroundSettingsProvider? settings,
    bool observeSettings = true,
  }) async {
    if (_initialized) return;
    _settings = settings;
    if (observeSettings) _settings?.addListener(_onSettingsChanged);
    _syncConnectionHostingState();

    if (!_supportsNotifications) {
      _initialized = true;
      return;
    }

    if (!_isAndroid && Platform.isWindows) {
      await local.LocalNotifier.instance.setup(
        appName: 'RhythmQuake',
        shortcutPolicy: local.ShortcutPolicy.requireCreate,
      );
      _initialized = true;
      _windowsForegroundReadiness.value = windowsForegroundNotificationReady;
      return;
    }

    const backgroundChannel = AndroidNotificationChannel(
      'rhythmquake_background',
      '后台地震通知',
      description: '应用处于后台时接收地震预警与信息事件通知',
      importance: Importance.high,
    );

    const foregroundChannel = AndroidNotificationChannel(
      _foregroundChannelId,
      '前台服务通知',
      description: '保证应用在后台时仍能持续接收地震预警与信息源数据',
      importance: Importance.low,
    );

    final androidNotifications = _notificationsPlugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await androidNotifications?.createNotificationChannel(backgroundChannel);
    await androidNotifications?.createNotificationChannel(foregroundChannel);

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const darwinInit = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );
    const initSettings = InitializationSettings(
      android: androidInit,
      iOS: darwinInit,
      macOS: darwinInit,
      linux: LinuxInitializationSettings(defaultActionName: '打开'),
    );
    await _notificationsPlugin.initialize(initSettings);

    _initialized = true;
  }

  @visibleForTesting
  static bool isAndroidMapUiVisible(AppLifecycleState state) =>
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;

  @visibleForTesting
  static AppLifecycleStateExt lifecycleStateFor(
    AppLifecycleState state, {
    required bool android,
  }) {
    if (android && isAndroidMapUiVisible(state)) {
      return AppLifecycleStateExt.foreground;
    }
    return switch (state) {
      AppLifecycleState.resumed => AppLifecycleStateExt.foreground,
      AppLifecycleState.inactive ||
      AppLifecycleState.hidden ||
      AppLifecycleState.paused => AppLifecycleStateExt.background,
      _ => AppLifecycleStateExt.unknown,
    };
  }

  /// 监听生命周期变化
  ///
  /// 通常在 MyApp 的 State 中通过 [AppLifecycleListener] 调用。
  /// Android 平台在后台功能开启后保持前台服务运行。
  void onLifecycleStateChanged(AppLifecycleState state) {
    if (!isBackgroundHandlingEnabled) return;
    final android = _isAndroid;
    final ext = lifecycleStateFor(state, android: android);
    // On Android an inactive (unfocused) window is still visibly foreground.
    // A focus-only transition returns before history, visibility or resync.
    final mapUiVisible = android
        ? isAndroidMapUiVisible(state)
        : ext != AppLifecycleStateExt.background;
    final mapVisibilityChanged = _mapUiVisibility.value != mapUiVisible;
    final lifecycleChanged = _state != ext;
    if (!mapVisibilityChanged && !lifecycleChanged) return;
    _state = ext;
    _mapUiVisibility.value = mapUiVisible;
    _sendAppVisibility(sendHistoryState: lifecycleChanged);
    if (lifecycleChanged && ext == AppLifecycleStateExt.foreground) {
      requestBufferedEvents();
    }

    // Android：后台功能开启时，数据连接由独立前台服务 isolate 维护。
    // 生命周期变化只负责确保服务继续运行；主 isolate 不再建立第二套连接。
    final mapBecameVisible = mapVisibilityChanged && mapUiVisible;
    if ((lifecycleChanged || mapBecameVisible) &&
        _isAndroid &&
        (_settings?.enabled ?? false)) {
      unawaited(() async {
        await _startForegroundServiceIfNeededSafely();
        if (_state == AppLifecycleStateExt.foreground ||
            (mapBecameVisible && _mapUiVisibility.value)) {
          syncSatelliteCloudLayers();
        }
      }());
    }
  }

  void syncStationConnections() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('syncStationConnections');
  }

  /// 发送 EEW 后台系统通知
  Future<void> showEewNotification(
    UnifiedQuakeData event, {
    double localIntensity = 0.0,
  }) async {
    if (!_initialized || !_supportsNotifications) return;
    if (_settings != null &&
        !_settings!.matchesEewNotificationPolicy(
          source: event.source,
          localIntensity: localIntensity,
        )) {
      return;
    }

    await _showEew(event, localIntensity);
  }

  /// 发送信息事件后台系统通知
  Future<void> showReportNotification(UnifiedQuakeData event) async {
    if (!_initialized || !_supportsNotifications) return;
    if (_settings == null || !_settings!.canNotifyReport) return;

    final presentation = UnifiedEventPresentation.fromEvent(event);
    await _show(presentation.title, presentation.notificationBody);
  }

  bool get windowsForegroundNotificationReady =>
      Platform.isWindows && _initialized && _supportsNotifications;

  /// Windows port for already authorised/constructed foreground intents.
  Future<void> postWindowsForegroundNotice(
    String title,
    String body,
  ) {
    if (!windowsForegroundNotificationReady) return Future.value();
    return _show(title, body);
  }

  /// 由前台轻通知逻辑触发的 EEW 系统通知（不检查后台设置）。
  Future<void> showEewSystemNotification(
    UnifiedQuakeData event, {
    double localIntensity = 0.0,
  }) async {
    if (!_initialized || !_supportsNotifications) return;

    await _showEew(event, localIntensity);
  }

  Future<void> _showEew(UnifiedQuakeData event, double localIntensity) async {
    if (_isAndroid) {
      final position = LocationService().currentPosition;
      await AndroidEewNotification.show(
        event,
        latitude: position?.latitude,
        longitude: position?.longitude,
      );
      return;
    }
    final display = formatDesktopEewNotice(event, localIntensity);
    await _show(display.title, display.body, isCritical: !event.isCanceled);
  }

  /// Existing desktop rendering, separate from notification eligibility and IO.
  ({String title, String body}) formatDesktopEewNotice(
    UnifiedQuakeData event,
    double localIntensity,
  ) {
    final kma = event.source == 'kmaEew';
    final baseTitle = kma
        ? UnifiedEventPresentation.fromEvent(event).title
        : '地震预警';
    final title = event.isCanceled ? '${baseTitle}取消' : baseTitle;
    final body = _buildEewBody(
      event,
      kma ? backgroundLocalIntensityForEvent(event) : localIntensity,
    );
    return (title: title, body: body);
  }

  /// 由前台轻通知逻辑触发的信息事件系统通知（不检查后台设置）。
  Future<void> showReportSystemNotification(UnifiedQuakeData event) async {
    if (!_initialized || !_supportsNotifications) return;

    final presentation = UnifiedEventPresentation.fromEvent(event);
    await _show(presentation.title, presentation.notificationBody);
  }

  Future<void> _show(
    String title,
    String body, {
    bool isCritical = false,
  }) async {
    _notificationId++;

    if (!_isAndroid && Platform.isWindows) {
      final notification = local.LocalNotification(title: title, body: body);
      await notification.show();
      return;
    }

    final androidDetails = AndroidNotificationDetails(
      'rhythmquake_background',
      '后台地震通知',
      channelDescription: '应用处于后台时接收地震预警与信息事件通知',
      importance: isCritical ? Importance.max : Importance.high,
      priority: isCritical ? Priority.max : Priority.high,
      // 使用系统默认通知音
      playSound: true,
      enableVibration: isCritical,
    );
    const darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );
    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      linux: LinuxNotificationDetails(
        urgency: isCritical
            ? LinuxNotificationUrgency.critical
            : LinuxNotificationUrgency.normal,
      ),
    );
    await _notificationsPlugin.show(_notificationId, title, body, details);
  }

  String _buildEewBody(UnifiedQuakeData event, double localIntensity) {
    final buffer = StringBuffer();
    if (event.isCanceled) {
      buffer.write('本次地震预警已取消。');
    } else {
      buffer.write(
        '震源 ${event.displayHypocenter}，M${event.magnitude.toStringAsFixed(1)}，',
      );
      buffer.write('${event.depthText}。');
      if (localIntensity > 0) {
        buffer.write('本地预估烈度 ${localIntensity.toStringAsFixed(1)}。');
      }
    }
    return buffer.toString();
  }

  /// The Android service uses this assembly by default. Tests replace only
  /// the platform sender so no real Android post can occur.
  @visibleForTesting
  Future<HostedNotificationDispatch> openRustHostedNotifications({
    required SharedPreferences preferences,
    required Future<void> Function() initializeNotifications,
    required bool Function() notificationsReady,
    required bool visible,
    Future<void> Function(String, UnifiedQuakeData)? devicePostForTest,
    bool manualClock = false,
  }) => HostedNotificationDispatch.startRust(
    initialRaw: HostedNotificationDispatch.readRaw(preferences.get),
    prepare: () async {
      await initializeNotifications();
      final ready = notificationsReady();
      if (ready) await preferences.reload();
      return (
        ready: ready,
        initialized: _initialized,
        supported: _supportsNotifications,
        raw: ready ? HostedNotificationDispatch.readRaw(preferences.get) : null,
      );
    },
    position: () {
      final position = LocationService().currentPosition;
      return position == null
          ? null
          : (latitude: position.latitude, longitude: position.longitude);
    },
    post: devicePostForTest ?? (kind, event) {
      return kind == 'eew'
          ? showEewSystemNotification(event)
          : showReportSystemNotification(event);
    },
    onFault: (error, stack) => _reportBackgroundNotificationFailure(
      'Rust hosted notification fault',
      error,
      stack,
    ),
    visible: visible,
    manualClock: manualClock,
  );

  /// 配置 Android 前台服务（仅在 Android 平台生效）。
  ///
  /// 应在 [main] 中初始化通知渠道后调用，确保切后台时能拉起前台服务。
  Future<void> configureForegroundService() async {
    if (!_isAndroid) return;
    if (_foregroundServiceConfigured) return;

    await _configureForegroundService(
      autoStartOnBoot: _settings?.autoStartOnBoot ?? false,
    );
  }

  /// 更新插件 BootReceiver 使用的开机启动配置，不重启当前服务。
  Future<void> setAutoStartOnBoot(bool enabled) async {
    if (!Platform.isAndroid) return;
    await _configureForegroundService(autoStartOnBoot: enabled);
  }

  Future<void> _configureForegroundService({
    required bool autoStartOnBoot,
  }) async {
    if (!_isAndroid) return;
    final service = _backgroundService;
    await service.configure(
      androidConfiguration: AndroidConfiguration(
        onStart: backgroundEntryPoint,
        autoStart: false,
        autoStartOnBoot: autoStartOnBoot && (_settings?.enabled ?? false),
        isForegroundMode: true,
        notificationChannelId: _foregroundChannelId,
        initialNotificationTitle: _foregroundNotificationTitle,
        initialNotificationContent: _foregroundNotificationContent,
        foregroundServiceTypes: [AndroidForegroundType.specialUse],
      ),
      iosConfiguration: IosConfiguration(
        autoStart: false,
        onForeground: backgroundEntryPoint,
        onBackground: onIosBackground,
      ),
    );
    _bindForegroundServiceEvents(service);
    _foregroundServiceConfigured = true;
    if (_settings?.enabled ?? false) {
      await _startForegroundServiceIfNeededSafely();
    }
  }

  void _bindForegroundServiceEvents(FlutterBackgroundService service) {
    _foregroundEventSubscription ??= service
        .on('foregroundUnifiedEvent')
        .listen((payload) {
          if (payload == null) return;
          try {
            _foregroundUnifiedController.add(UnifiedQuakeData.fromMap(payload));
          } catch (error, stack) {
            debugPrint('前台服务统一事件解码失败: $error\n$stack');
          }
        });
    _foregroundQuakeSubscription ??= service.on('foregroundQuakeEvent').listen((
      payload,
    ) {
      if (payload == null) return;
      try {
        _foregroundQuakeController.add(
          QuakeMessage.fromMap(Map<String, dynamic>.from(payload)),
        );
      } catch (error, stack) {
        debugPrint('前台服务原始事件解码失败: $error\n$stack');
      }
    });
    if (kIsWeb || !Platform.isAndroid) {
      _foregroundListSubscription ??= service.on('foregroundSourceList').listen(
        (payload) {
          if (payload != null) _foregroundListController.add(payload);
        },
      );
    }
    _foregroundCencIrSubscription ??= service.on('foregroundCencIrData').listen(
      (payload) {
        if (payload == null) return;
        try {
          _foregroundCencIrController.add(CencIrData.fromMap(payload));
        } catch (error, stack) {
          debugPrint('前台服务 CENC 烈度解码失败: $error\n$stack');
        }
      },
    );
    _foregroundCencIrListSubscription ??= service
        .on('foregroundCencIrList')
        .listen((payload) {
          if (payload != null) _foregroundCencIrListController.add(payload);
        });
    _foregroundWeatherSubscription ??= service
        .on('foregroundWeatherAlarm')
        .listen((payload) {
          if (payload == null) return;
          try {
            _foregroundWeatherController.add(WeatherAlarm.fromMap(payload));
          } catch (error, stack) {
            debugPrint('前台服务天气预警解码失败: $error\n$stack');
          }
        });
    _foregroundTsunamiSubscription ??= service
        .on('foregroundTsunamiEvent')
        .listen((payload) {
          if (payload == null) return;
          try {
            _foregroundTsunamiController.add(TsunamiMessage.fromMap(payload));
          } catch (error, stack) {
            debugPrint('前台服务海啸事件解码失败: $error\n$stack');
          }
        });
    _foregroundStatusSubscription ??= service
        .on('foregroundSourceStatus')
        .listen((payload) {
          if (payload == null) return;
          final name = payload['sourceName']?.toString();
          final rawStatus = payload['status']?.toString();
          if (name == null || rawStatus == null) return;
          SourceStatus? status;
          for (final candidate in SourceStatus.values) {
            if (candidate.name == rawStatus) {
              status = candidate;
              break;
            }
          }
          if (status != null) {
            _foregroundStatusController.add(
              SourceStatusUpdate(
                name,
                status,
                authenticationStatus: payload['authenticationStatus'] is String
                    ? payload['authenticationStatus'] as String
                    : null,
                credentialInfo: SourceCredentialInfo.fromMap(
                  payload['credentialInfo'],
                ),
              ),
            );
          }
        });
    _foregroundStationSubscription ??= service
        .on('foregroundMapAuxData')
        .listen((payload) {
          if (payload == null) return;
          if (!_mapAuxKinds.contains(payload['kind'])) {
            _stationFailure(
              'mapAuxType',
              FormatException('Non-auxiliary packet: ${payload['kind']}'),
            );
            return;
          }
          _foregroundStationController.add(payload);
        });
    _foregroundStationHistoryEndedSubscription ??= service
        .on('stationHistoryRecordingEnded')
        .listen((payload) {
          if (payload != null) {
            _foregroundStationHistoryEndedController.add(payload);
          }
        });
    _foregroundCmtSubscription ??= service.on('foregroundCmtList').listen((
      payload,
    ) {
      if (payload != null) _foregroundCmtController.add(payload);
    });
    _foregroundAuxSubscription ??= service.on('foregroundAuxData').listen((
      payload,
    ) {
      if (payload != null) _foregroundAuxController.add(payload);
    });
    _foregroundBufferedSubscription ??= service
        .on('foregroundBufferedEvent')
        .listen((payload) {
          if (payload == null) return;
          try {
            _foregroundBufferedController.add(
              UnifiedQuakeData.fromMap(payload),
            );
          } catch (error) {
            debugPrint(
              '[BackgroundEvent] buffered report decode failed: $error',
            );
          }
        });
    _foregroundReadySubscription ??= service.on('foregroundBridgeReady').listen(
      (payload) {
        _foregroundNotificationsReady = payload?['notificationsReady'] == true;
        _foregroundNotificationError = payload?['notificationError'] as String?;
        _sendAppVisibility();
        if (payload?['fromRequest'] != true) requestBufferedEvents();
        requestSourceStatuses();
      },
    );
  }

  /// 只回传前台服务已有气象实况，不发起 HTTP 请求或重建连接。
  void requestLocalWeatherState() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('requestLocalWeatherState');
  }

  void requestJianStatus() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('requestJianStatus');
  }

  void updateAggregateDefaultServer(String source, int index) {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('aggregateDefaultServer', {
      'source': source,
      'index': index,
    });
  }

  Future<void> requestJianCredentialReload() async {
    if (!isAndroidConnectionHostedByForegroundService) return;
    final service = _backgroundService;
    if (await service.isRunning()) {
      service.invoke('reloadJianCredentials');
    }
  }

  /// Updates push filtering without restarting background connections.
  void updateJmaVolcanoPushEnabled(bool enabled) {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('jmaVolcanoPushEnabled', {
      'value': enabled,
    });
  }

  /// Updates detector parameters without restarting background connections.
  void updatePAlertDetectionSensitivity(int sensitivity) {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('palertDetectionSensitivity', {
      'value': sensitivity.clamp(1, 3),
    });
  }

  /// 设置改变后要求前台服务重新读取 SharedPreferences 并重建连接。
  Future<void> requestSourceReload({bool force = false}) async {
    if (!isAndroidConnectionHostedByForegroundService) return;
    return _sourceReloadRequests.request(force);
  }

  void syncSatelliteCloudLayers() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('syncSatelliteCloudLayers');
  }

  void syncWeatherMapLayers() {
    if (!isAndroidConnectionHostedByForegroundService) return;
    _backgroundService.invoke('syncWeatherMapLayers');
  }

  /// 安全地尝试启动前台服务，避免 Android 12+ 限制导致未处理异常。
  Future<void> _startForegroundServiceIfNeededSafely() async {
    if (!_isAndroid) return;
    if (!(_settings?.enabled ?? false)) return;
    try {
      await startForegroundService();
    } on PlatformException catch (e, stack) {
      debugPrint('启动前台服务失败: $e');
      debugPrint('堆栈: $stack');
    }
  }

  /// 启动 Android 前台服务（仅在 Android 平台生效）。
  Future<void> startForegroundService() async {
    if (!_isAndroid) return;

    final service = _backgroundService;
    if (await service.isRunning()) {
      _isForegroundServiceRunning = true;
      _syncConnectionHostingState();
      _sendAppVisibility();
      if (_mapUiVisibility.value && isAndroidConnectionHostedByForegroundService) {
        service.invoke('ensureSourcesStarted');
      }
      return;
    }
    _isForegroundServiceRunning = false;
    _foregroundNotificationsReady = false;
    _syncConnectionHostingState();
    await service.startService();
    _isForegroundServiceRunning = await service.isRunning();
    _syncConnectionHostingState();
    _sendAppVisibility();
  }

  /// 停止 Android 前台服务（仅在 Android 平台生效）。
  Future<void> stopForegroundService({bool force = false}) async {
    if (!_isAndroid) return;
    if (!force && (_settings?.enabled ?? false)) {
      debugPrint('保持 Android 前台服务运行：后台功能仍开启，忽略非强制停止请求');
      return;
    }
    if (!_isForegroundServiceRunning) {
      // 即使本地标记未运行，也尝试停止，避免进程重启后状态不一致。
      final service = _backgroundService;
      if (await service.isRunning()) {
        service.invoke('stopService');
      }
      _isForegroundServiceRunning = false;
      _foregroundNotificationsReady = false;
      _syncConnectionHostingState();
      return;
    }

    final service = _backgroundService;
    service.invoke('stopService');
    _isForegroundServiceRunning = false;
    _foregroundNotificationsReady = false;
    _syncConnectionHostingState();
  }

  /// 当前平台是否支持后台生命周期处理与 Android 前台服务（仅 Android / iOS）。
  bool get isBackgroundHandlingEnabled {
    if (kIsWeb) return false;
    if (_isAndroid || Platform.isIOS) return true;
    return false;
  }

  /// 当前平台是否支持系统本地通知（Android / iOS / macOS / Windows / Linux）。
  bool get _supportsNotifications {
    if (kIsWeb) return false;
    return true;
  }
}

// Early bootstrap runs before the source reload loop has registered listeners.
// Retry only this serial setup, never start a second connection owner.
Future<SharedPreferences> _initializeServiceStorage() async {
  while (true) {
    try {
      await initializeNativeCore();
      await initializeHistoryFileStorage();
      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      return preferences;
    } catch (error, stack) {
      debugPrint('[BackgroundSources] bootstrap failed: ${error.runtimeType}\n$stack');
      await Future<void>.delayed(const Duration(seconds: 30));
    }
  }
}

/// Test-only seams for the real background entry point. Production always
/// calls the entry point without hooks.
@visibleForTesting
final class BackgroundEntryTestHooks {
  const BackgroundEntryTestHooks({
    this.android = false,
    this.initializeStorage,
    this.onRecordingChanged,
    this.onSourcesStarting,
    this.onAcceptedSink,
  });

  /// Overrides only the Android hosted-notification route selection.
  final bool android;

  /// Replaces the storage/native bootstrap in tests that cannot load plugins.
  final Future<SharedPreferences> Function()? initializeStorage;

  /// Observes the production recording-state path.
  final void Function(bool recording)? onRecordingChanged;

  /// Called immediately before the production background-source start.
  final void Function()? onSourcesStarting;

  /// Receives the production accepted-event handoff after the source start so
  /// tests can submit retained telegrams through the background entry path.
  final void Function(
    Future<void> Function(UnifiedQuakeData event, bool isUpdate) accept,
  )?
  onAcceptedSink;
}

/// Android 前台服务入口点。
///
/// 必须在顶层且带 [@pragma('vm:entry-point')] 注解，否则会被 Dart 树摇优化移除。
@pragma('vm:entry-point')
Future<void> backgroundEntryPoint(
  ServiceInstance service, {
  @visibleForTesting BackgroundEntryTestHooks? testHooks,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  debugPrint('[BackgroundSources] service entry');
  final preferences = testHooks?.initializeStorage != null
      ? await testHooks!.initializeStorage!()
      : await _initializeServiceStorage();

  // Boot/watchdog starts have no UI provider; consult persisted user consent.
  final notificationSettings = BackgroundSettingsProvider();
  final bool consent;
  try {
    consent = notificationSettings.permitsHostedStart(preferences);
    if (consent) await notificationSettings.load(preferences);
  } catch (_) {
    notificationSettings.dispose();
    rethrow;
  }
  if (!consent) {
    notificationSettings.dispose();
    await service.stopSelf();
    return;
  }
  final stationHistoryRecorder = BackgroundStationHistoryRecorder(
    preserveMissingIndexedRecords: Platform.isAndroid,
    preferenceKey: AppEdition.isPublic
        ? '${_backgroundEewHistoryPreferenceKey}_public'
        : _backgroundEewHistoryPreferenceKey,
    onRecordingEnded: (records) =>
        service.invoke('stationHistoryRecordingEnded', {'records': records}),
  );
  final notifications = BackgroundService();
  final useRustHostedNotifications = HostedNotificationDispatch.usesRustFor(
    isWeb: kIsWeb,
    isAndroid: testHooks?.android ?? Platform.isAndroid,
  );
  var notificationsReady = false;
  String? hostedNotificationError;
  void reportNotificationFailure(
    String phase,
    Object error,
    StackTrace stack,
  ) {
    hostedNotificationError ??= '$phase: $error';
    _reportBackgroundNotificationFailure(phase, error, stack);
  }

  Future<void> configureNotifications() async {
    if (notificationsReady) return;
    try {
      await notifications.initialize(
        WidgetsBinding.instance,
        settings: notificationSettings,
        observeSettings: false,
      );
      notificationsReady = true;
      service.invoke('foregroundBridgeReady', {
        'notificationsReady': true,
        'notificationError': hostedNotificationError,
        'fromRequest': false,
      });
    } catch (error, stack) {
      reportNotificationFailure('notification setup failed', error, stack);
    }
  }

  Future<void>? notificationSetup;
  Future<void> initializeNotifications() => notificationSetup ??=
      configureNotifications().whenComplete(() => notificationSetup = null);
  if (!useRustHostedNotifications) unawaited(initializeNotifications());
  final bufferedEvents = BackgroundAcceptedEventBuffer(preferences);
  var appVisible = false;
  var stationUiVisible = false;
  var stationHistoryRecording = false;
  final latestSourceStatuses = <String, Map<String, dynamic>>{};
  final hostedListWriter =
      !kIsWeb && Platform.isAndroid
      ? HostedListWriter()
      : null;
  final latestSourceLists = <String, Map<String, dynamic>>{};
  final latestCencIrLists = <String, Map<String, dynamic>>{};
  Map<String, dynamic>? latestCencIrData;

  final seedWorkers = <String, HostedStationWorkerFrame>{};
  var managedArchiveQueue = Future<void>.value();
  late final Future<void> Function(HostedStationWorkerFrame) recordWorker;
  void updateStationHistoryRecording(
    bool recording, {
    List<Map<String, dynamic>> groups = const [],
    List<String>? enabledKinds,
  }) {
    final seeds = recording
        ? List<HostedStationWorkerFrame>.of(seedWorkers.values)
        : const <HostedStationWorkerFrame>[];
    if (recording) seedWorkers.clear();
    stationHistoryRecording = recording;
    testHooks?.onRecordingChanged?.call(recording);
    updateHostedStationWorkerRecording(recording);
    notifications._stationBridgeCoalescer?.setRecording(recording);
    managedArchiveQueue = managedArchiveQueue
        .then((_) async {
          if(!recording)await drainHostedNiedHistory();
          await stationHistoryRecorder.setRecording(
            recording,
            groups: groups,
            enabledKinds: enabledKinds,
            preferences: preferences,
          );
          if (recording) {
            await seedLatestHostedNiedHistory();
            for (final frame in seeds) {
              await recordWorker(frame);
            }
          }
        })
        .catchError((Object e, StackTrace st) {
          _stationFailure('recordingWindow', e, st);
        });
  }

  Future<void> notifyAcceptedEvent(UnifiedQuakeData event) async {
    if (appVisible) return;
    try {
      await initializeNotifications();
      if (!notificationsReady) return;
      await preferences.reload();
      await notificationSettings.load(preferences);
      if (appVisible) return;
      if (event.isEew) {
        await notifications.showEewNotification(
          event,
          localIntensity: backgroundLocalIntensityForEvent(event),
        );
      } else {
        await notifications.showReportNotification(event);
      }
    } catch (error) {
      debugPrint('[BackgroundEvent] notification failed: $error');
    }
  }

  final HostedNotificationDispatch hostedNoticeDispatch;
  if (useRustHostedNotifications) {
    HostedNotificationDispatch? opened;
    Object? openError;
    try {
      opened = await notifications.openRustHostedNotifications(
        preferences: preferences,
        initializeNotifications: initializeNotifications,
        notificationsReady: () => notificationsReady,
        visible: appVisible,
      );
    } catch (error, stack) {
      openError = error;
      reportNotificationFailure(
        'Rust hosted notification unavailable',
        error,
        stack,
      );
    }
    if (opened != null) {
      hostedNoticeDispatch = opened;
      // Only report the hosted path ready once the chosen owner has bound its
      // preferences and Android channel initialization has succeeded.
      unawaited(initializeNotifications());
    } else {
      // Failure isolates only the notification feature. Sources, recording
      // and listeners below keep starting, and no Dart notification route is
      // constructed as a silent fallback.
      hostedNoticeDispatch = HostedNotificationDispatch.unavailable(
        openError ?? StateError('Rust hosted notification did not start'),
      );
    }
  } else {
    hostedNoticeDispatch = HostedNotificationDispatch.dart(notifyAcceptedEvent);
  }

  Future<void> sendUnifiedEvent(UnifiedQuakeData event, bool isUpdate) async {
    if (event.isEew &&
        !event.isReplay &&
        !event.isHistory &&
        !event.isSnapshot) {
      // Restore per-frame delivery before the UI receives the event. Waiting for
      // the UI to report recording state would leave a cross-isolate race in
      // which the first background station frame could still be coalesced.
      if (!stationHistoryRecording) updateStationHistoryRecording(true);
      unawaited(stationHistoryRecorder.observeEewEvent(event));
    }
    bufferedEvents.add(event);
    service.invoke('foregroundUnifiedEvent', event.toMap());
    hostedNoticeDispatch.accepted(event, isUpdate);
  }

  Future<void> sendQuakeEvent(QuakeMessage event) async {
    service.invoke('foregroundQuakeEvent', event.toMap());
  }

  Future<void> sendSourceList(String source, List<QuakeMessage> events) async {
    if (hostedListWriter != null) {
      try {
        await hostedListWriter.send(source, events);
        MapDragTrace.mark(
          'RQ/sourceList.bus.sent.${hostedListTraceTag(source)}',
        );
      } catch (e, st) {
        FlutterError.reportError(FlutterErrorDetails(exception: e, stack: st));
        rethrow;
      }
      return;
    }
    final payload = <String, dynamic>{
      'source': source,
      'items': events.map((event) => event.toMap()).toList(),
    };
    latestSourceLists[source] = payload;
    MapDragTrace.mark('RQ/sourceList.legacyInvoke');
    service.invoke('foregroundSourceList', payload);
  }

  Future<void> sendCencIrData(CencIrData data) async {
    final payload = data.toMap();
    latestCencIrData = payload;
    service.invoke('foregroundCencIrData', payload);
  }

  Future<void> sendCencIrList(
    String source,
    List<Map<String, dynamic>> items,
  ) async {
    final payload = <String, dynamic>{'source': source, 'items': items};
    latestCencIrLists[source] = payload;
    service.invoke('foregroundCencIrList', payload);
  }

  Future<void> sendWeatherAlarm(WeatherAlarm alarm) async {
    service.invoke('foregroundWeatherAlarm', alarm.toMap());
  }

  Future<void> sendTsunamiEvent(TsunamiMessage event) async {
    service.invoke('foregroundTsunamiEvent', event.toMap());
  }

  Future<void> sendSourceStatus(SourceStatusUpdate update) async {
    final payload = <String, dynamic>{
      'sourceName': update.sourceName,
      'status': update.status.name,
      'authenticationStatus': update.authenticationStatus,
      'credentialInfo': update.credentialInfo?.toMap(),
    };
    latestSourceStatuses[update.sourceName] = payload;
    service.invoke('foregroundSourceStatus', payload);
  }

  Future<bool> writeNiedPreparedHistory(
    NiedPipelineFrame prepared, {
    required bool strict,
  }) async {
    if (!stationHistoryRecording && !stationHistoryRecorder.recording) return false;
    try {
      final frame =
          prepared.yahooArchive ??
          MapDragTrace.measure<StationHistoryFrame>(
            'RQ/stations.background.niedAuthoritativeWrite',
            () => StationHistoryFrame(
              receivedAt:
                  prepared.hostedReceipt ??
                  prepared.hostedTransitionAt ??
                  (throw StateError(
                    'Missing NIED observation/transition receipt',
                  )),
              snapshot: prepared.history,
              originalJson: prepared.original,
            ),
          );
      final accepted = await stationHistoryRecorder.acceptPreparedNiedFrame(
        frame,
      );
      MapDragTrace.mark(
        accepted
            ? 'RQ/stations.background.niedPreparedAccepted'
            : 'RQ/stations.background.niedPreparedRejected',
      );
      return accepted;
    } on Object catch (error, stack) {
      _stationFailure('archive.nied', error, stack);
      return false;
    }
  }

  var stopping = false;

  // Failure of station display must not tear down unrelated background EEW
  // ingestion/notifications or background recording. The failed sink stays
  // explicit until engine restart; it is never replaced by a legacy backend.
  final HostedStationBus? stationBus = () {
    try {
      return HostedStationBus.writer();
    } on Object catch (e, st) {
      _stationFailure('open', e, st);
      unawaited(
        sendSourceStatus(
          SourceStatusUpdate('Android station transport', SourceStatus.error),
        ),
      );
      return null;
    }
  }();
  final dormantViews = DormantStationViews<Uint8List>();
  Timer? dormantReaderWatch;
  void emitStation(String kind, Uint8List bytes) {
    if (stopping || stationBus == null) return;
    try {
      MapDragTrace.measure(
        'RQ/stations.bus.publish.$kind',
        () => stationBus.publish(bytes),
      );
    } on Object catch (e, st) {
      _stationFailure('publish.$kind', e, st);
    }
  }

  void flushDormantStationViews() => dormantViews.flush(emitStation);
  void publishStation(String kind, Uint8List bytes, {required bool isView}) {
    if (stopping || stationBus == null) return;
    try {
      dormantViews.submit(
        kind,
        bytes,
        receiverAvailable:
            !isView || stationUiVisible || stationBus.hasRecentReader,
        emit: emitStation,
      );
    } on Object catch (e, st) {
      _stationFailure('readerStatus', e, st);
      return;
    }
    if (dormantViews.isEmpty) return;
    dormantReaderWatch ??= Timer.periodic(const Duration(milliseconds: 200), (
      _,
    ) {
      if (stopping || dormantViews.isEmpty) {
        dormantReaderWatch?.cancel();
        dormantReaderWatch = null;
        return;
      }
      try {
        if (stationBus.hasRecentReader) flushDormantStationViews();
      } on Object catch (e, st) {
        _stationFailure('readerStatus', e, st);
        dormantReaderWatch?.cancel();
        dormantReaderWatch = null;
      }
    });
  }

  Future<void> sendStationData(
    Map<String, dynamic> payload, {
    bool archivedInBackground = false,
  }) async {
    final kind = payload['kind'];
    if (kind is! String) {
      _stationFailure(
        'kind',
        const FormatException('Missing station/aux kind'),
      );
      return;
    }
    if (_mapAuxKinds.contains(kind)) {
      notifications._stationBridgeCoalescer ??=
          ForegroundStationBridgeCoalescer(
            emit: (v) => service.invoke('foregroundMapAuxData', v),
            paused: !stationUiVisible,
            recording: stationHistoryRecording,
          );
      notifications._stationBridgeCoalescer!.submit(payload);
      return;
    }
    if (!_stationBusKinds.contains(kind)) {
      _stationFailure('kind', FormatException('Unknown station kind: $kind'));
      return;
    }
    try {
      final data = const StandardMessageCodec().encodeMessage(payload)!;
      final bytes = Uint8List(data.lengthInBytes + 1)
        ..[0] = (kind == 'palert' ? 2 : 0) | (archivedInBackground ? 1 : 0)
        ..setRange(
          1,
          data.lengthInBytes + 1,
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        );
      publishStation(
        kind,
        bytes,
        isView: HostedStationFanout.viewKey(kind) != null,
      );
    } on Object catch (e, st) {
      _stationFailure('encode.$kind', e, st);
    }
  }

  void sendManagedStationData(
    Map<String, dynamic> payload,
    StationHistoryFrame? archive,
  ) {
    final kind = switch (payload['kind']) {
      'whewsNied' => 'nied',
      'whewsKma' => 'kma',
      'whewsSnet' => 'snet',
      final String name => name,
      final other => throw ArgumentError.value(other, 'kind'),
    };
    // The map and its other consumers must not wait for disk/manifest IO.
    unawaited(sendStationData(payload));
    managedArchiveQueue = managedArchiveQueue
        .then((_) async {
          final result = await stationHistoryRecorder.acceptManagedFrame(
            archive,
            kind,
            displayOnly:
                payload['archiveDisplayOnly'] == true ||
                (kind == 'palert' &&
                    hostedPAlertCatalogueOnly(payload, transition: false)),
          );
          MapDragTrace.mark('RQ/stations.managedArchive.$kind.${result.name}');
        })
        .catchError((Object e, StackTrace st) {
          _stationFailure('archive.$kind', e, st);
        });
  }

  recordWorker = (HostedStationWorkerFrame frame) async {
    try {
      final result = await stationHistoryRecorder.acceptManagedFrame(
        frame.takeArchive(),
        frame.kind,
        displayOnly: frame.displayOnly,
      );
      MapDragTrace.mark(
        'RQ/stations.managedArchive.${frame.kind}.${result.name}',
      );
    } on Object catch (e, st) {
      _stationFailure('archive.${frame.kind}', e, st);
    }
  };
  void sendHostedWorkerStationData(HostedStationWorkerFrame frame) {
    frame.setArchived(false); // not an archive receipt: publish before disk.
    publishStation(frame.kind, frame.display, isView: true);
    if (stationHistoryRecording) {
      managedArchiveQueue = managedArchiveQueue.then(
        (_) => recordWorker(frame),
      );
    } else if (frame.displayOnly) {
      seedWorkers.remove(frame.kind);
      stationHistoryRecorder.clearManagedSeed(frame.kind);
    } else {
      seedWorkers[frame.kind] = frame;
    }
  }

  Future<void> sendCmtList(
    String source,
    List<Map<String, dynamic>> items,
  ) async {
    service.invoke('foregroundCmtList', {'source': source, 'items': items});
  }

  Future<void> sendAuxData(Map<String, dynamic> payload) async {
    service.invoke('foregroundAuxData', payload);
  }

  Timer? notificationDebounceTimer;
  String? lastNotificationTitle;
  String? lastNotificationContent;
  String? pendingNotificationTitle;
  String? pendingNotificationContent;

  void scheduleForegroundNotificationUpdate(String title, String content) {
    if (stopping || service is! AndroidServiceInstance) return;
    pendingNotificationTitle = title;
    pendingNotificationContent = content;
    if (title == lastNotificationTitle && content == lastNotificationContent) {
      return;
    }
    notificationDebounceTimer?.cancel();
    notificationDebounceTimer = Timer(const Duration(milliseconds: 350), () {
      if (stopping) return;
      final nextTitle = pendingNotificationTitle;
      final nextContent = pendingNotificationContent;
      if (nextTitle == null || nextContent == null) return;
      if (nextTitle == lastNotificationTitle &&
          nextContent == lastNotificationContent) {
        return;
      }
      lastNotificationTitle = nextTitle;
      lastNotificationContent = nextContent;
      unawaited(
        service
            .setForegroundNotificationInfo(
              title: nextTitle,
              content: nextContent,
            )
            .catchError((Object error) {
              debugPrint(
                '[BackgroundService] update foreground notification failed: $error',
              );
            }),
      );
    });
  }

  Future<void>? reloadFuture;
  bool reloadPending = false;
  bool forceReloadPending = false;
  bool stationSyncPending = false;
  late Future<void> Function({bool force, bool stationSyncOnly}) reloadSources;

  final sourceRetry = HostedSourceRetry(
    reload: () => reloadSources(force: true),
    reportUnavailable: (error, stack) {
      debugPrint('[BackgroundSources] Rust retry unavailable: $error\n$stack');
    },
  );

  Future<void> startSources() async {
    if (stopping) return;
    sourceRetry.cancel();
    latestSourceStatuses.clear();
    latestSourceLists.clear();
    latestCencIrLists.clear();
    latestCencIrData = null;
    debugPrint('[BackgroundSources] preparing source list bus');
    try {
      // Ownership is a reload barrier: never attach new sources if the old
      // native generation (including messages already sent to Dart) survives.
      if (hostedListWriter != null) {
        try {
          await hostedListWriter.clear();
        } catch (e, st) {
          MapDragTrace.mark('RQ/sourceList.bus.resetRejected');
          FlutterError.reportError(
            FlutterErrorDetails(exception: e, stack: st),
          );
          rethrow;
        }
      }
      if (stopping) return;
      debugPrint('[BackgroundSources] starting sources');
      testHooks?.onSourcesStarting?.call();
      testHooks?.onAcceptedSink?.call(sendUnifiedEvent);
      await startBackgroundSources(
        onUnifiedEvent: sendUnifiedEvent,
        onQuakeEvent: sendQuakeEvent,
        onSourceList: sendSourceList,
        catalogueWriter: hostedListWriter,
        onCencIrData: sendCencIrData,
        onCencIrList: sendCencIrList,
        onWeatherAlarm: sendWeatherAlarm,
        onTsunamiEvent: sendTsunamiEvent,
        onSourceStatus: sendSourceStatus,
        onStationData: sendStationData,
        onClearHostedStationSeed: (kind) {
          seedWorkers.remove(kind);
          dormantViews.invalidate(kind);
          managedArchiveQueue = queueHostedArchiveReset(
            managedArchiveQueue,
            () => stationHistoryRecorder.clearManagedSeed(kind),
          );
          unawaited(
            sendStationData({'kind': 'hostedSourceReset', 'source': kind}),
          );
        },
        onManagedStationData: sendManagedStationData,
        onHostedStationWorkerFrame: sendHostedWorkerStationData,
        onCmtList: sendCmtList,
        onAuxData: sendAuxData,
        isStationUiVisible: () => stationUiVisible,
        niedPhysicalRequested: stationBus?.niedPhysicalRequested,
        isStationHistoryRecording: () => stationHistoryRecording,
        writeNiedPreparedHistory: writeNiedPreparedHistory,
        onForegroundNotificationChanged: scheduleForegroundNotificationUpdate,
      );
    } catch (error, stack) {
      debugPrint('[BackgroundSources] startup failed: $error\n$stack');
      if (!stopping) sourceRetry.afterFailure();
    }
  }

  reloadSources = ({bool force = false, bool stationSyncOnly = false}) {
    if (stopping) return Future<void>.value();
    stationSyncPending |= stationSyncOnly;
    reloadPending |= !stationSyncOnly;
    forceReloadPending = forceReloadPending || force;
    return reloadFuture ??= () async {
      try {
        while (!stopping && (reloadPending || stationSyncPending)) {
          final updateSources = reloadPending;
          final updateStations = stationSyncPending;
          reloadPending = false;
          stationSyncPending = false;
          final forceReload = forceReloadPending;
          forceReloadPending = false;
          if (updateSources &&
              (forceReload || !await reloadBackgroundStationSettings())) {
            await startSources();
          }
          if (updateStations && !stopping) {
            await syncBackgroundStationConnections(uiVisible: stationUiVisible);
          }
        }
      } finally {
        reloadFuture = null;
      }
    }();
  };

  service.on('ensureSourcesStarted').listen((_) {
    if (stopping || reloadFuture != null || backgroundSourcesStarted) return;
    unawaited(reloadSources(force: true));
  });
  service.on('requestLocalWeatherState').listen((_) {
    for (final payload in backgroundLocalWeatherSnapshots()) {
      unawaited(sendAuxData(payload));
    }
  });

  service.on('requestJianStatus').listen((_) {
    final status = backgroundJianStatus();
    if (status != null) unawaited(sendSourceStatus(status));
  });

  service.on('syncSatelliteCloudLayers').listen((_) {
    unawaited(() async {
      await syncBackgroundSatelliteCloudLayers();
      for (final payload in backgroundSatelliteCloudSnapshots()) {
        await sendStationData(payload);
      }
    }());
  });

  service.on('syncWeatherMapLayers').listen((_) {
    unawaited(() async {
      await syncBackgroundWeatherMapLayers();
      for (final payload in backgroundWeatherMapSnapshots()) {
        await sendStationData(payload);
      }
      final typhoon = backgroundWeatherMapTyphoonSnapshot();
      if (typhoon != null) await sendAuxData(typhoon);
    }());
  });

  service.on('reloadJianCredentials').listen((_) {
    reloadBackgroundJianCredentials();
    unawaited(reloadSources(stationSyncOnly: true));
  });

  service.on('appVisibility').listen((event) {
    appVisible = event?['visible'] == true;
    hostedNoticeDispatch.visibility(appVisible);
    final nextStationUiVisible = event?['stationUiVisible'] == true;
    if (stationUiVisible != nextStationUiVisible) {
      stationUiVisible = nextStationUiVisible;
      if (!stationUiVisible) stationBus?.clearNiedPhysical();
      if (stationUiVisible) flushDormantStationViews();
      notifications._stationBridgeCoalescer?.setPaused(!stationUiVisible);
      unawaited(reloadSources(stationSyncOnly: true));
    }
  });
  service.on('syncStationConnections').listen((_) {
    unawaited(reloadSources(stationSyncOnly: true));
  });
  service.on('stationHistoryRecording').listen((event) {
    final groups = (event?['groups'] as List? ?? const [])
        .whereType<Map>()
        .map(Map<String, dynamic>.from)
        .toList();
    final enabledKinds = (event?['enabledKinds'] as List? ?? const [])
        .whereType<String>()
        .toList();
    updateStationHistoryRecording(
      event?['recording'] == true,
      groups: groups,
      enabledKinds: enabledKinds,
    );
  });
  service.on('requestBufferedEvents').listen((_) {
    service.invoke('foregroundBridgeReady', {
      'notificationsReady': notificationsReady,
      'notificationError': hostedNotificationError,
      'fromRequest': true,
    });
    for (final event in bufferedEvents.snapshot()) {
      service.invoke('foregroundBufferedEvent', event.toMap());
    }
  });
  if (hostedListWriter != null) {
    service.on('requestHostedSourceLists').listen((_) {
      unawaited(
        hostedListWriter.replay().catchError((Object e, StackTrace st) {
          FlutterError.reportError(
            FlutterErrorDetails(exception: e, stack: st),
          );
        }),
      );
    });
  }
  service.on('requestInitialSourceState').listen((_) {
    for (final payload in latestSourceStatuses.values) {
      service.invoke('foregroundSourceStatus', payload);
    }
    if (hostedListWriter != null) {
      unawaited(
        hostedListWriter.replay().catchError((Object e, StackTrace st) {
          FlutterError.reportError(
            FlutterErrorDetails(exception: e, stack: st),
          );
        }),
      );
    } else
      for (final payload in latestSourceLists.values) {
        MapDragTrace.mark('RQ/sourceList.legacyInvoke');
        service.invoke('foregroundSourceList', payload);
      }
    for (final payload in latestCencIrLists.values) {
      service.invoke('foregroundCencIrList', payload);
    }
    if (latestCencIrData != null) {
      service.invoke('foregroundCencIrData', latestCencIrData);
    }
  });
  service.on('requestSourceStatuses').listen((_) {
    for (final payload in latestSourceStatuses.values) {
      service.invoke('foregroundSourceStatus', payload);
    }
  });
  service.invoke('foregroundBridgeReady', {
    'notificationsReady': notificationsReady,
    'notificationError': hostedNotificationError,
    'fromRequest': false,
  });

  service.on('reloadSources').listen((event) {
    unawaited(reloadSources(force: event?['force'] == true));
  });
  service.on('aggregateDefaultServer').listen((event) {
    final source = event?['source'];
    final index = event?['index'];
    if (source is String && index is int) {
      setBackgroundAggregateDefaultServer(source, index);
    }
  });
  service.on('jmaVolcanoPushEnabled').listen((event) {
    final value = event?['value'];
    if (value is bool) setBackgroundJmaVolcanoPushEnabled(value);
  });
  service.on('palertDetectionSensitivity').listen((event) {
    final value = event?['value'];
    if (value is int) setBackgroundPAlertDetectionSensitivity(value);
  });

  // 接收主 isolate 的停止指令
  service.on('stopService').listen((event) {
    unawaited(() async {
      stopping = true;
      dormantReaderWatch?.cancel();
      dormantViews.clear();
      stationBus?.close();
      notifications._stationBridgeCoalescer?.dispose();
      notifications._stationBridgeCoalescer = null;
      sourceRetry.dispose();
      notificationDebounceTimer?.cancel();
      notificationSettings.dispose();
      hostedNoticeDispatch.dispose();
      await bufferedEvents.flush();
      await managedArchiveQueue;
      await drainHostedNiedHistory();
      await reloadFuture;
      await stopBackgroundSources();
      if (hostedListWriter != null) {
        try {
          await hostedListWriter.close();
        } catch (e, st) {
          FlutterError.reportError(
            FlutterErrorDetails(exception: e, stack: st),
          );
        }
      }
      service.stopSelf();
    }());
  });

  await reloadSources(force: true);
}

double backgroundLocalIntensityForEvent(UnifiedQuakeData event) {
  final position = LocationService().currentPosition;
  if (event.source == 'kmaEew') {
    return kmaEewLocalIntensityAt(
          event,
          position?.latitude,
          position?.longitude,
        ) ??
        double.negativeInfinity;
  }
  final lat = event.lat;
  final lng = event.lng;
  if (position != null && lat != null && lng != null) {
    try {
      final distance = QuakeCalculator.haversineDistance(
        position.latitude,
        position.longitude,
        lat,
        lng,
      );
      return IntensityCalculator.calculate(
        mag: event.magnitude,
        distance: distance,
      );
    } catch (error) {
      debugPrint('[BackgroundEvent] local intensity failed: $error');
    }
  }
  final maxIntensity = double.tryParse(event.maxIntensity);
  return maxIntensity != null && maxIntensity > 0 ? maxIntensity : 0.0;
}

/// iOS 后台任务入口（flutter_background_service 要求提供，但 iOS 仍走现有 AppLifecycle 逻辑）。
@pragma('vm:entry-point')
Future<bool> onIosBackground(ServiceInstance service) async {
  WidgetsFlutterBinding.ensureInitialized();
  return true;
}
