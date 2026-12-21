abstract final class NativeWhewsAshfallEnrichment {
  static const supported = false;
  static const selectedByBuild = false;
  static Never _unavailable() =>
      throw UnsupportedError('WHEWS ashfall enrichment');
  static bool eligible(bool hasVolcano, bool ashfall, bool canceled) =>
      _unavailable();
  static bool useCache(bool hasCache) => _unavailable();
  static bool startFetch(bool inFlight) => _unavailable();
  static bool releaseFetch(bool ownsFetch) => _unavailable();
  static bool publish(bool hasWindows, int generation, int currentGeneration) =>
      _unavailable();
  static bool evict(int cacheEntries) => _unavailable();
}
