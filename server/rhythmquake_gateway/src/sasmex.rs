use chrono::{DateTime, Utc};
use serde_json::{json, Map, Value};
use unicode_normalization::UnicodeNormalization;

use crate::archive::sha256_hex;

pub const WEB_STATE_NAMES: &[&str] = &[
    "Jalisco",
    "Colima",
    "Michoacan",
    "Guerrero",
    "Oaxaca",
    "Chiapas",
    "Puebla",
    "Veracruz",
    "Morelos",
    "Ciudad de Mexico",
    "Estado de Mexico",
    "Hidalgo",
    "Tlaxcala",
    "Tabasco",
    "Nayarit",
    "Sonora",
    "Sinaloa",
    "Baja California",
    "Baja California Sur",
    "Chihuahua",
    "Coahuila",
    "Durango",
    "Guanajuato",
    "Aguascalientes",
    "Zacatecas",
    "San Luis Potosi",
    "Tamaulipas",
    "Nuevo Leon",
    "Campeche",
    "Yucatan",
    "Quintana Roo",
];

// ============================================================================
// 1. SASNO Firestore Document & Event Decoder
// ============================================================================

pub fn firestore_value(value: &Value) -> Value {
    let Some(obj) = value.as_object() else {
        return Value::Null;
    };
    if obj.contains_key("nullValue") {
        return Value::Null;
    }
    if let Some(v) = obj.get("stringValue") {
        return v.clone();
    }
    if let Some(v) = obj.get("integerValue") {
        if let Some(s) = v.as_str() {
            if let Ok(i) = s.parse::<i64>() {
                return json!(i);
            }
        } else if let Some(i) = v.as_i64() {
            return json!(i);
        }
    }
    if let Some(v) = obj.get("doubleValue") {
        if let Some(f) = v.as_f64() {
            return json!(f);
        } else if let Some(s) = v.as_str() {
            if let Ok(f) = s.parse::<f64>() {
                return json!(f);
            }
        }
    }
    if let Some(v) = obj.get("booleanValue") {
        return v.clone();
    }
    if let Some(v) = obj.get("timestampValue") {
        return v.clone();
    }
    if let Some(v) = obj.get("referenceValue") {
        return v.clone();
    }
    if let Some(v) = obj.get("bytesValue") {
        return v.clone();
    }
    if let Some(v) = obj.get("geoPointValue") {
        return v.clone();
    }
    if let Some(v) = obj.get("mapValue") {
        let mut out = Map::new();
        if let Some(fields) = v.get("fields").and_then(|f| f.as_object()) {
            for (k, item) in fields {
                if item.is_object() {
                    out.insert(k.clone(), firestore_value(item));
                }
            }
        }
        return Value::Object(out);
    }
    if let Some(v) = obj.get("arrayValue") {
        let mut out = Vec::new();
        if let Some(values) = v.get("values").and_then(|a| a.as_array()) {
            for item in values {
                if item.is_object() {
                    out.push(firestore_value(item));
                }
            }
        }
        return Value::Array(out);
    }
    Value::Null
}

pub fn parse_firestore_document(payload: &Value) -> Result<Value, String> {
    let Some(fields) = payload.get("fields").and_then(|f| f.as_object()) else {
        return Err("SASNO Firestore response has no fields object".to_string());
    };
    let mut out = Map::new();
    for (k, v) in fields {
        if v.is_object() {
            out.insert(k.clone(), firestore_value(v));
        }
    }
    Ok(Value::Object(out))
}

fn severity_words() -> &'static [(&'static str, i32)] {
    &[
        ("leve", 1),
        ("ligero", 1),
        ("ligera", 1),
        ("moderado", 2),
        ("moderada", 2),
        ("medio", 2),
        ("media", 2),
        ("fuerte", 3),
        ("intenso", 3),
        ("intensa", 3),
        ("severo", 3),
        ("severa", 3),
        ("mayor", 3),
        ("extremo", 3),
        ("extrema", 3),
        ("grave", 3),
        ("alto", 3),
        ("alta", 3),
        ("menor", 1),
        ("debil", 1),
        ("baja", 1),
        ("bajo", 1),
        ("considerable", 2),
        ("sensible", 2),
        ("riesgoso", 3),
        ("riesgosa", 3),
        ("riesgo", 3),
        ("critico", 3),
        ("critica", 3),
    ]
}

