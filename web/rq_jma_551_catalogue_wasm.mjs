// Public JMA 551 business ABI, without any transport ownership.
async function initJma551(shared, host, live) {
  const api=await shared;
  if(api?.rq_station_core_abi_version?.()!==1 || !(api.memory instanceof WebAssembly.Memory))
    throw Error('Unsupported station core ABI');
  const keys=['gate','rows','schedule','title','clocks','numbers','max_scale'];
  const p2p=['points','report_max','quake_fields','event_clock','bulletin_title'];
  const contract=[...(live?['rq_p2p_jma_merge_v1','rq_p2p_551_route_v1']:keys.map(k=>'rq_jma_http_catalog_'+k+'_v1')),
    ...p2p.map(k=>'rq_p2p_551_'+k+'_v1'),'rq_p2p_jma_merge_free_v1',
    'rq_jma_551_web_scratch','rq_jma_551_web_release'];
  for (const key of contract) if(typeof api[key]!=='function') throw Error('Missing Wasm export: '+key);
  const cat=Object.fromEntries(keys.map(k=>[k,api['rq_jma_http_catalog_'+k+'_v1']]));
  const maps=p2p.map(k=>api['rq_p2p_551_'+k+'_v1']);
  const encoder=new TextEncoder(), decoder=new TextDecoder('utf-8',{fatal:true});
  const align=n=>Math.ceil(n/8)*8;
  function scratch(n,fn) {
    if (!Number.isSafeInteger(n)||n<0||n>0x7ffffff8) throw Error('JMA 551 scratch range');
    const ptr=api.rq_jma_551_web_scratch(Math.max(1,Math.ceil(n/8)))>>>0;
    if(!ptr) throw Error('JMA 551 scratch allocation failed');
    try {return fn(ptr);} finally {api.rq_jma_551_web_release();}
  }
  const put=(p,b)=>new Uint8Array(api.memory.buffer,p,b.length).set(b);
  const units=(p,b)=>new Uint16Array(api.memory.buffer,p,b.length).set(b);
  const view=()=>new DataView(api.memory.buffer);
  const model={
    gate(phase,fact){return cat.gate(phase,BigInt(fact));},
    schedule(phase,hasAge,age){return Number(cat.schedule(phase,hasAge,BigInt(age)));},
    allowRow(phase,fact){return cat.rows(phase,0,0,0,0,0n,fact);},
    shindo(name,lat,lon,scale,foreign){return scratch(name.length*2,p=>{
      units(p,name); return cat.rows(2,p,name.length,lat,lon,BigInt(scale),foreign);
    });},
    scale(text){return scratch(text.length*2,p=>{
      units(p,text); return cat.max_scale(p,text.length).toString();
    });},
    title(json){const b=encoder.encode(json);return scratch(b.length,p=>{
      put(p,b); return cat.title(p,b.length);
    });},
    numbers(json){const b=encoder.encode(json),stride=align(b.length);return scratch(stride+32,p=>{
      put(p,b); if(cat.numbers(p,b.length,p+stride)!==1) throw Error('JMA 551 numbers rejected');
      return new Float64Array(api.memory.buffer,p+stride,4).slice();
    });},
    clocks(origin,issue){const s1=Math.max(8,align(origin.length*2)),s2=Math.max(8,align(issue.length*2)),n=s1+s2;
      // Reserve dummy input units for empty strings so both pointers are aligned/non-null.
      return scratch(n+144,p=>{
        units(p,origin);units(p+s1,issue);
        if(cat.clocks(p,origin.length,p+s1,issue.length,p+n)!==1) throw Error('JMA 551 clocks rejected');
        const id=Array.from(new Uint16Array(api.memory.buffer,p,origin.length));
        const d=view(), out=[];
        for(let i=0;i<18;i++)out.push(Number(d.getBigInt64(p+n+i*8,true)));
        return JSON.stringify([id,out]);
      });
    },
    map(op,json){const b=encoder.encode(json),stride=align(b.length);return scratch(stride+8,p=>{
      const run=live&&op===5?api.rq_p2p_jma_merge_v1:maps[op];
      if(typeof run!=='function') throw Error('Unknown JMA 551 map operation');
      put(p,b); const out=run(p,b.length,p+stride)>>>0;
      if(!out)throw Error('JMA 551 map projection rejected');
      const len=view().getUint32(p+stride,true);
      try {return decoder.decode(new Uint8Array(api.memory.buffer,out,len));}
      finally {api.rq_p2p_jma_merge_free_v1(out,len);}
    });},
  };
  if(live){
    host.__rqP2p551Live=Object.freeze({
      map:model.map,
      route(issue,quake) { return scratch(6,p=>{
        units(p,[53,53,49]); // The existing browser parser selected code 551.
        return api.rq_p2p_551_route_v1(p,3,issue,quake);
      }); },
    });
  }else{
    host.__rqJma551Catalogue=Object.freeze(model);
  }
}

export const initJma551Catalogue=(shared,host=globalThis)=>initJma551(shared,host,false);
export const initP2p551Live=(shared,host=globalThis)=>initJma551(shared,host,true);

export async function initP2p552Live(shared,host=globalThis) {
  const api=await shared;
  if(api?.rq_station_core_abi_version?.()!==1 || !(api.memory instanceof WebAssembly.Memory))
    throw Error('Unsupported station core ABI');
  for(const name of ['rq_p2p_552_web_project_v1','rq_p2p_jma_merge_free_v1',
    'rq_jma_551_web_scratch','rq_jma_551_web_release'])
    if(typeof api[name]!=='function') throw Error('Missing Wasm export: '+name);
  const encoder=new TextEncoder(),decoder=new TextDecoder('utf-8',{fatal:true});
  host.__rqP2p552Live=Object.freeze({
    project(wire){
      const bytes=encoder.encode(wire), stride=Math.ceil(bytes.length/8)*8;
      if(stride>0x7ffffff0) throw Error('P2P 552 scratch range');
      const ptr=api.rq_jma_551_web_scratch(stride/8+1)>>>0;
      if(!ptr) throw Error('P2P 552 scratch allocation failed');
      try {
        new Uint8Array(api.memory.buffer,ptr,bytes.length).set(bytes);
        const out=api.rq_p2p_552_web_project_v1(ptr,bytes.length,ptr+stride)>>>0;
        if(!out) throw Error('P2P 552 projection rejected input');
        const len=new DataView(api.memory.buffer).getUint32(ptr+stride,true);
        try {return decoder.decode(new Uint8Array(api.memory.buffer,out,len));}
        finally {api.rq_p2p_jma_merge_free_v1(out,len);}
      } finally {api.rq_jma_551_web_release();}
    }
  });
}