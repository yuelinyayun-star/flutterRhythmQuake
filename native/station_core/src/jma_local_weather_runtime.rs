//! Native runtime for JMA home-page current weather (`JmaLocalWeatherService`).
//! Owns AMeDAS station table caching/coalescing, nearest-station selection,
//! 8 km anchor debouncing & preference cache validation, 10-minute refresh and
//! failure retry, 15s/20s HTTP deadlines, concurrent point/warning/overview
//! fetching with map fallback, and stale-revision invalidation.

use serde::de::{MapAccess, Visitor};
use serde::Deserializer;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fmt;

const BASE_URL: &str = "https://www.jma.go.jp/bosai";
const REFRESH_MS: u64 = 600_000;
const TEXT_TIMEOUT_MS: u64 = 15_000;
const JSON_TIMEOUT_MS: u64 = 20_000;
const ANCHOR_RADIUS_KM: f64 = 8.0;

const OFFICE_CENTERS: &[(&str, f64, f64)] = &[
    ("011000", 43.77, 142.36),
    ("012000", 43.98, 142.48),
    ("013000", 43.80, 143.90),
    ("014100", 43.33, 144.60),
    ("015000", 42.92, 141.61),
    ("016000", 43.06, 141.35),
    ("017000", 41.77, 140.73),
    ("020000", 40.82, 140.74),
    ("030000", 39.70, 141.15),
    ("040000", 38.27, 140.87),
    ("050000", 39.72, 140.10),
    ("060000", 38.24, 140.36),
    ("070000", 37.75, 140.47),
    ("080000", 36.34, 140.45),
    ("090000", 36.57, 139.88),
    ("100000", 36.39, 139.06),
    ("110000", 35.86, 139.65),
    ("120000", 35.61, 140.12),
    ("130000", 35.69, 139.69),
    ("140000", 35.45, 139.64),
    ("150000", 37.90, 139.02),
    ("160000", 36.70, 137.21),
    ("170000", 36.59, 136.63),
    ("180000", 36.07, 136.22),
    ("190000", 35.66, 138.57),
    ("200000", 36.23, 138.18),
    ("210000", 35.39, 136.72),
    ("220000", 34.98, 138.38),
    ("230000", 35.18, 136.91),
    ("240000", 34.73, 136.51),
    ("250000", 35.00, 135.87),
    ("260000", 35.02, 135.76),
    ("270000", 34.69, 135.50),
    ("280000", 34.69, 135.18),
    ("290000", 34.69, 135.83),
    ("300000", 34.23, 135.17),
    ("310000", 35.50, 134.24),
    ("320000", 35.47, 133.05),
    ("330000", 34.66, 133.93),
    ("340000", 34.40, 132.46),
    ("350000", 33.84, 131.03),
    ("360000", 33.56, 133.53),
    ("370000", 34.07, 134.56),
    ("380000", 33.84, 132.77),
    ("390000", 33.56, 133.53),
    ("400000", 33.61, 130.42),
    ("410000", 33.25, 130.30),
    ("420000", 32.75, 129.87),
    ("430000", 32.79, 130.74),
    ("440000", 31.91, 131.42),
    ("450000", 31.56, 130.56),
    ("460000", 31.60, 130.56),
    ("460040", 28.14, 129.58),
    ("471000", 26.21, 127.68),
];

const WIND_LABELS: [&str; 16] = [
    "北",
    "北北东",
    "北东",
    "东北东",
    "东",
    "东南东",
    "南东",
    "南南东",
    "南",
    "南南西",
    "南西",
    "西南西",
    "西",
    "西北西",
    "北西",
    "北北西",
];

#[derive(Clone, Debug, PartialEq)]
struct Station {
    id: String,
    name: String,
    latitude: f64,
    longitude: f64,
    altitude: Option<f64>,
}

