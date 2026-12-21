import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/utils/eew_event_identity.dart';
import '../../models/unified_quake_data.dart';
import '../../providers/background_settings_provider.dart';
import '../../providers/quake_provider.dart';
import '../../services/location_service.dart';
import '../../services/kma_eew_local_intensity.dart';
import '../../services/native_eew_shindo.dart';
import '../../services/native_mobile_eew_popup.dart';
import 'mobile_eew_card_presentation.dart';

class MobileEewCardSettings extends ChangeNotifier {
  MobileEewCardSettings(this._prefs)
    : _enabled = _prefs.getBool(_enabledKey) ?? false;

  static const _enabledKey = 'external_mobile_eew_card';
  static const channel = MethodChannel('flutterrhythmquake/mobile_eew_card');
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  final SharedPreferences _prefs;
  bool _enabled;
  bool get enabled => _enabled;

  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    notifyListeners();
    await _prefs.setBool(_enabledKey, value);
    if (value) await channel.invokeMethod<void>('requestPermission');
  }
}

class MobileEewCardHost extends StatefulWidget {
  const MobileEewCardHost({super.key, required this.child});

  final Widget child;

  @override
  State<MobileEewCardHost> createState() => _MobileEewCardHostState();
}

class _MobileEewCardHostState extends State<MobileEewCardHost> {
  late final _visibility = AppLifecycleListener(onHide: _markBackgroundEntry);
  late final MobileEewCardSettings _cardSettings;
  QuakeProvider? _provider;
  BackgroundSettingsProvider? _settings;
  Map<(String, String), UnifiedQuakeData> _events = {};
  final _shown = <(String, String)>{};
  final _popupEvents = <(String, String)>{};
  int _otherCount = 0;
  int? _lastRevision;
  (String, String)? _selected;
  int _popupId = 0;
  Timer? _timer;
  Expando<({double? value})> _local = Expando();
  Expando<MobileEewLocalDisplay> _localDisplay = Expando();
  final _localRegions = <String, String?>{};
  UnifiedQuakeData? _presentedEvent;
  MobileEewCardPresentation? _presentation;
  Map<String, Object?>? _sent;

  @override
  void initState() {
    super.initState();
    _cardSettings = context.read<MobileEewCardSettings>()..addListener(_attach);
    MobileEewCardSettings.channel.setMethodCallHandler(_handleWindowAction);
    _visibility;
    _attach();
  }

  void _attach() {
    if (!_cardSettings.enabled) {
      _detach();
      return;
    }
    if (_provider != null) return;
    _provider = context.read<QuakeProvider>()..addListener(_onEventChange);
    _settings = context.read<BackgroundSettingsProvider>()
      ..addListener(_refreshShownEvent);
    LocationService().positionListenable.addListener(_locationChanged);
    _syncEvents(allowNewPopup: false);
  }

  void _locationChanged() {
    _clearLocationCache();
    _refreshShownEvent();
  }

  double? _localIntensity(UnifiedQuakeData event) {
    final cached = _local[event];
    if (cached != null) return cached.value;
    final value = mobileEewLocalIntensity(event);
    _local[event] = (value: value);
    return value;
  }

  MobileEewLocalDisplay _localDisplayForEvent(UnifiedQuakeData event) {
    final cached = _localDisplay[event];
    if (cached != null) return cached;
    final position = LocationService().currentPosition;
    final region = position == null
        ? null
        : _localRegions.putIfAbsent(
            event.source,
            () => NativeEewShindo.region(
              event.source,
              position.latitude,
              position.longitude,
            ),
          );
    final display = mobileEewLocalDisplay(
      event,
      region: region,
      latitude: position?.latitude,
      longitude: position?.longitude,
      intensity: region == null ? _localIntensity(event) : null,
    );
    _localDisplay[event] = display;
    return display;
  }

  void _clearLocationCache() {
    _local = Expando();
    _localDisplay = Expando();
    _localRegions.clear();
  }

  bool _matchesPolicy(UnifiedQuakeData event) {
    final settings = _settings!;
    final local =
        settings.eewNotificationMode == MobileEewNotificationMode.localIntensity
        ? _localIntensity(event)
        : null;
    return settings.matchesEewNotificationPolicy(
      source: event.source,
      localIntensity: local ?? double.negativeInfinity,
    );
  }

  void _onEventChange() {
    if (_lastRevision == _provider!.unifiedMapRevision) return;
    final state = WidgetsBinding.instance.lifecycleState;
    _syncEvents(
      allowNewPopup:
          state == AppLifecycleState.hidden ||
          state == AppLifecycleState.paused,
    );
  }

  void _markBackgroundEntry() {
    final provider = _provider;
    if (provider == null) return;
    // An EEW already accepted in the foreground may still be waiting for the
    // next coalesced UI notification. Record it without triggering a popup.
    if (_lastRevision != provider.unifiedMapRevision) {
      _syncEvents(allowNewPopup: false);
    } else {
      _shown.addAll(_events.keys);
    }
  }

