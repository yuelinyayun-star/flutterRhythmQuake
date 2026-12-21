//! CMA map-wide directory and viewport prefetch; independent of local station selection.
use super::{parse_directory, parse_observation, Station};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};

enum Pending {
    Directory(u64),
    Observation(String),
}
#[derive(Default)]
pub struct Owner {
    current: u64,
    serial: u64,
    queue: VecDeque<String>,
    pending: BTreeMap<u64, Pending>,
    pending_batch: usize,
    next_batch: Option<u64>,
    flush: Option<u64>,
    buffer: Vec<(String, Value)>,
    events: Vec<Value>,
    input: Vec<u8>,
    output: Vec<u8>,
}
impl Owner {
    fn get(&mut self, url: String, pending: Pending, seconds: u32) {
        self.serial += 1;
        let dir = matches!(&pending, Pending::Directory(_));
        let call = if let Pending::Directory(call) = &pending {
            *call
        } else {
            0
        };
        self.events.push(json!({"type":"get","id":self.serial,"url":url,"directory":dir,"call":call,"seconds":seconds}));
        self.pending.insert(self.serial, pending);
    }
    fn batch(&mut self) {
        if self.pending_batch != 0 || self.next_batch.is_some() {
            return;
        }
        let mut ids = Vec::new();
        while ids.len() < 4 {
            let Some(id) = self.queue.pop_front() else {
                break;
            };
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
        self.pending_batch = ids.len();
        for id in ids {
            self.get(
                format!("https://weather.cma.cn/api/now/{id}"),
                Pending::Observation(id),
                8,
            );
        }
    }
    fn enqueue(&mut self, ids: &Value, observed: &Value, wall: i64) {
        let mut added = vec![];
        for id in ids
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::trim)
        {
            if id.is_empty()
                || observed
                    .get(id)
                    .and_then(Value::as_i64)
                    .is_some_and(|t| wall.saturating_sub(t) < 300_000_000)
                || self.queue.iter().any(|s| s == id)
                || self
                    .pending
                    .values()
                    .any(|p| matches!(p,Pending::Observation(s) if s==id))
            {
                continue;
            }
            added.push(id.to_owned());
        }
        for id in added.into_iter().rev() {
            self.queue.push_front(id);
        }
        self.batch();
    }
    fn tick(&mut self, now: u64) {
        self.current = self.current.max(now);
        if self.flush.is_some_and(|t| t <= self.current) {
            self.flush = None;
            if !self.buffer.is_empty() {
                self.events
                    .push(json!({"type":"observations","value":std::mem::take(&mut self.buffer)}));
            }
        }
        if self.next_batch.is_some_and(|t| t <= self.current) {
            self.next_batch = None;
            self.batch();
        }
    }
    fn reply(&mut self, token: u64, status: u64, body: &[u8]) {
        let Some(request) = self.pending.remove(&token) else {
            return;
        };
        match request {
            Pending::Directory(call) => {
                if status == 200 {
                    let (summaries, _) = parse_directory(body, 0.0, 0.0);
                    if !summaries.is_empty() {
                        let rain: Vec<_> = summaries
                            .iter()
                            .filter_map(|s| {
                                let w = s["weather"].as_str()?.trim();
                                if w.contains('雨') || w.contains('雪') || w.contains('雹') {
                                    s["id"].as_str()
                                } else {
                                    None
                                }
                            })
                            .take(40)
                            .collect();
                        self.events
                            .push(json!({"type":"directory","value":&summaries,"rain":rain}));
                    }
                }
                self.events.push(json!({"type":"done","call":call}));
            }
            Pending::Observation(id) => {
                if status == 200 {
                    let station = Station {
                        id: id.clone(),
                        name: String::new(),
                        latitude: 0.0,
                        longitude: 0.0,
                    };
                    if let Some(value) = parse_observation(body, &station) {
                        if let Some((_, existing)) =
                            self.buffer.iter_mut().find(|(key, _)| *key == id)
                        {
                            *existing = value;
                        } else {
                            self.buffer.push((id, value));
                        }
                        self.flush = Some(self.current.saturating_add(250));
                    }
                }
                self.pending_batch -= 1;
                if self.pending_batch == 0 {
                    self.next_batch = Some(self.current.saturating_add(25));
                }
            }
        }
    }
    fn act(&mut self, v: &Value, body: &[u8]) {
        self.tick(v["now"].as_u64().unwrap_or(self.current));
        let wall = v["wall"].as_i64().unwrap_or(0);
        match v["op"].as_str() {
            Some("directory") => {
                let call = v["call"].as_u64().unwrap_or(0);
                let fresh = v["fetched"]
                    .as_i64()
                    .is_some_and(|t| wall.saturating_sub(t) < 600_000_000);
                if v["force"] != true && v["has"] == true && fresh {
                    self.events.push(json!({"type":"done","call":call}));
                } else {
                    self.get(
                        "https://weather.cma.cn/api/map/weather/1".into(),
                        Pending::Directory(call),
                        20,
                    );
                }
            }
            Some("enqueue") => self.enqueue(&v["ids"], &v["observed"], wall),
            Some("reply") => self.reply(
                v["id"].as_u64().unwrap_or(0),
                v["status"].as_u64().unwrap_or(0),
                body,
            ),
            _ => {}
        }
    }
}
#[no_mangle]
pub extern "C" fn rq_cma_station_map_open() -> *mut Owner {
    Box::into_raw(Box::new(Owner::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_cma_station_map_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_cma_station_map_reserve(h: *mut Owner, n: usize) -> *mut u8 {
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
pub unsafe extern "C" fn rq_cma_station_map_dispatch(h: *mut Owner, head: usize) -> *const u8 {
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
    let deadline = h.flush.into_iter().chain(h.next_batch).min();
    h.output =
        serde_json::to_vec(&json!({"events":std::mem::take(&mut h.events),"deadline":deadline}))
            .unwrap_or_default();
    h.output.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_cma_station_map_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.output.len())
}
