// Official, anonymous USGS list only; the BrowserClient owns all I/O.
export async function initUsgsOfficialCatalogue(shared, host = globalThis) {
  const api = await shared;
  if (api?.rq_station_core_abi_version?.() !== 1 ||
      !(api.memory instanceof WebAssembly.Memory)) throw Error('Unsupported station core ABI');
  const required = [
    'rq_usgs_poll_plan_v1', 'rq_usgs_display_regions_needed_v1',
    'rq_usgs_web_catalogue_reserve', 'rq_usgs_web_catalogue_dispatch',
    'rq_usgs_web_catalogue_len', 'rq_usgs_web_catalogue_release',
  ];
  for (const key of required) if (typeof api[key] !== 'function')
    throw Error('Missing Wasm export: '+key);
  const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8',{fatal:true});
  host.__rqUsgsOfficialCatalogue = Object.freeze({
    poll(phase,status,bodyIsMap,featuresKind,count) {
      if (!Number.isInteger(status) || status<0 || status>65535) return -1;
      return api.rq_usgs_poll_plan_v1(phase,status,bodyIsMap,featuresKind,count);
    },
    needsRegions(latitude, longitude) {
      return api.rq_usgs_display_regions_needed_v1(latitude,longitude) !== 0;
    },
    project(op,json) {
      const bytes=encoder.encode(json);
      try {
        const ptr=api.rq_usgs_web_catalogue_reserve(bytes.length) >>> 0;
        if (!ptr) throw Error('USGS catalogue input allocation failed');
        new Uint8Array(api.memory.buffer,ptr,bytes.length).set(bytes);
        const out=api.rq_usgs_web_catalogue_dispatch(op) >>> 0;
        const n=api.rq_usgs_web_catalogue_len() >>> 0;
        if (!out || !n) throw Error('USGS catalogue projection rejected');
        return decoder.decode(new Uint8Array(api.memory.buffer,out,n));
      } finally {
        api.rq_usgs_web_catalogue_release();
      }
    }
  });
}
