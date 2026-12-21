use serde_json::{json, Value};
use std::collections::BTreeSet;
fn activity(raw: &Value) -> Result<Value, &'static str> {
    let rows = raw.as_array().ok_or("Invalid typhoon activity list")?;
    let mut ids = BTreeSet::new();
    for row in rows {
        let id = row
            .as_str()
            .ok_or("Invalid active typhoon ID")?
            .trim_matches(|c: char| c.is_whitespace() || c == '\u{FEFF}');
        if id.len() != 6 || !id.bytes().all(|c| c.is_ascii_digit()) {
            return Err("Invalid active typhoon ID");
        }
        ids.insert(id);
    }
    Ok(json!(ids))
}
fn detail(raw: &Value) -> Result<Value, &'static str> {
    if raw["identity"].as_str() != raw["expected"].as_str() || raw["expected"].is_null() {
        return Err("Mismatched typhoon detail");
    }
    if !matches!(raw["active"].as_str(), Some("0" | "1"))
        || raw["pointCount"].as_u64().filter(|n| *n > 0).is_none()
    {
        return Err("Invalid typhoon detail");
    }
    Ok(Value::Null)
}
fn track(raw: &Value) -> Result<Value, &'static str> {
    let expected = raw["pointCount"].as_u64().ok_or("Invalid typhoon track")?;
    let points = raw["points"].as_array().ok_or("Invalid typhoon track")?;
    let bounded = |value: &Value, max: f64| {
        value
            .as_str()
            .and_then(|s| s.parse::<f64>().ok())
            .is_some_and(|x| x.is_finite() && x.abs() <= max)
    };
    if points.len() as u64 != expected
        || points.iter().any(|p| {
            !bounded(&p[0], 90.0)
                || !bounded(&p[1], 180.0)
                || p[2].as_str().is_none_or(str::is_empty)
        })
    {
        return Err("Invalid typhoon track");
    }
    Ok(Value::Null)
}
pub(crate) fn validate(phase: u8, value: &Value) -> Result<Value, &'static str> {
    match phase {
        0 => activity(value),
        1 => detail(value),
        2 => track(value),
        _ => Err("Invalid typhoon validation phase"),
    }
}


#[no_mangle]
pub unsafe extern "C" fn rq_zj_typhoon_catalog_v1(
    phase: u8,
    input: *const u8,
    len: usize,
    output: *mut u8,
    cap: usize,
) -> isize {
    if input.is_null() || len > 16 * 1024 * 1024 {
        return -1;
    }
    let raw = unsafe { std::slice::from_raw_parts(input, len) };
    let Ok(value) = serde_json::from_slice(raw) else {
        return -1;
    };
    if phase > 2 {
        return -1;
    }
    let decision = validate(phase, &value);
    let response = match decision {
        Ok(value) => json!({"result":value}),
        Err(error) => json!({"error":error}),
    };
    let Ok(encoded) = serde_json::to_vec(&response) else {
        return -1;
    };
    if output.is_null() {
        return encoded.len() as isize;
    }
    if encoded.len() > cap {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(encoded.as_ptr(), output, encoded.len()) };
    encoded.len() as isize
}
