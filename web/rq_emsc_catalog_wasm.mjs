// One synchronous, page-owned business ABI. This adapter never fetches or
// opens a socket, and cannot choose an endpoint or change browser policy.
export async function initEmscCatalogWasm(exportsPromise, host=globalThis) {
  if(host.__rqEmscCatalogWasm) return;
  if (!exportsPromise) throw Error('Shared station Rust Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1 || !(api.memory instanceof WebAssembly.Memory))
    throw Error('Unsupported EMSC station core ABI');
  const names=['open','close','reserve','command','output_len'];
  const methods=Object.fromEntries(names.map(k=>[k,api['rq_emsc_web_'+k+'_v1']]));
  for(const k of names) if(typeof methods[k]!=='function') throw Error('Missing EMSC Wasm export: '+k);
  const text=new TextDecoder();
  const handle=methods.open()>>>0;
  if(!handle) throw Error('EMSC Web ABI could not open');
  const command=(bytes)=>{
    // wasm32 can only construct the aligned Rust input slice up to isize::MAX.
    if(bytes.length===0 || bytes.length>0x7fffffff) throw Error('EMSC Web ABI input exceeds addressable memory');
    const input=methods.reserve(handle,bytes.length)>>>0;
    if(!input) throw Error('EMSC Web ABI input failed');
    new Uint8Array(api.memory.buffer,input,bytes.length).set(bytes);
    const out=methods.command(handle)>>>0;
    const len=methods.output_len(handle)>>>0;
    if(!out||!len) throw Error('EMSC Web ABI command rejected');
    return text.decode(new Uint8Array(api.memory.buffer,out,len));
  };
  try {
    if(JSON.parse(command(new TextEncoder().encode('{"op":"ready"}')))!==1)
      throw Error('EMSC Web ABI readiness failed');
    host.__rqEmscCatalogWasm=Object.freeze({command});
  } catch (e) {
    methods.close(handle);
    throw e;
  }
}
