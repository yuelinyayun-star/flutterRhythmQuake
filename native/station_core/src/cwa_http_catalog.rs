// ExpTech v2 CWA summary envelope. Selecting the first raw map is
// independent of whether that row can be converted into a history DTO.
#[no_mangle]
pub extern "C" fn rq_cwa_http_catalog_envelope_v1(array: u8, count: usize, first_map: u8) -> u8 {
    if array == 0 { 0 } else if count != 0 && first_map != 0 { 2 } else { 1 }
}

fn wire_eq(a: &serde_json::Value, b: &serde_json::Value) -> bool {
    use serde_json::Value::*;
    match (a, b) {
        (Null, Null) => true,
        (Bool(a), Bool(b)) => a == b,
        (String(a), String(b)) => a == b && a != "NaN",
        (Array(a), Array(b)) => a == b, // encoded UTF-16 scalar strings
        (Number(a), Number(b)) => match (a.as_i64(), b.as_i64()) {
            (Some(a), Some(b)) => a == b,
            (Some(i), None) | (None, Some(i)) => {
                let f = if a.as_i64().is_some() { b.as_f64() } else { a.as_f64() };
                f.is_some_and(|f| f >= i64::MIN as f64 && f < -(i64::MIN as f64)
                    && f.fract() == 0.0 && f as i64 == i)
            }
            (None, None) => a.as_f64() == b.as_f64(),
        },
        // Dart decoded lists and maps use identity, not structural equality.
        _ => false,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_cwa_http_detail_policy_v1(
    op: u8, data: *const u8, len: usize, arg: i64,
) -> i32 {
    match op {
        0 => {
            if data.is_null() { return -1; }
            let bytes = unsafe { std::slice::from_raw_parts(data, len) };
            let Ok(pair) = serde_json::from_slice::<[Vec<serde_json::Value>; 2]>(bytes)
            else { return -1; };
            if pair[0].len() != 6 || pair[1].len() != 6 { return -1; }
            i32::from(pair[0].iter().zip(&pair[1]).all(|(a, b)| wire_eq(a, b)))
        }
        1 => i32::from(arg < 300_000_000),
        2 => i32::from(arg > 16),
        3 => i32::from(arg != 0),
        _ => -1,
    }
}

type CountyRankWire = (
    std::collections::BTreeMap<String, String>,
    std::collections::BTreeSet<String>,
    Vec<(String, String, bool)>,
);
const LABELS: [&str; 10] = ["0", "1", "2", "3", "4", "5-", "5+", "6-", "6+", "7"];

fn trim_wire(s: &str) -> &str {
    s.trim_matches(|ch: char| ch == '\u{feff}' || ch.is_whitespace())
}

fn rank(value: &str, ordinal: bool) -> Option<usize> {
    let value = trim_wire(value);
    if ordinal {
        let (negative, bare) = if let Some(v) = value.strip_prefix('-') {
            (true, v)
        } else { (false, value.strip_prefix('+').unwrap_or(value)) };
        let number = match bare.strip_prefix("0x").or_else(|| bare.strip_prefix("0X")) {
            Some(hex) => {
                if hex.is_empty() || !hex.bytes().all(|c| c.is_ascii_hexdigit()) { return None; }
                let x = u64::from_str_radix(hex, 16).ok()? as i64;
                (if negative { x.wrapping_neg() } else { x }) as f64
            }
            None => value.parse::<f64>().ok()?,
        };
        return (number.is_finite() && number.fract() == 0.0 && (0.0..=9.0).contains(&number))
            .then_some(number as usize);
    }
    let label = value.replace('弱', "-").replace(['強', '强'], "+");
    if let Some(index) = LABELS.iter().position(|v| *v == label) { return Some(index); }
    let n = label.parse::<f64>().ok()?;
    if !n.is_finite() || n.fract() != 0.0 { return None; }
    match n as i64 { 0..=5 => Some(n as usize), 6 => Some(7), 7 => Some(9), _ => None }
}

#[no_mangle]
pub unsafe extern "C" fn rq_cwa_http_county_ranks_v1(
    data: *const u8, len: usize, out_len: *mut usize,
) -> *mut u8 {
    if data.is_null() || out_len.is_null() { return std::ptr::null_mut(); }
    let wire = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok((aliases, counties, inputs)) = serde_json::from_slice::<CountyRankWire>(wire)
    else { return std::ptr::null_mut(); };
    let mut ranks = std::collections::BTreeMap::<String, usize>::new();
    for (name, value, ordinal) in inputs {
        let Some(rank) = rank(&value, ordinal) else { continue; };
        let name = trim_wire(&name);
        let canonical = aliases.get(name).map_or(name, String::as_str);
        if !counties.contains(canonical) { continue; }
        ranks.entry(canonical.to_owned()).and_modify(|r| *r = (*r).max(rank)).or_insert(rank);
    }
    let rows: Vec<_> = ranks.into_iter().map(|(name, r)| (name, LABELS[r], r)).collect();
    let Ok(encoded) = serde_json::to_vec(&rows) else { return std::ptr::null_mut(); };
    let mut output = encoded.into_boxed_slice();
    unsafe { *out_len = output.len(); }
    let ptr = output.as_mut_ptr();
    std::mem::forget(output);
    ptr
}

#[no_mangle]
pub unsafe extern "C" fn rq_cwa_http_county_ranks_free_v1(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(ptr, len)) });
    }
}