fn web_grado(value: &str) -> i32 {
    let stripped: String = value
        .trim()
        .to_lowercase()
        .nfd()
        .filter(|c| !unicode_normalization::char::is_combining_mark(*c))
        .collect();
    let normalized = stripped.split_whitespace().collect::<Vec<_>>().join(" ");
    if normalized.is_empty() {
        return 2;
    }
    for &(word, level) in severity_words() {
        if normalized == word {
            return level;
        }
    }
    severity_words()
        .iter()
        .filter(|&&(word, _)| normalized.contains(word))
        .map(|&(_, level)| level)
        .max()
        .unwrap_or(2)
}

fn web_severidad(value: &str) -> i32 {
    let norm = value.trim().to_uppercase();
    let l5 = [
        "EXTREME",
        "EXTREMO",
        "EXTREMA",
        "CATASTROPHIC",
        "CATASTROFICO",
        "CATASTRÓFICO",
    ];
    let l4 = [
        "STRONG", "SEVERE", "VIOLENT", "FUERTE", "SEVERO", "SEVERA", "VIOLENTO", "VIOLENTA",
    ];
    let l3 = ["MODERATE", "MODERADO", "MODERADA", "MODERATED"];
    let l2 = [
        "LIGHT", "WEAK", "MILD", "LEVE", "LEVES", "LIGERO", "LIGERA", "LIGEROS", "LIGERAS",
    ];
    let l1 = [
        "IMPERCEPTIBLE",
        "MINIMAL",
        "NEGLIGIBLE",
        "VERY LIGHT",
        "MUY LEVE",
        "MINIMO",
        "MÍNIMO",
        "MINIMA",
        "MÍNIMA",
    ];
    if l5.contains(&norm.as_str()) {
        5
    } else if l4.contains(&norm.as_str()) {
        4
    } else if l3.contains(&norm.as_str()) {
        3
    } else if l2.contains(&norm.as_str()) {
        2
    } else if l1.contains(&norm.as_str()) {
        1
    } else {
        0
    }
}

fn extract_f64(val: Option<&Value>) -> Option<f64> {
    let v = val?;
    if v.is_boolean() {
        return None;
    }
    if let Some(f) = v.as_f64() {
        if f.is_finite() {
            return Some(f);
        }
    }
    if let Some(s) = v.as_str() {
        if let Ok(f) = s.trim().parse::<f64>() {
            if f.is_finite() {
                return Some(f);
            }
        }
    }
    None
}

fn get_non_null<'a>(obj: &'a Value, keys: &[&str]) -> Option<&'a Value> {
    for &key in keys {
        if let Some(v) = obj.get(key) {
            if !v.is_null() {
                return Some(v);
            }
        }
    }
    None
}

fn get_map_non_null<'a>(obj: &'a Map<String, Value>, keys: &[&str]) -> Option<&'a Value> {
    for &key in keys {
        if let Some(v) = obj.get(key) {
            if !v.is_null() {
                return Some(v);
            }
        }
    }
    None
}

