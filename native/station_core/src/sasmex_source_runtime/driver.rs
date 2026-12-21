//! One source worker; the host carries I/O results and executes ordered actions.
use super::{Action, RelaySession, Status};
use crate::unified_event_runtime::WorkerClock;
use std::{
    collections::VecDeque,
    ffi::c_void,
    ptr,
    sync::{Arc, Condvar, Mutex},
    thread::{self, JoinHandle},
    time::Duration,
};

#[repr(C)]
struct DartObject {
    kind: i32,
    value: [i64; 5],
}
type Post = unsafe extern "C" fn(i64, *mut DartObject) -> bool;

#[derive(Default)]
struct State {
    session: RelaySession,
    output: VecDeque<u64>,
    closed: bool,
}
struct Shared {
    state: Mutex<State>,
    signal: Condvar,
    now: WorkerClock,
    port: i64,
    post: Post,
}
struct Owner {
    shared: Arc<Shared>,
    worker: Option<JoinHandle<()>>,
}

fn wire(action: Action) -> u64 {
    match action {
        Action::Status(Status::Connecting) => 1,
        Action::Status(Status::Connected) => 2,
        Action::Status(Status::Error) => 3,
        Action::Status(Status::Disconnected) => 4,
        Action::Prepare(epoch) => epoch << 8 | 5,
        Action::Open(epoch) => epoch << 8 | 6,
        Action::Close(epoch) => epoch << 8 | 7,
        Action::SendPing(epoch) => epoch << 8 | 8,
    }
}

fn enqueue(s: &Shared, state: &mut State, actions: Vec<Action>) {
    if actions.is_empty() {
        return;
    }
    let wake = state.output.is_empty();
    for action in actions {
        let value = wire(action);
        // Collapse undelivered periodic pings, as with a stalled Dart timer.
        if matches!(action, Action::SendPing(_)) && state.output.contains(&value) {
            continue;
        }
        state.output.push_back(value);
    }
    if wake {
        let mut object = DartObject {
            kind: 3,
            value: [1, 0, 0, 0, 0],
        };
        unsafe {
            (s.post)(s.port, &mut object);
        }
    }
}

fn work(s: Arc<Shared>) {
    let Ok(mut state) = s.state.lock() else {
        return;
    };
    while !state.closed {
        let now = s.now.elapsed_us();
        if let Some(deadline) = state.session.next_deadline() {
            if deadline <= now {
                let actions = state.session.tick(now);
                enqueue(&s, &mut state, actions);
                continue;
            }
            let Ok((next, _)) = s
                .signal
                .wait_timeout(state, Duration::from_micros((deadline - now) as u64))
            else {
                return;
            };
            state = next;
        } else {
            let Ok(next) = s.signal.wait(state) else {
                return;
            };
            state = next;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_relay_create(port: i64, post: *const c_void) -> *mut c_void {
    if post.is_null() || port == 0 {
        return ptr::null_mut();
    }
    let s = Arc::new(Shared {
        state: Mutex::new(State::default()),
        signal: Condvar::new(),
        now: WorkerClock::new(),
        port,
        post: unsafe { std::mem::transmute::<*const c_void, Post>(post) },
    });
    let worker_s = s.clone();
    match thread::Builder::new()
        .name("rq-sasmex-relay".into())
        .spawn(move || work(worker_s))
    {
        Ok(worker) => Box::into_raw(Box::new(Owner {
            shared: s,
            worker: Some(worker),
        }))
        .cast(),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_relay_control(handle: *mut c_void, op: u32, epoch: u64) -> u32 {
    let Some(owner) = (unsafe { handle.cast::<Owner>().as_ref() }) else {
        return 0;
    };
    let s = &owner.shared;
    let Ok(mut state) = s.state.lock() else {
        return 0;
    };
    let now = s.now.elapsed_us();
    if state.closed {
        return 0;
    }
    let actions = match op {
        1 => state.session.start(),
        2 => state.session.ready_to_open(epoch, now),
        3 => state.session.connected(epoch, now),
        4 => state.session.fail(epoch, now),
        5 => state.session.stop(),
        6 => return if state.session.accepts(epoch) { 2 } else { 1 },
        _ => return 0,
    };
    enqueue(s, &mut state, actions);
    s.signal.notify_one();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_relay_take(handle: *mut c_void) -> u64 {
    let Some(owner) = (unsafe { handle.cast::<Owner>().as_ref() }) else {
        return 0;
    };
    let Ok(mut state) = owner.shared.state.lock() else {
        return 0;
    };
    state.output.pop_front().unwrap_or(0)
}

#[no_mangle]
pub unsafe extern "C" fn rq_sasmex_relay_close(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let mut owner = unsafe { Box::from_raw(handle.cast::<Owner>()) };
    {
        if let Ok(mut state) = owner.shared.state.lock() {
            state.closed = true;
            owner.shared.signal.notify_one();
        }
    }
    if let Some(worker) = owner.worker.take() {
        let _ = worker.join();
    }
}
