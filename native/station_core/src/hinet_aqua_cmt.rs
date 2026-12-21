//! Hi-net AQUA CMT candidate. No I/O or platform state.
use serde_json::{json, Value};

fn tags<'a>(html: &'a str, prefix: &str, end: &str) -> Vec<(&'a str, &'a str)> {
    let mut out = Vec::new();
    let mut rest = html;
    while let Some((_, start)) = rest.split_once(prefix) {
        let Some((attrs, body)) = start.split_once('>') else {
            break;
        };
        let Some((cell, next)) = body.split_once(end) else {
            break;
        };
        out.push((attrs, cell));
        rest = next;
    }
    out
}

fn clean(mut text: &str) -> String {
    let mut result = String::new();
    while let Some((head, tail)) = text.split_once('<') {
        let Some((_, next)) = tail.split_once('>') else {
            break;
        };
        result.push_str(head);
        text = next;
    }
    result.push_str(text);
    result
        .replace("&nbsp;", " ")
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&#730;", "°")
        .trim()
        .to_owned()
}

fn number(s: &str) -> Option<f64> {
    match s {
        "Infinity" | "+Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        "NaN" | "-NaN" | "+NaN" => Some(f64::NAN),
        s if s.as_bytes().iter().any(u8::is_ascii_digit) => s.parse().ok(),
        _ => None,
    }
}

fn numeric(x: Option<f64>) -> Value {
    match x {
        Some(x) if x.is_nan() => json!("NaN"),
        Some(x) if x == f64::INFINITY => json!("Infinity"),
        Some(x) if x == f64::NEG_INFINITY => json!("-Infinity"),
        Some(x) => json!(x),
        None => Value::Null,
    }
}

fn magnitude_before(s: &str, tails: &[&str]) -> Option<f64> {
    for (start, c) in s.char_indices() {
        if !c.is_ascii_digit() {
            continue;
        }
        let rest = &s[start..];
        let b = rest.as_bytes();
        let mut end = b.iter().take_while(|c| c.is_ascii_digit()).count();
        if b.get(end) == Some(&b'.') {
            end += 1;
            while b.get(end).is_some_and(u8::is_ascii_digit) {
                end += 1;
            }
        }
        if tails
            .iter()
            .any(|tail| rest[end..].trim_start().starts_with(tail))
        {
            return number(&rest[..end]);
        }
    }
    None
}

fn jst_parts(s: &str) -> Option<[u32; 6]> {
    fn take_num(s: &mut &str, n: usize) -> Option<u32> {
        let digits = s.get(..n)?;
        if !digits.bytes().all(|c| c.is_ascii_digit()) {
            return None;
        }
        *s = &s[n..];
        digits.parse().ok()
    }
    fn at(mut s: &str) -> Option<[u32; 6]> {
        let year = take_num(&mut s, 4)?;
        s = s.strip_prefix('-')?;
        let month = take_num(&mut s, 2)?;
        s = s.strip_prefix('-')?;
        let day = take_num(&mut s, 2)?;
        let next = s.trim_start();
        if next.len() == s.len() {
            return None;
        }
        s = next;
        let hour = take_num(&mut s, 2)?;
        s = s.strip_prefix(':')?;
        let minute = take_num(&mut s, 2)?;
        s = s.strip_prefix(':')?;
        let sec = take_num(&mut s, 2)?;
        Some([year, month, day, hour, minute, sec])
    }
    s.char_indices().find_map(|(i, _)| at(&s[i..]))
}

fn angle(s: &str) -> Vec<String> {
    s.replace(['°', '˚'], "")
        .replace("&#730;", "")
        .split('/')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect()
}

