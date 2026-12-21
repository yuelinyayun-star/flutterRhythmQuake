export async function initJmaWebDirectoryWasm(exportsPromise, host=globalThis) {
  if (!exportsPromise) throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise;
  if(api.rq_station_core_abi_version?.()!==1) throw Error('Unsupported station core Wasm ABI');
  if(!(api.memory instanceof WebAssembly.Memory)) throw Error('Missing Wasm memory');
  const methods={};
  for(const key of ['open','close','reserve','dispatch','output_len']){
    const name='rq_jma_web_directory_'+key;
    if(typeof api[name]!=='function')throw Error('Missing Wasm export: '+name);
    methods[key]=api[name];
  }
  const text=new TextDecoder();
  const bridge={
    open:(satellite)=>methods.open(satellite?1:0)>>>0,close:h=>methods.close(h),
    command(h,bytes){
      const input=methods.reserve(h,bytes.length)>>>0;
      if(!input)throw Error('Rust JMA directory input allocation rejected');
      new Uint8Array(api.memory.buffer,input,bytes.length).set(bytes);
      const output=methods.dispatch(h)>>>0, len=methods.output_len(h)>>>0;
      if(!output||!len)throw Error('Rust JMA directory command rejected');
      return text.decode(new Uint8Array(api.memory.buffer,output,len));
    }
  };
  bridge.session=(satellite,cb)=>bindDirectorySession(api,bridge,satellite,cb,host);
  host.__rqJmaWebDirectoryWasm=Object.freeze(bridge);
}

// Browser implements only the host primitives: elapsed time, timezone Date, timers,
// fetch, and completion callbacks. Rust returns every request, deadline, frame and ACK.
export function bindDirectorySession(api, legacy, satellite, onFrame, platform=globalThis) {
  let h=legacy.open(satellite); if(!h)throw Error('Rust JMA directory allocation failed');
  if(typeof api.rq_jma_web_directory_reply_bytes!=='function'){legacy.close(h);throw Error('Missing Rust direct directory reply export');}
  const origin=platform.performance.now(), pending=new Map(), enc=new TextEncoder(), dec=new TextDecoder();
  let timer=null, serial=0;const lifecycle=new AbortController();
  const elapsed=()=>Math.trunc(platform.performance.now()-origin);
  const readReply=(p)=>{const n=api.rq_jma_web_directory_output_len(h)>>>0;if(!p||!n)throw Error('Rust JMA directory reply rejected');return JSON.parse(dec.decode(new Uint8Array(api.memory.buffer,p,n)))};
  function command(obj){if(h)dispatch(JSON.parse(legacy.command(h,enc.encode(JSON.stringify({...obj,now:elapsed()})))));}
  async function http(id,spec){
    let status=0, bytes=new Uint8Array();
    try {const resp=await platform.fetch(new URL(spec.path,platform.location.origin),{headers:spec.headers,signal:lifecycle.signal});status=resp.status;bytes=new Uint8Array(await resp.arrayBuffer());}catch(_){status=0;bytes=new Uint8Array()}
    if(!h)return;
    const buf=api.rq_jma_web_directory_reserve(h,bytes.byteLength)>>>0;
    if(!buf&&bytes.byteLength)throw Error('Rust JMA directory byte allocation rejected');
    new Uint8Array(api.memory.buffer,buf,bytes.byteLength).set(bytes);
    dispatch(readReply(api.rq_jma_web_directory_reply_bytes(h,id,status,elapsed())>>>0));
  }
  function localEpoch(values){
    const epochs={};
    for(const [key,v] of Object.entries(values)){
      const [y,m,d,hr,min,s]=v;
      // Match the Dart SDK JS DateTime constructor, including years 0..99.
      const dt=new Date(y>=0&&y<100?y+400:y,m-1,d,hr,min,s,0);if(y>=0&&y<100)dt.setFullYear(dt.getFullYear()-400);
      epochs[key]=dt.getTime();
    }
    return epochs;
  }
  function dispatch(r){
    if(timer!==null){platform.clearTimeout(timer);timer=null}
    if(r.deadline!==null&&r.deadline!==undefined){timer=platform.setTimeout(()=>command({op:'tick'}),Math.max(0,r.deadline-elapsed()))}
    for(const ev of r.events){
      if(!h)break;
      switch(ev.type){
        case 'get':if(!ev.browserRequest)throw Error('Missing Rust source request descriptor');void http(ev.id,ev.browserRequest);break;
        case 'clock':command({op:'clock',id:ev.id,epochs:localEpoch(ev.values)});break;
        case 'frame':onFrame(JSON.stringify(ev.frame));break;
        case 'done':{const settle=pending.get(ev.call);pending.delete(ev.call);settle?.();break}
      }
    }
  }
  return Object.freeze({
    start:(ms,attempts)=>command({op:'start',interval:ms,attempts}),stop:clear=>command({op:'stop',clear}),
    fetch(attempts){if(!h)return new Promise(()=>{});const call=++serial;return new Promise((resolve,reject)=>{pending.set(call,resolve);try{command({op:'fetch',call,attempts})}catch(e){pending.delete(call);reject(e)}})},
    close(){if(!h)return;lifecycle.abort();if(timer!==null)platform.clearTimeout(timer);timer=null;legacy.close(h);h=0;for(const done of pending.values())done();pending.clear()}
  });
}
