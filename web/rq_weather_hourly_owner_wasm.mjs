// Uses the page's shared station-core instance, no second download.
export async function initWeatherHourlyOwnerWasm(exportsPromise, host = globalThis) {
  if (!exportsPromise) throw Error('Shared weather Wasm unavailable');
  const api = await exportsPromise;
  if (api.rq_station_core_abi_version?.() !== 1) throw Error('Unsupported station core Wasm ABI');
  if (!(api.memory instanceof WebAssembly.Memory)) throw Error('Missing Wasm memory');
  const exports = {};
  for (const suffix of ['open','close','control','reserve','reply','take','output_len','delay']) {
    const name = 'rq_weather_hourly_wasm_' + suffix;
    if (typeof api[name] !== 'function') throw Error('Missing Wasm export: ' + name);
    exports[suffix] = api[name];
  }
  const text = new TextDecoder();
  host.__rqWeatherHourlyOwnerWasm = Object.freeze({
    open: manual => exports.open(manual ? 1 : 0) >>> 0,
    close: handle => exports.close(handle),
    control: (...args) => exports.control(...args) === 1,
    reply(handle, id, status, bytes, elapsed, wall) {
      const ptr = exports.reserve(handle, bytes.length) >>> 0;
      if (!ptr) throw Error('Hourly weather reply buffer allocation failed');
      new Uint8Array(api.memory.buffer, ptr, bytes.length).set(bytes);
      return exports.reply(handle, id, status, elapsed, wall) === 1;
    },
    take(handle) {
      const ptr = exports.take(handle) >>> 0;
      return ptr ? text.decode(new Uint8Array(api.memory.buffer, ptr, exports.output_len(handle))) : null;
    },
    delay: handle => exports.delay(handle),
  });
}