fn event_time_ms(val: Option<&Value>) -> Result<i64, String> {
    let Some(v) = val else {
        return Err("SASNO event has no valid unix timestamp".to_string());
    };
    if v.is_boolean() {
        return Err("SASNO event has no valid unix timestamp".to_string());
    }
    let unix = if let Some(i) = v.as_i64() {
        i
    } else if let Some(f) = v.as_f64() {
        if !f.is_finite() || f <= 0.0 || f > 9_999_999_999_999.0 {
            return Err("SASNO event has no valid unix timestamp".to_string());
        }
        f as i64
    } else if let Some(s) = v.as_str() {
        let trimmed = s.trim();
        if let Ok(i) = trimmed.parse::<i64>() {
            i
        } else if let Ok(f) = trimmed.parse::<f64>() {
            if !f.is_finite() || f <= 0.0 || f > 9_999_999_999_999.0 {
                return Err("SASNO event has no valid unix timestamp".to_string());
            }
            f as i64
        } else {
            return Err("SASNO event has no valid unix timestamp".to_string());
        }
    } else {
        return Err("SASNO event has no valid unix timestamp".to_string());
    };
    if unix <= 0 || unix > 9_999_999_999_999 {
        return Err("SASNO event has a non-positive or out-of-range unix timestamp".to_string());
    }
    Ok(if unix < 1_000_000_000_000 {
        unix * 1000
    } else {
        unix
    })
}

pub fn parse_sasno_event(document: &Value) -> Result<Value, String> {
    let source = get_non_null(document, &["SASNOEVENTDATA", "sasnoeventdata"]).unwrap_or(document);

    if !source.is_object() {
        return Err("SASNO event payload is not an object".to_string());
    }

    let epoch_ms = event_time_ms(source.get("unix"))?;
    let epicenter = get_non_null(source, &["epicenter", "epicentro"]).and_then(|v| v.as_object());

    let latitude = epicenter.and_then(|e| extract_f64(get_map_non_null(e, &["latitude", "lat"])));
    let longitude = epicenter.and_then(|e| extract_f64(get_map_non_null(e, &["longitude", "lng"])));

    let region_raw = source
        .get("region")
        .and_then(|v| v.as_str())
        .map(|s| s.trim())
        .unwrap_or("");
    let region = if region_raw.is_empty() {
        "Desconocido".to_string()
    } else {
        region_raw.to_string()
    };

    let intensity = get_non_null(source, &["intensity", "intensidad"])
        .and_then(|v| v.as_str())
        .map(|s| s.trim())
        .unwrap_or("");

    let raw_severity = source
        .get("severity")
        .and_then(|v| v.as_str())
        .map(|s| s.trim())
        .unwrap_or("");

    let grade = web_grado(intensity);
    let severity = if !raw_severity.is_empty() {
        raw_severity.to_string()
    } else if !intensity.is_empty() {
        match grade {
            1 => "Minor".to_string(),
            2 => "Moderate".to_string(),
            _ => "Severe".to_string(),
        }
    } else {
        String::new()
    };

    let is_warn = severity.eq_ignore_ascii_case("severe");
    let is_known_region = !region.eq_ignore_ascii_case("desconocido");

    let mut event = Map::new();
    event.insert("source".to_string(), json!("sasmex"));
    event.insert("id".to_string(), json!(epoch_ms.to_string()));
    event.insert("eventId".to_string(), json!(epoch_ms.to_string()));
    event.insert("epochMs".to_string(), json!(epoch_ms));
    event.insert("region".to_string(), json!(region));
    event.insert(
        "lat".to_string(),
        if is_known_region {
            latitude.map(|v| json!(v)).unwrap_or(Value::Null)
        } else {
            Value::Null
        },
    );
    event.insert(
        "lng".to_string(),
        if is_known_region {
            longitude.map(|v| json!(v)).unwrap_or(Value::Null)
        } else {
            Value::Null
        },
    );
    event.insert(
        "intensidad".to_string(),
        json!(if intensity.is_empty() {
            "Sin dato"
        } else {
            intensity
        }),
    );
    event.insert("grado".to_string(), json!(grade));
    event.insert("severidad".to_string(), json!(web_severidad(intensity)));
    event.insert("isWarn".to_string(), json!(is_warn));
    event.insert("original".to_string(), source.clone());

    if !severity.is_empty() {
        event.insert("severity".to_string(), json!(severity));
        event.insert(
            "severityOrigin".to_string(),
            json!(if !raw_severity.is_empty() {
                "severity"
            } else {
                "intensity"
            }),
        );
    }

    let raw_type = source
        .get("msgType")
        .and_then(|v| v.as_str())
        .map(|s| s.trim())
        .unwrap_or("");
    event.insert(
        "msgType".to_string(),
        json!(if raw_type.is_empty() {
            "Alert"
        } else {
            raw_type
        }),
    );

    Ok(Value::Object(event))
}

