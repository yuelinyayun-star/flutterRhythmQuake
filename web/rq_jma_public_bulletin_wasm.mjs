// Browser adapter for public JMA bulletins; no networking or ownership of other sources.
const maxInputBytes = 128 * 1024 * 1024; // Matches both native command entry points
export async function initJmaPublicBulletinWasm(shared, host = globalThis, surface) {
  const api = await shared;
  if (api?.rq_station_core_abi_version?.() !== 1 ||
      !(api.memory instanceof WebAssembly.Memory)) throw Error('Unsupported station core ABI');
  const reserve = api.rq_jma_public_bulletin_wasm_reserve;
  const release = api.rq_jma_public_bulletin_wasm_release;
  if (typeof reserve !== 'function' || typeof release !== 'function')
    throw Error('Missing JMA public bulletin Wasm buffer exports');
  const key = surface === 'lpgm' ? 'rq_jma_lpgm_http_v1' : 'rq_jma_megaquake_http_v1';
  const wire = api[key];
  if (typeof wire !== 'function') throw Error('Missing Wasm export: '+key);
  const lifecycle = api.rq_jma_megaquake_lifecycle_v1;
  if (surface === 'megaquake' && typeof lifecycle !== 'function')
    throw Error('Missing Wasm export: rq_jma_megaquake_lifecycle_v1');
  const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8', {fatal:true});
  function command(json) {
    const bytes=encoder.encode(json);
    if (bytes.length > maxInputBytes) throw Error('Public JMA Wasm input exceeds native limit');
    try {
      const input=reserve(0,bytes.length) >>> 0;
      if (!input) throw Error('Public JMA Wasm input reserve failed');
      new Uint8Array(api.memory.buffer,input,bytes.length).set(bytes);
      const len=wire(input,bytes.length,0,0);
      if (len<2) throw Error('Public JMA Wasm rejected input');
      const output=reserve(1,len) >>> 0;
      if (!output) throw Error('Public JMA Wasm output reserve failed');
      if (wire(input,bytes.length,output,len)!==len)
        throw Error('Public JMA Wasm output size changed');
      return decoder.decode(new Uint8Array(api.memory.buffer,output,len));
    } finally {
      release();
    }
  }
  function rule(phase,a,b,c) {
    const result=lifecycle(phase,BigInt(a),BigInt(b),BigInt(c));
    const safe=Number(result);
    if (!Number.isSafeInteger(safe)) throw Error('Public JMA Wasm lifecycle output exceeds exact JS integer');
    return safe;
  }
  const globalName=surface==='lpgm'?'__rqJmaLpgmWasm':'__rqJmaMegaquakeWasm';
  host[globalName]=Object.freeze(surface==='lpgm'?{command}:{command,rule});
}
