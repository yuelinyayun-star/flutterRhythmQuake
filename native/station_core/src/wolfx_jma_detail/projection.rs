//! Native Wolfx detail DTOs. The platform decodes local/UTC DateTimes before
//! returning epoch microseconds for ordering, including historical DST offsets.
use crate::unified_event_policy::{absolute, fixed, iso_utc, wall};
use serde_json::{json, Value};

fn first<'a>(row: &'a Value, keys: &[&str]) -> &'a Value {
    keys.iter()
        .find_map(|key| row.get(key).filter(|v| !v.is_null()))
        .unwrap_or(&Value::Null)
}

fn dart_text(value: &Value) -> String {
    match value {
        Value::String(v) => v.clone(),
        Value::Array(rows) => format!(
            "[{}]",
            rows.iter().map(dart_text).collect::<Vec<_>>().join(", ")
        ),
        _ => value.to_string(),
    }
}

fn number(value: &Value) -> Option<f64> {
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

// Dart's period decoder accepts non-finite numeric strings. JSON numbers
// cannot carry those values, so preserve the spelling for double.tryParse.
fn period_number(value: &Value) -> Option<Value> {
    let n = number(value)?;
    Some(if n.is_finite() {
        json!(n)
    } else {
        value.clone()
    })
}

fn source_wall(value: &Value) -> Option<String> {
    const JST: i64 = 9 * 3_600_000_000;
    if let Some(n) = value.as_f64() {
        let ms = if n.abs() >= 100_000_000_000.0 {
            n
        } else {
            n * 1000.0
        };
        let us = (ms as i64).checked_mul(1000)?.checked_add(JST)?;
        return Some(iso_utc(us).trim_end_matches('Z').into());
    }
    let raw = value.as_str()?;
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
        return Some(iso_utc(absolute(&t, 0)? + JST).trim_end_matches('Z').into());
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

fn trimmed(val: &Value) -> String {
    if val.is_null() {
        String::new()
    } else {
        dart_text(val).trim().to_owned()
    }
}

const LEVELS: [&str; 10] = ["0", "1", "2", "3", "4", "5-", "5+", "6-", "6+", "7"];
const COLORS: [&str; 10] = [
    "dark-gray",
    "gray",
    "blue",
    "green",
    "yellow",
    "orange",
    "dark-orange",
    "red",
    "dark-red",
    "purple",
];

fn known(value: &Value) -> Option<(&'static str, usize)> {
    let text = trimmed(value);
    let clean = text
        .replace(['強', '强', '＋'], "+")
        .replace(['弱', '−'], "-")
        .replace('級', "");
    let name = match clean.as_str() {
        "5-" | "5+" | "6-" | "6+" => clean.as_str(),
        _ => text.as_str(),
    };
    let rank = LEVELS.iter().position(|&level| level == name)?;
    Some((LEVELS[rank], rank))
}

pub(super) fn project(row: &Value, snapshot: bool) -> Result<Option<Value>, ()> {
    let report = &row["report"];
    let obs = &report["observation"];
    let lpgm = report["product"] == "VXSE62";
    // Match the adapter's checked casts. A malformed container fails the poll.
    for map in [obs, &row["hypocenter"]] {
        if !map.is_null() && !map.is_object() {
            return Err(());
        }
    }
    if !obs["areas"].is_null() && !obs["areas"].is_array() {
        return Err(());
    }
    if lpgm {
        project_lpgm(row, snapshot)
    } else {
        Ok(Some(ordinary(row, snapshot)))
    }
}

fn ordinary(row: &Value, snapshot: bool) -> Value {
    let report = &row["report"];
    let hypo = &row["hypocenter"];
    let observation = &report["observation"];
    let product = report["product"].as_str().unwrap_or_default();
    let status = report["status"].as_str().unwrap_or_default();
    let canceled = status == "cancelled";
    let mut areas: Vec<(String, (&'static str, usize))> = vec![];
    let mut maximum = None;
    for area in observation["areas"].as_array().into_iter().flatten() {
        let Some(intensity) = known(&area["int"]) else {
            continue;
        };
        if maximum.as_ref().is_none_or(|(_, rank)| intensity.1 > *rank) {
            maximum = Some(intensity);
        }
        let name = trimmed(&area["name"]);
        if name.is_empty() {
            continue;
        }
        if let Some((_, prior)) = areas.iter_mut().find(|(n, _)| *n == name) {
            if intensity.1 > prior.1 {
                *prior = intensity;
            }
        } else {
            areas.push((name, intensity));
        }
    }
    let intensity = known(&observation["maxIntensity"]).or(maximum);

    let json_string = |s: &str| serde_json::to_string(s).unwrap();
    let warn_area = if canceled || areas.is_empty() {
        String::new()
    } else {
        format!(
            "[{}]",
            areas
                .iter()
                .map(|(name, (rank, index))| format!(
                    "{{\"name\":{},\"intensity\":{},\"className\":{}}}",
                    json_string(name),
                    json_string(rank),
                    json_string(COLORS[*index]),
                ))
                .collect::<Vec<_>>()
                .join(",")
        )
    };
    let finite = |obj: &Value, k: &str| number(&obj[k]).filter(|n| n.is_finite());
    let lat = finite(hypo, "latitude");
    let lng = finite(hypo, "longitude");
    let located = matches!((lat,lng), (Some(a),Some(b)) if (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b) && (a != 0.0 || b != 0.0));
    let depth = finite(hypo, "depth")
        .filter(|n| *n >= 0.0)
        .unwrap_or_else(|| {
            if matches!(
                trimmed(&hypo["depth"]).to_lowercase().as_str(),
                "ごく浅い" | "very shallow"
            ) {
                0.0
            } else {
                -1.0
            }
        });
    let depth_text = if depth < 0.0 {
        String::new()
    } else if depth == 0.0 {
        "深さ: ごく浅い".into()
    } else {
        format!("深さ: {}km", depth as i64)
    };
    let mut payload = json!({"eventId":row["eventId"],"report":report});
    if !hypo.is_null() {
        payload["hypocenter"] = hypo.clone();
    }
    let origin = if product == "VXSE51" {
        first(report, &["originTime", "targetTime"])
    } else {
        &report["originTime"]
    };
    json!({
        "source":"jmaEqlist", "origin":0, "eventId":row["eventId"],"isEew":false,
        "timeZone":9,"titleText":match product {
            "VXSE51"=>"震度速報", "VXSE52"=>"震源に関する情報", _=>"震度・震源に関する情報"
        },
        "reportNumText":match status { "corrected"=>"訂正", "cancelled"=>"取消", _=>"" },
        "useShindo":true,"maxIntensity":intensity.map_or("-", |v| v.0),
        "className":if canceled {"dark-gray"} else {intensity.map_or("gray", |v| COLORS[v.1])},
        "hypocenter":trimmed(&hypo["name"]),
        "originTime":source_wall(origin),
        "reportTime":source_wall(first(report,&["issuedAt","time"])),
        "magnitude":finite(report,"magnitude").filter(|m|*m>0.0).unwrap_or(-1.0),
        "depth":depth,"depthText":depth_text,"lat":if located {lat}else{None},
        "lng":if located {lng}else{None},"isCanceled":canceled,"warnArea":warn_area,
        "apiTypeLabel":"Wolfx","isSnapshot":snapshot,"useSourceTimeForExpiry":true,
        "sourcePayload":payload,
    })
}

fn integer(value: &Value) -> Option<i64> {
    value
        .as_i64()
        .or_else(|| value.as_str().and_then(|s| s.trim().parse().ok()))
        .or_else(|| value.as_f64().filter(|n| n.is_finite()).map(|n| n as i64))
}
fn shindo(value: &Value) -> &'static str {
    known(value).map(|x| x.0).unwrap_or_default()
}
fn project_lpgm(row: &Value, snapshot: bool) -> Result<Option<Value>, ()> {
    let report = &row["report"];
    let obs = &report["observation"];
    let canceled = report["status"] == "cancelled";
    let level = integer(&obs["maxLongPeriod"]).unwrap_or(0);
    if !canceled && !(1..=4).contains(&level) {
        return Ok(None);
    }
    let comments = &report["comments"];
    if !comments.is_null() && !comments.is_object() {
        return Err(());
    }
    let level = if canceled { 0 } else { level };
    let mut regions = Vec::new();
    let mut stations = Vec::new();
    for (index, area) in obs["areas"].as_array().into_iter().flatten().enumerate() {
        let name = trimmed(&area["name"]);
        let rank = integer(&area["lg"]).unwrap_or(0);
        if !name.is_empty() && (1..=4).contains(&rank) {
            regions.push(json!({"name":name,"code":trimmed(&area["code"]),
                "maxLgInt":rank,"maxInt":shindo(&area["int"])}));
        }
        for station in area["stations"].as_array().into_iter().flatten() {
            let station_rank = integer(&station["lg"]).unwrap_or(0);
            let station_name = trimmed(&station["name"]);
            if station_name.is_empty() || !(1..=4).contains(&station_rank) {
                continue;
            }
            let mut classes = Vec::new();
            let mut amplitudes = Vec::new();
            for period in station["periods"].as_array().into_iter().flatten() {
                let Some(band) = number(&period["period"])
                    .filter(|b| (1.0..=7.0).contains(b) && b.fract() == 0.0)
                else {
                    continue;
                };
                if let Some(rank) = period_number(&period["class"]) {
                    classes.push(json!({"band":band as i64,"value":rank}));
                }
                if let Some(sva) = period_number(&period["sva"]) {
                    amplitudes.push(json!({"band":band as i64,"value":sva}));
                }
            }
            stations.push(json!({
                "name":station_name,"code":trimmed(&station["code"]),
                "intensity":shindo(&station["int"]),"lgInt":station_rank,
                "sva":period_number(&station["sva"]), "lgIntPerPeriod":classes,
                "svaPerPeriod":amplitudes,
                "prefecture":row["prefectures"][index].as_str().unwrap_or_default(),"area":name
            }));
        }
    }
    let mut event = ordinary(row, snapshot);
    let origin = &report["originTime"];
    let issued = &report["issuedAt"];
    let sent = first(report, &["time", "issuedAt"]);
    let serial = integer(&report["serial"]).unwrap_or(1);
    let info = event["reportNumText"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    let headline = trimmed(&report["text"]);
    let intensity = shindo(&obs["maxIntensity"]);
    let category = trimmed(&obs["longPeriodCategory"]);
    let detail = report["comments"]["urls"]
        .get(0)
        .map(dart_text)
        .unwrap_or_default();
    let depth = event["depth"].as_f64().filter(|n| *n >= 0.0);
    let mag = event["magnitude"].as_f64().filter(|n| *n > 0.0);
    event["source"] = json!("jmaLpgm");
    event["titleText"] = json!("長周期地震動に関する観測情報");
    event["reportNumText"] = json!(if serial > 0 {
        format!("第{serial}报")
    } else {
        String::new()
    });
    event["isJmaLpgm"] = json!(true);
    event["useShindo"] = json!(false);
    event["maxIntensity"] = json!(level.to_string());
    event["className"] = json!(match level {
        1 => "yellow",
        2 => "orange",
        3 => "red",
        4 => "purple",
        _ => "gray",
    });
    event["originTime"] = json!(origin);
    event["reportTime"] = json!(sent);
    event["depthText"] = json!(depth
        .map(|d| format!("深度 {}km", fixed(d, 0)))
        .unwrap_or_default());
    event["warnArea"] = json!("");
    event["jmaLpgmBulletin"] = json!({
        "eventId":row["eventId"],"serial":serial,"infoType":info,"headline":headline,
        "maxInt":intensity,"maxLgInt":level,"lgCategory":category,
        "originTime":origin,"reportTime":sent,
        "publishedAt":issued,"hypocenter":event["hypocenter"],
        "latitude":event["lat"],"longitude":event["lng"],"depthKm":depth,"magnitude":mag,
        "detailUrl":detail,"regions":regions,"stations":stations,
    });
    Ok(Some(event))
}
