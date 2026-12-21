use std::collections::HashMap;

use crate::unified_event_policy::{absolute, iso_utc, wall};
use serde_json::{json, value::RawValue, Value};

pub(super) enum Frame {
    Ignored,
    Invalid,
    Pong(Value),
    Report(Value),
}

pub(super) fn first<'a>(row: &'a Value, keys: &[&str]) -> &'a Value {
    keys.iter()
        .find_map(|key| row.get(key).filter(|v| !v.is_null()))
        .unwrap_or(&Value::Null)
}

pub(super) fn dart_text(value: &Value) -> String {
    match value {
        Value::String(v) => v.clone(),
        Value::Array(rows) => format!(
            "[{}]",
            rows.iter().map(dart_text).collect::<Vec<_>>().join(", ")
        ),
        _ => value.to_string(),
    }
}

fn text(row: &Value, keys: &[&str]) -> String {
    let value = first(row, keys);
    if value.is_null() {
        String::new()
    } else {
        dart_text(value).trim().to_owned()
    }
}

pub(super) fn number(row: &Value, keys: &[&str]) -> Option<f64> {
    let value = first(row, keys);
    value.as_f64().or_else(|| {
        let t = value.as_str()?.trim();
        match t {
            "Infinity" | "+Infinity" => Some(f64::INFINITY),
            "-Infinity" => Some(f64::NEG_INFINITY),
            "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
            _ => t.parse::<f64>().ok().filter(|n| n.is_finite()),
        }
    })
}

pub(super) fn wire(value: Option<f64>) -> Value {
    match value {
        Some(n) if !n.is_finite() => json!({"$rqF64": format!("{:016x}", n.to_bits())}),
        _ => json!(value),
    }
}

pub(super) fn shindo(raw: &str) -> (String, f64) {
    let clean = raw
        .replace(['強', '强', '＋'], "+")
        .replace(['弱', '−'], "-")
        .replace('級', "");
    let known_fraction = matches!(clean.as_str(), "5-" | "5+" | "6-" | "6+");
    let intensity = match raw {
        "1" => 1.0,
        "2" => 2.0,
        "3" => 3.0,
        "4" => 4.0,
        "5" => 5.0,
        "6" => 6.0,
        "7" => 7.0,
        _ => match clean.as_str() {
            "5-" => 5.0,
            "5+" => 5.5,
            "6-" => 6.0,
            "6+" => 6.5,
            _ => 0.0,
        },
    };
    let title = match raw.to_lowercase().as_str() {
        "" | "-" | "不明" | "不詳" | "調査中" | "调查中" | "震度調査中" | "震度调查中"
        | "unknown" => "-".into(),
        _ if known_fraction => clean,
        _ => raw.into(),
    };
    (title, intensity)
}

pub(super) fn palette(was_empty: bool, n: f64) -> &'static str {
    if was_empty {
        return "gray";
    }
    match (n * 2.0) as i64 {
        14 => "purple",
        13 => "dark-red",
        12 => "red",
        11 => "dark-orange",
        10 => "orange",
        8 => "yellow",
        6 => "green",
        4 => "blue",
        2 => "gray",
        _ => "dark-gray",
    }
}

/// Preserve ordered members inside the old warnArea JSON string. Quotes are
/// decoded/re-encoded (as Dart jsonEncode does), whitespace outside is dropped.
fn compact_ordered(raw: &str) -> Option<String> {
    let mut out = String::new();
    let mut at = 0;
    let bytes = raw.as_bytes();
    while let Some(&b) = bytes.get(at) {
        if b == b'"' {
            let start = at;
            at += 1;
            while *bytes.get(at)? != b'"' {
                at += if bytes[at] == b'\\' { 2 } else { 1 };
            }
            at += 1;
            out.push_str(
                &serde_json::to_string(&serde_json::from_str::<String>(&raw[start..at]).ok()?)
                    .ok()?,
            );
        } else {
            let c = raw[at..].chars().next()?;
            if !b.is_ascii_whitespace() {
                out.push(c);
            }
            at += c.len_utf8();
        }
    }
    Some(out)
}

