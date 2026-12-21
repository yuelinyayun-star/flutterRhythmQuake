//! Authoritative playback scheduling state machine for WeatherPlaybackController.
//!
//! Owns play/pause, next-frame & wrap-around loop, seek/queued-frame coalescing,
//! return-to-live, error-pause recovery, and generation/request admission for
//! late catalog/frame replies. Shared identically by Windows and Android.
//!
//! Flutter executes only timers, HTTP I/O, PNG/tile decoding, and UI projection.

use serde_json::{json, Value};
use std::cell::RefCell;
use std::ffi::c_void;
use std::collections::VecDeque;
const CACHE_BYTES:usize=16*1024*1024;
const CATALOG_URLS:[&str;5]=[
    "https://d1.weather.com.cn/radar_channel/radar/json/radar_list.json?callback=readRadarList",
    "https://d1.weather.com.cn/radar_channel/prec1h/rainList.json?callback=getPreObs1h",
    "https://www.jma.go.jp/bosai/jmatile/data/nowc/targetTimes_N1.json",
    "https://www.jma.go.jp/bosai/himawari/data/satimg/targetTimes_fd.json",
    "https://data.nsmc.org.cn/nsmcapi/v1/nsmc/image/animation/datatime/mongodb?dataCode=GEO_MULT_GBAL_L2_GGM_IRX_GLL_YYYYMMDD_HHmm_4000M.PNG&hourRange=24",
];
fn png_dimensions(len:u64,h:&[u8])->Result<(u32,u32),&'static str>{
    if len<33 || h.len()<24 || !h.starts_with(&[137,80,78,71,13,10,26,10]) {return Err("Invalid PNG");}
    let w=u32::from_be_bytes(h[16..20].try_into().unwrap());
    let v=u32::from_be_bytes(h[20..24].try_into().unwrap());
    if w==0||v==0||w>8192||v>8192||w*v>20000000 {return Err("Invalid PNG dimensions");}
    Ok((w,v))
}


fn source_kind_for(key: Option<&str>) -> Option<u32> {
    match key? {
        "radarChinaLayer" => Some(0),
        "precipitationChinaLayer" => Some(1),
        "jmaRadarLayer" => Some(2),
        "jmaSatelliteCloudLayer" => Some(3),
        "nsmcSatelliteCloudLayer" => Some(4),
        _ => None,
    }
}

#[derive(Debug, Default)]
pub(crate) struct WeatherPlaybackScheduler {
    source: Option<String>,
    source_kind: Option<u32>,
    entry_count: usize,
    index: usize,
    generation: u64,
    request: u64,
    loading: bool,
    playing: bool,
    disposed: bool,
    frame_busy: bool,
    queued_frame: Option<i64>,
    error: Option<String>,
    images: VecDeque<(u64,u64)>,
}

impl WeatherPlaybackScheduler {
    fn new() -> Self {
        Self::default()
    }

    fn state_json(&self) -> Value {
        json!({
            "source": self.source,
            "sourceKind": self.source_kind,
            "supported": self.source_kind.is_some(),
            "entryCount": self.entry_count,
            "index": self.index,
            "generation": self.generation,
            "request": self.request,
            "loading": self.loading,
            "playing": self.playing,
            "disposed": self.disposed,
            "frameBusy": self.frame_busy,
            "error": self.error,
        })
    }

    fn pause_internal(&mut self, notify: bool, actions: &mut Vec<Value>) {
        if self.playing {
            actions.push(json!({"type": "releaseCloudWait"}));
            self.request += 1;
            self.loading = false;
        }
        self.playing = false;
        actions.push(json!({"type": "cancelTimer"}));
        if notify && !self.disposed {
            actions.push(json!({"type": "notify"}));
        }
    }

