//! Local China weather alert selection and host-neutral HTTP effects.
use serde_json::{json, Value};
use std::collections::BTreeMap;

const LIST: &str = "https://forecast.weather.com.cn/api/v1/traffic/alarm/alarmMap";
const DETAIL: &str = "https://product.weather.com.cn/alarm/webdata/";
const CENTER: &[(&str, f64, f64)] = &[
    ("北京市", 39.90, 116.40),
    ("天津市", 39.13, 117.20),
    ("上海市", 31.23, 121.47),
    ("重庆市", 29.56, 106.55),
    ("河北省", 38.04, 114.51),
    ("山西省", 37.87, 112.55),
    ("辽宁省", 41.80, 123.43),
    ("吉林省", 43.90, 125.32),
    ("黑龙江省", 45.75, 126.63),
    ("江苏省", 32.06, 118.78),
    ("浙江省", 30.25, 120.17),
    ("安徽省", 31.86, 117.28),
    ("福建省", 26.08, 119.30),
    ("江西省", 28.68, 115.85),
    ("山东省", 36.65, 117.00),
    ("河南省", 34.75, 113.62),
    ("湖北省", 30.60, 114.30),
    ("湖南省", 28.21, 112.98),
    ("广东省", 23.13, 113.27),
    ("海南省", 20.04, 110.20),
    ("四川省", 30.67, 104.06),
    ("贵州省", 26.58, 106.71),
    ("云南省", 25.04, 102.71),
    ("陕西省", 34.34, 108.94),
    ("甘肃省", 36.06, 103.82),
    ("青海省", 36.62, 101.78),
    ("台湾省", 25.03, 121.56),
    ("内蒙古自治区", 40.82, 111.67),
    ("广西壮族自治区", 22.82, 108.32),
    ("西藏自治区", 29.65, 91.10),
    ("宁夏回族自治区", 38.48, 106.23),
    ("新疆维吾尔自治区", 43.82, 87.62),
    ("香港特别行政区", 22.28, 114.16),
    ("澳门特别行政区", 22.19, 113.54),
];
const DIRECT: &[&str] = &["北京市", "天津市", "上海市", "重庆市"];
const CITY: &[&str] = &["市", "自治州", "地区", "盟"];
const COUNTY: &[&str] = &["区", "县", "市", "旗", "自治县", "林区"];
const JS_SAFE: u64 = 9_007_199_254_740_991;

