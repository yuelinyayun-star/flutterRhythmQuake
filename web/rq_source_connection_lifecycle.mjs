// Transport only: page-owned station WASM, no second instance, no network.
// Rust owns the five-word layout. Durable JS heap storage is opaque to this
// adapter; it is copied through one wasm scratch only during synchronous,
// import-free calls (so another page feature cannot interleave with a call).
export async function initSourceLifecycle(shared,host=globalThis) {
  const key='__rqSourceConnectionLifecycleV1';
  if(host[key])return;
  if(!shared)throw Error('Shared station Rust Wasm unavailable: source lifecycle');
  const api=await shared;
  if(api.rq_station_core_abi_version?.()!==1||!(api.memory instanceof WebAssembly.Memory))throw Error('Unsupported shared station ABI: source lifecycle');
  for(const name of ['rq_source_connection_lifecycle_v1','rq_source_connection_lifecycle_word_count_v1','rq_source_connection_lifecycle_scratch_v1'])
    if(typeof api[name]!=='function')throw Error('Missing source lifecycle Wasm export: '+name);
  if(api.rq_source_connection_lifecycle_word_count_v1()!==5)throw Error('Wrong source lifecycle state size');
  const address=api.rq_source_connection_lifecycle_scratch_v1()>>>0;
  if(address%8!==0||address+40>api.memory.buffer.byteLength)throw Error('Invalid source lifecycle scratch');
  let scratch=new BigInt64Array(api.memory.buffer,address,5);
  host[key]=Object.freeze({
    create(){return new BigInt64Array(5);},
    step(state,op,x,y,z){
      // Other modules on this same instance may grow its linear memory.
      if(scratch.buffer!==api.memory.buffer)scratch=new BigInt64Array(api.memory.buffer,address,5);
      scratch.set(state);
      const value=api.rq_source_connection_lifecycle_v1(address,op,BigInt(x),BigInt(y),BigInt(z));
      state.set(scratch);return Number(value);
    }
  });
}