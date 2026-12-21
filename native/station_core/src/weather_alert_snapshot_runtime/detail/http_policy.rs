//! Weather-detail HTTP policy, independent of the map-list reactor. The host
//! only performs one-hop HTTP and gives us the original SDK-decoded body after
//! verifying its framing. No application timer or redirect lives in Flutter.

use super::Owner;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, VecDeque},
    ffi::c_void,
    ptr, slice, str,
    sync::{Arc, Condvar, Mutex},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use url::Url;

const TIMEOUT: u64 = 8000;
const MAX_REDIRECTS: usize = 5;

struct Chain {
    call: u64,
    hop: u64,
    // Older logical timeout does not abort the wire future (including any
    // redirects it later encounters). Its detail result must never publish.
    deadline: Option<u64>,
    traversed: Vec<String>,
}

#[derive(Clone, Copy)]
struct Route {
    primary: u16,
    secondary: u16,
}

impl Route {
    fn initial(self, file: &str, wall: i64) -> String {
        if self.primary != 0 {
            format!(
                "http://127.0.0.1:{}/alarm/webdata/{file}?_={wall}",
                self.primary
            )
        } else {
            format!("https://product.weather.com.cn/alarm/webdata/{file}?_={wall}")
        }
    }

    fn permitted(self, value: &str) -> bool {
        let Ok(uri) = Url::parse(value) else {
            return false;
        };
        if !matches!(uri.scheme(), "http" | "https")
            || uri.host_str().is_none()
            || !uri.username().is_empty()
            || uri.password().is_some()
        {
            return false;
        }
        if self.primary == 0 {
            return true;
        }
        uri.scheme() == "http"
            && matches!(uri.host_str(), Some("127.0.0.1" | "localhost"))
            && uri.port_or_known_default().is_some_and(|port| {
                port == self.primary || self.secondary != 0 && port == self.secondary
            })
    }
}

struct Engine {
    owner: Owner,
    output: VecDeque<Value>,
    in_flight: HashMap<u64, Chain>,
    route: Route,
    serial: u64,
}

impl Engine {
    fn new(route: Route) -> Self {
        Self {
            owner: Owner::default(),
            output: VecDeque::new(),
            in_flight: HashMap::new(),
            route,
            serial: 0,
        }
    }

    fn complete(&mut self, mut reply: Value) {
        reply["type"] = json!("complete");
        self.output.push_back(reply);
    }

    fn start(&mut self, call: u64, file: &str, elapsed: u64, wall: i64) {
        let command = self.owner.request(call, file);
        match command["type"].as_str() {
            Some("hit") => self.complete(json!({
                "callers":[call],
                "id":command["id"],
                "detail":command["detail"],
            })),
            Some("get") => {
                let uri = self.route.initial(command["key"].as_str().unwrap(), wall);
                if !self.route.permitted(&uri) {
                    let reply = self.owner.reply(call, 0, &[]);
                    self.complete(reply);
                    return;
                }
                self.open(
                    Chain {
                        call,
                        hop: 0,
                        deadline: Some(elapsed.saturating_add(TIMEOUT)),
                        traversed: vec![],
                    },
                    uri,
                    true,
                );
            }
            Some("wait") => {}
            _ => self.complete(json!({"callers":[call]})),
        }
    }