fn white(c: char) -> bool {
    matches!(c,'\u{9}'..='\u{d}'|'\u{20}'|'\u{a0}'|'\u{1680}'|'\u{2000}'..='\u{200a}'|'\u{2028}'|'\u{2029}'|'\u{202f}'|'\u{205f}'|'\u{3000}'|'\u{feff}')
}
fn clean(s: &str) -> String {
    s.chars().filter(|&c| !white(c)).collect()
}
fn text(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Array(a) => format!("[{}]", a.iter().map(text).collect::<Vec<_>>().join(", ")),
        Value::Object(o) => format!(
            "{{{}}}",
            o.iter()
                .map(|(k, v)| format!("{k}: {}", text(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        Value::Number(n) if n.is_f64() => {
            crate::unified_event_policy::dart_double(n.as_f64().unwrap_or_default())
        }
        _ => v.to_string(),
    }
}
fn nonnull(v: &Value) -> String {
    if v.is_null() {
        String::new()
    } else {
        text(v)
    }
}
fn float(v: &Value) -> Option<f64> {
    if let Some(n) = v.as_f64() {
        return Some(n);
    }
    let s = v.as_str()?.trim_matches(white);
    match s {
        "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        _ if s
            .chars()
            .all(|c| c.is_ascii_digit() || matches!(c, '+' | '-' | '.' | 'e' | 'E')) =>
        {
            s.parse().ok()
        }
        _ => None,
    }
}
fn coordinate(v: Option<f64>) -> Value {
    match v {
        Some(n) if !n.is_finite() => json!(crate::unified_event_policy::dart_double(n)),
        Some(n) => json!(n),
        None => Value::Null,
    }
}
fn hav(lat: f64, lon: f64, lat2: f64, lon2: f64) -> f64 {
    let pi = std::f64::consts::PI;
    let dlat = (lat2 - lat) * pi / 180.0;
    let dlon = (lon2 - lon) * pi / 180.0;
    let a = (dlat / 2.0).sin() * (dlat / 2.0).sin()
        + (lat * pi / 180.0).cos()
            * (lat2 * pi / 180.0).cos()
            * (dlon / 2.0).sin()
            * (dlon / 2.0).sin();
    6371.0 * (2.0 * a.sqrt().atan2((1.0 - a).sqrt()))
}
fn province(area: &str) -> Option<&'static str> {
    CENTER
        .iter()
        .filter(|&&(name, _, _)| area.contains(name))
        .map(|x| x.0)
        .max_by_key(|n| n.chars().count())
}
fn strip_province(area: &str) -> &str {
    CENTER
        .iter()
        .filter(|&&(name, _, _)| area.starts_with(name))
        .map(|x| x.0)
        .max_by_key(|n| n.chars().count())
        .map_or(area, |name| &area[name.len()..])
}
fn match_level<'a>(rest: &'a str, suffixes: &[&str]) -> Option<&'a str> {
    // Dart regex ^(.+?(?:suffix)) requires at least one preceding character.
    for (at, c) in rest.char_indices() {
        if matches!(c, '\u{2028}' | '\u{2029}') {
            break;
        }
        if at == 0 {
            continue;
        }
        for &suffix in suffixes {
            if rest[at..].starts_with(suffix) {
                return Some(&rest[..at + suffix.len()]);
            }
        }
    }
    None
}
fn city(area: &str) -> Option<&str> {
    match_level(strip_province(area), CITY)
        .or_else(|| DIRECT.iter().any(|d| area.starts_with(*d)).then_some(area))
}
fn county(area: &str) -> Option<&str> {
    let rest = strip_province(area);
    match_level(
        match_level(rest, CITY).map_or(rest, |prefix| &rest[prefix.len()..]),
        COUNTY,
    )
}
fn classify(area: &str) -> u64 {
    if area.is_empty() {
        return 2;
    }
    if DIRECT.contains(&area) {
        return 0;
    }
    if ["县", "旗", "自治县", "林区"]
        .iter()
        .any(|t| area.contains(*t))
        || (area.contains('区')
            && !["自治区", "行政区", "地区"]
                .iter()
                .any(|t| area.contains(*t)))
        || area.matches('市').count() >= 2
    {
        return 2;
    }
    if CITY.iter().any(|t| area.contains(*t)) {
        1
    } else {
        0
    }
}
fn suffix_num<'a>(s: &'a str, end: &str, start: u8, count: usize) -> Option<&'a str> {
    let raw = s.strip_suffix(end)?;
    let cut = raw.len().checked_sub(count + 1)?;
    let b = raw.as_bytes();
    if b[cut] != start || !b[cut + 1..].iter().all(u8::is_ascii_digit) {
        return None;
    }
    raw.get(cut + 1..)
}
fn effective(id: &str) -> String {
    suffix_num(id, "", b'_', 14).map_or_else(String::new, |v| {
        format!(
            "{}-{}-{} {}:{}:{}",
            &v[..4],
            &v[4..6],
            &v[6..8],
            &v[8..10],
            &v[10..12],
            &v[12..]
        )
    })
}
fn selection(list: &Value, cfg: &Value) -> Option<(Option<&'static str>, Option<Value>)> {
    let rows = list.get("result")?.get("data")?.as_array()?;
    let lat = float(&cfg["lat"]).unwrap_or(29.30);
    let lon = float(&cfg["lon"]).unwrap_or(120.09);
    let area = clean(cfg["area"].as_str().unwrap_or_default());
    let level = cfg["level"].as_u64().unwrap_or(2).min(2);
    let lower = cfg["lower"].as_bool().unwrap_or(true);
    let keywords = cfg["keywords"].as_array();
    let target = province(&area).or_else(|| {
        let mut best = None;
        let mut distance = f64::INFINITY;
        for &(name, a, b) in CENTER {
            let d = hav(lat, lon, a, b);
            if d < distance {
                distance = d;
                best = Some(name);
            }
        }
        best.filter(|_| distance <= 700.0)
    });
    let local = if target.is_some() && level != 0 {
        if level == 1 {
            city(&area).or_else(|| county(&area))
        } else {
            county(&area).or_else(|| city(&area))
        }
    } else {
        None
    };
    if target.is_some() && level == 2 && local.is_none() {
        return Some((target, None));
    }
    let mut best: Option<(f64, u8, Value)> = None;
    for v in rows {
        let Some(row) = v.as_array().filter(|a| a.len() >= 7) else {
            continue;
        };
        let area = nonnull(&row[0]);
        let file = nonnull(&row[1]);
        let id = if row[4].is_null() {
            file.clone()
        } else {
            text(&row[4])
        };
        let headline = nonnull(&row[6]);
        if headline.is_empty() {
            continue;
        }
        let normalized = clean(&area);
        if target.is_some() && target != province(&normalized) {
            continue;
        }
        if local.is_some_and(|filter| {
            city(&normalized) != Some(filter) && county(&normalized) != Some(filter)
        }) {
            continue;
        }
        let actual = classify(&normalized);
        if if lower {
            actual < level
        } else {
            actual != level
        } {
            continue;
        }
        let (x, y) = (float(&row[2]), float(&row[3]));
        let distance = if let (Some(a), Some(b)) = (x, y) {
            hav(lat, lon, b, a)
        } else {
            99999.0
        };
        let max = [450.0, 150.0, 60.0][level as usize];
        if distance > max {
            continue;
        }
        let combined = format!("{area} {headline}");
        let found = keywords.is_some_and(|ks| {
            ks.iter()
                .filter_map(Value::as_str)
                .any(|s| !s.is_empty() && combined.contains(s))
        });
        if target.is_none() && !found && distance > 260.0 {
            continue;
        }
        let code = suffix_num(&file, ".html", b'-', 4).unwrap_or_default();
        let severity = match code.get(2..) {
            Some("01") => 1,
            Some("02") => 2,
            Some("03") => 3,
            Some("04") => 4,
            _ => 0,
        };
        if best.as_ref().is_none_or(|(d, s, _)| {
            if (distance - *d).abs() > 8.0 {
                distance < *d
            } else if severity != *s {
                severity > *s
            } else {
                distance < *d
            }
        }) {
            best = Some((
                distance,
                severity,
                json!({"id":id,"file":file,"area":area,"headline":headline,"effective":effective(&id),"lat":coordinate(y),"lon":coordinate(x),"code":code}),
            ));
        }
    }
    Some((target, best.map(|v| v.2)))
}

