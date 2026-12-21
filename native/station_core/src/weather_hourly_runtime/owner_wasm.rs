//! Browser adapter for the same native weather owner pipeline.
use super::pipeline::{Clock, Runtime};
use serde_json::json;

pub struct Handle {
    runtime: Runtime,
    now: Clock,
    manual: bool,
    retiring: bool,
    retirement_sent: bool,
    input: Vec<u8>,
    delivery: Vec<u8>,
}

impl Handle {
    fn drive(&mut self, elapsed: f64, wall: f64) -> bool {
        if !elapsed.is_finite() || elapsed < 0.0 || !wall.is_finite() {
            return false;
        }
        let elapsed = elapsed as u64;
        if elapsed < self.now.elapsed {
            return false;
        }
        self.now = Clock {
            elapsed,
            wall: wall as i64,
        };
        self.runtime.advance(self.now, self.manual);
        self.retire();
        true
    }

    fn retire(&mut self) {
        if self.retiring && !self.retirement_sent && !self.runtime.has_pending() {
            self.retirement_sent = true;
            self.runtime.output.push_back(json!({"type":"retired"}));
        }
    }
}

#[no_mangle]
pub extern "C" fn rq_weather_hourly_wasm_open(manual: u32) -> *mut Handle {
    Box::into_raw(Box::new(Handle {
        runtime: Runtime::default(),
        now: Clock {
            elapsed: 0,
            wall: 0,
        },
        manual: manual != 0,
        retiring: false,
        retirement_sent: false,
        input: Vec::new(),
        delivery: Vec::new(),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_close(handle: *mut Handle) {
    if !handle.is_null() {
        // SAFETY: the page owns this handle and closes it once.
        drop(unsafe { Box::from_raw(handle) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_control(
    handle: *mut Handle,
    op: u32,
    call: f64,
    lat: f64,
    lon: f64,
    elapsed: f64,
    wall: f64,
) -> u32 {
    // SAFETY: the single-threaded JS owner serializes operations.
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    if op == 0 || op > 5 || (h.retiring && op != 4) || !h.drive(elapsed, wall) {
        return 0;
    }
    match op {
        1 => h.runtime.start((lat, lon), h.now, call as u64),
        2 => h.runtime.refresh(h.now, call as u64),
        3 => h.runtime.pause(call != 0.0),
        4 => {}
        5 => {
            h.retiring = true;
            h.runtime.pause(false);
            h.retire();
        }
        _ => unreachable!(),
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_reserve(
    handle: *mut Handle,
    len: usize,
) -> *mut u8 {
    // SAFETY: write accesses reserved input only before reply.
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null_mut();
    };
    h.input.clear();
    if h.input.try_reserve_exact(len).is_err() {
        return std::ptr::null_mut();
    }
    h.input.resize(len, 0);
    h.input.as_mut_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_reply(
    handle: *mut Handle,
    id: f64,
    status: u32,
    elapsed: f64,
    wall: f64,
) -> u32 {
    // SAFETY: caller completes input copy before this call.
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    if !h.drive(elapsed, wall) {
        return 0;
    }
    h.runtime.reply(id as u64, status, &h.input, h.now);
    h.retire();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_take(handle: *mut Handle) -> *const u8 {
    // SAFETY: JS reads output before the next mutating call.
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null();
    };
    let Some(next) = h.runtime.output.pop_front() else {
        return std::ptr::null();
    };
    h.delivery = serde_json::to_vec(&next).unwrap_or_default();
    h.delivery.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_output_len(handle: *const Handle) -> usize {
    unsafe { handle.as_ref() }.map_or(0, |h| h.delivery.len())
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_hourly_wasm_delay(handle: *const Handle) -> f64 {
    let Some(h) = (unsafe { handle.as_ref() }) else {
        return -1.0;
    };
    if h.manual {
        return -1.0;
    }
    h.runtime.next_deadline().map_or(-1.0, |at| at as f64)
}