pub fn event_is_current(event: &Value, now: DateTime<Utc>) -> bool {
    let Some(epoch) = extract_f64(event.get("epochMs")) else {
        return false;
    };
    let age = (now.timestamp_millis() as f64 - epoch) / 1000.0;
    let is_warn = event
        .get("isWarn")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let lifetime = if is_warn { 360.0 } else { 180.0 };
    (-15.0..lifetime).contains(&age)
}

// ============================================================================
// 2. Sidesis Socket.IO Frame & Message Decoder
// ============================================================================

pub fn socket_url_with_engine_query(raw_url: &str) -> String {
    if let Ok(mut parsed) = url::Url::parse(raw_url) {
        let mut pairs: Vec<(String, String)> = parsed
            .query_pairs()
            .map(|(k, v)| (k.into_owned(), v.into_owned()))
            .collect();
        let set_param = |pairs: &mut Vec<(String, String)>, key: &str, val: &str| {
            if let Some(pos) = pairs.iter().position(|(k, _)| k == key) {
                pairs[pos].1 = val.to_string();
            } else {
                pairs.push((key.to_string(), val.to_string()));
            }
        };
        set_param(&mut pairs, "EIO", "4");
        set_param(&mut pairs, "transport", "websocket");
        parsed.query_pairs_mut().clear().extend_pairs(pairs);
        parsed.to_string()
    } else {
        raw_url.to_string()
    }
}

pub fn parse_socket_io_frame(frame: &str) -> Option<(String, Value)> {
    if frame.len() < 3 || !frame.starts_with("42") {
        return None;
    }
    let packet: Value = serde_json::from_str(&frame[2..]).ok()?;
    let arr = packet.as_array()?;
    let event_name = arr.first()?.as_str()?.to_string();
    let payload = arr.get(1).cloned().unwrap_or(Value::Null);
    Some((event_name, payload))
}

pub fn parse_circle_coordinates(value: Option<&Value>) -> Option<(Value, Value)> {
    let s = value?.as_str()?.trim();
    if s.is_empty() {
        return None;
    }
    let first_token = s.split_whitespace().next()?;
    let parts: Vec<&str> = first_token.split(',').collect();
    if parts.len() != 2 {
        return None;
    }
    let lat = parts[0].trim().parse::<f64>().ok()?;
    let lng = parts[1].trim().parse::<f64>().ok()?;
    if !lat.is_finite()
        || !lng.is_finite()
        || !(-90.0..=90.0).contains(&lat)
        || !(-180.0..=180.0).contains(&lng)
    {
        return None;
    }
    let to_num_val = |n: f64| -> Value {
        if n.fract() == 0.0 {
            json!(n as i64)
        } else {
            json!(n)
        }
    };
    Some((to_num_val(lat), to_num_val(lng)))
}

fn non_empty_str(val: Option<&Value>) -> Option<String> {
    let v = val?;
    match v {
        Value::Null => None,
        Value::String(s) => {
            if s.trim().is_empty() {
                None
            } else {
                Some(s.clone())
            }
        }
        other => {
            let s = other.to_string();
            if s.trim().is_empty() {
                None
            } else {
                Some(s)
            }
        }
    }
}

fn parse_iso_timestamp_ms(val: Option<&Value>) -> Option<i64> {
    let text = non_empty_str(val)?;
    let normalized = text.trim();
    if let Ok(dt) = DateTime::parse_from_rfc3339(normalized) {
        return Some(dt.timestamp_millis());
    }
    for fmt in [
        "%Y-%m-%dT%H:%M:%S%.f",
        "%Y-%m-%d %H:%M:%S%.f",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%d %H:%M:%S",
    ] {
        if let Ok(naive) = chrono::NaiveDateTime::parse_from_str(normalized, fmt) {
            return Some(naive.and_utc().timestamp_millis());
        }
    }
    None
}

