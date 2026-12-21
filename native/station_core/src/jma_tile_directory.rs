use serde_json::Value;
#[cfg(target_arch = "wasm32")]
use std::collections::BTreeMap;

#[cfg(target_arch = "wasm32")]
mod web_owner;

#[derive(Clone)]
pub(crate) struct Frame {
    pub(crate) base: String,
    pub(crate) valid: String,
    pub(crate) epoch: i64,
}
fn entries(bytes: &[u8]) -> Option<Vec<Value>> {
    let value: Value =
        serde_json::from_slice(bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes)).ok()?;
    if let Value::Array(rows) = value {
        Some(rows)
    } else {
        None
    }
}
fn times(row: &Value, satellite: bool) -> Option<(String, String)> {
    let text = |key| {
        let v = row
            .get(key)
            .filter(|v| !v.is_null())
            .map(|v| {
                v.as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| v.to_string())
            })
            .unwrap_or_default();
        if satellite {
            v
        } else {
            v.trim().to_owned()
        }
    };
    let base = text("basetime");
    let valid = text("validtime");
    if base.is_empty() || valid.is_empty() {
        return None;
    }
    if satellite && (!row["basetime"].is_string() || !row["validtime"].is_string()) {
        return None;
    }
    if !satellite
        && row["elements"]
            .as_array()
            .is_some_and(|v| !v.iter().any(|v| v.as_str() == Some("hrpns")))
    {
        return None;
    }
    Some((base, valid))
}
pub(crate) fn stamp_parts(text: &str, satellite: bool) -> Option<[i64; 6]> {
    let v = if satellite { text } else { text.trim() };
    if (satellite && v.len() != 14)
        || (!satellite && v.len() < 12)
        || !v.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let p = |a, b| v.get(a..b)?.parse::<i64>().ok();
    Some([
        p(0, 4)?,
        p(4, 6)?,
        p(6, 8)?,
        p(8, 10)?,
        p(10, 12)?,
        if v.len() >= 14 { p(12, 14)? } else { 0 },
    ])
}
pub(crate) fn utc_stamp(text: &str, _satellite: bool) -> Option<i64> {
    let [y, m, d, h, mi, se] = stamp_parts(text, true)?;
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let length = match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if leap {
                29
            } else {
                28
            }
        }
        _ => return None,
    };
    if d < 1 || d > length || h > 23 || mi > 59 || se > 59 {
        return None;
    }
    Some((days(y, m, d) * 86400 + h * 3600 + mi * 60 + se) * 1000)
}
pub(crate) fn frame(
    bytes: &[u8],
    satellite: bool,
    clock: impl Fn(&str, bool) -> Option<i64>,
) -> Option<Frame> {
    let mut latest: Option<Frame> = None;
    for row in entries(bytes)? {
        let Some((base, valid)) = times(&row, satellite) else {
            continue;
        };
        if satellite && utc_stamp(&base, true).is_none() {
            continue;
        }
        let Some(epoch) = clock(&valid, satellite)
            .or_else(|| (!satellite).then(|| clock(&base, false)).flatten())
        else {
            continue;
        };
        let next = Frame { base, valid, epoch };
        if latest.as_ref().is_none_or(|old| {
            next.epoch > old.epoch
                || (next.epoch == old.epoch
                    && if satellite {
                        next.base > old.base
                    } else {
                        next.valid > old.valid
                    })
        }) {
            latest = Some(next);
        }
    }
    latest
}
#[cfg(target_arch = "wasm32")]
fn radar_clock_inputs(bytes: &[u8]) -> Option<BTreeMap<String, [i64; 6]>> {
    let mut times_by_key = BTreeMap::new();
    for row in entries(bytes)? {
        if let Some((base, valid)) = times(&row, false) {
            for key in [base, valid] {
                if let Some(parts) = stamp_parts(&key, false) {
                    times_by_key.insert(key, parts);
                }
            }
        }
    }
    Some(times_by_key)
}

pub(crate) fn days(y: i64, m: i64, d: i64) -> i64 {
    let y = y - i64::from(m <= 2);
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = m + if m > 2 { -3 } else { 9 };
    era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * mp + 2) / 5 + d - 1 - 719468
}
