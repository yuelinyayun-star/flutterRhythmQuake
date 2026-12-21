use super::pipeline::{Clock, Runtime};
use serde_json::json;
use std::{
    ffi::c_void,
    ptr, slice,
    sync::{Arc, Condvar, Mutex},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

#[repr(C)]
pub struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;

struct State {
    runtime: Runtime,
    epoch: Instant,
    manual: Option<u64>,
    test_wall: Option<i64>,
    closed: bool,
    retiring: bool,
    retirement_sent: bool,
}

impl State {
    fn now(&self) -> Clock {
        let wall =
            self.test_wall
                .unwrap_or_else(|| match SystemTime::now().duration_since(UNIX_EPOCH) {
                    Ok(v) => v.as_millis() as i64,
                    Err(e) => -(e.duration().as_millis() as i64),
                });
        Clock {
            elapsed: self
                .manual
                .unwrap_or_else(|| self.epoch.elapsed().as_millis() as u64),
            wall,
        }
    }

    fn due(&mut self) {
        self.runtime.advance(self.now(), self.manual.is_some());
        self.retire_if_idle();
    }

    fn retire_if_idle(&mut self) {
        if self.retiring && !self.retirement_sent && !self.runtime.has_pending() {
            self.retirement_sent = true;
            self.runtime.output.push_back(json!({"type":"retired"}));
        }
    }

    fn set_wall(&mut self, wall: i64) {
        self.test_wall = (wall != i64::MIN).then_some(wall);
    }
}

struct Shared {
    state: Mutex<State>,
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
        // SAFETY: Dart gave this callback and owns the isolate port; messages
        // are copy-only scalar wakeups, even if close races with the post.
        unsafe {
            (self.post)(self.port, &mut value);
        }
    }
}

pub struct Handle {
    shared: Arc<Shared>,
    delivery: Vec<u8>,
}

fn worker(shared: Arc<Shared>) {
    let mut state = shared.state.lock().unwrap();
    while !state.closed {
        let before = state.runtime.output.len();
        state.due();
        if state.runtime.output.len() != before {
            shared.notify();
        }
        let deadline = state
            .runtime
            .next_deadline()
            .filter(|_| state.manual.is_none());
        if let Some(deadline) = deadline {
            let delay = Duration::from_millis(deadline.saturating_sub(state.now().elapsed));
            state = shared.wake.wait_timeout(state, delay).unwrap().0;
        } else {
            state = shared.wake.wait(state).unwrap();
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_weather_hourly_owner_open(
    dart_port: i64,
    post: Option<Post>,
    manual: u32,
) -> *mut Handle {
    let Some(post) = post else {
        return ptr::null_mut();
    };
    let shared = Arc::new(Shared {
        state: Mutex::new(State {
            runtime: Runtime::default(),
            epoch: Instant::now(),
            manual: (manual != 0).then_some(0),
            test_wall: None,
            closed: false,
            retiring: false,
            retirement_sent: false,
        }),
        wake: Condvar::new(),
        port: dart_port,
        post,
    });
    let thread_shared = shared.clone();
    if thread::Builder::new()
        .name("rq-weather-hourly".into())
        .spawn(move || worker(thread_shared))
        .is_err()
    {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(Handle {
        shared,
        delivery: Vec::new(),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_owner_control(
    handle: *mut Handle,
    op: u32,
    call: u64,
    latitude: f64,
    longitude: f64,
    wall: i64,
    elapsed: u64,
) -> u32 {
    // SAFETY: the creating Dart isolate retains the native owner for the call.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    let mut state = handle.shared.state.lock().unwrap();
    if op == 4 {
        let Some(previous) = state.manual else {
            return 0;
        };
        if elapsed < previous {
            return 0;
        }
        state.manual = Some(elapsed);
    }
    state.set_wall(wall);
    state.due();
    let now = state.now();
    match op {
        1 => state.runtime.start((latitude, longitude), now, call),
        2 => state.runtime.refresh(now, call),
        3 => state.runtime.pause(call != 0),
        4 => {}
        5 => {
            state.retiring = true;
            state.runtime.pause(false);
            state.retire_if_idle();
        }
        _ => return 0,
    }
    drop(state);
    handle.shared.wake.notify_one();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_owner_reply(
    handle: *mut Handle,
    id: u64,
    status: u32,
    input: *const u8,
    len: usize,
    wall: i64,
) -> u32 {
    // SAFETY: the caller owns the handle and input for the duration of the call.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    if input.is_null() || len > isize::MAX as usize {
        return 0;
    }
    let bytes = unsafe { slice::from_raw_parts(input, len) };
    let mut state = handle.shared.state.lock().unwrap();
    state.set_wall(wall);
    state.due();
    let now = state.now();
    state.runtime.reply(id, status, bytes, now);
    state.retire_if_idle();
    drop(state);
    handle.shared.wake.notify_one();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_owner_take(
    handle: *mut Handle,
    len: *mut usize,
) -> *const u8 {
    // SAFETY: dispatch/take/close are serialized by the creating Dart isolate.
    let (Some(handle), Some(len)) = (unsafe { (handle.as_mut(), len.as_mut()) }) else {
        return ptr::null();
    };
    let next = handle
        .shared
        .state
        .lock()
        .unwrap()
        .runtime
        .output
        .pop_front();
    if let Some(next) = next {
        handle.delivery = serde_json::to_vec(&next).unwrap();
        *len = handle.delivery.len();
        handle.delivery.as_ptr()
    } else {
        *len = 0;
        ptr::null()
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_owner_close(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    // SAFETY: explicit disposal detaches the native finalizer.
    let handle = unsafe { Box::from_raw(handle.cast::<Handle>()) };
    handle.shared.state.lock().unwrap().closed = true;
    handle.shared.wake.notify_one();
}
