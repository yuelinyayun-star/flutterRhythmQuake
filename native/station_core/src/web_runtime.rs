//! Single-threaded browser host for the real unified event engine.
//! The browser Worker transports commands and supplies monotonic time. It does
//! not own event identities, report history, admission, or wave projection.

mod browser_geo;
#[cfg(target_arch = "wasm32")]
mod page_background;
mod formal_queue;
mod wolfx_cenc;
mod wolfx_connection;
mod wolfx_cwa;
mod wolfx_detail_feed;
mod wolfx_detail_lpgm;
mod wolfx_jma;
mod typhoon_poll;

use crate::{
    unified_event_policy::{b, i, s, slot},
    unified_event_state::Engine,
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Value};
use std::{cell::RefCell, collections::VecDeque};

const MAX_MESSAGE_BYTES: usize = 8 * 1024 * 1024;
const INPUT_LIMIT: usize = 256;
const MAX_WEB_CLOCK: i64 = (1_i64 << 53) - 1;

#[derive(Default)]
struct Session {
    engine: Engine,
    wolfx: wolfx_connection::WolfxConnection,
    detail: wolfx_detail_feed::DetailFeed,
    typhoon_poll: typhoon_poll::Poll,
    ready: bool,
    history_in_flight: Option<HistoryUpload>,
    history_transport_used: bool,
    deferred: VecDeque<(Value, i64)>,
    clock: i64,
    // The actor is the only authority for active event state. This cache just
    // suppresses unchanged snapshots on the Web transport.
    generation: u32,
    active_views_revision: u32,
    active_views: Vec<Value>,
}

const HISTORY_CHUNK_BYTES: usize = 512 * 1024;

struct HistoryUpload {
    expected: usize,
    bytes: Vec<u8>,
}