fn project(html: &str) -> Value {
    let mut rows = Vec::new();
    // Locate a matching tr header before consuming its body, like RegExp.
    let mut remainder = html;
    while let Some((_, candidate)) = remainder.split_once("<tr") {
        remainder = candidate;
        if !candidate.starts_with(char::is_whitespace) {
            continue;
        }
        let Some(tail) = candidate.trim_start().strip_prefix("id=\"lst") else {
            continue;
        };
        let Some((id, html_tail)) = tail.split_once('"') else {
            continue;
        };
        if id.is_empty() || !id.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let Some((_, after_header)) = html_tail.split_once('>') else {
            break;
        };
        let Some((body, after_row)) = after_header.split_once("</tr>") else {
            break;
        };
        remainder = after_row;
        let c: Vec<_> = tags(body, "<td", "</td>")
            .into_iter()
            .map(|(_, cell)| clean(cell))
            .collect();
        if c.len() < 12 || c[11] != "C" {
            continue;
        }
        let (Some(date), Some(lat), Some(lng)) = (
            jst_parts(&c[0]),
            magnitude_before(&c[2], &["N", "S"]),
            magnitude_before(&c[3], &["E", "W"]),
        ) else {
            continue;
        };
        let quality = number(&c[9]);
        if quality.is_some_and(|v| v < 50.) {
            continue;
        }
        let lat = if c[2].contains('S') { -lat } else { lat };
        let lng = if c[3].contains('W') { -lng } else { lng };
        let depth = magnitude_before(&c[4], &["km"]);
        let angles = [angle(&c[6]), angle(&c[7]), angle(&c[8])];
        let plane = |i: usize| {
            if angles.iter().any(|a| a.len() <= i) {
                return String::new();
            }
            format!("{}/{}/{}", angles[0][i], angles[1][i], angles[2][i])
        };
        let count = c[10].parse::<i64>().ok().or_else(|| {
            let raw = c[10].strip_prefix('+').unwrap_or(&c[10]);
            if let Some(hex) = raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X")) {
                u64::from_str_radix(hex, 16).ok().map(|n| n as i64)
            } else if let Some(hex) = raw.strip_prefix("-0x").or_else(|| raw.strip_prefix("-0X")) {
                u64::from_str_radix(hex, 16)
                    .ok()
                    .map(|n| (n as i64).wrapping_neg())
            } else {
                None
            }
        });
        let [year, month, day, hour, minute, second] = date.map(|part| part as i32);
        let utc_civil = [year, month, day, hour - 9, minute, second];
        rows.push(
            json!({"eventId":format!("hinet_aqua_cmt_{id}"), "originCivil":utc_civil,
            "latitude":numeric(Some(lat)), "longitude":numeric(Some(lng)),
            "depth":numeric(depth.or(Some(-1.))), "centroidDepth":numeric(depth),
            "magnitude":numeric(number(&c[5]).or(Some(-1.))), "location":c[1],
            "nodalPlane1":plane(0),"nodalPlane2":plane(1),"quality":numeric(quality.or(Some(0.))),
            "stationCount":count.unwrap_or(0), "aquaType":"C","reviewType":"auto",
            "cmtMetadata":{"varianceReduction":numeric(quality),"stationCount":count}}),
        );
    }
    json!(rows)
}

fn monthly(year: i32, month: u8) -> Option<Value> {
    if !(1..=12).contains(&month) {
        return None;
    }
    let prior = if month == 1 {
        (year.checked_sub(1)?, 12)
    } else {
        (year, month - 1)
    };
    Some(json!([
        [year, i32::from(month)],
        [prior.0, i32::from(prior.1)]
    ]))
}

fn order(times: Vec<String>) -> Option<Value> {
    let mut ids = super::hinet_aqua_dart_sort::permutation(&times);
    ids.truncate(50);
    Some(json!(ids))
}
/// Runtime state crosses the wire as a small opaque snapshot. Timer and HTTP
/// completion remain host effects; the same stale completion transitions are
/// intentionally retained instead of repairing an old stop/restart race.
fn lifecycle(input: &str) -> Option<Value> {
    let (event, generation, initialized, fetching) =
        serde_json::from_str::<(u8, i64, bool, bool)>(input).ok()?;
    match event {
        0 if fetching => Some(Value::Null),
        0 => Some(json!([generation, initialized, true])),
        1 => Some(json!([generation.wrapping_add(1), false, false])),
        2 => Some(json!([generation, true, fetching])),
        3 => Some(json!([generation, initialized, false])),
        _ => None,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_hinet_aqua_cmt_v1(
    phase: u8,
    input: *const u8,
    len: usize,
    out: *mut u8,
    capacity: usize,
) -> isize {
    if input.is_null() || len > 16 * 1024 * 1024 {
        return -1;
    }
    let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(input, len) }) else {
        return -1;
    };
    let value = match phase {
        0 => Some(project(text)),
        1 => serde_json::from_str::<(i32, u8)>(text)
            .ok()
            .and_then(|(y, m)| monthly(y, m)),
        2 => serde_json::from_str::<Vec<String>>(text)
            .ok()
            .and_then(order),
        3 => Some(json!(300_000)),
        4 => serde_json::from_str::<i32>(text)
            .ok()
            .map(|status| json!(status == 200)),
        5 => serde_json::from_str::<(i64, i64)>(text)
            .ok()
            .map(|(current, expected)| json!(current == expected)),
        6 => serde_json::from_str::<bool>(text)
            .ok()
            .map(|active| json!(!active)),
        7 => lifecycle(text),
        8 => match serde_json::from_str::<(i32,u8)>(text) {
            Ok((year,month)) if (1..=12).contains(&month) => Some(json!(format!("https://www.hinet.bosai.go.jp/AQUA/aqua_catalogue.php?LANG=ja&y={year}&m={month:02}"))),
            _ => None,
        },
        9 => Some(json!(1)),
        _ => None,
    };
    let Some(bytes) = value.and_then(|value| serde_json::to_vec(&value).ok()) else {
        return -1;
    };
    if out.is_null() {
        return bytes.len() as isize;
    }
    if capacity < bytes.len() {
        return -1;
    }
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
    bytes.len() as isize
}
