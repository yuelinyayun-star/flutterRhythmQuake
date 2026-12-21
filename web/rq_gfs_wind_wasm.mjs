export async function initGfsWindWasm(exportsPromise,host=globalThis){
  if(!exportsPromise)throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1)throw Error('Unsupported station core Wasm ABI');
  if(!(api.memory instanceof WebAssembly.Memory))throw Error('Missing Wasm memory');
  const {rq_gfs_wind_wasm_reserve:reserve, rq_gfs_wind_wasm_dispatch:dispatch,
    rq_gfs_wind_wasm_output_len:length}=api;
  if([reserve,dispatch,length].some(x=>typeof x!=='function'))throw Error('Missing Rust/Wasm GFS wind API');
  const text=new TextDecoder();
  host.__rqGfsWindWasm=Object.freeze({
    run(op,bytes){
      const ptr=reserve(bytes.length)>>>0;
      if(!ptr)throw Error('Rust/Wasm GFS input allocation failed');
      new Uint8Array(api.memory.buffer,ptr,bytes.length).set(bytes);
      const out=dispatch(op)>>>0,n=length()>>>0;
      if(!out||!n)throw Error('Rust/Wasm GFS wind command rejected');
      return text.decode(new Uint8Array(api.memory.buffer,out,n));
    },
  });
}

export async function initGfsWebOwnerWasm(exportsPromise,host=globalThis){
  if(!exportsPromise)throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1)throw Error('Unsupported station core Wasm ABI');
  if(!(api.memory instanceof WebAssembly.Memory))throw Error('Missing Wasm memory');
  const functions={};
  for(const key of ['open','close','reserve','dispatch','output_len']){
    const name='rq_gfs_web_owner_'+key;
    if(typeof api[name]!=='function')throw Error('Missing Wasm export: '+name);
    functions[key]=api[name];
  }
  const text=new TextDecoder();
  host.__rqGfsWebOwnerWasm=Object.freeze({
    open:()=>functions.open()>>>0, close:h=>functions.close(h),
    command(h,head,body){
      const ptr=functions.reserve(h,head.length+body.length)>>>0;
      if(!ptr)throw Error('GFS wind owner input allocation failed');
      const bytes=new Uint8Array(api.memory.buffer,ptr,head.length+body.length);
      bytes.set(head);bytes.set(body,head.length);
      const result=functions.dispatch(h,head.length)>>>0,len=functions.output_len(h)>>>0;
      if(!result||!len)throw Error('GFS wind owner command rejected');
      return text.decode(new Uint8Array(api.memory.buffer,result,len));
    },
  });
}
