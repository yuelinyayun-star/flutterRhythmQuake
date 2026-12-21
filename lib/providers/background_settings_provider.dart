/// 移动端后台设置提供者
///
/// 管理应用在后台运行时的行为与通知策略，包括：
/// - 后台运行总开关
/// - 信息事件后台通知开关
/// - EEW 后台通知开关及本地烈度阈值
///
/// 所有设置持久化到 SharedPreferences。
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/background_api.dart';
import '../core/background_station_connection.dart';
import '../models/native_notification_settings_wire.dart';
import '../services/native_notification_preference_owner.dart';

/// 移动端应用外浮窗的 EEW 触发条件。
///
/// 该条件只决定移动端后台 EEW 通知是否触发，不改变 EEW 接收、合并、
/// 列表和地图显示逻辑。
enum MobileEewNotificationMode { allEew, localIntensity, selectedAgencies }

class BackgroundSettingsProvider with ChangeNotifier {
  BackgroundSettingsProvider({bool? rustLifecycle})
    : _lifecycle = (rustLifecycle ?? _useRustLifecycle)
          ? NativeNotificationPreferenceOwner.open(windowsOnly: false)
          : null;

  static bool get _useRustLifecycle =>
      NativeNotificationPreferenceOwner.androidHost ||
      const bool.fromEnvironment('RQ_RUST_BACKGROUND_LIFECYCLE_SETTINGS');

  /// Boot/watchdog consent reads only its original key before full restore.
  bool permitsHostedStart(SharedPreferences prefs) {
    final owner = _lifecycle;
    if (owner == null) return prefs.getBool(_enabledKey) == true;
    final result = owner.apply({
      'op': 'lifecycle:restore',
      'raw': {
        if (prefs.get(_enabledKey) case final Object value)
          _enabledKey: NativeNotificationSettingsWire.raw(value),
      },
    });
    if (result['readError'] == _enabledKey) {
      prefs.getBool(_enabledKey);
      throw StateError('Invalid background lifecycle preference type');
    }
    return (result['snapshot'] as Map)['enabled'] as bool;
  }

  final NativeNotificationPreferenceOwner? _lifecycle;
  bool _closed = false;

  @visibleForTesting
  bool get usesRustLifecycle => _lifecycle != null;

  static const String _prefix = 'background_';
  static const String _enabledKey = '${_prefix}enabled';
  static const String _autoStartOnBootKey = '${_prefix}auto_start_on_boot';
  static const String _hideFromRecentsKey = '${_prefix}hide_from_recents';
  static const String _reportEnabledKey = '${_prefix}report_enabled';
  static const String _eewEnabledKey = '${_prefix}eew_enabled';
  static const String _eewMinIntensityKey = '${_prefix}eew_min_intensity';
  static const String _eewNotificationModeKey =
      '${_prefix}eew_notification_mode';
  static const String _eewNotificationSourcesKey =
      '${_prefix}eew_notification_sources';

  /// 与统一 EEW 数据中的 source 字段对应，供后续通知设置 UI 使用。
  static const Map<String, String> eewAgencyLabels = {
    'jmaEew': '日本气象厅（JMA）',
    'cwaEew': '台湾中央气象署（CWA）',
    'ceaEew': '中国地震预警网（CEA）',
    'scEew': '四川省地震局',
    'fjEew': '福建省地震局',
    'cqEew': '重庆市地震局',
    'kmaEew': '韩国气象厅（KMA）',
    'sa': 'ShakeAlert（美国）',
    'sasmex': 'SASMEX（墨西哥）',
  };

  bool _enabled = false;
  bool _autoStartOnBoot = false;
  bool _hideFromRecents = false;
  bool _reportEnabled = true;
  bool _eewEnabled = true;
  double _eewMinIntensity = 0.0;
  MobileEewNotificationMode _eewNotificationMode =
      MobileEewNotificationMode.allEew;
  Set<String> _eewNotificationSources = <String>{};
  Set<BackgroundStationConnection> _pausedStations = BackgroundStationConnection
      .values
      .toSet();
  bool _automaticApis = true;
  Set<BackgroundApi> _manualApis = {};

  bool get enabled => _enabled;
  bool get autoStartOnBoot => _autoStartOnBoot;
  bool get hideFromRecents => _hideFromRecents;
  bool? _nativeExcludeFromRecents;

  // An older bundled core without the snapshot field leaves this one OS
  // operation unavailable; do not re-derive the Android policy in Dart.
  bool? get excludeFromRecents => _lifecycle == null
      ? _enabled && _hideFromRecents
      : _nativeExcludeFromRecents;
  bool get reportEnabled => _reportEnabled;
  bool get eewEnabled => _eewEnabled;
  double get eewMinIntensity => _eewMinIntensity;
  MobileEewNotificationMode get eewNotificationMode => _eewNotificationMode;
  Set<String> get eewNotificationSources =>
      Set.unmodifiable(_eewNotificationSources);
  bool get automaticApis => _automaticApis;
  bool keepsApiConnected(BackgroundApi api) => _manualApis.contains(api);

