export async function initNsmcLiveWasm(exportsPromise,host=globalThis){
  if(!exportsPromise) throw Error('Shared station core Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1 || !(api.memory instanceof WebAssembly.Memory)){
    throw Error('Unsupported station core Wasm');
  }
  const reserve=api.rq_nsmc_live_wasm_reserve, dispatch=api.rq_nsmc_live_wasm_dispatch,
      outputLen=api.rq_nsmc_live_wasm_output_len, policy=api.rq_nsmc_live_policy_v1;
  if([reserve,dispatch,outputLen,policy].some(fn=>typeof fn!=='function')){
    throw Error('Missing NSMC live Rust/Wasm exports');
  }
  const text=new TextDecoder();
  host.__rqNsmcLiveWasm=Object.freeze({
    policy:(op,a,b)=>Number(policy(op,BigInt(a),BigInt(b))),
    command(op,input){
      const ptr=reserve(input.length)>>>0;
      if(!ptr) throw Error('NSMC live Rust/Wasm input rejected');
      new Uint8Array(api.memory.buffer,ptr,input.length).set(input);
      const out=dispatch(op,input.length)>>>0, len=outputLen()>>>0;
      if(!out||!len) throw Error('NSMC live Rust/Wasm request rejected');
      return text.decode(new Uint8Array(api.memory.buffer,out,len));
    },
  });
}
