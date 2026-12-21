//! Independent JMA AshInfo HTTP supplement; no WHEWS transport changes.
use serde_json::{json, Value};
use std::collections::HashSet;

fn trim(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn matches_name(word: &str, tag: &str, optional_prefix: bool) -> bool {
    if word == tag {
        return true;
    }
    optional_prefix
        && word.split_once(':').is_some_and(|(prefix, bare)| {
            bare == tag
                && !prefix.is_empty()
                && prefix
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'_')
        })
}

fn nodes<'a>(
    mut input: &'a str,
    tag: &'a str,
    prefix: bool,
) -> impl Iterator<Item = (&'a str, &'a str)> {
    std::iter::from_fn(move || loop {
        let start = input.find('<')?;
        let piece = &input[start + 1..];
        let end = piece.find('>')?;
        let head = &piece[..end];
        input = &piece[end + 1..];
        let name_end = head.find(char::is_whitespace).unwrap_or(head.len());
        if !matches_name(&head[..name_end], tag, prefix) {
            continue;
        }
        let mut range = input;
        while let Some(start_close) = range.find("</") {
            let tail = &range[start_close + 2..];
            let Some(end_close) = tail.find('>') else {
                break;
            };
            if matches_name(&tail[..end_close], tag, prefix) {
                let body_len = (input.len() - range.len()) + start_close;
                let body = &input[..body_len];
                input = &tail[end_close + 1..];
                return Some((&head[name_end..], body));
            }
            range = &tail[end_close + 1..];
        }
    })
}

fn section<'a>(raw: &'a str, tag: &'a str, prefix: bool) -> Option<&'a str> {
    nodes(raw, tag, prefix).next().map(|(_, text)| text)
}

fn plain<'a>(raw: &'a str, tag: &'a str) -> &'a str {
    section(raw, tag, false).unwrap_or_default()
}

fn attr<'a>(head: &'a str, key: &str) -> Option<&'a str> {
    let marker = format!("{key}=\"");
    for (_, tail) in head
        .match_indices(&marker)
        .map(|(i, _)| (i, &head[i + marker.len()..]))
    {
        let (text, _) = tail.split_once('"')?;
        if !text.is_empty() {
            return Some(text);
        }
    }
    None
}

fn decode(s: &str) -> String {
    s.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
}

fn finite(s: &str) -> Option<f64> {
    trim(s).parse::<f64>().ok().filter(|v| v.is_finite())
}

fn clock(s: &str) -> Option<Value> {
    crate::whews_ingress::generic_clock::station_instant(trim(s), 0)
}

fn signed<'a>(s: &'a str, min: usize, max: usize) -> Option<(&'a str, &'a str)> {
    if !s.starts_with(['+', '-']) {
        return None;
    }
    let n = s.as_bytes()[1..]
        .iter()
        .take(max)
        .take_while(|b| b.is_ascii_digit())
        .count();
    if n < min {
        return None;
    }
    let mut end = n + 1;
    if let Some(frac) = s[end..].strip_prefix('.') {
        let digits = frac.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0 {
            end += digits + 1;
        }
    }
    Some(s.split_at(end))
}

fn polygon(mut raw: &str) -> Vec<Value> {
    let mut result = Vec::new();
    while let Some(i) = raw.find(['+', '-']) {
        raw = &raw[i..];
        let point = signed(raw, 1, 2).and_then(|(lat, tail)| {
            let (lng, rest) = signed(tail, 2, 3)?;
            Some((finite(lat)?, finite(lng)?, rest))
        });
        if let Some((lat, lng, rest)) = point {
            result.push(json!({"latitude":lat,"longitude":lng}));
            raw = rest;
        } else {
            raw = &raw[1..];
        }
    }
    result
}

fn item(raw: &str) -> Option<Value> {
    let kind = plain(raw, "Kind");
    let prop = plain(kind, "Property");
    let phenomenon = decode(plain(kind, "Name"));
    if trim(&phenomenon).is_empty() {
        return None;
    }
    let mut names = Vec::new();
    let mut codes = Vec::new();
    let mut seen = HashSet::new();
    for (_, area) in nodes(raw, "Area", false) {
        let name = decode(plain(area, "Name"));
        let name = trim(&name);
        let code = trim(plain(area, "Code"));
        if !name.is_empty() && seen.insert(format!("{name}|{code}")) {
            names.push(name.to_owned());
            codes.push(code.to_owned());
        }
    }
    let polygons = nodes(prop, "Polygon", true)
        .map(|(_, raw)| polygon(&decode(raw)))
        .filter(|p| p.len() >= 3)
        .collect::<Vec<_>>();
    let plume = decode(section(prop, "PlumeDirection", true).unwrap_or_default());
    Some(json!({
        "phenomenon":trim(&phenomenon),"phenomenonCode":trim(plain(kind,"Code")),
        "areaNames":names,"areaCodes":codes,"plumeDirection":trim(&plume),
        "distanceKm":finite(plain(prop,"Distance")),"sizeCm":finite(plain(prop,"Size")),
        "polygons":polygons
    }))
}