    fn open(&mut self, mut chain: Chain, uri: String, first: bool) {
        self.serial = self.serial.wrapping_add(1);
        chain.hop = self.serial;
        // Dart HttpClient supplies its default gzip/Host/UA itself. Only the
        // first request overrides its UA; the old relative or remote redirect
        // retains Referer but the new connection request keeps its Dart UA.
        let headers = if first {
            json!({
                "Referer":"http://www.weather.com.cn/alarm/",
                "User-Agent":"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            })
        } else {
            json!({"Referer":"http://www.weather.com.cn/alarm/"})
        };
        self.output.push_back(json!({
            "type":"get", "id":chain.hop, "client":chain.call, "url":uri, "headers":headers,
        }));
        self.in_flight.insert(chain.hop, chain);
    }

    fn nearest(&self) -> Option<u64> {
        self.in_flight
            .values()
            .filter_map(|request| request.deadline)
            .min()
    }

    fn due(&mut self, now: u64) {
        let mut expired = self
            .in_flight
            .values_mut()
            .filter_map(|chain| {
                let deadline = chain.deadline.filter(|&d| d <= now)?;
                chain.deadline = None;
                Some((deadline, chain.call))
            })
            .collect::<Vec<_>>();
        expired.sort_unstable();
        for (_, call) in expired {
            let reply = self.owner.reply(call, 0, &[]);
            self.complete(reply);
        }
    }

    fn reply(&mut self, hop: u64, status: u32, locations: &[Value], body: &[u8]) {
        let Some(mut chain) = self.in_flight.remove(&hop) else {
            return;
        };
        let is_redirect = matches!(status, 301 | 302 | 303 | 307 | 308);
        if is_redirect && locations.len() == 1 && chain.traversed.len() < MAX_REDIRECTS {
            // The one-hop platform executor supplies Uri.parse/resolve exactly
            // as old dart:io does. Rust selects and constrains the next hop.
            let value = &locations[0];
            if let (Some(name), Some(target)) =
                (value["reference"].as_str(), value["target"].as_str())
            {
                if !chain.traversed.iter().any(|prior| prior == name)
                    && self.route.permitted(target)
                {
                    chain.traversed.push(name.into());
                    self.open(chain, target.into(), false);
                    return;
                }
            }
        }
        self.output
            .push_back(json!({"type":"release","client":chain.call}));
        if chain.deadline.is_some() {
            let response = self.owner.reply(chain.call, status, body);
            self.complete(response);
        }
    }
}

#[repr(C)]
pub struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;

struct State {
    engine: Engine,
    epoch: Instant,
    manual: Option<u64>,
    closed: bool,
}
impl State {
    fn now(&self) -> u64 {
        self.manual
            .unwrap_or_else(|| self.epoch.elapsed().as_millis() as u64)
    }
    fn due(&mut self) {
        self.engine.due(self.now());
    }
}
struct Shared {
    gate: Mutex<State>,
    wake: Condvar,
    port: i64,
    post: Post,
}
impl Shared {
    fn notify(&self) {
        let mut value = DartObject {
            kind: 3,
            value: [1, 0, 0, 0, 0],
        };
        // SAFETY: this copy-only API can post to a port from the native worker.
        unsafe {
            (self.post)(self.port, &mut value);
        }
    }
}
pub struct Handle {
    shared: Arc<Shared>,
    output: Vec<u8>,
}

fn worker(shared: Arc<Shared>) {
    let mut state = shared.gate.lock().unwrap();
    while !state.closed {
        let before = state.engine.output.len();
        state.due();
        if state.engine.output.len() != before {
            shared.notify();
        }
        if let Some(next) = state.engine.nearest().filter(|_| state.manual.is_none()) {
            let delay = Duration::from_millis(next.saturating_sub(state.now()));
            state = shared.wake.wait_timeout(state, delay).unwrap().0;
        } else {
            state = shared.wake.wait(state).unwrap();
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_weather_detail_http_open(
    port: i64,
    post: Option<Post>,
    manual: u32,
    primary: u32,
    secondary: u32,
) -> *mut Handle {
    let Some(post) = post else {
        return ptr::null_mut();
    };
    let (Ok(primary), Ok(secondary)) = (u16::try_from(primary), u16::try_from(secondary)) else {
        return ptr::null_mut();
    };
    if primary == 0 && (secondary != 0 || manual != 0) {
        return ptr::null_mut(); // manual clock is test-loopback only
    }
    let shared = Arc::new(Shared {
        gate: Mutex::new(State {
            engine: Engine::new(Route { primary, secondary }),
            epoch: Instant::now(),
            manual: (manual != 0).then_some(0),
            closed: false,
        }),
        wake: Condvar::new(),
        port,
        post,
    });
    let worker_shared = shared.clone();
    if thread::Builder::new()
        .name("rq-weather-detail".into())
        .spawn(move || worker(worker_shared))
        .is_err()
    {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(Handle {
        shared,
        output: vec![],
    }))
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_detail_http_fetch(
    handle: *mut Handle,
    call: u64,
    key: *const u8,
    len: usize,
) -> u32 {
    // SAFETY: creating Dart isolate owns the handle and input through the call.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    if key.is_null() || len > isize::MAX as usize {
        return 0;
    }
    let Ok(file) = str::from_utf8(unsafe { slice::from_raw_parts(key, len) }) else {
        return 0;
    };
    let mut state = handle.shared.gate.lock().unwrap();
    state.due();
    let now = state.now();
    let wall = match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => d.as_millis() as i64,
        Err(e) => -(e.duration().as_millis() as i64),
    };
    state.engine.start(call, file, now, wall);
    handle.shared.wake.notify_one();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_detail_http_reply(
    handle: *mut Handle,
    hop: u64,
    status: u32,
    loc: *const u8,
    loc_len: usize,
    body: *const u8,
    body_len: usize,
) -> u32 {
    // SAFETY: creating Dart isolate owns the handle and both borrowed buffers.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    if loc.is_null()
        || body.is_null()
        || loc_len > isize::MAX as usize
        || body_len > isize::MAX as usize
    {
        return 0;
    }
    let (loc, body) = unsafe {
        (
            slice::from_raw_parts(loc, loc_len),
            slice::from_raw_parts(body, body_len),
        )
    };
    let locations: Vec<Value> = serde_json::from_slice(loc).unwrap_or_default();
    let mut state = handle.shared.gate.lock().unwrap();
    state.due();
    state.engine.reply(hop, status, &locations, body);
    handle.shared.wake.notify_one();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_detail_http_advance(handle: *mut Handle, elapsed: u64) -> u32 {
    // SAFETY: called through the creating Dart isolate.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    let mut state = handle.shared.gate.lock().unwrap();
    if state.manual.is_none_or(|previous| elapsed < previous) {
        return 0;
    }
    state.manual = Some(elapsed);
    state.due();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_detail_http_take(
    handle: *mut Handle,
    len: *mut usize,
) -> *const u8 {
    // SAFETY: take/close execute in order in the owning Dart isolate.
    let (Some(handle), Some(len)) = (unsafe { (handle.as_mut(), len.as_mut()) }) else {
        return ptr::null();
    };
    let event = handle.shared.gate.lock().unwrap().engine.output.pop_front();
    let Some(event) = event else {
        *len = 0;
        return ptr::null();
    };
    handle.output = serde_json::to_vec(&event).unwrap();
    *len = handle.output.len();
    handle.output.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_detail_http_close(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    // SAFETY: explicit disposal and native finalizer own this Box only once.
    let handle = unsafe { Box::from_raw(handle.cast::<Handle>()) };
    handle.shared.gate.lock().unwrap().closed = true;
    handle.shared.wake.notify_one();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expiry_releases_aliases_but_late_redirect_never_changes_new_detail() {
        let mut e = Engine::new(Route {
            primary: 5001,
            secondary: 5002,
        });
        e.start(1, "warning", 0, 1);
        let first = e.output.pop_front().unwrap();
        e.start(2, "warning.html", 1, 1);
        assert!(e.output.is_empty());
        e.due(7999);
        assert!(e.output.is_empty());
        e.due(8000);
        assert_eq!(e.output.pop_front().unwrap()["callers"], json!([1, 2]));
        e.start(3, "warning", 8001, 2);
        let new = e.output.pop_front().unwrap();
        e.reply(
            first["id"].as_u64().unwrap(),
            302,
            &[json!({"reference":"alt","target":"http://localhost:5002/alt"})],
            &[],
        );
        let old = e.output.pop_front().unwrap();
        assert_eq!(old["client"], 1);
        assert!(old["headers"]["User-Agent"].is_null());
        e.reply(new["id"].as_u64().unwrap(), 200, &[], br#"{"head":"new"}"#);
        e.output.clear();
        e.reply(old["id"].as_u64().unwrap(), 200, &[], br#"{"head":"old"}"#);
        assert_eq!(e.output.pop_front().unwrap()["type"], "release");
        assert!(e.output.is_empty());
        e.start(4, "warning.html", 9000, 2);
        assert_eq!(e.output.pop_front().unwrap()["detail"]["head"], "new");
    }

    #[test]
    fn fixture_scope_and_no_url_credentials() {
        let route = Route {
            primary: 5001,
            secondary: 5002,
        };
        assert!(route.permitted("http://localhost:5002/"));
        assert!(!route.permitted("http://localhost:5003/"));
        assert!(!route.permitted("http://name@localhost:5002/"));
        assert!(!route.permitted("http://example.test:5002/"));
    }

    #[test]
    fn redirect_keeps_one_deadline_from_initial_get() {
        let mut e = Engine::new(Route {
            primary: 5001,
            secondary: 0,
        });
        e.start(1, "warning", 0, 1);
        let first = e.output.pop_front().unwrap();
        e.due(4000);
        assert!(e.output.is_empty());
        e.reply(
            first["id"].as_u64().unwrap(),
            307,
            &[json!({"reference":"tail","target":"http://127.0.0.1:5001/tail"})],
            &[],
        );
        assert_eq!(e.output.pop_front().unwrap()["type"], "get");
        assert_eq!(e.nearest(), Some(TIMEOUT));
        e.due(TIMEOUT - 1);
        assert!(e.output.is_empty());
        e.due(TIMEOUT);
        assert_eq!(e.output.pop_front().unwrap()["callers"], json!([1]));
    }
}
