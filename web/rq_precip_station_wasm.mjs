export async function initPrecipStationWasm(exportsPromise,host=globalThis){
  if(!exportsPromise)throw Error('Shared weather Wasm unavailable');
  const api=await exportsPromise, memory=api.memory;
  if(api.rq_station_core_abi_version?.()!==1)throw Error('Unsupported station core ABI');
  const f={};
  for(const k of ['plan','plan_len','reserve','decode','floats']){
    const exportName='rq_precip_station_web_'+k;
    if(typeof api[exportName]!=='function')throw Error('Missing Wasm export: '+exportName);
    f[k]=api[exportName];
  }
  const rawPolicy=api.rq_cma_precip_station_policy_v1;
  if(!(memory instanceof WebAssembly.Memory)||typeof rawPolicy!=='function'||rawPolicy(0,0n,0n,0n,0n)!==1n)
    throw Error('Precipitation station ABI mismatch');
  const encode=new TextEncoder(),text=new TextDecoder();
  host.__rqPrecipStationWasm=Object.freeze({
    createFetchOwner:()=>makeStationFetchOwner(api,host),
    plan(ms){
      if(!Number.isSafeInteger(ms))throw Error('Precipitation timestamp is not exact');
      const ptr=f.plan(BigInt(ms))>>>0,n=f.plan_len()>>>0;
      if(!ptr||!n)throw Error('Rust precipitation station plan unavailable');
      return text.decode(new Uint8Array(memory.buffer,ptr,n));
    },
    policy(op,a,b){return Number(rawPolicy(op,BigInt(a),BigInt(b),0n,0n));},
    decode(body,stamp){
      const key=encode.encode(stamp),ptr=f.reserve(key.length+body.length)>>>0;
      if(!ptr)throw Error('Rust precipitation station buffer unavailable');
      const input=new Uint8Array(memory.buffer,ptr,key.length+body.length);
      input.set(key);input.set(body,key.length);
      const count=f.decode(key.length);
      if(count<0)return null;
      if(!count)return new Float64Array(0);
      if(count>4096*3 || count%3!==0)throw Error('Unexpected station frame shape');
      return new Float64Array(memory.buffer,f.floats()>>>0,count).slice();
    },
  });
}

export function makeStationFetchOwner(api,platform=globalThis) {
  const memory=api.memory;
  const f={};for(const n of ['new','path','path_len','timeout_ms','admit','chunk','finish','values','cancel','free']){
   const name='rq_precip_fetch_'+n;if(typeof api[name]!=='function')throw Error('Missing precipitation fetch owner export: '+name);f[n]=api[name];
  }
  const active=new Set(), text=new TextDecoder();let closed=false;
  return Object.freeze({fetch(ms,aborted,onTimeout,transport){
    if(closed)return Promise.resolve(null);
    if(!Number.isSafeInteger(ms))throw Error('Precipitation timestamp is not exact');
    let h=f.new(BigInt(ms))>>>0;if(!h)throw Error('Rust precipitation ticket rejected');
    const url=text.decode(new Uint8Array(memory.buffer,f.path(h)>>>0,f.path_len(h)>>>0));
    const controller=new AbortController();let timer=null,reader=null,resolve,reject;
    const promise=new Promise((r,j)=>{resolve=r;reject=j});
    const drop=()=>{if(!h)return;active.delete(abort);if(timer!==null)platform.clearTimeout(timer);timer=null;f.free(h);h=0;};
    function abort(timedOut=false){
      if(!h)return;
      const wasPending=!!f.cancel(h);controller.abort();if(reader)void reader.cancel().catch(()=>{});
      drop();resolve(null);if(timedOut&&wasPending)onTimeout?.();
    }
    const sink=Object.freeze({
      admit(status,length){if(!h)return false;if(!f.admit(h,status,length)){abort(false);return false}return true},
      chunk(bytes){if(!h)return false;const ptr=f.chunk(h,bytes.byteLength)>>>0;
        if(!ptr&&bytes.byteLength){abort(false);return false}
        if(bytes.byteLength)new Uint8Array(memory.buffer,ptr,bytes.byteLength).set(bytes);return true},
      fail(){abort(false)},
      end(){if(!h)return;try{const n=f.finish(h);const v=n<0?null:n===0?new Float64Array():new Float64Array(memory.buffer,f.values(h)>>>0,n).slice();drop();resolve(v)}
        catch(e){drop();reject(e)}}
    });
    active.add(abort);timer=platform.setTimeout(()=>abort(true),f.timeout_ms());
    if(aborted)Promise.resolve(aborted).then(()=>abort(false),()=>abort(false));
    if(transport){
      try{Promise.resolve(transport(new URL(url,platform.location.origin).href,sink)).catch(e=>{if(h){drop();reject(e)}})}catch(e){drop();reject(e)}
    }else{
      (async()=>{
        try{
          const resp=await platform.fetch(new URL(url,platform.location.origin),{signal:controller.signal});
          if(!h)return;
          const raw=resp.headers.get('content-length'),n=raw===null?0:Number.parseInt(raw,10);
          if(!sink.admit(resp.status,Number.isFinite(n)?n:0)){if(resp.body)await resp.body.cancel().catch(()=>{});return;}
          if(resp.body){reader=resp.body.getReader();while(h){const {done,value}=await reader.read();if(done)break;if(!sink.chunk(value))break}}
          if(h)sink.end();
        }catch(e){if(!h)return;if(e instanceof TypeError||e?.name==='AbortError'||e?.name==='NetworkError')sink.fail();else{drop();reject(e)}}
        finally{if(reader){try{reader.releaseLock()}catch(_){}reader=null}}
      })();
    }
    return promise;
   },close(){if(closed)return;closed=true;for(const fn of [...active])fn(false)}
  });
}
