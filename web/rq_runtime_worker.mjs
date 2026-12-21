// This worker is a browser host, not an event engine. Rust owns its state,
// queue, policy and deadlines. Flutter/JS supply intents and consume batches.
const textIn = new TextEncoder();
const textOut = new TextDecoder();
const wasmURL = new URL("rq_station_core.wasm", import.meta.url);
let api;
let clockStart;
let manualClock = false;
let timer;

function exchange(request) {
  const bytes = textIn.encode(JSON.stringify(request));
  const ptr = api.rq_web_runtime_reserve(bytes.length) >>> 0;
  if (!ptr) throw new Error("Rust runtime rejected request size");
  new Uint8Array(api.memory.buffer, ptr, bytes.length).set(bytes);
  const output = api.rq_web_runtime_dispatch() >>> 0;
  const length = api.rq_web_runtime_output_len() >>> 0;
  return JSON.parse(textOut.decode(new Uint8Array(api.memory.buffer, output, length)));
}

const nowUs = () => Math.floor((performance.now() - clockStart) * 1000);

function schedule(result) {
  if (!Object.hasOwn(result, "nextDeadlineUs")) return;
  clearTimeout(timer);
  if (manualClock || result.nextDeadlineUs == null || clockStart == null) return;
  const delayMs = Math.min(0x7fffffff, Math.max(0, Math.ceil((result.nextDeadlineUs - nowUs()) / 1000)));
  timer = setTimeout(() => {
    try {
      const output = exchange({ kind: "pulse", clockUs: nowUs() });
      self.postMessage({ result: output });
      schedule(output);
    } catch (error) {
      self.postMessage({ result: { error: String(error) } });
    }
  }, delayMs);
}

async function load() {
  const response = await fetch(wasmURL);
  if (!response.ok) throw new Error("Rust runtime Wasm asset HTTP " + response.status);
  // The application server should return application/wasm. Allow an existing
  // static host's generic content type rather than issuing a second download.
  const compiled = response.headers.get("content-type")?.startsWith("application/wasm")
    ? await WebAssembly.instantiateStreaming(response)
    : await WebAssembly.instantiate(await response.arrayBuffer());
  const result = compiled.instance.exports;
  if (result.rq_web_runtime_abi?.() !== 1) throw new Error("Unsupported Rust runtime ABI");
  return result;
}

let ready;
self.addEventListener("message", async ({ data: { id, request } }) => {
  try {
    if (!api) api = await (ready ??= load());
    const payload = { ...request };
    if (request.kind === "command" || request.kind === "pulse") {
      if (!manualClock && clockStart != null) payload.clockUs = nowUs();
    }
    const result = exchange(payload);
    if (!result.error && request.kind === "start") {
      manualClock = request.manualClock === true;
      clockStart = performance.now();
    }
    if (!result.error && request.kind === "stop") clockStart = undefined;
    schedule(result);
    self.postMessage({ id, result });
  } catch (error) {
    self.postMessage({ id, result: { error: String(error) } });
  }
});