impl Session {
    fn history_transport(&mut self, op: &str, command: &Value, clock: i64)
        -> Result<Value, &'static str> {
        if self.ready {
            return Err("history transport is only available at startup");
        }
        let mut batches = Vec::new();
        match op {
            "startupHistoryBegin" => {
                if self.history_transport_used || self.history_in_flight.is_some() {
                    return Err("history transport already opened");
                }
                let expected = command["bytes"].as_u64()
                    .and_then(|v| usize::try_from(v).ok()).filter(|v| *v > 0)
                    .ok_or("invalid history byte count")?;
                self.history_in_flight = Some(HistoryUpload {
                    expected, bytes: Vec::new(),
                });
            }
            "startupHistoryAppend" => {
                let mut upload = self.history_in_flight.take()
                    .ok_or("history transport has no upload")?;
                let offset = command["offset"].as_u64()
                    .and_then(|v| usize::try_from(v).ok())
                    .ok_or("invalid history offset")?;
                if offset != upload.bytes.len() {
                    return Err("non-sequential history packet");
                }
                let chunk = s(command, "bytesBase64");
                if chunk.is_empty() || chunk.len() > HISTORY_CHUNK_BYTES.div_ceil(3) * 4 {
                    return Err("invalid history packet size");
                }
                let decoded = STANDARD.decode(chunk)
                    .map_err(|_| "invalid history packet encoding")?;
                if decoded.is_empty() || decoded.len() > HISTORY_CHUNK_BYTES ||
                    decoded.len() > upload.expected - offset
                {
                    return Err("history packet exceeds declared bytes");
                }
                upload.bytes.try_reserve(decoded.len())
                    .map_err(|_| "history allocation failed")?;
                upload.bytes.extend_from_slice(&decoded);
                self.history_in_flight = Some(upload);
            }
            "startupHistoryFinalize" => {
                let upload = self.history_in_flight.take()
                    .ok_or("history transport has no upload")?;
                if upload.bytes.len() != upload.expected {
                    return Err("history upload incomplete");
                }
                let startup = serde_json::from_slice::<Value>(&upload.bytes)
                    .map_err(|_| "invalid history command JSON")?;
                let groups = startup["groups"].as_array().ok_or("missing history groups")?;
                if s(&startup,"op") != "startupHistory" ||
                    !startup["context"].is_object() ||
                    startup["restoredCount"].as_u64().map_or(true, |v| v > groups.len() as u64) ||
                    startup["eventIds"].as_array().map_or(true, |v| v.len()!=groups.len() || v.iter().any(|x| !x.is_string())) ||
                    startup["firstArrivedUs"].as_array().map_or(true, |v| v.len()!=groups.len() || v.iter().any(|x| !x.is_i64())) ||
                    groups.iter().any(|g| g.as_array().map_or(true, |v| v.is_empty() ||
                        v.iter().any(|e| !e.is_object() || e["$token"].as_i64().map_or(true, |t| t<=0))))
                {
                    return Err("invalid complete history command");
                }
                let batch = self.engine.execute(&startup, clock);
                batches.push(self.project_active_views(batch));
                self.history_transport_used = true;
            }
            _ => return Err("unknown history transport command"),
        }
        self.clock = clock;
        Ok(json!({"batches":batches,"nextDeadlineUs":self.deadline()}))
    }
    fn project_active_views(&mut self, mut batch: Value) -> Value {
        let (Some(active), Some(keys)) = (batch["active"].as_array(), batch["keys"].as_array())
        else {
            // Wave-only deadlines must not resend business metadata.
            return batch;
        };
        debug_assert_eq!(active.len(), self.engine.active.len());
        debug_assert_eq!(keys.len(), active.len());
        let rows: Vec<_> = self
            .engine
            .active
            .iter()
            .zip(keys)
            .map(|(event, key)| {
                let token = i(event, "$token");
                debug_assert_eq!(key[0].as_i64(), Some(token));
                json!({
                    "token": token,
                    "key": key[1],
                    "canonical": self.engine.identity.canonical(event),
                    "slot": slot(event),
                    "source": s(event, "source"),
                    "report": s(event, "reportNumText"),
                    "canceled": b(event, "isCanceled")
                })
            })
            .collect();
        if rows != self.active_views {
            self.active_views = rows;
            self.active_views_revision += 1;
            batch["webActiveViews"] = json!({
                "schema": 1,
                "generation": self.generation,
                "revision": self.active_views_revision,
                "rows": self.active_views
            });
        }
        batch
    }
    fn deadline(&self) -> Option<i64> {
        self.engine
            .next_deadline()
            .into_iter()
            .chain(self.wolfx.deadline())
            .chain(self.detail.deadline())
            .min()
    }

    fn run(&mut self, request: &Value) -> Result<Value, &'static str> {
        let kind = s(request, "kind");
        let command = &request["command"];
        match kind {
            "query" => {
                if !command.is_object() || s(command, "op").is_empty() {
                    return Err("missing query operation");
                }
                let result = match s(command, "op") {
                    "candidateTyphoonPoll" => self.typhoon_poll.dispatch(&command["input"])?,
                    "candidateTyphoonFallback" => typhoon_poll::fallback(&command["input"])?,
                    "validateZjTyphoon" => {
                        let phase = match s(command, "phase") {
                            "activity" => 0,
                            "detail" => 1,
                            "track" => 2,
                            _ => return Err("Invalid typhoon validation phase"),
                        };
                        let value =
                            crate::zj_typhoon_catalog::validate(phase, &command["input"])?;
                        json!({"schema": 1, "phase": command["phase"], "value": value})
                    }
                    "wolfxDetailSnapshot" => self.detail.snapshot(i(command, "nowUs")),
                    "wolfxDetailObservedMap" => self
                        .detail
                        .matching_observation(&command["summary"], i(command, "nowUs")),
                    _ => self.engine.query(command),
                };
                Ok(json!({"result": result, "nextDeadlineUs": self.deadline()}))
            }
            "command" | "pulse" => {
                let clock = request["clockUs"].as_i64().ok_or("missing clock")?;
                if clock < self.clock || clock > MAX_WEB_CLOCK {
                    return Err("clock must be monotonic and a safe integer");
                }
                let mut batches = Vec::new();
                let mut socket = Vec::new();
                let mut detail = Vec::new();
                if self.history_in_flight.is_some() &&
                    !matches!(s(command, "op"), "startupHistoryAppend" | "startupHistoryFinalize")
                {
                    return Err("history transport must finish before another command");
                }
                if kind == "pulse" {
                    self.clock = clock;
                    self.wolfx.tick(clock, &mut socket);
                    self.detail.tick(clock, &mut detail);
                    let batch = self.engine.pulse(clock);
                    batches.push(self.project_active_views(batch));
                } else {
                    let op = s(command, "op");
                    if !command.is_object() || op.is_empty() {
                        return Err("missing command operation");
                    }
                    if matches!(op, "startupHistoryBegin" | "startupHistoryAppend" | "startupHistoryFinalize") {
                        return self.history_transport(op, command, clock);
                    }
                    if self.history_transport_used && matches!(op, "startupHistory" | "seedHistory") {
                        return Err("history cannot be replaced after transactional startup");
                    }
                    if op.starts_with("wolfxDetail") {
                        if !self.ready {
                            return Err("Wolfx detail is not ready");
                        }
                        self.clock = clock;
                        let mut raw_inputs = Vec::new();
                        let ack = match op {
                            "wolfxDetailStart" => {
                                self.detail.start(clock, &mut detail);
                                "started"
                            }
                            "wolfxDetailStop" => {
                                self.detail.stop(&mut detail);
                                "stopped"
                            }
                            "wolfxDetailLookup" => {
                                self.detail.lookup(command, clock, &mut detail);
                                "lookup"
                            }
                            "wolfxDetailResponse" => {
                                let ack = self.detail.response(command, clock);
                                if ack == "snapshot" {
                                    // WolfxJmaDetailFeed._now uses the host wall
                                    // clock, not the NTP-adjusted admission clock.
                                    let wall = i(command, "nowUs");
                                    let offset_min = i(&command["context"], "localOffsetMinutes");
                                    for event in self.detail.publish(wall, offset_min) {
                                        let admit = json!({
                                            "op":if event["isJmaLpgm"] == true {"webLpgmInput"} else {"admit"},
                                            "direct":false,"event":&event,"context":command["context"]
                                        });
                                        let batch = self.engine.execute(&admit, clock);
                                        batches.push(self.project_active_views(batch));
                                        raw_inputs.push(event);
                                    }
                                }
                                self.detail.finish_response(&mut detail, ack);
                                ack
                            }
                            _ => return Err("unknown Wolfx detail operation"),
                        };
                        return Ok(json!({
                            "wolfxDetailAck": ack, "wolfxDetail":detail,
                            "rawInputs":raw_inputs, "batches":batches,
                            "nextDeadlineUs":self.deadline()
                        }));
                    }
                    if op == "rawWolfxCwa" || op.starts_with("wolfxSocket") {
                        if !self.ready {
                            return Err("raw source is not ready");
                        }
                        self.clock = clock;
                        let generation = command["generation"].as_u64().unwrap_or(0);
                        let mut ack = json!({"status":"ok"});
                        let mut input = Value::Null;
                        let mut raw_input = |session: &mut Self| -> Result<_, &'static str> {
                            let Some(text) = command["text"].as_str() else {
                                return Ok(json!({"status":"ignored"}));
                            };
                            let token = command["token"]
                                .as_i64()
                                .filter(|v| *v > 0 && *v <= MAX_WEB_CLOCK)
                                .ok_or("invalid raw input token")?;
                            Ok(
                                match wolfx_cwa::project(text, token, op == "wolfxSocketFrame") {
                                    wolfx_cwa::Frame::Ignored => json!({"status":"ignored"}),
                                    wolfx_cwa::Frame::Invalid => json!({"status":"invalid"}),
                                    wolfx_cwa::Frame::Pong(reply) => {
                                        json!({"status":"pong","reply":reply})
                                    }
                                    wolfx_cwa::Frame::Report(event)
                                        if (op == "rawWolfxCwa" && command["enabled"] == true)
                                            || (op == "wolfxSocketFrame"
                                                && command["sourceEnabled"]
                                                    [s(&event, "source")]
                                                    == true) =>
                                    {
                                        let mut admit = json!({
                                            "op": "admit",
                                            "event": &event,
                                            "context": command["context"],
                                        });
                                        if s(&event, "source") == "ceaEew" {
                                            // Full Wolfx raw data stays in UI/history. The
                                            // admission codec forwards sourcePayload.eventId
                                            // only for Jian, never as a Wolfx identity override.
                                            admit["event"]["sourcePayload"] = json!({});
                                        }
                                        let batch = session.engine.execute(&admit, clock);
                                        batches.push(session.project_active_views(batch));
                                        input = event;
                                        json!({"status":"submitted"})
                                    }
                                    wolfx_cwa::Frame::Report(_) => json!({"status":"disabled"}),
                                },
                            )
                        };
                        match op {
                            "wolfxSocketStart" => {
                                if !self.wolfx.start(clock, &mut socket) {
                                    return Err("Wolfx socket already started");
                                }
                            }
                            "wolfxSocketStop" => self.wolfx.stop(&mut socket),
                            "wolfxSocketOpened" => {
                                self.wolfx.opened(generation, clock, &mut socket)
                            }
                            "wolfxSocketFailed" => self.wolfx.failed(generation, &mut socket),
                            "wolfxSocketClosed" => self.wolfx.closed(generation, clock),
                            "wolfxSocketFrame" => {
                                if self.wolfx.packet(generation, &mut socket) {
                                    ack = raw_input(self)?;
                                    if let Some(reply) = ack.get("reply") {
                                        self.wolfx.send(
                                            generation,
                                            &reply.to_string(),
                                            &mut socket,
                                        );
                                    }
                                } else {
                                    ack = json!({"status":"stale"});
                                }
                            }
                            "rawWolfxCwa" => ack = raw_input(self)?,
                            _ => return Err("unknown Wolfx socket command"),
                        }
                        return Ok(json!({
                            "rawWolfxCwaAck":ack, "rawInput":input, "batches":batches,
                            "wolfxSocket":socket, "nextDeadlineUs":self.deadline()
                        }));
                    }
                    if !self.ready && matches!(op, "admit" | "replay" | "savedReplay") {
                        if self.deferred.len() >= INPUT_LIMIT {
                            return Err("command queue is full");
                        }
                        self.deferred.push_back((command.clone(), clock));
                    } else {
                        let batch = self.engine.execute(command, clock);
                        batches.push(self.project_active_views(batch));
                        if op == "ready" {
                            self.ready = true;
                            while let Some((queued, queued_clock)) = self.deferred.pop_front() {
                                let batch = self.engine.execute(&queued, queued_clock);
                                batches.push(self.project_active_views(batch));
                            }
                        }
                    }
                    self.clock = clock;
                }
                Ok(json!({
                    "batches": batches,
                    "wolfxSocket": socket,
                    "wolfxDetail": detail,
                    "nextDeadlineUs": self.deadline()
                }))
            }
            _ => Err("unknown browser request"),
        }
    }
}