impl Station {
    fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "latitude": self.latitude,
            "longitude": self.longitude,
            "altitude": self.altitude,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct JstTime {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
}

impl JstTime {
    fn to_iso(&self) -> String {
        format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}",
            self.year, self.month, self.day, self.hour, self.minute, self.second
        )
    }

    fn point_block_key(&self) -> String {
        let block = (self.hour / 3) * 3;
        format!("{:04}{:02}{:02}_{:02}", self.year, self.month, self.day, block)
    }

    fn map_timestamp(&self) -> String {
        let min10 = (self.minute / 10) * 10;
        format!(
            "{:04}{:02}{:02}{:02}{:02}00",
            self.year, self.month, self.day, self.hour, min10
        )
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

struct TableWaiter {
    revision: u64,
    call: u64,
    lat: f64,
    lng: f64,
}

struct TableFetchPending {
    id: u64,
    deadline: Deadline,
    waiters: Vec<TableWaiter>,
}

enum RefreshStage {
    LatestTime {
        req_id: u64,
        deadline: Deadline,
    },
    Triple {
        latest_time: JstTime,
        point_req: Option<(u64, Deadline)>,
        warning_req: Option<(u64, Deadline)>,
        overview_req: Option<(u64, Deadline)>,
        point_val: Option<Value>,
        warning_val: Option<Value>,
        overview_val: Option<Value>,
    },
    MapFallback {
        latest_time: JstTime,
        req_id: u64,
        deadline: Deadline,
        warning_val: Value,
        overview_val: Value,
    },
}

struct RefreshPending {
    batch_id: u64,
    revision: u64,
    call: u64,
    station: Station,
    anchor: (f64, f64),
    stage: RefreshStage,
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

fn valid_coord(lat: f64, lng: f64) -> bool {
    lat.is_finite()
        && lng.is_finite()
        && (-90.0..=90.0).contains(&lat)
        && (-180.0..=180.0).contains(&lng)
}

fn jma_text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => s.trim().to_owned(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => b.to_string(),
        _ => String::new(),
    }
}

fn jma_double(value: &Value) -> Option<f64> {
    if let Some(n) = value.as_f64() {
        return n.is_finite().then_some(n);
    }
    let text = jma_text(value);
    if text.is_empty() {
        return None;
    }
    text.parse::<f64>().ok().filter(|v| v.is_finite())
}

fn jma_int(value: &Value) -> Option<i64> {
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
    jma_text(value).parse::<i64>().ok()
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = y - if m <= 2 { 1 } else { 0 };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

fn civil_from_days(z: i64) -> (i32, u8, u8) {
    let z = z + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    let y = y + if m <= 2 { 1 } else { 0 };
    (y as i32, m as u8, d as u8)
}

fn parse_latest_time(raw: &str) -> Option<JstTime> {
    let text = raw.trim();
    if text.len() < 16 {
        return None;
    }
    let b = text.as_bytes();
    if b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b' ') || b[13] != b':' {
        return None;
    }
    let y: i64 = text.get(0..4)?.parse().ok()?;
    let mo: i64 = text.get(5..7)?.parse().ok()?;
    let d: i64 = text.get(8..10)?.parse().ok()?;
    let h: i64 = text.get(11..13)?.parse().ok()?;
    let mi: i64 = text.get(14..16)?.parse().ok()?;
    let mut rest = text.get(16..)?;
    let s: i64 = if rest.starts_with(':') {
        let sec = rest.get(1..3)?.parse().ok()?;
        rest = rest.get(3..)?;
        sec
    } else {
        0
    };
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || s > 59 {
        return None;
    }
    // Skip optional fractional seconds.
    if rest.starts_with('.') {
        let frac_end = rest[1..]
            .find(|c: char| !c.is_ascii_digit())
            .map(|i| i + 1)
            .unwrap_or(rest.len());
        rest = &rest[frac_end..];
    }

    if rest.is_empty() {
        return Some(JstTime {
            year: y as i32,
            month: mo as u8,
            day: d as u8,
            hour: h as u8,
            minute: mi as u8,
            second: s as u8,
        });
    }

    let offset_secs: i64 = if rest.eq_ignore_ascii_case("Z") {
        0
    } else if rest.starts_with('+') || rest.starts_with('-') {
        let sign: i64 = if rest.starts_with('-') { -1 } else { 1 };
        let tz = &rest[1..];
        let (th, tm) = if tz.len() == 5 && tz.as_bytes()[2] == b':' {
            (tz[0..2].parse::<i64>().ok()?, tz[3..5].parse::<i64>().ok()?)
        } else if tz.len() == 4 {
            (tz[0..2].parse::<i64>().ok()?, tz[2..4].parse::<i64>().ok()?)
        } else {
            return None;
        };
        sign * (th * 3600 + tm * 60)
    } else {
        return None;
    };

    let utc_secs = days_from_civil(y, mo, d) * 86_400 + h * 3600 + mi * 60 + s - offset_secs;
    let jst_secs = utc_secs + 9 * 3600;
    let days = jst_secs.div_euclid(86_400);
    let sod = jst_secs.rem_euclid(86_400);
    let (jy, jmo, jd) = civil_from_days(days);
    Some(JstTime {
        year: jy,
        month: jmo,
        day: jd,
        hour: (sod / 3600) as u8,
        minute: ((sod % 3600) / 60) as u8,
        second: (sod % 60) as u8,
    })
}

fn parse_observation_timestamp(key: &str) -> Option<JstTime> {
    if key.len() != 14 || !key.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    Some(JstTime {
        year: key[0..4].parse().ok()?,
        month: key[4..6].parse().ok()?,
        day: key[6..8].parse().ok()?,
        hour: key[8..10].parse().ok()?,
        minute: key[10..12].parse().ok()?,
        second: key[12..14].parse().ok()?,
    })
}

fn amedas_coordinate(raw: &Value) -> Option<f64> {
    let arr = raw.as_array()?;
    if arr.len() < 2 {
        return None;
    }
    let deg = jma_double(&arr[0])?;
    let min = jma_double(&arr[1])?;
    let val = deg + (min / 60.0);
    val.is_finite().then_some(val)
}

fn parse_amedas_table(bytes: &[u8]) -> Option<Vec<Station>> {
    struct TableVisitor;
    impl<'de> Visitor<'de> for TableVisitor {
        type Value = Vec<Station>;
        fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
            f.write_str("AMeDAS station table object")
        }
        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
            let mut stations = Vec::new();
            while let Some((id, entry)) = map.next_entry::<String, Value>()? {
                let Some(obj) = entry.as_object() else {
                    continue;
                };
                let lat = obj.get("lat").and_then(amedas_coordinate);
                let lon = obj.get("lon").and_then(amedas_coordinate);
                let name = obj.get("kjName").map(jma_text).unwrap_or_default();
                let (Some(lat), Some(lon)) = (lat, lon) else {
                    continue;
                };
                if !valid_coord(lat, lon) || name.is_empty() {
                    continue;
                }
                let altitude = obj.get("alt").and_then(jma_double);
                stations.push(Station {
                    id,
                    name,
                    latitude: lat,
                    longitude: lon,
                    altitude,
                });
            }
            Ok(stations)
        }
    }
    let mut de = serde_json::Deserializer::from_slice(bytes);
    de.deserialize_map(TableVisitor).ok()
}