fn state_from_message(data: &Map<String, Value>, info0: Option<&Map<String, Value>>) -> Option<String> {
    let candidates = [
        info0.and_then(|i| non_empty_str(i.get("description"))),
        non_empty_str(data.get("description")),
        non_empty_str(data.get("title")),
    ];
    for text in candidates.into_iter().flatten() {
        let lower = text.to_lowercase();
        for &state in WEB_STATE_NAMES {
            if lower.contains(&state.to_lowercase()) {
                return Some(state.to_string());
            }
        }
    }
    None
}

pub fn parse_sidesis_message(event_name: &str, raw_data: &Value) -> Option<Value> {
    if event_name != "new_message" {
        return None;
    }
    let data = raw_data.as_object()?;
    if data.get("type").and_then(|v| v.as_str()) == Some("heartbeat")
        || data.get("isSimulation").and_then(|v| v.as_bool()) == Some(true)
        || data.get("isReplay").and_then(|v| v.as_bool()) == Some(true)
    {
        return None;
    }

    let info0 = data
        .get("info")
        .and_then(|v| v.as_array())
        .and_then(|a| a.first())
        .and_then(|v| v.as_object());

    let raw_severity = info0
        .and_then(|i| non_empty_str(i.get("severity")))
        .or_else(|| non_empty_str(data.get("severity")));

    let identifier = non_empty_str(data.get("identifier"))
        .or_else(|| non_empty_str(data.get("id")))
        .or_else(|| non_empty_str(data.get("sent")))
        .or_else(|| non_empty_str(data.get("updated")))?;

    let is_warn = raw_severity
        .as_ref()
        .map(|s| s.eq_ignore_ascii_case("severe"))
        .unwrap_or(false);

    let mut event = Map::new();
    event.insert("source".to_string(), json!("sasmex"));
    event.insert("id".to_string(), json!(identifier));
    event.insert("eventId".to_string(), json!(identifier));
    event.insert("isWarn".to_string(), json!(is_warn));

    if let Some(sev) = raw_severity {
        event.insert("severity".to_string(), json!(sev));
    }

    if let Some(epoch_ms) =
        parse_iso_timestamp_ms(data.get("sent")).or_else(|| parse_iso_timestamp_ms(data.get("updated")))
    {
        event.insert("epochMs".to_string(), json!(epoch_ms));
    }

    for (target, val) in [
        ("title", non_empty_str(data.get("title"))),
        ("updated", non_empty_str(data.get("updated"))),
        ("sent", non_empty_str(data.get("sent"))),
        ("msgType", non_empty_str(data.get("msgType"))),
        (
            "event",
            info0
                .and_then(|i| non_empty_str(i.get("event")))
                .or_else(|| non_empty_str(data.get("event"))),
        ),
        (
            "description",
            info0
                .and_then(|i| non_empty_str(i.get("description")))
                .or_else(|| non_empty_str(data.get("description")))
                .or_else(|| non_empty_str(data.get("title"))),
        ),
        ("circle", non_empty_str(data.get("circle"))),
    ] {
        if let Some(text) = val {
            event.insert(target.to_string(), json!(text));
        }
    }

    for key in ["region", "place", "location"] {
        if let Some(text) = non_empty_str(data.get(key)) {
            event.insert("region".to_string(), json!(text));
            break;
        }
    }
    for key in ["intensidad", "intensity"] {
        if let Some(text) = non_empty_str(data.get(key)) {
            event.insert("intensidad".to_string(), json!(text));
            break;
        }
    }
    for key in ["grado", "severidad"] {
        if let Some(num) = extract_f64(data.get(key)) {
            let v = if num.fract() == 0.0 {
                json!(num as i64)
            } else {
                json!(num)
            };
            event.insert(key.to_string(), v);
        }
    }

    if let Some(st) = state_from_message(data, info0) {
        event.insert("region".to_string(), json!(st));
    }

    if let Some((lat, lng)) = parse_circle_coordinates(data.get("circle")) {
        event.insert("lat".to_string(), lat);
        event.insert("lng".to_string(), lng);
    }

    Some(Value::Object(event))
}

