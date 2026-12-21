// Opt-in browser projection of the existing Rust weather-map acquisition policy.
// Reuse the existing weather Wasm instance; do not start a Worker or fetch again.
export async function bindWeatherMapPolicy(exportsPromise, host = globalThis) {
  if (!exportsPromise) throw new Error('Shared weather Wasm is not available');
  const api = await exportsPromise;
  if (api.rq_station_core_abi_version?.() !== 1) {
    throw new Error('Unsupported station core Wasm ABI version');
  }
  if (typeof api.rq_weather_map_required_sources !== 'function') {
    throw new Error('Missing Wasm export: rq_weather_map_required_sources');
  }
  const policy = Object.freeze({
    requiredSources(general, mobile) {
      return api.rq_weather_map_required_sources(general, mobile) >>> 0;
    },
  });
  host.__rqWeatherMapPolicy = policy;
  return policy;
}
