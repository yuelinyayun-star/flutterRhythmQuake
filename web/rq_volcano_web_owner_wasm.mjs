export async function initVolcanoWebOwnerWasm(exportsPromise,host=globalThis){
  if(!exportsPromise)throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1)throw Error('Unsupported station core Wasm ABI');
  if(!(api.memory instanceof WebAssembly.Memory))throw Error('Missing Wasm memory');
  const functions={};
  for(const key of ['open','close','reserve','dispatch','output_len']){
    const name='rq_volcano_web_owner_'+key;
    if(typeof api[name]!=='function')throw Error('Missing Wasm export: '+name);
    functions[key]=api[name];
  }
  const text=new TextDecoder();
  host.__rqVolcanoWebOwnerWasm=Object.freeze({
    open:()=>functions.open()>>>0, close:h=>functions.close(h),
    command(h,head,body){
      const ptr=functions.reserve(h,head.length+body.length)>>>0;
      if(!ptr)throw Error('JMA volcano map input allocation failed');
      const bytes=new Uint8Array(api.memory.buffer,ptr,head.length+body.length);
      bytes.set(head);bytes.set(body,head.length);
      const result=functions.dispatch(h,head.length)>>>0,len=functions.output_len(h)>>>0;
      if(!result||!len)throw Error('JMA volcano map command rejected');
      return text.decode(new Uint8Array(api.memory.buffer,result,len));
    },
  });
}
