//! Paired JIAN business/auth routing; transport failures cannot change credentials.
use serde_json::{json, Value};
use std::sync::atomic::{AtomicUsize, Ordering};
static OUTPUTS: AtomicUsize = AtomicUsize::new(0);
pub fn api_host(index: usize) -> &'static str {
    if index % 2 == 0 { "api.sismotide.top" } else { "api.jianproject.cloud" }
}
fn auth_host(index: usize) -> &'static str {
    if index % 2 == 0 { "auth.sismotide.top" } else { "auth.jianproject.cloud" }
}
fn wire_units(v: &Value) -> Vec<u16> {
    v.as_array()
        .into_iter()
        .flatten()
        .filter_map(|x| u16::try_from(x.as_u64()?).ok())
        .collect()
}

fn encoded_text(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

fn catalog_serial(wire: &Value) -> Result<Option<i64>, String> {
    if wire["nonfinite"] == true {
        return Err("Invalid non-finite JIAN catalog serial".into());
    }
    if let Some(n) = wire["numeric"].as_i64() {
        return Ok(Some(n));
    }
    if let Some(n) = wire["numeric"].as_f64() {
        return Ok(Some(n as i64));
    }
    let units = wire_units(&wire["text"]);
    let trimmed = String::from_utf16_lossy(crate::whews_ingress::trim_utf16(&units));
    let (negative, unsigned) = match trimmed.as_bytes().first() {
        Some(b'-') => (true, &trimmed[1..]),
        Some(b'+') => (false, &trimmed[1..]),
        _ => (false, trimmed.as_str()),
    };
    let result = if let Some(hex) = unsigned.strip_prefix("0x").or_else(|| unsigned.strip_prefix("0X")) {
        if hex.is_empty() || !hex.bytes().all(|x| x.is_ascii_hexdigit()) {
            None
        } else {
            u64::from_str_radix(hex, 16).ok().and_then(|n| {
                if negative {
                    (n <= 1_u64 << 63).then(|| (n as i64).wrapping_neg())
                } else {
                    Some(n as i64)
                }
            })
        }
    } else {
        trimmed.parse::<i64>().ok()
    };
    Ok(result)
}

fn positive_catalog_serial(wire: &Value) -> Option<i64> {
    if wire["nonfinite"] == true ||
        wire["numeric"].as_f64().is_some_and(|n| n.fract() != 0.0) {
        return None;
    }
    catalog_serial(wire).ok().flatten().filter(|n| *n > 0)
}

fn catalog_identity(v: &Value, eew: bool) -> Result<Value, String> {
    use crate::whews_ingress::trim_utf16;
    let id_wire = wire_units(&v["id"]);
    let id = trim_utf16(&id_wire);
    if id.is_empty() || v["training"] == true {
        return Ok(json!({"accepted":false}));
    }
    let canceled = v["cancel"] == true ||
        v["infoIsString"] == true && wire_units(&v["info"]) == encoded_text("\u{53d6}\u{6d88}");
    let pick = if v["serial"].is_null() { &v["number"] } else { &v["serial"] };
    let kind = v["source"].as_str();
    let serial = if eew && kind == Some("kma-eew") {
        positive_catalog_serial(&v["number"]).or_else(|| positive_catalog_serial(&v["serial"]))
    } else {
        catalog_serial(pick)?
    };
    let review_wire = wire_units(&v["review"]);
    let review = trim_utf16(&review_wire);
    let badge = match kind {
        Some("cenc") => review.to_vec(),
        Some("jma") if canceled => encoded_text("\u{53d6}\u{6d88}"),
        Some("jma") => {
            let info = wire_units(&v["info"]);
            let trimmed = trim_utf16(&info);
            if trimmed == encoded_text("\u{767a}\u{8868}") { vec![] } else { trimmed.to_vec() }
        }
        _ if serial.is_some() => encoded_text(&format!(
            "\u{7b2c}{}\u{5831}{}", serial.unwrap(),
            if v["final"] == true { "\u{ff08}\u{6700}\u{7d42}\u{ff09}" } else { "" }
        )),
        _ if eew => vec![],
        _ => {
            let s = String::from_utf16_lossy(review);
            let normalized = if s.contains("\u{6b63}\u{5f0f}") { "\u{6b63}\u{5f0f}" }
                else if s.contains("\u{81ea}\u{52a8}") { "\u{81ea}\u{52a8}" }
                else {
                    match s.split('/').next().unwrap_or("").to_lowercase().as_str() {
                        "manual" | "reviewed" => "\u{6b63}\u{5f0f}",
                        "automatic" | "auto" => "\u{81ea}\u{52a8}",
                        _ => "",
                    }
                };
            encoded_text(normalized)
        }
    };
    let title = if eew { Some(match kind {
        Some("jma-eew") => if canceled {
            "\u{7dca}\u{6025}\u{5730}\u{9707}\u{901f}\u{5831}\u{ff08}\u{30ad}\u{30e3}\u{30f3}\u{30bb}\u{30eb}\u{ff09}"
        } else if v["warn"] == true {
            "\u{7dca}\u{6025}\u{5730}\u{9707}\u{901f}\u{5831}\u{ff08}\u{8b66}\u{5831}\u{ff09}"
        } else {
            "\u{7dca}\u{6025}\u{5730}\u{9707}\u{901f}\u{5831}\u{ff08}\u{4e88}\u{5831}\u{ff09}"
        },
        Some("cwa-eew") => "\u{4e2d}\u{592e}\u{6c23}\u{8c61}\u{7f72} \u{5730}\u{9707}\u{9810}\u{8b66}",
        Some("cea" | "cea-pr") => "\u{4e2d}\u{56fd}\u{5730}\u{9707}\u{9884}\u{8b66}\u{7f51}\u{5730}\u{9707}\u{9884}\u{8b66}",
        Some("kma-eew") => "\u{97e9}\u{56fd}\u{6c14}\u{8c61}\u{5385}\u{5730}\u{9707}\u{9884}\u{8b66}",
        Some("sa") => "ShakeAlert Earthquake Early Warning",
        _ => return Err("Unsupported JIAN EEW identity source".into()),
    }) } else { None };
    Ok(json!({"accepted":true,"id":id,"canceled":canceled,"title":title,
        "warn":v["warn"] == true,"final":v["final"] == true,
        "hasSequence":serial.is_some() && kind != Some("sa"),"badge":badge}))
}

fn catalog_max_intensity(v: &Value, eew: bool) -> Value {
    use crate::whews_ingress::{
        jma_shindo, reported_whews_intensity, trim_utf16, whews_catalog_csis_zero_distance,
        whews_intensity_class,
    };
    let shindo = matches!(v["source"].as_str(), Some("jma" | "cwa" | "jma-eew" | "cwa-eew"));
    let (label, class) = if v["canceled"] == true {
        (encoded_text("-"), "dark-gray")
    } else {
        let raw = if v["intensity"].is_null() { &v["maxMMI"] } else { &v["intensity"] };
        let text = wire_units(raw);
        if shindo {
            jma_shindo(Some(trim_utf16(&text).to_vec()))
        } else {
            let reported = reported_whews_intensity(&text).or_else(|| {
                if eew { reported_whews_intensity(&wire_units(&v["maxMMI"])) } else { None }
            });
            let effective = reported.or_else(|| {
                if eew { return None; }
                let mag = v["magnitude"].as_f64()?;
                let depth = v["depth"].as_f64()?;
                (mag > 0.0 && depth >= 0.0)
                    .then(|| whews_catalog_csis_zero_distance(mag, depth) as f64)
            });
            let label = effective.map_or_else(|| "-".to_owned(), |n| {
                if n != 0.0 && n.abs() < 1e-6 {
                    format!("{n:e}")
                } else if n.fract() == 0.0 {
                    format!("{n:.1}")
                } else {
                    n.to_string()
                }
            });
            (encoded_text(&label), whews_intensity_class(effective))
        }
    };
    json!({"label":label,"class":class,"useShindo":shindo})
}

fn ordinary_catalog_geographic_location(v: &Value) -> Result<Value, String> {
    use crate::whews_ingress::{project_kma_fe_location, trim_utf16};
    let place_wire = wire_units(&v["place"]);
    let place = trim_utf16(&place_wire);
    let korean = matches!(v["source"].as_str(), Some("kma" | "kma-eew"));
    let finish = |mut location: Vec<u16>| {
        if v["hypocenterUnknown"] == true { location.clear(); }
        json!({"location":location})
    };
    if v["source"] == "jma-eew" {
        return Ok(finish(place.to_vec()));
    }
    if korean {
        let translated_wire = wire_units(&v["translatedPlace"]);
        let translated = trim_utf16(&translated_wire);
        if !translated.is_empty() { return Ok(finish(translated.to_vec())); }
    }
    let text = String::from_utf16_lossy(place);
    let korea_placeholder = text == "\u{97e9}\u{56fd}\u{9644}\u{8fd1}";
    if !korean && !korea_placeholder && text != "\u{672a}\u{77e5}\u{5730}\u{533a}"
        && place.iter().any(|u| (0x4e00..=0x9fff).contains(u)) {
        return Ok(finish(place.to_vec()));
    }
    let coords = v["latitude"].as_f64().zip(v["longitude"].as_f64())
        .filter(|(lat, lon)| (-90.0..=90.0).contains(lat)
            && (-180.0..=180.0).contains(lon) && (*lat != 0.0 || *lon != 0.0));
    let Some((lat, lon)) = coords else {
        let label = if korea_placeholder { encoded_text("\u{672a}\u{77e5}") }
            else if korean { place.to_vec() }
            else { crate::epicenter_regions::translate_fe_english(&text)
                .map(encoded_text).unwrap_or_else(|| place.to_vec()) };
        return Ok(finish(label));
    };
    let Some(ready) = v["nativeDetailReady"].as_bool() else {
        return Ok(json!({"needsLookup":true}));
    };
    let location = project_kma_fe_location(&json!({
        "latitude":lat,"longitude":lon,"nativeDetailReady":ready,
        "customDetail":v["customDetail"], "fallback":place,
    })).ok_or("Missing native JIAN geographic location results")?;
    Ok(finish(location))
}

fn project_base_values(v: &Value) -> Result<Value, String> {
    use crate::whews_ingress::projected_number;
    let read = |key: &'static str| v["numbers"][key].as_f64()
        .or_else(|| projected_number(&v["texts"], &[key]))
        .filter(|n| n.is_finite());
    let magnitude = if v["magnitudeUnknown"] == true {
        -1.0
    } else {
        read("magnitude").unwrap_or(-1.0)
    };
    let mut depth = read("depth").unwrap_or(-1.0);
    if v["source"] == "kma" && depth == 0.0 {
        depth = -1.0;
    }
    let lat = read("latitude");
    let lon = read("longitude");
    let has_location = v["hypocenterUnknown"] != true
        && lat.zip(lon).is_some_and(|(lat, lon)| {
            (-90.0..=90.0).contains(&lat) && (-180.0..=180.0).contains(&lon)
                && (lat != 0.0 || lon != 0.0)
        });
    Ok(json!({"magnitude":magnitude,"depth":depth,
        "latitude":lat,"longitude":lon,"hasLocation":has_location}))
}

fn execute(v: &Value) -> Result<Value, String> {
    match v["op"].as_str().unwrap_or("") {
        "reportDispatchVersion" | "historyPlanVersion" |
        "jmaCatalogClockVersion" | "ordinaryCatalogClockVersion" |
        "ordinaryCatalogValuesVersion" | "ordinaryCatalogIdentityVersion" |
        "ordinaryCatalogMaxIntensityVersion" | "ordinaryEastAsiaLocationVersion" |
        "ordinaryGeographicLocationVersion" | "eewSourceFieldsVersion" |
        "eewIdentityVersion" | "eewMaxIntensityVersion" | "eewLocationVersion" | "kmaReportedAreasVersion" => Ok(json!(1)),
        "transportLifecycleVersion" => Ok(json!(1)),
        "transportTiming" => Ok(if v["stage"] == "ready" {
            json!([20_000, 2_000])
        } else {
            json!(30_000)
        }),
        "transportReadyResume" => Ok(json!(
            v["lateUs"].as_i64().ok_or("Missing JIAN readiness clock")? > 5_000_000
        )),
        "transportCurrent" => Ok(json!(
            v["enabled"] == true && v["disposed"] != true &&
            v["generation"].as_i64().ok_or("Missing JIAN generation")? == v["owner"].as_i64().ok_or("Missing JIAN owner")?
        )),
        "transportWatchdog" => {
            let now = v["nowUs"].as_i64().ok_or("Missing JIAN watchdog clock")?;
            let previous = v["previousUs"].as_i64();
            let mut resume_until = v["resumeUntilUs"].as_i64();
            if previous.is_some_and(|p| i128::from(now) - i128::from(p) > 60_000_000) {
                resume_until = Some(now.checked_add(20_000_000).ok_or("JIAN clock overflow")?);
            }
            Ok(json!([resume_until, resume_until.map_or(true, |deadline| now >= deadline)]))
        },
        "transportStale" => Ok(json!(
            v["idleUs"].as_i64().ok_or("Missing JIAN activity age")? > 90_000_000
        )),
        "transportHistoryTick" => Ok(json!(
            v["current"] == true &&
            v["index"].as_u64().ok_or("Missing JIAN history cursor")? <
                v["count"].as_u64().ok_or("Missing JIAN history length")?
        )),
        "kmaReportedAreas" => Ok(if v["canceled"] == true {
            json!([])
        } else {
            json!(crate::whews_ingress::reported_kma_areas(&v["areas"]))
        }),
        "eewLocation" => ordinary_catalog_geographic_location(v),
        "eewMaxIntensity" => Ok(catalog_max_intensity(v, true)),
        "eewIdentity" => catalog_identity(v, true),
        "ordinaryGeographicLocation" => ordinary_catalog_geographic_location(v),
        "ordinaryEastAsiaLocation" => {
            use crate::whews_ingress::{cwa_catalog_location, trim_utf16};
            let data = wire_units(&v["place"]);
            let units = if v["hypocenterUnknown"] == true { vec![] }
                else { trim_utf16(&data).to_vec() };
            Ok(match v["source"].as_str() {
                Some("cwa") => json!(cwa_catalog_location(units)),
                Some("jma") => json!(units),
                _ => return Err("Unsupported JIAN catalog location source".into()),
            })
        }
        "ordinaryCatalogMaxIntensity" => Ok(catalog_max_intensity(v, false)),
        "ordinaryCatalogIdentity" => catalog_identity(v, false),
        "ordinaryCatalogValues" => project_base_values(v),
        "eewSourceFields" => {
            use crate::whews_ingress::generic_clock::typed_wire;
            let zone = match v["source"].as_str() {
                Some("jma-eew" | "kma-eew") => 540,
                Some("cea" | "cea-pr" | "cwa-eew" | "sa") => 480,
                _ => return Err("Unsupported JIAN EEW field source".into()),
            };
            Ok(json!({
                "clocks": {
                    "originTime":typed_wire(v, "originTime", zone),
                    "reportTime":typed_wire(v, "reportTime", zone)
                },
                "values": project_base_values(v)?,
            }))
        }
        "jmaCatalogClock" | "ordinaryCatalogClock" => {
            use crate::whews_ingress::generic_clock::typed_wire;
            let zone = if v["op"] == "jmaCatalogClock" {
                540
            } else {
                match v["source"].as_str() {
                    Some("kma") => 540,
                    Some("jma" | "cea" | "cea-pr" | "cwa-eew" | "jma-eew" | "sa" | "kma-eew") | None =>
                        return Err("Not a non-JMA ordinary JIAN catalog".into()),
                    Some(_) => 480,
                }
            };
            Ok(json!({
                "originTime":typed_wire(v, "originTime", zone),
                "reportTime":typed_wire(v, "reportTime", zone)
            }))
        }
        "historyPlan" => {
            if v["alreadyScheduled"] == true {
                Ok(Value::Null)
            } else {
                Ok(json!({"periodMs":500,"commands":[
                    "cenclist","cwalist","jmalist","kmalist","usgslist","emsclist"
                ]}))
            }
        }
        "reportDispatch" => {
            let kind = v["type"].as_str().unwrap_or_default();
            Ok(match kind {
                "heartbeat" | "pong" => json!({"mode":"ignore"}),
                "all" => json!({"mode":"snapshot"}),
                _ => match kind.strip_suffix("list_response") {
                    Some(source) => json!({"mode":"history","source":source}),
                    None => json!({"mode":"live","source":kind}),
                },
            })
        }
        "snapshotEntry" => {
            let key = v["key"].as_str().unwrap_or_default();
            Ok(json!(key.strip_prefix("source:")
                .or_else(|| key.strip_prefix("source\u{ff1a}"))
                .filter(|source| !source.is_empty() &&
                    !source.contains(['\r', '\n', '\u{2028}', '\u{2029}']))))
        }
        "transportAuthFailure" => Ok(match v["code"].as_u64().unwrap_or(0) {
            401 | 4003 => json!("invalid_api_key"),
            403 | 1008 => json!("handshake_rejected"),
            429 => json!("cooldown"),
            4001 => json!("missing_api_key"), 4002 => json!("invalid_token_format"),
            4004 => json!("expired_access_token"), 4005 => json!("conn_limit"),
            4006 => json!("account_banned"), _ => Value::Null,
        }),
        "endpoint" => {
            let index = v["index"].as_u64().filter(|n| *n < 2).ok_or("Invalid JIAN endpoint index")? as usize;
            let path = v["path"].as_str().ok_or("Invalid JIAN path")?;
            if !matches!(path, "/all" | "/kmoni" | "/s-net" | "/kma-station") { return Err("Unsupported JIAN failover path".into()); }
            Ok(json!({"url":format!("wss://{}{path}",api_host(index)),"authHost":auth_host(index),"needsAuth":path=="/all"}))
        }
        "authHost" => {
            let host = v["host"].as_str().ok_or("Invalid JIAN host")?;
            let index = if host == api_host(0) { 0 } else if host == api_host(1) { 1 } else { return Err("Untrusted JIAN API host".into()); };
            Ok(json!(auth_host(index)))
        }
        "retry" => {
            let index = v["index"].as_u64().filter(|n| *n < 2).ok_or("Invalid JIAN endpoint index")?;
            let mut failures = v["failures"].as_u64().ok_or("Invalid failure count")?;
            if v["stableMillis"].as_i64().is_some_and(|ms| ms > 120000) { failures = 0; }
            let delay = if let Some(ms) = v["cooldownMs"].as_u64() { ms } else {
                let ms = (45000_u64 * (1 << failures.min(3))).min(300000);
                failures = failures.saturating_add(1); ms
            };
            Ok(json!({"index":if v["switchEndpoint"]==true {1-index}else{index},"failures":failures,"delayMs":delay}))
        }
        _ => Err("Unknown JIAN connection operation".into()),
    }
}
#[no_mangle]
pub unsafe extern "C" fn rq_jian_connection_prepare(input: *const u8, len: usize, size: *mut usize) -> *mut u8 {
    if input.is_null() || size.is_null() || len > 16384 { return std::ptr::null_mut(); }
    unsafe { *size=0; }
    std::panic::catch_unwind(|| {
        let result=serde_json::from_slice::<Value>(unsafe {std::slice::from_raw_parts(input,len)})
            .map_err(|e|e.to_string()).and_then(|v|execute(&v));
        let mut bytes=serde_json::to_vec(&result.unwrap_or_else(|error|json!({"error":error}))).unwrap().into_boxed_slice();
        unsafe { *size=bytes.len(); }
        let p=bytes.as_mut_ptr();std::mem::forget(bytes);OUTPUTS.fetch_add(1,Ordering::Relaxed);p
    }).unwrap_or(std::ptr::null_mut())
}
#[no_mangle]
pub unsafe extern "C" fn rq_jian_connection_free(p: *mut u8,len: usize) {
    if !p.is_null() {drop(unsafe {Box::from_raw(std::ptr::slice_from_raw_parts_mut(p,len))});OUTPUTS.fetch_sub(1,Ordering::Relaxed);}
}
#[no_mangle]
pub extern "C" fn rq_jian_connection_outputs() -> usize {OUTPUTS.load(Ordering::Relaxed)}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn paired_hosts_and_exempt_stations() {
        for i in 0..2 {
            for path in ["/all","/kmoni","/s-net","/kma-station"] {
                let r=execute(&json!({"op":"endpoint","index":i,"path":path})).unwrap();
                assert_eq!(r["url"],format!("wss://{}{path}",api_host(i)));
                assert_eq!(r["authHost"],auth_host(i));assert_eq!(r["needsAuth"],path=="/all");
            }
        }
        assert!(execute(&json!({"op":"authHost","host":"untrusted.invalid"})).is_err());
        assert!(execute(&json!({"op":"endpoint","index":0,"path":"/icl"})).is_err());
    }
    #[test]
    fn backoff_and_auth_cooldowns_are_preserved() {
        let mut v=json!({"op":"retry","index":0,"failures":0,"switchEndpoint":true});
        for expected in [45000,90000,180000,300000,300000] {
            let r=execute(&v).unwrap();assert_eq!(r["delayMs"],expected);
            assert_ne!(r["index"],v["index"]);v["index"]=r["index"].clone();v["failures"]=r["failures"].clone();
        }
        v["switchEndpoint"]=json!(false);v["cooldownMs"]=json!(300000);
        let r=execute(&v).unwrap();assert_eq!(r["index"],v["index"]);assert_eq!(r["delayMs"],300000);
        v["cooldownMs"]=Value::Null;v["stableMillis"]=json!(120001);
        assert_eq!(execute(&v).unwrap()["delayMs"],45000);
    }
}

