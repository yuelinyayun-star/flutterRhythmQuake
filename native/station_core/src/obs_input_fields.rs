//! OBS preset field projections. Values with display semantics stay with the UI.
use serde_json::{json, Value};

#[cfg(test)]
mod tests {
    use super::*;

    fn u(s: &str) -> Value {
        json!(s.encode_utf16().collect::<Vec<_>>())
    }

    #[test]
    fn projection_preserves_legacy_precedence_distinct_types_and_absence() {
        let request = |event| {
            json!({
                "input":{"kind":"unifiedEvent","latitude":"-0.0","phase":"wrong",
                    "unifiedPhase":"updated","occurredAt":[-1,2,3,4,5,6,7,8,true]},
                "event":event
            })
        };
        let result = project(&request(json!({
            "source":u("　whews_ingv "), "isEew":false, "rawSource":"usgsCmt",
            "ashfall":false, "rawTsunami":true, "title":u("自动"),
            "reviewType":u("REVİEWED"),"rawReportNumber":8,
            "reportText":u("first 49"),"magnitude":"NaN","depth":"-0.0",
        })))
        .unwrap();
        let fields = &result["fields"];
        assert_eq!(fields["agency"], "ingv");
        assert_eq!(fields["reviewType"], "reviewed");
        assert_eq!(fields["eventType"], "volcano");
        assert_eq!(fields["reportNumber"]["double"], "8");
        assert_eq!(fields["latitude"]["double"], "-0.0");
        assert_eq!(fields["depth"]["double"], "-0.0");
        assert_eq!(fields["occurredAt"], "-0001-02-03T04:05:06.007008Z");
        assert_eq!(fields["phase"], "updated");
        assert!(fields["magnitude"].is_null());
        assert!(fields["source"]["utf16"].is_array());
        let cmt = project(&request(json!({"rawSource":"fssnCmt","isEew":false}))).unwrap();
        assert_eq!(cmt["fields"]["eventType"], "cmt");
        let nil = project(&request(Value::Null)).unwrap();
        assert!(nil["fields"]["eventType"].is_null());
    }
}

fn utf16(value: &Value) -> Vec<u16> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_u64().and_then(|n| u16::try_from(n).ok()))
        .collect()
}

fn text(value: &Value) -> String {
    String::from_utf16_lossy(&utf16(value))
}

fn raw_string(value: &Value) -> Value {
    if value.is_null() {
        Value::Null
    } else {
        json!({"utf16":value})
    }
}

fn number(value: Option<f64>) -> Value {
    let Some(value) = value else {
        return Value::Null;
    };
    let s = if value.is_nan() {
        "NaN".to_owned()
    } else if value == f64::INFINITY {
        "Infinity".to_owned()
    } else if value == f64::NEG_INFINITY {
        "-Infinity".to_owned()
    } else {
        value.to_string()
    };
    json!({"double":s})
}

fn raw_number(value: &Value) -> Value {
    match value.as_str() {
        Some(s) => json!({"double":s}),
        None => Value::Null,
    }
}

fn nonnegative(value: &Value) -> Value {
    match value.as_str().and_then(super::condition_number) {
        Some(n) if n >= 0.0 => raw_number(value),
        _ => Value::Null,
    }
}

fn timestamp(value: &Value) -> Value {
    let Some(p) = value.as_array() else {
        return Value::Null;
    };
    let component = |i: usize| p.get(i).and_then(Value::as_i64).unwrap_or_default();
    let (y, m, d, hh, mm, ss, ms, us) = (
        component(0),
        component(1),
        component(2),
        component(3),
        component(4),
        component(5),
        component(6),
        component(7),
    );
    let year = if (-9999..=9999).contains(&y) {
        if y < 0 {
            format!("-{:04}", y.unsigned_abs())
        } else {
            format!("{y:04}")
        }
    } else if y < 0 {
        format!("-{:06}", y.unsigned_abs())
    } else {
        format!("+{y:06}")
    };
    let micro = if us == 0 {
        String::new()
    } else {
        format!("{us:03}")
    };
    let zone = if p.get(8) == Some(&Value::Bool(true)) {
        "Z"
    } else {
        ""
    };
    json!(format!(
        "{year}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}.{ms:03}{micro}{zone}"
    ))
}

