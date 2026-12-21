//! Native runtime for CMA home-page current weather (`CmaLocalWeatherService`).
//! Owns nearest-station selection, 5 km anchor debouncing, cached station
//! validation, 5-minute refresh/retry scheduling, 20s/15s HTTP deadlines,
//! stale-revision invalidation, and CMA directory/observation parsing.

#[cfg(target_arch = "wasm32")]
mod web_map;

use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};

const STATION_DIRECTORY_URL: &str = "https://weather.cma.cn/api/map/weather/1";
const OBSERVATION_BASE_URL: &str = "https://weather.cma.cn/api/now/";
const REFRESH_MS: u64 = 300_000;
const DIRECTORY_TIMEOUT_MS: u64 = 20_000;
const OBSERVATION_TIMEOUT_MS: u64 = 15_000;
const ANCHOR_RADIUS_KM: f64 = 5.0;

#[derive(Clone, Debug, PartialEq)]
struct Station {
    id: String,
    name: String,
    latitude: f64,
    longitude: f64,
}

impl Station {
    fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "latitude": self.latitude,
            "longitude": self.longitude,
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct Deadline {
    at: u64,
    order: u64,
}

#[derive(Clone, Copy)]
enum TimerKind {
    RetryStart(f64, f64),
    PeriodicRefresh,
}

struct ScheduledTimer {
    deadline: Deadline,
    kind: TimerKind,
}

struct PrefsReadPending {
    revision: u64,
    call: u64,
    lat: f64,
    lng: f64,
}

struct PrefsSavePending {
    revision: u64,
    call: u64,
}

struct DirectoryPending {
    id: u64,
    revision: u64,
    call: u64,
    lat: f64,
    lng: f64,
    deadline: Deadline,
}

struct ObservationPending {
    id: u64,
    revision: u64,
    call: u64,
    station: Station,
    deadline: Deadline,
}

fn haversine_km(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    const R: f64 = 6371.0;
    let d_lat = (lat2 - lat1) * std::f64::consts::PI / 180.0;
    let d_lon = (lon2 - lon1) * std::f64::consts::PI / 180.0;
    let a = (d_lat / 2.0).sin().powi(2)
        + (lat1 * std::f64::consts::PI / 180.0).cos()
            * (lat2 * std::f64::consts::PI / 180.0).cos()
            * (d_lon / 2.0).sin().powi(2);
    let c = 2.0 * a.sqrt().atan2((1.0 - a).sqrt());
    R * c
}

fn valid_station_id(id: &str) -> bool {
    matches!(id.len(), 3..=16)
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn valid_coord(lat: f64, lng: f64) -> bool {
    lat.is_finite()
        && lng.is_finite()
        && (-90.0..=90.0).contains(&lat)
        && (-180.0..=180.0).contains(&lng)
}

fn cma_text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => s.trim().to_owned(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => b.to_string(),
        _ => String::new(),
    }
}

fn cma_double(value: &Value) -> Option<f64> {
    if let Some(n) = value.as_f64() {
        return n.is_finite().then_some(n);
    }
    let text = cma_text(value);
    if text.is_empty() {
        return None;
    }
    text.parse::<f64>().ok().filter(|v| v.is_finite())
}

fn cma_int(value: &Value) -> Option<i64> {
    if let Some(n) = value.as_i64() {
        return Some(n);
    }
    if let Some(u) = value.as_u64() {
        return i64::try_from(u).ok();
    }
    if let Some(f) = value.as_f64() {
        if f.is_finite() {
            return Some(f as i64);
        }
    }
    cma_text(value).parse::<i64>().ok()
}

fn cma_datetime_wire(value: &Value) -> Value {
    let text = cma_text(value);
    if text.is_empty() {
        return Value::Null;
    }
    json!(text.replace('/', "-"))
}

fn alarm_display_text(signal_type: &str, signal_level: &str, title: &str) -> String {
    if !signal_type.is_empty() && !signal_level.is_empty() {
        format!("{signal_type}{signal_level}预警")
    } else if !signal_type.is_empty() {
        signal_type.to_owned()
    } else {
        title.to_owned()
    }
}

fn alarm_severity_rank(severity: &str, signal_level: &str) -> i32 {
    match severity.to_ascii_uppercase().as_str() {
        "RED" => return 4,
        "ORANGE" => return 3,
        "YELLOW" => return 2,
        "BLUE" => return 1,
        _ => {}
    }
    match signal_level {
        "红色" => 4,
        "橙色" => 3,
        "黄色" => 2,
        "蓝色" => 1,
        _ => 0,
    }
}

fn parse_alarms(raw: &Value) -> Vec<Value> {
    let mut rows: Vec<&serde_json::Map<String, Value>> = Vec::new();
    if let Some(list) = raw.as_array() {
        for item in list {
            if let Some(map) = item.as_object() {
                rows.push(map);
            }
        }
    } else if let Some(map) = raw.as_object() {
        rows.push(map);
    }

    let mut parsed: Vec<(i32, Value)> = Vec::new();
    for row in rows {
        let get = |k: &str| row.get(k).unwrap_or(&Value::Null);
        let id = cma_text(get("id"));
        let title = cma_text(get("title"));
        let signal_type = cma_text(get("signaltype"));
        let signal_level = cma_text(get("signallevel"));
        let severity = cma_text(get("severity"));
        if alarm_display_text(&signal_type, &signal_level, &title).is_empty() {
            continue;
        }
        let rank = alarm_severity_rank(&severity, &signal_level);
        parsed.push((
            rank,
            json!({
                "id": id,
                "title": title,
                "signalType": signal_type,
                "signalLevel": signal_level,
                "severity": severity,
                "effective": cma_datetime_wire(get("effective")),
            }),
        ));
    }
    parsed.sort_by(|a, b| b.0.cmp(&a.0));
    parsed.into_iter().map(|(_, v)| v).collect()
}

fn parse_directory(bytes: &[u8], lat: f64, lng: f64) -> (Vec<Value>, Option<Station>) {
    let Ok(decoded) = serde_json::from_slice::<Value>(bytes) else {
        return (Vec::new(), None);
    };
    if cma_int(&decoded["code"]) != Some(0) {
        return (Vec::new(), None);
    }
    let Some(rows) = decoded["data"]["city"].as_array() else {
        return (Vec::new(), None);
    };

    let mut summaries = Vec::with_capacity(rows.len());
    let mut nearest: Option<Station> = None;
    let mut nearest_distance = f64::INFINITY;

    for raw in rows {
        let Some(cols) = raw.as_array() else {
            continue;
        };
        if cols.len() < 6 {
            continue;
        }
        let id = cma_text(&cols[0]);
        let name = cma_text(&cols[1]);
        let Some(st_lat) = cma_double(&cols[4]) else {
            continue;
        };
        let Some(st_lng) = cma_double(&cols[5]) else {
            continue;
        };
        if !valid_station_id(&id) || name.is_empty() || !valid_coord(st_lat, st_lng) {
            continue;
        }

        let temp = cols.get(6).and_then(cma_double).filter(|&v| v <= 9000.0);
        let weather = cols.get(7).map(cma_text).unwrap_or_default();
        let weather_code = cols.get(8).and_then(cma_int);
        let raw_wd = cols.get(9).map(cma_text).unwrap_or_default();
        let wind_direction = if raw_wd == "9999" {
            String::new()
        } else {
            raw_wd
        };
        let raw_ws = cols.get(10).map(cma_text).unwrap_or_default();
        let wind_scale = if raw_ws == "9999" {
            String::new()
        } else {
            raw_ws
        };
        let min_temp = cols.get(11).and_then(cma_double).filter(|&v| v <= 9000.0);
        let province_code = cols.get(16).map(cma_text).unwrap_or_default();
        let admin_code = cols.get(17).map(cma_text).unwrap_or_default();

        summaries.push(json!({
            "id": id,
            "name": name,
            "latitude": st_lat,
            "longitude": st_lng,
            "temperature": temp,
            "weather": weather,
            "weatherCode": weather_code,
            "windDirection": wind_direction,
            "windScale": wind_scale,
            "minTemperature": min_temp,
            "provinceCode": province_code,
            "adminCode": admin_code,
        }));

        let distance = haversine_km(lat, lng, st_lat, st_lng);
        if distance < nearest_distance {
            nearest_distance = distance;
            nearest = Some(Station {
                id,
                name,
                latitude: st_lat,
                longitude: st_lng,
            });
        }
    }

    (summaries, nearest)
}

fn parse_observation(bytes: &[u8], fallback: &Station) -> Option<Value> {
    let decoded = serde_json::from_slice::<Value>(bytes).ok()?;
    if !decoded.is_object() || cma_int(&decoded["code"]) != Some(0) {
        return None;
    }
    let data = decoded.get("data")?.as_object()?;
    let now = data.get("now")?.as_object()?;
    let location = data.get("location").and_then(Value::as_object);

    let loc_get = |k: &str| location.and_then(|m| m.get(k)).unwrap_or(&Value::Null);
    let now_get = |k: &str| now.get(k).unwrap_or(&Value::Null);

    let raw_id = cma_text(loc_get("id"));
    let raw_name = cma_text(loc_get("name"));
    let station = Station {
        id: if raw_id.is_empty() {
            fallback.id.clone()
        } else {
            raw_id
        },
        name: if raw_name.is_empty() {
            fallback.name.clone()
        } else {
            raw_name
        },
        latitude: fallback.latitude,
        longitude: fallback.longitude,
    };

    Some(json!({
        "station": station.to_json(),
        "locationPath": cma_text(loc_get("path")),
        "precipitation": cma_double(now_get("precipitation")),
        "temperature": cma_double(now_get("temperature")),
        "pressure": cma_double(now_get("pressure")),
        "humidity": cma_double(now_get("humidity")),
        "windDirection": cma_text(now_get("windDirection")),
        "windDirectionDegree": cma_double(now_get("windDirectionDegree")),
        "windSpeed": cma_double(now_get("windSpeed")),
        "windScale": cma_text(now_get("windScale")),
        "feelsLike": cma_double(now_get("feelst")),
        "observedAt": cma_datetime_wire(data.get("lastUpdate").unwrap_or(&Value::Null)),
        "alarms": parse_alarms(data.get("alarm").unwrap_or(&Value::Null)),
    }))
}

#[derive(Default)]
struct Runtime {
    output: VecDeque<Value>,
    revision: u64,
    station: Option<Station>,
    anchor: Option<(f64, f64)>,
    observation: Option<Value>,
    external_has_observation: bool,
    summaries_by_id: HashMap<String, Value>,
    timer: Option<ScheduledTimer>,
    prefs_reads: HashMap<u64, PrefsReadPending>,
    prefs_saves: HashMap<u64, PrefsSavePending>,
    pending_dir: HashMap<u64, DirectoryPending>,
    pending_obs: HashMap<u64, ObservationPending>,
    serial: u64,
    order: u64,
}

impl Runtime {
    fn next_serial(&mut self) -> u64 {
        self.serial = self.serial.wrapping_add(1);
        self.serial
    }

