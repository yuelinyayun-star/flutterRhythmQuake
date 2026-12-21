//! Canonical v3 arrival index. Other Dart DateTime forms are compatibility.
use serde_json::Value;
use std::io;

pub(super) fn canonical_micros(text: &str) -> Option<i64> {
    let b = text.as_bytes();
    if !matches!(b.len(), 24 | 27)
        || b.last() != Some(&b'Z')
        || ![(4,b'-'),(7,b'-'),(10,b'T'),(13,b':'),(16,b':'),(19,b'.')]
            .iter().all(|&(i,c)| b[i] == c)
    { return None; }
    let int = |i, j| -> Option<i64> {
        let bytes = b.get(i..j)?;
        bytes.iter().try_fold(0_i64, |n, &digit| {
            digit.is_ascii_digit().then(|| n * 10 + (digit - b'0') as i64)
        })
    };
    let (year, month, day) = (int(0,4)?, int(5,7)?, int(8,10)?);
    let (hour, min, sec) = (int(11,13)?, int(14,16)?, int(17,19)?);
    if year == 0 || !(1..=12).contains(&month) || hour > 23 || min > 59 || sec > 59 {
        return None;
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days = [31, if leap { 29 } else { 28 },31,30,31,30,31,31,30,31,30,31];
    if day < 1 || day > days[(month - 1) as usize] {
        return None;
    }
    let y = year - if month <= 2 { 1 } else { 0 };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = if month > 2 { month - 3 } else { month + 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let epoch_days = era * 146_097 + doe - 719_468;
    let fraction = int(20, b.len()-1)? * if b.len() == 24 { 1000 } else { 1 };
    Some((((epoch_days * 24 + hour) * 60 + min) * 60 + sec) * 1_000_000 + fraction)
}

pub(super) fn project(bytes: &[u8]) -> io::Result<Vec<u8>> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidData, "Invalid ZIP arrivals payload");
    if bytes.len() > 1024 * 1024 { return Err(invalid()); }
    let arrivals: Vec<Value> = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    let parsed: Option<Vec<Option<i64>>> = arrivals.iter().map(|v| match v {
        Value::Null => Some(None),
        Value::String(t) => canonical_micros(t).map(Some),
        _ => None,
    }).collect();
    // Any foreign spelling remains whole-list Dart compatibility, including
    // DateTime's normalization of noncanonical but accepted dates/offsets.
    serde_json::to_vec(&parsed).map_err(|_| invalid())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserves_null_order_signed_epoch_and_micros() {
        assert_eq!(project(br#"["1969-12-31T23:59:59.999999Z",null,"1970-01-01T00:00:00.001Z"]"#).unwrap(), b"[-1,null,1000]");
    }
    #[test]
    fn normalization_and_offsets_stay_in_compatibility() {
        assert_eq!(project(br#"["2000-02-30T00:00:00.000Z"]"#).unwrap(), b"null");
        assert_eq!(project(br#"["1970-01-01T08:00:00.000+08:00"]"#).unwrap(), b"null");
        assert_eq!(canonical_micros("2000-02-29T00:00:00.000Z"), Some(951_782_400_000_000));
    }
}


// Explicitly zoned Dart DateTime.parse grammar: civil overflow, offsets,
// optional separators. Local timestamps keep the host's local clock rules.
pub(super) fn import_zoned_micros(text: &str) -> Option<i64> {
    if let Some(v) = canonical_micros(text) { return Some(v); }
    let bytes = text.as_bytes();
    let (start, sign) = match bytes.first() {
        Some(b'-') => (1, -1), Some(b'+') => (1, 1), _ => (0, 1),
    };
    fn digits(b: &[u8], i: &mut usize, count: usize) -> Option<i64> {
        let mut value = 0;
        for _ in 0..count {
            let digit = *b.get(*i)?;
            if !digit.is_ascii_digit() { return None; }
            value = value * 10 + (digit - b'0') as i64;
            *i += 1;
        }
        Some(value)
    }
    fn skip(b: &[u8], i: &mut usize, byte: u8) {
        if b.get(*i) == Some(&byte) { *i += 1; }
    }
    fn zone(b: &[u8], mut i: usize) -> Option<i64> {
        skip(b, &mut i, b' ');
        let first = *b.get(i)?;
        i += 1;
        let offset = match first {
            b'Z' | b'z' => 0,
            b'+' | b'-' => {
                let hours = digits(b, &mut i, 2)?;
                let minutes = if i < b.len() {
                    skip(b,&mut i,b':'); digits(b,&mut i,2)?
                } else { 0 };
                (hours * 60 + minutes) * if first == b'-' {-1} else {1}
            }
            _ => return None,
        };
        (i == b.len()).then_some(offset)
    }
    for year_len in (4..=6).rev() {
        let mut i = start;
        let Some(y) = digits(bytes,&mut i,year_len) else { continue; };
        skip(bytes,&mut i,b'-');
        let Some(month) = digits(bytes,&mut i,2) else { continue; };
        skip(bytes,&mut i,b'-');
        let Some(day) = digits(bytes,&mut i,2) else { continue; };
        let Some(b'T' | b' ') = bytes.get(i).copied() else { continue; };
        i += 1;
        let Some(hour) = digits(bytes,&mut i,2) else { continue; };
        let (mut minute,mut second,mut fraction) = (0,0,0);
        if bytes.get(i).is_some_and(|b| *b == b':' || b.is_ascii_digit()) {
            skip(bytes,&mut i,b':');
            let Some(value) = digits(bytes,&mut i,2) else { continue; };
            minute = value;
            if bytes.get(i).is_some_and(|b| *b == b':' || b.is_ascii_digit()) {
                skip(bytes,&mut i,b':');
                let Some(value) = digits(bytes,&mut i,2) else { continue; };
                second = value;
                if matches!(bytes.get(i), Some(b'.' | b',')) {
                    i += 1;
                    let beginning = i;
                    while bytes.get(i).is_some_and(u8::is_ascii_digit) {
                        if i - beginning < 6 { fraction = fraction * 10 + (bytes[i] - b'0') as i64; }
                        i += 1;
                    }
                    if i == beginning { continue; }
                    for _ in (i - beginning)..6 { fraction *= 10; }
                }
            }
        }
        let Some(offset) = zone(bytes,i) else { continue; };
        let year = y * sign + (month - 1).div_euclid(12);
        let month = (month - 1).rem_euclid(12) + 1;
        let annual = year - i64::from(month <= 2);
        let era = annual.div_euclid(400);
        let yoe = annual - era * 400;
        let mp = if month > 2 { month - 3 } else { month + 9 };
        let doy = (153 * mp + 2) / 5 + day - 1;
        let epoch_days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
        let value = (((i128::from(epoch_days) * 24 + i128::from(hour)) * 60
            + i128::from(minute - offset)) * 60 + i128::from(second)) * 1_000_000 + i128::from(fraction);
        return (value.abs() <= 8_640_000_000_000_000_000).then_some(value as i64);
    }
    None
}

pub(super) fn project_wide(bytes: &[u8]) -> io::Result<Vec<u8>> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidData, "回放接收时间必须包含时区");
    let rows: Vec<Value> = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    let mut arrivals = Vec::with_capacity(rows.len());
    for row in rows {
        arrivals.push(match row {
            Value::Null => None,
            Value::String(value) => Some(import_zoned_micros(&value).ok_or_else(invalid)?),
            _ => return Err(invalid()),
        });
    }
    serde_json::to_vec(&arrivals).map_err(|_| invalid())
}
