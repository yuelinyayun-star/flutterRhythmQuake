// Browser transport only. No event IDs, clocks or duplicate decisions are retained in JS.
export async function initSourceAdmission(shared,host=globalThis){
 const key='__rqSourceAdmissionV1';if(host[key])return;
 const a=await shared;if(!a||a.rq_station_core_abi_version?.()!==1||!(a.memory instanceof WebAssembly.Memory))throw Error('Rust source admission Web ABI unavailable');
 for(const n of ['open','reserve','accept','close'])if(typeof a['rq_source_admission_web_'+n+'_v1']!=='function')throw Error('Missing Rust source admission export: '+n);
 const open=a.rq_source_admission_web_open_v1,drop=a.rq_source_admission_web_close_v1,reserve=a.rq_source_admission_web_reserve_v1,accept=a.rq_source_admission_web_accept_v1;
 const gc=typeof FinalizationRegistry==='function'?new FinalizationRegistry(drop):null;
 const idOf=o=>{if(!o.p){const p=open()>>>0;if(!p)throw Error('Cannot allocate Rust source admission');o.p=p;gc?.register(o,p,o);}return o.p;};
 host[key]=Object.freeze({
  create(){return {p:0};},
  close(o){if(o.p){gc?.unregister(o);drop(o.p);o.p=0;}},
  accept(o,source,id,r,has,hist,info,now){
    const p=idOf(o),n=id.length,at=reserve(p,n)>>>0;if(!at)throw Error('Cannot reserve source ID');
    if(n){const units=new Uint16Array(a.memory.buffer,at,n);for(let i=0;i<n;++i)units[i]=id.charCodeAt(i);}
    const result=accept(p,source,n,r,has?1:0,hist?1:0,info?1:0,BigInt(now));
    if(result<0)throw Error('Rejected source admission transport');return result===1;
  }
 });
}
