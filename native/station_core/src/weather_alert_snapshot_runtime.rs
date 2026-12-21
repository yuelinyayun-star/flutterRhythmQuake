//! Native alarmMap data boundary: unchanged alert-list normalization, byte
//! identity, snapshot lifecycle and refresh schedule. The host supplies
//! HTTP execution and clock samples; no rendering or detail fetch is touched.

#[cfg(any(windows, target_os = "android"))]
mod bridge;
#[cfg(target_arch = "wasm32")]
mod map_wasm;
#[cfg(any(windows, target_os = "android"))]
mod transport;
#[cfg(any(windows, target_os = "android", target_arch = "wasm32", test))]
mod detail;

use crate::unified_event_policy::dart_double;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::num::NonZeroU64;
use std::sync::{Arc, OnceLock};

const TTL_MS: i64 = 180_000;
const POLL_MS: u64 = 120_000;
const HTTP_TIMEOUT_MS: u64 = 12_000;

#[derive(Clone, Copy)]
pub(crate) struct Clock {
    /// Monotonic milliseconds from a fixed epoch for this instance.
    pub(crate) elapsed_ms: u64,
    /// Wall-clock epoch milliseconds, used only for existing cache freshness.
    pub(crate) wall_ms: i64,
}

#[derive(Clone, Copy, Eq, PartialEq, Ord, PartialOrd)]
struct Deadline {
    at: u64,
    order: u64,
}

#[derive(Clone, Copy)]
struct Poll {
    interval_ms: NonZeroU64,
    next: Deadline,
}
pub(crate) type Snapshot = Arc<Vec<Alert>>;

