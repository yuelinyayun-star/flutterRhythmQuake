import 'dart:ffi';
import 'dart:io';

import 'ashfall_native_unavailable.dart';
import 'native_station_core_library_io.dart';

abstract final class NativeWhewsAshfallEnrichment {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_WHEWS_ASHFALL_ENRICHMENT_CANDIDATE',
  );
  static final _choose = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Uint8, Int64, Int64, Int64),
        int Function(int, int, int, int)
      >('rq_whews_ashfall_enrichment_v1');

  static int _bit(bool value) => value ? 1 : 0;
  static bool _decision(int phase, int a, [int b = 0, int c = 0]) {
    try {
      final choice = _choose(phase, a, b, c);
      if (choice == 0 || choice == 1) return choice == 1;
      throw StateError('Native WHEWS ashfall enrichment rejected phase $phase');
    } on ArgumentError catch (error) {
      throw AshfallNativeUnavailable(
        'Required native WHEWS ashfall enrichment ABI unavailable: $error',
      );
    }
  }

  static bool eligible(bool hasVolcano, bool ashfall, bool canceled) =>
      _decision(0, _bit(hasVolcano), _bit(ashfall), _bit(canceled));
  static bool useCache(bool hasCache) => _decision(1, _bit(hasCache));
  static bool startFetch(bool inFlight) => _decision(2, _bit(inFlight));
  static bool releaseFetch(bool ownsFetch) => _decision(3, _bit(ownsFetch));
  static bool publish(bool hasWindows, int generation, int currentGeneration) =>
      _decision(4, _bit(hasWindows), generation, currentGeneration);
  static bool evict(int cacheEntries) => _decision(5, cacheEntries);
}