#[derive(Default)]
struct Bridge {
    formal: formal_queue::Formal,
    session: Option<Session>,
    generation: u32,
    input: Vec<u8>,
    output: Vec<u8>,
}

impl Bridge {
    fn run(&mut self, request: &Value) -> Result<Value, &'static str> {
        match s(request, "kind") {
            "start" => {
                if self.session.is_some() {
                    return Err("browser runtime already started");
                }
                self.generation = self
                    .generation
                    .checked_add(1)
                    .ok_or("browser runtime generation exhausted")?;
                self.session = Some(Session {
                    generation: self.generation,
                    ..Session::default()
                });
                Ok(json!({"nextDeadlineUs": null, "generation": self.generation}))
            }
            "stop" => {
                let mut closed = self.session.take().ok_or("browser runtime not started")?;
                let mut socket = Vec::new();
                closed.wolfx.stop(&mut socket);
                let mut detail = Vec::new();
                closed.detail.dispose(&mut detail);
                let mut ack = json!({"nextDeadlineUs": null, "generation": closed.generation, "wolfxSocket": socket, "wolfxDetail": detail});
                if let Some(intent) = closed.engine.stop_web_recorder() {
                    ack["recorderIntent"] = intent;
                }
                Ok(ack)
            }
            _ => self
                .session
                .as_mut()
                .ok_or("browser runtime not started")?
                .run(request),
        }
    }
}

