import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'seismic_view_controller.dart';

/// Persisted per-trigger switches of the seismic view switcher (rule 15).
/// Read by SeismicFeed, written by the settings page (phone only).
class SeismicViewSettingsStore {
  SeismicViewSettingsStore._();

  static const _prefix = 'seismic_view_switch_';
  static final notifier = ValueNotifier<SeismicViewSettings>(
    const SeismicViewSettings(),
  );
  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    bool read(String key) => prefs.getBool('$_prefix$key') ?? true;
    notifier.value = notifier.value.copyWith(
      switchOnEewAnnounce: read('eew'),
      switchOnShakeDetect: read('shake'),
      switchOnInformationUpdate: read('information'),
      switchOnTsunamiUpdate: read('tsunami'),
    );
  }

  static Future<void> update({
    bool? eew,
    bool? shake,
    bool? information,
    bool? tsunami,
  }) async {
    notifier.value = notifier.value.copyWith(
      switchOnEewAnnounce: eew,
      switchOnShakeDetect: shake,
      switchOnInformationUpdate: information,
      switchOnTsunamiUpdate: tsunami,
    );
    final prefs = await SharedPreferences.getInstance();
    final v = notifier.value;
    await prefs.setBool('${_prefix}eew', v.switchOnEewAnnounce);
    await prefs.setBool('${_prefix}shake', v.switchOnShakeDetect);
    await prefs.setBool('${_prefix}information', v.switchOnInformationUpdate);
    await prefs.setBool('${_prefix}tsunami', v.switchOnTsunamiUpdate);
  }
}