    fn deadline(&mut self, now: u64, interval: u64) -> Deadline {
        self.order = self.order.wrapping_add(1);
        Deadline {
            at: now.saturating_add(interval),
            order: self.order,
        }
    }

    fn emit(&mut self, value: Value) {
        self.output.push_back(value);
    }

    fn done(&mut self, call: u64) {
        if call != 0 {
            self.emit(json!({"type": "done", "call": call}));
        }
    }

    fn emit_state(&mut self, status: &str, station: Option<&Station>, observation: Option<&Value>) {
        self.emit(json!({
            "type": "state",
            "status": status,
            "station": station.map(Station::to_json),
            "observation": observation.cloned(),
        }));
    }

    fn has_pending(&self) -> bool {
        !self.prefs_reads.is_empty()
            || !self.prefs_saves.is_empty()
            || !self.pending_dir.is_empty()
            || !self.pending_obs.is_empty()
    }

    fn start_for_location(&mut self, lat: f64, lng: f64, now: u64, call: u64) {
        if !valid_coord(lat, lng) {
            self.clear_location();
            self.done(call);
            return;
        }
        if self.station.is_some() {
            if let Some((prev_lat, prev_lng)) = self.anchor {
                if haversine_km(prev_lat, prev_lng, lat, lng) <= ANCHOR_RADIUS_KM {
                    if self.observation.is_none() && !self.external_has_observation {
                        self.refresh_now(now, call);
                    } else {
                        self.done(call);
                    }
                    return;
                }
            }
        }

        self.revision = self.revision.wrapping_add(1);
        let revision = self.revision;
        self.timer = None;
        self.station = None;
        self.observation = None;
        self.external_has_observation = false;
        self.anchor = Some((lat, lng));
        self.emit_state("resolvingStation", None, None);

        let id = self.next_serial();
        self.prefs_reads.insert(
            id,
            PrefsReadPending {
                revision,
                call,
                lat,
                lng,
            },
        );
        self.emit(json!({"type": "read_prefs", "id": id}));
    }

