import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'information_trigger.dart';
import 'seismic_view_controller.dart';

/// Persisted settings of the seismic view switcher: per-trigger switches
/// (rule 15), information trigger conditions (plan 5-2 / 5-3) and the times
/// of plan 6-3. Read by SeismicFeed, written by the settings page (phone).
class SeismicViewSettingsStore {
  SeismicViewSettingsStore._();

  static const _prefix = 'seismic_view_switch_';
  static const _info = 'seismic_view_information_';
  static const _time = 'seismic_view_time_';
  static final notifier = ValueNotifier<SeismicViewSettings>(
    const SeismicViewSettings(),
  );
  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    bool read(String key) => prefs.getBool('$_prefix$key') ?? true;
    Duration? seconds(String key) {
      final v = prefs.getInt('$_time$key');
      return v == null ? null : Duration(seconds: v);
    }

    final thresholds = <String, String>{};
    for (final entry in prefs.getStringList('${_info}min') ?? const []) {
      final i = entry.indexOf('=');
      if (i > 0) thresholds[entry.substring(0, i)] = entry.substring(i + 1);
    }
    notifier.value = notifier.value.copyWith(
      switchOnEewAnnounce: read('eew'),
      switchOnShakeDetect: read('shake'),
      switchOnInformationUpdate: read('information'),
      switchOnTsunamiUpdate: read('tsunami'),
      information: InformationTriggerSettings(
        disabledKinds: {
          for (final name in prefs.getStringList('${_info}off_kinds') ?? [])
            for (final k in InformationTriggerKind.values)
              if (k.name == name) k,
        },
        disabledSources: {
          ...prefs.getStringList('${_info}off_sources') ?? const [],
        },
        minIntensity: thresholds,
        onlyOnIntensityChange: prefs.getBool('${_info}only_change') ?? false,
        onlyOnIntensityRise: prefs.getBool('${_info}only_rise') ?? false,
      ),
      manualHold: seconds('hold'),
      returnToPrimary: seconds('primary'),
      tsunamiEntryAfterClear: seconds('tsunami_entry'),
    );
  }

  static Future<void> update({
    bool? eew,
    bool? shake,
    bool? information,
    bool? tsunami,
    InformationTriggerSettings? trigger,
    Duration? manualHold,
    Duration? returnToPrimary,
    Duration? tsunamiEntryAfterClear,
  }) async {
    notifier.value = notifier.value.copyWith(
      switchOnEewAnnounce: eew,
      switchOnShakeDetect: shake,
      switchOnInformationUpdate: information,
      switchOnTsunamiUpdate: tsunami,
      information: trigger,
      manualHold: manualHold,
      returnToPrimary: returnToPrimary,
      tsunamiEntryAfterClear: tsunamiEntryAfterClear,
    );
    final prefs = await SharedPreferences.getInstance();
    final v = notifier.value;
    final i = v.information;
    await prefs.setBool('${_prefix}eew', v.switchOnEewAnnounce);
    await prefs.setBool('${_prefix}shake', v.switchOnShakeDetect);
    await prefs.setBool('${_prefix}information', v.switchOnInformationUpdate);
    await prefs.setBool('${_prefix}tsunami', v.switchOnTsunamiUpdate);
    await prefs.setStringList('${_info}off_kinds', [
      for (final k in i.disabledKinds) k.name,
    ]);
    await prefs.setStringList('${_info}off_sources', [...i.disabledSources]);
    await prefs.setStringList('${_info}min', [
      for (final e in i.minIntensity.entries) '${e.key}=${e.value}',
    ]);
    await prefs.setBool('${_info}only_change', i.onlyOnIntensityChange);
    await prefs.setBool('${_info}only_rise', i.onlyOnIntensityRise);
    await prefs.setInt('${_time}hold', v.manualHold.inSeconds);
    await prefs.setInt('${_time}primary', v.returnToPrimary.inSeconds);
    await prefs.setInt(
      '${_time}tsunami_entry',
      v.tsunamiEntryAfterClear.inSeconds,
    );
  }
}
