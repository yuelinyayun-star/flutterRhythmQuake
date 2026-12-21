//! Exact P2P 551 station/area summary (not the report-wide maximum).
use std::{collections::HashMap, sync::OnceLock};
use serde_json::{json, Value};
use crate::whews_ingress::{projected_number, trim_utf16};

type Name = Vec<u16>;

struct StationTable {
    exact: HashMap<Name, Name>,
    normalized: HashMap<Name, Name>,
}

static STATIONS: OnceLock<StationTable> = OnceLock::new();

fn units(value: &Value) -> Option<Name> {
    value.as_array()?.iter()
        .map(|v| u16::try_from(v.as_u64()?).ok()).collect()
}

fn station_key(name: &[u16]) -> Name {
    trim_utf16(name).iter().copied().filter(|u| !matches!(
        *u,
        0x0009..=0x000d | 0x0020 | 0x00a0 | 0x1680 | 0x2000..=0x200a |
        0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 | 0xfeff
    )).collect()
}

impl StationTable {
    fn from_dart(data: &Value) -> Option<Self> {
        let rows = data.as_array()?;
        if rows.is_empty() { return None; }
        let mut table = Self { exact: HashMap::new(), normalized: HashMap::new() };
        for row in rows {
            let name = units(&row[0])?;
            let region = units(&row[1])?;
            table.normalized.entry(station_key(&name)).or_insert_with(|| region.clone());
            table.exact.entry(name).or_insert(region);
        }
        Some(table)
    }

    fn lookup(&self, address: &[u16]) -> Option<Name> {
        if let Some(region) = self.exact.get(address) { return Some(region.clone()); }
        let key = station_key(address);
        if key == address { return None; }
        self.normalized.get(&key).cloned()
    }
}

fn parse_scale(row: &Value) -> Result<Option<i64>, ()> {
    let kind = row["scaleKind"].as_str();
    if kind == Some("double") {
        let value = projected_number(row, &["scale"]).ok_or(())?;
        return if value.is_finite() { Ok(Some(value as i64)) } else { Err(()) };
    }
    if !matches!(kind, Some("int" | "string")) { return Ok(None); }
    let raw = units(&row["scale"]).unwrap_or_default();
    let text = String::from_utf16_lossy(trim_utf16(&raw));
    let (negative, unsigned) = match text.as_bytes().first() {
        Some(b'+') => (false, &text[1..]),
        Some(b'-') => (true, &text[1..]),
        _ => (false, text.as_str()),
    };
    if let Some(hex) = unsigned.strip_prefix("0x").or_else(|| unsigned.strip_prefix("0X")) {
        if hex.is_empty() || !hex.bytes().all(|c| c.is_ascii_hexdigit()) { return Ok(None); }
        return Ok(u64::from_str_radix(hex, 16).ok().and_then(|n| {
            if negative { (n <= 1_u64 << 63).then(|| (n as i64).wrapping_neg()) }
            else { Some(n as i64) }
        }));
    }
    Ok(text.parse::<i64>().ok())
}

fn label(scale: Option<i64>) -> (&'static str, &'static str) {
    match scale.unwrap_or(0) {
        i64::MIN..=4 => ("0", "dark-gray"),
        5..=14 => ("1", "gray"),
        15..=24 => ("2", "blue"),
        25..=34 => ("3", "green"),
        35..=44 => ("4", "yellow"),
        45..=49 => ("5-", "orange"),
        50..=54 => ("5+", "dark-orange"),
        55..=59 => ("6-", "red"),
        60..=64 => ("6+", "dark-red"),
        _ => ("7", "purple"),
    }
}