    fn clear_location(&mut self) {
        self.revision = self.revision.wrapping_add(1);
        self.timer = None;
        self.station = None;
        self.anchor = None;
        self.observation = None;
        self.external_has_observation = false;
        self.emit_state("noLocation", None, None);
    }

    fn pause(&mut self, clear_state: bool) {
        self.revision = self.revision.wrapping_add(1);
        self.timer = None;
        self.station = None;
        self.anchor = None;
        if clear_state {
            self.observation = None;
            self.external_has_observation = false;
            self.emit_state("idle", None, None);
        }
    }

    fn ingest_external_state(&mut self, has_observation: bool) {
        self.external_has_observation = has_observation;
        if !has_observation {
            self.observation = None;
        }
    }

    fn on_prefs_read(&mut self, id: u64, bytes: &[u8], now: u64) {
        let Some(req) = self.prefs_reads.remove(&id) else {
            return;
        };
        if req.revision != self.revision {
            self.done(req.call);
            return;
        }
        if let Some(station) = Self::validate_cached_prefs(bytes, req.lat, req.lng) {
            self.on_station_resolved(req.revision, req.call, req.lat, req.lng, station);
            return;
        }
        let get_id = self.next_serial();
        let deadline = self.deadline(now, DIRECTORY_TIMEOUT_MS);
        self.pending_dir.insert(
            get_id,
            DirectoryPending {
                id: get_id,
                revision: req.revision,
                call: req.call,
                lat: req.lat,
                lng: req.lng,
                deadline,
            },
        );
        self.emit(json!({
            "type": "get",
            "id": get_id,
            "kind": "directory",
            "url": STATION_DIRECTORY_URL,
        }));
    }

