//! Browser transport adaptation of the alert snapshot runtime.
use super::*;
use serde_json::json;
use std::collections::VecDeque;
struct State {
    runtime: AlertSnapshotRuntime,
    active: Option<(Request, u64)>, // one network/decode token and its optional manual waiter
    decode: Option<DecodeJob>,
    output: VecDeque<Vec<u8>>,
    now: Clock,
    manual: bool,
}
impl State {
    fn emit(&mut self, value: Value) {
        self.output.push_back(serde_json::to_vec(&value).unwrap());
    }

    fn loading(&mut self, value: bool) {
        self.emit(json!({"type": "loading", "value": value}));
    }

    fn running(&mut self) {
        self.emit(json!({"type": "running", "value": self.runtime.is_running()}));
    }

    fn fetched_at(&mut self) {
        self.emit(json!({"type": "fetchedAt", "value": self.runtime.last_fetch_ms()}));
    }

    fn publish(&mut self) {
        let alerts: Vec<_> = self.runtime.snapshot().iter().map(wire_alert).collect();
        self.emit(json!({"type": "snapshot", "value": alerts}));
    }

    fn done(&mut self, call: u64) {
        if call != 0 {
            self.emit(json!({"type": "done", "call": call}));
        }
    }

    fn end(&mut self) {
        if let Some((_, call)) = self.active.take() {
            self.loading(false);
            self.done(call);
        }
    }

    fn effect(&mut self, fetch: Fetch, call: u64) {
        match fetch {
            Fetch::Get(request) => {
                self.active = Some((request, call));
                self.loading(true);
                self.emit(json!({"type":"get","serial":request.serial}));
            }
            Fetch::Cached { published } => {
                if published {
                    self.publish();
                }
                self.fetched_at();
                self.done(call);
            }
            Fetch::InFlight | Fetch::AlreadyRunning => self.done(call),
        }
    }

    fn tick(&mut self, now: Clock) {
        let wake = self.runtime.advance(now);
        if wake.http_timed_out {
            self.end();
        }
        if let Some(fetch) = wake.poll {
            self.effect(fetch, 0);
        }
    }

    fn due(&mut self) {
        let now = self.now;
        while let Some(at) = self
            .runtime
            .next_deadline_ms()
            .filter(|at| *at <= now.elapsed_ms)
        {
            // Test clocks deliver each logically scheduled callback separately;
            // live native wake-ups let owner coalesce missed periodic ticks.
            self.tick(match self.manual {
                true => Clock {
                    elapsed_ms: at,
                    ..now
                },
                false => now,
            });
        }
    }

    fn reply(&mut self, serial: u64, status: Option<u16>, bytes: Vec<u8>) {
        let Some((request, _)) = self.active else {
            return;
        };
        if request.serial != serial || !matches!(self.runtime.pending, Some(Pending::Http(_, _))) {
            return;
        }
        let before = self.runtime.last_fetch_ms();
        let now = self.now;
        self.decode = self.runtime.receive(request, status, bytes, now.wall_ms);
        if !self.runtime.is_loading() {
            if self.runtime.last_fetch_ms() != before {
                self.fetched_at();
            }
            self.end();
        }
    }

    fn complete(&mut self, decoded: Decoded) {
        let before = self.runtime.last_fetch_ms();
        let now = self.now;
        if self.runtime.complete(decoded, now.wall_ms) {
            self.publish();
        }
        if self.runtime.last_fetch_ms() != before {
            self.fetched_at();
        }
        self.end();
    }
}

fn coordinate(value: f64) -> Value {
    if value.is_nan() {
        Value::String("NaN".into())
    } else if value.is_infinite() {
        Value::String(
            if value.is_sign_negative() {
                "-Infinity"
            } else {
                "Infinity"
            }
            .into(),
        )
    } else {
        json!(value)
    }
}
fn point(value: &[f64; 2]) -> [Value; 2] {
    [coordinate(value[0]), coordinate(value[1])]
}
fn wire_alert(alert: &Alert) -> Value {
    json!({
        "id": alert.id, "aid": alert.aid, "fileId": alert.file_id,
        "areaName": alert.area_name, "title": alert.title, "center": point(&alert.center),
        "signalType": alert.signal_type, "signalLevel": alert.signal_level,
        "typeCode": alert.type_code, "levelCode": alert.level_code,
        "polygons": alert.polygons.iter()
            .map(|ring| ring.iter().map(point).collect::<Vec<_>>()).collect::<Vec<_>>(),
    })
}

