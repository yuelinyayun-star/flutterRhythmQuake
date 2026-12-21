//! Loopback-only HTTP fixture adapter for NIED's existing Rust station owner.
//! The socket destination is not derived from metadata, request URLs or replies.
use super::{wake, Engine};
use crate::http_transport as http;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    ffi::{c_void, CString},
    ptr,
    time::{Duration, Instant},
};

const REQUEST_IDLE: Duration = Duration::from_secs(3);
const MAX_LOCAL_REDIRECTS: u8 = 5;
const POLL_PERIOD: Duration = Duration::from_secs(1);

struct Pace {
    anchor: Instant,
    elapsed: i64,
    clock: i64,
    next: Instant,
}
impl Pace {
    fn elapsed(&self) -> i64 {
        self.anchor.elapsed().as_millis() as i64
    }
}

struct Flight {
    native: u64,
    metadata: bool,
    source: &'static str,
    path: String,
    followed: u8,
    location: Option<String>,
    status: u16,
    content_length: Option<usize>,
    bytes: Vec<u8>,
    deadline: Instant,
}

pub(super) struct Fixture {
    port: u16,
    owner_id: u64,
    client: u64,
    seen: u64,
    generation: u64,
    automatic: bool,
    pace: Option<Pace>,
    active: BTreeMap<u64, Flight>,
}

impl Fixture {
    pub(super) fn open(settings: &Value, owner_id: u64, engine: &Engine) -> Option<Self> {
        let port = u16::try_from(settings["niedGifLoopbackPort"].as_u64()?).ok()?;
        if port < 1024
            || !engine.nied_gif_shadow.as_ref()?.has_local_http()
            || settings["testing"] != true
            || settings["niedGifLoopbackHttpShadow"] != true
        {
            return None;
        }
        Some(Self {
            port,
            owner_id,
            client: 0,
            seen: 0,
            generation: 0,
            automatic: settings["niedGifLoopbackAutoPace"] == true,
            pace: None,
            active: BTreeMap::new(),
        })
    }

    pub(super) fn wait_for(&self) -> Duration {
        self.active
            .values()
            .map(|f| f.deadline)
            .chain(self.pace.as_ref().map(|p| p.next))
            .map(|t| t.saturating_duration_since(Instant::now()))
            .min()
            .unwrap_or(Duration::from_secs(86400))
    }

    fn get(&mut self, url: &str, metadata: bool) -> Option<Flight> {
        let (source, path) = if let Some(path) = url.strip_prefix("https://www.lmoni.bosai.go.jp") {
            ("https://www.lmoni.bosai.go.jp/monitor/", path)
        } else if let Some(path) = url.strip_prefix("http://www.kmoni.bosai.go.jp") {
            ("http://www.kmoni.bosai.go.jp/", path)
        } else {
            return None;
        };
        if !(path.starts_with("/img_svr/")
            || path.starts_with("/data/map_img/")
            || path.starts_with("/webservice/"))
        {
            return None;
        }
        self.get_path(source, path, metadata, 0)
    }

    fn get_path(
        &mut self,
        source: &'static str,
        path: &str,
        metadata: bool,
        followed: u8,
    ) -> Option<Flight> {
        let encoded_path = CString::new(path).ok()?;
        // Direct WinHTTP client (no proxy), disabled automatic redirect/cookie/native
        // authentication, literal loopback host. No DNS or public TLS here.
        if self.client == 0 {
            self.client =
                unsafe { http::rq_http_client_open(c"FlutterRhythmQuake/1.0".as_ptr().cast()) };
        }
        let agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
        let headers = CString::new(format!(
            "Referer: {source}\r\nUser-Agent: {agent}\r\nCache-Control: no-cache\r\nPragma: no-cache\r\n"
        )).ok()?;
        let native = unsafe {
            http::rq_http_open(
                self.client,
                c"127.0.0.1".as_ptr().cast(),
                encoded_path.as_ptr().cast(),
                c"GET".as_ptr().cast(),
                headers.as_ptr().cast(),
                ptr::null(),
                0,
                u32::from(self.port),
                0,
                self.owner_id as i64,
                std::mem::transmute::<
                    unsafe extern "C" fn(i64, *mut c_void) -> bool,
                    unsafe extern "C" fn(i64, *mut http::DartObject) -> bool,
                >(wake),
            )
        };
        (native != 0).then_some(Flight {
            native,
            metadata,
            source,
            path: path.to_owned(),
            followed,
            location: None,
            status: 0,
            content_length: None,
            bytes: Vec::new(),
            deadline: Instant::now() + REQUEST_IDLE,
        })
    }