#[cfg(test)]
mod transport_lifecycle_tests {
    use super::execute;
    use serde_json::json;

    #[test]
    fn socket_clock_boundaries_and_oversleep_grace() {
        let decide = |wire| execute(&wire).unwrap();
        assert_eq!(decide(json!({"op":"transportTiming","stage":"ready"})), json!([20_000,2_000]));
        assert_eq!(decide(json!({"op":"transportReadyResume","lateUs":5_000_000})), false);
        assert_eq!(decide(json!({"op":"transportReadyResume","lateUs":5_000_001})), true);
        assert_eq!(decide(json!({"op":"transportWatchdog","nowUs":60_000_000,"previousUs":0})), json!([null,true]));
        assert_eq!(decide(json!({"op":"transportWatchdog","nowUs":60_000_001,"previousUs":0})), json!([80_000_001,false]));
        assert_eq!(decide(json!({"op":"transportWatchdog","nowUs":79_999_999,"previousUs":60_000_001,"resumeUntilUs":80_000_001})), json!([80_000_001,false]));
        assert_eq!(decide(json!({"op":"transportWatchdog","nowUs":80_000_001,"previousUs":79_999_999,"resumeUntilUs":80_000_001})), json!([80_000_001,true]));
        assert_eq!(decide(json!({"op":"transportStale","idleUs":90_000_000})), false);
        assert_eq!(decide(json!({"op":"transportStale","idleUs":90_000_001})), true);
        assert_eq!(decide(json!({"op":"transportHistoryTick","current":true,"index":6,"count":6})), false);
        assert_eq!(decide(json!({"op":"transportHistoryTick","current":false,"index":0,"count":6})), false);
        assert_eq!(decide(json!({"op":"transportHistoryTick","current":true,"index":5,"count":6})), true);
    }
}
