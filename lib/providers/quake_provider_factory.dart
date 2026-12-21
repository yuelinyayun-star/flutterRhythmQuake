import 'package:shared_preferences/shared_preferences.dart';

import 'quake_provider.dart';

QuakeProvider createRhythmQuakeProvider(
  SharedPreferences prefs, {
  QuakeProvider Function(bool volcanoPush)? bindRuntime,
  // The browser runtime has no migrated typhoon transport yet.
  bool bindTyphoonHost = true,
}) {
  final volcano =
      prefs.getBool(QuakeProvider.jmaVolcanoPushEnabledPreferenceKey) ?? true;
  final provider =
      bindRuntime?.call(volcano) ??
      QuakeProvider(jmaVolcanoPushEnabled: volcano);
  if (bindTyphoonHost) {
    provider.setTyphoonLayerEnabled(
      prefs.getBool('map_overlay_typhoonLayer') ?? false,
    );
  }
  for (final source in QuakeProvider.infoMagFilterSources) {
    final key = 'source_mag_filter_${source.name}';
    if (prefs.containsKey(key)) {
      final val = prefs.getDouble(key) ?? 0;
      provider.setSourceInfoMagFilter(source, val);
    }
  }
  return provider;
}