    fn release_all(&mut self) -> Vec<u64> {
        let flights = std::mem::take(&mut self.active);
        let ids = flights.keys().copied().collect();
        for f in flights.into_values() {
            http::rq_http_release(f.native);
        }
        if self.client != 0 {
            http::rq_http_client_close(std::mem::take(&mut self.client));
        }
        ids
    }

    pub(super) fn pump(&mut self, engine: &mut Engine, mut clock: i64) {
        self.dispatch(engine, clock);
        if let Some(pace) = &mut self.pace {
            let elapsed = pace.elapsed();
            clock = pace.clock.saturating_add(elapsed);
            if Instant::now() >= pace.next {
                pace.next = Instant::now() + POLL_PERIOD;
                engine.input(
                    &json!({"type":"nied_gif_fetch_tick","generation":self.generation,
                              "elapsedMs":pace.elapsed.saturating_add(elapsed)}),
                    clock,
                );
                self.dispatch(engine, clock);
            }
        }
        let mut finished = Vec::new();
        for (&id, flight) in &mut self.active {
            if let Some(code) = flight.take_result() {
                finished.push((id, code));
            }
        }
        for (id, code) in finished {
            let Some(flight) = self.active.remove(&id) else {
                continue;
            };
            http::rq_http_release(flight.native);
            // Route redirects here, never via WinHTTP. Keep the test socket
            // destination literally fixed, even if Location names another host.
            if code == 0
                && matches!(flight.status, 301 | 302 | 303 | 307 | 308)
                && flight.followed < MAX_LOCAL_REDIRECTS
            {
                if let Some(target) = flight
                    .location
                    .as_deref()
                    .and_then(|location| self.local_redirect_path(&flight.path, location))
                {
                    if let Some(next) =
                        self.get_path(flight.source, &target, flight.metadata, flight.followed + 1)
                    {
                        self.active.insert(id, next);
                        if let Some(owner) = engine.nied_gif_shadow.as_mut() {
                            if let Some((_, _, elapsed, _)) = owner.local_http_state() {
                                owner.note_local_http(
                                    elapsed,
                                    json!({
                                        "kind":"httpRedirect","request":id,"status":flight.status,
                                        "path":target,"followed":flight.followed + 1,
                                    }),
                                );
                                engine.changed = true;
                            }
                        }
                        continue;
                    }
                }
            }
            let ok = code == 0
                && flight.status == 200
                && flight
                    .content_length
                    .is_none_or(|n| n == flight.bytes.len());
            let payload = if !ok {
                Value::Null
            } else if flight.metadata {
                String::from_utf8(flight.bytes.clone())
                    .ok()
                    .map_or(Value::Null, Value::String)
            } else {
                Value::String(STANDARD.encode(&flight.bytes))
            };
            self.complete(
                engine,
                clock,
                id,
                payload,
                json!({
                    "kind":"httpResult","request":id,"status":flight.status,"transportCode":code,
                    "complete":ok,"bodyBytes":flight.bytes.len(),
                }),
            );
            self.dispatch(engine, clock);
        }
    }

    fn local_redirect_path(&self, current: &str, target: &str) -> Option<String> {
        let target = target.trim();
        if target.is_empty() || target.chars().any(|c| c.is_control()) {
            return None;
        }
        // Use the repository's URL parser for network-path and ../ references.
        // Never carry a Location hostname, port, credentials, or scheme to GET.
        let base = url::Url::parse(&format!("http://127.0.0.1:{}{current}", self.port)).ok()?;
        let next = base.join(target).ok()?;
        if next.origin() != base.origin()
            || !next.username().is_empty()
            || next.password().is_some()
        {
            return None;
        }
        let mut path = next.path().to_owned();
        if let Some(query) = next.query() {
            path.push('?');
            path.push_str(query);
        }
        Some(path)
    }

