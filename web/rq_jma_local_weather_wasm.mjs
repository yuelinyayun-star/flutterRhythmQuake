// Rust/Wasm host bridge for JMA local weather (`JmaLocalWeatherService`).
// Reuses the exact `jma_local_weather_runtime::Runtime` from Windows/Android.
// Does not touch weather playback, JMA seismic feeds, or voice.
const textOut = new TextDecoder();

async function loadStationCoreWasmExports(wasmUrl) {
  if (!window.__rqStationCoreWasmExports) {
    window.__rqStationCoreWasmExports = (async () => {
      const response = await fetch(wasmUrl);
      if (!response.ok) {
        throw new Error(`Rust station core Wasm HTTP ${response.status}`);
      }
      const compiled = response.headers.get('content-type')?.startsWith('application/wasm')
        ? await WebAssembly.instantiateStreaming(response)
        : await WebAssembly.instantiate(await response.arrayBuffer());
      return compiled.instance.exports;
    })();
  }
  return window.__rqStationCoreWasmExports;
}

export async function initJmaLocalWeatherWasm(
  wasmUrl = new URL('rq_station_core.wasm', import.meta.url),
) {
  const api = await loadStationCoreWasmExports(wasmUrl);
  if (api.rq_station_core_abi_version?.() !== 1) {
    throw new Error('Unsupported station core Wasm ABI version');
  }
  for (const name of [
    'memory',
    'rq_jma_local_weather_wasm_open',
    'rq_jma_local_weather_wasm_reserve',
    'rq_jma_local_weather_wasm_control',
    'rq_jma_local_weather_wasm_reply',
    'rq_jma_local_weather_wasm_output_len',
    'rq_jma_local_weather_wasm_close',
  ]) {
    if (!api[name]) {
      throw new Error(`Missing Wasm export: ${name}`);
    }
  }

  function readOutput(outPtr) {
    const ptr = outPtr >>> 0;
    const len = api.rq_jma_local_weather_wasm_output_len() >>> 0;
    if (!ptr || len === 0) {
      throw new Error('Rust/Wasm JMA local weather returned empty output');
    }
    return textOut.decode(new Uint8Array(api.memory.buffer, ptr, len));
  }

  const bridge = {
    ready: true,
    error: null,
    open() {
      const handle = api.rq_jma_local_weather_wasm_open() >>> 0;
      if (!handle) {
        throw new Error('Rust/Wasm JMA local weather returned null handle');
      }
      return handle;
    },
    control(handle, op, call, lat, lng, arg, nowMs) {
      const outPtr = api.rq_jma_local_weather_wasm_control(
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
      const inPtr = api.rq_jma_local_weather_wasm_reserve(len) >>> 0;
      if (len > 0) {
        if (!inPtr) {
          throw new Error('Rust/Wasm JMA local weather rejected reply size');
        }
        new Uint8Array(api.memory.buffer, inPtr, len).set(bytes);
      }
      const outPtr = api.rq_jma_local_weather_wasm_reply(
        handle >>> 0,
        op >>> 0,
        Number(id),
        status >>> 0,
        Number(nowMs),
      );
      return readOutput(outPtr);
    },
    close(handle) {
      if (handle) {
        api.rq_jma_local_weather_wasm_close(handle >>> 0);
      }
    },
  };

  window.__rqJmaLocalWeatherWasm = bridge;
  return bridge;
}