fn project(data: &Value) -> Option<Value> {
    if STATIONS.get().is_none() {
        let seed = StationTable::from_dart(&data["stations"])?;
        let _ = STATIONS.set(seed);
    }
    let table = STATIONS.get()?;
    let points = data["points"].as_array()?;
    let mut slots: HashMap<Name, usize> = HashMap::new();
    let mut ordered: Vec<(Name, Option<i64>)> = vec![];
    for point in points {
        let address = units(&point["addr"]).unwrap_or_default();
        // Dart parses the scale first even if the resulting name is empty.
        let scale = match parse_scale(point) {
            Ok(value) => value,
            Err(()) => return Some(Value::Null),
        };
        let name = if point["isArea"] == true { address } else {
            table.lookup(&address).unwrap_or(address)
        };
        if name.is_empty() { continue; }
        if let Some(&index) = slots.get(&name) {
            let current = &mut ordered[index].1;
            if current.is_none_or(|previous| scale.unwrap_or(-1) > previous) { *current = scale; }
        } else {
            slots.insert(name.clone(), ordered.len());
            ordered.push((name, scale));
        }
    }
    Some(Value::Array(ordered.into_iter().map(|(name, scale)| {
        let (level, class) = label(scale);
        json!([name, level, class])
    }).collect()))
}

/// # Safety
/// Read len bytes and write out aligned result length. The caller releases a
/// non-null pointer through rq_p2p_jma_merge_free_v1 with that exact length.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_551_points_v1(
    input: *const u8,
    len: usize,
    out: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, out, project) }
}

unsafe fn project_json(
    input: *const u8,
    len: usize,
    out: *mut usize,
    projection: fn(&Value) -> Option<Value>,
) -> *mut u8 {
    if input.is_null() || out.is_null() || len > isize::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe { out.write(0); }
    std::panic::catch_unwind(|| {
        let bytes = unsafe { std::slice::from_raw_parts(input, len) };
        let Ok(request) = serde_json::from_slice(bytes) else { return std::ptr::null_mut() };
        let Some(value) = projection(&request) else { return std::ptr::null_mut() };
        let Ok(json) = serde_json::to_vec(&value) else { return std::ptr::null_mut() };
        let bytes = json.into_boxed_slice();
        unsafe { out.write(bytes.len()); }
        Box::into_raw(bytes).cast()
    }).unwrap_or(std::ptr::null_mut())
}


fn report_maximum(data: &Value) -> Option<Value> {
    let scale = match parse_scale(&data["scale"]) {
        Ok(value) => value,
        Err(()) => return Some(Value::Null),
    };
    let mut best = scale.filter(|scale| *scale > 0);
    if best.is_none() && data["issueType"].as_str() == Some("ScalePrompt") {
        let mut maximum = -1;
        for point in data["points"].as_array()?.iter() {
            if !point.is_object() {
                return Some(Value::Null); // legacy dynamic scale access throws
            }
            match parse_scale(point) {
                Err(()) => return Some(Value::Null),
                Ok(Some(scale)) => maximum = maximum.max(scale),
                Ok(None) => (),
            }
        }
        best = (maximum > 0).then_some(maximum);
    }
    let (intensity, color) = best.map(|n| label(Some(n))).unwrap_or(("-", "dark-gray"));
    Some(json!([intensity, color]))
}

/// # Safety
/// Read len input bytes, write one aligned result length, and free a
/// non-null result through rq_p2p_jma_merge_free_v1 with this length.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_551_report_max_v1(
    input: *const u8,
    len: usize,
    out: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, out, report_maximum) }
}