#[derive(Debug)]
pub(crate) struct Alert {
    pub(crate) id: String,
    pub(crate) aid: String,
    pub(crate) area_name: String,
    pub(crate) title: String,
    pub(crate) file_id: String,
    pub(crate) center: [f64; 2], // [latitude, longitude]
    pub(crate) signal_type: String,
    pub(crate) signal_level: String,
    pub(crate) type_code: String,
    pub(crate) level_code: String,
    pub(crate) polygons: Vec<Vec<[f64; 2]>>, // same flat ring order as Dart
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Request {
    generation: u64,
    serial: u64,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Fetch {
    AlreadyRunning,
    InFlight,
    Cached { published: bool },
    Get(Request),
}

#[derive(Debug, Eq, PartialEq)]
pub(crate) struct Wake {
    /// A waiting HTTP future timed out. A GET at the same wake can follow this.
    pub(crate) http_timed_out: bool,
    pub(crate) poll: Option<Fetch>,
}

pub(crate) struct DecodeJob {
    request: Request,
    hash: [u8; 32],
    bytes: Vec<u8>,
}

pub(crate) struct Decoded {
    request: Request,
    hash: [u8; 32],
    value: Snapshot,
}

impl DecodeJob {
    /// Can run away from the snapshot owner's ordered command loop.
    pub(crate) fn decode(self) -> Decoded {
        Decoded {
            request: self.request,
            hash: self.hash,
            value: parse(&self.bytes),
        }
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum Pending {
    Http(Request, Deadline),
    Decode(Request),
}

pub(crate) struct AlertSnapshotRuntime {
    poll: Option<Poll>,
    timer_order: u64,
    generation: u64,
    serial: u64,
    pending: Option<Pending>,
    cached: Option<(Snapshot, i64)>,
    published: Snapshot,
    digest: Option<[u8; 32]>,
    last_fetch_ms: Option<i64>,
}

impl Default for AlertSnapshotRuntime {
    fn default() -> Self {
        Self {
            poll: None,
            timer_order: 0,
            generation: 0,
            serial: 0,
            pending: None,
            cached: None,
            published: Arc::new(Vec::new()),
            digest: None,
            last_fetch_ms: None,
        }
    }
}

impl AlertSnapshotRuntime {
    pub(crate) fn is_loading(&self) -> bool {
        self.pending.is_some()
    }

    pub(crate) fn is_running(&self) -> bool {
        self.poll.is_some()
    }

    pub(crate) fn snapshot(&self) -> &Snapshot {
        &self.published
    }

    pub(crate) fn last_fetch_ms(&self) -> Option<i64> {
        self.last_fetch_ms
    }

    pub(crate) fn start(&mut self, now: Clock) -> Fetch {
        self.start_with_interval(now, NonZeroU64::new(POLL_MS).unwrap())
    }

    pub(crate) fn start_with_interval(&mut self, now: Clock, interval_ms: NonZeroU64) -> Fetch {
        if self.is_running() {
            return Fetch::AlreadyRunning;
        }
        // Start restores a fresh cache even when an old request still loads.
        // Its HTTP timer, when there is one, is registered before polling.
        let initial = self
            .restore_fresh(now.wall_ms)
            .map(|published| Fetch::Cached { published })
            .unwrap_or_else(|| self.fetch(false, now));
        self.poll = Some(Poll {
            interval_ms,
            next: self.deadline(now.elapsed_ms.saturating_add(interval_ms.get())),
        });
        initial
    }

    pub(crate) fn stop(&mut self) {
        if self.poll.take().is_some() {
            self.generation = self.generation.wrapping_add(1);
        }
        // The old service keeps the in-flight/loading bit until completion.
        // Its HTTP timeout can therefore be live even while polling is stopped.
    }

    pub(crate) fn fetch(&mut self, force: bool, now: Clock) -> Fetch {
        if self.is_loading() {
            return Fetch::InFlight;
        }
        if !force {
            if let Some(published) = self.restore_fresh(now.wall_ms) {
                return Fetch::Cached { published };
            }
        }
        self.serial = self.serial.wrapping_add(1);
        let token = Request {
            generation: self.generation,
            serial: self.serial,
        };
        let timeout = self.deadline(now.elapsed_ms.saturating_add(HTTP_TIMEOUT_MS));
        self.pending = Some(Pending::Http(token, timeout));
        Fetch::Get(token)
    }

    fn deadline(&mut self, at: u64) -> Deadline {
        self.timer_order = self.timer_order.wrapping_add(1);
        Deadline {
            at,
            order: self.timer_order,
        }
    }

    fn http_deadline(&self) -> Option<Deadline> {
        match self.pending {
            Some(Pending::Http(_, deadline)) => Some(deadline),
            _ => None,
        }
    }

    /// Wake at this monotonic instant. An in-progress parse has no timeout.
    pub(crate) fn next_deadline_ms(&self) -> Option<u64> {
        self.poll
            .map(|p| p.next)
            .into_iter()
            .chain(self.http_deadline())
            .min()
            .map(|deadline| deadline.at)
    }

    /// Dispatch ready timer(s) in deadline/registration order. Process the
    /// single periodic callback due at this wake, skipping very overdue ticks
    /// like native Dart Timer.periodic rather than bursting requests to catch up.
    /// A late response after timeout is ignored, even after the next dispatch.
    pub(crate) fn advance(&mut self, now: Clock) -> Wake {
        let ready_http = self
            .http_deadline()
            .filter(|deadline| deadline.at <= now.elapsed_ms);
        let ready_poll = self.poll.filter(|p| p.next.at <= now.elapsed_ms);
        if let (Some(timeout), Some(poll)) = (ready_http, ready_poll) {
            if poll.next < timeout {
                let result = self.tick(poll, now);
                // The request was still in flight during the periodic check.
                debug_assert_eq!(result, Fetch::InFlight);
                self.pending = None;
                return Wake {
                    http_timed_out: true,
                    poll: Some(result),
                };
            }
        }
        if ready_http.is_some() {
            self.pending = None;
        }
        Wake {
            http_timed_out: ready_http.is_some(),
            poll: ready_poll.map(|poll| self.tick(poll, now)),
        }
    }

    fn tick(&mut self, poll: Poll, now: Clock) -> Fetch {
        let decision = self.fetch(false, now);
        let interval = poll.interval_ms.get();
        let overdue = now.elapsed_ms - poll.next.at;
        let skipped = if overdue > interval {
            overdue / interval
        } else {
            0
        };
        self.poll = Some(Poll {
            next: self.deadline(
                poll.next
                    .at
                    .saturating_add(skipped.saturating_add(1).saturating_mul(interval)),
            ),
            ..poll
        });
        decision
    }

    fn restore_fresh(&mut self, wall_ms: i64) -> Option<bool> {
        let (cached, at) = self.cached.as_ref()?;
        if wall_ms.saturating_sub(*at) >= TTL_MS {
            return None;
        }
        self.last_fetch_ms = Some(*at);
        let changed = self.published.is_empty() && !Arc::ptr_eq(&self.published, cached);
        if changed {
            self.published = cached.clone();
        }
        Some(changed)
    }

    /// Return work only for a successful, presently relevant and byte-different
    /// response. Error/timeout means no HTTP status and leaves the snapshot.
    pub(crate) fn receive(
        &mut self,
        token: Request,
        status: Option<u16>,
        bytes: Vec<u8>,
        wall_ms: i64,
    ) -> Option<DecodeJob> {
        if !matches!(self.pending, Some(Pending::Http(active, _)) if active == token) {
            return None;
        }
        if token.generation != self.generation || status != Some(200) || bytes.is_empty() {
            self.pending = None;
            return None;
        }
        let hash: [u8; 32] = Sha256::digest(&bytes).into();
        if self.digest == Some(hash) {
            if let Some((_, time)) = self.cached.as_mut() {
                *time = wall_ms;
            }
            self.last_fetch_ms = Some(wall_ms);
            self.pending = None;
            return None;
        }
        self.pending = Some(Pending::Decode(token));
        Some(DecodeJob {
            request: token,
            hash,
            bytes,
        })
    }

    /// Whether subscribers receive a new object. Malformed successes set
    /// the original canonical empty value; HTTP and stale completions don't.
    pub(crate) fn complete(&mut self, decoded: Decoded, wall_ms: i64) -> bool {
        if self.pending != Some(Pending::Decode(decoded.request)) {
            return false;
        }
        self.pending = None;
        if decoded.request.generation != self.generation {
            return false;
        }
        let changed = !Arc::ptr_eq(&self.published, &decoded.value);
        self.published = decoded.value;
        self.cached = Some((self.published.clone(), wall_ms));
        self.last_fetch_ms = Some(wall_ms);
        self.digest = Some(decoded.hash);
        changed
    }
}

fn invalid_snapshot() -> Snapshot {
    static EMPTY: OnceLock<Snapshot> = OnceLock::new();
    EMPTY.get_or_init(|| Arc::new(Vec::new())).clone()
}

fn parse(bytes: &[u8]) -> Snapshot {
    // The Dart ingress explicitly permits replacement of malformed UTF-8.
    let input = String::from_utf8_lossy(bytes);
    let Ok(doc) = serde_json::from_str::<Value>(&input) else {
        return invalid_snapshot();
    };
    let Some(rows) = doc["result"]["data"].as_array() else {
        return invalid_snapshot();
    };
    // Successful empty arrays are new list objects, unlike the Dart const []
    // returned for structurally invalid responses.
    Arc::new(
        rows.iter()
            .filter_map(|row| parse_row(row.as_array()?))
            .collect(),
    )
}

fn text(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        Value::Number(n) if n.is_f64() => dart_double(n.as_f64().unwrap()),
        Value::Array(list) => format!(
            "[{}]",
            list.iter().map(dart_nested).collect::<Vec<_>>().join(", ")
        ),
        Value::Object(map) => format!(
            "{{{}}}",
            map.iter()
                .map(|(k, v)| format!("{k}: {}", dart_nested(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        v => v.to_string(),
    }
}

fn dart_nested(v: &Value) -> String {
    if v.is_null() {
        "null".into()
    } else {
        text(v)
    }
}

fn number(v: &Value) -> Option<f64> {
    match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => parse_number(s),
        _ => None,
    }
}

fn parse_number(s: &str) -> Option<f64> {
    let s = s.trim();
    match s {
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        // Reject Rust-only spellings such as inf or nan.
        s if s
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'.' | b'+' | b'-' | b'e' | b'E')) =>
        {
            s.parse().ok()
        }
        _ => None,
    }
}

fn split_file(file: &str) -> (&str, &str, &str) {
    let file = match file.len().checked_sub(5) {
        Some(i)
            if file
                .get(i..)
                .is_some_and(|s| s.eq_ignore_ascii_case(".html")) =>
        {
            &file[..i]
        }
        _ => file,
    };
    let mut fields = file.split('-');
    if let (Some(aid), Some(stamp), Some(token), None) =
        (fields.next(), fields.next(), fields.next(), fields.next())
    {
        if (5..=9).contains(&aid.len())
            && stamp.len() == 14
            && token.len() == 4
            && aid
                .bytes()
                .chain(stamp.bytes())
                .chain(token.bytes())
                .all(|b| b.is_ascii_digit())
        {
            return (aid, &token[..2], &token[2..]);
        }
    }
    ("", "", "")
}

fn signal(code: &str) -> Option<&'static str> {
    Some(match code {
        "01" => "台风",
        "02" => "暴雨",
        "03" => "暴雪",
        "04" => "寒潮",
        "05" => "大风",
        "06" => "沙尘暴",
        "07" => "高温",
        "08" => "干旱",
        "09" => "雷电",
        "10" => "冰雹",
        "11" => "霜冻",
        "12" => "大雾",
        "13" => "霾",
        "14" => "道路结冰",
        "91" => "寒冷",
        "92" => "灰霾",
        "93" => "雷雨大风",
        "94" => "森林火险",
        "95" => "降温",
        "96" => "道路冰雪",
        "97" => "干热风",
        "98" => "空气重污染",
        "99" => "低温",
        _ => return None,
    })
}

fn level(code: &str) -> &'static str {
    match code {
        "01" => "蓝色",
        "02" => "黄色",
        "03" => "橙色",
        "04" => "红色",
        "05" | "91" => "白色",
        _ => "",
    }
}

fn source_label(title: &str) -> Option<&str> {
    for (start, _) in title.match_indices("发布") {
        let suffix = &title[start + "发布".len()..];
        let word = suffix
            .split(|c: char| c.is_whitespace() || c == '[' || c == ']')
            .next()
            .unwrap_or("");
        let color = ["蓝色预警", "黄色预警", "橙色预警", "红色预警", "白色预警"]
            .into_iter()
            .filter_map(|color| {
                word.match_indices(color)
                    .find_map(|(i, _)| (i > 0).then_some(i))
            })
            .min();
        if let Some(end) = color {
            return Some(&word[..end]);
        }
    }
    None
}

fn point_string(v: &str) -> Option<[f64; 2]> {
    let v = v.trim();
    let (at, sep) = v
        .char_indices()
        .find(|(_, c)| *c == ',' || c.is_whitespace())?;
    let mut rest = &v[at + sep.len_utf8()..];
    if sep.is_whitespace() {
        rest = rest.trim_start_matches(char::is_whitespace);
    }
    let lng = parse_number(&v[..at])?;
    let lat = parse_number(rest.split(|c: char| c == ',' || c.is_whitespace()).next()?)?;
    Some([lat, lng])
}

fn parse_ring(v: &Value, rings: &mut Vec<Vec<[f64; 2]>>) {
    let Some(items) = v.as_array() else {
        return;
    };
    let points: Vec<_> = items
        .iter()
        .filter_map(|p| {
            if let Some(text) = p.as_str() {
                point_string(text)
            } else {
                let pair = p.as_array()?;
                Some([number(pair.get(1)?)?, number(pair.first()?)?])
            }
        })
        .collect();
    if !points.is_empty() {
        rings.push(points);
    }
}

fn parse_row(row: &[Value]) -> Option<Alert> {
    if row.len() < 8 {
        return None;
    }
    let lng = number(&row[2])?;
    let lat = number(&row[3])?;
    let area_name = text(&row[0]);
    let file_id = text(&row[1]);
    let title = text(&row[6]);
    let id = text(&row[4]);
    let (aid, kind, grade) = split_file(&file_id);
    let signal_type = signal(kind)
        .or_else(|| source_label(&title))
        .unwrap_or("")
        .to_owned();
    let mut polygons = Vec::new();
    let geom = &row[7];
    if let Some(coords) = geom["coordinates"].as_array() {
        match geom["type"].as_str() {
            Some("Polygon") => {
                for ring in coords {
                    parse_ring(ring, &mut polygons);
                }
            }
            Some("MultiPolygon") => {
                for poly in coords.iter().filter_map(Value::as_array) {
                    for ring in poly {
                        parse_ring(ring, &mut polygons);
                    }
                }
            }
            _ => {}
        }
    }
    Some(Alert {
        id: if id.is_empty() {
            format!("{},{},{}", dart_double(lat), dart_double(lng), title)
        } else {
            id
        },
        area_name,
        title,
        center: [lat, lng],
        signal_type,
        signal_level: level(grade).into(),
        aid: aid.into(),
        type_code: kind.into(),
        level_code: grade.into(),
        file_id,
        polygons,
    })
}

#[cfg(test)]
#[path = "weather_alert_snapshot_runtime/tests.rs"]
mod tests;