    fn complete(&mut self, engine: &mut Engine, clock: i64, id: u64, body: Value, trace: Value) {
        let Some(owner) = engine.nied_gif_shadow.as_mut() else {
            return;
        };
        let Some((_, generation, mut elapsed, _)) = owner.local_http_state() else {
            return;
        };
        if let Some(pace) = &self.pace {
            elapsed = elapsed.max(pace.elapsed.saturating_add(pace.elapsed()));
        }
        owner.note_local_http(elapsed, trace);
        engine.changed = true;
        engine.input(
            &json!({"type":"nied_gif_fetch_reply","generation":generation,
                    "elapsedMs":elapsed,"request":id,"body":body}),
            clock,
        );
    }

    fn dispatch(&mut self, engine: &mut Engine, clock: i64) {
        for _ in 0..32 {
            let Some(owner) = engine.nied_gif_shadow.as_mut() else {
                return;
            };
            let Some((sequence, generation, elapsed, events)) = owner.local_http_state() else {
                return;
            };
            if self.seen == sequence {
                return;
            }
            self.seen = sequence;
            if self.generation != generation {
                self.release_all();
                self.generation = generation;
                self.pace = (self.automatic && owner.local_http_running()).then(|| {
                    let anchor = Instant::now();
                    Pace {
                        anchor,
                        elapsed,
                        clock,
                        next: anchor + POLL_PERIOD,
                    }
                });
            }
            let mut rejected = Vec::new();
            for event in events {
                match event["kind"].as_str() {
                    Some("fetch" | "metadata") => {
                        if let (Some(id), Some(url)) =
                            (event["request"].as_u64(), event["url"].as_str())
                        {
                            if let Some(flight) = self.get(url, event["kind"] == "metadata") {
                                self.active.insert(id, flight);
                            } else {
                                rejected.push(id);
                            }
                        }
                    }
                    Some("cancel") => {
                        if let Some(flight) = event["request"]
                            .as_u64()
                            .and_then(|id| self.active.remove(&id))
                        {
                            http::rq_http_release(flight.native);
                        }
                    }
                    Some("rotateTransport") => {
                        rejected.extend(self.release_all());
                    }
                    _ => {}
                }
                owner.note_local_http(elapsed, event);
            }
            // Explicit rotation invalidates transport completions. Notify the
            // scheduler once per cancelled lane so its physical group can end.
            for id in rejected {
                self.complete(engine,clock,id,Value::Null,json!({
                    "kind":"httpResult","request":id,"status":0,"transportCode":995,"complete":false,
                }));
            }
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.release_all();
    }
}

impl Flight {
    fn take_result(&mut self) -> Option<u32> {
        loop {
            let (mut n, mut kind, mut code, mut chunk) = (0, 0, 0, ptr::null_mut());
            let bytes = unsafe {
                http::rq_http_take(self.native, &mut n, &mut kind, &mut code, &mut chunk)
            };
            if bytes.is_null() {
                return (Instant::now() >= self.deadline).then_some(12002);
            }
            let bytes = unsafe { std::slice::from_raw_parts(bytes, n) };
            let result = match kind {
                1 => {
                    self.deadline = Instant::now() + REQUEST_IDLE;
                    let head = String::from_utf8_lossy(bytes);
                    self.status = head
                        .split_whitespace()
                        .nth(1)
                        .and_then(|s| s.parse().ok())
                        .unwrap_or(0);
                    self.location = head
                        .lines()
                        .filter_map(|line| line.split_once(':'))
                        .find(|(name, _)| name.eq_ignore_ascii_case("location"))
                        .map(|(_, location)| location.trim().to_owned());
                    self.content_length = head
                        .lines()
                        .filter_map(|line| line.split_once(':'))
                        .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
                        .and_then(|(_, len)| len.trim().parse().ok());
                    None
                }
                2 if self.bytes.len().saturating_add(n) <= crate::MAX_INPUT => {
                    self.deadline = Instant::now() + REQUEST_IDLE;
                    self.bytes.extend(bytes);
                    None
                }
                2 => Some(122),
                3 => Some(0),
                4 | 5 => Some(if code == 0 { 12029 } else { code }),
                _ => Some(13),
            };
            unsafe {
                http::rq_http_chunk_release(chunk);
            }
            if result.is_some() {
                return result;
            }
        }
    }
}