    fn validate_cached_prefs(bytes: &[u8], lat: f64, lng: f64) -> Option<Station> {
        let value = serde_json::from_slice::<Value>(bytes).ok()?;
        let anchor_lat = cma_double(&value["anchorLat"])?;
        let anchor_lng = cma_double(&value["anchorLng"])?;
        let st_lat = cma_double(&value["stationLat"])?;
        let st_lng = cma_double(&value["stationLng"])?;
        let st_id = cma_text(&value["stationId"]);
        let st_name = cma_text(&value["stationName"]);
        if !valid_station_id(&st_id) || st_name.is_empty() {
            return None;
        }
        if haversine_km(anchor_lat, anchor_lng, lat, lng) > ANCHOR_RADIUS_KM {
            return None;
        }
        Some(Station {
            id: st_id,
            name: st_name,
            latitude: st_lat,
            longitude: st_lng,
        })
    }

    fn on_directory_reply(&mut self, id: u64, status: u32, bytes: &[u8], now: u64) {
        let Some(req) = self.pending_dir.remove(&id) else {
            return;
        };
        if req.revision != self.revision {
            self.done(req.call);
            return;
        }
        let station = if status == 200 {
            let (summaries, nearest) = parse_directory(bytes, req.lat, req.lng);
            if !summaries.is_empty() {
                self.summaries_by_id.clear();
                for s in &summaries {
                    if let Some(sid) = s["id"].as_str() {
                        self.summaries_by_id.insert(sid.to_owned(), s.clone());
                    }
                }
                self.emit(json!({"type": "directory", "summaries": summaries}));
            }
            nearest
        } else {
            None
        };

        let Some(station) = station else {
            self.station = None;
            self.emit_state("failed", None, None);
            self.timer = Some(ScheduledTimer {
                deadline: self.deadline(now, REFRESH_MS),
                kind: TimerKind::RetryStart(req.lat, req.lng),
            });
            self.done(req.call);
            return;
        };

        self.on_station_resolved(req.revision, req.call, req.lat, req.lng, station);
    }

    fn on_station_resolved(
        &mut self,
        revision: u64,
        call: u64,
        lat: f64,
        lng: f64,
        station: Station,
    ) {
        self.station = Some(station.clone());
        let save_id = self.next_serial();
        self.prefs_saves
            .insert(save_id, PrefsSavePending { revision, call });
        self.emit(json!({
            "type": "save_prefs",
            "id": save_id,
            "lat": lat,
            "lng": lng,
            "station": station.to_json(),
        }));
    }

    fn on_prefs_saved(&mut self, id: u64, now: u64) {
        let Some(req) = self.prefs_saves.remove(&id) else {
            return;
        };
        if req.revision != self.revision {
            self.done(req.call);
            return;
        }
        self.timer = Some(ScheduledTimer {
            deadline: self.deadline(now, REFRESH_MS),
            kind: TimerKind::PeriodicRefresh,
        });
        self.refresh_now(now, req.call);
    }

    fn refresh_now(&mut self, now: u64, call: u64) {
        let Some(station) = self.station.clone() else {
            self.done(call);
            return;
        };
        let revision = self.revision;
        if self
            .pending_obs
            .values()
            .any(|p| p.revision == revision && p.station.id == station.id)
        {
            self.done(call);
            return;
        }
        let previous = self.observation.clone();
        let status = if previous.is_none() {
            "loading"
        } else {
            "ready"
        };
        self.emit_state(status, Some(&station), previous.as_ref());

        let get_id = self.next_serial();
        let deadline = self.deadline(now, OBSERVATION_TIMEOUT_MS);
        let url = format!("{OBSERVATION_BASE_URL}{}", station.id);
        self.pending_obs.insert(
            get_id,
            ObservationPending {
                id: get_id,
                revision,
                call,
                station,
                deadline,
            },
        );
        self.emit(json!({
            "type": "get",
            "id": get_id,
            "kind": "observation",
            "url": url,
        }));
    }

