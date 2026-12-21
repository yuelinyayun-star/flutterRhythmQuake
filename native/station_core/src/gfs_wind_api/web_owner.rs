//! Web Open-Meteo → Jian request arbitration around the established wind API.
use super::{jian, run, sample};
use crate::unified_event_policy::fixed;
use serde_json::{json, Value};
use std::collections::BTreeMap;

struct GridRequest {
    points: Value,
}
enum Phase {
    Open(GridRequest),
    OpenClock(GridRequest, Value),
    Jian,
    JianClock(Value),
}
struct Field {
    raw: Value,
    time: i64,
    wall: i64,
}
#[derive(Default)]
pub struct Owner {
    serial: u64,
    active: BTreeMap<u64, Phase>,
    requests: BTreeMap<u64, u64>, // Open-phase token -> UI call
    jian_waiters: Vec<(u64, GridRequest)>,
    jian_pending: bool,
    field: Option<Field>,
    events: Vec<Value>,
    input: Vec<u8>,
    output: Vec<u8>,
}
impl Owner {
    fn token(&mut self, phase: Phase) -> u64 {
        self.serial += 1;
        self.active.insert(self.serial, phase);
        self.serial
    }
    fn error(&mut self, call: u64, message: &str) {
        self.events
            .push(json!({"type":"error","call":call,"message":message}));
    }
    fn data(&mut self, call: u64, time: i64, vectors: &Value) {
        self.events
            .push(json!({"type":"grid","call":call,"time":time,"vectors":vectors}));
    }
    fn fetch(&mut self, call: u64, bounds: &Value) {
        let Ok(points) = run(1, bounds.clone()) else {
            self.error(call, "Invalid wind bounds");
            return;
        };
        let Some(rows) = points.as_array() else {
            self.error(call, "Invalid wind bounds");
            return;
        };
        let fixed_axis = |idx: usize| {
            rows.iter()
                .map(|p| p[idx].as_f64().map(|v| fixed(v, 3)))
                .collect::<Option<Vec<_>>>()
                .map(|s| s.join(","))
        };
        let (Some(lat), Some(lon)) = (fixed_axis(0), fixed_axis(2)) else {
            self.error(call, "Invalid wind bounds");
            return;
        };
        let token = self.token(Phase::Open(GridRequest { points }));
        self.requests.insert(token, call);
        self.events
            .push(json!({"type":"get","source":"open","id":token,
       "host":"api.open-meteo.com","path":"/v1/gfs",
       "query":{"latitude":lat,"longitude":lon,"current":"wind_speed_10m,wind_direction_10m",
                 "models":"gfs_global","wind_speed_unit":"ms","timezone":"GMT"}}));
    }
    fn complete_jian(&mut self, call: u64, grid: GridRequest, field: Field) -> Field {
        if let Ok((u, v)) = jian(&field.raw, true) {
            let vectors = grid
                .points
                .as_array()
                .into_iter()
                .flatten()
                .map(|p| {
                    sample(
                        u,
                        v,
                        p[0].as_f64().unwrap_or(f64::NAN),
                        p[1].as_f64().unwrap_or(f64::NAN),
                    )
                })
                .collect::<Vec<_>>();
            if vectors.iter().any(Option::is_some) {
                self.data(call, field.time, &json!(vectors));
            } else {
                self.error(call, "Jian wind grid has no usable vectors");
            }
        } else {
            self.error(call, "Invalid Jian wind grid metadata");
        }
        field
    }
    fn request_jian(&mut self, call: u64, grid: GridRequest, wall: i64) {
        if let Some(field) = self.field.take() {
            if run(6, json!(wall.saturating_sub(field.wall))).ok() == Some(Value::Bool(true)) {
                self.field = Some(self.complete_jian(call, grid, field));
                return;
            }
            self.field = Some(field);
        }
        self.jian_waiters.push((call, grid));
        if self.jian_pending {
            return;
        }
        self.jian_pending = true;
        let token = self.token(Phase::Jian);
        self.events
            .push(json!({"type":"get","source":"jian","id":token,
        "host":"api.sismotide.top","path":"/get/wind.php","query":{}}));
    }
    fn finish_jian_error(&mut self, message: &str) {
        self.jian_pending = false;
        for (call, _) in std::mem::take(&mut self.jian_waiters) {
            self.error(call, message);
        }
    }
    fn reply(&mut self, token: u64, status: Option<u64>, body: &[u8], wall: i64) {
        let Some(s) = self.active.remove(&token) else {
            return;
        };
        let parse = || {
            serde_json::from_slice::<Value>(body.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(body))
                .ok()
        };
        match s {
            Phase::Open(grid) => {
                let Some(call) = self.requests.remove(&token) else {
                    return;
                };
                if status == Some(200) {
                    if let Some(parsed) = parse().and_then(|v| run(2, v).ok()) {
                        let values: Vec<&Value> = parsed
                            .as_array()
                            .into_iter()
                            .flatten()
                            .map(|row| &row[0])
                            .collect();
                        self.events.push(
                            json!({"type":"clock","source":"open","id":token,"values":values}),
                        );
                        self.active.insert(token, Phase::OpenClock(grid, parsed));
                        self.requests.insert(token, call);
                        return;
                    }
                }
                self.request_jian(call, grid, wall);
            }
            Phase::Jian => {
                if status != Some(200) {
                    let message = status.map_or_else(
                        || "Jian wind transport failed".into(),
                        |s| format!("Jian wind request failed: HTTP {s}"),
                    );
                    if status.is_none() {
                        self.jian_pending = false;
                        for (call, _) in std::mem::take(&mut self.jian_waiters) {
                            self.events.push(json!({"type":"error","call":call,"message":message,"transport":token}));
                        }
                    } else {
                        self.finish_jian_error(&message);
                    }
                    return;
                }
                let Some(raw) = parse() else {
                    self.finish_jian_error("Invalid Jian wind response");
                    return;
                };
                self.events.push(
                    json!({"type":"clock","source":"jian","id":token,"values":[raw["time"]]}),
                );
                self.active.insert(token, Phase::JianClock(raw));
            }
            _ => {
                self.active.insert(token, s);
            }
        }
    }
    fn clock(&mut self, token: u64, parsed: &Value, wall: i64) {
        let Some(s) = self.active.remove(&token) else {
            return;
        };
        match s {
            Phase::OpenClock(grid, raw) => {
                let Some(call) = self.requests.remove(&token) else {
                    return;
                };
                let vectors = raw
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|r| r[1].clone())
                    .collect::<Vec<_>>();
                if let Some(time) = run(5, parsed.clone())
                    .ok()
                    .and_then(|x| x.as_i64())
                    .filter(|_| vectors.iter().any(|x| !x.is_null()))
                {
                    self.data(call, time, &json!(vectors));
                } else {
                    self.request_jian(call, grid, wall);
                }
            }
            Phase::JianClock(raw) => {
                let parsed_time = parsed[0].as_i64();
                if let Err(e) = run(3, json!([&raw, parsed_time.is_some()])) {
                    self.finish_jian_error(e);
                    return;
                }
                let Some(time) = parsed_time else {
                    self.finish_jian_error("Invalid Jian wind grid metadata");
                    return;
                };
                self.jian_pending = false;
                let mut field = Field { raw, time, wall };
                for (call, grid) in std::mem::take(&mut self.jian_waiters) {
                    field = self.complete_jian(call, grid, field);
                }
                self.field = Some(field);
            }
            _ => {
                self.active.insert(token, s);
            }
        }
    }
    fn act(&mut self, c: &Value, body: &[u8]) {
        let token = c["id"].as_u64().unwrap_or(0);
        let wall = c["wall"].as_i64().unwrap_or(0);
        match c["op"].as_str() {
            Some("fetch") => self.fetch(c["call"].as_u64().unwrap_or(0), &c["bounds"]),
            Some("reply") => self.reply(token, c["status"].as_u64(), body, wall),
            Some("clock") => self.clock(token, &c["times"], wall),
            Some("clear") => self.field = None,
            _ => {}
        }
    }
}
#[no_mangle]
pub extern "C" fn rq_gfs_web_owner_open() -> *mut Owner {
    Box::into_raw(Box::new(Owner::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_gfs_web_owner_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_gfs_web_owner_reserve(h: *mut Owner, n: usize) -> *mut u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null_mut();
    };
    h.input.clear();
    if h.input.try_reserve_exact(n).is_err() {
        return std::ptr::null_mut();
    }
    h.input.resize(n, 0);
    h.input.as_mut_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_gfs_web_owner_dispatch(h: *mut Owner, head: usize) -> *const u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null();
    };
    let input = std::mem::take(&mut h.input);
    let Some((header, body)) = input.split_at_checked(head) else {
        return std::ptr::null();
    };
    let Ok(c) = serde_json::from_slice::<Value>(header) else {
        return std::ptr::null();
    };
    h.act(&c, body);
    h.output = serde_json::to_vec(&std::mem::take(&mut h.events)).unwrap_or_default();
    h.output.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_gfs_web_owner_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.output.len())
}