  bool keepsStationConnected(BackgroundStationConnection connection) =>
      !_pausedStations.contains(connection);

  /// 是否允许发送 EEW 系统通知
  bool get canNotifyEew => _enabled && _eewEnabled;

  /// 是否允许发送信息事件系统通知
  bool get canNotifyReport => _enabled && _reportEnabled;

  /// 加载持久化设置
  Future<void> load(SharedPreferences prefs) async {
    if (_lifecycle case final owner?) {
      if (_closed) return;
      final result = owner.apply({
        'op': 'lifecycle:restore',
        'raw': {
          for (final key in [
            _enabledKey,
            _autoStartOnBootKey,
            _hideFromRecentsKey,
          ])
            if (prefs.get(key) case final Object value)
              key: NativeNotificationSettingsWire.raw(value),
        },
      });
      _projectLifecycle(result);
      if (result['readError'] case final String key) {
        prefs.getBool(key);
        throw StateError('Invalid background lifecycle preference type');
      }
    } else {
      _enabled = prefs.getBool(_enabledKey) ?? false;
      _autoStartOnBoot = prefs.getBool(_autoStartOnBootKey) ?? false;
      _hideFromRecents = prefs.getBool(_hideFromRecentsKey) ?? false;
    }
    _reportEnabled = prefs.getBool(_reportEnabledKey) ?? true;
    _eewEnabled = prefs.getBool(_eewEnabledKey) ?? true;
    _eewMinIntensity = prefs.getDouble(_eewMinIntensityKey) ?? 0.0;
    final savedMode = prefs.getString(_eewNotificationModeKey);
    if (savedMode == null) {
      // Preserve the former threshold behavior for existing installations.
      _eewNotificationMode = _eewMinIntensity > 0.0
          ? MobileEewNotificationMode.localIntensity
          : MobileEewNotificationMode.allEew;
    } else {
      _eewNotificationMode = _modeFromString(savedMode);
    }
    _eewNotificationSources = {
      ...(prefs.getStringList(_eewNotificationSourcesKey) ?? const <String>[]),
    }..retainWhere(eewAgencyLabels.containsKey);
    _automaticApis =
        prefs.getBool(BackgroundApi.automaticPreferenceKey) ?? true;
    _manualApis = BackgroundApi.readManualSelection(
      prefs.getStringList(BackgroundApi.manualSelectionPreferenceKey),
    );
    _pausedStations = BackgroundStationConnection.paused(
      uiVisible: false,
      read: prefs.getBool,
    );
    notifyListeners();
  }

  Future<void> setStationConnected(
    BackgroundStationConnection connection,
    bool value,
  ) async {
    if (keepsStationConnected(connection) == value) return;
    if (value) {
      _pausedStations.remove(connection);
    } else {
      _pausedStations.add(connection);
    }
    await _saveBool(connection.preferenceKey, value);
    notifyListeners();
  }

  Future<void> setAutomaticApis(bool value) async {
    if (_automaticApis == value) return;
    _automaticApis = value;
    await _saveBool(BackgroundApi.automaticPreferenceKey, value);
    notifyListeners();
  }

