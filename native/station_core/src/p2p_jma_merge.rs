//! P2P 551 retained-event merge policy. The host preserves the original JSON
//! object ordering and applies merge instructions to its existing objects.
use crate::whews_ingress::{projected_number, trim_utf16};
use serde_json::{json, Value};

fn units(value: &Value) -> Vec<u16> {
    value.as_array().into_iter().flatten()
        .filter_map(|v| u16::try_from(v.as_u64()?).ok()).collect()
}

fn valid_scale(value: &Value) -> bool {
    let wire = units(value);
    let text = String::from_utf16_lossy(trim_utf16(&wire));
    let unsigned = text.strip_prefix('+').unwrap_or(&text);
    if let Some(hex) = unsigned.strip_prefix("0x").or_else(|| unsigned.strip_prefix("0X")) {
        return !hex.is_empty() && hex.bytes().all(|c| c.is_ascii_hexdigit()) &&
            u64::from_str_radix(hex, 16).ok().is_some_and(|v| (v as i64) > 0);
    }
    text.parse::<i64>().ok().is_some_and(|v| v > 0)
}

fn valid_hypocenter(data: &Value) -> bool {
    let wire_name = units(&data["name"]);
    let name = String::from_utf16_lossy(trim_utf16(&wire_name));
    if name.is_empty() || matches!(name.to_lowercase().as_str(),
        "調査中" | "调查中" | "不明" | "不詳" | "unknown")
    {
        return false;
    }
    let (Some(lat), Some(lon)) =
        (projected_number(data, &["latitude"]), projected_number(data, &["longitude"])) else {
        return false;
    };
    (-90.0..=90.0).contains(&lat) && (-180.0..=180.0).contains(&lon) &&
        (lat != 0.0 || lon != 0.0)
}

fn project(data: &Value) -> Option<Value> {
    match data["op"].as_str()? {
        "key" => {
            let wire = units(&data["time"]);
            let key = trim_utf16(&wire);
            Some(if key.is_empty() { Value::Null } else { json!(key) })
        }
        "plan" => {
            let has_previous = data["hasPrevious"].as_bool()?;
            let evict = !has_previous && data["count"].as_u64()? >= 20;
            let destination = units(&data["issueType"]) == "Destination".encode_utf16().collect::<Vec<_>>();
            let previous_scale_valid = valid_scale(&data["previousScale"]);
            Some(json!({
                "previousHypocenter": data["previousHypocenterIsMap"] == true &&
                    data["currentHypocenter"].is_object() &&
                    !valid_hypocenter(&data["currentHypocenter"]),
                "previousScale": previous_scale_valid &&
                    (destination || !valid_scale(&data["currentScale"])),
                "previousPoints": data["previousPointsIsList"] == true &&
                    (destination || data["currentPointsIsEmptyList"] == true),
                "evictIndex": evict.then_some(0),
            }))
        }
        _ => None,
    }
}

/// # Safety
/// Read len input bytes and write the result size to an aligned usize. The
/// caller frees a non-null result through rq_p2p_jma_merge_free_v1.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_jma_merge_v1(
    input: *const u8,
    len: usize,
    out: *mut usize,
) -> *mut u8 {
    if input.is_null() || out.is_null() || len > isize::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe { out.write(0); }
    std::panic::catch_unwind(|| {
        let raw = unsafe { std::slice::from_raw_parts(input, len) };
        let Ok(data) = serde_json::from_slice(raw) else { return std::ptr::null_mut() };
        let Some(projected) = project(&data) else { return std::ptr::null_mut() };
        let Ok(encoded) = serde_json::to_vec(&projected) else { return std::ptr::null_mut() };
        let bytes = encoded.into_boxed_slice();
        unsafe { out.write(bytes.len()); }
        Box::into_raw(bytes).cast()
    }).unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// Free only an outstanding result with exactly its returned length.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_jma_merge_free_v1(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}


/// Retry transition for the ordinary P2P socket. Return 0 for ignored
/// scheduling, 3..=10 for retry seconds, and 1 for recovered-to-ready.
/// Negative values indicate misuse by the host.
/// # Safety
/// next must point to one writable aligned i64.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_retry_transition_v1(
    command: u8,
    count: i64,
    manual_close: u8,
    timer_active: u8,
    next: *mut i64,
) -> i32 {
    if next.is_null() {
        return -1;
    }
    let (next_count, plan) = match command {
        0 if manual_close != 0 || timer_active != 0 => (count, 0),
        0 => {
            let count = count.wrapping_add(1);
            (count, count.wrapping_add(2).clamp(3, 10) as i32)
        }
        1 => (0, i32::from(count > 0)),
        _ => return -1,
    };
    unsafe { next.write(next_count); }
    plan
}