thread_local! {
    static BRIDGE: RefCell<Bridge> = RefCell::new(Bridge::default());
}

// The worker copies one UTF-8 JSON request into the reserved region, then calls
// dispatch synchronously. The returned region expires on the next dispatch.
// No allocation/free is delegated to JavaScript and no caller pointer enters Rust.
#[no_mangle]
pub extern "C" fn rq_web_runtime_abi() -> u32 {
    1
}

#[no_mangle]
pub extern "C" fn rq_web_formal_delivery_v1() -> u32 { 1 }

#[no_mangle]
pub extern "C" fn rq_web_formal_pulse_v1(generation:u32, clock:f64) -> *const u8 {
    BRIDGE.with_borrow_mut(|b| b.pulse_fast(generation, clock))
}

#[no_mangle]
pub extern "C" fn rq_web_formal_fast_settle_v1(generation:u32) -> i32 {
    BRIDGE.with_borrow_mut(|b| b.settle_fast(generation))
}

#[no_mangle]
pub extern "C" fn rq_web_runtime_history_transport_v1() -> u32 { 1 }

#[no_mangle]
pub extern "C" fn rq_web_runtime_reserve(len: usize) -> *mut u8 {
    if !(1..=MAX_MESSAGE_BYTES).contains(&len) {
        return std::ptr::null_mut();
    }
    BRIDGE.with_borrow_mut(|bridge| {
        bridge.input.resize(len, 0);
        bridge.input.as_mut_ptr()
    })
}