fn detail(raw: &str, expected: Option<&str>) -> Option<Value> {
    let head = section(raw, "Head", false)?;
    let body = section(raw, "Body", false)?;
    let event = trim(plain(head, "EventID"));
    if event.is_empty() || expected.is_some_and(|want| trim(want) != event) {
        return None;
    }
    let windows = nodes(body, "AshInfo", false)
        .filter_map(|(attrs, block)| {
            let items = nodes(block, "Item", false)
                .filter_map(|(_, xml)| item(xml))
                .collect::<Vec<_>>();
            if items.is_empty() {
                return None;
            }
            Some(json!({
              "label":decode(trim(attr(attrs,"type").unwrap_or_default())),
              "start":clock(plain(block,"StartTime")),
              "end":clock(plain(block,"EndTime")),"items":items
            }))
        })
        .collect::<Vec<_>>();
    Some(json!({"eventId":event,"windows":windows}))
}

fn feed(raw: &str, code: &str) -> Value {
    let rows = nodes(raw, "entry", false)
        .filter(|(attrs, _)| attrs.is_empty())
        .filter_map(|(_, block)| {
            let id = trim(plain(block, "id"));
            if id.is_empty() || !id.contains(code) {
                return None;
            }
            let mut rest = block;
            let href = loop {
                let start = rest.find("<link")?;
                let tail = &rest[start + "<link".len()..];
                let (head, following) = tail.split_once('>')?;
                rest = following;
                if let Some(href) = attr(head, "href") {
                    break trim(href);
                }
            };
            if href.is_empty() {
                return None;
            }
            Some(json!({"id":id,"link":href,"updated":clock(plain(block,"updated"))}))
        })
        .collect::<Vec<_>>();
    json!(rows)
}

#[no_mangle]
pub extern "C" fn rq_jma_ashfall_gate_v1(phase: u8, fact: i64) -> i64 {
    match phase {
        0 => i64::from(fact == 7), // ashfall, nonempty volcano code, source clock
        1 => i64::from(fact == 200),
        2 => 18,
        3 => 15_000,
        4 => 9, // source report clock is JST
        _ => -1,
    }
}

#[no_mangle]
pub extern "C" fn rq_jma_ashfall_gap_v1(known: u8, candidate_us: i64, expected_us: i64) -> i64 {
    if known == 0 {
        return 1 << 30;
    }
    (candidate_us.wrapping_sub(expected_us) / 1_000_000).abs()
}

/// # Safety
/// Readable input and optional writable output must have the stated lengths and not overlap.
#[no_mangle]
pub unsafe extern "C" fn rq_jma_ashfall_wire_v1(
    phase: u8,
    input: *const u8,
    input_len: usize,
    output: *mut u8,
    output_cap: usize,
) -> isize {
    if input.is_null() || input_len > isize::MAX as usize {
        return -1;
    }
    let input = unsafe { std::slice::from_raw_parts(input, input_len) };
    let Ok(data) = serde_json::from_slice::<Value>(input) else {
        return -1;
    };
    let Some(xml) = data["xml"].as_str() else {
        return -1;
    };
    let result = match phase {
        0 => detail(xml, data["expectedEvent"].as_str()).unwrap_or(Value::Null),
        1 => feed(xml, data["kindCode"].as_str().unwrap_or_default()),
        _ => return -1,
    };
    let Ok(encoded) = serde_json::to_vec(&result) else {
        return -1;
    };
    let Ok(len) = isize::try_from(encoded.len()) else {
        return -1;
    };
    if !output.is_null() && output_cap >= encoded.len() {
        unsafe {
            std::ptr::copy_nonoverlapping(encoded.as_ptr(), output, encoded.len());
        }
    }
    len
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn official_vfvo55_detail_has_ashfall_items_and_polygons() {
        let xml =
            include_str!("../../../test/fixtures/jma_ashfall/20260923145625_0_VFVO55_010000.xml");
        let parsed = detail(xml, Some("506")).unwrap();
        let windows = parsed["windows"].as_array().unwrap();
        assert!(!windows.is_empty());
        assert!(windows.iter().any(|win| win["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|item| !item["polygons"].as_array().unwrap().is_empty())));
        assert!(detail(xml, Some("999")).is_none());
    }

    #[test]
    fn no_clock_gap_and_short_feed_policy_preserve_units() {
        assert_eq!(rq_jma_ashfall_gap_v1(0, 0, 0), 1 << 30);
        assert_eq!(rq_jma_ashfall_gap_v1(1, 0, 1_999_999), 1);
        assert_eq!(rq_jma_ashfall_gate_v1(2, 0), 18);
        assert_eq!(rq_jma_ashfall_gate_v1(3, 0), 15_000);
        assert_eq!(rq_jma_ashfall_gate_v1(4, 0), 9);
    }
}