  void _syncEvents({required bool allowNewPopup}) {
    _lastRevision = _provider!.unifiedMapRevision;
    final next = <(String, String), UnifiedQuakeData>{};
    for (final event in _provider!.unifiedEvents) {
      if (!event.isEew ||
          event.isCanceled ||
          event.isHistory ||
          event.isSnapshot) {
        continue;
      }
      // Keep transport duplicates within the same reporting agency on one card.
      next.putIfAbsent((event.source, canonicalEewEventId(event)), () => event);
    }
    _shown.retainAll(next.keys);
    _popupEvents.retainAll(next.keys);
    final previous = _events;
    _events = next;
    final current = next[_selected];
    if (_selected != null && (current == null || !_matchesPolicy(current))) {
      _closePopup();
    }
    // Any EEW already present while the app is visible has been seen in the
    // app UI and must not pop up later when background updates arrive.
    if (!allowNewPopup) {
      _shown.addAll(next.keys);
    }
    final incoming = allowNewPopup
        ? next.entries
              .where(
                (entry) =>
                    !_shown.contains(entry.key) &&
                    !identical(previous[entry.key], entry.value) &&
                    _matchesPolicy(entry.value),
              )
              .toList()
        : const <MapEntry<(String, String), UnifiedQuakeData>>[];
    if (incoming.isNotEmpty) {
      _popupEvents.addAll(incoming.map((entry) => entry.key));
      final selected = _choosePopup(incoming, next[_selected]);
      if (selected != null) {
        _shown.add(selected);
        _selected = selected;
        _popupId++;
        _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => _render());
      }
    }
    _refreshShownEvent();
  }

  (String, String)? _choosePopup(
    List<MapEntry<(String, String), UnifiedQuakeData>> incoming,
    UnifiedQuakeData? current,
  ) {
    if (incoming.length == 1 && current == null) return incoming.single.key;
    final index = NativeMobileEewPopup.select([
      for (final entry in incoming) ..._priorityRow(entry.value),
      if (current != null) ..._priorityRow(current),
    ], hasCurrent: current != null);
    return index < 0 ? null : incoming[index].key;
  }

  List<int> _priorityRow(UnifiedQuakeData event) {
    final intensity = _localIntensity(event);
    return [
      event.source == 'globalQuakeEew' ? 0 : 1,
      event.isWarn ? 1 : 0,
      intensity?.round() ?? -1,
      intensity == null ? -1 : _sCountdown(event) ?? -1,
      event.arrivedAt?.microsecondsSinceEpoch ?? -1,
    ];
  }

  int? _sCountdown(UnifiedQuakeData event) =>
      event.depth >= 0 && !event.isAssumption
      ? _provider!.unifiedSCountdown(event)
      : null;

  void _refreshShownEvent() {
    final event = _events[_selected];
    if (event != null && _matchesPolicy(event)) {
      _otherCount = _popupEvents.where((key) {
        final other = _events[key];
        return key != _selected && other != null && _matchesPolicy(other);
      }).length;
      _render();
    } else if (_selected != null) {
      _closePopup();
    }
  }

  Future<void> _handleWindowAction(MethodCall call) async {
    if (call.method == 'dismissEewCard' &&
        call.arguments == _popupId &&
        _selected != null) {
      _closePopup();
    }
  }

  void _closePopup() {
    _shown.addAll(_popupEvents);
    _popupEvents.clear();
    _otherCount = 0;
    _selected = null;
    _timer?.cancel();
    _timer = null;
    _render();
  }

  void _render() {
    final event = _events[_selected];
    if (!identical(_presentedEvent, event)) {
      _presentedEvent = event;
      _presentation = event == null ? null : MobileEewCardPresentation(event);
    }
    final next = event == null
        ? null
        : {
            'popupId': _popupId,
            'otherCount': _otherCount,
            ..._presentation!.frame(
              local: _localDisplayForEvent(event),
              sCountdown: _sCountdown(event),
            ),
          };
    if (mapEquals(_sent, next)) return;
    _sent = next;
    unawaited(_send(next));
  }

  Future<void> _send(Map<String, Object?>? frame) async {
    try {
      await MobileEewCardSettings.channel.invokeMethod<void>(
        frame == null ? 'closeEewCard' : 'presentEewCard',
        frame,
      );
    } on PlatformException catch (error) {
      debugPrint('[MobileEewCard] ${error.message ?? error.code}');
    }
  }

  void _detach() {
    if (_provider == null) return;
    _provider!.removeListener(_onEventChange);
    _settings!.removeListener(_refreshShownEvent);
    LocationService().positionListenable.removeListener(_locationChanged);
    _provider = null;
    _settings = null;
    _events = {};
    _lastRevision = null;
    _clearLocationCache();
    _closePopup();
  }

  @override
  void dispose() {
    _cardSettings.removeListener(_attach);
    MobileEewCardSettings.channel.setMethodCallHandler(null);
    _visibility.dispose();
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

double? mobileEewLocalIntensity(UnifiedQuakeData event) {
  final position = LocationService().currentPosition;
  if (event.source == 'kmaEew') {
    return kmaEewLocalIntensityAt(
      event,
      position?.latitude,
      position?.longitude,
    );
  }
  final lat = event.lat;
  final lng = event.lng;
  if (position == null || lat == null || lng == null || event.isAssumption) {
    return null;
  }
  final intensity = NativeMobileEewPopup.localIntensity(
    event.magnitude,
    position.latitude,
    position.longitude,
    lat,
    lng,
  );
  return intensity.isFinite ? intensity : null;
}
