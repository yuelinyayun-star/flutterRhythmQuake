//! Realtime Web Zhejiang LeastCloud owner. The FAN type name is historical.
use super::parse;
use serde_json::{json, Value};
const URL: &str = "https://typhoon.slt.zj.gov.cn/Api/LeastCloud/?type=30";
struct Cycle {
    generation: u64,
    left: u64,
    total: u64,
    call: u64,
}
enum Step {
    Http { id: u64, deadline: u64 },
    HostFrame { id: u64 },
    Retry { deadline: u64 },
}
#[derive(Default)]
pub struct Owner {
    current: u64,
    running: bool,
    epoch: u64,
    interval: u64,
    poll: Option<u64>,
    serial: u64,
    queued: bool,
    cycle: Option<Cycle>,
    step: Option<Step>,
    latest: bool,
    events: Vec<Value>,
    input: Vec<u8>,
    output: Vec<u8>,
}
impl Owner {
    fn current(&self) -> bool {
        self.running
            && self
                .cycle
                .as_ref()
                .is_some_and(|c| c.generation == self.epoch)
    }
    fn done(&mut self, call: u64) {
        if call != 0 {
            self.events.push(json!({"type":"done","call":call}));
        }
    }
    fn get(&mut self) {
        self.serial += 1;
        self.step = Some(Step::Http {
            id: self.serial,
            deadline: self.current.saturating_add(20_000),
        });
        self.events
            .push(json!({"type":"get","id":self.serial,"url":URL}));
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
        let total = attempts.max(1);
        self.cycle = Some(Cycle {
            generation: self.epoch,
            left: total,
            total,
            call,
        });
        self.get();
    }
    fn finish(&mut self, rerun_allowed: bool) {
        if let Some(old) = self.cycle.take() {
            let rerun = rerun_allowed && self.queued && self.running;
            self.queued = false;
            self.step = None;
            if rerun {
                self.request(old.total, old.call);
            } else {
                self.done(old.call);
            }
        }
    }
    fn fail(&mut self) {
        if !self.current() {
            self.finish(true);
            return;
        }
        let Some(c) = self.cycle.as_mut() else {
            return;
        };
        if c.left > 1 {
            c.left -= 1;
            self.step = Some(Step::Retry {
                deadline: self
                    .current
                    .saturating_add((c.total - c.left).saturating_mul(2000)),
            });
        } else {
            self.finish(true);
        }
    }
    fn tick(&mut self, now: u64) {
        self.current = self.current.max(now);
        match self.step.as_ref() {
            Some(Step::Http { deadline, .. }) if *deadline <= self.current => self.fail(),
            Some(Step::Retry { deadline }) if *deadline <= self.current => {
                if self.current() {
                    self.get();
                } else {
                    self.finish(false);
                }
            }
            _ => {}
        }
        if let Some(at) = self.poll.filter(|&at| at <= self.current) {
            self.poll = Some(at.saturating_add(
                ((self.current - at) / self.interval + 1).saturating_mul(self.interval),
            ));
            self.request(1, 0);
        }
    }
    fn act(&mut self, v: &Value, body: &[u8]) {
        self.tick(v["now"].as_u64().unwrap_or(self.current));
        let attempts = v["attempts"].as_u64().unwrap_or(1);
        let call = v["call"].as_u64().unwrap_or(0);
        let id = v["id"].as_u64().unwrap_or(0);
        match v["op"].as_str() {
            Some("start") => {
                if self.running {
                    if !self.latest {
                        self.request(attempts, 0);
                    }
                    return;
                }
                self.running = true;
                self.interval = v["interval"].as_u64().unwrap_or(1).max(1);
                self.poll = Some(self.current.saturating_add(self.interval));
                self.request(attempts, 0);
            }
            Some("stop") => {
                self.running = false;
                self.epoch += 1;
                self.poll = None;
                self.queued = false;
                if v["clear"].as_bool() == Some(true) && std::mem::take(&mut self.latest) {
                    self.events.push(json!({"type":"clear"}));
                }
            }
            Some("fetch") => self.request(attempts, call),
            Some("reply") => {
                if !matches!(self.step.as_ref(),Some(Step::Http{id:expected,..})if *expected==id) {
                    return;
                }
                if !self.current() || v["status"].as_u64() != Some(200) {
                    self.fail();
                    return;
                }
                let bytes = body.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(body);
                let Some(row) = serde_json::from_slice::<Value>(bytes).ok().and_then(parse) else {
                    self.fail();
                    return;
                };
                self.step = Some(Step::HostFrame { id });
                self.events.push(json!({"type":"frame","id":id,"row":row}));
            }
            Some("projected") => {
                if !matches!(self.step.as_ref(),Some(Step::HostFrame{id:expected})if *expected==id)
                {
                    return;
                }
                if !self.current() || v["ok"].as_bool() != Some(true) {
                    self.fail();
                    return;
                }
                self.latest = true;
                self.events.push(json!({"type":"publish","id":id}));
                self.finish(true);
            }
            _ => {}
        }
    }
    fn deadline(&self) -> Option<u64> {
        let step = match self.step.as_ref() {
            Some(Step::Http { deadline, .. } | Step::Retry { deadline }) => Some(*deadline),
            _ => None,
        };
        step.into_iter().chain(self.poll).min()
    }
}
#[no_mangle]
pub extern "C" fn rq_fan_web_cloud_open() -> *mut Owner {
    Box::into_raw(Box::new(Owner::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_fan_web_cloud_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_fan_web_cloud_reserve(h: *mut Owner, n: usize) -> *mut u8 {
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
pub unsafe extern "C" fn rq_fan_web_cloud_dispatch(h: *mut Owner, head: usize) -> *const u8 {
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
    h.output = serde_json::to_vec(
        &json!({"events":std::mem::take(&mut h.events),"deadline":h.deadline()}),
    )
    .unwrap_or_default();
    h.output.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_fan_web_cloud_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.output.len())
}
