// Rust/Wasm host bridge for CMA local weather (`CmaLocalWeatherService`).
// Reuses the exact `cma_local_weather_runtime::Runtime`, `parse_directory`, and
// `parse_observation` from Windows/Android via the shared `rq_station_core.wasm`.
const textIn = new TextEncoder();
const textOut = new TextDecoder();

export async function loadStationCoreWasmExports(wasmUrl, {timeoutMs=0} = {}) {
  if (!window.__rqStationCoreWasmExports) {
    window.__rqStationCoreWasmExports = (async () => {
      const controller = new AbortController();
      const timeout = timeoutMs > 0 ? setTimeout(() => controller.abort(), timeoutMs) : null;
      try {
        const response = await fetch(wasmUrl, {signal:controller.signal});
      if (!response.ok) {
        throw new Error(`Rust station core Wasm HTTP ${response.status}`);
      }
      const compiled = response.headers.get('content-type')?.startsWith('application/wasm')
        ? await WebAssembly.instantiateStreaming(response)
        : await WebAssembly.instantiate(await response.arrayBuffer());
        return compiled.instance.exports;
      } finally {
        if (timeout != null) clearTimeout(timeout);
      }
    })();
  }
  return window.__rqStationCoreWasmExports;
}

export async function initCmaLocalWeatherWasm(
  wasmUrl = new URL('rq_station_core.wasm', import.meta.url),
) {
  const api = await loadStationCoreWasmExports(wasmUrl);
  if (api.rq_station_core_abi_version?.() !== 1) {
    throw new Error('Unsupported station core Wasm ABI version');
  }
  for (const name of [
    'memory',
    'rq_cma_local_weather_wasm_open',
    'rq_cma_local_weather_wasm_reserve',
    'rq_cma_local_weather_wasm_control',
    'rq_cma_local_weather_wasm_reply',
    'rq_cma_local_weather_wasm_station_parse',
    'rq_cma_local_weather_wasm_output_len',
    'rq_cma_local_weather_wasm_close',
  ]) {
    if (!api[name]) {
      throw new Error(`Missing Wasm export: ${name}`);
    }
  }

  function readOutput(outPtr) {
    const ptr = outPtr >>> 0;
    const len = api.rq_cma_local_weather_wasm_output_len() >>> 0;
    if (!ptr || len === 0) {
      throw new Error('Rust/Wasm CMA local weather returned empty output');
    }
    return textOut.decode(new Uint8Array(api.memory.buffer, ptr, len));
  }

  const bridge = {
    ready: true,
    error: null,
    open() {
      const handle = api.rq_cma_local_weather_wasm_open() >>> 0;
      if (!handle) {
        throw new Error('Rust/Wasm CMA local weather returned null handle');
      }
      return handle;
    },
    control(handle, op, call, lat, lng, arg, nowMs) {
      const outPtr = api.rq_cma_local_weather_wasm_control(
        handle >>> 0,
        op >>> 0,
        Number(call),
        Number(lat),
        Number(lng),
        arg >>> 0,
        Number(nowMs),
      );
      return readOutput(outPtr);
    },
    reply(handle, op, id, status, bytes, nowMs) {
      const len = bytes ? bytes.byteLength : 0;
      const inPtr = api.rq_cma_local_weather_wasm_reserve(len) >>> 0;
      if (len > 0) {
        if (!inPtr) {
          throw new Error('Rust/Wasm CMA local weather rejected reply size');
        }
        new Uint8Array(api.memory.buffer, inPtr, len).set(bytes);
      }
      const outPtr = api.rq_cma_local_weather_wasm_reply(
        handle >>> 0,
        op >>> 0,
        Number(id),
        status >>> 0,
        Number(nowMs),
      );
      return readOutput(outPtr);
    },
    stationParse(op, stationId, bytes) {
      const sidBytes = stationId ? textIn.encode(String(stationId)) : new Uint8Array(0);
      const bodyLen = bytes ? bytes.byteLength : 0;
      const total = sidBytes.byteLength + bodyLen;
      const inPtr = api.rq_cma_local_weather_wasm_reserve(total) >>> 0;
      if (total > 0) {
        if (!inPtr) {
          throw new Error('Rust/Wasm CMA station parse rejected payload size');
        }
        const mem = new Uint8Array(api.memory.buffer, inPtr, total);
        if (sidBytes.byteLength > 0) mem.set(sidBytes, 0);
        if (bodyLen > 0) mem.set(bytes, sidBytes.byteLength);
      }
      const outPtr = api.rq_cma_local_weather_wasm_station_parse(
        op >>> 0,
        sidBytes.byteLength >>> 0,
      );
      return readOutput(outPtr);
    },
    close(handle) {
      if (handle) {
        api.rq_cma_local_weather_wasm_close(handle >>> 0);
      }
    },
  };

  window.__rqCmaLocalWeatherWasm = bridge;
  return bridge;
}