  Future<void> setApiConnected(BackgroundApi api, bool value) async {
    if (keepsApiConnected(api) == value) return;
    if (value) {
      _manualApis.add(api);
    } else {
      _manualApis.remove(api);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(BackgroundApi.manualSelectionPreferenceKey, [
      for (final api in BackgroundApi.values)
        if (_manualApis.contains(api)) api.name,
    ]);
    notifyListeners();
  }

  Future<void> _saveBool(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  Future<void> _saveDouble(String key, double value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(key, value);
  }

  Future<void> setEnabled(bool value) async {
    if (_lifecycle != null) return _setLifecycle(_enabledKey, value);
    if (_enabled == value) return;
    _enabled = value;
    await _saveBool(_enabledKey, value);
    notifyListeners();
  }

  Future<void> setAutoStartOnBoot(bool value) async {
    if (_lifecycle != null) return _setLifecycle(_autoStartOnBootKey, value);
    if (_autoStartOnBoot == value) return;
    _autoStartOnBoot = value;
    await _saveBool(_autoStartOnBootKey, value);
    notifyListeners();
  }

  Future<void> setHideFromRecents(bool value) async {
    if (_lifecycle != null) return _setLifecycle(_hideFromRecentsKey, value);
    if (_hideFromRecents == value) return;
    _hideFromRecents = value;
    await _saveBool(_hideFromRecentsKey, value);
    notifyListeners();
  }

  void _projectLifecycle(Map<String, dynamic> result) {
    final view = result['snapshot'] as Map;
    _enabled = view['enabled'] as bool;
    _autoStartOnBoot = view['autoStartOnBoot'] as bool;
    _hideFromRecents = view['hideFromRecents'] as bool;
    _nativeExcludeFromRecents = view['excludeFromRecents'] as bool?;
    if (result['notify'] == true) notifyListeners();
  }

  Future<void> _setLifecycle(String key, bool value) async {
    if (_closed) return;
    final owner = _lifecycle!;
    final result = owner.apply({
      'op': 'lifecycle:begin',
      'key': key,
      'value': value,
    });
    _projectLifecycle(result);
    if (result['write'] case final Map write) {
      try {
        await _saveBool(write['key'] as String, write['value'] as bool);
      } catch (_) {
        if (!_closed) {
          owner.apply({
            'op': 'lifecycle:ack',
            'request': write['request'],
            'returned': false,
          });
        }
        rethrow;
      }
      if (!_closed) {
        _projectLifecycle(
          owner.apply({
            'op': 'lifecycle:ack',
            'request': write['request'],
            'returned': true,
          }),
        );
      }
    }
  }

  @override
  void dispose() {
    _closed = true;
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> setReportEnabled(bool value) async {
    if (_reportEnabled == value) return;
    _reportEnabled = value;
    await _saveBool(_reportEnabledKey, value);
    notifyListeners();
  }

  Future<void> setEewEnabled(bool value) async {
    if (_eewEnabled == value) return;
    _eewEnabled = value;
    await _saveBool(_eewEnabledKey, value);
    notifyListeners();
  }

  Future<void> setEewMinIntensity(double value) async {
    final normalized = _normalizeIntensity(value);
    final nextMode = normalized > 0.0
        ? MobileEewNotificationMode.localIntensity
        : MobileEewNotificationMode.allEew;
    if (_eewMinIntensity == normalized && _eewNotificationMode == nextMode) {
      return;
    }
    _eewMinIntensity = normalized;
    await _saveDouble(_eewMinIntensityKey, normalized);
    if (_eewNotificationMode != nextMode) {
      _eewNotificationMode = nextMode;
      await _saveString(_eewNotificationModeKey, nextMode.name);
    }
    notifyListeners();
  }

  Future<void> setEewNotificationMode(MobileEewNotificationMode mode) async {
    if (_eewNotificationMode == mode) return;
    _eewNotificationMode = mode;
    await _saveString(_eewNotificationModeKey, mode.name);
    notifyListeners();
  }

  Future<void> setEewNotificationSources(Set<String> sources) async {
    final normalized = {...sources.where(eewAgencyLabels.containsKey)};
    if (_sameStringSet(_eewNotificationSources, normalized)) return;
    _eewNotificationSources = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _eewNotificationSourcesKey,
      [...normalized]..sort(),
    );
    notifyListeners();
  }

  /// 判断给定本地烈度是否满足 EEW 后台通知阈值
  bool matchesEewThreshold(double localIntensity) {
    if (!_enabled || !_eewEnabled) return false;
    return _matchesLocalIntensity(localIntensity);
  }

  /// 判断某个统一 EEW 是否满足移动端浮窗/后台通知条件。
  bool matchesEewNotificationPolicy({
    required String source,
    required double localIntensity,
  }) {
    if (!_enabled || !_eewEnabled) return false;
    return switch (_eewNotificationMode) {
      MobileEewNotificationMode.allEew => true,
      MobileEewNotificationMode.localIntensity => _matchesLocalIntensity(
        localIntensity,
      ),
      MobileEewNotificationMode.selectedAgencies =>
        _eewNotificationSources.contains(source),
    };
  }

  static double _normalizeIntensity(double value) {
    if (value < 0.5) return 0.0;
    if (value < 1.5) return 1.0;
    if (value < 2.5) return 2.0;
    if (value < 3.5) return 3.0;
    if (value < 4.5) return 4.0;
    if (value < 5.5) return 5.0;
    if (value < 6.5) return 6.0;
    return 7.0;
  }

  static String intensityLabel(double value) {
    if (value <= 0.0) return '全量通知';
    return '预估烈度 ≥ ${value.toStringAsFixed(0)}';
  }

  Future<void> _saveString(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }

  bool _matchesLocalIntensity(double localIntensity) {
    if (_eewMinIntensity <= 0.0) return true;
    return localIntensity >= _eewMinIntensity;
  }

  static MobileEewNotificationMode _modeFromString(String value) {
    for (final mode in MobileEewNotificationMode.values) {
      if (mode.name == value) return mode;
    }
    return MobileEewNotificationMode.allEew;
  }

  static bool _sameStringSet(Set<String> a, Set<String> b) {
    if (a.length != b.length) return false;
    return a.containsAll(b);
  }
}