fn decode(body: &[u8], detail: bool) -> Option<Value> {
    let content = if detail {
        let (start, end) = crate::json_envelope::range(body, 5, b"").ok()?;
        &body[start..end]
    } else {
        body.strip_prefix(b"\xef\xbb\xbf").unwrap_or(body)
    };
    serde_json::from_str(&String::from_utf8_lossy(content)).ok()
}
enum Stage {
    List,
    Detail(Value),
}
struct Pending {
    at: u64,
    stage: Stage,
    call: u64,
}
#[derive(Default)]
pub struct Owner {
    current: u64,
    serial: u64,
    interval: Option<u64>,
    next: Option<u64>,
    pending: BTreeMap<u64, Pending>,
    last: String,
    out: Vec<Value>,
    input: Vec<u8>,
    delivery: Vec<u8>,
}
impl Owner {
    fn effect(&mut self, url: String, stage: Stage, timeout: u64, call: u64) {
        self.serial = self.serial.saturating_add(1).min(JS_SAFE);
        self.pending.insert(
            self.serial,
            Pending {
                at: self.current.saturating_add(timeout),
                stage,
                call,
            },
        );
        self.out
            .push(json!({"type":"get","id":self.serial,"url":url}));
    }
    fn list(&mut self, call: u64) {
        self.effect(LIST.into(), Stage::List, 12_000, call);
    }
    fn done(&mut self, call: u64) {
        if call != 0 {
            self.out.push(json!({"type":"done","call":call}));
        }
    }
    fn publish(&mut self, selected: Value, detail: Option<Value>) {
        let id = selected["id"].as_str().unwrap_or_default();
        if id == self.last {
            return;
        }
        self.last = id.into();
        let prefer = |key: &str, fallback: &str| {
            detail
                .as_ref()
                .map(|d| nonnull(&d[key]))
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| fallback.into())
        };
        self.out.push(json!({"type":"alarm","value":{
            "id":id,"headline":prefer("head",selected["headline"].as_str().unwrap_or_default()),
            "effective":prefer("ISSUETIME",selected["effective"].as_str().unwrap_or_default()),
            "description":prefer("ISSUECONTENT",&format!("{} (China Weather)",selected["area"].as_str().unwrap_or_default())),
            "lat":selected["lat"],"lon":selected["lon"],"code":selected["code"]}}));
    }
    fn tick(&mut self, now: u64) {
        self.current = self.current.max(now);
        let mut expired: Vec<_> = self
            .pending
            .iter()
            .filter(|(_, p)| p.at <= self.current)
            .map(|(&id, p)| (p.at, id))
            .collect();
        expired.sort_unstable();
        for (_, id) in expired {
            if let Some(Pending { stage, call, .. }) = self.pending.remove(&id) {
                if let Stage::Detail(value) = stage {
                    self.publish(value, None);
                }
                self.done(call);
            }
        }
        if let Some(at) = self.next.filter(|at| *at <= self.current) {
            self.next = self
                .interval
                .map(|i| at.saturating_add(((self.current - at) / i + 1).saturating_mul(i)));
            self.list(0);
        }
    }
    fn apply(&mut self, c: &Value) {
        self.tick(c["now"].as_u64().unwrap_or(self.current));
        match c["op"].as_str() {
            Some("start") => {
                let i = c["interval"].as_u64().unwrap_or(1).max(1);
                self.interval = Some(i);
                self.next = Some(self.current.saturating_add(i));
                self.list(0);
            }
            Some("stop") => {
                self.interval = None;
                self.next = None;
            }
            Some("fetch") => self.list(c["call"].as_u64().unwrap_or(0)),
            Some("reply") => {
                let Some(id) = c["id"].as_u64() else {
                    return;
                };
                let Some(Pending { stage, call, .. }) = self.pending.remove(&id) else {
                    return;
                };
                let status = c["status"].as_u64().unwrap_or(0);
                let bytes: Vec<u8> = c["bytes"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_u64().and_then(|n| u8::try_from(n).ok()))
                    .collect();
                match stage {
                    Stage::List if status == 200 => {
                        let Some(decoded) = decode(&bytes, false) else {
                            self.done(call);
                            return;
                        };
                        let Some((province, selected)) = selection(&decoded, &c["config"]) else {
                            self.done(call);
                            return;
                        };
                        self.out.push(json!({"type":"province","value":province}));
                        if let Some(selected) = selected {
                            let file = selected["file"].as_str().unwrap_or_default();
                            if file.is_empty() {
                                self.publish(selected, None);
                            } else {
                                let url = format!("{DETAIL}{file}");
                                self.effect(url, Stage::Detail(selected), 10_000, call);
                                return;
                            }
                        } else if !self.last.is_empty() {
                            self.last.clear();
                            self.out.push(json!({"type":"alarm","value":null}));
                        }
                    }
                    Stage::Detail(selected) => self.publish(
                        selected,
                        if status == 200 {
                            decode(&bytes, true).filter(Value::is_object)
                        } else {
                            None
                        },
                    ),
                    _ => {}
                }
                self.done(call);
            }
            _ => {}
        }
    }
    fn deadline(&self) -> Option<u64> {
        self.pending.values().map(|p| p.at).chain(self.next).min()
    }
}