pub(super) fn source_wall(raw: &str, zone: i64) -> Option<String> {
    let normalized = raw.trim().replace('/', "-");
    if normalized.is_empty() {
        return None;
    }
    let zone_start = normalized.len().checked_sub(6).filter(|&i| {
        matches!(normalized.as_bytes().get(i), Some(b'+' | b'-'))
            && normalized.as_bytes().get(i + 3) == Some(&b':')
            && normalized
                .get(i + 1..i + 3)
                .is_some_and(|x| x.bytes().all(|b| b.is_ascii_digit()))
            && normalized
                .get(i + 4..)
                .is_some_and(|x| x.bytes().all(|b| b.is_ascii_digit()))
    });
    let z = normalized.ends_with(['z', 'Z']);
    if z || zone_start.is_some() {
        let t = if z {
            normalized[..normalized.len() - 1].to_string() + "Z"
        } else {
            normalized
        };
        let p = t.as_bytes();
        if p.get(4) != Some(&b'-')
            || p.get(7) != Some(&b'-')
            || !matches!(p.get(10), Some(b'T' | b' '))
            || p.get(13) != Some(&b':')
            || p.get(16) != Some(&b':')
        {
            return None;
        }
        return Some(
            iso_utc(absolute(&t, 0)? + zone * 3_600_000_000)
                .trim_end_matches('Z')
                .into(),
        );
    }
    if normalized
        .as_bytes()
        .iter()
        .any(|b| matches!(b, b'z' | b'Z'))
    {
        return None;
    }
    let mut at = 0;
    fn n(s: &str, at: &mut usize, max: usize) -> Option<i64> {
        let start = *at;
        *at += s
            .as_bytes()
            .iter()
            .skip(start)
            .take(max)
            .take_while(|b| b.is_ascii_digit())
            .count();
        s.get(start..*at)?.parse().ok()
    }
    let y = n(&normalized, &mut at, 4)?;
    if at != 4 || normalized.as_bytes().get(at) != Some(&b'-') {
        return None;
    }
    at += 1;
    let m = n(&normalized, &mut at, 2)?;
    if normalized.as_bytes().get(at) != Some(&b'-') {
        return None;
    }
    at += 1;
    let d = n(&normalized, &mut at, 2)?;
    let (mut h, mut mi, mut se, mut ms) = (0, 0, 0, 0);
    if matches!(normalized.as_bytes().get(at), Some(b'T' | b' ')) {
        at += 1;
        if let Some(hour) = n(&normalized, &mut at, 2) {
            if normalized.as_bytes().get(at) == Some(&b':') {
                at += 1;
                if let Some(minute) = n(&normalized, &mut at, 2) {
                    h = hour;
                    mi = minute;
                }
                if normalized.as_bytes().get(at) == Some(&b':') {
                    at += 1;
                    se = n(&normalized, &mut at, 2).unwrap_or(0);
                    if normalized.as_bytes().get(at) == Some(&b'.') {
                        at += 1;
                        let from = at;
                        if let Some(frac) = n(&normalized, &mut at, 3) {
                            ms = frac * 10_i64.pow((3 - (at - from)) as u32);
                        }
                    }
                }
            }
        }
    }
    let ym = y * 12 + m - 1;
    let first = wall(&format!(
        "{:04}-{:02}-01T00:00:00.000",
        ym.div_euclid(12),
        ym.rem_euclid(12) + 1
    ))?;
    let us = first + ((d - 1) * 86400 + h * 3600 + mi * 60 + se) * 1_000_000 + ms * 1000;
    Some(iso_utc(us).trim_end_matches('Z').into())
}

