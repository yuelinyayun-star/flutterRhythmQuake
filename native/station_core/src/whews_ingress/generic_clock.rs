//! Time-field selection for the existing WHEWS generic catalog contract.
//! Civil fields are materialized by the host's DateTime constructor so local
//! DST representation stays where it was. No host parses source date strings.
use serde_json::{json, Value};

fn take_digit(a: &[u8], p: &mut usize, min: usize, max: usize) -> Option<i64> {
    let start = *p;
    let mut out = 0;
    let mut end = start;
    while end - start < max {
        let Some(&b) = a.get(end).filter(|c| c.is_ascii_digit()) else {
            break;
        };
        end += 1;
        out = out * 10 + i64::from(b - b'0');
    }
    if end - start < min {
        return None;
    }
    *p = end;
    Some(out)
}

fn eat(a: &[u8], p: &mut usize, byte: u8) -> bool {
    if a.get(*p) != Some(&byte) {
        return false;
    }
    *p += 1;
    true
}

fn fraction(a: &[u8], p: &mut usize, max: usize) -> Option<i64> {
    let start = *p;
    let mut value = 0;
    let mut digits = 0;
    while let Some(&b) = a.get(*p).filter(|c| c.is_ascii_digit()) {
        *p += 1;
        if digits < max {
            value = value * 10 + i64::from(b - b'0');
            digits += 1;
        }
    }
    if *p == start {
        return None;
    }
    Some(value * 10_i64.pow((max - digits) as u32))
}

fn prefix_civil(a: &[u8]) -> Option<[i64; 7]> {
    let mut p = 0;
    let year = take_digit(a, &mut p, 4, 4)?;
    if !eat(a, &mut p, b'-') {
        return None;
    }
    let month = take_digit(a, &mut p, 1, 2)?;
    if !eat(a, &mut p, b'-') {
        return None;
    }
    let day = take_digit(a, &mut p, 1, 2)?;
    let mut out = [year, month, day, 0, 0, 0, 0];
    if matches!(a.get(p), Some(b' ' | b'T')) {
        p += 1;
        if let Some(hour) = take_digit(a, &mut p, 1, 2) {
            if eat(a, &mut p, b':') {
                if let Some(minute) = take_digit(a, &mut p, 1, 2) {
                    out[3] = hour;
                    out[4] = minute;
                    if eat(a, &mut p, b':') {
                        if let Some(second) = take_digit(a, &mut p, 1, 2) {
                            out[5] = second;
                            if eat(a, &mut p, b'.') {
                                out[6] = fraction(a, &mut p, 3).unwrap_or(0) * 1000;
                            }
                        }
                    }
                }
            }
        }
    }
    Some(out)
}

fn strict(a: &[u8]) -> Option<([i64; 7], bool)> {
    let sign = if a.first() == Some(&b'-') { -1 } else { 1 };
    let first = usize::from(matches!(a.first(), Some(b'+' | b'-')));
    // The Dart ISO parser accepts a signed 4-6 digit year. The remaining
    // components may be compact; try longest first to preserve greediness.
    for width in (4..=6).rev() {
        if let Some(result) = strict_year(a, first, sign, width) {
            return Some(result);
        }
    }
    None
}

fn strict_year(a: &[u8], mut p: usize, sign: i64, width: usize) -> Option<([i64; 7], bool)> {
    let year = take_digit(a, &mut p, width, width)? * sign;
    eat(a, &mut p, b'-');
    let month = take_digit(a, &mut p, 2, 2)?;
    eat(a, &mut p, b'-');
    let day = take_digit(a, &mut p, 2, 2)?;
    let mut out = [year, month, day, 0, 0, 0, 0];
    if p == a.len() {
        return Some((out, false));
    }
    if !matches!(a.get(p), Some(b'T' | b' ')) {
        return None;
    }
    p += 1;
    out[3] = take_digit(a, &mut p, 2, 2)?;
    if a.get(p).is_some_and(|b| b.is_ascii_digit() || *b == b':') {
        eat(a, &mut p, b':');
        out[4] = take_digit(a, &mut p, 2, 2)?;
        if a.get(p).is_some_and(|b| b.is_ascii_digit() || *b == b':') {
            eat(a, &mut p, b':');
            out[5] = take_digit(a, &mut p, 2, 2)?;
            if matches!(a.get(p), Some(b'.' | b',')) {
                p += 1;
                out[6] = fraction(a, &mut p, 6)?;
            }
        }
    }
    if p == a.len() {
        return Some((out, false));
    }
    eat(a, &mut p, b' ');
    match a.get(p) {
        Some(b'z' | b'Z') if p + 1 == a.len() => Some((out, true)),
        Some(b'+' | b'-') => {
            let negative = a[p] == b'-';
            p += 1;
            let hour = take_digit(a, &mut p, 2, 2)?;
            let min = if p == a.len() {
                0
            } else {
                eat(a, &mut p, b':');
                take_digit(a, &mut p, 2, 2)?
            };
            if p != a.len() {
                return None;
            }
            let offset = hour * 60 + min;
            out[4] += if negative { offset } else { -offset };
            Some((out, true))
        }
        _ => None,
    }
}