fn nearest_station(table: &[Station], lat: f64, lng: f64) -> Option<Station> {
    let mut best: Option<&Station> = None;
    let mut best_dist = f64::INFINITY;
    for st in table {
        let dist = haversine_km(lat, lng, st.latitude, st.longitude);
        if dist >= best_dist {
            continue;
        }
        best_dist = dist;
        best = Some(st);
    }
    best.cloned()
}

fn office_code_from_lat_lng(lat: f64, lng: f64) -> &'static str {
    let mut best_code = "130000";
    let mut best_dist = f64::INFINITY;
    for &(code, clat, clng) in OFFICE_CENTERS {
        let dist = haversine_km(lat, lng, clat, clng);
        if dist < best_dist {
            best_dist = dist;
            best_code = code;
        }
    }
    best_code
}

fn metric_value(raw: &Value) -> Option<f64> {
    let arr = raw.as_array()?;
    if arr.is_empty() {
        return None;
    }
    let val = jma_double(&arr[0])?;
    if arr.len() >= 2 && jma_int(&arr[1]) == Some(1) {
        return None;
    }
    Some(val)
}

fn direction_code(raw: &Value) -> Option<usize> {
    let arr = raw.as_array()?;
    if arr.is_empty() {
        return None;
    }
    let val = jma_int(&arr[0])?;
    if val <= 0 || val > 16 {
        return None;
    }
    if arr.len() >= 2 && jma_int(&arr[1]) == Some(1) {
        return None;
    }
    Some(val as usize)
}

fn warning_severity_rank(code: &str) -> i32 {
    match code {
        "32" | "33" | "35" | "36" | "37" | "38" | "39" | "43" | "48" | "49" => 4,
        "02" | "03" | "04" | "05" | "06" | "07" | "08" => 3,
        _ => 2,
    }
}

fn warning_label(code: &str) -> String {
    match code {
        "02" => "暴風雪警報".into(),
        "03" => "大雨警報".into(),
        "04" => "洪水警報".into(),
        "05" => "暴風警報".into(),
        "06" => "大雪警報".into(),
        "07" => "波浪警報".into(),
        "08" => "高潮警報".into(),
        "10" => "大雨注意報".into(),
        "12" => "大雪注意報".into(),
        "13" => "風雪注意報".into(),
        "14" => "雷注意報".into(),
        "15" => "強風注意報".into(),
        "16" => "波浪注意報".into(),
        "17" => "融雪注意報".into(),
        "18" => "洪水注意報".into(),
        "19" => "高潮注意報".into(),
        "20" => "濃霧注意報".into(),
        "21" => "乾燥注意報".into(),
        "22" => "なだれ注意報".into(),
        "23" => "低温注意報".into(),
        "24" => "霜注意報".into(),
        "25" => "着氷注意報".into(),
        "26" => "着雪注意報".into(),
        "29" => "土砂災害注意報".into(),
        "32" => "暴風雪特別警報".into(),
        "33" => "大雨特別警報".into(),
        "35" => "暴風特別警報".into(),
        "36" => "大雪特別警報".into(),
        "37" => "波浪特別警報".into(),
        "38" => "高潮特別警報".into(),
        "39" => "土砂災害特別警報".into(),
        "43" => "大雨危険警報".into(),
        "48" => "高潮危険警報".into(),
        "49" => "土砂災害危険警報".into(),
        _ => format!("気象警報・注意報({code})"),
    }
}