#[no_mangle]
pub extern "C" fn rq_web_runtime_dispatch() -> *const u8 {
    BRIDGE.with_borrow_mut(|bridge| {
        let result = match serde_json::from_slice::<Value>(&bridge.input) {
            Ok(request) => bridge
                .front(&request)
                .unwrap_or_else(|error| json!({"error": error})),
            Err(_) => json!({"error": "invalid browser request JSON"}),
        };
        bridge.input.clear();
        bridge.output.clear();
        serde_json::to_writer(&mut bridge.output, &result)
            .expect("JSON value serialization to a byte buffer");
        bridge.output.as_ptr()
    })
}

#[no_mangle]
pub extern "C" fn rq_web_runtime_output_len() -> usize {
    BRIDGE.with_borrow(|bridge| bridge.output.len())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unified_event_policy::instant;

    #[test]
    fn real_kumamoto_report_flows_through_browser_actor() {
        let raw: Value = serde_json::from_slice(include_bytes!(
            "../../../test/fixtures/cut13-wave/kumamoto.json"
        ))
        .unwrap();
        let timestamp = |k: &str| raw[k].as_str().unwrap().replace('/', "-").replace(' ', "T");
        let event = json!({
            "$token":1,"isEew":true,"eventId":raw["EventID"],"source":"jmaEew","origin":0,
            "isFinal":raw["isFinal"],"timeZone":9,"titleText":raw["Title"],
            "hasReportSequence":true,"reportNumText":format!("第{}報（最終）",raw["Serial"]),
            "originTime":timestamp("OriginTime"),"reportTime":timestamp("AnnouncedTime"),
            "depth":raw["Depth"],"magnitude":raw["Magunitude"],
            "lat":raw["Latitude"],"lng":raw["Longitude"],"hypocenter":raw["Hypocenter"]
        });
        let now = instant(&event, "reportTime").unwrap();
        let context = json!({"nowUs":now,"sourceNowUs":now,"eewNowUs":now,
            "localOffsetMinutes":480,"nowIso":"2026-10-13T10:28:11"});
        let mut bridge = Bridge::default();
        let mut run = |v: Value| bridge.run(&v).unwrap();
        run(json!({"kind":"start"}));
        run(
            json!({"kind":"command","clockUs":0,"command":{"op":"watchWaves","enabled":true,
            "frameRate":4,"receiver":{"lat":35.68,"lng":139.69}}}),
        );
        let deferred = run(json!({"kind":"command","clockUs":0,
            "command":{"op":"admit","event":event,"context":context}}));
        assert_eq!(deferred["batches"], json!([]));
        let ready = run(json!({"kind":"command","clockUs":0,"command":{"op":"ready"}}));
        assert_eq!(ready["batches"].as_array().unwrap().len(), 2);
        assert_eq!(ready["batches"][1]["eewWaves"]["status"], "pending");
        let pulse = run(json!({"kind":"pulse","clockUs":0}));
        let wave = &pulse["batches"][0]["eewWaves"];
        assert_eq!(wave["status"], "ready");
        assert!(wave["rows"][0]["pRadiusKm"].as_f64().unwrap() > 0.);
        assert_eq!(pulse["nextDeadlineUs"], 250_000);
        run(json!({"kind":"stop"}));
        assert_eq!(
            bridge.run(&json!({"kind":"pulse","clockUs":0})),
            Err("browser runtime not started")
        );
    }

    #[test]
    fn invalid_clock_and_full_pending_queue_do_not_grow_state() {
        let mut session = Session::default();
        let submit = json!({"kind":"command","clockUs":100,"command":{"op":"admit"}});
        for _ in 0..INPUT_LIMIT {
            assert!(session.run(&submit).is_ok());
        }
        assert_eq!(session.run(&submit), Err("command queue is full"));
        assert_eq!(
            session.run(&json!({"kind":"pulse","clockUs":99})),
            Err("clock must be monotonic and a safe integer")
        );
        assert_eq!(session.deferred.len(), INPUT_LIMIT);
    }
}