fn agency(source: &str, eew: Option<bool>) -> Option<&str> {
    if eew? {
        Some(match source {
            "jmaEew" => "jma",
            "cwaEew" => "cwa",
            "ceaEew" => "cea",
            "scEew" => "sichuan",
            "fjEew" => "fujian",
            "cqEew" => "chongqing",
            "iclEew" => "icl",
            "kmaEew" => "kma",
            "sa" => "shakeAlert",
            "sasmex" => "sasmex",
            "globalQuakeEew" | "gqEew" => "globalQuake",
            _ => return None,
        })
    } else {
        Some(match source {
            "jmaEqlist" | "p2pJmaEqlist" => "jma",
            "cwaEqlist" => "cwa",
            "cencEqlist" => "cenc",
            "kmaEqlist" => "kma",
            "usgsEqlist" => "usgs",
            "fssnEqlist" => "fssn",
            "whews_geonet" => "geonet",
            "whews_bmkg" | "whews_tmd" | "whews_ingv" | "whews_nrcan" | "whews_mmd"
            | "whews_phivolcs" | "whews_sgc" | "whews_ga" | "whews_cenais" | "whews_gsras"
            | "whews_bgs" | "whews_ipma" | "whews_ssn" | "whews_afad" | "whews_sed"
            | "whews_noa" | "whews_scsn" | "whews_iag" | "whews_igp" | "whews_nepal" => {
                &source[6..]
            }
            "hko" | "emsc" | "bcsf" | "gfz" | "usp" | "geonet" | "ipgp" | "infp" | "isc"
            | "knmi" | "ncedc" | "lmu" | "koeri" | "csn" | "igepn" | "earlyEst" | "ningxia"
            | "guangxi" | "shanxi" | "beijing" | "yunnan" => source,
            _ => return None,
        })
    }
}

fn review(event: &Value) -> Option<&'static str> {
    if event["isEew"].as_bool()? {
        return None;
    }
    let mut words = Vec::new();
    for key in ["reviewType", "infoTypeName", "reportText", "title"] {
        if !event[key].is_null() {
            if !words.is_empty() {
                words.push(b' ' as u16);
            }
            words.extend(utf16(&event[key]));
        }
    }
    let text = String::from_utf16_lossy(&super::obs_dynamic_compare::trim_lower(&words));
    if text.contains("reviewed") || text.contains("正式") {
        Some("reviewed")
    } else if text.contains("automatic") || text.contains("自动") {
        Some("automatic")
    } else {
        None
    }
}

fn event_type(input: &Value, event: &Value) -> Option<&'static str> {
    if input["tsunamiReceipt"] == true {
        return Some("tsunami");
    }
    if event.is_null() {
        return None;
    }
    if event["isEew"] == true {
        return Some("eew");
    }
    if let Some(ashfall) = event["ashfall"].as_bool() {
        return Some(if ashfall { "ashfall" } else { "volcano" });
    }
    if event["rawTsunami"] == true {
        return Some("tsunami");
    }
    if matches!(
        event["rawSource"].as_str(),
        Some("fssnCmt" | "cencCmt" | "usgsCmt" | "jmaCmt" | "fnetCmt" | "hinetAquaCmt")
    ) {
        return Some("cmt");
    }
    Some("earthquake")
}

