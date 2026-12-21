// Optional Web application entry point. No default use until real-data parity
// and host storage/notification work complete.
export function openRhythmQuakeRustRuntime(onBatch = () => {}) {
  const worker = new Worker(new URL("rq_runtime_worker.mjs", import.meta.url), { type: "module" });
  const pending = new Map();
  let seq = 0;
  let lifecycleEpoch = 0;
  let closed = false;
  worker.addEventListener("message", ({ data: { id, result } }) => {
    const receive = pending.get(id);
    if (receive) {
      pending.delete(id);
      receive.resolve(result);
    } else if (id == null && !closed) {
      onBatch(result);
    }
  });
  function close(reason = new Error("Rust browser runtime closed")) {
    if (closed) return;
    closed = true;
    worker.terminate();
    for (const p of pending.values()) p.reject(reason);
    pending.clear();
  }
  worker.addEventListener("error", ({ message }) => close(new Error(message || "Rust browser worker failed")));

  function request(message) {
    if (closed) return Promise.reject(new Error("Rust browser runtime closed"));
    if (message.kind === "start" || message.kind === "stop") ++lifecycleEpoch;
    return new Promise((resolve, reject) => {
      const id = ++seq;
      pending.set(id, { resolve, reject });
      try {
        worker.postMessage({ id, request: message });
      } catch (error) {
        pending.delete(id);
        reject(error);
      }
    });
  }
  // Read-only identity operations, serialized with commands on the same Worker.
  async function compareEvents(previous, event) {
    const epoch = lifecycleEpoch;
    const ops = ["sameEew", "sameRevision", "sameInfo", "sameBody"];
    const replies = await Promise.all(ops.map(op =>
      request({ kind: "query", command: { op, previous, event } })));
    if (closed || epoch !== lifecycleEpoch) throw new Error("Rust event comparison superseded by a lifecycle change");
    return Object.fromEntries(ops.map((op, index) => {
      const reply = replies[index];
      if (reply.error != null) throw new Error(reply.error);
      if (typeof reply.result !== "boolean") throw new Error("Invalid Rust identity reply: " + op);
      return [op, reply.result];
    }));
  }
  async function admit(event, context, clockUs) {
    const result = await request({
      kind: "command", clockUs,
      command: { op: "admit", event, context },
    });
    if (result.error != null) throw new Error(result.error);
    if (!Array.isArray(result.batches)) throw new Error("Invalid Rust admission ACK");
    // Empty batches are a valid queued or no-op ACK, not an accepted report.
    return result.batches;
  }
  async function exportPreferenceRows() {
    const epoch = lifecycleEpoch;
    const reply = await request({ kind: "query", command: { op: "export" } });
    if (closed || epoch !== lifecycleEpoch) throw new Error("Rust preference export superseded by a lifecycle change");
    if (reply.error != null) throw new Error(reply.error);
    const rows = reply.result?.preferenceRows;
    if (!rows || Array.isArray(rows) || typeof rows !== "object" ||
        !Object.values(rows).every(list => Array.isArray(list) && list.every(row => typeof row === "string"))) {
      throw new Error("Invalid Rust preference export");
    }
    return rows;
  }
  // Validate the same canonical Zhejiang product DTOs as the native bridge.
  // No fetch, timer, fallback, cache, or data publication belongs to this port.
  async function validateZjTyphoon(phase, input) {
    const epoch = lifecycleEpoch;
    const reply = await request({
      kind: "query",
      command: { op: "validateZjTyphoon", phase, input },
    });
    if (closed || epoch !== lifecycleEpoch) throw new Error("Rust typhoon validation superseded");
    if (reply.error != null) throw new Error(reply.error);
    if (reply.result?.schema !== 1 || reply.result.phase !== phase ||
        !Object.hasOwn(reply.result, "value")) {
      throw new Error("Rust typhoon validation capability unavailable");
    }
    const result = reply.result.value;
    if (phase === "activity") {
      if (!Array.isArray(result) || !result.every(id => typeof id === "string")) {
        throw new Error("Invalid Rust typhoon activity response");
      }
    } else if (result !== null) {
      throw new Error("Invalid Rust typhoon validation ACK");
    }
    return result;
  }

  return { request, admit, compareEvents, exportPreferenceRows, validateZjTyphoon, close };
}