#[no_mangle]
pub extern "C" fn rq_china_local_alert_open() -> *mut Owner {
    Box::into_raw(Box::new(Owner::default()))
}
#[no_mangle]
pub unsafe extern "C" fn rq_china_local_alert_close(h: *mut Owner) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_china_local_alert_reserve(h: *mut Owner, n: usize) -> *mut u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null_mut();
    };
    h.input.clear();
    if h.input.try_reserve_exact(n).is_err() {
        return std::ptr::null_mut();
    }
    h.input.resize(n, 0);
    h.input.as_mut_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_china_local_alert_dispatch(h: *mut Owner) -> *const u8 {
    let Some(h) = (unsafe { h.as_mut() }) else {
        return std::ptr::null();
    };
    let Ok(c) = serde_json::from_slice::<Value>(&h.input) else {
        return std::ptr::null();
    };
    h.apply(&c);
    h.delivery =
        serde_json::to_vec(&json!({"events":std::mem::take(&mut h.out),"deadline":h.deadline()}))
            .unwrap_or_default();
    h.delivery.as_ptr()
}
#[no_mangle]
pub unsafe extern "C" fn rq_china_local_alert_output_len(h: *const Owner) -> usize {
    unsafe { h.as_ref() }.map_or(0, |h| h.delivery.len())
}