    fn on_observation_reply(&mut self, id: u64, status: u32, bytes: &[u8]) {
        let Some(req) = self.pending_obs.remove(&id) else {
            return;
        };
        if req.revision != self.revision
            || self.station.as_ref().map(|s| s.id.as_str()) != Some(req.station.id.as_str())
        {
            self.done(req.call);
            return;
        }

        if status == 200 {
            if let Some(obs) = parse_observation(bytes, &req.station) {
                self.observation = Some(obs.clone());
                self.external_has_observation = false;
                let obs_station = Station {
                    id: obs["station"]["id"].as_str().unwrap_or(&req.station.id).into(),
                    name: obs["station"]["name"]
                        .as_str()
                        .unwrap_or(&req.station.name)
                        .into(),
                    latitude: req.station.latitude,
                    longitude: req.station.longitude,
                };
                self.emit(json!({
                    "type": "observation_cache",
                    "stationId": req.station.id,
                    "observation": obs,
                }));
                self.emit_state("ready", Some(&obs_station), Some(&obs));
                self.done(req.call);
                return;
            }
        }

        // Failure or invalid payload: keep previous observation, or degrade to
        // directory summary if available.
        let mut fallback = self.observation.clone();
        if fallback.is_none() {
            if let Some(summary) = self.summaries_by_id.get(&req.station.id) {
                fallback = Some(json!({
                    "station": req.station.to_json(),
                    "locationPath": summary["name"],
                    "precipitation": Value::Null,
                    "temperature": summary["temperature"],
                    "pressure": Value::Null,
                    "humidity": Value::Null,
                    "windDirection": summary["windDirection"],
                    "windDirectionDegree": Value::Null,
                    "windSpeed": Value::Null,
                    "windScale": summary["windScale"],
                    "feelsLike": Value::Null,
                    "observedAt": Value::Null,
                    "useCurrentWallTime": true,
                    "alarms": [],
                }));
            }
        }
        if fallback.is_some() {
            self.observation = fallback.clone();
        }
        let state_status = if fallback.is_none() {
            "failed"
        } else {
            "ready"
        };
        self.emit_state(state_status, Some(&req.station), fallback.as_ref());
        self.done(req.call);
    }

    fn nearest_event(&self) -> Option<(Deadline, u8, u64)> {
        let dir = self
            .pending_dir
            .values()
            .map(|p| (p.deadline, 1u8, p.id));
        let obs = self
            .pending_obs
            .values()
            .map(|p| (p.deadline, 2u8, p.id));
        let timer = self.timer.as_ref().map(|t| (t.deadline, 3u8, 0u64));
        dir.chain(obs).chain(timer).min_by_key(|e| e.0)
    }

    fn next_deadline(&self) -> Option<u64> {
        self.nearest_event().map(|e| e.0.at)
    }

    fn advance(&mut self, now: u64, manual: bool) {
        while let Some((deadline, kind, id)) = self.nearest_event().filter(|e| e.0.at <= now) {
            let at = if manual { deadline.at } else { now };
            match kind {
                1 => self.on_directory_reply(id, 0, &[], at),
                2 => self.on_observation_reply(id, 0, &[]),
                3 => {
                    let Some(scheduled) = self.timer.take() else {
                        continue;
                    };
                    match scheduled.kind {
                        TimerKind::RetryStart(lat, lng) => {
                            self.start_for_location(lat, lng, at, 0);
                        }
                        TimerKind::PeriodicRefresh => {
                            let lag = at.saturating_sub(deadline.at);
                            let missed = if lag > REFRESH_MS {
                                lag / REFRESH_MS
                            } else {
                                0
                            };
                            self.timer = Some(ScheduledTimer {
                                deadline: self.deadline(
                                    deadline.at,
                                    REFRESH_MS.saturating_mul(missed.saturating_add(1)),
                                ),
                                kind: TimerKind::PeriodicRefresh,
                            });
                            self.refresh_now(at, 0);
                        }
                    }
                }
                _ => break,
            }
            if deadline.at == u64::MAX {
                break;
            }
        }
    }
}

#[cfg(any(windows, target_os = "android"))]
mod ffi {
    use super::*;
    use std::{
        ffi::c_void,
        ptr, slice,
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
        runtime: Runtime,
        epoch: Instant,
        manual: Option<u64>,
        closed: bool,
        retiring: bool,
        retirement_sent: bool,
    }

    impl State {
        fn now(&self) -> u64 {
            self.manual
                .unwrap_or_else(|| self.epoch.elapsed().as_millis() as u64)
        }

        fn due(&mut self) {
            self.runtime.advance(self.now(), self.manual.is_some());
            self.retire_if_idle();
        }

        fn retire_if_idle(&mut self) {
            if self.retiring && !self.retirement_sent && !self.runtime.has_pending() {
                self.retirement_sent = true;
                self.runtime.emit(json!({"type": "retired"}));
            }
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
            // SAFETY: copy-only scalar wakeup to the owning Dart isolate port.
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
                let delay = Duration::from_millis(deadline.saturating_sub(state.now()));
                state = shared.wake.wait_timeout(state, delay).unwrap().0;
            } else {
                state = shared.wake.wait(state).unwrap();
            }
        }
    }