pub struct Handle {
    state: State,
    input: Vec<u8>,
    delivery: Vec<u8>,
}

#[no_mangle]
pub extern "C" fn rq_weather_alert_map_wasm_open(manual: u32) -> *mut Handle {
    Box::into_raw(Box::new(Handle {
        state: State {
            runtime: AlertSnapshotRuntime::default(),
            active: None,
            decode: None,
            output: VecDeque::new(),
            now: Clock {
                elapsed_ms: 0,
                wall_ms: 0,
            },
            manual: manual != 0,
        },
        input: Vec::new(),
        delivery: Vec::new(),
    }))
}

fn clock(state: &mut State, elapsed: f64, wall: f64) -> bool {
    if !elapsed.is_finite()
        || elapsed < 0.0
        || !wall.is_finite()
        || (elapsed as u64) < state.now.elapsed_ms
    {
        return false;
    }
    state.now = Clock {
        elapsed_ms: elapsed as u64,
        wall_ms: wall as i64,
    };
    state.due();
    true
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_control(
    handle: *mut Handle,
    op: u32,
    arg: f64,
    tag: f64,
    elapsed: f64,
    wall_ms: f64,
) -> u32 {
    let Some(handle) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    let state = &mut handle.state;
    if !clock(state, elapsed, wall_ms) {
        return 0;
    }
    let arg = arg as u64;
    let tag = tag as u64;
    let now = state.now;
    match op {
        1 => {
            let was_running = state.runtime.is_running();
            let fetch = if arg == POLL_MS {
                state.runtime.start(now)
            } else {
                state
                    .runtime
                    .start_with_interval(now, NonZeroU64::new(arg.max(1)).unwrap())
            };
            if !was_running {
                state.running();
            }
            state.effect(fetch, 0);
        }
        2 => {
            if state.runtime.is_running() {
                state.runtime.stop();
                state.running();
            }
        }
        3 => {
            let fetch = state.runtime.fetch(arg != 0, now);
            state.effect(fetch, tag);
        }
        4 => {}
        5 => {
            let fresh = state
                .runtime
                .cached
                .as_ref()
                .is_some_and(|(_, fetched)| now.wall_ms.saturating_sub(*fetched) < TTL_MS);
            return if fresh { 2 } else { 1 };
        }
        6 => {
            if let Some(job) = state.decode.take() {
                state.complete(job.decode());
            }
        }
        _ => return 0,
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_reply(
    handle: *mut Handle,
    serial: f64,
    status: u32,
    elapsed: f64,
    wall: f64,
) -> u32 {
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    if !clock(&mut h.state, elapsed, wall) {
        return 0;
    }
    let code = u16::try_from(status).ok().filter(|&s| s != 0);
    h.state
        .reply(serial as u64, code, std::mem::take(&mut h.input));
    if h.state.decode.is_some() {
        h.state.emit(json!({"type":"decode"}));
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_reserve(
    handle: *mut Handle,
    len: usize,
) -> *mut u8 {
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null_mut();
    };
    h.input.clear();
    if h.input.try_reserve_exact(len).is_err() {
        return std::ptr::null_mut();
    }
    h.input.resize(len, 0);
    h.input.as_mut_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_take(handle: *mut Handle) -> *const u8 {
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null();
    };
    let Some(next) = h.state.output.pop_front() else {
        return std::ptr::null();
    };
    h.delivery = next;
    h.delivery.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_output_len(handle: *const Handle) -> usize {
    unsafe { handle.as_ref() }.map_or(0, |h| h.delivery.len())
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_delay(handle: *const Handle) -> f64 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        return -1.0;
    };
    if h.state.manual {
        return -1.0;
    }
    h.state
        .runtime
        .next_deadline_ms()
        .map_or(-1.0, |d| d as f64)
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_map_wasm_close(handle: *mut Handle) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}
