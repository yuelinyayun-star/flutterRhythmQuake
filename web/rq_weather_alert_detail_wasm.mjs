export async function initWeatherAlertDetailWasm(exportsPromise, host = globalThis) {
  if (!exportsPromise) throw Error('Shared weather Wasm unavailable');
  const api = await exportsPromise;
  if (api.rq_station_core_abi_version?.() !== 1) throw Error('Unsupported station core Wasm ABI');
  if (!(api.memory instanceof WebAssembly.Memory)) throw Error('Missing Wasm memory');
  const exports = {};
  for (const suffix of ['open','close','control','reserve','take','output_len','deadline']) {
    const name = 'rq_weather_alert_detail_wasm_' + suffix;
    if (typeof api[name] !== 'function') throw Error('Missing Wasm export: ' + name);
    exports[suffix] = api[name];
  }
  const text = new TextDecoder();
  host.__rqWeatherAlertDetailWasm = Object.freeze({
    open: () => exports.open() >>> 0,
    close: handle => exports.close(handle),
    command(handle, op, id, status, bytes, elapsed, wall) {
      if (bytes.length) {
        const ptr = exports.reserve(handle, bytes.length) >>> 0;
        if (!ptr) throw Error('Weather detail reply buffer allocation failed');
        new Uint8Array(api.memory.buffer, ptr, bytes.length).set(bytes);
      } else {
        exports.reserve(handle, 0);
      }
      return exports.control(handle, op, id, status, elapsed, wall) === 1;
    },
    take(handle) {
      const ptr = exports.take(handle) >>> 0;
      return ptr ? text.decode(new Uint8Array(api.memory.buffer, ptr, exports.output_len(handle))) : null;
    },
    deadline: handle => exports.deadline(handle),
  });
}
