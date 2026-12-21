export async function initWebCatalogueProjection(shared,host=globalThis){
  const api=await shared;
  if(api?.rq_station_core_abi_version?.()!==1||!(api.memory instanceof WebAssembly.Memory))throw Error('Unsupported station core ABI');
  const wire=api.rq_web_catalogue_projection_v1;
  const reserve=api.rq_jma_public_bulletin_wasm_reserve,release=api.rq_jma_public_bulletin_wasm_release;
  if(typeof wire!=='function'||typeof reserve!=='function'||typeof release!=='function')throw Error('Missing Web catalogue projection Wasm exports');
  const encode=new TextEncoder(),decode=new TextDecoder('utf-8',{fatal:true});
  host.__rqWebCatalogueProjection=Object.freeze({run(op,input){
    const bytes=encode.encode(input);
    try{
      const i=reserve(0,bytes.length)>>>0;
      if(!i)throw Error('Catalogue projection input allocation failed');
      new Uint8Array(api.memory.buffer,i,bytes.length).set(bytes);
      const n=wire(op,i,bytes.length,0,0);
      if(n<=0)throw Error('Catalogue projection rejected');
      const o=reserve(1,n)>>>0;
      if(!o||wire(op,i,bytes.length,o,n)!==n)throw Error('Catalogue projection result unavailable');
      return decode.decode(new Uint8Array(api.memory.buffer,o,n));
    }finally{release();}
  }});
}
