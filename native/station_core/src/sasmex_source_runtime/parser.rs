//! SASMEX relay-field parsing. Naive civil dates are carried to the OS-local
//! timezone adapter; UTC conversions and precedence stay in this module.
use serde_json::{json, Value};

const MAX_MS: f64 = 8_640_000_000_000_000.0;
const MAX_US: i64 = 8_640_000_000_000_000_000;

fn cleaned(v: &Value) -> Option<&str> {
    let t = v
        .as_str()?
        .trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
    (!t.is_empty()).then_some(t)
}
fn number(v: &Value) -> Option<f64> {
    cleaned(v)?.parse::<f64>().ok().filter(|x| x.is_finite())
}
fn first_non_null<'a>(v: &'a Value, keys: &[&str]) -> &'a Value {
    for key in keys {
        if !v[*key].is_null() {
            return &v[*key];
        }
    }
    &Value::Null
}
fn days(y: i64, m: i64, d: i64) -> i64 {
    // Normalize overflow months/days exactly like DateTime before conversion.
    let y = y + (m - 1).div_euclid(12);
    let m = (m - 1).rem_euclid(12) + 1;
    let y = y - i64::from(m <= 2);
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = m + if m > 2 { -3 } else { 9 };
    era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * mp + 2) / 5 + d - 1 - 719468
}
fn pair(src: &[u8], at: &mut usize) -> Option<i64> {
    let part = src.get(*at..*at + 2)?;
    if part.iter().any(|n| !n.is_ascii_digit()) {
        return None;
    }
    *at += 2;
    Some(i64::from((part[0] - b'0') * 10 + (part[1] - b'0')))
}
fn take(src: &[u8], at: &mut usize, ch: u8) -> bool {
    if src.get(*at) == Some(&ch) {
        *at += 1;
        true
    } else {
        false
    }
}
fn parse_iso_year(s: &str, year_len: usize) -> Option<Value> {
    let src = s.as_bytes();
    let sign = usize::from(matches!(src.first(), Some(b'+' | b'-')));
    let at_year = sign + year_len;
    if !src.get(sign..at_year)?.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let year = s.get(..at_year)?.parse::<i64>().ok()?;
    let mut at = at_year;
    take(src, &mut at, b'-');
    let month = pair(src, &mut at)?;
    take(src, &mut at, b'-');
    let day = pair(src, &mut at)?;
    let (mut h, mut min, mut sec, mut frac) = (0, 0, 0, 0);
    let mut shift: Option<i64> = None;
    if at < src.len() {
        if !take(src, &mut at, b' ') && !take(src, &mut at, b'T') {
            return None;
        }
        h = pair(src, &mut at)?;
        if matches!(src.get(at), Some(b':' | b'0'..=b'9')) {
            take(src, &mut at, b':');
            min = pair(src, &mut at)?;
            if matches!(src.get(at), Some(b':' | b'0'..=b'9')) {
                take(src, &mut at, b':');
                sec = pair(src, &mut at)?;
                if take(src, &mut at, b'.') || take(src, &mut at, b',') {
                    let start = at;
                    let mut scale = 100000;
                    while let Some(n @ b'0'..=b'9') = src.get(at).copied() {
                        frac += i64::from(n - b'0') * scale;
                        scale /= 10;
                        at += 1;
                    }
                    if at == start {
                        return None;
                    }
                }
            }
        }
        if at < src.len() {
            take(src, &mut at, b' ');
            if take(src, &mut at, b'Z') || take(src, &mut at, b'z') {
                shift = Some(0);
            } else {
                let sign = if take(src, &mut at, b'+') {
                    1
                } else if take(src, &mut at, b'-') {
                    -1
                } else {
                    return None;
                };
                let zh = pair(src, &mut at)?;
                let mut zm = 0;
                if at < src.len() {
                    take(src, &mut at, b':');
                    zm = pair(src, &mut at)?;
                }
                shift = Some(sign * (zh * 60 + zm));
            }
        }
    }
    if at != src.len() {
        return None;
    }
    if let Some(shift) = shift {
        let seconds = days(year, month, day) * 86400 + h * 3600 + (min - shift) * 60 + sec;
        let us = seconds.checked_mul(1_000_000)?.checked_add(frac)?;
        (us.unsigned_abs() <= MAX_US as u64).then_some(json!(us))
    } else {
        Some(json!([year, month, day, h, min, sec, frac]))
    }
}
fn iso(v: &Value) -> Option<Value> {
    let s = cleaned(v)?;
    for year_len in (4..=6).rev() {
        if let Some(time) = parse_iso_year(s, year_len) {
            return Some(time);
        }
    }
    None
}

pub(super) fn project(frame: &Value) -> Option<Value> {
    let frame_type = frame["type"].as_str()?;
    if !matches!(frame_type, "update" | "snapshot" | "query_response") {
        return None;
    }
    let body = &frame["body"];
    if !body.is_object()
        || body["type"] == "heartbeat"
        || body["isSimulation"] == true
        || body["isReplay"] == true
    {
        return None;
    }
    let id = cleaned(first_non_null(body, &["eventId", "id"]))?;
    let sent = iso(&body["sent"]);
    let updated = iso(&body["updated"]);
    let mut origins = Vec::new();
    if let Some(epoch) = number(&body["epochMs"]) {
        let ms = if epoch.abs() < 100_000_000_000.0 {
            epoch * 1000.0
        } else {
            epoch
        };
        let ms = ms.round();
        // The old fromMillisecondsSinceEpoch throws instead of falling through.
        if ms.abs() > MAX_MS {
            return None;
        }
        origins.push(json!(ms as i64 * 1000));
    }
    origins.extend(sent.iter().chain(updated.iter()).cloned());
    if origins.is_empty() {
        return None;
    }
    let reports: Vec<Value> = updated.into_iter().chain(sent).collect();
    let coordinates = number(&body["lat"])
        .zip(number(&body["lng"]))
        .filter(|(lat, lng)| lat.abs() <= 90.0 && lng.abs() <= 180.0);
    let location = cleaned(first_non_null(body, &["region", "place", "location"])).unwrap_or("");
    let warn = cleaned(&body["severity"]).is_some_and(|raw| raw.eq_ignore_ascii_case("severe"));
    Some(json!({
        "id":id, "origins":origins,"reports":reports,
        "coordinates":coordinates, "location":location,
        "warn":warn,"snapshot":frame_type != "update",
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn same_utc_offset_compact_and_overflow_calendar() {
        let p = |s| iso(&json!(s)).unwrap();
        assert_eq!(
            p("2026-10-17T09:36:57.204067Z"),
            p("20261017 183657.20406709+0900")
        );
        assert_eq!(
            p("2026-10-17T09:36:57.204067Z"),
            p("2026-10-17T03:36:57.204067-06")
        );
        assert_eq!(p("2020-01-42T00Z"), p("2020-02-11T00:00:00z"));
        assert_eq!(p("2026-10-17"), json!([2026, 10, 17, 0, 0, 0, 0]));
        assert_eq!(
            p("2026-10-17 10:00:00,1"),
            json!([2026, 10, 17, 10, 0, 0, 100000])
        );
        assert!(iso(&json!("2026-10-17Z")).is_none());
    }
}
