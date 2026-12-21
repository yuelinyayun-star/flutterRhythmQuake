//! WHEWS routing and FAN-compatible retry decisions; no credentials or frames.
use serde_json::{json, Value};
use std::sync::atomic::{AtomicUsize, Ordering};

pub const PRIMARY: &str = "api.beecld.com";
pub const BACKUP: &str = "api.2v8.cn";
static OUTPUTS: AtomicUsize = AtomicUsize::new(0);

pub fn host(index: usize) -> &'static str {
    if index % 2 == 0 { PRIMARY } else { BACKUP }
}
pub fn terminal(code: u32) -> bool {
    matches!(code, 401 | 403 | 404 | 429 | 4401 | 4403 | 4008 | 1008)
}
pub fn retry(index: usize, seconds: u64, count: usize, code: u32) -> Option<(usize, u64, u64)> {
    if terminal(code) { return None; }
    let seconds = seconds.clamp(3, 300);
    let next = if seconds >= 30 && count > 1 { (index + 1) % count } else { index };
    let delay = if code == 4503 { seconds.max(15) } else { seconds };
    Some((next, delay, (delay * 2).min(300)))
}
fn shared_path(path: &str) -> bool {
    matches!(path, "/ws/all" | "/ws/cea_all" | "/ws/nied" | "/ws/snet" | "/ws/kma_station")
}
fn execute(v: &Value) -> Result<Value, String> {
    match v["op"].as_str().unwrap_or("") {
        "features" => Ok(json!({
            "version": 1,
            "lifecycle": true,
            "heartbeatPolicy": true,
            "rejectionRecord": true,
            "nativeDeadline": true,
            "periodicDeadline": true
        })),
        "endpoints" => {
            let original = v["url"].as_str().ok_or("Invalid URL")?;
            // Keep the requested server first, then use the other documented
            // server as its failover. CEA/CEA-PR has the same contract when
            // its dedicated endpoint is used.
            let endpoint = |host: &str, other: &str| {
                let prefix = format!("wss://{host}");
                original.strip_prefix(&prefix).and_then(|suffix| {
                    let path = suffix.split('?').next().unwrap_or("");
                    shared_path(path).then(|| json!([original, original.replacen(host, other, 1)]))
                })
            };
            Ok(endpoint(PRIMARY, BACKUP)
                .or_else(|| endpoint(BACKUP, PRIMARY))
                .unwrap_or_else(|| json!([original])))
        }
        "lifecycle" => {
            let mut generation = v["generation"].as_u64().ok_or("Invalid generation")?;
            let mut running = v["running"].as_bool().ok_or("Invalid running state")?;
            let mut seconds = v["seconds"].as_u64().ok_or("Invalid delay")?;
            let mut delay = None;
            let mut endpoint = v["index"].as_u64().unwrap_or(0) as usize;
            match v["event"].as_str() {
                Some("start") if !running => { running = true; seconds = 3; }
                Some("start") => {}
                Some("stop") => { running = false; generation = generation.checked_add(1).ok_or("Generation overflow")?; }
                Some("advance") if running => generation = generation.checked_add(1).ok_or("Generation overflow")?,
                Some("stable") if running => seconds = 3,
                Some("retry") if running => {
                    let code = v["code"].as_u64().unwrap_or(0) as u32;
                    let count = v["count"].as_u64().unwrap_or(1) as usize;
                    if count == 0 || endpoint >= count { return Err("Invalid endpoint count/index".into()); }
                    let (index, interval, next) = retry(endpoint, seconds, count, code).ok_or("No retry")?;
                    endpoint = index;
                    delay = Some(interval);
                    seconds = next;
                }
                _ => return Err("Invalid WHEWS lifecycle transition".into()),
            }
            Ok(json!({"generation":generation,"running":running,"seconds":seconds,"delay":delay,"index":endpoint}))
        }
        "rejection_record" => {
            let endpoint = v["endpoint"].as_str().ok_or("Invalid endpoint")?;
            let mut record = v["record"].as_object().cloned().ok_or("Invalid record")?;
            let mut code = None;
            match v["event"].as_str() {
                Some("read") => {
                    let paths = match record.get("paths") {
                        None | Some(Value::Null) => None,
                        Some(paths) => Some(paths.as_object().ok_or("Invalid paths")?),
                    };
                    if let Some(path) = paths.and_then(|paths| paths.get(endpoint)) {
                        if !path.is_null() {
                            let path = path.as_object().ok_or("Invalid entry")?;
                            if path.get("blocked").and_then(Value::as_bool) == Some(true) {
                                code = Some(path.get("code").and_then(Value::as_i64).ok_or("Invalid block code")?);
                            }
                        }
                    }
                }
                Some("block") => {
                    let mut paths = match record.get("paths") {
                        None | Some(Value::Null) => serde_json::Map::new(),
                        Some(paths) => paths.as_object().cloned().ok_or("Invalid paths")?,
                    };
                    let code = v["code"].as_i64().ok_or("Invalid block code")?;
                    paths.insert(endpoint.into(), json!({"blocked":true,"code":code}));
                    record.insert("paths".into(), Value::Object(paths));
                }
                _ => return Err("Invalid rejection record operation".into()),
            }
            Ok(json!({"record":record,"code":code}))
        }
        "heartbeat_watch" => {
            let now = v["nowUs"].as_i64().ok_or("Invalid wall clock")?;
            let previous = v["previousUs"].as_i64();
            let mut resume = v["resumeUs"].as_i64();
            if previous.is_some_and(|last| now.saturating_sub(last) > 60_000_000) {
                resume = Some(now.saturating_add(20_000_000));
            }
            Ok(json!({"previousUs":now,"resumeUs":resume,
                "mayExpire":resume.is_none_or(|end| now >= end)}))
        }
        "heartbeat_deadline" => {
            let elapsed = v["elapsedUs"].as_i64().ok_or("Invalid elapsed time")?;
            match v["kind"].as_str() {
                Some("liveness") => Ok(json!(if elapsed > 5_000_000 { "rearm" } else { "close" })),
                Some("stall") => Ok(json!(if elapsed > 90_000_000 { "close" } else { "probe" })),
                _ => Err("Unknown WHEWS heartbeat deadline".into()),
            }
        }
        "retry" => {
            let index = v["index"].as_u64().ok_or("Invalid index")? as usize;
            let count = v["count"].as_u64().filter(|n| *n > 0).ok_or("Invalid endpoint count")? as usize;
            if index >= count { return Err("Invalid endpoint index".into()); }
            let seconds = v["seconds"].as_u64().ok_or("Invalid delay")?;
            let code = v["code"].as_u64().unwrap_or(0) as u32;
            Ok(match retry(index, seconds, count, code) {
                Some((index, delay, next)) => json!({"index":index,"delay":delay,"next":next}),
                None => Value::Null,
            })
        }
        _ => Err("Unknown WHEWS connection operation".into()),
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_whews_connection_prepare(input: *const u8, len: usize, size: *mut usize) -> *mut u8 {
    if input.is_null() || size.is_null() || len > 16384 { return std::ptr::null_mut(); }
    unsafe { *size = 0; }
    std::panic::catch_unwind(|| {
        let result = serde_json::from_slice::<Value>(unsafe { std::slice::from_raw_parts(input, len) })
            .map_err(|e| e.to_string()).and_then(|v| execute(&v));
        let mut bytes = serde_json::to_vec(&result.unwrap_or_else(|error| json!({"error":error}))).unwrap().into_boxed_slice();
        unsafe { *size = bytes.len(); }
        let p = bytes.as_mut_ptr();
        std::mem::forget(bytes);
        OUTPUTS.fetch_add(1, Ordering::Relaxed);
        p
    }).unwrap_or(std::ptr::null_mut())
}
#[no_mangle]
pub unsafe extern "C" fn rq_whews_connection_free(p: *mut u8, len: usize) {
    if !p.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(p, len)) });
        OUTPUTS.fetch_sub(1, Ordering::Relaxed);
    }
}
#[no_mangle]
pub extern "C" fn rq_whews_connection_outputs() -> usize { OUTPUTS.load(Ordering::Relaxed) }

