// Browser-only memory boundary. All session ownership, allowable commands,
// startup state, queued delivery order and clock monotonicity live in Rust.
export function createFormalLiveCarrier(api) {
  if (api.rq_web_runtime_abi?.() !== 1 ||
      api.rq_web_runtime_history_transport_v1?.() !== 1 ||
      api.rq_web_formal_delivery_v1?.() !== 1 ||
      typeof api.rq_web_formal_fast_settle_v1 !== "function" ||
      typeof api.rq_web_formal_pulse_v1 !== "function" ||
      !(api.memory instanceof WebAssembly.Memory)) {
    throw Error('Missing formal live Rust delivery ABI v1');
  }
  const encode = new TextEncoder(), decode = new TextDecoder('utf-8', {fatal:true});
  function exchange(serialized) {
    const bytes = encode.encode(serialized);
    const p = api.rq_web_runtime_reserve(bytes.length) >>> 0;
    if (!p) throw Error('Formal live wire size/reserve rejected');
    new Uint8Array(api.memory.buffer,p,bytes.length).set(bytes);
    const ptr = api.rq_web_runtime_dispatch() >>> 0;
    return read(ptr);
  }
  function read(ptr) {
    const len = api.rq_web_runtime_output_len() >>> 0;
    if (!ptr || !len) throw Error('Formal live runtime empty reply');
    const response = decode.decode(new Uint8Array(api.memory.buffer,ptr,len));
    const result = JSON.parse(response);
    if (result.error) throw Error(String(result.error));
    return response;
  }
  return Object.freeze({open(){
    const id = JSON.parse(exchange('{"kind":"formalOpen"}')).generation;
    // Capture an opaque OS/VM-style handle, not a second owner. Rust verifies it.
    return Object.freeze({
      pulse(clock){const p=api.rq_web_formal_pulse_v1(id,clock)>>>0;return p?read(p):null;},
      settle(){const state=api.rq_web_formal_fast_settle_v1(id); if(state<0) throw Error('Stale formal delivery'); return state===1;},
      dispatch(json){return exchange('{"formalLease":'+id+',"formal":'+json+'}');},
      close(){exchange('{"formalLease":'+id+',"formal":{"kind":"formalClose"}}');},
    });
  }});
}
export async function initFormalLiveCandidate(shared,host=globalThis) {
  host.__rqFormalLiveCandidate=createFormalLiveCarrier(await shared);
}
