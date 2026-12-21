export async function initChinaLocalAlertWasm(exportsPromise, host=globalThis) {
  if (!exportsPromise) throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1) throw Error('Unsupported station core Wasm ABI');
  if(!(api.memory instanceof WebAssembly.Memory)) throw Error('Missing Wasm memory');
  const methods={};
  for(const key of ['open','close','reserve','dispatch','output_len']){
    const name='rq_china_local_alert_'+key;
    if(typeof api[name]!=='function')throw Error('Missing Wasm export: '+name);
    methods[key]=api[name];
  }
  const text=new TextDecoder();
  host.__rqChinaLocalAlertWasm=Object.freeze({
    open:()=>methods.open()>>>0,close:h=>methods.close(h),
    command(h,bytes){
      const input=methods.reserve(h,bytes.length)>>>0;
      if(!input)throw Error('Rust local alert input allocation rejected');
      new Uint8Array(api.memory.buffer,input,bytes.length).set(bytes);
      const output=methods.dispatch(h)>>>0, len=methods.output_len(h)>>>0;
      if(!output||!len)throw Error('Rust local alert command rejected');
      return text.decode(new Uint8Array(api.memory.buffer,output,len));
    }
  });
}