// One cancellable one-shot. Joining before the Dart listener closes ensures
// that native code can never invoke a released listener pointer.
pub struct RetryDeadline {
    cancel: std::sync::mpsc::Sender<()>,
    worker: std::thread::JoinHandle<()>,
    awaiting: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

#[no_mangle]
pub extern "C" fn rq_whews_retry_deadline_start(
    seconds: u64,
    generation: u64,
    callback: Option<extern "C" fn(u64)>,
) -> *mut RetryDeadline {
    start_deadline(seconds, generation, callback, false)
}

#[no_mangle]
pub extern "C" fn rq_whews_periodic_deadline_start(
    seconds: u64,
    generation: u64,
    callback: Option<extern "C" fn(u64)>,
) -> *mut RetryDeadline {
    start_deadline(seconds, generation, callback, true)
}

fn start_deadline(
    seconds: u64, generation: u64, callback: Option<extern "C" fn(u64)>, periodic: bool,
) -> *mut RetryDeadline {
    use std::sync::{Arc, atomic::AtomicBool, mpsc::RecvTimeoutError};
    use std::time::{Duration, Instant};
    let Some(callback) = callback else { return std::ptr::null_mut() };
    if !(1..=300).contains(&seconds) { return std::ptr::null_mut() }
    let (cancel, receiver) = std::sync::mpsc::channel();
    let awaiting = Arc::new(AtomicBool::new(false));
    let tick_pending = Arc::clone(&awaiting);
    let period = Duration::from_secs(seconds);
    let mut next = Instant::now() + period;
    let worker = std::thread::Builder::new().name("whews-local-deadline".into()).spawn(move || {
        while matches!(receiver.recv_timeout(next.saturating_duration_since(Instant::now())),
            Err(RecvTimeoutError::Timeout)) {
            if !tick_pending.swap(true, Ordering::AcqRel) { callback(generation) }
            if !periodic { break }
            let now = Instant::now();
            next += period;
            while next <= now { next += period; }
        }
    });
    match worker {
        Ok(worker) => Box::into_raw(Box::new(RetryDeadline { cancel, worker, awaiting })),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_periodic_deadline_ack(deadline: *mut RetryDeadline) {
    if let Some(deadline) = unsafe { deadline.as_ref() } {
        deadline.awaiting.store(false, Ordering::Release);
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_retry_deadline_cancel(deadline: *mut RetryDeadline) {
    if !deadline.is_null() {
        let deadline = unsafe { Box::from_raw(deadline) };
        let _ = deadline.cancel.send(());
        let _ = deadline.worker.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn heartbeat_watch_preserves_resume_window() {
        let exact = execute(&json!({"op":"heartbeat_watch","nowUs":60_000_000,"previousUs":0})).unwrap();
        assert_eq!(exact, json!({"previousUs":60_000_000,"resumeUs":null,"mayExpire":true}));
        let late = execute(&json!({"op":"heartbeat_watch","nowUs":60_000_001,"previousUs":0})).unwrap();
        assert_eq!(late, json!({"previousUs":60_000_001,"resumeUs":80_000_001,"mayExpire":false}));
        let before = execute(&json!({"op":"heartbeat_watch","nowUs":80_000_000,"previousUs":60_000_001,"resumeUs":80_000_001})).unwrap();
        assert_eq!(before["mayExpire"], false);
        let edge = execute(&json!({"op":"heartbeat_watch","nowUs":80_000_001,"previousUs":80_000_000,"resumeUs":80_000_001})).unwrap();
        assert_eq!(edge["mayExpire"], true);
    }

    #[test]
    fn anonymous_lifecycle_retries_and_invalidates_old_generation() {
        let mut state = json!({"generation":0,"running":false,"seconds":3});
        for (event, generation, running, seconds, delay) in [
            ("start", 0, true, 3, None),
            ("advance", 1, true, 3, None),
            ("advance", 2, true, 3, None),
            ("retry", 2, true, 6, Some(3)),
            ("advance", 3, true, 6, None),
            ("retry", 3, true, 12, Some(6)),
            ("stop", 4, false, 12, None),
            ("start", 4, true, 3, None),
            ("advance", 5, true, 3, None),
            ("retry", 5, true, 6, Some(3)),
            ("stable", 5, true, 3, None),
            ("retry", 5, true, 6, Some(3)),
        ] {
            state["op"] = json!("lifecycle");
            state["event"] = json!(event);
            state = execute(&state).unwrap();
            assert_eq!(state, json!({"generation":generation,"running":running,"seconds":seconds,"delay":delay,"index":0}));
        }
    }

    #[test]
    fn lifecycle_multiple_endpoints_preserves_legacy_switch_and_backoff() {
        let mut index = 0;
        let mut seconds = 3;
        for (expected_index, expected_delay) in [(0,3),(0,6),(0,12),(0,24),(1,48),(0,96)] {
            let state = execute(&json!({
                "op":"lifecycle","event":"retry","running":true,"generation":4,
                "index":index,"count":2,"seconds":seconds
            })).unwrap();
            assert_eq!(state["index"], expected_index);
            assert_eq!(state["delay"], expected_delay);
            assert_eq!(state["generation"], 4);
            index = state["index"].as_u64().unwrap();
            seconds = state["seconds"].as_u64().unwrap();
        }
    }

    #[test]
    fn rejection_record_preserves_other_endpoints_and_fails_closed_on_invalid_record() {
        let a = "ws://127.0.0.1:10001/ws/all";
        let b = "ws://127.0.0.1:10002/ws/all";
        let initial = json!({"paths":{(a):{"blocked":true,"code":4401}},"other":9});
        let state = execute(&json!({
            "op":"rejection_record","event":"block","endpoint":b,"code":4403,"record":initial
        })).unwrap();
        assert_eq!(state["record"]["paths"][a]["code"], 4401);
        assert_eq!(state["record"]["paths"][b]["code"], 4403);
        assert_eq!(state["record"]["other"], 9);
        let read = execute(&json!({"op":"rejection_record","event":"read","endpoint":a,
            "record":state["record"]})).unwrap();
        assert_eq!(read["code"], 4401);
        assert!(execute(&json!({"op":"rejection_record","event":"read","endpoint":a,
            "record":{"paths":5}})).is_err());
    }

    #[test]
    fn heartbeat_thresholds_remain_strict() {
        for (kind, limit, before, after) in [
            ("liveness", 5_000_000, "close", "rearm"),
            ("stall", 90_000_000, "probe", "close"),
        ] {
            for elapsed in [-1, limit - 1, limit, limit + 1] {
                assert_eq!(
                    execute(&json!({"op":"heartbeat_deadline","kind":kind,"elapsedUs":elapsed})).unwrap(),
                    json!(if elapsed > limit { after } else { before }),
                );
            }
        }
    }
    #[test]
    fn fan_schedule_and_auth_stop() {
        let mut index = 0;
        let mut seconds = 3;
        for expected in [(0,3),(0,6),(0,12),(0,24),(1,48),(0,96),(1,192),(0,300)] {
            let (next, delay, retry_seconds) = retry(index, seconds, 2, 0).unwrap();
            assert_eq!((next, delay), expected);
            index = next; seconds = retry_seconds;
        }
        for code in [401,403,404,429,4401,4403,4008,1008] { assert!(retry(0,300,2,code).is_none()); }
        assert_eq!(retry(0,3,2,4503), Some((0,15,30)));
        assert_eq!(retry(0,300,1,0), Some((0,300,300)));
    }
    #[test]
    fn documented_shared_endpoints_have_ordered_failover() {
        for path in ["all","nied","snet","kma_station"] {
            let result = execute(&json!({"op":"endpoints","url":format!("wss://{PRIMARY}/ws/{path}?lang=zh")})).unwrap();
            assert_eq!(result[1], format!("wss://{BACKUP}/ws/{path}?lang=zh"));
            let reverse = execute(&json!({"op":"endpoints","url":format!("wss://{BACKUP}/ws/{path}?lang=zh")})).unwrap();
            assert_eq!(reverse[1], format!("wss://{PRIMARY}/ws/{path}?lang=zh"));
        }
        for path in ["cea_all"] {
            let result = execute(&json!({"op":"endpoints","url":format!("wss://{PRIMARY}/ws/{path}")})).unwrap();
            assert_eq!(result, json!([format!("wss://{PRIMARY}/ws/{path}"), format!("wss://{BACKUP}/ws/{path}")]));
            let reverse = execute(&json!({"op":"endpoints","url":format!("wss://{BACKUP}/ws/{path}")})).unwrap();
            assert_eq!(reverse, json!([format!("wss://{BACKUP}/ws/{path}"), format!("wss://{PRIMARY}/ws/{path}")]));
        }
        for url in ["ws://localhost/ws/all","wss://api.beecld.com.evil/ws/all"] {
            assert_eq!(execute(&json!({"op":"endpoints","url":url})).unwrap(), json!([url]));
        }
        assert_eq!(host(0), PRIMARY); assert_eq!(host(1), BACKUP);
    }
}
