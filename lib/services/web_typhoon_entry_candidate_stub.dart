import 'package:shared_preferences/shared_preferences.dart';

import '../providers/quake_provider.dart';
import '../providers/quake_provider_factory.dart';

QuakeProvider createEntryQuakeProvider(SharedPreferences prefs) =>
    createRhythmQuakeProvider(prefs);