// ============================================================================
// 3. SASMEX CAP Feed XML & Alert List Decoder
// ============================================================================

pub fn parse_alert_summary(payload: &Value) -> Value {
    let mut references = Vec::new();
    if let Some(refs) = payload.get("references").and_then(|v| v.as_array()) {
        for r in refs {
            if let Some(obj) = r.as_object() {
                let mut norm = Map::new();
                for (src_k, dst_k) in [
                    ("id", "id"),
                    ("is_event", "isEvent"),
                    ("region", "region"),
                    ("states", "states"),
                    ("time", "time"),
                ] {
                    if let Some(v) = obj.get(src_k) {
                        norm.insert(dst_k.to_string(), v.clone());
                    }
                }
                if !norm.is_empty() {
                    references.push(Value::Object(norm));
                }
            }
        }
    }

    let id = payload
        .get("id")
        .and_then(|v| {
            if v.is_null() {
                None
            } else if let Some(s) = v.as_str() {
                Some(s.to_string())
            } else {
                Some(v.to_string())
            }
        })
        .unwrap_or_default();

    let is_event = payload
        .get("is_event")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let states = payload
        .get("states")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    json!({
        "id": id,
        "isEvent": is_event,
        "references": references,
        "region": payload.get("region").cloned().unwrap_or(Value::Null),
        "states": states,
        "time": payload.get("time").cloned().unwrap_or(Value::Null),
    })
}

pub fn parse_alert_list(payload: &Value) -> Result<Vec<Value>, String> {
    let Some(alerts) = payload.get("alerts").and_then(|v| v.as_array()) else {
        return Err("SASMEX alert list response has no alerts array".to_string());
    };
    let mut out = Vec::new();
    for item in alerts {
        if item.is_object() {
            let summary = parse_alert_summary(item);
            if let Some(id) = summary.get("id").and_then(|v| v.as_str()) {
                if !id.is_empty() {
                    out.push(summary);
                }
            }
        }
    }
    Ok(out)
}

fn parse_cap_circle(value: &str) -> Option<Value> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (lat_part, rest) = trimmed.split_once(',')?;
    let lat = lat_part.trim().parse::<f64>().ok()?;
    let mut tail = rest.trim().split_whitespace();
    let lon_part = tail.next()?;
    let radius_part = tail.next();
    if tail.next().is_some() {
        return None;
    }
    let lon = lon_part.trim().parse::<f64>().ok()?;
    if !lat.is_finite() || !lon.is_finite() {
        return None;
    }
    let mut map = Map::new();
    map.insert("latitude".to_string(), json!(lat));
    map.insert("longitude".to_string(), json!(lon));
    if let Some(r_str) = radius_part {
        let r = r_str.trim().parse::<f64>().ok()?;
        if !r.is_finite() {
            return None;
        }
        map.insert("radiusKm".to_string(), json!(r));
    }
    Some(Value::Object(map))
}

fn first_descendant_by_name<'a, 'input>(
    node: roxmltree::Node<'a, 'input>,
    name: &str,
) -> Option<roxmltree::Node<'a, 'input>> {
    node.descendants()
        .skip(1)
        .find(|n| n.is_element() && n.tag_name().name() == name)
}

fn child_text(node: roxmltree::Node<'_, '_>, name: &str) -> Value {
    first_descendant_by_name(node, name)
        .and_then(|n| n.text())
        .map(|t| t.trim())
        .filter(|t| !t.is_empty())
        .map(|t| Value::String(t.to_string()))
        .unwrap_or(Value::Null)
}

