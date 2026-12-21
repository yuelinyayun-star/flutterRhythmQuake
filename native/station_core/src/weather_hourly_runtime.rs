//! Native normalization for China's official hourly/current/daily weather
//! responses. No UI, timers, or platform transport policy is in this module.

#[cfg(any(windows, target_os = "android"))]
mod owner_ffi;
#[cfg(target_arch = "wasm32")]
mod owner_wasm;
#[cfg(any(windows, target_os = "android", target_arch = "wasm32", test))]
mod pipeline;

use crate::{
    json_envelope,
    unified_event_policy::{dart_double, wall},
};
use serde_json::{json, Value};

const HOUR_MS: i64 = 3_600_000;
const BEIJING_MS: i64 = 8 * HOUR_MS;

type ResultData = Result<Value, &'static str>;

pub(crate) fn decode(kind: u32, input: &[u8], area: &str) -> ResultData {
    match kind {
        1 => station(input),
        2 => hours(input),
        3 => outlook(input),
        4 => current(input, area),
        5 => rain(input),
        _ => Err("Unknown weather input"),
    }
}

fn raw_json(input: &[u8], kind: u32, name: &[u8]) -> ResultData {
    std::str::from_utf8(input).map_err(|_| "Invalid weather UTF-8")?;
    let (start, end) =
        json_envelope::range(input, kind, name).map_err(|_| "Invalid weather JSON wrapper")?;
    serde_json::from_slice(&input[start..end]).map_err(|_| "Invalid weather JSON")
}

fn assignment(input: &[u8], name: &[u8]) -> ResultData {
    raw_json(input, 2, name)
}