pub(super) fn project(input: &str, token: i64, mixed_socket: bool) -> Frame {
    let Ok(raw) = serde_json::from_str::<Value>(input) else {
        return Frame::Invalid;
    };
    if !raw.is_object() {
        return Frame::Ignored;
    }
    let kind = raw
        .get("type")
        .filter(|v| !v.is_null())
        .map(dart_text)
        .unwrap_or_default();
    match kind.as_str() {
        "heartbeat" => {
            return Frame::Pong(json!({
                "type":"pong", "timestamp": raw.get("timestamp").filter(|v| !v.is_null()).map(dart_text)
            }))
        }
        "cenc_eew" | "ceaEew" if mixed_socket => return super::wolfx_cenc::project(raw, token),
        "jma_eew" | "jmaEew" if mixed_socket => return super::wolfx_jma::project(raw, token),
        "" | "cwa_eew" | "cwaEew" => (),
        _ => return Frame::Ignored,
    }
    let get_time = |keys: &[&str]| {
        let v = first(&raw, keys);
        if v.is_null() {
            Ok(None)
        } else {
            v.as_str().map(|s| source_wall(s, 8)).ok_or(())
        }
    };
    let Ok(origin) = get_time(&["OriginTime", "originTime", "shockTime"]) else {
        return Frame::Invalid;
    };
    let Ok(report) = get_time(&["ReportTime", "reportTime", "createTime", "shockTime"]) else {
        return Frame::Invalid;
    };
    let depth = number(&raw, &["Depth", "depth"]).unwrap_or(-1.0);
    if !depth.is_finite() && !(depth < 0.0) {
        return Frame::Invalid;
    }
    let depth_text = if depth < 0.0 {
        String::new()
    } else {
        format!("深度: {}km", depth as i64)
    };
    let intensity = text(&raw, &["MaxIntensity", "jmaShindo", "maxIntensity"]);
    let canceled = intensity == "Cancel" || raw["isCancel"] == true || raw["cancel"] == true;
    let (display, n) = shindo(&intensity);
    let warn_area = if canceled {
        String::new()
    } else if let Some(s) = raw["warnArea"].as_str() {
        s.into()
    } else if raw["warnArea"].is_array() {
        serde_json::from_str::<HashMap<String, Box<RawValue>>>(input)
            .ok()
            .and_then(|rows| compact_ordered(rows.get("warnArea")?.get()))
            .unwrap_or_default()
    } else {
        String::new()
    };

    Frame::Report(json!({
        "$token": token, "source": "cwaEew", "origin": 0,
        "eventId": text(&raw, &["EventID", "ID", "eventId", "id"]),
        "isEew": true, "timeZone": 8, "apiTypeLabel": "Wolfx",
        "titleText": if canceled { "中央氣象署 地震預警（キャンセル）" } else { "中央氣象署 地震預警" },
        "reportNumText": format!("第{}報", dart_text(&raw["ReportNum"])),
        "useShindo": true, "maxIntensity": if canceled { "なし".into() } else { display },
        "className": if canceled { "dark-gray" } else { palette(intensity.is_empty(), n) },
        "hypocenter": if canceled { "取り消されました".into() } else {
            text(&raw, &["HypoCenter", "Hypocenter", "placeName", "location"])
        },
        "originTime": origin, "reportTime": report,
        "magnitude": wire(Some(number(&raw, &["Magunitude", "magnitude"]).unwrap_or(-1.0))),
        "depth": wire(Some(depth)), "depthText": depth_text,
        "lat": wire(number(&raw, &["Latitude", "latitude"])),
        "lng": wire(number(&raw, &["Longitude", "longitude"])),
        "isWarn": n >= 5.0, "isFinal": raw["isFinal"] == true || raw["final"] == true,
        "isCanceled": canceled, "isAssumption": false, "warnArea": warn_area,
        "hasReportSequence": true, "sourcePayload": raw, "$payloadAbsent": false,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn legacy_fields_and_protocol() {
        let Frame::Report(report) = project(
            r#"{"OriginTime":"2026/10/13 7:3:4.123456","ReportTime":"2026-10-12T23:03:04.123456Z","ID":7,"ReportNum":3,"Depth":"0","MaxIntensity":"5＋","warnArea":[{"z":0,"a":"\u53f0"}]}"#,
            3,
            false,
        ) else {
            panic!("expected report");
        };
        assert_eq!(report["originTime"], "2026-10-13T07:03:04.123");
        assert_eq!(report["reportTime"], "2026-10-13T07:03:04.123456");
        assert_eq!(report["warnArea"], r#"[{"z":0,"a":"台"}]"#);
        assert_eq!(report["className"], "dark-orange");
        assert_eq!(report["depthText"], "深度: 0km");
        assert_eq!(report["isWarn"], true);
        assert!(
            matches!(project(r#"{"type":"heartbeat","timestamp":123}"#, 1, false), Frame::Pong(v) if v["timestamp"]=="123")
        );
        assert!(matches!(
            project(r#"{"type":"pong"}"#, 1, false),
            Frame::Ignored
        ));
        assert!(matches!(
            project(r#"{"type":"jma_eew"}"#, 1, false),
            Frame::Ignored
        ));
        assert!(matches!(
            project(r#"{"OriginTime":123}"#, 1, false),
            Frame::Invalid
        ));
        assert!(matches!(project("{", 1, false), Frame::Invalid));
    }
}