pub fn parse_cap_xml(xml_text: &str) -> Result<Value, String> {
    let doc = roxmltree::Document::parse(xml_text).map_err(|e| e.to_string())?;
    let root = doc.root_element();
    let alert = if root.tag_name().name() == "alert" {
        root
    } else {
        first_descendant_by_name(root, "alert")
            .ok_or_else(|| "CAP XML does not contain an alert element".to_string())?
    };
    let info = first_descendant_by_name(alert, "info")
        .ok_or_else(|| "CAP XML does not contain an info element".to_string())?;

    let mut event_codes = Vec::new();
    for code in info
        .children()
        .filter(|c| c.is_element() && c.tag_name().name() == "eventCode")
    {
        let name = child_text(code, "valueName");
        let val = child_text(code, "value");
        if !name.is_null() || !val.is_null() {
            event_codes.push(json!({ "valueName": name, "value": val }));
        }
    }

    let mut parameters = Vec::new();
    for param in info
        .children()
        .filter(|c| c.is_element() && c.tag_name().name() == "parameter")
    {
        let name = child_text(param, "valueName");
        let val = child_text(param, "value");
        if !name.is_null() || !val.is_null() {
            parameters.push(json!({ "valueName": name, "value": val }));
        }
    }

    let mut areas = Vec::new();
    for area in info
        .children()
        .filter(|c| c.is_element() && c.tag_name().name() == "area")
    {
        let collect_texts = |tag: &str| -> Vec<String> {
            area.children()
                .filter(|c| c.is_element() && c.tag_name().name() == tag)
                .filter_map(|c| c.text())
                .map(|t| t.trim().to_string())
                .filter(|t| !t.is_empty())
                .collect()
        };
        let circles: Vec<Value> = collect_texts("circle")
            .into_iter()
            .map(|raw| {
                let data = parse_cap_circle(&raw).unwrap_or(Value::Null);
                json!({ "raw": raw, "data": data })
            })
            .collect();
        let points = collect_texts("point");
        let polygons = collect_texts("polygon");
        areas.push(json!({
            "areaDesc": child_text(area, "areaDesc"),
            "circles": circles,
            "points": points,
            "polygons": polygons,
        }));
    }

    Ok(json!({
        "identifier": child_text(alert, "identifier"),
        "sender": child_text(alert, "sender"),
        "sent": child_text(alert, "sent"),
        "status": child_text(alert, "status"),
        "msgType": child_text(alert, "msgType"),
        "scope": child_text(alert, "scope"),
        "language": child_text(info, "language"),
        "category": child_text(info, "category"),
        "event": child_text(info, "event"),
        "responseType": child_text(info, "responseType"),
        "urgency": child_text(info, "urgency"),
        "severity": child_text(info, "severity"),
        "certainty": child_text(info, "certainty"),
        "effective": child_text(info, "effective"),
        "expires": child_text(info, "expires"),
        "senderName": child_text(info, "senderName"),
        "headline": child_text(info, "headline"),
        "description": child_text(info, "description"),
        "instruction": child_text(info, "instruction"),
        "web": child_text(info, "web"),
        "contact": child_text(info, "contact"),
        "eventCodes": event_codes,
        "parameters": parameters,
        "areas": areas,
    }))
}