/// Control frames are exactly the four ASCII units "pong" in either
/// WebSocket representation. The host supplies only shape and raw units.
#[no_mangle]
pub extern "C" fn rq_p2p_pong_v1(len: usize, a: i64, b: i64, c: i64, d: i64) -> u8 {
    u8::from(len == 4 && [a, b, c, d] == [112, 111, 110, 103])
}

/// The verified 551 business route only, not the independent 552 parser.
/// 0 is other, 1 is accepted 551, and 2 is incomplete 551.
/// # Safety
/// For nonzero len, code addresses len readable aligned UTF-16 code units.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_551_route_v1(
    code: *const u16,
    len: usize,
    has_issue: u8,
    has_earthquake: u8,
) -> u8 {
    if code.is_null() || len == 0 || len > (isize::MAX as usize / 2) {
        return 0;
    }
    let units = unsafe { std::slice::from_raw_parts(code, len) };
    let text = String::from_utf16_lossy(trim_utf16(units));
    let unsigned = text.strip_prefix('+').unwrap_or(&text);
    let parsed = if let Some(hex) = unsigned.strip_prefix("0x").or_else(|| unsigned.strip_prefix("0X")) {
        if hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            u64::from_str_radix(hex, 16).ok().map(|n| n as i64)
        } else {
            None
        }
    } else {
        text.parse::<i64>().ok()
    };
    if parsed != Some(551) {
        0
    } else if has_issue != 0 && has_earthquake != 0 {
        1
    } else {
        2
    }
}

#[path = "p2p_jma_points.rs"]
mod points;

#[no_mangle]
pub extern "C" fn rq_p2p_keepalive_policy_v1(field: u8) -> u64 {
    match field {
        0 | 1 => 10_000,
        2 => u32::from_be_bytes(*b"ping") as u64,
        _ => 0,
    }
}

