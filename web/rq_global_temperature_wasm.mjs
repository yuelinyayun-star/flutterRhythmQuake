export async function initGlobalTemperatureWasm(exportsPromise,host=globalThis){
  if(!exportsPromise)throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1)throw Error('Unsupported station core Wasm ABI');
  const plan=api.rq_global_temperature_wasm_plan, length=api.rq_global_temperature_wasm_output_len;
  if(!(api.memory instanceof WebAssembly.Memory)||typeof plan!=='function'||typeof length!=='function'){
    throw Error('Missing Rust/Wasm global temperature planner');
  }
  const fields=api.rq_global_temperature_wasm_projection_v4;
  const wide=api.rq_global_temperature_wasm_projection_parts_v4;
  if(typeof fields!=='function'||typeof wide!=='function')throw Error('Missing Rust/Wasm global temperature projection v4');
  const text=new TextDecoder();
  // One already-decoded view only, indexed by the full opaque identity supplied by Rust.
  // A different call into the shared module cannot make a reused memory pointer the identity.
  let lastLo=-1,lastHi=-1,period,url;
  function display(p){
      if(!p)throw Error('Rust global temperature planner returned no output');
      const memory=api.memory.buffer,v=new DataView(memory,p,24);
      const lo=v.getUint32(0,true),hi=v.getUint32(4,true),delay=v.getUint32(8,true);
      if(lo!==lastLo||hi!==lastHi){
        const encoded=new Uint8Array(memory,v.getUint32(12,true),v.getUint32(16,true));
        const whole=text.decode(encoded),split=v.getUint32(20,true);
        period=whole.slice(0,split);url=whole.slice(split);lastLo=lo;lastHi=hi;
      }
      return {period,url,delay};
  }
  host.__rqGlobalTemperatureWasm=Object.freeze({
    typedV4:true,
    fieldsWide(ms,sub){
      if(!Number.isSafeInteger(ms)||!Number.isInteger(sub))throw Error('Global temperature civil timestamp is not exact');
      const p=wide(BigInt(ms),sub)>>>0;
      return p===0xffffffff?null:display(p);
    },
    fields(us){
      if(!Number.isSafeInteger(us))throw Error('Global temperature timestamp is not an exact integer');
      const p=fields(BigInt(us))>>>0;
      return display(p);
    },
    plan(us){
      if(!Number.isSafeInteger(us))throw Error('Global temperature timestamp is not an exact integer');
      const ptr=plan(BigInt(us))>>>0,n=length()>>>0;
      if(!ptr||!n)throw Error('Rust global temperature planner returned no output');
      return text.decode(new Uint8Array(api.memory.buffer,ptr,n));
    },
  });
}