fn quake_fields(data: &Value) -> Option<Value> {
    let name_raw = units(&data["name"]).unwrap_or_default();
    let name = trim_utf16(&name_raw);
    let name_lower = String::from_utf16_lossy(name).to_lowercase();
    let named = !matches!(name_lower.as_str(),
        "" | "-" | "不明" | "不詳" | "調査中" | "调查中" |
        "震度調査中" | "震度调查中" | "unknown");
    let raw_lat = projected_number(data, &["latitude"]);
    let raw_lng = projected_number(data, &["longitude"]);
    let has_coords = named && raw_lat.zip(raw_lng).is_some_and(|(lat, lng)| {
        (-90.0..=90.0).contains(&lat) &&
        (-180.0..=180.0).contains(&lng) && (lat != 0.0 || lng != 0.0)
    });

    let magnitude = if data["issueType"] == "ScalePrompt" && !named {
        -1.0
    } else {
        projected_number(data, &["magnitude"])
            .filter(|m| m.is_finite() && *m > 0.0).unwrap_or(-1.0)
    };
    let depth = if named {
        let value = projected_number(data, &["depth"])
            .filter(|d| d.is_finite() && *d >= 0.0);
        value.unwrap_or_else(|| {
            let raw = units(&data["depthText"]).unwrap_or_default();
            let text = String::from_utf16_lossy(trim_utf16(&raw)).to_lowercase();
            if matches!(text.as_str(), "ごく浅い" | "very shallow") { 0.0 } else { -1.0 }
        })
    } else {
        -1.0
    };
    Some(json!([
        if named { name } else { &[] },
        magnitude,
        depth,
        raw_lat.filter(|_| has_coords),
        raw_lng.filter(|_| has_coords),
    ]))
}

/// # Safety
/// Read len input bytes, write one aligned result length, and free a
/// non-null result through rq_p2p_jma_merge_free_v1 with this length.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_551_quake_fields_v1(
    input: *const u8,
    len: usize,
    out: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, out, quake_fields) }
}


fn event_clock(data: &Value) -> Option<Value> {
    use crate::whews_ingress::generic_clock::typed_wire;
    let earthquake = units(&data["earthquakeClock"]);
    let issue = units(&data["issueClock"]);
    // The event key is based on the raw earthquake text even if parsing it
    // fails, and is deliberately not derived from the materialized clock.
    let id = if let Some(origin) = &earthquake {
        trim_utf16(origin).iter().map(|&unit| if unit == u16::from(b'/') {
            u16::from(b'-')
        } else { unit }).collect::<Vec<_>>()
    } else {
        units(&data["issueId"]).or_else(|| units(&data["outerId"])).unwrap_or_default()
    };
    let wire = json!({"clockTexts":{"origin":earthquake.or_else(|| issue.clone()),"report":issue}});
    Some(json!([
        id,
        typed_wire(&wire, "origin", 540),
        typed_wire(&wire, "report", 540),
    ]))
}

/// # Safety
/// Read len input bytes, write one aligned result length, and free a
/// non-null result through rq_p2p_jma_merge_free_v1 with this length.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_551_event_clock_v1(
    input: *const u8,
    len: usize,
    out: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, out, event_clock) }
}


fn bulletin_title(data: &Value) -> Option<Value> {
    let text = |key: &str| String::from_utf16_lossy(&units(&data[key]).unwrap_or_default());
    let is_eruption = |comment: &str| {
        comment.contains("大規模な噴火") ||
            (comment.contains("噴火") && (comment.contains("火山") || comment.contains("VAAC")))
    };
    let title = match data["issueType"].as_str() {
        Some("ScalePrompt") => "震度速報",
        Some("Destination") => "震源に関する情報",
        Some("ScaleAndDestination") => "震度・震源に関する情報",
        Some("DetailScale") => "各地の震度に関する情報",
        Some("Other") => "その他の情報",
        Some("Foreign") => {
            let bulletin = format!("{} {}", text("freeFormComment"), text("forecast"));
            if is_eruption(&bulletin) || is_eruption(&text("earthquakeComment")) {
                "遠地噴火に関する情報"
            } else {
                "遠地地震に関する情報"
            }
        }
        _ => "地震情報",
    };
    Some(json!(title))
}

/// # Safety
/// Read len input bytes, write one aligned result length, and free a
/// non-null result through rq_p2p_jma_merge_free_v1 with this length.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_551_bulletin_title_v1(
    input: *const u8,
    len: usize,
    out: *mut usize,
) -> *mut u8 {
    unsafe { project_json(input, len, out, bulletin_title) }
}
