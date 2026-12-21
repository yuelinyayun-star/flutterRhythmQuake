// Transport only. One process-owned module, one feature-private synchronous
// scratch; no HTTP, secondary Wasm instance, JS prediction or JS fallback.
export async function initCwaTownship(shared,host=globalThis){
  const api=await shared;
  const required=['rq_station_core_abi_version','rq_cwa_township_names_v1','rq_cwa_township_predict_v1','rq_cwa_township_wasm_scratch_v1','rq_cwa_township_wasm_release_v1'];
  if(!api?.memory||required.some(x=>typeof api[x]!=='function')||api.rq_station_core_abi_version()!==1)throw Error('Rust/Wasm CWA township ABI unavailable');
  const reserve=api.rq_cwa_township_wasm_scratch_v1, release=api.rq_cwa_township_wasm_release_v1;
  const arena=reserve(0)>>>0;if(!arena)throw Error('CWA scratch unavailable');
  const p=api.rq_cwa_township_names_v1(arena)>>>0;
  const len=new DataView(api.memory.buffer).getUint32(arena,true);
  if(!p||!len||p+len>api.memory.buffer.byteLength)throw Error('Invalid CWA names data');
  const text=new TextDecoder('utf-8',{fatal:true}).decode(new Uint8Array(api.memory.buffer,p,len));
  const names=JSON.parse(text); if(!Array.isArray(names)||names.length!==2||names.some(r=>!Array.isArray(r)))throw Error('Invalid CWA name table');
  const cap=9+names[0].length+names[1].length,encoder=new TextEncoder();
  host.__rqCwaTownship=Object.freeze({
    names:()=>text,
    predict(m,z,lat,lng,adj,warn){
      const b=encoder.encode(warn),base=reserve(b.length)>>>0;
      if(!base)throw Error('CWA input scratch unavailable');
      try{
        const out=base+4,input=out+cap;
        if(input+b.length>api.memory.buffer.byteLength)throw Error('CWA scratch outside memory');
        new Uint8Array(api.memory.buffer,input,b.length).set(b);
        const n=api.rq_cwa_township_predict_v1(m,z,lat,lng,adj,input,b.length,out,cap);
        if(n===0)return null;
        if(n===-2)throw RangeError('CWA forecast produced an invalid PGA');
        if(n!==cap)throw Error('CWA forecast rejected request ('+n+')');
        return new Uint8Array(api.memory.buffer,out,n).slice();
      }finally{release();}
    }
  });
  return host.__rqCwaTownship;
}
