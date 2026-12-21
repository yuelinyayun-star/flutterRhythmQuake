import 'package:shared_preferences/shared_preferences.dart';

import 'web_typhoon_cache_candidate.dart';
import 'web_typhoon_poll_candidate.dart';

/// Explicit candidate binding; never constructs SharedPreferences on import.
/// Store access stays platform transport; age/revision policy stays in Rust.
WebTyphoonCacheCandidate<T> createWebTyphoonPreferencesCache<T>({
  required Future<SharedPreferences> Function() getPreferences,
  required Future<CandidateTyphoonRow<T>> Function(Object? raw, String id)
  decodeDetail,
}) => WebTyphoonCacheCandidate(
  readString: (key) async => (await getPreferences()).getString(key),
  writeString: (key, body) async =>
      (await getPreferences()).setString(key, body),
  removeKey: (key) async => (await getPreferences()).remove(key),
  decodeDetail: decodeDetail,
);