fn parse_warnings(raw: &Value) -> Vec<Value> {
    let Some(area_types) = raw["areaTypes"].as_array() else {
        return Vec::new();
    };
    let mut seen = HashSet::new();
    let mut alarms: Vec<(i32, Value)> = Vec::new();
    for area_type in area_types {
        let Some(areas) = area_type["areas"].as_array() else {
            continue;
        };
        for area in areas {
            let Some(warnings) = area["warnings"].as_array() else {
                continue;
            };
            for warning in warnings {
                if !warning.is_object() {
                    continue;
                }
                let status = jma_text(&warning["status"]);
                if status.contains("なし") || status.contains("解除") {
                    continue;
                }
                let code = jma_text(&warning["code"]);
                if code.is_empty() || !seen.insert(code.clone()) {
                    continue;
                }
                let rank = warning_severity_rank(&code);
                let label = warning_label(&code);
                alarms.push((
                    rank,
                    json!({
                        "code": code,
                        "label": label,
                        "status": if status.is_empty() { "発表中".to_owned() } else { status },
                        "severityRank": rank,
                    }),
                ));
            }
        }
    }
    alarms.sort_by(|a, b| b.0.cmp(&a.0));
    alarms.into_iter().map(|(_, v)| v).collect()
}

fn parse_forecast_summary(raw: &Value) -> String {
    let text = jma_text(&raw["text"]);
    if text.is_empty() {
        return String::new();
    }
    let lines: Vec<&str> = text
        .split('\n')
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    if lines.is_empty() {
        return String::new();
    }
    if lines.len() <= 2 {
        lines.join(" ")
    } else {
        lines[1].to_owned()
    }
}

fn build_observation(
    entry: &serde_json::Map<String, Value>,
    station: &Station,
    observed_at: JstTime,
    forecast_summary: String,
    alarms: Vec<Value>,
) -> Value {
    let get = |k: &str| entry.get(k).unwrap_or(&Value::Null);
    let dir_code = direction_code(get("windDirection"));
    let wind_label = dir_code.map(|c| WIND_LABELS[c - 1]).unwrap_or("");
    let wind_deg = dir_code.map(|c| (((c - 1) as f64) * 22.5) % 360.0);
    json!({
        "station": station.to_json(),
        "locationPath": station.name,
        "precipitation": metric_value(get("precipitation1h")),
        "precipitation10m": metric_value(get("precipitation10m")),
        "temperature": metric_value(get("temp")),
        "pressure": metric_value(get("pressure")),
        "humidity": metric_value(get("humidity")),
        "windDirection": wind_label,
        "windDirectionDegree": wind_deg,
        "windSpeed": metric_value(get("wind")),
        "visibility": metric_value(get("visibility")),
        "observedAt": observed_at.to_iso(),
        "forecastSummary": forecast_summary,
        "alarms": alarms,
    })
}

fn observation_from_point(
    raw: &Value,
    station: &Station,
    forecast_summary: String,
    alarms: Vec<Value>,
) -> Option<Value> {
    let obj = raw.as_object()?;
    let mut best: Option<(JstTime, &serde_json::Map<String, Value>)> = None;
    for (k, v) in obj {
        let Some(entry) = v.as_object() else {
            continue;
        };
        let Some(ts) = parse_observation_timestamp(k) else {
            continue;
        };
        if best.is_none_or(|(bt, _)| ts > bt) {
            best = Some((ts, entry));
        }
    }
    let (ts, entry) = best?;
    Some(build_observation(entry, station, ts, forecast_summary, alarms))
}

#[derive(Default)]
struct Runtime {
    output: VecDeque<Value>,
    revision: u64,
    station: Option<Station>,
    anchor: Option<(f64, f64)>,
    observation: Option<Value>,
    external_has_observation: bool,
    amedas_table: Option<Vec<Station>>,
    table_fetch: Option<TableFetchPending>,
    timer: Option<ScheduledTimer>,
    prefs_reads: HashMap<u64, PrefsReadPending>,
    prefs_saves: HashMap<u64, PrefsSavePending>,
    pending_refresh: HashMap<u64, RefreshPending>,
    req_to_batch: HashMap<u64, (u64, u8)>, // req_id -> (batch_id, slot: 0=latest, 1=point, 2=warn, 3=over, 4=map)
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
            || self.table_fetch.is_some()
            || !self.pending_refresh.is_empty()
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

