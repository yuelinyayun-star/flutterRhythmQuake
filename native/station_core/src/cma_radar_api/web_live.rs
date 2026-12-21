//! Browser realtime CMA radar/rain actor; image decoding/presentation stays host.
use super::check;
use serde_json::{json, Value};
const BASE: &str = "https://d1.weather.com.cn/radar_channel/";
struct Cycle {
    gen: u64,
    left: u64,
    total: u64,
    call: u64,
}
#[derive(Clone)]
struct Entry {
    time: i64,
    file: String,
}
enum Step {
    List {
        token: u64,
        deadline: u64,
    },
    Image {
        token: u64,
        deadline: u64,
        entry: Entry,
    },
    Decode {
        token: u64,
        entry: Entry,
    },
    Retry {
        deadline: u64,
    },
}
pub struct Owner {
    rain: bool,
    started: bool,
    wall: i64,
    now: u64,
    epoch: u64,
    token: u64,
    interval: u64,
    poll: Option<u64>,
    queued: bool,
    cycle: Option<Cycle>,
    step: Option<Step>,
    latest: Option<Entry>,
    events: Vec<Value>,
    input: Vec<u8>,
    output: Vec<u8>,
}
impl Owner {
    fn new(rain: bool) -> Self {
        Self {
            rain,
            started: false,
            wall: 0,
            now: 0,
            epoch: 0,
            token: 0,
            interval: 1,
            poll: None,
            queued: false,
            cycle: None,
            step: None,
            latest: None,
            events: Vec::new(),
            input: Vec::new(),
            output: Vec::new(),
        }
    }
    fn next(&mut self) -> (u64, u64) {
        self.token += 1;
        (self.token, self.now.saturating_add(20_000))
    }
    fn current(&self) -> bool {
        self.started && self.cycle.as_ref().is_some_and(|c| c.gen == self.epoch)
    }
    fn done(&mut self, call: u64) {
        if call != 0 {
            self.events.push(json!({"type":"done","call":call}));
        }
    }
    fn get_list(&mut self) {
        let (token, deadline) = self.next();
        self.step = Some(Step::List { token, deadline });
        let (path, callback) = if self.rain {
            ("prec1h/rainList.json", "getPreObs1h")
        } else {
            ("radar/json/radar_list.json", "readRadarList")
        };
        self.events.push(json!({"type":"get","id":token,"url":format!("{BASE}{path}?callback={callback}&_={}",self.wall)}));
    }
    fn request(&mut self, attempts: u64, call: u64) {
        if self.cycle.is_some() {
            self.queued = true;
            self.done(call);
            return;
        }
        if !self.started {
            self.done(call);
            return;
        }
        let total = attempts.max(1);
        self.cycle = Some(Cycle {
            gen: self.epoch,
            left: total,
            total,
            call,
        });
        self.get_list();
    }
    fn finish(&mut self) {
        if let Some(old) = self.cycle.take() {
            let run = self.started && self.queued;
            self.step = None;
            self.queued = false;
            if run {
                self.request(old.total, old.call);
            } else {
                self.done(old.call);
            }
        }
    }
    fn fail(&mut self) {
        if !self.current() {
            self.finish();
            return;
        }
        let Some(c) = self.cycle.as_mut() else {
            return;
        };
        if c.left > 1 {
            c.left -= 1;
            self.step = Some(Step::Retry {
                deadline: self
                    .now
                    .saturating_add((c.total - c.left).saturating_mul(2000)),
            });
        } else {
            self.finish();
        }
    }
    fn tick(&mut self, now: u64, wall: i64) {
        self.now = self.now.max(now);
        self.wall = wall;
        match self.step.as_ref() {
            Some(Step::List { deadline, .. } | Step::Image { deadline, .. })
                if *deadline <= self.now =>
            {
                self.fail()
            }
            Some(Step::Retry { deadline }) if *deadline <= self.now => {
                if self.current() {
                    self.get_list();
                } else {
                    self.finish();
                }
            }
            _ => {}
        }
        if let Some(at) = self.poll.filter(|&at| at <= self.now) {
            self.poll = Some(at.saturating_add(
                ((self.now - at) / self.interval + 1).saturating_mul(self.interval),
            ));
            self.request(1, 0);
        }
    }
    fn catalog(&self, body: &[u8]) -> Option<Entry> {
        let name: &[u8] = if self.rain {
            b"getPreObs1h"
        } else {
            b"readRadarList"
        };
        let (from, to) = crate::json_envelope::range(body, 1, name).ok()?;
        let frame = check(u8::from(self.rain), &body[from..to]).ok()?;
        Some(Entry {
            time: frame[0].as_i64()?,
            file: frame[1].as_str()?.into(),
        })
    }
    fn reply(&mut self, id: u64, status: u32, body: &[u8]) {
        let is_image = match self.step.as_ref() {
            Some(Step::List { token, .. }) if *token == id => false,
            Some(Step::Image { token, .. }) if *token == id => true,
            _ => return,
        };
        if !self.current() || status != 200 {
            self.fail();
            return;
        }
        if !is_image {
            let Some(entry) = self.catalog(body) else {
                self.fail();
                return;
            };
            if self.latest.as_ref().is_some_and(|f| {
                entry.time < f.time || (entry.time == f.time && entry.file == f.file)
            }) {
                self.finish();
                return;
            }
            let dir = if self.rain { "prec1h" } else { "radar/pic" };
            let (token, deadline) = self.next();
            self.events
                .push(json!({"type":"get","id":token,"url":format!("{BASE}{dir}/{}",entry.file)}));
            self.step = Some(Step::Image {
                token,
                deadline,
                entry,
            });
        } else {
            let Ok(size) = check(2, body) else {
                self.fail();
                return;
            };
            let Some(Step::Image { entry, .. }) = self.step.take() else {
                return;
            };
            self.events.push(
                json!({"type":"decode","id":id,"time":entry.time,"width":size[0],"height":size[1]}),
            );
            self.step = Some(Step::Decode { token: id, entry });
        }
    }
    fn act(&mut self, v: &Value, body: &[u8]) {
        self.tick(
            v["now"].as_u64().unwrap_or(self.now),
            v["wall"].as_i64().unwrap_or(self.wall),
        );
        let call = v["call"].as_u64().unwrap_or(0);
        let attempts = v["attempts"].as_u64().unwrap_or(1);
        let id = v["id"].as_u64().unwrap_or(0);
        match v["op"].as_str() {
            Some("start") => {
                if self.started {
                    if self.latest.is_none() {
                        self.request(attempts, call);
                    } else {
                        self.done(call);
                    }
                    return;
                }
                self.started = true;
                self.interval = v["interval"].as_u64().unwrap_or(1).max(1);
                self.poll = Some(self.now.saturating_add(self.interval));
                if self.latest.is_some() {
                    self.events.push(json!({"type":"cached"}));
                }
                self.request(attempts, call);
            }
            Some("stop") => {
                self.started = false;
                self.epoch += 1;
                self.poll = None;
                self.queued = false;
                if v["clear"].as_bool() == Some(true) && self.latest.take().is_some() {
                    self.events.push(json!({"type":"clear"}));
                }
            }
            Some("fetch") => self.request(attempts, call),
            Some("reply") => self.reply(id, v["status"].as_u64().unwrap_or(0) as u32, body),
            Some("decoded") => {
                if !matches!(self.step.as_ref(),Some(Step::Decode{token,..}) if *token==id) {
                    return;
                }
                let Some(Step::Decode { entry, .. }) = self.step.take() else {
                    return;
                };
                if !self.current() || v["ok"].as_bool() != Some(true) {
                    self.fail();
                    return;
                }
                self.latest = Some(entry);
                self.events.push(json!({"type":"publish","id":id}));
                self.finish();
            }
            _ => {}
        }
    }
    fn deadline(&self) -> Option<u64> {
        let step = match self.step.as_ref() {
            Some(
                Step::List { deadline, .. }
                | Step::Image { deadline, .. }
                | Step::Retry { deadline },
            ) => Some(*deadline),
            _ => None,
        };
        step.into_iter().chain(self.poll).min()
    }
}
#[no_mangle]
pub extern "C" fn rq_cma_live_imagery_open(rain: u32) -> *mut Owner {
    Box::into_raw(Box::new(Owner::new(rain != 0)))
}
#[no_mangle]
pub unsafe extern "C" fn rq_cma_live_imagery_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_cma_live_imagery_reserve(h: *mut Owner, n: usize) -> *mut u8 {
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
pub unsafe extern "C" fn rq_cma_live_imagery_dispatch(h: *mut Owner, head: usize) -> *const u8 {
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
pub unsafe extern "C" fn rq_cma_live_imagery_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.output.len())
}