fn has_explicit_offset(a: &[u8]) -> bool {
    a.contains(&b'z')
        || a.contains(&b'Z')
        || a.len().checked_sub(6).is_some_and(|i| {
            matches!(a[i], b'+' | b'-')
                && a[i + 3] == b':'
                && [a[i + 1], a[i + 2], a[i + 4], a[i + 5]]
                    .into_iter()
                    .all(|b| b.is_ascii_digit())
        })
}

// Match DateTime's range check for UTC strings, including civil overflow.
// Local boundary cases are checked by the host constructor as usual.
fn valid_clock([y, m, d, h, min, sec, micros]: [i64; 7]) -> bool {
    let y = y + (m - 1).div_euclid(12);
    let m = (m - 1).rem_euclid(12) + 1;
    let y = y - i64::from(m <= 2);
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let mp = if m > 2 { m - 3 } else { m + 9 };
    let days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * mp + 2) / 5 + d - 1 - 719468;
    let seconds = ((days * 24 + h) * 60 + min) * 60 + sec;
    // Dart VM civil constructor uses signed microseconds before its range check.
    let us = seconds.wrapping_mul(1_000_000).wrapping_add(micros);
    us.unsigned_abs() <= 8_640_000_000_000_000_000
}

pub(super) fn parse(value: &Value) -> Option<Value> {
    parse_at_zone(value, 480)
}

pub(super) fn parse_at_zone(value: &Value, source_minutes: i64) -> Option<Value> {
    if let Some(n) = value.as_i64() {
        let ms = if n.unsigned_abs() >= 100_000_000_000 {
            n
        } else {
            n * 1000
        };
        return Some(json!({"epochMs": ms, "sourceMinutes": source_minutes}));
    }
    if let Some(n) = value.as_f64() {
        let ms = if n.abs() >= 100_000_000_000.0 {
            n
        } else {
            n * 1000.0
        };
        return Some(json!({"epochMs": ms as i64, "sourceMinutes": source_minutes}));
    }
    let normalized = super::trim(value.as_str()?).replace('/', "-");
    let a = normalized.as_bytes();
    if has_explicit_offset(a) {
        let (mut fields, utc) = strict(a)?;
        if !utc || !valid_clock(fields) {
            return None;
        }
        fields[4] += source_minutes;
        if !valid_clock(fields) {
            return None;
        }
        return Some(json!({"civil": fields, "normalizeUtc": true}));
    }
    if let Some(fields) = prefix_civil(a) {
        return Some(json!({"civil": fields, "normalizeUtc": false}));
    }
    let (fields, utc) = strict(a)?;
    if !valid_clock(fields) {
        return None;
    }
    Some(json!({"civil": fields, "normalizeUtc": utc}))
}

pub(crate) fn wire_time_text(value: &Value) -> Option<String> {
    let units = value
        .as_array()?
        .iter()
        .map(|unit| u16::try_from(unit.as_u64()?).ok())
        .collect::<Option<Vec<u16>>>()?;
    Some(String::from_utf16_lossy(&units))
}

// Realtime stations use exactly DateTime.tryParse, not the permissive
// earthquake catalog prefix grammar, and keep the resulting instant UTC.
pub(crate) fn station_instant(text: &str, local_source_minutes: i64) -> Option<Value> {
    let (fields, utc) = strict(text.as_bytes())?;
    if utc && !valid_clock(fields) {
        return None;
    }
    Some(json!({"civil":fields,"isUtc":utc,"sourceMinutes":if utc {0} else {local_source_minutes}}))
}

pub(crate) fn typed_wire(raw: &Value, key: &str, zone: i64) -> Option<Value> {
    let numeric = &raw["clockNumbers"][key];
    if numeric.is_number() {
        return parse_at_zone(numeric, zone);
    }
    let text = wire_time_text(&raw["clockTexts"][key])?;
    parse_at_zone(&Value::String(text), zone)
}

pub(super) fn select(raw: &Value, aliases: &[&str]) -> Value {
    aliases
        .iter()
        .find_map(|key| parse(&raw[*key]))
        .unwrap_or(Value::Null)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn legacy_clock_prefix_and_explicit_offsets_are_distinct() {
        assert_eq!(
            parse(&json!("2026-9-7T1:2:3.123456")).unwrap()["civil"],
            json!([2026, 9, 7, 1, 2, 3, 123000])
        );
        assert_eq!(
            parse(&json!("2026-09-17T12:34:56+0900")).unwrap()["civil"],
            json!([2026, 9, 17, 12, 34, 56, 0])
        );
        assert_eq!(
            parse(&json!("20260917T123456+0900")).unwrap()["civil"],
            json!([2026, 9, 17, 12, -506, 56, 0])
        );
        assert_eq!(
            parse(&json!("2026-09-17T12:34:56+09:00")).unwrap()["civil"],
            json!([2026, 9, 17, 12, -26, 56, 0])
        );
        assert_eq!(
            parse(&json!("2026-9-7T1:ab")).unwrap()["civil"],
            json!([2026, 9, 7, 0, 0, 0, 0])
        );
        assert!(parse(&json!("2026-09-17 12:00 timezone")).is_none());
    }
}