    pub(crate) fn handle_command(&mut self, cmd: &Value) -> Value {
        let op = cmd.get("op").and_then(Value::as_str).unwrap_or("");
        let mut actions: Vec<Value> = Vec::new();
        let mut extra = serde_json::Map::new();

        match op {
            "mediaAbi" => { extra.insert("version".to_owned(),json!(1)); }
            "catalogRequest" => {
                if let Some(url)=CATALOG_URLS.get(cmd["kind"].as_u64().unwrap_or(u64::MAX) as usize) {
                    extra.insert("url".into(),json!(url));
                }
            }
            "httpPlan" => {
                let url = cmd["url"].as_str().unwrap_or_default();
                let referer = if url.contains("weather.com.cn") {"https://www.weather.com.cn/"} else {"https://www.jma.go.jp/"};
                extra.insert("referer".into(),json!(referer));
                extra.insert("timeoutSeconds".into(),json!(25));
            }
            "httpResult" => {
                if let Some(status)=cmd["status"].as_i64().filter(|n| *n!=200) {
                    extra.insert("httpError".into(),json!(format!("HTTP {status}")));
                } else if cmd["length"].as_u64().is_some_and(|n| n>CACHE_BYTES as u64) {
                    extra.insert("formatError".into(),json!("Image is too large"));
                }
            }
            "catalogRetry" => {
                let current = cmd["generation"].as_u64()==Some(self.generation) && !self.disposed;
                let retry = cmd["kind"].as_u64()==Some(4) &&
                    cmd["message"].as_str()==Some("Connection closed before full header was received");
                extra.insert("recognized".into(),json!(retry));
                extra.insert("delayMs".into(),json!(if retry && current {300} else {0}));
            }
            "decodePngHeader" => {
                let header:Vec<u8>=cmd["header"].as_array().into_iter().flatten()
                    .filter_map(|v|v.as_u64().and_then(|n|u8::try_from(n).ok())).collect();
                let length=cmd["length"].as_u64().unwrap_or(0);
                match png_dimensions(length,&header) {
                    Ok((w,h))=>{extra.insert("width".into(),json!(w));extra.insert("height".into(),json!(h));}
                    Err(e)=>{extra.insert("formatError".into(),json!(e));}
                }
            }
            "cacheInsert" => {
                let valid = !self.disposed && cmd["generation"].as_u64()==Some(self.generation)
                    && cmd["request"].as_u64().is_none_or(|r|r==self.request);
                if let (true,Some(i),Some(len))=(valid,cmd["index"].as_u64(),cmd["length"].as_u64()) {
                    self.images.retain(|(index,_)| *index!=i);
                    self.images.push_back((i,len));
                    let mut evict=Vec::new();
                    while self.images.len()>3 || self.images.iter().map(|(_,n)|*n).sum::<u64>()>CACHE_BYTES as u64 {
                        if let Some((i,_))=self.images.pop_front(){evict.push(i);}else{break;}
                    }
                    extra.insert("accepted".into(),json!(true));
                    extra.insert("evict".into(),json!(evict));
                } else {extra.insert("accepted".into(),json!(false));}
            }
            "framePlan" => {
                match self.source_kind {
                    Some(0)=>{extra.insert("bounds".into(),json!([12.316339,69.64609,54.376029,140.209411]));}
                    Some(1)=>{extra.insert("bounds".into(),json!([18.0,73.0,55.0,136.0]));}
                    _=>{}
                }
            }
            "selectSource" => {
                let key = cmd.get("key").and_then(Value::as_str).map(str::to_owned);
                let auto_prepare = cmd
                    .get("autoPrepare")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                if !self.disposed && self.source != key {
                    actions.push(json!({"type": "releaseCloudWait"}));
                    self.queued_frame = None;
                    self.generation += 1;
                    self.request += 1;
                    self.pause_internal(false, &mut actions);
                    self.source_kind = source_kind_for(key.as_deref());
                    self.source = key;
                    self.entry_count = 0;
                    self.index = 0;
                    self.loading = false;
                    self.error = None;
                    actions.push(json!({"type": "clearEntries"}));
                    self.images.clear();
                    actions.push(json!({"type": "clearImages"}));
                    actions.push(json!({"type": "clearFrame"}));
                    actions.push(json!({"type": "notify"}));
                    if auto_prepare && self.source_kind.is_some() {
                        actions.push(json!({"type": "triggerLoad"}));
                    }
                }
            }

            "beginLoad" => {
                let preload = cmd.get("preload").and_then(Value::as_bool).unwrap_or(true);
                if self.disposed || self.source_kind.is_none() || self.loading {
                    extra.insert("accepted".to_owned(), json!(false));
                } else {
                    self.pause_internal(false, &mut actions);
                    self.generation += 1;
                    self.request += 1;
                    self.entry_count = 0;
                    self.loading = true;
                    self.error = None;
                    self.images.clear();
                    actions.push(json!({"type": "clearImages"}));
                    actions.push(json!({"type": "clearEntries"}));
                    actions.push(json!({"type": "clearFrame"}));
                    actions.push(json!({"type": "notify"}));
                    extra.insert("accepted".to_owned(), json!(true));
                    extra.insert("generation".to_owned(), json!(self.generation));
                    extra.insert("kind".to_owned(), json!(self.source_kind.unwrap()));
                    extra.insert("preload".to_owned(), json!(preload));
                }
            }

            "checkCatalogGeneration" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let accepted = !self.disposed && generation == self.generation;
                extra.insert("accepted".to_owned(), json!(accepted));
            }

            "catalogLoaded" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let entry_count = cmd
                    .get("entryCount")
                    .and_then(Value::as_u64)
                    .unwrap_or(0) as usize;
                let preload = cmd.get("preload").and_then(Value::as_bool).unwrap_or(true);
                if self.disposed || generation != self.generation {
                    extra.insert("accepted".to_owned(), json!(false));
                } else {
                    self.entry_count = entry_count;
                    self.index = if entry_count == 0 { 0 } else { entry_count - 1 };
                    if entry_count == 0 {
                        self.error = Some("上游暂未提供可播放的实况帧".to_owned());
                    }
                    let warm_indices: Vec<usize> =
                        if preload && self.source_kind.is_some_and(|k| k < 2) {
                            (0..entry_count.min(2)).collect()
                        } else {
                            Vec::new()
                        };
                    extra.insert("accepted".to_owned(), json!(true));
                    extra.insert("warmIndices".to_owned(), json!(warm_indices));
                }
            }

