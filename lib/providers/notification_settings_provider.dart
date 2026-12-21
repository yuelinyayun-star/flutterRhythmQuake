import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/notification_event_settings.dart';
import '../models/native_notification_settings_wire.dart';
import '../services/native_notification_preference_owner.dart';

/// 通知设置 Provider
///
/// 参考 KA 的通知设置结构，提供 EEW / EEW警报 / 地震信息 三类开关。
class NotificationSettingsProvider extends ChangeNotifier {
  NotificationSettingsProvider({
    bool rustWindows = const bool.fromEnvironment(
      'RQ_WINDOWS_RUST_NOTIFICATION_SETTINGS',
    ),
  }) : _windows = rustWindows ? NativeNotificationPreferenceOwner.open() : null,
       windowsRustError = null;

  NotificationSettingsProvider._application(
    this._windows,
    this.windowsRustError,
  );

  factory NotificationSettingsProvider.forApplication() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) {
      return NotificationSettingsProvider._application(null, null);
    }
    try {
      final owner = NativeNotificationPreferenceOwner.open();
      if (owner == null) {
        throw StateError('Windows Rust preference ABI unavailable');
      }
      return NotificationSettingsProvider._application(owner, null);
    } catch (error) {
      debugPrint('Windows Rust notification settings unavailable: $error');
      return NotificationSettingsProvider._application(null, error);
    }
  }

  static const String _prefix = 'notif_settings_';
  static const _nativeGroups = ['onEew', 'onEewWarn', 'onReport'];
  static const _nativeFields = ['notification', 'sound', 'focus'];
  final NativeNotificationPreferenceOwner? _windows;
  final Object? windowsRustError;
  bool _disposed = false;
  @visibleForTesting
  bool get usesRustWindowsSettings => _windows != null;

  final NotificationEventSettings onEew = NotificationEventSettings(
    sound: true,
  );
  final NotificationEventSettings onEewWarn = NotificationEventSettings(
    sound: true,
  );
  final NotificationEventSettings onReport = NotificationEventSettings(
    sound: true,
  );

  bool _gameMode = false;
  bool get gameMode => _gameMode;

  Future<void> load(SharedPreferences prefs) async {
    if (windowsRustError != null) return;
    if (_windows case final owner?) {
      if (_disposed) return;
      final keys = [
        for (final group in _nativeGroups)
          for (final field in _nativeFields) '$_prefix' + group + '_' + field,
        '$_prefix' + 'gameMode',
      ];
      final result = owner.apply({
        'op': 'restore',
        'raw': {
          for (final key in keys)
            if (prefs.get(key) case final Object value)
              key: NativeNotificationSettingsWire.raw(value),
        },
      });
      _projectWindows(result);
      if (result['readError'] case final String key) {
        // Re-emit the legacy exception for precisely the field Rust rejected.
        prefs.getBool(key);
        throw StateError('Invalid Windows notification settings type');
      }
      return;
    }
    _loadGroup(prefs, 'onEew', onEew);
    _loadGroup(prefs, 'onEewWarn', onEewWarn);
    _loadGroup(prefs, 'onReport', onReport);
    _gameMode = prefs.getBool('${_prefix}gameMode') ?? false;
    notifyListeners();
  }

  void _loadGroup(
    SharedPreferences prefs,
    String key,
    NotificationEventSettings target,
  ) {
    target.notification = prefs.getBool('$_prefix${key}_notification') ?? false;
    target.sound = prefs.getBool('$_prefix${key}_sound') ?? true;
    target.focus = prefs.getBool('$_prefix${key}_focus') ?? false;
  }

  Future<void> _saveGroup(
    SharedPreferences prefs,
    String key,
    NotificationEventSettings target,
  ) async {
    await prefs.setBool('$_prefix${key}_notification', target.notification);
    await prefs.setBool('$_prefix${key}_sound', target.sound);
    await prefs.setBool('$_prefix${key}_focus', target.focus);
  }

  Future<void> setEew({bool? notification, bool? sound, bool? focus}) async {
    if (windowsRustError != null) return;
    if (_windows != null) {
      return _applyWindows('onEew', {
        'notification': notification,
        'sound': sound,
        'focus': focus,
      });
    }
    _apply(onEew, notification: notification, sound: sound, focus: focus);
    await _persistGroup('onEew', onEew);
  }

  Future<void> setEewWarn({
    bool? notification,
    bool? sound,
    bool? focus,
  }) async {
    if (windowsRustError != null) return;
    if (_windows != null) {
      return _applyWindows('onEewWarn', {
        'notification': notification,
        'sound': sound,
        'focus': focus,
      });
    }
    _apply(onEewWarn, notification: notification, sound: sound, focus: focus);
    await _persistGroup('onEewWarn', onEewWarn);
  }

  Future<void> setOnReport({
    bool? notification,
    bool? sound,
    bool? focus,
  }) async {
    if (windowsRustError != null) return;
    if (_windows != null) {
      return _applyWindows('onReport', {
        'notification': notification,
        'sound': sound,
        'focus': focus,
      });
    }
    _apply(onReport, notification: notification, sound: sound, focus: focus);
    await _persistGroup('onReport', onReport);
  }

  Future<void> setGameMode(bool value) async {
    if (windowsRustError != null) return;
    if (_windows != null) return _applyWindows(null, {'gameMode': value});
    if (_gameMode == value) return;
    _gameMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('${_prefix}gameMode', value);
    notifyListeners();
  }

  void _apply(
    NotificationEventSettings target, {
    bool? notification,
    bool? sound,
    bool? focus,
  }) {
    if (notification != null) target.notification = notification;
    if (sound != null) target.sound = sound;
    if (focus != null) target.focus = focus;
    notifyListeners();
  }

  Future<void> _persistGroup(
    String key,
    NotificationEventSettings target,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await _saveGroup(prefs, key, target);
  }

  void _projectWindows(Map<String, dynamic> result) {
    final view = result['snapshot'] as Map;
    final groups = view['groups'] as List;
    for (final (index, group) in [onEew, onEewWarn, onReport].indexed) {
      final values = groups[index] as List;
      group.notification = values[0] as bool;
      group.sound = values[1] as bool;
      group.focus = values[2] as bool;
    }
    _gameMode = view['gameMode'] as bool;
    if (result['notify'] == true) notifyListeners();
  }

  Future<void> _applyWindows(String? group, Map<String, dynamic> values) async {
    if (_disposed) return;
    final owner = _windows!;
    final start = owner.apply({
      'op': 'begin',
      'group': group,
      'change': values,
    });
    _projectWindows(start);
    final request = start['request'] as int?;
    if (request == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      while (!_disposed) {
        final result = owner.apply({'op': 'next', 'request': request});
        _projectWindows(result);
        if (result['write'] case final Map write) {
          await prefs.setBool(write['key'] as String, write['value'] as bool);
        } else {
          return;
        }
      }
    } catch (_) {
      if (!_disposed) owner.apply({'op': 'abort', 'request': request});
      rethrow;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _windows?.dispose();
    super.dispose();
  }

  /// KA 兼容语义：游戏模式下不发送通知和弹窗
  bool get canNotify => !_gameMode;
}