/// Exact previous browser P2P 552 projection, deliberately not the richer
/// native JMA tsunami enrichment (which has different fallback IDs/flags).
fn project_web_552(raw: &Value) -> Option<Value> {
    fn dart_text(v: &Value) -> Option<String> {
        Some(match v {
            Value::Null => return None,
            Value::String(s) => s.clone(),
            Value::Array(v) => format!("[{}]", v.iter().map(|v| dart_text(v).unwrap_or_else(|| "null".into())).collect::<Vec<_>>().join(", ")),
            Value::Object(v) => format!("{{{}}}", v.iter().map(|(k,v)| format!("{}: {}", k, dart_text(v).unwrap_or_else(|| "null".into()))).collect::<Vec<_>>().join(", ")),
            _ => v.to_string(),
        })
    }
    if raw["code"] != 552 || (!raw["issue"].is_null() && !raw["issue"].is_object()) {
        return None;
    }
    let issue = dart_text(&raw["issue"]["time"]).unwrap_or_default();
    let id = dart_text(&raw["id"]).unwrap_or_else(|| issue.chars().filter(char::is_ascii_digit).collect());
    let mut top = 0;
    let mut areas = Vec::new();
    const GRADES: [&str;5] = ["none","forecast","watch","warning","majorWarning"];
    if raw["cancelled"] != true {
        let rows = match &raw["areas"] {
            Value::Null => &[][..],
            Value::Array(v) => v.as_slice(),
            _ => return None,
        };
        for row in rows.iter().filter(|row| row.is_object()) {
            if !["firstHeight","maxHeight"].iter().all(|key| row[*key].is_null() || row[*key].is_object()) {
                return None;
            }
            let grade = match row["grade"].as_str() {
                Some("majorWarning" | "MajorWarning" | "红色") => 4,
                Some("warning" | "Warning" | "橙色") => 3,
                Some("watch" | "Watch" | "蓝色" | "黄色") => 2,
                Some("forecast" | "Forecast") => 1,
                _ => 0,
            };
            top = top.max(grade);
            let mut condition = dart_text(&row["firstHeight"]["condition"]);
            if row["immediate"] == true && condition.as_deref().is_none_or(|s| s.trim_matches(|c:char| c.is_whitespace() || c == '\u{FEFF}').is_empty()) {
                condition = Some("ただちに津波来襲と予測".into());
            }
            areas.push(json!({
                "name":dart_text(&row["name"]).unwrap_or_default(), "grade":GRADES[grade],
                "height":dart_text(&row["maxHeight"]["value"]),
                "description":dart_text(&row["maxHeight"]["description"]),
                "arrivalTime":dart_text(&row["firstHeight"]["arrivalTime"]), "condition":condition,
            }));
        }
    }
    let (title, title_text, color) = match top {
        1 => ("津波予報（若干の海面変動）","津波予報（若干の海面変動）","blue"),
        2 => ("津波注意報","津波注意報発表中","yellow"),
        3 => ("津波警報","津波警報発表中","red"),
        4 => ("大津波警報","大津波警報発表中","purple"),
        _ => ("津波警報・注意報なし","津波警報・注意報なし","gray"),
    };
    Some(json!({"source":"jma","id":id,"timeZone":9,"reportTime":issue.replace('/', "-"),
        "title":title,"titleText":title_text,"className":color,"grade":GRADES[top],"areas":areas}))
}

/// # Safety
/// Same pointer ownership as the existing merge ABI.
#[no_mangle]
pub unsafe extern "C" fn rq_p2p_552_web_project_v1(input: *const u8, len: usize, out: *mut usize) -> *mut u8 {
    if input.is_null() || out.is_null() || len > isize::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe { out.write(0); }
    std::panic::catch_unwind(|| {
        let raw = unsafe { std::slice::from_raw_parts(input, len) };
        let Ok(data) = serde_json::from_slice(raw) else { return std::ptr::null_mut() };
        let Some(projected) = project_web_552(&data) else { return std::ptr::null_mut() };
        let Ok(encoded) = serde_json::to_vec(&projected) else { return std::ptr::null_mut() };
        let bytes = encoded.into_boxed_slice();
        unsafe { out.write(bytes.len()); }
        Box::into_raw(bytes).cast()
    }).unwrap_or(std::ptr::null_mut())
}

#[cfg(test)]
mod web_552_tests {
    use super::*;

    #[test]
    fn legacy_projection_keeps_empty_custom_id_and_cancel_drops_areas() {
        let raw = json!({"code":552,"id":"","issue":{"time":"2026/08/11 05:10:00"},
            "areas":[{"grade":"MajorWarning", "maxHeight":{"value":-1},"immediate":true},null]});
        let prior = project_web_552(&raw).unwrap();
        assert_eq!(prior["grade"],"majorWarning");
        assert_eq!(prior["id"],"");
        assert_eq!(prior["reportTime"],"2026-08-11 05:10:00");
        assert_eq!(prior["areas"][0]["height"],"-1");
        assert_eq!(prior["areas"][0]["condition"],"ただちに津波来襲と予測");
        let cancel = project_web_552(&json!({"code":552,
            "issue":{"time":"2026/08/11 05:10:00"},"cancelled":true,"areas":false})).unwrap();
        assert_eq!(cancel["id"],"20260811051000");
        assert_eq!(cancel["grade"],"none");
        assert_eq!(cancel["areas"],json!([]));
        assert!(project_web_552(&json!({"code":551})).is_none());
        assert!(project_web_552(&json!({"code":552,"areas":false})).is_none());
    }
}