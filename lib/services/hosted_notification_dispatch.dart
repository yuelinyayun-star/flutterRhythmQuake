import 'dart:async';

import '../models/native_notification_settings_wire.dart';
import '../models/unified_quake_data.dart';
import 'hosted_notification_schedule.dart';
import 'native_unified_event_owner.dart';

typedef HostedBackendSnapshot = ({
  bool ready,
  bool initialized,
  bool supported,
  Map<String, Object>? raw,
});
typedef HostedRawPosition = ({double latitude, double longitude});

/// Mutually exclusive routes for the Android service's already-accepted
/// notifications. Rust owns decisions, timing, preference interpretation and
/// notification local-intensity selection/calculation; the host passes raw
/// position and event data and keeps UI/system notification I/O.
final class HostedNotificationDispatch {
  /// Android hosted notifications have no build-time opt-in: the Rust actor
  /// owns decisions and timing, while the host keeps UI and system I/O.
  static bool usesRustFor({required bool isWeb, required bool isAndroid}) =>
      !isWeb && isAndroid;

  static const rawKeys = [
    'background_enabled',
    'background_eew_enabled',
    'background_report_enabled',
    'background_eew_min_intensity',
    'background_eew_notification_mode',
    'background_eew_notification_sources',
  ];

  static Map<String, Object> readRaw(Object? Function(String) get) => {
    for (final name in rawKeys)
      if (get(name) case final Object value)
        name: NativeNotificationSettingsWire.raw(value),
  };

  final HostedNotificationSchedule? _legacy;
  final Future<HostedBackendSnapshot> Function()? _prepare;
  final HostedRawPosition? Function()? _position;
  final Future<void> Function(String, UnifiedQuakeData)? _post;
  final void Function(Object, StackTrace)? _onFault;
  final String? unavailableReason;
  NativeUnifiedEventOwner? _native;
  Completer<void>? _activation;
  bool _visible;
  bool _closed;

  HostedNotificationDispatch.dart(
    Future<void> Function(UnifiedQuakeData) notify, [
    this._visible = false,
  ]) : _legacy = HostedNotificationSchedule(notify),
       _prepare = null,
       _position = null,
       _post = null,
       _onFault = null,
       unavailableReason = null,
       _closed = false;

  HostedNotificationDispatch._rust(
    this._prepare,
    this._position,
    this._post,
    this._onFault,
    this._visible,
  ) : _legacy = null,
      unavailableReason = null,
      _closed = false;

  /// Startup failed: keep the notification feature inert without stopping the
  /// rest of the background service or constructing the Dart route.
  HostedNotificationDispatch.unavailable(Object error)
    : _legacy = null,
      _prepare = null,
      _position = null,
      _post = null,
      _onFault = null,
      unavailableReason = error.toString(),
      _visible = false,
      _closed = true;

  static Future<HostedNotificationDispatch> startRust({
    required Map<String, Object> initialRaw,
    required Future<HostedBackendSnapshot> Function() prepare,
    required HostedRawPosition? Function() position,
    required Future<void> Function(String, UnifiedQuakeData) post,
    required void Function(Object, StackTrace) onFault,
    required bool visible,
    bool manualClock = false,
  }) async {
    if (!NativeUnifiedEventOwner.supported) {
      throw UnsupportedError(
        'Android hosted Rust notification bridge unavailable',
      );
    }
    final route = HostedNotificationDispatch._rust(
      prepare,
      position,
      post,
      onFault,
      visible,
    );
    final zone = Zone.current;
    final started = Completer<void>();
    route._activation = started;
    try {
      final owner = NativeUnifiedEventOwner(
        manualClock: manualClock,
        onBatch: (batch, pool) => zone.run(() => route._receive(batch, pool)),
      );
      route._native = owner;
      owner.send({'op': 'ready'});
      owner.send({
        'op': 'watchHostedNotificationSession',
        'isolated': true,
        'enabled': true,
        'visible': visible,
        'raw': initialRaw,
      });
      // Bootstrap acknowledgement, not a notification scheduling timer.
      await started.future.timeout(const Duration(seconds: 5));
      return route;
    } catch (_) {
      route.dispose();
      rethrow;
    }
  }

