import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;

import '../core/platform_info.dart';
import '../models/native_wave_frame.dart';
import '../models/quake_message.dart';
import '../models/unified_quake_data.dart';
import 'native_unified_event_owner.dart';
import 'ntp_service.dart';

/// Windows ordinary wave transport. This is not a second
/// scheduler: a single event owner sends whole immutable render snapshots.
final class NativeWaveDisplay
    extends ValueNotifier<Map<UnifiedQuakeData, NativeWaveFrame>> {
  NativeWaveDisplay([@visibleForTesting this._wallClockForTest])
    : super(const {});

  final DateTime Function()? _wallClockForTest;
  NativeUnifiedEventOwner? _owner;
  AppLifecycleListener? _lifecycle;
  bool _listeningClock = false;

  Map<String, Object?> _ordinaryClock() {
    final ntp = NtpService();
    return {
      'offsetMs': ntp.deviceOffset,
      'sampleUs': ntp.lastSyncedAt?.microsecondsSinceEpoch,
      if (_wallClockForTest case final now?)
        'wallUs': now().microsecondsSinceEpoch,
    };
  }

  void refreshClock() {
    final owner = _owner;
    if (_closed || owner == null || !_listeningClock) return;
    owner.send({'op': 'refreshWaveClock', 'ordinaryClock': _ordinaryClock()});
  }

  static bool get enabled =>
      const bool.fromEnvironment(
        'RQ_WINDOWS_NATIVE_WAVE_STATE',
        defaultValue: true,
      ) &&
      NativeUnifiedEventOwner.supported &&
      !kIsWeb &&
      Platform.isWindows;

  static bool get sasmexEnabled =>
      enabled &&
      const bool.fromEnvironment('RQ_WINDOWS_NATIVE_WAVE_STATE') &&
      const bool.fromEnvironment('RQ_WINDOWS_NATIVE_SASMEX_WAVE');

  static bool get sasmexStateEnabled =>
      enabled &&
      const bool.fromEnvironment('RQ_WINDOWS_NATIVE_WAVE_STATE') &&
      const bool.fromEnvironment('RQ_WINDOWS_NATIVE_SASMEX_STATE');

  final _stateMask = ValueNotifier<Map<UnifiedQuakeData, NativeSasmexMask>>(
    const {},
  );
  ValueListenable<Map<UnifiedQuakeData, NativeSasmexMask>>? get sasmexState =>
      sasmexStateEnabled ? _stateMask : null;

  int _generation = 0;
  bool _closed = false;
  String? _unavailableReason;
  String? get unavailableReason => _unavailableReason;

  void subscribe(NativeUnifiedEventOwner owner, {double? lat, double? lng}) {
    if (_closed || _unavailableReason != null) return;
    if (_owner == null &&
        owner.queryRaw({'op': 'ordinaryWaveClockCapability'}) != true) {
      _unavailableReason =
          'Station core is missing the ordinary wave clock capability';
      debugPrint('Rust ordinary EEW waves disabled: $_unavailableReason');
      return;
    }
    _generation++;
    _owner = owner;
    if (!_listeningClock && (owner.usesWorker || _wallClockForTest != null)) {
      _listeningClock = true;
      NtpService().clockRevision.addListener(refreshClock);
      if (owner.usesWorker) {
        _lifecycle = AppLifecycleListener(onResume: refreshClock);
      }
    }
    owner.send({
      'op': 'watchWaves',
      'enabled': true,
      if (_listeningClock) 'ordinaryClock': _ordinaryClock(),
      if (sasmexEnabled) 'includeSasmex': true,
      if (sasmexStateEnabled) 'includeSasmexState': true,
      if (lat != null && lng != null) 'receiver': {'lat': lat, 'lng': lng},
    });
  }

  void receive(NativeWaveSnapshot snapshot, Map<int, UnifiedQuakeData> pool) {
    if (_closed || snapshot.generation != _generation) return;
    if (snapshot.error != null) {
      FlutterError.reportError(
        FlutterErrorDetails(exception: StateError(snapshot.error!)),
      );
    }
    // Event IDs are not unique across sources and replays. Use the exact
    // native view handles that the ordinary unified batch has already bound.
    final rows = Map<UnifiedQuakeData, NativeWaveFrame>.identity();
    for (final frame in snapshot.frames) {
      final view = pool[frame.token];
      if (view == null) throw StateError('Missing wave view ${frame.token}');
      rows[view] = frame;
    }
    if (sasmexStateEnabled) {
      final mask = Map<UnifiedQuakeData, NativeSasmexMask>.identity();
      for (final entry in snapshot.sasmexMask.entries) {
        final view = pool[entry.key];
        if (view != null) mask[view] = entry.value;
      }
      if (!mapEquals(mask, _stateMask.value)) _stateMask.value = mask;
    }
    value = rows;
  }

  Map<QuakeMessage, double> cameraRadii(
    List<UnifiedQuakeData> events,
    List<QuakeMessage> mapped,
  ) {
    final radii = Map<QuakeMessage, double>.identity();
    for (var i = 0; i < events.length && i < mapped.length; i++) {
      final frame = value[events[i]];
      if (frame != null) radii[mapped[i]] = frame.cameraRadiusKm;
    }
    return radii;
  }

  @override
  void dispose() {
    _closed = true;
    if (_listeningClock) {
      NtpService().clockRevision.removeListener(refreshClock);
    }
    _lifecycle?.dispose();
    _owner = null;
    _stateMask.dispose();
    super.dispose();
  }
}