    #[no_mangle]
    pub extern "C" fn rq_cma_local_weather_open(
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
            .name("rq-cma-local-weather".into())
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
    pub unsafe extern "C" fn rq_cma_local_weather_control(
        handle: *mut Handle,
        op: u32,
        call: u64,
        latitude: f64,
        longitude: f64,
        arg: u64,
        elapsed: u64,
    ) -> u32 {
        // SAFETY: owning Dart isolate serializes calls on Handle.
        let Some(handle) = (unsafe { handle.as_ref() }) else {
            return 0;
        };
        let mut state = handle.shared.state.lock().unwrap();
        if op == 5 {
            let Some(previous) = state.manual else {
                return 0;
            };
            if elapsed < previous {
                return 0;
            }
            state.manual = Some(elapsed);
        }
        state.due();
        let now = state.now();
        match op {
            1 => state.runtime.start_for_location(latitude, longitude, now, call),
            2 => state.runtime.refresh_now(now, call),
            3 => state.runtime.clear_location(),
            4 => state.runtime.pause(arg != 0),
            5 => {}
            6 => state.runtime.ingest_external_state(arg != 0),
            7 => {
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
    pub unsafe extern "C" fn rq_cma_local_weather_reply(
        handle: *mut Handle,
        op: u32,
        id: u64,
        status: u32,
        input: *const u8,
        len: usize,
    ) -> u32 {
        // SAFETY: owning Dart isolate borrows input for this synchronous call.
        let Some(handle) = (unsafe { handle.as_ref() }) else {
            return 0;
        };
        if input.is_null() || len > isize::MAX as usize {
            return 0;
        }
        let bytes = unsafe { slice::from_raw_parts(input, len) };
        let mut state = handle.shared.state.lock().unwrap();
        state.due();
        let now = state.now();
        match op {
            1 => state.runtime.on_prefs_read(id, bytes, now),
            2 => state.runtime.on_prefs_saved(id, now),
            3 => {
                if state.runtime.pending_dir.contains_key(&id) {
                    state.runtime.on_directory_reply(id, status, bytes, now);
                } else {
                    state.runtime.on_observation_reply(id, status, bytes);
                }
            }
            _ => return 0,
        }
        state.retire_if_idle();
        drop(state);
        handle.shared.wake.notify_one();
        1
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_cma_local_weather_take(
        handle: *mut Handle,
        len: *mut usize,
    ) -> *const u8 {
        // SAFETY: take/close are serialized on the owning Dart isolate.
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
    pub unsafe extern "C" fn rq_cma_local_weather_close(handle: *mut c_void) {
        if handle.is_null() {
            return;
        }
        // SAFETY: explicit disposal detaches the native finalizer.
        let handle = unsafe { Box::from_raw(handle.cast::<Handle>()) };
        handle.shared.state.lock().unwrap().closed = true;
        handle.shared.wake.notify_one();
    }
}

#[cfg(any(target_arch = "wasm32", test))]
mod wasm {
    use super::*;
    use std::{cell::RefCell, ffi::c_void, ptr};

    struct WasmHandle {
        runtime: Runtime,
        retiring: bool,
        retirement_sent: bool,
    }

    impl WasmHandle {
        fn retire_if_idle(&mut self) {
            if self.retiring && !self.retirement_sent && !self.runtime.has_pending() {
                self.retirement_sent = true;
                self.runtime.emit(json!({"type": "retired"}));
            }
        }

        fn drain_response(&mut self) -> Value {
            let mut events = Vec::with_capacity(self.runtime.output.len());
            while let Some(item) = self.runtime.output.pop_front() {
                events.push(item);
            }
            json!({
                "events": events,
                "nextDeadlineMs": self.runtime.next_deadline(),
            })
        }
    }

    #[derive(Default)]
    struct WasmBuf {
        input: Vec<u8>,
        output: Vec<u8>,
    }

    thread_local! {
        static BUF: RefCell<WasmBuf> = RefCell::new(WasmBuf::default());
    }

    #[no_mangle]
    pub extern "C" fn rq_cma_local_weather_wasm_open() -> *mut c_void {
        Box::into_raw(Box::new(WasmHandle {
            runtime: Runtime::default(),
            retiring: false,
            retirement_sent: false,
        }))
        .cast::<c_void>()
    }

    #[no_mangle]
    pub extern "C" fn rq_cma_local_weather_wasm_reserve(len: usize) -> *mut u8 {
        if len > 16 * 1024 * 1024 {
            return ptr::null_mut();
        }
        BUF.with_borrow_mut(|b| {
            b.input.clear();
            b.input.resize(len, 0);
            b.input.as_mut_ptr()
        })
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_cma_local_weather_wasm_control(
        handle: *mut c_void,
        op: u32,
        call: f64,
        latitude: f64,
        longitude: f64,
        arg: u32,
        now_ms: f64,
    ) -> *const u8 {
        let Some(h) = (unsafe { handle.cast::<WasmHandle>().as_mut() }) else {
            return ptr::null();
        };
        let now = now_ms.max(0.0) as u64;
        let call_id = call.max(0.0) as u64;
        h.runtime.advance(now, false);
        match op {
            1 => h.runtime.start_for_location(latitude, longitude, now, call_id),
            2 => h.runtime.refresh_now(now, call_id),
            3 => h.runtime.clear_location(),
            4 => h.runtime.pause(arg != 0),
            5 => {}
            6 => h.runtime.ingest_external_state(arg != 0),
            7 => {
                h.retiring = true;
                h.runtime.pause(false);
                h.retire_if_idle();
            }
            _ => return ptr::null(),
        }
        h.retire_if_idle();
        let response = h.drain_response();
        BUF.with_borrow_mut(|b| {
            b.output.clear();
            serde_json::to_writer(&mut b.output, &response).unwrap();
            b.output.as_ptr()
        })
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_cma_local_weather_wasm_reply(
        handle: *mut c_void,
        op: u32,
        id: f64,
        status: u32,
        now_ms: f64,
    ) -> *const u8 {
        let Some(h) = (unsafe { handle.cast::<WasmHandle>().as_mut() }) else {
            return ptr::null();
        };
        let now = now_ms.max(0.0) as u64;
        let req_id = id.max(0.0) as u64;
        let response = BUF.with_borrow_mut(|b| {
            h.runtime.advance(now, false);
            match op {
                1 => h.runtime.on_prefs_read(req_id, &b.input, now),
                2 => h.runtime.on_prefs_saved(req_id, now),
                3 => {
                    if h.runtime.pending_dir.contains_key(&req_id) {
                        h.runtime.on_directory_reply(req_id, status, &b.input, now);
                    } else {
                        h.runtime.on_observation_reply(req_id, status, &b.input);
                    }
                }
                _ => return None,
            }
            h.retire_if_idle();
            b.input.clear();
            Some(h.drain_response())
        });
        let Some(response) = response else {
            return ptr::null();
        };
        BUF.with_borrow_mut(|b| {
            b.output.clear();
            serde_json::to_writer(&mut b.output, &response).unwrap();
            b.output.as_ptr()
        })
    }

    /// Reuses `parse_directory` and `parse_observation` for static station
    /// directory loading and detail prefetching on Web Wasm.
    /// - `op == 1`: parse directory bytes -> `{ summaries, rainStationIds }`
    /// - `op == 2`: parse observation (`input[..station_id_len]` = station id,
    ///   `input[station_id_len..]` = JSON bytes) -> `{ observation }`
    #[no_mangle]
    pub extern "C" fn rq_cma_local_weather_wasm_station_parse(
        op: u32,
        station_id_len: usize,
    ) -> *const u8 {
        let response = BUF.with_borrow_mut(|b| {
            let out = match op {
                1 => {
                    let (summaries, _) = parse_directory(&b.input, 0.0, 0.0);
                    let rain_ids: Vec<String> = summaries
                        .iter()
                        .filter(|s| {
                            let w = s["weather"].as_str().unwrap_or("").trim();
                            w.contains('雨') || w.contains('雪') || w.contains('雹')
                        })
                        .filter_map(|s| s["id"].as_str().map(str::to_owned))
                        .take(40)
                        .collect();
                    json!({
                        "summaries": summaries,
                        "rainStationIds": rain_ids,
                    })
                }
                2 => {
                    if station_id_len > b.input.len() {
                        json!({"observation": Value::Null})
                    } else {
                        let sid = std::str::from_utf8(&b.input[..station_id_len])
                            .unwrap_or("")
                            .trim()
                            .to_owned();
                        let fallback = Station {
                            id: sid,
                            name: String::new(),
                            latitude: 0.0,
                            longitude: 0.0,
                        };
                        let obs = parse_observation(&b.input[station_id_len..], &fallback);
                        json!({"observation": obs})
                    }
                }
                _ => return None,
            };
            b.input.clear();
            Some(out)
        });
        let Some(response) = response else {
            return ptr::null();
        };
        BUF.with_borrow_mut(|b| {
            b.output.clear();
            serde_json::to_writer(&mut b.output, &response).unwrap();
            b.output.as_ptr()
        })
    }

    #[no_mangle]
    pub extern "C" fn rq_cma_local_weather_wasm_output_len() -> usize {
        BUF.with_borrow(|b| b.output.len())
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_cma_local_weather_wasm_close(handle: *mut c_void) {
        if !handle.is_null() {
            drop(unsafe { Box::from_raw(handle.cast::<WasmHandle>()) });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAVED_59951: &[u8] =
        include_bytes!("../../../test/fixtures/cma_weather_stations/59951.original.json");

    fn drain(rt: &mut Runtime) -> Vec<Value> {
        std::mem::take(&mut rt.output).into_iter().collect()
    }

    #[test]
    fn equidistant_stations_keep_first_and_parse_saved_observation() {
        let dir = json!({
            "code": 0,
            "data": {
                "city": [
                    ["57510", "铜梁", "中国", 3, 29.86, 106.06],
                    ["57510-ACQ", "铜梁重复站", "中国", 3, 29.86, 106.06],
                    ["59951", "万宁", "中国", 3, 18.80, 110.39]
                ]
            }
        });
        let (_, nearest) = parse_directory(dir.to_string().as_bytes(), 29.84, 106.08);
        assert_eq!(nearest.unwrap().id, "57510");

        let fallback = Station {
            id: "59951".into(),
            name: "万宁".into(),
            latitude: 18.80,
            longitude: 110.39,
        };
        let obs = parse_observation(SAVED_59951, &fallback).unwrap();
        assert_eq!(obs["station"]["id"], "59951");
        assert_eq!(obs["temperature"], 20.4);
        assert_eq!(obs["humidity"], 96.0);
        assert_eq!(obs["alarms"][0]["severity"], "BLUE");
    }

    #[test]
    fn retry_timer_and_late_response_invalidation() {
        let mut rt = Runtime::default();
        rt.start_for_location(18.80, 110.39, 0, 1);
        let events = drain(&mut rt);
        let prefs_id = events
            .iter()
            .find(|e| e["type"] == "read_prefs")
            .unwrap()["id"]
            .as_u64()
            .unwrap();
        rt.on_prefs_read(prefs_id, b"{}", 0);
        let events = drain(&mut rt);
        let dir_id = events
            .iter()
            .find(|e| e["type"] == "get")
            .unwrap()["id"]
            .as_u64()
            .unwrap();

        // Directory times out at 20s -> failed + 5-minute retry scheduled.
        rt.advance(DIRECTORY_TIMEOUT_MS, true);
        let events = drain(&mut rt);
        assert!(events
            .iter()
            .any(|e| e["type"] == "state" && e["status"] == "failed"));
        assert_eq!(rt.next_deadline(), Some(DIRECTORY_TIMEOUT_MS + REFRESH_MS));

        // Pause cancels retry timer; late directory reply is ignored.
        rt.pause(true);
        drain(&mut rt);
        rt.on_directory_reply(dir_id, 200, b"{}", DIRECTORY_TIMEOUT_MS + 1);
        assert!(drain(&mut rt).is_empty());
        assert_eq!(rt.next_deadline(), None);
    }

    #[test]
    fn wasm_bridge_reuses_runtime_and_station_parse() {
        unsafe {
            let h = wasm::rq_cma_local_weather_wasm_open();
            assert!(!h.is_null());
            let out = wasm::rq_cma_local_weather_wasm_control(h, 1, 1.0, 18.80, 110.39, 0, 0.0);
            let len = wasm::rq_cma_local_weather_wasm_output_len();
            assert!(!out.is_null() && len > 0);
            let v: Value = serde_json::from_slice(std::slice::from_raw_parts(out, len)).unwrap();
            let pid = v["events"]
                .as_array()
                .unwrap()
                .iter()
                .find(|e| e["type"] == "read_prefs")
                .unwrap()["id"]
                .as_f64()
                .unwrap();

            let empty = b"{}";
            let p = wasm::rq_cma_local_weather_wasm_reserve(empty.len());
            std::ptr::copy_nonoverlapping(empty.as_ptr(), p, empty.len());
            let out2 = wasm::rq_cma_local_weather_wasm_reply(h, 1, pid, 200, 10.0);
            let len2 = wasm::rq_cma_local_weather_wasm_output_len();
            let v2: Value =
                serde_json::from_slice(std::slice::from_raw_parts(out2, len2)).unwrap();
            assert!(v2["events"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["type"] == "get" && e["url"] == STATION_DIRECTORY_URL));
            wasm::rq_cma_local_weather_wasm_close(h);

            // Verify static station_parse reuses parse_observation on saved 59951.
            let sid = b"59951";
            let total = sid.len() + SAVED_59951.len();
            let ptr = wasm::rq_cma_local_weather_wasm_reserve(total);
            std::ptr::copy_nonoverlapping(sid.as_ptr(), ptr, sid.len());
            std::ptr::copy_nonoverlapping(SAVED_59951.as_ptr(), ptr.add(sid.len()), SAVED_59951.len());
            let out3 = wasm::rq_cma_local_weather_wasm_station_parse(2, sid.len());
            let len3 = wasm::rq_cma_local_weather_wasm_output_len();
            let v3: Value =
                serde_json::from_slice(std::slice::from_raw_parts(out3, len3)).unwrap();
            assert_eq!(v3["observation"]["station"]["id"], "59951");
            assert_eq!(v3["observation"]["temperature"], 20.4);
        }
    }
}