#[no_mangle]
pub extern "C" fn rq_cwa_http_poll_policy_v1(op: u8, a: i64, b: i64, c: i64) -> i64 {
    match op {
        // a: fetch in flight; b: external push timestamp present; c: age micros
        0 => i64::from(a == 0 && (b == 0 || c >= 120_000_000)),
        1 => i64::from(a == b), // captured and current generation
        2 => a.wrapping_add(1), // stop invalidates prior replies
        3 => 30_000_000,        // default poll tick
        4 => 15_000_000,        // summary HTTP deadline
        5 => 6_000_000,         // detail HTTP deadline
        _ => -1,
    }
}

fn field_units(data: &serde_json::Value, key: &str) -> Option<Vec<u16>> {
    data[key].as_array()?.iter().map(|v| u16::try_from(v.as_u64()?).ok()).collect()
}

fn cwa_place(units: Vec<u16>) -> Vec<u16> {
    use crate::whews_ingress::trim_utf16;
    let ws = |c: &u16| *c != 0x85 && trim_utf16(std::slice::from_ref(c)).is_empty();
    let paren = |c: u16| matches!(c, 0x28 | 0x29 | 0xff08 | 0xff09);
    for (i, open) in units.iter().enumerate() {
        if !matches!(*open, 0x28 | 0xff08) { continue; }
        let rest = &units[i + 1..];
        let start = rest.iter().position(|c| !ws(c)).unwrap_or(rest.len());
        if rest.get(start) != Some(&0x4f4d)
            || !matches!(rest.get(start + 1), Some(0x65bc | 0x4e8e)) { continue; }
        let area = &rest[start + 2..];
        let Some(end) = area.iter().position(|c| paren(*c)) else { continue; };
        if end == 0 || !matches!(area[end], 0x29 | 0xff09) { continue; }
        let area = trim_utf16(&area[..end]);
        if !area.is_empty() { return area.to_vec(); }
        // The first syntactic match with whitespace-only group selects original.
        break;
    }
    if units.is_empty() { "未知地点".encode_utf16().collect() } else { units }
}

fn cwa_ordinal_text(units: Vec<u16>) -> Option<&'static str> {
    let text = String::from_utf16_lossy(crate::whews_ingress::trim_utf16(&units));
    let (negative, body) = if let Some(s) = text.strip_prefix('-') {
        (true, s)
    } else { (false, text.strip_prefix('+').unwrap_or(&text)) };
    let n = if let Some(hex) = body.strip_prefix("0x").or_else(|| body.strip_prefix("0X")) {
        if hex.is_empty() || !hex.bytes().all(|c| c.is_ascii_hexdigit()) { return None; }
        let n = u64::from_str_radix(hex, 16).ok()? as i64;
        if negative { n.wrapping_neg() } else { n }
    } else { text.parse::<i64>().ok()? };
    LABELS.get(usize::try_from(n).ok()?).copied()
}