  void visibility(bool visible) {
    if (_closed || _visible == visible) return;
    _visible = visible;
    if (_native case final owner?) {
      try {
        owner.send({'op': 'hostedNoticeVisibility', 'visible': visible});
      } catch (error, stack) {
        _onFault!(error, stack);
      }
    }
  }

  void accepted(UnifiedQuakeData event, bool isUpdate) {
    if (_closed) return;
    if (_native case final owner?) {
      try {
        owner.send({
          'op': 'hostedNoticeAccepted',
          'event': owner.describe(event),
          'isUpdate': isUpdate,
        });
      } catch (error, stack) {
        _onFault!(error, stack);
      }
    } else {
      _legacy?.sendUnifiedEvent(event, isUpdate);
    }
  }

  void _receive(Map<String, dynamic> batch, Map<int, UnifiedQuakeData> pool) {
    if (_closed) return;
    if (_activation case final activated?) {
      if (batch['notificationSettings'] case final Map result) {
        _activation = null;
        final restore = result['restore'] as Map?;
        if (restore?['hosted'] == 'loaded' && restore?['editor'] == 'loaded') {
          activated.complete();
        } else {
          activated.completeError(
            StateError('Android hosted notice startup preferences rejected'),
          );
        }
      }
    }
    for (final row in batch['hostedNotices'] as List? ?? const []) {
      final event = pool[row['viewToken']];
      if (event == null) {
        _onFault!(
          StateError('Hosted notification view expired'),
          StackTrace.current,
        );
        continue;
      }
      if (row['phase'] == 'prepare' && row['request'] is int) {
        unawaited(_request(row['request'] as int, event));
      } else if (row['phase'] == 'post') {
        final kind = row['kind'];
        if (kind == 'eew' || kind == 'information') {
          unawaited(_deliver(kind as String, event));
        } else {
          _onFault!(
            StateError('Unknown hosted notification kind'),
            StackTrace.current,
          );
        }
      }
    }
  }

  Future<void> _request(int id, UnifiedQuakeData event) async {
    var snapshot = (
      ready: false,
      initialized: false,
      supported: false,
      raw: null as Map<String, Object>?,
    );
    var rawPosition = null as HostedRawPosition?;
    try {
      snapshot = await _prepare!();
      if (snapshot.ready && event.isEew) {
        rawPosition = _position!();
      }
    } catch (error, stack) {
      snapshot = (
        ready: false,
        initialized: false,
        supported: false,
        raw: null,
      );
      _onFault!(error, stack);
    }
    if (_closed) return;
    try {
      _native!.send({
        'op': 'hostedNoticeReady',
        'request': id,
        'ready': snapshot.ready,
        'visible': _visible,
        'backend': {
          'initialized': snapshot.initialized,
          'supported': snapshot.supported,
        },
        'rawSettings': ?snapshot.raw,
        'position': rawPosition == null
            ? null
            : {
                'latitude': NativeNotificationSettingsWire.rawDouble(
                  rawPosition.latitude,
                ),
                'longitude': NativeNotificationSettingsWire.rawDouble(
                  rawPosition.longitude,
                ),
              },
      });
    } catch (error, stack) {
      _onFault!(error, stack);
    }
  }

  Future<void> _deliver(String kind, UnifiedQuakeData event) async {
    // Do not emit a stale OS post if the host became visible after handing
    // over its readiness acknowledgement. Device delivery checks remain here.
    if (_closed || _visible) return;
    try {
      await _post!(kind, event);
    } catch (error, stack) {
      _onFault!(error, stack);
    }
  }

  void dispose() {
    if (_legacy case final legacy?) {
      // Match the default service's pre-existing timer cancellation; only
      // the opt-in owner has a native session to close.
      legacy.cancelPending();
      return;
    }
    if (_closed) return;
    _closed = true;
    _native?.dispose();
    _native = null;
    _activation = null;
  }
}
