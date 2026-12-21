// DOM/Flutter host adapter: no preference keys, operations, status, or retry policy.
export async function initPageBackground(shared, host=globalThis) {
 const x=await shared;
 const names=['open','close','op','revision','reserve','codec','release','keys','keys_len'];
 if(!x?.memory||names.some(n=>typeof x['rq_pagebg_'+n+'_v1']!=='function')||
    typeof x.rq_station_core_abi_version!=='function'||x.rq_station_core_abi_version()!==1) throw Error('Required Rust page background ABI unavailable');
 const enc=new TextEncoder(),dec=new TextDecoder();
 const keys=dec.decode(new Uint8Array(x.memory.buffer,x.rq_pagebg_keys_v1()>>>0,x.rq_pagebg_keys_len_v1()>>>0)).split("\n");if(keys.length!==3||keys.some(k=>!k))throw Error("Invalid Rust background preference table");
 const reg=typeof FinalizationRegistry==='function'?new FinalizationRegistry(id=>x.rq_pagebg_close_v1(id)):null;
 const valid=obj=>{if(!obj?.id)throw Error('Released Rust page background');return obj.id};
 function convert(bytes,mode) {
  const p=x.rq_pagebg_reserve_v1(bytes.byteLength)>>>0;if(bytes.byteLength&&!p)throw Error('Rust page background transfer allocation');
  try{if(bytes.byteLength)new Uint8Array(x.memory.buffer,p,bytes.byteLength).set(bytes);
   const ptr=x.rq_pagebg_codec_v1(mode)>>>0;if(!ptr){if(!mode)return null;throw Error('Rust page background encoder failed');}
   const d=new DataView(x.memory.buffer,ptr,8),view=new Uint8Array(x.memory.buffer,d.getUint32(0,true),d.getUint32(4,true));return mode?dec.decode(view):view.slice();
  }finally{x.rq_pagebg_release_v1();}
 }
 host.__rqPageBackground=Object.freeze({
  key(i){const value=keys[i];if(!value)throw Error("Invalid background key index");return value;},
  open(){const id=x.rq_pagebg_open_v1()>>>0;if(!id)throw Error('Rust page background allocation');const obj={id};reg?.register(obj,id,obj);return obj;},
  close(obj){if(obj?.id){reg?.unregister(obj);x.rq_pagebg_close_v1(obj.id);obj.id=0;}},
  call(obj,op,a,b){const result=x.rq_pagebg_op_v1(valid(obj),op,a,Math.min(b,0xffffffff))>>>0;if(result===0xffffffff)throw Error('Invalid Rust page background operation');return result;},
  revision(obj){return x.rq_pagebg_revision_v1(valid(obj)).toString();},
  encode(bytes){return convert(bytes,1);},decode(text){return convert(enc.encode(text),0);}
 });
}