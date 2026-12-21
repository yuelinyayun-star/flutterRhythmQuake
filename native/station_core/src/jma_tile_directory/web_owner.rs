//! Browser host supplies HTTP IO, elapsed time and radar local timezone.
#[path = "web_router.rs"]
mod web_router;
use super::{frame, radar_clock_inputs, utc_stamp, Frame};
use serde_json::{json, Value};

const RADAR: &str = "https://www.jma.go.jp/bosai/jmatile/data/nowc/targetTimes_N1.json";
const CLOUD: &str = "https://www.jma.go.jp/bosai/himawari/data/satimg/targetTimes_fd.json";
struct Cycle {
    generation: u64,
    remaining: u64,
    total: u64,
    call: u64,
}
enum Step {
    Http { id: u64, at: u64 },
    Clock { id: u64, bytes: Vec<u8> },
    Retry { at: u64 },
}
pub struct Owner {
    satellite: bool,
    running: bool,
    generation: u64,
    elapsed: u64,
    interval: u64,
    poll: Option<u64>,
    seq: u64,
    cycle: Option<Cycle>,
    step: Option<Step>,
    queued: bool,
    latest: Option<Frame>,
    events: Vec<Value>,
    input: Vec<u8>,
    output: Vec<u8>,
}
impl Owner {
    fn new(satellite: bool) -> Self {
        Self {
            satellite,
            running: false,
            generation: 0,
            elapsed: 0,
            interval: 1,
            poll: None,
            seq: 0,
            cycle: None,
            step: None,
            queued: false,
            latest: None,
            events: Vec::new(),
            input: Vec::new(),
            output: Vec::new(),
        }
    }
    fn emit_frame(&mut self) {
        self.events.push(json!({"type":"frame","frame":self.latest.as_ref().map(|f|json!({"basetime":f.base,"validtime":f.valid,"epochMs":f.epoch}))}));
    }
    fn done(&mut self, call: u64) {
        if call != 0 {
            self.events.push(json!({"type":"done","call":call}));
        }
    }
    fn send(&mut self) {
        self.seq += 1;
        self.step = Some(Step::Http {
            id: self.seq,
            at: self.elapsed.saturating_add(20_000),
        });
        let original=if self.satellite{CLOUD}else{RADAR};
        // Source constants are normalized absolute URIs. Only fixed mapped hosts get a relative proxy path.
        let path=original.strip_prefix("https://www.jma.go.jp").expect("fixed JMA Web catalog URL");
        let routed=web_router::path("www.jma.go.jp",path,"").expect("fixed JMA route");
        let mut headers=serde_json::Map::new();
        if !self.satellite {
            for (k,v) in [("Accept","application/json, text/plain, */*"),("Referer","https://www.jma.go.jp/bosai/nowc/"),("User-Agent","flutterrhythmquake/1.0")] {
                if web_router::keep_header(k){headers.insert(k.to_owned(),json!(v));}
            }
        }
        self.events.push(json!({"type":"get","id":self.seq,"url":original,"browserRequest":{"path":routed,"headers":headers}}));
    }
    fn request(&mut self, attempts: u64, call: u64) {
        if self.cycle.is_some() {
            self.queued = true;
            self.done(call);
            return;
        }
        if !self.running {
            self.done(call);
            return;
        }
        let attempts = if self.satellite { 1 } else { attempts.max(1) };
        self.cycle = Some(Cycle {
            generation: self.generation,
            remaining: attempts,
            total: attempts,
            call,
        });
        self.send();
    }
    fn finish(&mut self, allow_queue: bool) {
        if let Some(old) = self.cycle.take() {
            let rerun = allow_queue && self.queued && self.running;
            self.queued = false;
            self.step = None;
            if rerun {
                self.request(old.total, old.call);
            } else {
                self.done(old.call);
            }
        }
    }
    fn current(&self) -> bool {
        self.running
            && self
                .cycle
                .as_ref()
                .is_some_and(|c| c.generation == self.generation)
    }
    fn accept(&mut self, result: Option<Frame>) {
        if !self.current() {
            self.finish(true);
            return;
        }
        if let Some(frame) = result {
            let changed = self
                .latest
                .as_ref()
                .is_none_or(|old| old.base != frame.base || old.valid != frame.valid);
            let stale = self.satellite
                && self
                    .latest
                    .as_ref()
                    .is_some_and(|old| frame.epoch < old.epoch);
            if !stale && (!self.satellite || changed) {
                self.latest = Some(frame);
                if changed {
                    self.emit_frame();
                }
            }
            self.finish(true);
        } else {
            let Some(c) = self.cycle.as_mut() else {
                return;
            };
            if c.remaining > 1 {
                c.remaining -= 1;
                self.step = Some(Step::Retry {
                    at: self
                        .elapsed
                        .saturating_add((c.total - c.remaining).saturating_mul(2000)),
                });
            } else {
                self.finish(true);
            }
        }
    }
    fn tick(&mut self, now: u64) {
        self.elapsed = self.elapsed.max(now);
        match self.step.as_ref() {
            Some(Step::Http { at, .. }) if *at <= self.elapsed => self.accept(None),
            Some(Step::Retry { at }) if *at <= self.elapsed => {
                // The original Dart radar expires an entire delayed retry loop
                // if the session changed while sleeping, not a fresh request.
                if self.current() {
                    self.send();
                } else {
                    self.finish(false);
                }
            }
            _ => {}
        }
        if let Some(at) = self.poll.filter(|x| *x <= self.elapsed) {
            self.poll = Some(at.saturating_add(
                ((self.elapsed - at) / self.interval + 1).saturating_mul(self.interval),
            ));
            self.request(1, 0);
        }
    }
    fn act(&mut self, v: &Value) {
        self.tick(v["now"].as_u64().unwrap_or(self.elapsed));
        let call = v["call"].as_u64().unwrap_or(0);
        let attempts = v["attempts"].as_u64().unwrap_or(1);
        match v["op"].as_str() {
            Some("start") => {
                if self.running {
                    if !self.satellite && self.latest.is_none() {
                        self.request(attempts, 0);
                    }
                    return;
                }
                self.running = true;
                self.interval = v["interval"].as_u64().unwrap_or(1).max(1);
                self.poll = Some(self.elapsed.saturating_add(self.interval));
                if self.satellite && self.latest.is_some() {
                    self.emit_frame();
                }
                self.request(attempts, 0);
            }
            Some("stop") => {
                self.running = false;
                self.poll = None;
                self.queued = false;
                self.generation += 1;
                if v["clear"].as_bool() == Some(true) && self.latest.take().is_some() {
                    self.emit_frame();
                }
            }
            Some("fetch") => self.request(attempts, call),
            Some("reply") => {
                let Some(Step::Http { id, .. }) = self.step.as_ref() else {
                    return;
                };
                let id = *id;
                if v["id"].as_u64() != Some(id) {
                    return;
                }
                let bytes=v["bytes"].as_array().into_iter().flatten()
                        .filter_map(|x|x.as_u64().and_then(|n|u8::try_from(n).ok())).collect();
                self.reply_bytes(id,v["status"].as_u64().and_then(|n|u32::try_from(n).ok()).unwrap_or(0),bytes);
            }
            Some("clock") => {
                let Some(Step::Clock { id, .. }) = self.step.as_ref() else {
                    return;
                };
                if v["id"].as_u64() != Some(*id) {
                    return;
                }
                let Some(Step::Clock { bytes, .. }) = self.step.take() else {
                    return;
                };
                let clock = &v["epochs"];
                let result = frame(&bytes, false, |key, _| {
                    clock.get(key).and_then(Value::as_i64)
                });
                self.accept(result);
            }
            _ => {}
        }
    }
    fn reply_bytes(&mut self,id:u64,status:u32,bytes:Vec<u8>){
        if !matches!(self.step,Some(Step::Http{id:pending,..}) if id==pending){return}
        if !self.current()||status!=200 {self.accept(None);return}
        if self.satellite{self.accept(frame(&bytes,true,utc_stamp));return}
        let Some(inputs)=radar_clock_inputs(&bytes) else {self.accept(None);return;};
        self.step=Some(Step::Clock{id,bytes});
        self.events.push(json!({"type":"clock","id":id,"values":inputs}));
    }
    fn publish(&mut self)->*const u8{
        self.output=serde_json::to_vec(&json!({"events":std::mem::take(&mut self.events),"deadline":self.deadline()})).unwrap_or_default();
        self.output.as_ptr()
    }
    fn deadline(&self) -> Option<u64> {
        let step = match self.step {
            Some(Step::Http { at, .. } | Step::Retry { at }) => Some(at),
            _ => None,
        };
        step.into_iter().chain(self.poll).min()
    }
}
#[no_mangle]
pub extern "C" fn rq_jma_web_directory_open(satellite: u32) -> *mut Owner {
    Box::into_raw(Box::new(Owner::new(satellite != 0)))
}
#[no_mangle]
pub unsafe extern "C" fn rq_jma_web_directory_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_jma_web_directory_reserve(h: *mut Owner, n: usize) -> *mut u8 {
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
pub unsafe extern "C" fn rq_jma_web_directory_dispatch(h: *mut Owner) -> *const u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null();
    };
    let Ok(c) = serde_json::from_slice::<Value>(&h.input) else {
        return std::ptr::null();
    };
    h.act(&c);
    h.publish()
}
#[no_mangle]
pub unsafe extern "C" fn rq_jma_web_directory_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.output.len())
}

/// Browser has written the response bytes into the same reserve buffer; no JSON byte-list expansion.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_web_directory_reply_bytes(h:*mut Owner,id:f64,status:u32,now:f64)->*const u8{
    let Some(h)=(unsafe{h.as_mut()}) else{return std::ptr::null()};
    if !now.is_finite() || now<0.0 || !id.is_finite() || id<0.0 || id.fract()!=0.0 {return std::ptr::null()}
    h.tick(now as u64);
    let raw=std::mem::take(&mut h.input);
    h.reply_bytes(id as u64,status,raw);
    h.publish()
}