fn metadata_text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        Value::Number(n) if n.is_f64() => dart_double(n.as_f64().unwrap()),
        Value::Array(values) => format!(
            "[{}]",
            values
                .iter()
                .map(nested_text)
                .collect::<Vec<_>>()
                .join(", ")
        ),
        Value::Object(values) => format!(
            "{{{}}}",
            values
                .iter()
                .map(|(k, v)| format!("{k}: {}", nested_text(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        value => value.to_string(),
    }
}
fn nested_text(value: &Value) -> String {
    if value.is_null() {
        "null".into()
    } else {
        metadata_text(value)
    }
}

fn station(input: &[u8]) -> ResultData {
    let value = raw_json(input, 4, b"getData")?;
    if value["status"] != "success" {
        return Err("Station lookup failed");
    }
    let station = &value["data"]["station"];
    let id = metadata_text(&station["areaid"]);
    let name = metadata_text(&station["namecn"]);
    if id.len() != 9
        || !id.starts_with("101")
        || !id.bytes().all(|b| b.is_ascii_digit())
        || name.is_empty()
    {
        return Err("Unsupported forecast area");
    }
    Ok(json!({"areaId": id, "areaName": name}))
}

fn date_parts(text: &str, len: usize) -> Option<[i64; 5]> {
    if text.len() != len || !text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let part = |a: usize, b: usize| text.get(a..b)?.parse().ok();
    Some([
        part(0, 4)?,
        part(4, 6)?,
        part(6, 8)?,
        if len == 12 { part(8, 10)? } else { 0 },
        if len == 12 { part(10, 12)? } else { 0 },
    ])
}

fn timestamp_ms(parts: [i64; 5], second: i64) -> Option<i64> {
    let [y, mo, d, h, mi] = parts;
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let last = match mo {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => return None,
    };
    if !(1..=last).contains(&d) || h > 23 || mi > 59 || second > 59 {
        return None;
    }
    wall(&format!("{y:04}-{mo:02}-{d:02}T{h:02}:{mi:02}:{second:02}")).map(|us| us / 1000)
}

fn hours(input: &[u8]) -> ResultData {
    let value = assignment(input, b"fc1h_24")?;
    if !value.is_object() {
        return Err("Expected JSON object: fc1h_24");
    }
    let Some(rows) = value["jh"].as_array().filter(|a| !a.is_empty()) else {
        return Err("Missing hourly forecast");
    };
    let mut output = Vec::with_capacity(rows.len());
    let mut last = None;
    for raw in rows {
        if !raw.is_object() {
            return Err("Invalid forecast row");
        }
        let stamp = metadata_text(&raw["jf"]);
        let parts = date_parts(&stamp, 12).ok_or("Invalid forecast timestamp")?;
        let instant = timestamp_ms(parts, 0).ok_or("Invalid forecast date")? - BEIJING_MS;
        if last.is_some_and(|previous| instant - previous != HOUR_MS) {
            return Err("Forecast is not hourly");
        }
        last = Some(instant);
        output.push(json!({"timeMs": instant, "raw": raw}));
    }
    Ok(Value::Array(output))
}

fn outlook(input: &[u8]) -> ResultData {
    let value = assignment(input, b"fc40")?;
    let rows = value.as_array().ok_or("Missing daily forecast")?;
    let mut output = Vec::with_capacity(rows.len());
    let mut last = None;
    for raw in rows {
        if !raw.is_object() {
            return Err("Invalid daily forecast");
        }
        let date = date_parts(&metadata_text(&raw["009"]), 8)
            .and_then(|parts| timestamp_ms(parts, 0))
            .filter(|&date| last.is_none_or(|previous| date > previous))
            .ok_or("Invalid daily forecast date")?;
        last = Some(date);
        output.push(json!({"dateMs": date, "raw": raw}));
    }

    let mut indices = Vec::new();
    let mut index_date = None;
    if let Ok(mut index) = assignment(input, b"index3d") {
        let stamp = metadata_text(&index["i0"]);
        // Dart String.length counts UTF-16 code units. The leading YYYYMMDD
        // must still be ASCII digits; the four trailing units are not validated.
        if stamp.encode_utf16().count() == 12 {
            index_date = stamp
                .get(..8)
                .and_then(|date| date_parts(date, 8))
                .and_then(|parts| timestamp_ms(parts, 0));
        }
        if index_date.is_some() {
            if let Some(rows) = index.get_mut("i").and_then(Value::as_array_mut) {
                indices.extend(std::mem::take(rows).into_iter().filter(|value| {
                    value.is_object()
                        && !metadata_text(&value["i1"]).is_empty()
                        && !metadata_text(&value["i4"]).is_empty()
                }));
            }
        }
    }
    Ok(json!({"days": output, "indices": indices, "indexDateMs": index_date}))
}

fn current(input: &[u8], area: &str) -> ResultData {
    let value = assignment(input, b"dataSK")?;
    if !value.is_object() {
        return Err("Expected JSON object: dataSK");
    }
    if metadata_text(&value["city"]) != area
        || value["weather"]
            .as_str()
            .is_none_or(|s| trim_dart(s).is_empty())
    {
        return Err("Invalid current weather");
    }
    Ok(value)
}

fn trim_dart(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn rain_time(value: &Value) -> Option<i64> {
    let text = metadata_text(value);
    let text = trim_dart(&text);
    let bytes = text.as_bytes();
    if !matches!(bytes.len(), 16 | 19)
        || bytes[4] != b'-'
        || bytes[7] != b'-'
        || bytes[10] != b' '
        || bytes[13] != b':'
        || bytes.len() == 19 && bytes[16] != b':'
        || bytes
            .iter()
            .enumerate()
            .any(|(i, b)| !matches!(i, 4 | 7 | 10 | 13 | 16) && !b.is_ascii_digit())
    {
        return None;
    }
    let part = |a: usize, b: usize| text.get(a..b)?.parse::<i64>().ok();
    timestamp_ms(
        [
            part(0, 4)?,
            part(5, 7)?,
            part(8, 10)?,
            part(11, 13)?,
            part(14, 16)?,
        ],
        if bytes.len() == 19 { part(17, 19)? } else { 0 },
    )
}

fn rain(input: &[u8]) -> ResultData {
    let text = String::from_utf8_lossy(input);
    let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let value: Value = serde_json::from_str(text).map_err(|_| "Invalid minute rain JSON")?;
    if !value.is_object() {
        return Err("Invalid minute rain payload");
    }
    if !metadata_text(&value["status"]).eq_ignore_ascii_case("true") {
        return Ok(Value::Null);
    }
    let headline = metadata_text(&value["msg"]);
    let headline = trim_dart(&headline);
    let Some(raw_values) = value["values"].as_array().filter(|v| !v.is_empty()) else {
        return Ok(Value::Null);
    };
    if headline.is_empty() {
        return Ok(Value::Null);
    }
    let times = value["times"]
        .as_array()
        .filter(|v| v.len() == raw_values.len());
    let first_time = times.and_then(|ts| rain_time(&ts[0]));
    let mut points = Vec::new();
    for (i, raw) in raw_values.iter().enumerate() {
        let intensity = raw.as_f64().or_else(|| {
            let s = metadata_text(raw);
            trim_dart(&s).parse::<f64>().ok()
        });
        let Some(intensity) = intensity.filter(|v| v.is_finite()) else {
            continue;
        };
        let minute = first_time
            .zip(times.and_then(|ts| rain_time(&ts[i])))
            .map(|(first, time)| (time - first) / 60_000)
            .unwrap_or((i as i64) * 5);
        if !(0..=120).contains(&minute) {
            continue;
        }
        points.push(json!([
            minute,
            if intensity <= 0.0 {
                0.0
            } else {
                intensity.min(1.0)
            }
        ]));
    }
    if points.is_empty() {
        return Ok(Value::Null);
    }
    Ok(json!({
        "headline": headline,
        "points": points,
        "phenomenon": trim_dart(&metadata_text(&value["ph"])),
        "updatedAt": trim_dart(&metadata_text(&value["uptime"])),
    }))
}

#[cfg(any(windows, target_os = "android"))]
mod ffi {
    use super::*;
    use std::{ptr, slice};

    #[no_mangle]
    pub unsafe extern "C" fn rq_weather_hourly_parse(
        kind: u32,
        bytes: *const u8,
        len: usize,
        area: *const u8,
        area_len: usize,
        out_len: *mut usize,
    ) -> *mut u8 {
        if bytes.is_null()
            || area.is_null()
            || out_len.is_null()
            || len > isize::MAX as usize
            || area_len > isize::MAX as usize
        {
            return ptr::null_mut();
        }
        // SAFETY: the synchronous FFI caller owns both buffers and out_len.
        let (bytes, area) = unsafe {
            (
                slice::from_raw_parts(bytes, len),
                slice::from_raw_parts(area, area_len),
            )
        };
        let result = std::str::from_utf8(area)
            .map_err(|_| "Invalid weather area ID")
            .and_then(|area| decode(kind, bytes, area));
        let json = match result {
            Ok(value) => json!({"value": value}),
            Err(error) => json!({"error": error}),
        };
        let body = serde_json::to_vec(&json).unwrap().into_boxed_slice();
        // SAFETY: out_len is a valid caller-owned out parameter.
        unsafe {
            *out_len = body.len();
        }
        Box::into_raw(body).cast::<u8>()
    }

    #[no_mangle]
    pub unsafe extern "C" fn rq_weather_hourly_free(bytes: *mut u8, len: usize) {
        if !bytes.is_null() {
            // SAFETY: called once with the allocation/length from _parse above.
            drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
        }
    }
}