pub fn to_client_payload(summary: &Value, cap: &Value) -> Value {
    let mut areas = Vec::new();
    if let Some(raw_areas) = cap.get("areas").and_then(|v| v.as_array()) {
        for area in raw_areas {
            let Some(area_obj) = area.as_object() else {
                continue;
            };
            let mut item = Map::new();
            if let Some(desc) = area_obj
                .get("areaDesc")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            {
                item.insert("name".to_string(), json!(desc));
            }
            let mut circles = Vec::new();
            if let Some(raw_circles) = area_obj.get("circles").and_then(|v| v.as_array()) {
                for c in raw_circles {
                    let Some(c_obj) = c.as_object() else {
                        continue;
                    };
                    let mut c_item = Map::new();
                    if let Some(raw_str) = c_obj
                        .get("raw")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                    {
                        c_item.insert("raw".to_string(), json!(raw_str));
                    }
                    if let Some(data_obj) = c_obj.get("data").and_then(|v| v.as_object()) {
                        for (k, v) in data_obj {
                            c_item.insert(k.clone(), v.clone());
                        }
                    }
                    if !c_item.is_empty() {
                        circles.push(Value::Object(c_item));
                    }
                }
            }
            if !circles.is_empty() {
                item.insert("circles".to_string(), Value::Array(circles));
            }
            if let Some(pts) = area_obj.get("points").and_then(|v| v.as_array()) {
                let valid: Vec<Value> = pts
                    .iter()
                    .filter(|v| v.as_str().map(|s| !s.is_empty()).unwrap_or(false))
                    .cloned()
                    .collect();
                if !valid.is_empty() {
                    item.insert("points".to_string(), Value::Array(valid));
                }
            }
            if let Some(polys) = area_obj.get("polygons").and_then(|v| v.as_array()) {
                let valid: Vec<Value> = polys
                    .iter()
                    .filter(|v| v.as_str().map(|s| !s.is_empty()).unwrap_or(false))
                    .cloned()
                    .collect();
                if !valid.is_empty() {
                    item.insert("polygons".to_string(), Value::Array(valid));
                }
            }
            if !item.is_empty() {
                areas.push(Value::Object(item));
            }
        }
    }

    let response_type = cap.get("responseType").and_then(|v| v.as_str());
    let alert_issued = matches!(
        response_type.unwrap_or("").trim().to_ascii_lowercase().as_str(),
        "execute" | "shelter" | "evacuate"
    );
    let event_id = summary
        .get("id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    let mut payload = Map::new();
    payload.insert("source".to_string(), json!("sasmex"));
    payload.insert("id".to_string(), json!(event_id));
    payload.insert("eventId".to_string(), json!(event_id));
    payload.insert("sasmexAlertIssued".to_string(), json!(alert_issued));

    for (k, v) in [
        ("sasmexAlertAction", cap.get("responseType")),
        ("msgType", cap.get("msgType")),
        ("time", summary.get("time")),
        ("sent", cap.get("sent")),
        ("effective", cap.get("effective")),
        ("expires", cap.get("expires")),
        ("event", cap.get("event")),
        ("headline", cap.get("headline")),
        ("description", cap.get("description")),
        ("category", cap.get("category")),
        ("urgency", cap.get("urgency")),
        ("severity", cap.get("severity")),
        ("certainty", cap.get("certainty")),
        ("region", summary.get("region")),
    ] {
        if let Some(val) = v {
            if !val.is_null() {
                payload.insert(k.to_string(), val.clone());
            }
        }
    }

    let states = summary
        .get("states")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    payload.insert("states".to_string(), Value::Array(states));
    payload.insert("areas".to_string(), Value::Array(areas));

    if let Some(refs) = summary.get("references").and_then(|v| v.as_array()) {
        if !refs.is_empty() {
            payload.insert("references".to_string(), Value::Array(refs.clone()));
        }
    }

    Value::Object(payload)
}

pub fn canonical_json_fingerprint(value: &Value) -> String {
    fn sort_value(v: &Value) -> Value {
        match v {
            Value::Object(map) => {
                let mut sorted: std::collections::BTreeMap<String, Value> =
                    std::collections::BTreeMap::new();
                for (k, val) in map {
                    sorted.insert(k.clone(), sort_value(val));
                }
                let mut out = Map::new();
                for (k, val) in sorted {
                    out.insert(k, val);
                }
                Value::Object(out)
            }
            Value::Array(arr) => Value::Array(arr.iter().map(sort_value).collect()),
            other => other.clone(),
        }
    }
    let sorted = sort_value(value);
    let compact = serde_json::to_vec(&sorted).unwrap_or_default();
    sha256_hex(&compact)
}