pub(super) fn evaluate_classification(root: &Value) -> Result<Value, String> {
    let event = &root["event"];
    let source = text(&event["source"]);
    let source = source.trim_matches(super::condition_space);
    let eew = event["isEew"].as_bool();
    let actual = match root["kind"].as_str() {
        Some("eewAgency") if eew == Some(true) => agency(source, eew),
        Some("informationAgency") if eew == Some(false) => agency(source, eew),
        Some("informationReviewType") => review(event),
        Some("eventType") => event_type(root, event),
        _ => None,
    };
    let matches = actual.is_some_and(|actual| {
        let actual =
            super::obs_dynamic_compare::trim_lower(&actual.encode_utf16().collect::<Vec<_>>());
        let expected = super::obs_dynamic_compare::trim_lower(&utf16(&root["expected"]));
        let contains =
            || expected.is_empty() || actual.windows(expected.len()).any(|x| x == expected);
        let operator = String::from_utf16(&utf16(&root["operator"])).unwrap_or_default();
        match Some(operator.as_str()) {
            Some("equals") => actual == expected,
            Some("notEquals") => actual != expected,
            Some("contains") => contains(),
            Some("notContains") => !contains(),
            _ => false,
        }
    });
    Ok(json!({"matches":matches}))
}

pub(super) fn evaluate_station_condition(root: &Value) -> Result<Value, String> {
    let kind = root["kind"]
        .as_str()
        .ok_or("Missing OBS station condition kind")?;
    let input = &root["input"];
    let expected = utf16(&root["expected"]);
    let operator = String::from_utf16(&utf16(&root["operator"])).unwrap_or_default();
    let lower = super::obs_dynamic_compare::trim_lower;
    let normalized = lower(&expected);
    let network = &input["network"];
    let compare_text = |left: &Value| {
        if left.is_null() {
            return false;
        }
        let actual = lower(&utf16(left));
        let contains =
            || normalized.is_empty() || actual.windows(normalized.len()).any(|x| x == normalized);
        match operator.as_str() {
            "equals" => actual == normalized,
            "notEquals" => actual != normalized,
            "contains" => contains(),
            "notContains" => !contains(),
            _ => false,
        }
    };
    let compare_number = |actual: Option<f64>| {
        let Some(left) = actual.filter(|n| n.is_finite()) else {
            return false;
        };
        let Some(right) = String::from_utf16(&expected)
            .ok()
            .as_deref()
            .and_then(super::condition_number)
        else {
            return false;
        };
        match operator.as_str() {
            "equals" => left == right,
            "notEquals" => left != right,
            "greaterThan" => left > right,
            "greaterThanOrEqual" => left >= right,
            "lessThan" => left < right,
            "lessThanOrEqual" => left <= right,
            _ => false,
        }
    };
    let phase = |key: &str| {
        input[key].as_str().map_or(Value::Null, |name| {
            json!(name.encode_utf16().collect::<Vec<_>>())
        })
    };
    let matches = match kind {
        "stationChange" | "networkDetection" => {
            input["kind"] == kind
                && !network.is_null()
                && (root["expected"].is_null()
                    || normalized == [97, 110, 121]
                    || normalized == lower(&utf16(network)))
        }
        "stationId" | "stationName" => compare_text(&input[kind]),
        "stationPhase" | "networkPhase" | "unifiedPhase" => compare_text(&phase(kind)),
        "networkMaxIntensity" => {
            compare_number(station(&Value::Null, &input["networkMaxIntensity"], true))
        }
        "currentStationIntensity" => {
            compare_number(station(network, &input["currentStationLevel"], false))
        }
        "previousStationIntensity" => {
            compare_number(station(network, &input["previousStationLevel"], false))
        }
        "estimatedIntensity" => {
            compare_number(shindo(&input["maxIntensity"], input["useShindo"] == true))
        }
        "reportNumber" => compare_number(report(input)),
        _ => return Err("Unknown OBS station condition kind".into()),
    };
    Ok(json!({"matches":matches}))
}

