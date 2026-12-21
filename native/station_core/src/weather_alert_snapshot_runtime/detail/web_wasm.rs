//! Web transport for the shared detail cache/parser. Legacy Web has one route.
use super::*;
const TIMEOUT: u64 = 8_000;

#[derive(Default)]
pub struct Handle {
    owner: Owner,
    waiting: HashMap<u64, u64>,
    current: u64,
    output: VecDeque<Value>,
    input: Vec<u8>,
    delivery: Vec<u8>,
}
impl Handle {
    fn due(&mut self, elapsed: f64) -> bool {
        if !elapsed.is_finite() || elapsed < 0.0 || (elapsed as u64) < self.current {
            return false;
        }
        self.current = elapsed as u64;
        let mut due: Vec<_> = self
            .waiting
            .iter()
            .filter(|(_, deadline)| **deadline <= self.current)
            .map(|(call, deadline)| (*deadline, *call))
            .collect();
        due.sort_unstable();
        for (_, call) in due {
            self.waiting.remove(&call);
            self.output.push_back(self.owner.reply(call, 0, &[]));
        }
        true
    }
}

#[no_mangle]
pub extern "C" fn rq_weather_alert_detail_wasm_open() -> *mut Handle {
    Box::into_raw(Box::new(Handle::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_detail_wasm_close(handle: *mut Handle) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_detail_wasm_control(
    handle: *mut Handle,
    op: u32,
    call: f64,
    status: u32,
    elapsed: f64,
    wall: f64,
) -> u32 {
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return 0;
    };
    if !h.due(elapsed) || !wall.is_finite() {
        return 0;
    }
    let call = call as u64;
    match op {
        1 => {
            let Ok(file) = std::str::from_utf8(&h.input) else {
                return 0;
            };
            let mut decision = h.owner.request(call, file);
            if decision["type"] == "get" {
                let key = decision["key"].as_str().unwrap_or_default();
                decision["url"] = json!(format!(
                    "https://product.weather.com.cn/alarm/webdata/{key}?_={}",
                    wall as i64
                ));
                h.waiting.insert(call, h.current.saturating_add(TIMEOUT));
            }
            decision["call"] = json!(call);
            h.output.push_back(decision);
        }
        2 => {
            if h.waiting.remove(&call).is_some() {
                h.output.push_back(h.owner.reply(call, status, &h.input));
            }
        }
        4 => {}
        _ => return 0,
    }
    1
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_detail_wasm_reserve(
    handle: *mut Handle,
    len: usize,
) -> *mut u8 {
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
pub unsafe extern "C" fn rq_weather_alert_detail_wasm_take(handle: *mut Handle) -> *const u8 {
    let Some(h) = (unsafe { handle.as_mut() }) else {
        return std::ptr::null();
    };
    let Some(next) = h.output.pop_front() else {
        return std::ptr::null();
    };
    h.delivery = serde_json::to_vec(&next).unwrap_or_default();
    h.delivery.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_detail_wasm_output_len(handle: *const Handle) -> usize {
    unsafe { handle.as_ref() }.map_or(0, |h| h.delivery.len())
}
#[no_mangle]
pub unsafe extern "C" fn rq_weather_alert_detail_wasm_deadline(handle: *const Handle) -> f64 {
    unsafe { handle.as_ref() }
        .and_then(|h| h.waiting.values().min())
        .map_or(-1.0, |&v| v as f64)
}
