//! Optional FFI actor for the live alarmMap list. Rust owns the HTTP lifecycle;
//! the Dart HTTP adapter may be injected for test or explicit compatibility.

use super::{transport::Transport, *};
use serde_json::json;
use std::{
    collections::{HashMap, VecDeque},
    ffi::c_void,
    ptr, slice,
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc, Mutex, Weak,
    },
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[repr(C)]
pub struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;

enum DriverClock {
    Auto(Instant),
    Manual(Clock),
}
impl DriverClock {
    fn now(&self) -> Clock {
        match self {
            Self::Auto(epoch) => Clock {
                elapsed_ms: epoch.elapsed().as_millis().min(u64::MAX as u128) as u64,
                wall_ms: match SystemTime::now().duration_since(UNIX_EPOCH) {
                    Ok(duration) => duration.as_millis() as i64,
                    Err(error) => -(error.duration().as_millis() as i64),
                },
            },
            Self::Manual(now) => *now,
        }
    }
}

struct State {
    runtime: AlertSnapshotRuntime,
    active: Option<(Request, u64)>, // one network/decode token and its optional manual waiter
    decode: Option<DecodeJob>,
    transport: Option<Transport>,
    output: VecDeque<Vec<u8>>,
    clock: DriverClock,
    closed: bool,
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
        if let Some(transport) = &mut self.transport {
            transport.cancel();
        }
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
                if let Some(transport) = &mut self.transport {
                    if !transport.start() {
                        self.reply(request.serial, None, vec![]);
                    }
                } else {
                    self.emit(json!({"type":"get","serial":request.serial}));
                }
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
        let now = self.clock.now();
        while let Some(at) = self
            .runtime
            .next_deadline_ms()
            .filter(|at| *at <= now.elapsed_ms)
        {
            // Test clocks deliver each logically scheduled callback separately;
            // live native wake-ups let owner coalesce missed periodic ticks.
            self.tick(match self.clock {
                DriverClock::Manual(_) => Clock {
                    elapsed_ms: at,
                    ..now
                },
                DriverClock::Auto(_) => now,
            });
        }
    }

    fn drain_http(&mut self) {
        let Some((request, _)) = self.active else {
            return;
        };
        if let Some(response) = self.transport.as_mut().and_then(Transport::drain) {
            self.reply(request.serial, response.status, response.body);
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
        let now = self.clock.now();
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
        let now = self.clock.now();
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

struct Shared {
    gate: Mutex<State>,
    signal: mpsc::Sender<()>,
    port: i64,
    post: Post,
    http_channel: u64,
}
impl Shared {
    fn notify(&self) {
        let mut object = DartObject {
            kind: 3,
            value: [1, 0, 0, 0, 0],
        };
        unsafe {
            (self.post)(self.port, &mut object);
        }
    }
}
pub struct Handle {
    shared: Arc<Shared>,
    worker: Option<thread::JoinHandle<()>>,
    delivery: Vec<u8>,
}

static NEXT_HTTP_CHANNEL: AtomicU64 = AtomicU64::new(1);
static HTTP_SESSIONS: OnceLock<Mutex<HashMap<u64, Weak<Shared>>>> = OnceLock::new();

fn http_sessions() -> &'static Mutex<HashMap<u64, Weak<Shared>>> {
    HTTP_SESSIONS.get_or_init(Default::default)
}

unsafe extern "C" fn http_wake(channel: i64, _: *mut crate::http_transport::DartObject) -> bool {
    let shared = http_sessions()
        .lock()
        .unwrap()
        .get(&(channel as u64))
        .and_then(Weak::upgrade);
    shared.is_some_and(|shared| shared.signal.send(()).is_ok())
}

fn worker(shared: Arc<Shared>, signals: mpsc::Receiver<()>) {
    let mut state = shared.gate.lock().unwrap();
    loop {
        if state.closed {
            break;
        }
        let before = state.output.len();
        state.due();
        state.drain_http();
        if before != state.output.len() {
            shared.notify();
        }
        if let Some(job) = state.decode.take() {
            drop(state);
            let decoded = job.decode();
            state = shared.gate.lock().unwrap();
            if state.closed {
                break;
            }
            // Process a due tick while this decode still owns the in-flight bit.
            state.due();
            state.complete(decoded);
            shared.notify();
            continue;
        }
        let delay = if let DriverClock::Auto(_) = state.clock {
            state
                .runtime
                .next_deadline_ms()
                .map(|at| Duration::from_millis(at.saturating_sub(state.clock.now().elapsed_ms)))
        } else {
            None
        };
        drop(state);
        // Both the HTTP callback and the Dart command wake use a queued signal.
        // A response between releasing the mutex and waiting cannot be lost.
        if let Some(delay) = delay {
            if matches!(
                signals.recv_timeout(delay),
                Err(mpsc::RecvTimeoutError::Disconnected)
            ) {
                break;
            }
        } else if signals.recv().is_err() {
            break;
        }
        state = shared.gate.lock().unwrap();
    }
}

#[no_mangle]
pub extern "C" fn rq_weather_alert_open_v2(
    port: i64,
    post: Option<Post>,
    manual: u32,
    native_http: u32,
    loopback_port: u32,
) -> *mut Handle {
    let Some(post) = post else {
        return ptr::null_mut();
    };
    let Ok(loopback_port) = u16::try_from(loopback_port) else {
        return ptr::null_mut();
    };
    let clock = if manual == 0 {
        DriverClock::Auto(Instant::now())
    } else {
        DriverClock::Manual(Clock {
            elapsed_ms: 0,
            wall_ms: 0,
        })
    };
    let (signal, signals) = mpsc::channel();
    let channel = if native_http == 0 {
        0
    } else {
        NEXT_HTTP_CHANNEL.fetch_add(1, Ordering::Relaxed)
    };
    let shared = Arc::new(Shared {
        gate: Mutex::new(State {
            runtime: AlertSnapshotRuntime::default(),
            active: None,
            decode: None,
            transport: (channel != 0)
                .then(|| Transport::new(loopback_port, channel as i64, http_wake)),
            output: VecDeque::new(),
            clock,
            closed: false,
        }),
        signal,
        port,
        post,
        http_channel: channel,
    });
    if channel != 0 {
        http_sessions()
            .lock()
            .unwrap()
            .insert(channel, Arc::downgrade(&shared));
    }
    let thread_shared = shared.clone();
    let Ok(worker) = thread::Builder::new()
        .name("rq-weather-alert".into())
        .spawn(move || worker(thread_shared, signals))
    else {
        http_sessions().lock().unwrap().remove(&channel);
        return ptr::null_mut();
    };
    Box::into_raw(Box::new(Handle {
        shared,
        worker: Some(worker),
        delivery: Vec::new(),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_control(
    handle: *const Handle,
    op: u32,
    arg: u64,
    tag: u64,
    wall_ms: i64,
) -> u32 {
    // SAFETY: the isolate keeps its handle alive during this call.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    let mut state = handle.shared.gate.lock().unwrap();
    if op == 4 {
        match state.clock {
            DriverClock::Manual(now) if arg >= now.elapsed_ms => {
                state.clock = DriverClock::Manual(Clock {
                    elapsed_ms: arg,
                    wall_ms,
                });
            }
            _ => return 0,
        }
    }
    state.due();
    let now = state.clock.now();
    match op {
        1 => {
            let was_running = state.runtime.is_running();
            // Existing supported app callers use the positive default. Dart's
            // zero-duration positive-loop test case is not an app setting.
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
            let was_running = state.runtime.is_running();
            state.runtime.stop();
            if was_running {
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
        _ => return 0,
    }
    drop(state);
    let _ = handle.shared.signal.send(());
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_reply(
    handle: *const Handle,
    serial: u64,
    status: u32,
    bytes: *const u8,
    len: usize,
) -> u32 {
    // SAFETY: the isolate keeps its handle alive during this call.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    let body = if len == 0 {
        &[]
    } else if bytes.is_null() || len > isize::MAX as usize {
        return 0;
    } else {
        // SAFETY: Dart lends its FFI buffer for this synchronous copy.
        unsafe { slice::from_raw_parts(bytes, len) }
    };
    let mut state = handle.shared.gate.lock().unwrap();
    if state.transport.is_some() {
        return 0; // app requests accept receipts only from the native reactor
    }
    state.due();
    state.reply(
        serial,
        u16::try_from(status).ok().filter(|status| *status != 0),
        body.to_vec(),
    );
    drop(state);
    let _ = handle.shared.signal.send(());
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_take(handle: *mut Handle, len: *mut usize) -> *const u8 {
    // SAFETY: only the creating isolate takes payloads; it owns the out pointer.
    let (Some(handle), Some(len)) = (unsafe { (handle.as_mut(), len.as_mut()) }) else {
        return ptr::null();
    };
    let value = handle.shared.gate.lock().unwrap().output.pop_front();
    if let Some(value) = value {
        handle.delivery = value;
        *len = handle.delivery.len();
        return handle.delivery.as_ptr();
    }
    *len = 0;
    ptr::null()
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_close(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    // SAFETY: explicit dispose detaches the finalizer, so close owns the Box once.
    let mut handle = unsafe { Box::from_raw(handle.cast::<Handle>()) };
    http_sessions()
        .lock()
        .unwrap()
        .remove(&handle.shared.http_channel);
    {
        let mut state = handle.shared.gate.lock().unwrap();
        state.closed = true;
        state.transport.take();
    }
    let _ = handle.shared.signal.send(());
    // The decoder owns only native data. Drop the join handle rather than
    // waiting on a slow decode during Flutter isolate shutdown.
    handle.worker.take();
}