pub(super) fn evaluate_same_earthquake(root: &Value) -> Result<Value, String> {
    if root.get("variable").is_some() {
        let raw = root["variable"]
            .is_null()
            .then(|| "触发事件".encode_utf16().collect::<Vec<_>>())
            .unwrap_or_else(|| utf16(&root["variable"]));
        return Ok(json!({"variable":super::obs_template_refs::trim(&raw)}));
    }
    let threshold = |key: &str| {
        super::condition_number(&text(&root[key]))
            .filter(|n| n.is_finite() && *n > 0.0)
            .unwrap_or(300.0)
    };
    let coordinates = |event: &Value| {
        let lat = super::condition_number(event["latitude"].as_str()?)?;
        let lng = super::condition_number(event["longitude"].as_str()?)?;
        ((-90.0..=90.0).contains(&lat)
            && (-180.0..=180.0).contains(&lng)
            && (lat != 0.0 || lng != 0.0))
            .then_some((lat, lng))
    };
    let wall_time = |event: &Value| {
        let parts = event["wall"].as_array()?;
        let [year, month, day, hour, min, sec, ms, us]: [i64; 8] = parts
            .iter()
            .map(Value::as_i64)
            .collect::<Option<Vec<_>>>()?
            .try_into()
            .ok()?;
        if !(-280_000..=280_000).contains(&year)
            || !(1..=12).contains(&month)
            || !(1..=31).contains(&day)
            || !(0..=23).contains(&hour)
            || !(0..=59).contains(&min)
            || !(0..=59).contains(&sec)
            || !(0..=999).contains(&ms)
            || !(0..=999).contains(&us)
        {
            return None;
        }
        // Proleptic Gregorian date, rebased to the 1970 epoch. Values are
        // already normalized components read from a VM DateTime value.
        let y = year - i64::from(month <= 2);
        let era = y.div_euclid(400);
        let yoe = y.rem_euclid(400);
        let doy = (153 * (month + if month > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        let days = era * 146097 + doe - 719468;
        let micros = ((((days * 24 + hour) * 60 + min) * 60 + sec) * 1000 + ms) * 1000 + us;
        Some((micros, event["zoneHours"].as_i64()?))
    };
    let (left, right) = (&root["left"], &root["right"]);
    let (Some((lt, lz)), Some((rt, rz)), Some((lat1, lng1)), Some((lat2, lng2))) = (
        wall_time(left),
        wall_time(right),
        coordinates(left),
        coordinates(right),
    ) else {
        return Ok(json!({"matches":false}));
    };
    const HOUR_US: i64 = 3_600_000_000;
    const LIMIT_US: i64 = 8_640_000_000_000_000_000;
    let checked = |wall: i64, zone: i64| {
        let utc = wall.wrapping_sub(zone.wrapping_mul(HOUR_US));
        if !(-LIMIT_US..=LIMIT_US).contains(&wall) {
            Err(wall)
        } else if !(-LIMIT_US..=LIMIT_US).contains(&utc) {
            Err(utc)
        } else {
            Ok(utc)
        }
    };
    let lt = match checked(lt, lz) {
        Ok(t) => t,
        Err(t) => return Ok(json!({"invalidUtcUs":t})),
    };
    let rt = match checked(rt, rz) {
        Ok(t) => t,
        Err(t) => return Ok(json!({"invalidUtcUs":t})),
    };
    let seconds = ((lt.wrapping_sub(rt) / 1000).abs() as f64) / 1000.0;
    if seconds > threshold("maxSeconds") {
        return Ok(json!({"matches":false}));
    }
    let radians = |deg: f64| deg * std::f64::consts::PI / 180.0;
    let dlat = radians(lat2 - lat1) / 2.0;
    let dlng = radians(lng2 - lng1) / 2.0;
    let a = dlat.sin() * dlat.sin()
        + radians(lat1).cos() * radians(lat2).cos() * dlng.sin() * dlng.sin();
    let km = 2.0 * 6371.0088 * a.clamp(0.0, 1.0).sqrt().asin();
    Ok(json!({"matches":km <= threshold("maxDistanceKm")}))
}

fn shindo(raw: &Value, use_shindo: bool) -> Option<f64> {
    let raw = text(raw);
    let raw = raw.trim_matches(super::condition_space);
    if raw.is_empty() || raw == "-" || raw == "--" {
        return None;
    }
    if !use_shindo {
        return super::condition_number(raw);
    }
    let norm = raw
        .replace(['强', '強', '＋'], "+")
        .replace(['弱', '−'], "-")
        .replace("震度", "")
        .replace('級', "");
    Some(match norm.as_str() {
        "0" => 0.0,
        "1" => 1.0,
        "2" => 2.0,
        "3" => 3.0,
        "4" => 4.0,
        "5" | "5-" => 5.0,
        "5+" => 6.0,
        "6" | "6-" => 7.0,
        "6+" => 8.0,
        "7" => 9.0,
        _ => return None,
    })
}

fn report(event: &Value) -> Option<f64> {
    if let Some(raw) = event["rawReportNumber"].as_i64() {
        return Some(raw as f64);
    }
    let raw = text(&event["reportText"]);
    let first = raw.as_bytes().iter().position(u8::is_ascii_digit)?;
    let end = raw.as_bytes()[first..]
        .iter()
        .position(|b| !b.is_ascii_digit())
        .map_or(raw.len(), |n| n + first);
    super::condition_number(&raw[first..end])
}

fn station(network: &Value, level: &Value, force_broad: bool) -> Option<f64> {
    let level = level.as_i64()?;
    if level < 0 {
        return None;
    }
    let network =
        String::from_utf16_lossy(&super::obs_dynamic_compare::trim_lower(&utf16(network)));
    Some(
        if force_broad || matches!(network.as_str(), "kma" | "fdsn" | "seisjs") {
            match level {
                0..=5 => level as f64,
                6 => 7.0,
                _ => 9.0,
            }
        } else {
            level.min(9) as f64
        },
    )
}

pub(super) fn project(root: &Value) -> Result<Value, String> {
    let input = &root["input"];
    let event = &root["event"];
    if !input.is_object() {
        return Err("Missing OBS event input".into());
    }
    let kind = input["kind"].as_str().ok_or("Missing OBS input kind")?;
    let source = text(&event["source"]);
    let phase = match kind {
        "unifiedEvent" => &input["unifiedPhase"],
        "networkDetection" => &input["networkPhase"],
        "stationChange" => &input["stationPhase"],
        _ => return Err("Invalid OBS input kind".into()),
    };
    let coordinate = |key: &str| {
        raw_number(if event[key].is_null() {
            &input[key]
        } else {
            &event[key]
        })
    };
    let result = json!({
        "inputKind":kind, "occurredAt":timestamp(&input["occurredAt"]), "phase":phase,
        "network":raw_string(&input["network"]), "eventId":raw_string(&input["eventId"]),
        "source":raw_string(&event["source"]),
        "agency":agency(source.trim_matches(super::condition_space),event["isEew"].as_bool()),
        "reviewType":review(event), "eventType":event_type(input,event),
        "isEew":event["isEew"], "magnitude":nonnegative(&event["magnitude"]),
        "estimatedIntensity":number(shindo(&event["maxIntensity"],event["useShindo"] == true)),
        "reportNumber":number(report(event)),
        "reportText":raw_string(&event["reportText"]), "title":raw_string(&event["title"]),
        "hypocenter":raw_string(&event["hypocenter"]), "depth":nonnegative(&event["depth"]),
        "latitude":coordinate("latitude"),"longitude":coordinate("longitude"),
        "isFinal":event["isFinal"],"isCanceled":event["isCanceled"],"isWarn":event["isWarn"],
        "apiType":raw_string(&event["apiType"]), "originTime":timestamp(&event["originTime"]),
        "reportTime":timestamp(&event["reportTime"]),
        "stationId":raw_string(&input["stationId"]), "stationName":raw_string(&input["stationName"]),
        "currentStationIntensity":number(station(&input["network"],&input["currentStationLevel"],false)),
        "currentStationRawIntensity":raw_number(&input["currentStationRawIntensity"]),
        "previousStationIntensity":number(station(&input["network"],&input["previousStationLevel"],false)),
        "previousStationRawIntensity":raw_number(&input["previousStationRawIntensity"]),
        "detectedStationCount":input["detectedStationCount"],
        "networkMaxIntensity":number(station(&Value::Null,&input["networkMaxRawIntensity"],true)),
        "networkMaxRawIntensity":input["networkMaxRawIntensity"],
    });
    Ok(json!({"fields":result}))
}
