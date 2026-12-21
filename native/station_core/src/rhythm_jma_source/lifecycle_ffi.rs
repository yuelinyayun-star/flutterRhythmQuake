//! Lifecycle-only host bridge. Does not own socket I/O, decode frames,
//! select routes, alter app payload types, or instantiate an event Engine.
use super::{RhythmJmaLifecycle, Route, SocketStatus, Transport};
use std::{
    collections::VecDeque,
    ffi::c_void,
    ptr,
    sync::{Arc, Condvar, Mutex},
    thread,
    time::{Duration, Instant},
};

#[repr(C)]
pub struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;

struct State {
    lifecycle: RhythmJmaLifecycle,
    route: Route,
    out: VecDeque<Transport>,
    epoch: Instant,
    manual: Option<i64>,
    closed: bool,
}

impl State {
    fn now(&self) -> i64 {
        self.manual
            .unwrap_or_else(|| i64::try_from(self.epoch.elapsed().as_micros()).unwrap_or(i64::MAX))
    }

    fn tick(&mut self) {
        let now = self.now();
        self.out.extend(self.lifecycle.tick(now));
    }
}

pub struct Handle {
    state: Mutex<State>,
    wake: Condvar,
}

fn worker(handle: Arc<Handle>, port: i64, post: Post) {
    let mut state = handle.state.lock().unwrap();
    while !state.closed {
        if state.manual.is_none() {
            let before = state.out.len();
            state.tick();
            if state.out.len() > before {
                let mut object = DartObject {
                    kind: 3,
                    value: [1, 0, 0, 0, 0],
                };
                // SAFETY: native copy-only post function. Dart never lends us
                // a closure/isolate stack, and a closed port safely returns false.
                unsafe { post(port, &mut object) };
            }
            if let Some(due) = state.lifecycle.next_deadline() {
                let delay = Duration::from_micros(due.saturating_sub(state.now()).max(0) as u64);
                state = handle.wake.wait_timeout(state, delay).unwrap().0;
                continue;
            }
        }
        state = handle.wake.wait(state).unwrap();
    }
}

#[no_mangle]
pub extern "C" fn rq_rhythm_jma_lifecycle_open(
    port: i64,
    post: Option<Post>,
    information: u32,
    manual: u32,
) -> *const Handle {
    let Some(post) = post else {
        return ptr::null();
    };
    let handle = Arc::new(Handle {
        state: Mutex::new(State {
            lifecycle: RhythmJmaLifecycle::default(),
            route: if information == 0 {
                Route::Eew
            } else {
                Route::Information
            },
            out: VecDeque::new(),
            epoch: Instant::now(),
            manual: (manual != 0).then_some(0),
            closed: false,
        }),
        wake: Condvar::new(),
    });
    if manual == 0 {
        let worker_handle = handle.clone();
        if thread::Builder::new()
            .name("rq-jma-source-lifecycle".into())
            .spawn(move || worker(worker_handle, port, post))
            .is_err()
        {
            return ptr::null();
        }
    }
    Arc::into_raw(handle)
}

#[no_mangle]
pub unsafe extern "C" fn rq_rhythm_jma_lifecycle_apply(
    handle: *const Handle,
    action: u32,
    arg: u64,
) -> u32 {
    // SAFETY: each handle is owned by one isolate, which closes it only once
    // and keeps it alive for all ABI calls. The worker has its own Arc.
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return 0;
    };
    let mut state = handle.state.lock().unwrap();
    let route = state.route;
    let now = state.now();
    let output = match action {
        0 => state.lifecycle.start(route, now),
        1 => state.lifecycle.stop(route),
        2 => state.lifecycle.ready(route, arg, now),
        3 => state.lifecycle.failure(route, arg, now),
        4 => return u32::from(state.lifecycle.owns(route, arg, false)),
        5 => return u32::from(state.lifecycle.owns(route, arg, true)),
        6 => {
            let Ok(clock) = i64::try_from(arg) else {
                return 0;
            };
            if state.manual.is_none_or(|previous| clock < previous) {
                return 0;
            }
            state.manual = Some(clock);
            state.tick();
            return 1;
        }
        _ => return 0,
    };
    state.out.extend(output);
    handle.wake.notify_one();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_rhythm_jma_lifecycle_take(
    handle: *const Handle,
    generation: *mut u64,
) -> u32 {
    // SAFETY: Arc handle and output pointer are valid for the synchronous call.
    let (Some(handle), Some(generation)) = (unsafe { (handle.as_ref(), generation.as_mut()) })
    else {
        return 0;
    };
    *generation = 0;
    match handle.state.lock().unwrap().out.pop_front() {
        None => 0,
        Some(Transport::Status(_, SocketStatus::Connecting)) => 1,
        Some(Transport::Status(_, SocketStatus::Connected)) => 2,
        Some(Transport::Status(_, SocketStatus::Error)) => 3,
        Some(Transport::Status(_, SocketStatus::Disconnected)) => 4,
        Some(Transport::Open(_, tag)) => {
            *generation = tag;
            5
        }
        Some(Transport::Close(_, tag)) => {
            *generation = tag;
            6
        }
        Some(Transport::Send(_, tag, _)) => {
            *generation = tag;
            7
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_rhythm_jma_lifecycle_close(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    // SAFETY: the Dart object's explicit disposer or finalizer releases the
    // Arc transferred by open, never both. No other isolate frees this handle.
    let handle = unsafe { Arc::from_raw(handle.cast::<Handle>()) };
    handle.state.lock().unwrap().closed = true;
    handle.wake.notify_one();
}

#[no_mangle]
pub unsafe extern "C" fn rq_rhythm_jma_lifecycle_ping(len: *mut usize) -> *const u8 {
    // SAFETY: the owning isolate lends a scalar for this synchronous call.
    let Some(len) = (unsafe { len.as_mut() }) else {
        return ptr::null();
    };
    *len = super::PING_FRAME.len();
    super::PING_FRAME.as_ptr()
}