#[no_mangle]
pub unsafe extern "C" fn rq_cwa_http_row_fields_v1(
    data: *const u8, len: usize, out_len: *mut usize,
) -> *mut u8 {
    use crate::whews_ingress::{projected_number, trim_utf16, whews_catalog_csis_zero_distance};
    use serde_json::{json, Value};
    if data.is_null() || out_len.is_null() { return std::ptr::null_mut(); }
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    let Ok(data) = serde_json::from_slice::<Value>(bytes) else { return std::ptr::null_mut(); };
    let value = if data["badTime"] == true {
        Value::Null
    } else {
        let origin = data["time"].as_i64().filter(|t| *t > 0)
            .and_then(|t| t.checked_add(28_800_000));
        let mut id = field_units(&data, "id").unwrap_or_default();
        if id.is_empty() {
            id = format!("cwa_{}", data["nowMs"].as_i64().unwrap_or_default()).encode_utf16().collect();
        }
        let location = cwa_place(field_units(&data, "loc")
            .or_else(|| field_units(&data, "placeName")).unwrap_or_default());
        let values = ["lat", "lon", "mag", "depth"].map(|k|
            projected_number(&data, &[k]).unwrap_or(0.0));
        let bits: Vec<_> = ["lat", "lon", "mag", "depth"].iter().zip(values).map(|(k, v)| {
            let u = if v.is_nan() {
                let units = field_units(&data, k).unwrap_or_default();
                if trim_utf16(&units).first() == Some(&u16::from(b'+')) {
                    0x7ff8_0000_0000_0000
                } else { 0xfff8_0000_0000_0000 }
            } else { v.to_bits() };
            [(u >> 32) as u32, u as u32]
        }).collect();
        let max = if values[2].is_nan() { 0 }
            else { whews_catalog_csis_zero_distance(values[2], values[3]) };
        // Invalid positive DateTime inputs reject the row, not wall-clock fallback.
        if data["time"].as_i64().is_some_and(|t| t > 0)
            && origin.is_none_or(|t| t > 8_640_000_000_000_000) {
            Value::Null
        } else {
            json!([id, origin, location,
                field_units(&data, "int").and_then(cwa_ordinal_text), bits, max])
        }
    };
    let Ok(encoded) = serde_json::to_vec(&value) else { return std::ptr::null_mut(); };
    let mut output = encoded.into_boxed_slice();
    unsafe { *out_len = output.len(); }
    let ptr = output.as_mut_ptr();
    std::mem::forget(output);
    ptr
}

#[no_mangle]
pub unsafe extern "C" fn rq_cwa_http_selection_v1(
    op: u8, a: *const u16, a_len: usize, b: *const u16, b_len: usize,
    facts: usize, key: *mut u16,
) -> i32 {
    match op {
        // Attached summary is eligible iff its typed wire ID equals the clicked
        // ID and all four required fields are numeric. Empty IDs remain eligible
        // here (but are rejected by the detail request key rule).
        0 => {
            if a.is_null() || b.is_null() || facts != 15 { return 0; }
            let raw_id = unsafe { std::slice::from_raw_parts(a, a_len) };
            let selected = unsafe { std::slice::from_raw_parts(b, b_len) };
            i32::from(raw_id == selected)
        }
        // Count-based choice after the caller's own event-identity predicate.
        1 => match facts { 0 => 0, 1 => 1, _ => 2 },
        // Cache/in-flight identity: historical literal pipe delimiter is retained.
        2 => {
            if a.is_null() || a_len == 0 { return 0; }
            if b.is_null() || key.is_null() { return -1; }
            let Some(len) = a_len.checked_add(b_len).and_then(|n| n.checked_add(1))
                .filter(|&n| n <= i32::MAX as usize && n <= facts) else { return -1 };
            unsafe {
                std::ptr::copy_nonoverlapping(a, key, a_len);
                key.add(a_len).write(u16::from(b'|'));
                std::ptr::copy_nonoverlapping(b, key.add(a_len + 1), b_len);
            }
            len as i32
        }
        _ => -1,
    }
}

#[no_mangle]
pub extern "C" fn rq_cwa_http_admission_v1(phase: u8, observed: i32) -> u8 {
    u8::from(match phase {
        0 => observed == 200, // HTTP transport status; do not decode other statuses
        1 => observed == 1,   // manually fetched catalogue requires a list
        2 => observed == 2,   // detail requires an object
        _ => false,
    })
}

#[no_mangle]
pub extern "C" fn rq_cwa_http_cache_plan_v1(phase: u8, a: usize, b: usize) -> usize {
    match phase {
        // 0 no cached row, 1 discard, 2 reuse and move to newest slot.
        0 if a == 0 => 0,
        0 if b == 0 => 1,
        0 => 2,
        // Evict this many from the oldest end of the host ordered storage.
        1 => a.saturating_sub(16),
        _ => 0,
    }
}