            "acceptWarmFrame" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let index = cmd.get("index").and_then(Value::as_u64).unwrap_or(u64::MAX) as usize;
                let accepted =
                    !self.disposed && generation == self.generation && index < self.entry_count;
                extra.insert("accepted".to_owned(), json!(accepted));
            }

            "loadFinished" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let error = cmd.get("error").and_then(Value::as_str);
                if !self.disposed && generation == self.generation {
                    if let Some(err) = error {
                        self.error = Some(format!("动画加载失败：{err}"));
                    }
                    self.loading = false;
                    actions.push(json!({"type": "notify"}));
                    extra.insert("accepted".to_owned(), json!(true));
                } else {
                    extra.insert("accepted".to_owned(), json!(false));
                }
            }

            "beginShow" => {
                let value = cmd.get("value").and_then(Value::as_i64).unwrap_or(0);
                if self.entry_count == 0 || self.disposed {
                    extra.insert("decision".to_owned(), json!("ignore"));
                } else if self.frame_busy {
                    actions.push(json!({"type": "releaseCloudWait"}));
                    self.queued_frame = Some(value);
                    self.request += 1;
                    extra.insert("decision".to_owned(), json!("queued"));
                } else {
                    self.frame_busy = true;
                    self.request += 1;
                    let max_idx = (self.entry_count - 1) as i64;
                    let next = value.clamp(0, max_idx) as usize;
                    self.loading = true;
                    self.error = None;
                    actions.push(json!({"type": "notify"}));
                    extra.insert("decision".to_owned(), json!("run"));
                    extra.insert("generation".to_owned(), json!(self.generation));
                    extra.insert("request".to_owned(), json!(self.request));
                    extra.insert("index".to_owned(), json!(next));
                    extra.insert("source".to_owned(), json!(self.source));
                    extra.insert("kind".to_owned(), json!(self.source_kind));
                }
            }

            "checkShowCurrent" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let request = cmd.get("request").and_then(Value::as_u64).unwrap_or(0);
                let accepted =
                    !self.disposed && generation == self.generation && request == self.request;
                extra.insert("accepted".to_owned(), json!(accepted));
            }

            "commitShowFrame" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let request = cmd.get("request").and_then(Value::as_u64).unwrap_or(0);
                let index = cmd.get("index").and_then(Value::as_u64).unwrap_or(0) as usize;
                if self.disposed || generation != self.generation || request != self.request {
                    extra.insert("accepted".to_owned(), json!(false));
                } else {
                    self.index = index;
                    extra.insert("accepted".to_owned(), json!(true));
                    extra.insert(
                        "waitCloudReady".to_owned(),
                        json!(self.source_kind == Some(4)),
                    );
                    extra.insert("cloudWaitSeconds".to_owned(),json!(15));
                }
            }

            "finishShow" => {
                let generation = cmd.get("generation").and_then(Value::as_u64).unwrap_or(0);
                let request = cmd.get("request").and_then(Value::as_u64).unwrap_or(0);
                let error = cmd.get("error").and_then(Value::as_str);
                let current =
                    !self.disposed && generation == self.generation && request == self.request;
                if current {
                    if let Some(err) = error {
                        self.error = Some(format!("这一帧加载失败：{err}"));
                        self.pause_internal(false, &mut actions);
                    }
                }
                self.frame_busy = false;
                if current {
                    self.loading = false;
                    actions.push(json!({"type": "notify"}));
                }
                let queued = self.queued_frame.take();
                if !self.disposed && self.entry_count > 0 {
                    if let Some(q) = queued {
                        actions.push(json!({"type": "runQueuedShow", "value": q}));
                    }
                }
            }

            "toggle" => {
                if self.playing {
                    self.pause_internal(true, &mut actions);
                    extra.insert("decision".to_owned(), json!("paused"));
                } else if self.loading || self.source_kind.is_none() || self.disposed {
                    extra.insert("decision".to_owned(), json!("noop"));
                } else if self.entry_count == 0 {
                    extra.insert("decision".to_owned(), json!("needLoad"));
                } else {
                    self.start_playback_after_load(&mut actions, &mut extra);
                }
            }

            "startPlaybackAfterLoad" => {
                self.start_playback_after_load(&mut actions, &mut extra);
            }

            "scheduleNext" => {
                actions.push(json!({"type": "cancelTimer"}));
                if self.playing && !self.disposed {
                    actions.push(json!({"type": "scheduleTimer"}));
                }
            }

            "tick" => {
                if !self.playing || self.disposed || self.entry_count == 0 {
                    actions.push(json!({"type": "cancelTimer"}));
                    extra.insert("decision".to_owned(), json!("noop"));
                } else {
                    let next = (self.index + 1) % self.entry_count;
                    extra.insert("decision".to_owned(), json!("show"));
                    extra.insert("nextIndex".to_owned(), json!(next));
                }
            }

            "pause" => {
                let notify = cmd.get("notify").and_then(Value::as_bool).unwrap_or(true);
                self.pause_internal(notify, &mut actions);
            }

            "seek" => {
                let value = cmd.get("value").and_then(Value::as_i64).unwrap_or(0);
                self.pause_internal(true, &mut actions);
                extra.insert("value".to_owned(), json!(value));
            }

            "live" => {
                if !self.disposed {
                    actions.push(json!({"type": "releaseCloudWait"}));
                    self.generation += 1;
                    self.request += 1;
                    self.queued_frame = None;
                    self.pause_internal(false, &mut actions);
                    self.loading = false;
                    self.error = None;
                    actions.push(json!({"type": "clearFrame"}));
                    actions.push(json!({"type": "notify"}));
                }
            }

            "dispose" => {
                actions.push(json!({"type": "releaseCloudWait"}));
                self.disposed = true;
                self.generation += 1;
                self.request += 1;
                self.queued_frame = None;
                self.pause_internal(false, &mut actions);
                self.images.clear();
                    actions.push(json!({"type": "clearImages"}));
            }

            "snapshot" => {}

            _ => {
                extra.insert("error".to_owned(), json!(format!("Unknown op: {op}")));
            }
        }

        let mut response = serde_json::Map::new();
        response.insert("state".to_owned(), self.state_json());
        response.insert("actions".to_owned(), Value::Array(actions));
        for (k, v) in extra {
            response.insert(k, v);
        }
        Value::Object(response)
    }

    fn start_playback_after_load(
        &mut self,
        actions: &mut Vec<Value>,
        extra: &mut serde_json::Map<String, Value>,
    ) {
        if self.disposed || self.entry_count < 2 || self.error.is_some() {
            extra.insert("decision".to_owned(), json!("noop"));
            return;
        }
        self.playing = true;
        actions.push(json!({"type": "notify"}));
        let start_index = if self.index >= self.entry_count - 1 {
            0
        } else {
            self.index
        };
        extra.insert("decision".to_owned(), json!("play"));
        extra.insert("startIndex".to_owned(), json!(start_index));
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_playback_scheduler_open() -> *mut c_void {
    std::panic::catch_unwind(|| {
        Box::into_raw(Box::new(WeatherPlaybackScheduler::new())).cast::<c_void>()
    })
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_playback_scheduler_command(
    handle: *mut c_void,
    input: *const u8,
    len: usize,
    out_size: *mut usize,
) -> *mut u8 {
    if out_size.is_null() {
        return std::ptr::null_mut();
    }
    unsafe {
        *out_size = 0;
    }
    if handle.is_null() || input.is_null() || len == 0 || len > 1024 * 1024 {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let scheduler = unsafe { &mut *(handle.cast::<WeatherPlaybackScheduler>()) };
        let raw = unsafe { std::slice::from_raw_parts(input, len) };
        let result = match serde_json::from_slice::<Value>(raw) {
            Ok(cmd) => scheduler.handle_command(&cmd),
            Err(e) => json!({
                "state": scheduler.state_json(),
                "actions": [],
                "error": format!("Invalid command JSON: {e}"),
            }),
        };
        let bytes = serde_json::to_vec(&result).unwrap().into_boxed_slice();
        unsafe {
            *out_size = bytes.len();
        }
        Box::into_raw(bytes).cast::<u8>()
    })
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_playback_scheduler_free_bytes(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        let _ = std::panic::catch_unwind(|| {
            drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
        });
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_weather_playback_scheduler_close(handle: *mut c_void) {
    if !handle.is_null() {
        let _ = std::panic::catch_unwind(|| {
            drop(unsafe { Box::from_raw(handle.cast::<WeatherPlaybackScheduler>()) });
        });
    }
}

#[cfg(any(target_arch = "wasm32", test))]
#[derive(Default)]
struct WasmBuffer {
    input: Vec<u8>,
    output: Vec<u8>,
}

#[cfg(any(target_arch = "wasm32", test))]
thread_local! {
    static WASM_BUFFER: RefCell<WasmBuffer> = RefCell::new(WasmBuffer::default());
}

#[cfg(any(target_arch = "wasm32", test))]
#[no_mangle]
pub extern "C" fn rq_weather_playback_scheduler_wasm_reserve(len: usize) -> *mut u8 {
    if len == 0 || len > 1024 * 1024 {
        return std::ptr::null_mut();
    }
    WASM_BUFFER.with_borrow_mut(|buf| {
        buf.input.clear();
        buf.input.resize(len, 0);
        buf.input.as_mut_ptr()
    })
}

#[cfg(any(target_arch = "wasm32", test))]
#[no_mangle]
pub unsafe extern "C" fn rq_weather_playback_scheduler_wasm_dispatch(
    handle: *mut c_void,
) -> *const u8 {
    if handle.is_null() {
        return std::ptr::null();
    }
    WASM_BUFFER.with_borrow_mut(|buf| {
        let scheduler = unsafe { &mut *(handle.cast::<WeatherPlaybackScheduler>()) };
        let result = match serde_json::from_slice::<Value>(&buf.input) {
            Ok(cmd) => scheduler.handle_command(&cmd),
            Err(e) => json!({
                "state": scheduler.state_json(),
                "actions": [],
                "error": format!("Invalid command JSON: {e}"),
            }),
        };
        buf.input.clear();
        buf.output.clear();
        serde_json::to_writer(&mut buf.output, &result)
            .expect("JSON serialization to Wasm buffer");
        buf.output.as_ptr()
    })
}

#[cfg(any(target_arch = "wasm32", test))]
#[no_mangle]
pub extern "C" fn rq_weather_playback_scheduler_wasm_output_len() -> usize {
    WASM_BUFFER.with_borrow(|buf| buf.output.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn load_frames(s: &mut WeatherPlaybackScheduler, source: &str, count: usize) -> u64 {
        s.handle_command(&json!({"op": "selectSource", "key": source, "autoPrepare": false}));
        let begin = s.handle_command(&json!({"op": "beginLoad", "preload": true}));
        assert_eq!(begin["accepted"], true);
        let gen = begin["generation"].as_u64().unwrap();
        let loaded = s.handle_command(&json!({
            "op": "catalogLoaded",
            "generation": gen,
            "entryCount": count,
            "preload": true
        }));
        assert_eq!(loaded["accepted"], true);
        s.handle_command(&json!({"op": "loadFinished", "generation": gen, "error": null}));
        gen
    }

    #[test]
    fn play_to_last_frame_wraps_to_zero_and_toggle_at_end_restarts_from_zero() {
        let mut s = WeatherPlaybackScheduler::new();
        load_frames(&mut s, "radarChinaLayer", 3);
        assert_eq!(s.index, 2);

        // First toggle starts at 0 because load() positions index at last frame.
        let t = s.handle_command(&json!({"op": "toggle"}));
        assert_eq!(t["decision"], "play");
        assert_eq!(t["startIndex"], 0);
        assert!(s.playing);

        // Step 0 -> 1 -> 2 -> wrap to 0.
        for expected in [0usize, 1, 2, 0] {
            let show = s.handle_command(&json!({"op": "beginShow", "value": expected}));
            assert_eq!(show["decision"], "run");
            let gen = show["generation"].as_u64().unwrap();
            let req = show["request"].as_u64().unwrap();
            let commit = s.handle_command(&json!({
                "op": "commitShowFrame",
                "generation": gen,
                "request": req,
                "index": expected
            }));
            assert_eq!(commit["accepted"], true);
            s.handle_command(&json!({
                "op": "finishShow",
                "generation": gen,
                "request": req,
                "error": null
            }));
            let tick = s.handle_command(&json!({"op": "tick"}));
            assert_eq!(tick["decision"], "show");
            assert_eq!(tick["nextIndex"], (expected + 1) % 3);
        }

        // Pause at last frame (2), then toggle resumes from 0.
        s.handle_command(&json!({"op": "seek", "value": 2}));
        let show2 = s.handle_command(&json!({"op": "beginShow", "value": 2}));
        let gen2 = show2["generation"].as_u64().unwrap();
        let req2 = show2["request"].as_u64().unwrap();
        s.handle_command(&json!({
            "op": "commitShowFrame",
            "generation": gen2,
            "request": req2,
            "index": 2
        }));
        s.handle_command(&json!({
            "op": "finishShow",
            "generation": gen2,
            "request": req2,
            "error": null
        }));
        assert_eq!(s.index, 2);
        assert!(!s.playing);

        let resume = s.handle_command(&json!({"op": "toggle"}));
        assert_eq!(resume["decision"], "play");
        assert_eq!(resume["startIndex"], 0);
    }

    #[test]
    fn pause_seek_coalescing_live_and_late_frame_rejection() {
        let mut s = WeatherPlaybackScheduler::new();
        load_frames(&mut s, "radarChinaLayer", 5);
        s.handle_command(&json!({"op": "toggle"}));

        // Slow frame 3 starts, then user pauses -> frame 3 must be rejected.
        let slow = s.handle_command(&json!({"op": "beginShow", "value": 3}));
        let gen = slow["generation"].as_u64().unwrap();
        let req = slow["request"].as_u64().unwrap();
        assert!(s.loading);

        s.handle_command(&json!({"op": "pause", "notify": true}));
        assert!(!s.playing);
        assert!(!s.loading);

        let check = s.handle_command(&json!({
            "op": "checkShowCurrent",
            "generation": gen,
            "request": req
        }));
        assert_eq!(check["accepted"], false);
        s.handle_command(&json!({
            "op": "finishShow",
            "generation": gen,
            "request": req,
            "error": null
        }));
        assert!(!s.frame_busy);

        // Rapid seek while busy: seek(1) in flight, seek(2) queued, seek(4) overwrites queue.
        let s1 = s.handle_command(&json!({"op": "beginShow", "value": 1}));
        let q2 = s.handle_command(&json!({"op": "beginShow", "value": 2}));
        let q4 = s.handle_command(&json!({"op": "beginShow", "value": 4}));
        assert_eq!(q2["decision"], "queued");
        assert_eq!(q4["decision"], "queued");

        let stale1 = s.handle_command(&json!({
            "op": "commitShowFrame",
            "generation": s1["generation"],
            "request": s1["request"],
            "index": 1
        }));
        assert_eq!(stale1["accepted"], false);

        let fin1 = s.handle_command(&json!({
            "op": "finishShow",
            "generation": s1["generation"],
            "request": s1["request"],
            "error": null
        }));
        assert!(fin1["actions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["type"] == "runQueuedShow" && a["value"] == 4));

        // Return to live invalidates in-flight show & queued frame while keeping entry_count.
        let s4 = s.handle_command(&json!({"op": "beginShow", "value": 4}));
        s.handle_command(&json!({"op": "beginShow", "value": 0}));
        let live = s.handle_command(&json!({"op": "live"}));
        assert!(live["actions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["type"] == "clearFrame"));
        assert_eq!(s.entry_count, 5);
        let stale4 = s.handle_command(&json!({
            "op": "commitShowFrame",
            "generation": s4["generation"],
            "request": s4["request"],
            "index": 4
        }));
        assert_eq!(stale4["accepted"], false);
        let fin4 = s.handle_command(&json!({
            "op": "finishShow",
            "generation": s4["generation"],
            "request": s4["request"],
            "error": null
        }));
        assert!(!fin4["actions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["type"] == "runQueuedShow"));
    }

    #[test]
    fn frame_error_pauses_and_preserves_index_until_recovery() {
        let mut s = WeatherPlaybackScheduler::new();
        load_frames(&mut s, "radarChinaLayer", 4);
        s.handle_command(&json!({"op": "toggle"}));
        let s0 = s.handle_command(&json!({"op": "beginShow", "value": 0}));
        s.handle_command(&json!({
            "op": "commitShowFrame",
            "generation": s0["generation"],
            "request": s0["request"],
            "index": 0
        }));
        s.handle_command(&json!({
            "op": "finishShow",
            "generation": s0["generation"],
            "request": s0["request"],
            "error": null
        }));
        assert_eq!(s.index, 0);
        assert!(s.playing);

        let s1 = s.handle_command(&json!({"op": "beginShow", "value": 1}));
        s.handle_command(&json!({
            "op": "finishShow",
            "generation": s1["generation"],
            "request": s1["request"],
            "error": "HTTP 503"
        }));
        assert!(!s.playing);
        assert_eq!(s.index, 0);
        assert_eq!(s.error.as_deref(), Some("这一帧加载失败：HTTP 503"));

        // Recovery via seek clears error and displays frame 2.
        s.handle_command(&json!({"op": "seek", "value": 2}));
        let s2 = s.handle_command(&json!({"op": "beginShow", "value": 2}));
        assert_eq!(s.error, None);
        s.handle_command(&json!({
            "op": "commitShowFrame",
            "generation": s2["generation"],
            "request": s2["request"],
            "index": 2
        }));
        s.handle_command(&json!({
            "op": "finishShow",
            "generation": s2["generation"],
            "request": s2["request"],
            "error": null
        }));
        assert_eq!(s.index, 2);
        assert_eq!(s.error, None);
    }

    #[test]
    fn ffi_open_command_free_close_roundtrip() {
        unsafe {
            let handle = rq_weather_playback_scheduler_open();
            assert!(!handle.is_null());
            let cmd = br#"{"op":"selectSource","key":"jmaRadarLayer","autoPrepare":false}"#;
            let mut size = 0usize;
            let out = rq_weather_playback_scheduler_command(
                handle,
                cmd.as_ptr(),
                cmd.len(),
                &mut size,
            );
            assert!(!out.is_null());
            assert!(size > 0);
            let parsed: Value =
                serde_json::from_slice(std::slice::from_raw_parts(out, size)).unwrap();
            assert_eq!(parsed["state"]["source"], "jmaRadarLayer");
            assert_eq!(parsed["state"]["supported"], true);
            rq_weather_playback_scheduler_free_bytes(out, size);
            rq_weather_playback_scheduler_close(handle);
        }
    }

    #[test]
    fn wasm_buffer_dispatch_roundtrip() {
        unsafe {
            let handle = rq_weather_playback_scheduler_open();
            assert!(!handle.is_null());
            let cmd = br#"{"op":"selectSource","key":"radarChinaLayer","autoPrepare":false}"#;
            let ptr = rq_weather_playback_scheduler_wasm_reserve(cmd.len());
            assert!(!ptr.is_null());
            std::ptr::copy_nonoverlapping(cmd.as_ptr(), ptr, cmd.len());
            let out_ptr = rq_weather_playback_scheduler_wasm_dispatch(handle);
            let out_len = rq_weather_playback_scheduler_wasm_output_len();
            assert!(!out_ptr.is_null());
            assert!(out_len > 0);
            let parsed: Value =
                serde_json::from_slice(std::slice::from_raw_parts(out_ptr, out_len)).unwrap();
            assert_eq!(parsed["state"]["source"], "radarChinaLayer");
            assert_eq!(parsed["state"]["supported"], true);
            rq_weather_playback_scheduler_close(handle);
        }
    }
}

#[cfg(any(target_arch = "wasm32", test))]
#[no_mangle]
pub extern "C" fn rq_weather_playback_media_wasm_reserve(len:usize)->*mut u8 {
    if len>4*1024*1024{return std::ptr::null_mut();}
    WASM_BUFFER.with_borrow_mut(|buf|{
        buf.input.resize(len.max(1),0);
        buf.input.as_mut_ptr()
    })
}
#[cfg(any(target_arch = "wasm32", test))]
#[no_mangle]
pub extern "C" fn rq_weather_playback_media_wasm_catalog(kind:u32,len:usize)->*const u8{
    WASM_BUFFER.with_borrow_mut(|buf|{
        buf.output.clear();
        if buf.input.is_empty()||len>buf.input.len(){return std::ptr::null();}
        let result=crate::weather_playback::catalog(kind,&buf.input[..len])
            .unwrap_or_else(|e|json!({"error":e}));
        buf.input.clear();
        serde_json::to_writer(&mut buf.output,&result).expect("weather catalog JSON");
        buf.output.as_ptr()
    })
}
