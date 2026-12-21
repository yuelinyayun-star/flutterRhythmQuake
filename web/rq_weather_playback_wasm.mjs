// Rust/Wasm weather playback scheduler host bridge.
// Does not touch the Web seismic runtime (`rq_runtime_client.mjs`).
const textIn = new TextEncoder();
const textOut = new TextDecoder();

export async function initWeatherPlaybackWasm(wasmUrl = new URL('rq_station_core.wasm', import.meta.url)) {
  const {loadStationCoreWasmExports} = await import('./rq_cma_local_weather_wasm.mjs');
  return bindWeatherPlaybackWasm(loadStationCoreWasmExports(wasmUrl,{timeoutMs:15000}),window);
}

export async function bindWeatherPlaybackWasm(exportsPromise,host=globalThis) {
  if (!exportsPromise) throw Error('Shared weather Wasm unavailable');
  const api = await exportsPromise;
  if (api.rq_station_core_abi_version?.() !== 1) {
    throw new Error('Unsupported station core Wasm ABI version');
  }
  if (!(api.memory instanceof WebAssembly.Memory)) throw Error('Missing playback Wasm memory');
  for (const name of [
    'rq_weather_playback_scheduler_open',
    'rq_weather_playback_scheduler_close',
    'rq_weather_playback_scheduler_wasm_reserve',
    'rq_weather_playback_scheduler_wasm_dispatch',
    'rq_weather_playback_scheduler_wasm_output_len',
    'rq_weather_playback_media_wasm_reserve',
    'rq_weather_playback_media_wasm_catalog',
  ]) {
    if (typeof api[name] !== 'function') {
      throw new Error(`Missing Wasm export: ${name}`);
    }
  }

  const bridge = {
    ready: true,
    error: null,
    open() {
      const handle = api.rq_weather_playback_scheduler_open() >>> 0;
      if (!handle) {
        throw new Error('Rust/Wasm weather playback scheduler returned null handle');
      }
      return handle;
    },
    command(handle, jsonText) {
      const bytes = textIn.encode(jsonText);
      const inPtr = api.rq_weather_playback_scheduler_wasm_reserve(bytes.length) >>> 0;
      if (!inPtr) {
        throw new Error('Rust/Wasm scheduler rejected command size');
      }
      new Uint8Array(api.memory.buffer, inPtr, bytes.length).set(bytes);
      const outPtr = api.rq_weather_playback_scheduler_wasm_dispatch(handle >>> 0) >>> 0;
      const outLen = api.rq_weather_playback_scheduler_wasm_output_len() >>> 0;
      if (!outPtr || outLen === 0) {
        throw new Error('Rust/Wasm scheduler command returned empty output');
      }
      return textOut.decode(new Uint8Array(api.memory.buffer, outPtr, outLen));
    },
    catalog(kind, bytes) {
      const input=api.rq_weather_playback_media_wasm_reserve(bytes.length)>>>0;
      if(!input) throw Error('Weather playback catalog failed');
      new Uint8Array(api.memory.buffer,input,bytes.length).set(bytes);
      const out=api.rq_weather_playback_media_wasm_catalog(kind,bytes.length)>>>0;
      const n=api.rq_weather_playback_scheduler_wasm_output_len()>>>0;
      if(!out||!n) throw Error('Weather playback catalog failed');
      return textOut.decode(new Uint8Array(api.memory.buffer,out,n));
    },
    close(handle) {
      if (handle) {
        api.rq_weather_playback_scheduler_close(handle >>> 0);
      }
    },
  };

  // Synthetic data goes straight into Rust, never to the network. Keep the
  // existing panel unavailable if a stale build only exposes old symbols.
  const jma='[{"basetime":"20261105000000","validtime":"20261105000000"}]';
  const probes=[
    'readRadarList({"datas":[{"dt":"20261105000000","fn":"ACHN_QREF_20261105_000000.png"}]})',
    'getPreObs1h({"datas":[{"dt":"2026110500","picPath":"prec_2026110500.png"}]})',
    jma,jma,'{"returnCode":0,"ds":[{"dataDate":"20261105","dataTime":"000000"}]}',
  ];
  const handle=bridge.open();
  try {
    if(JSON.parse(bridge.command(handle,'{"op":"mediaAbi"}')).version!==1){
      throw Error('Weather playback media ABI v1 unavailable');
    }
    for(const [kind,body] of probes.entries()){
      const plan=JSON.parse(bridge.command(handle,JSON.stringify({op:'catalogRequest',kind})));
      const rows=JSON.parse(bridge.catalog(kind,textIn.encode(body)));
      if(typeof plan.url!=='string'||!Array.isArray(rows)||rows.length!==1||!Number.isSafeInteger(rows[0]?.epochMs)){
        throw Error('Weather playback catalog unavailable for source '+kind);
      }
    }
  } finally {bridge.close(handle);}
  host.__rqWeatherPlaybackWasm = Object.freeze(bridge);
  return bridge;
}