    fn validate_cached_prefs(bytes: &[u8], lat: f64, lng: f64) -> Option<Station> {
        let value = serde_json::from_slice::<Value>(bytes).ok()?;
        let anchor_lat = jma_double(&value["anchorLat"])?;
        let anchor_lng = jma_double(&value["anchorLng"])?;
        let st_lat = jma_double(&value["stationLat"])?;
        let st_lng = jma_double(&value["stationLng"])?;
        let st_id = jma_text(&value["stationId"]);
        let st_name = jma_text(&value["stationName"]);
        if st_id.is_empty() || st_name.is_empty() {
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
            altitude: None,
        })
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
        if let Some(table) = self.amedas_table.as_deref() {
            if let Some(station) = nearest_station(table, req.lat, req.lng) {
                self.on_station_resolved(req.revision, req.call, req.lat, req.lng, station);
            } else {
                self.fail_station_resolve(req.revision, req.call, req.lat, req.lng, now);
            }
            return;
        }
        let waiter = TableWaiter {
            revision: req.revision,
            call: req.call,
            lat: req.lat,
            lng: req.lng,
        };
        if let Some(pending) = self.table_fetch.as_mut() {
            pending.waiters.push(waiter);
            return;
        }
        let get_id = self.next_serial();
        let deadline = self.deadline(now, JSON_TIMEOUT_MS);
        self.table_fetch = Some(TableFetchPending {
            id: get_id,
            deadline,
            waiters: vec![waiter],
        });
        self.emit(json!({
            "type": "get",
            "id": get_id,
            "url": format!("{BASE_URL}/amedas/const/amedastable.json"),
        }));
    }

    fn on_table_reply(&mut self, id: u64, status: u32, bytes: &[u8], now: u64) {
        if self.table_fetch.as_ref().map(|p| p.id) != Some(id) {
            return;
        }
        let pending = self.table_fetch.take().unwrap();
        let parsed = if status == 200 {
            parse_amedas_table(bytes)
        } else {
            None
        };
        if let Some(table) = parsed {
            self.amedas_table = Some(table);
        }
        for waiter in pending.waiters {
            if waiter.revision != self.revision {
                self.done(waiter.call);
                continue;
            }
            let station = self
                .amedas_table
                .as_deref()
                .and_then(|t| nearest_station(t, waiter.lat, waiter.lng));
            if let Some(station) = station {
                self.on_station_resolved(
                    waiter.revision,
                    waiter.call,
                    waiter.lat,
                    waiter.lng,
                    station,
                );
            } else {
                self.fail_station_resolve(waiter.revision, waiter.call, waiter.lat, waiter.lng, now);
            }
        }
    }

    fn fail_station_resolve(&mut self, revision: u64, call: u64, lat: f64, lng: f64, now: u64) {
        if revision != self.revision {
            self.done(call);
            return;
        }
        self.station = None;
        self.emit_state("failed", None, None);
        self.timer = Some(ScheduledTimer {
            deadline: self.deadline(now, REFRESH_MS),
            kind: TimerKind::RetryStart(lat, lng),
        });
        self.done(call);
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
        let (Some(station), Some(anchor)) = (self.station.clone(), self.anchor) else {
            self.done(call);
            return;
        };
        let revision = self.revision;
        if self
            .pending_refresh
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

        let batch_id = self.next_serial();
        let req_id = self.next_serial();
        let deadline = self.deadline(now, TEXT_TIMEOUT_MS);
        self.req_to_batch.insert(req_id, (batch_id, 0));
        self.pending_refresh.insert(
            batch_id,
            RefreshPending {
                batch_id,
                revision,
                call,
                station,
                anchor,
                stage: RefreshStage::LatestTime { req_id, deadline },
            },
        );
        self.emit(json!({
            "type": "get",
            "id": req_id,
            "url": format!("{BASE_URL}/amedas/data/latest_time.txt"),
        }));
    }

    fn finish_refresh_failure(&mut self, batch: RefreshPending) {
        self.cleanup_batch_reqs(batch.batch_id);
        if batch.revision != self.revision
            || self.station.as_ref().map(|s| s.id.as_str()) != Some(batch.station.id.as_str())
        {
            self.done(batch.call);
            return;
        }
        let previous = self.observation.clone();
        let status = if previous.is_none() {
            "failed"
        } else {
            "ready"
        };
        self.emit_state(status, Some(&batch.station), previous.as_ref());
        self.done(batch.call);
    }

    fn finish_refresh_success(&mut self, batch: RefreshPending, obs: Value) {
        self.cleanup_batch_reqs(batch.batch_id);
        if batch.revision != self.revision
            || self.station.as_ref().map(|s| s.id.as_str()) != Some(batch.station.id.as_str())
        {
            self.done(batch.call);
            return;
        }
        self.observation = Some(obs.clone());
        self.external_has_observation = false;
        self.emit_state("ready", Some(&batch.station), Some(&obs));
        self.done(batch.call);
    }

    fn cleanup_batch_reqs(&mut self, batch_id: u64) {
        self.req_to_batch.retain(|_, (bid, _)| *bid != batch_id);
    }

    fn on_http_reply(&mut self, id: u64, status: u32, bytes: &[u8], now: u64) {
        if self.table_fetch.as_ref().map(|p| p.id) == Some(id) {
            self.on_table_reply(id, status, bytes, now);
            return;
        }
        let Some((batch_id, slot)) = self.req_to_batch.remove(&id) else {
            return;
        };
        let Some(mut batch) = self.pending_refresh.remove(&batch_id) else {
            return;
        };
        if batch.revision != self.revision
            || self.station.as_ref().map(|s| s.id.as_str()) != Some(batch.station.id.as_str())
        {
            self.cleanup_batch_reqs(batch_id);
            self.done(batch.call);
            return;
        }

        match slot {
            0 => {
                // latest_time.txt
                let parsed = if status == 200 {
                    std::str::from_utf8(bytes).ok().and_then(parse_latest_time)
                } else {
                    None
                };
                let Some(latest_time) = parsed else {
                    self.finish_refresh_failure(batch);
                    return;
                };
                let office = office_code_from_lat_lng(batch.anchor.0, batch.anchor.1);
                let point_key = latest_time.point_block_key();
                let p_id = self.next_serial();
                let w_id = self.next_serial();
                let o_id = self.next_serial();
                let p_dl = self.deadline(now, JSON_TIMEOUT_MS);
                let w_dl = self.deadline(now, JSON_TIMEOUT_MS);
                let o_dl = self.deadline(now, JSON_TIMEOUT_MS);
                self.req_to_batch.insert(p_id, (batch_id, 1));
                self.req_to_batch.insert(w_id, (batch_id, 2));
                self.req_to_batch.insert(o_id, (batch_id, 3));
                let station_id = batch.station.id.clone();
                batch.stage = RefreshStage::Triple {
                    latest_time,
                    point_req: Some((p_id, p_dl)),
                    warning_req: Some((w_id, w_dl)),
                    overview_req: Some((o_id, o_dl)),
                    point_val: None,
                    warning_val: None,
                    overview_val: None,
                };
                self.pending_refresh.insert(batch_id, batch);
                self.emit(json!({
                    "type": "get",
                    "id": p_id,
                    "url": format!("{BASE_URL}/amedas/data/point/{station_id}/{point_key}.json"),
                }));
                self.emit(json!({
                    "type": "get",
                    "id": w_id,
                    "url": format!("{BASE_URL}/warning/data/warning/{office}.json"),
                }));
                self.emit(json!({
                    "type": "get",
                    "id": o_id,
                    "url": format!("{BASE_URL}/forecast/data/overview_forecast/{office}.json"),
                }));
            }
            1 | 2 | 3 => {
                // Triple concurrent JSON responses: any failure fails the batch (matching Future.wait).
                let Ok(decoded) = (if status == 200 {
                    serde_json::from_slice::<Value>(bytes)
                } else {
                    Err(serde_json::Error::io(std::io::Error::other("http error")))
                }) else {
                    self.finish_refresh_failure(batch);
                    return;
                };
                let RefreshStage::Triple {
                    latest_time,
                    ref mut point_req,
                    ref mut warning_req,
                    ref mut overview_req,
                    ref mut point_val,
                    ref mut warning_val,
                    ref mut overview_val,
                } = batch.stage
                else {
                    self.finish_refresh_failure(batch);
                    return;
                };
                match slot {
                    1 => {
                        *point_req = None;
                        *point_val = Some(decoded);
                    }
                    2 => {
                        *warning_req = None;
                        *warning_val = Some(decoded);
                    }
                    3 => {
                        *overview_req = None;
                        *overview_val = Some(decoded);
                    }
                    _ => {}
                }
                if point_val.is_none() || warning_val.is_none() || overview_val.is_none() {
                    self.pending_refresh.insert(batch_id, batch);
                    return;
                }
                let point_v = point_val.take().unwrap();
                let warn_v = warning_val.take().unwrap();
                let over_v = overview_val.take().unwrap();
                let point_empty = point_v.as_object().is_none_or(|m| m.is_empty());
                if point_empty {
                    let map_id = self.next_serial();
                    let map_dl = self.deadline(now, JSON_TIMEOUT_MS);
                    let ts = latest_time.map_timestamp();
                    self.req_to_batch.insert(map_id, (batch_id, 4));
                    batch.stage = RefreshStage::MapFallback {
                        latest_time,
                        req_id: map_id,
                        deadline: map_dl,
                        warning_val: warn_v,
                        overview_val: over_v,
                    };
                    self.pending_refresh.insert(batch_id, batch);
                    self.emit(json!({
                        "type": "get",
                        "id": map_id,
                        "url": format!("{BASE_URL}/amedas/data/map/{ts}.json"),
                    }));
                    return;
                }
                let alarms = parse_warnings(&warn_v);
                let summary = parse_forecast_summary(&over_v);
                if let Some(obs) = observation_from_point(&point_v, &batch.station, summary, alarms)
                {
                    self.finish_refresh_success(batch, obs);
                } else {
                    self.finish_refresh_failure(batch);
                }
            }
            4 => {
                // Map fallback JSON
                let Ok(decoded) = (if status == 200 {
                    serde_json::from_slice::<Value>(bytes)
                } else {
                    Err(serde_json::Error::io(std::io::Error::other("http error")))
                }) else {
                    self.finish_refresh_failure(batch);
                    return;
                };
                let RefreshStage::MapFallback {
                    latest_time,
                    warning_val,
                    overview_val,
                    ..
                } = &batch.stage
                else {
                    self.finish_refresh_failure(batch);
                    return;
                };
                let Some(entry) = decoded
                    .as_object()
                    .and_then(|m| m.get(&batch.station.id))
                    .and_then(Value::as_object)
                else {
                    self.finish_refresh_failure(batch);
                    return;
                };
                let alarms = parse_warnings(warning_val);
                let summary = parse_forecast_summary(overview_val);
                let obs = build_observation(entry, &batch.station, *latest_time, summary, alarms);
                self.finish_refresh_success(batch, obs);
            }
            _ => {}
        }
    }

    fn nearest_event(&self) -> Option<(Deadline, u8, u64)> {
        let mut best: Option<(Deadline, u8, u64)> = None;
        let mut consider = |dl: Deadline, kind: u8, id: u64| {
            if best.is_none_or(|b| dl < b.0) {
                best = Some((dl, kind, id));
            }
        };
        if let Some(tf) = &self.table_fetch {
            consider(tf.deadline, 1, tf.id);
        }
        for batch in self.pending_refresh.values() {
            match &batch.stage {
                RefreshStage::LatestTime { req_id, deadline } => {
                    consider(*deadline, 2, *req_id);
                }
                RefreshStage::Triple {
                    point_req,
                    warning_req,
                    overview_req,
                    ..
                } => {
                    for req in [point_req, warning_req, overview_req].into_iter().flatten() {
                        consider(req.1, 2, req.0);
                    }
                }
                RefreshStage::MapFallback {
                    req_id, deadline, ..
                } => {
                    consider(*deadline, 2, *req_id);
                }
            }
        }
        if let Some(t) = &self.timer {
            consider(t.deadline, 3, 0);
        }
        best
    }

    fn next_deadline(&self) -> Option<u64> {
        self.nearest_event().map(|e| e.0.at)
    }

    fn advance(&mut self, now: u64, manual: bool) {
        while let Some((deadline, kind, id)) = self.nearest_event().filter(|e| e.0.at <= now) {
            let at = if manual { deadline.at } else { now };
            match kind {
                1 => self.on_table_reply(id, 0, &[], at),
                2 => self.on_http_reply(id, 0, &[], at),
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
    pub extern "C" fn rq_jma_local_weather_open(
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
            .name("rq-jma-local-weather".into())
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
    pub unsafe extern "C" fn rq_jma_local_weather_control(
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
    pub unsafe extern "C" fn rq_jma_local_weather_reply(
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
            3 => state.runtime.on_http_reply(id, status, bytes, now),
            _ => return 0,
        }
        state.retire_if_idle();
        drop(state);
        handle.shared.wake.notify_one();
        1
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_jma_local_weather_take(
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
    pub unsafe extern "C" fn rq_jma_local_weather_close(handle: *mut c_void) {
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
    pub extern "C" fn rq_jma_local_weather_wasm_open() -> *mut c_void {
        Box::into_raw(Box::new(WasmHandle {
            runtime: Runtime::default(),
            retiring: false,
            retirement_sent: false,
        }))
        .cast::<c_void>()
    }

    #[no_mangle]
    pub extern "C" fn rq_jma_local_weather_wasm_reserve(len: usize) -> *mut u8 {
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
    pub unsafe extern "C" fn rq_jma_local_weather_wasm_control(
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
    pub unsafe extern "C" fn rq_jma_local_weather_wasm_reply(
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
                3 => h.runtime.on_http_reply(req_id, status, &b.input, now),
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

    #[no_mangle]
    pub extern "C" fn rq_jma_local_weather_wasm_output_len() -> usize {
        BUF.with_borrow(|b| b.output.len())
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_jma_local_weather_wasm_close(handle: *mut c_void) {
        if !handle.is_null() {
            drop(unsafe { Box::from_raw(handle.cast::<WasmHandle>()) });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_jst_latest_time_and_preserves_station_order() {
        let jst = parse_latest_time("2026-08-14T23:50:00+09:00").unwrap();
        assert_eq!(jst.to_iso(), "2026-08-14T23:50:00");
        assert_eq!(jst.point_block_key(), "20260814_21");
        assert_eq!(jst.map_timestamp(), "20260814235000");

        let utc = parse_latest_time("2026-08-14T15:05:00Z").unwrap();
        assert_eq!(utc.to_iso(), "2026-08-15T00:05:00");

        let table = parse_amedas_table(
            r#"{"44132":{"kjName":"東京","lat":[35,41.4],"lon":[139,45.6],"alt":25},"44132B":{"kjName":"東京B","lat":[35,41.4],"lon":[139,45.6],"alt":25}}"#.as_bytes(),
        )
        .unwrap();
        assert_eq!(nearest_station(&table, 35.69, 139.76).unwrap().id, "44132");
    }

    #[test]
    fn ten_minute_retry_and_stale_invalidation() {
        let mut rt = Runtime::default();
        rt.start_for_location(35.68, 139.76, 0, 1);
        let events: Vec<Value> = std::mem::take(&mut rt.output).into_iter().collect();
        let pid = events
            .iter()
            .find(|e| e["type"] == "read_prefs")
            .unwrap()["id"]
            .as_u64()
            .unwrap();
        rt.on_prefs_read(pid, b"{}", 0);
        let events: Vec<Value> = std::mem::take(&mut rt.output).into_iter().collect();
        let tid = events.iter().find(|e| e["type"] == "get").unwrap()["id"]
            .as_u64()
            .unwrap();
        rt.advance(JSON_TIMEOUT_MS, true);
        let events: Vec<Value> = std::mem::take(&mut rt.output).into_iter().collect();
        assert!(events
            .iter()
            .any(|e| e["type"] == "state" && e["status"] == "failed"));
        assert_eq!(rt.next_deadline(), Some(JSON_TIMEOUT_MS + REFRESH_MS));

        rt.pause(true);
        rt.output.clear();
        rt.on_http_reply(tid, 200, b"{}", JSON_TIMEOUT_MS + 1);
        assert!(rt.output.is_empty());
        assert_eq!(rt.next_deadline(), None);
    }

    #[test]
    fn wasm_bridge_reuses_runtime_for_station_selection_and_retire() {
        unsafe {
            let h = wasm::rq_jma_local_weather_wasm_open();
            assert!(!h.is_null());
            let out = wasm::rq_jma_local_weather_wasm_control(h, 1, 1.0, 35.69, 139.76, 0, 0.0);
            let len = wasm::rq_jma_local_weather_wasm_output_len();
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

            let empty_prefs = b"{}";
            let p = wasm::rq_jma_local_weather_wasm_reserve(empty_prefs.len());
            std::ptr::copy_nonoverlapping(empty_prefs.as_ptr(), p, empty_prefs.len());
            let out2 = wasm::rq_jma_local_weather_wasm_reply(h, 1, pid, 200, 10.0);
            let len2 = wasm::rq_jma_local_weather_wasm_output_len();
            let v2: Value =
                serde_json::from_slice(std::slice::from_raw_parts(out2, len2)).unwrap();
            assert!(v2["events"]
                .as_array()
                .unwrap()
                .iter()
                .any(|e| e["type"] == "get"
                    && e["url"]
                        .as_str()
                        .unwrap()
                        .ends_with("/amedas/const/amedastable.json")));
            assert!(v2["nextDeadlineMs"].as_u64().is_some());

            let out3 = wasm::rq_jma_local_weather_wasm_control(h, 7, 0.0, 0.0, 0.0, 0, 20.0);
            let len3 = wasm::rq_jma_local_weather_wasm_output_len();
            assert!(!out3.is_null() && len3 > 0);
            wasm::rq_jma_local_weather_wasm_close(h);
        }
    }
}
