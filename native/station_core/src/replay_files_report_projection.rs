use super::{hash, invalid};
use serde_json::value::RawValue;
use std::{
    collections::{HashMap, HashSet},
    io,
};

type Fields<'a> = HashMap<String, &'a RawValue>;
#[derive(Clone, Copy)]
enum Kind {
    Text,
    TextOrNull,
    Bool,
    Int,
    IntOrNull,
    Binary,
    Float,
    FloatOrNull,
    ClockOrNull,
    Clock,
    Null,
    KmaProduct,
    Areas,
    Estimate,
    Resolved,
    LpgmRegions,
    LpgmPeriods,
    LpgmStations,
}
use Kind::*;

// Same ordinary canonical history identity order as UnifiedQuakeData.toMap.
// Display-only fields are allowed in the DTO but never enter the identity.
const FIELDS: &[(&str, Kind)] = &[
    ("source", Text),
    ("origin", Int),
    ("eventId", Text),
    ("isEew", Bool),
    ("timeZone", Int),
    ("titleText", Text),
    ("reportNumText", Text),
    ("kmaEewProduct", KmaProduct),
    ("useShindo", Bool),
    ("maxIntensity", Text),
    ("displayEstimatedIntensity", Estimate),
    ("displayEstimateResolved", Resolved),
    ("className", Text),
    ("hypocenter", Text),
    ("originTime", ClockOrNull),
    ("reportTime", ClockOrNull),
    ("magnitude", Float),
    ("depth", Float),
    ("depthText", Text),
    ("lat", FloatOrNull),
    ("lng", FloatOrNull),
    ("isWarn", Bool),
    ("isFinal", Bool),
    ("isCanceled", Bool),
    ("isAssumption", Bool),
    ("warnArea", Text),
    ("reportedMaxIntensityAreas", Areas),
    ("apiTypeLabel", Text),
    ("nodalPlane1", TextOrNull),
    ("nodalPlane2", TextOrNull),
    ("centroidDepth", FloatOrNull),
    ("momentTensor", Null),
    ("cmtMetadata", Null),
    ("volcanoEvent", Null),
    ("isJmaLpgm", Bool),
    ("jmaLpgmBulletin", Null),
    ("rawEvent", Null),
    ("arrivedAt", ClockOrNull),
    ("isHistory", Bool),
    ("isSnapshot", Bool),
    ("hasReportSequence", Bool),
    ("useSourceTimeForExpiry", Bool),
];

fn clock(raw: &str) -> bool {
    let Ok(value) = serde_json::from_str::<String>(raw) else {
        return false;
    };
    let value = value.strip_suffix('Z').unwrap_or(&value);
    let a = value.as_bytes();
    if !matches!(a.len(), 23 | 26)
        || ![
            (4, b'-'),
            (7, b'-'),
            (10, b'T'),
            (13, b':'),
            (16, b':'),
            (19, b'.'),
        ]
        .iter()
        .all(|&(i, sep)| a[i] == sep)
    {
        return false;
    }
    let int = |s: usize, e: usize| {
        value
            .get(s..e)
            .filter(|v| v.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|v| v.parse::<u32>().ok())
    };
    let (Some(year), Some(month), Some(day), Some(hour), Some(min), Some(sec), Some(_)) = (
        int(0, 4),
        int(5, 7),
        int(8, 10),
        int(11, 13),
        int(14, 16),
        int(17, 19),
        int(20, a.len()),
    ) else {
        return false;
    };
    let end = match month {
        2 => 28 + u32::from(year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)),
        4 | 6 | 9 | 11 => 30,
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        _ => return false,
    };
    day >= 1 && day <= end && hour < 24 && min < 60 && sec < 60
}
fn float(raw: &str) -> bool {
    let number = serde_json::from_str::<serde_json::Number>(raw);
    number.is_ok_and(|n| n.is_f64())
}
fn scalar(kind: Kind, raw: &str) -> bool {
    match kind {
        Text | Estimate => serde_json::from_str::<String>(raw).is_ok(),
        TextOrNull => raw == "null" || serde_json::from_str::<String>(raw).is_ok(),
        Bool => matches!(raw, "true" | "false"),
        Int => serde_json::from_str::<i64>(raw).is_ok(),
        IntOrNull => raw == "null" || serde_json::from_str::<i64>(raw).is_ok(),
        Binary => matches!(raw, "0" | "1"),
        Float => float(raw),
        FloatOrNull => raw == "null" || float(raw),
        ClockOrNull => raw == "null" || clock(raw),
        Clock => clock(raw),
        Null => raw == "null",
        KmaProduct => matches!(raw, "\"earlyWarning\"" | "\"rapidReport\""),
        Areas => {
            let Ok(areas) = serde_json::from_str::<Vec<String>>(raw) else {
                return false;
            };
            let mut seen = HashSet::new();
            !areas.is_empty()
                && areas.iter().all(|s| {
                    !s.is_empty()
                        && s.trim() == s
                        && !matches!(s.as_str(), "-" | "—")
                        && seen.insert(s)
                })
        }
        Resolved => raw == "true",
        LpgmRegions | LpgmPeriods | LpgmStations => false,
    }
}
fn pair(to: &mut String, key: &str, raw: &str) {
    if to.len() > 1 {
        to.push(',');
    }
    to.push('"');
    to.push_str(key);
    to.push_str("\":");
    to.push_str(raw);
}

// GlobalQuake currently persists its original decoded packet plus an
// ordinary USGS-shaped raw event built by GlobalQuakeService. The index
// and compatibility formats can also contain report-only rows (null raw).
const GQ_RAW: &[(&str, Kind)] = &[
    ("eventId", Text),
    ("source", Text),
    ("location", Text),
    ("magnitude", Float),
    ("latitude", Float),
    ("longitude", Float),
    ("depth", Float),
    ("originTime", Clock),
    ("isTest", Binary),
    ("maxIntensity", IntOrNull),
    ("isTsunamiWarning", Binary),
    ("tsunamiWarning", TextOrNull),
    ("isHistory", Binary),
    ("jmaShindo", TextOrNull),
    ("reviewType", TextOrNull),
    ("infoTypeName", TextOrNull),
    ("verify", TextOrNull),
    ("isInfoEvent", Binary),
    ("reportNumber", IntOrNull),
    ("reportTime", ClockOrNull),
    ("timeZone", IntOrNull),
    ("province", TextOrNull),
    ("nodalPlane1", TextOrNull),
    ("nodalPlane2", TextOrNull),
    ("centroidDepth", FloatOrNull),
    ("momentTensor", Null),
    ("cmtMetadata", Null),
    ("isWarn", Binary),
    ("isFinal", Binary),
    ("isCanceled", Binary),
    ("isAssumption", Binary),
    ("reportNumText", TextOrNull),
    ("apiTypeLabel", TextOrNull),
    ("usgsDetailUrl", TextOrNull),
    ("usgsProductTypes", TextOrNull),
    ("usgsUpdated", IntOrNull),
];
fn gq_raw(raw: &str) -> Option<(String, String)> {
    if raw == "null" {
        return Some(("null".into(), "null".into()));
    }
    let fields: Fields = serde_json::from_str(raw).ok()?;
    if fields.len() != GQ_RAW.len() {
        return None;
    }
    let source: String = serde_json::from_str(fields.get("source")?.get()).ok()?;
    if source != "QuakeSourceType.usgs" {
        return None;
    }
    let mut original = String::from("{");
    let mut dto = String::from("{");
    for &(key, kind) in GQ_RAW {
        let value = fields.get(key)?.get();
        if !scalar(kind, value) {
            return None;
        }
        pair(&mut original, key, value);
        pair(
            &mut dto,
            key,
            if matches!(kind, Binary) {
                if value == "1" {
                    "true"
                } else {
                    "false"
                }
            } else {
                value
            },
        );
    }
    original.push('}');
    dto.push('}');
    Some((original, dto))
}

const LPGM_FIELDS: &[(&str, Kind)] = &[
    ("eventId", Text), ("serial", Int), ("infoType", Text), ("headline", Text),
    ("maxInt", Text), ("maxLgInt", Int), ("lgCategory", Text),
    ("originTime", ClockOrNull), ("reportTime", ClockOrNull),
    ("publishedAt", Clock), ("hypocenter", Text), ("latitude", FloatOrNull),
    ("longitude", FloatOrNull), ("depthKm", FloatOrNull), ("magnitude", FloatOrNull),
    ("detailUrl", Text), ("regions", LpgmRegions), ("stations", LpgmStations),
];
const LPGM_REGION: &[(&str, Kind)] = &[
    ("name", Text), ("code", Text), ("maxLgInt", Int), ("maxInt", Text),
];
const LPGM_PERIOD: &[(&str, Kind)] = &[("band", Int), ("value", Float)];
const LPGM_STATION: &[(&str, Kind)] = &[
    ("name", Text), ("code", Text), ("intensity", Text), ("lgInt", Int),
    ("sva", FloatOrNull), ("lgIntPerPeriod", LpgmPeriods), ("svaPerPeriod", LpgmPeriods),
    ("prefecture", Text), ("area", Text),
];

fn lpgm_product_object(
    raw: &str,
    spec: &[(&str, Kind)],
    optional: Option<&str>,
) -> Option<String> {
    let fields = serde_json::from_str::<Fields>(raw).ok()?;
    if fields.keys().any(|key| !spec.iter().any(|f| f.0 == key)) {
        return None;
    }
    let mut out = String::from("{");
    for &(key, kind) in spec {
        let Some(v) = fields.get(key) else {
            if optional == Some(key) { continue; }
            return None;
        };
        let raw = v.get();
        let nested = match kind {
            LpgmRegions => Some(LPGM_REGION),
            LpgmStations => Some(LPGM_STATION),
            LpgmPeriods => Some(LPGM_PERIOD),
            _ => None,
        };
        if let Some(spec) = nested {
            let entries = serde_json::from_str::<Vec<&RawValue>>(raw).ok()?;
            let mut children = String::from("[");
            for entry in entries {
                if children.len() > 1 { children.push(','); }
                children.push_str(&lpgm_product_object(entry.get(), spec, None)?);
            }
            children.push(']');
            pair(&mut out, key, &children);
        } else {
            if !scalar(kind, raw) { return None; }
            pair(&mut out, key, raw);
        }
    }
    out.push('}');
    Some(out)
}

fn ordinary(
    fields: &Fields<'_>,
    allow_gq: bool,
    allow_jma: bool,
    allow_kma: bool,
    allow_shake_alert: bool,
) -> Option<(&'static str, String, String)> {
    ordinary_schema(fields, allow_gq, allow_jma, allow_kma, allow_shake_alert, false, false)
}

fn ordinary_schema(
    fields: &Fields<'_>,
    allow_gq: bool,
    allow_jma: bool,
    allow_kma: bool,
    allow_shake_alert: bool,
    extra_family_only: bool,
    typed_lpgm_only: bool,
) -> Option<(&'static str, String, String)> {
    let source: String = serde_json::from_str(fields.get("source")?.get()).ok()?;
    let supported_eew = fields.get("isEew")?.get() == "true"
        && fields.get("isJmaLpgm")?.get() == "false";
    let lpgm_clock = fields.get("timeZone")?.get() == "9";
    let standalone_lpgm = typed_lpgm_only && lpgm_clock
        && source == "jmaLpgm"
        && fields.get("origin")?.get() == "7"
        && fields.get("isEew")?.get() == "false"
        && fields.get("isJmaLpgm")?.get() == "true";
    let attached_lpgm = typed_lpgm_only && lpgm_clock
        && fields.get("isJmaLpgm")?.get() == "false"
        && match source.as_str() {
            "jmaEew" => fields.get("isEew")?.get() == "true",
            "jmaEqlist" => fields.get("isEew")?.get() == "false",
            _ => false,
        };
    let is_typed_lpgm = standalone_lpgm || attached_lpgm;
    if typed_lpgm_only && !is_typed_lpgm { return None; }
    let is_regional = extra_family_only
        && supported_eew
        && matches!(source.as_str(), "fjEew" | "cqEew" | "scEew");
    let is_sasmex = extra_family_only
        && supported_eew
        && source == "sasmex"
        && fields.get("timeZone")?.get() == "0"
        && fields.get("useSourceTimeForExpiry")?.get() == "true";
    // Dedicated opt-in expanded lane: canonical saved KMA/ShakeAlert
    // cancellations and alternate delivery paths use the same DTO. Their
    // archived report fields are authoritative, never rebuilt as a live event.
    let is_jma_expanded = extra_family_only && supported_eew && source == "jmaEew";
    let is_kma_expanded = extra_family_only && supported_eew && source == "kmaEew";
    let is_shake_alert_expanded = extra_family_only && supported_eew && source == "sa";
    if extra_family_only && !is_regional && !is_sasmex
        && !is_kma_expanded && !is_shake_alert_expanded && !is_jma_expanded {
        return None;
    }
    let is_gq = allow_gq && source == "globalQuakeEew";
    let is_jma = (allow_jma || attached_lpgm || is_jma_expanded) && source == "jmaEew" && fields.get("isEew")?.get() == "true";
    let is_kma = allow_kma
        && source == "kmaEew"
        && fields.get("isEew")?.get() == "true"
        && fields.get("origin")?.get() == "3"
        && fields.get("isCanceled")?.get() == "false";
    let is_shake_alert = allow_shake_alert
        && source == "sa"
        && fields.get("isEew")?.get() == "true"
        && fields.get("origin")?.get() == "3"
        && fields.get("isCanceled")?.get() == "false"
        && fields.get("isAssumption")?.get() == "false";
    if !is_gq && !is_jma && !is_kma && !is_shake_alert && !is_regional
        && !is_kma_expanded && !is_shake_alert_expanded
        && !is_sasmex && !is_typed_lpgm && !matches!(source.as_str(), "cwaEew" | "ceaEew") {
        return None;
    }
    if fields
        .keys()
        .any(|key| key != "sourcePayload" && !FIELDS.iter().any(|f| f.0 == key))
    {
        return None;
    }
    let payload = fields.get("sourcePayload")?.get();
    if !payload.starts_with('{') && !(standalone_lpgm && payload == "null") {
        return None;
    }
    let jma_wire_plum = if is_jma {
        serde_json::from_str::<Fields>(payload)
            .ok()?
            .get("isPLUM")
            .is_some_and(|value| value.get() == "true")
    } else {
        false
    };
    // Forecasts in the original wire packet are retained as-is. A typed
    // LPGM bulletin is a separate, not yet migrated history product.
    if is_jma && fields.get("isJmaLpgm")?.get() != "false" {
        return None;
    }
    let mut summary = String::from("{");
    let mut dto = String::from("{");
    for &(key, kind) in FIELDS {
        let Some(value) = fields.get(key) else {
            if matches!(kind, Areas | Estimate | Resolved | KmaProduct) {
                continue;
            }
            return None;
        };
        let raw = value.get();
        if matches!(kind, KmaProduct) && !is_kma && !is_kma_expanded {
            return None;
        }
        if key == "jmaLpgmBulletin" && is_typed_lpgm {
            let child = lpgm_product_object(raw, LPGM_FIELDS, Some("publishedAt"))?;
            pair(&mut summary, key, &child);
            pair(&mut dto, key, &child);
            continue;
        }
        if key == "rawEvent" && is_gq {
            let (nested, nested_dto) = gq_raw(raw)?;
            pair(&mut summary, key, &nested);
            pair(&mut dto, key, &nested_dto);
            continue;
        }
        if !scalar(kind, raw) {
            return None;
        }
        let raw = if is_jma && key == "isAssumption" {
            let flags = 1 | 2 | (u32::from(raw == "true") << 2) | (u32::from(jma_wire_plum) << 3);
            if crate::jma_eew::rq_jma_eew_is_plum(flags) == 1 {
                "true"
            } else {
                "false"
            }
        } else {
            raw
        };
        if !matches!(kind, Estimate | Resolved) {
            pair(&mut summary, key, raw);
        }
        pair(&mut dto, key, raw);
    }
    pair(&mut summary, "sourcePayload", "null");
    pair(&mut dto, "sourcePayload", payload);
    summary.push('}');
    dto.push('}');
    Some((
        if is_typed_lpgm {
            "jma-lpgm-v1"
        } else if is_regional {
            "cn-regional-eew-v1"
        } else if is_sasmex {
            "sasmex-eew-v1"
        } else if is_gq {
            "globalquake-v1"
        } else if is_jma_expanded {
            "jma-eew-expanded-v1"
        } else if is_jma {
            "jma-eew-v1"
        } else if is_kma_expanded {
            "kma-eew-expanded-v1"
        } else if is_shake_alert_expanded {
            "shakealert-eew-expanded-v1"
        } else if is_kma {
            "kma-eew-v1"
        } else if is_shake_alert {
            "shakealert-eew-v1"
        } else {
            "cwa-cea-v1"
        },
        summary,
        dto,
    ))
}

/// Verify the ordinary saved report identity only after its immutable file
/// checksum has been verified. Older or source-specific schemas take a
/// separately named compatibility binder and are not certified here.
pub(super) fn project(
    raw: &[u8],
    expected: &[u8],
    allow_gq: bool,
    allow_jma: bool,
) -> io::Result<Vec<u8>> {
    if raw.windows(b"\"jmaLpgmBulletin\"".len()).any(|part| part == b"\"jmaLpgmBulletin\"") {
        let typed = project_saved_lpgm(raw, expected)?;
        if typed.starts_with(br#"{"projection":"jma-lpgm-v1","#) {
            return Ok(typed);
        }
    }
    let prior = project_with_schema(raw, expected, allow_gq, allow_jma, false, false)?;
    if prior.starts_with(br#"{"projection":"compatibility","#) {
        return project_saved_expanded(raw, expected);
    }
    Ok(prior)
}

fn project_with_schema(
    raw: &[u8],
    expected: &[u8],
    allow_gq: bool,
    allow_jma: bool,
    allow_kma: bool,
    allow_shake_alert: bool,
) -> io::Result<Vec<u8>> {
    let document: &RawValue =
        serde_json::from_slice(raw).map_err(|_| invalid("Invalid saved report JSON"))?;
    let ordinary = serde_json::from_str::<Fields>(document.get())
        .ok()
        .and_then(|f| ordinary(&f, allow_gq, allow_jma, allow_kma, allow_shake_alert));
    let Some((kind, summary, dto)) = ordinary else {
        return Ok(format!(r#"{{"projection":"compatibility","report":{document}}}"#).into_bytes());
    };
    if hash(summary.as_bytes()).as_bytes() != expected {
        return Err(invalid("Saved report summary mismatch"));
    }
    Ok(format!(r#"{{"projection":"{kind}","report":{dto}}}"#).into_bytes())
}

/// ZIP reads lend bounded host bytes. Do not grant a new file-path capability.
pub(super) fn project_imported(
    raw: &[u8],
    expected: &[u8],
    checksum: &str,
    global_quake: bool,
    jma: bool,
    kma: bool,
    shake_alert: bool,
    jma_plum: bool,
    jma_wolfx_cancel: bool,
) -> io::Result<Vec<u8>> {
    if raw.len() > 1024 * 1024 {
        return Err(invalid("回放报文校验失败"));
    }
    if hash(raw) != checksum {
        return Err(invalid("回放报文校验失败"));
    }
    let Ok(document) = serde_json::from_slice::<&RawValue>(raw) else {
        // Same bytes, already SHA-checked: preserve the exact old Dart syntax
        // or noncanonical-json behavior on this explicitly named path.
        return Ok(br#"{"projection":"legacySyntax"}"#.to_vec());
    };
    let classified = serde_json::from_str::<Fields>(document.get()).ok();
    let payload = classified
        .as_ref()
        .and_then(|fields| fields.get("sourcePayload"))
        .and_then(|payload| serde_json::from_str::<Fields>(payload.get()).ok());
    let nonempty_payload = payload.as_ref().is_some_and(|fields| !fields.is_empty());
    let ordinary_jma = !jma
        || payload.as_ref().is_some_and(|fields| {
            ["isTraining", "isPLUM"]
                .into_iter()
                .all(|key| fields.get(key).is_some_and(|value| value.get() == "false"))
        });
    let ordinary_whews_plum = !jma_plum
        || (classified.as_ref().is_some_and(|fields| {
            [
                ("source", "\"jmaEew\""), ("origin", "3"), ("isEew", "true"),
                ("isAssumption", "true"), ("isCanceled", "false"), ("isJmaLpgm", "false"),
                ("rawEvent", "null"),
            ].into_iter().all(|(key, expected)| fields.get(key).is_some_and(|value| value.get() == expected))
        }) && payload.as_ref().is_some_and(|fields| {
            [("isPLUM", "true"), ("isTraining", "false"), ("cancel", "false")]
                .into_iter().all(|(key, expected)| fields.get(key).is_some_and(|value| value.get() == expected))
        }));
    let wolfx_cancel_snapshot = !jma_wolfx_cancel
        || (classified.as_ref().is_some_and(|fields| {
            [
                ("source", "\"jmaEew\""), ("origin", "0"), ("isEew", "true"),
                ("isAssumption", "false"), ("isCanceled", "true"), ("isJmaLpgm", "false"),
                ("rawEvent", "null"),
            ].into_iter().all(|(key, expected)| fields.get(key).is_some_and(|value| value.get() == expected))
        }) && payload.as_ref().is_some_and(|fields| {
            !fields.contains_key("isPLUM")
                && [("isAssumption", "false"), ("isTraining", "false"), ("isCancel", "true")]
                    .into_iter().all(|(key, expected)| fields.get(key).is_some_and(|value| value.get() == expected))
        }));
    if !nonempty_payload || !ordinary_jma || !ordinary_whews_plum || !wolfx_cancel_snapshot {
        // The historical ZIP importer requires meaningful original data,
        // unlike the local saved report projector.
        return Ok(format!(r#"{{"projection":"compatibility","report":{document}}}"#).into_bytes());
    }
    project_with_schema(raw, expected, global_quake, jma || jma_plum || jma_wolfx_cancel, kma, shake_alert)
        .map_err(|_| invalid("回放报文与索引不一致"))
}

/// Optional topology for the additional report families, not a capability to
/// read archive paths. Callers supply bounded bytes and immutable identities.
pub(super) fn project_imported_expanded(
    raw: &[u8],
    expected: &[u8],
    checksum: &str,
) -> io::Result<Vec<u8>> {
    if raw.len() > 1024 * 1024 || hash(raw) != checksum {
        return Err(invalid("回放报文校验失败"));
    }
    let Ok(document) = serde_json::from_slice::<&RawValue>(raw) else {
        return Ok(br#"{"projection":"legacySyntax"}"#.to_vec());
    };
    let projected = serde_json::from_str::<Fields>(document.get())
        .ok()
        .filter(|fields| fields.get("sourcePayload")
            .and_then(|payload| serde_json::from_str::<Fields>(payload.get()).ok())
            .is_some_and(|payload| !payload.is_empty()))
        .and_then(|fields| ordinary_schema(&fields, false, false, false, false, true, false));
    let Some((kind, summary, dto)) = projected else {
        return Ok(format!(r#"{{"projection":"compatibility","report":{document}}}"#).into_bytes());
    };
    if hash(summary.as_bytes()).as_bytes() != expected {
        return Err(invalid("回放报文与索引不一致"));
    }
    Ok(format!(r#"{{"projection":"{kind}","report":{dto}}}"#).into_bytes())
}

/// Saved official LPGM observations may have no original sourcePayload.
/// Only the local already checksummed binder may use this typed route; ZIP
/// still requires its existing separate original-payload policy.
pub(super) fn project_saved_lpgm(raw: &[u8], expected: &[u8]) -> io::Result<Vec<u8>> {
    let document: &RawValue =
        serde_json::from_slice(raw).map_err(|_| invalid("Invalid saved report JSON"))?;
    let typed = serde_json::from_str::<Fields>(document.get()).ok()
        .and_then(|fields| ordinary_schema(&fields, false, false, false, false, false, true));
    let Some((kind, summary, dto)) = typed else {
        return Ok(format!(r#"{{"projection":"compatibility","report":{document}}}"#).into_bytes());
    };
    if hash(summary.as_bytes()).as_bytes() != expected {
        return Err(invalid("Saved report summary mismatch"));
    }
    Ok(format!(r#"{{"projection":"{kind}","report":{dto}}}"#).into_bytes())
}

/// Typed observation ZIP rows still need meaningful original wire content;
/// never synthesize a sourcePayload for official standalone observations.
pub(super) fn project_imported_lpgm(
    raw: &[u8],
    expected: &[u8],
    checksum: &str,
) -> io::Result<Vec<u8>> {
    if raw.len() > 1024 * 1024 || hash(raw) != checksum {
        return Err(invalid("回放报文校验失败"));
    }
    let Ok(document) = serde_json::from_slice::<&RawValue>(raw) else {
        return Ok(br#"{"projection":"legacySyntax"}"#.to_vec());
    };
    let has_wire = serde_json::from_str::<Fields>(document.get())
        .ok()
        .and_then(|fields| fields.get("sourcePayload").copied())
        .and_then(|payload| serde_json::from_str::<Fields>(payload.get()).ok())
        .is_some_and(|payload| !payload.is_empty());
    if !has_wire {
        return Ok(format!(r#"{{"projection":"compatibility","report":{document}}}"#).into_bytes());
    }
    project_saved_lpgm(raw, expected).map_err(|_| invalid("回放报文与索引不一致"))
}

/// The local retained-file owner has already checked the original bytes.
/// Unlike ZIP original admission, an empty sourcePayload object is a valid
/// local saved DTO. Do not apply ZIP's size or nonempty-payload gate here.
pub(super) fn project_saved_expanded(raw: &[u8], expected: &[u8]) -> io::Result<Vec<u8>> {
    let document: &RawValue =
        serde_json::from_slice(raw).map_err(|_| invalid("Invalid saved report JSON"))?;
    let projected = serde_json::from_str::<Fields>(document.get())
        .ok()
        // JMA/GQ retain their separate legacy flags and dispatch here never
        // enables them implicitly.
        .filter(|fields| fields.get("source")
            .and_then(|source| serde_json::from_str::<String>(source.get()).ok())
            .is_some_and(|source| matches!(source.as_str(),
                "fjEew" | "cqEew" | "scEew" | "sasmex" | "kmaEew" | "sa")))
        .and_then(|fields| ordinary_schema(&fields, false, false, false, false, true, false));
    let Some((kind, summary, dto)) = projected else {
        return Ok(format!(r#"{{"projection":"compatibility","report":{document}}}"#).into_bytes());
    };
    if hash(summary.as_bytes()).as_bytes() != expected {
        return Err(invalid("Saved report summary mismatch"));
    }
    Ok(format!(r#"{{"projection":"{kind}","report":{dto}}}"#).into_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_typed_lpgm_retains_regions_periods_and_nullable_origin_payload() {
        // Structural control: source official XML is retained separately.
        let saved = include_bytes!("../../../test/fixtures/jma_plum_20261106/whews_saved_report_05.json");
        let mut raw: serde_json::Value = serde_json::from_slice(saved).unwrap();
        for (key, value) in [
            ("source", serde_json::json!("jmaLpgm")), ("origin", 7.into()),
            ("isEew", false.into()), ("isJmaLpgm", true.into()),
            ("isAssumption", false.into()), ("sourcePayload", serde_json::Value::Null),
        ] { raw[key] = value; }
        raw["jmaLpgmBulletin"] = serde_json::json!({
            "eventId": "typed-lpgm", "serial": 1, "infoType": "発表", "headline": "",
            "maxInt": "5強", "maxLgInt": 3, "lgCategory": "4",
            "originTime": "2026-11-06T19:40:42.000Z", "reportTime": null,
            "publishedAt":"2026-11-06T20:40:42.000Z",
            "hypocenter": "", "latitude": null, "longitude": null, "depthKm": 5.0,
            "magnitude": 5.1, "detailUrl": "", "regions": [
                {"name":"釧路","code":"112","maxLgInt":3,"maxInt":"5強"}
            ], "stations": [
                {"name":"釧路","code":"001","intensity":"5強","lgInt":3,"sva":5.1,
                 "lgIntPerPeriod":[{"band":1,"value":1.0}],
                 "svaPerPeriod":[{"band":7,"value":3.5}],"prefecture":"北海道","area":"釧路"}
            ]
        });
        let bytes = serde_json::to_vec(&raw).unwrap();
        let fields: Fields = serde_json::from_slice(&bytes).unwrap();
        let (_, summary, _) = ordinary_schema(&fields, false, false, false, false, false, true).unwrap();
        let envelope: serde_json::Value = serde_json::from_slice(
            &project_saved_lpgm(&bytes, hash(summary.as_bytes()).as_bytes()).unwrap()).unwrap();
        assert_eq!(envelope["projection"], "jma-lpgm-v1");
        assert_eq!(envelope["report"], raw);
        assert!(project_saved_lpgm(&bytes, b"invalid-signature").is_err());
        // Absent wire is legal for the existing local official model only.
        let compat: serde_json::Value = serde_json::from_slice(
            &project_imported_lpgm(&bytes, b"", &hash(&bytes)).unwrap()).unwrap();
        assert_eq!(compat["projection"], "compatibility");
        let mut attached = raw.clone();
        attached["source"] = "jmaEew".into();
        attached["origin"] = 3.into();
        attached["isEew"] = true.into();
        attached["isJmaLpgm"] = false.into();
        attached["sourcePayload"] = serde_json::json!({"isPLUM":true,"isTraining":false});
        let attached_bytes = serde_json::to_vec(&attached).unwrap();
        let attached_fields: Fields = serde_json::from_slice(&attached_bytes).unwrap();
        let (_, attached_summary, _) =
            ordinary_schema(&attached_fields, false, false, false, false, false, true).unwrap();
        let yes: serde_json::Value = serde_json::from_slice(
            &project_imported_lpgm(&attached_bytes, hash(attached_summary.as_bytes()).as_bytes(), &hash(&attached_bytes)).unwrap()).unwrap();
        assert_eq!(yes["projection"], "jma-lpgm-v1");
        assert_eq!(yes["report"]["isAssumption"], true);
        assert_eq!(yes["report"]["jmaLpgmBulletin"], attached["jmaLpgmBulletin"]);
        raw["jmaLpgmBulletin"]["stations"][0]["svaPerPeriod"][0]["value"] = "not-canonical".into();
        let incompatible = serde_json::to_vec(&raw).unwrap();
        let envelope: serde_json::Value =
            serde_json::from_slice(&project_saved_lpgm(&incompatible, b"").unwrap()).unwrap();
        assert_eq!(envelope["projection"], "compatibility");
    }

    #[test]
    fn regional_and_sasmex_report_admission_preserves_original_wire() {
        // Derived topology controls built on the actual saved report layout;
        // no claim that this is an original regional or SASMEX archive.
        let captured = include_bytes!("../../../test/fixtures/jma_plum_20261106/whews_saved_report_05.json");
        let ordinary_jma: serde_json::Value = serde_json::from_slice(captured).unwrap();
        for (source, expected_kind) in [
            ("fjEew", "cn-regional-eew-v1"),
            ("cqEew", "cn-regional-eew-v1"),
            ("scEew", "cn-regional-eew-v1"),
            ("sasmex", "sasmex-eew-v1"),
            ("kmaEew", "kma-eew-expanded-v1"),
            ("sa", "shakealert-eew-expanded-v1"),
        ] {
            let mut raw = ordinary_jma.clone();
            raw["source"] = source.into();
            raw["isAssumption"] = false.into();
            raw["isJmaLpgm"] = false.into();
            raw["sourcePayload"] = serde_json::json!({"original": {"station": ["\u{5730}\u{9707}", 0]}});
            if source == "sasmex" {
                raw["timeZone"] = 0.into();
                raw["useSourceTimeForExpiry"] = true.into();
            }
            if matches!(source, "kmaEew" | "sa") {
                raw["origin"] = 3.into();
                raw["isCanceled"] = true.into();
                if source == "kmaEew" {
                    raw["kmaEewProduct"] = "rapidReport".into();
                }
            }
            let bytes = serde_json::to_vec(&raw).unwrap();
            let fields: Fields = serde_json::from_slice(&bytes).unwrap();
            let (_, summary, _) = ordinary_schema(&fields, false, false, false, false, true, false).unwrap();
            let dto: serde_json::Value = serde_json::from_slice(
                &project_imported_expanded(&bytes, hash(summary.as_bytes()).as_bytes(), &hash(&bytes)).unwrap()).unwrap();
            assert_eq!(dto["projection"], expected_kind);
            assert_eq!(dto["report"], raw);
            assert!(project_imported_expanded(&bytes, b"incorrect", &hash(&bytes)).is_err());
            assert!(project_imported_expanded(&bytes, hash(summary.as_bytes()).as_bytes(), "wrong").is_err());
            assert!(ordinary(&fields, false, false, false, false).is_none());
            let local = project_saved_expanded(&bytes, hash(summary.as_bytes()).as_bytes()).unwrap();
            let local: serde_json::Value = serde_json::from_slice(&local).unwrap();
            assert_eq!(local["projection"], expected_kind);
            assert_eq!(local["report"], raw);
            raw["sourcePayload"] = serde_json::json!({});
            let empty = serde_json::to_vec(&raw).unwrap();
            let local: serde_json::Value = serde_json::from_slice(
                &project_saved_expanded(&empty, hash(summary.as_bytes()).as_bytes()).unwrap()).unwrap();
            assert_eq!(local["projection"], expected_kind);
            assert_eq!(local["report"]["sourcePayload"], serde_json::json!({}));
        }
        let mut no_payload = ordinary_jma;
        no_payload["source"] = "scEew".into();
        no_payload["sourcePayload"] = serde_json::json!({});
        let bytes = serde_json::to_vec(&no_payload).unwrap();
        let dto: serde_json::Value = serde_json::from_slice(
            &project_imported_expanded(&bytes, b"", &hash(&bytes)).unwrap()).unwrap();
        assert_eq!(dto["projection"], "compatibility");
    }
    #[test]
    fn old_jma_plum_wire_sets_canonical_assumption_without_altering_the_wire() {
        let old =
            include_bytes!("../../../test/fixtures/jma_plum_20261106/whews_saved_report_05.json");
        let fields: Fields = serde_json::from_slice(old).unwrap();
        let (_, summary, body) = ordinary(&fields, false, true, false, false).unwrap();
        let canonical: serde_json::Value = serde_json::from_str(&summary).unwrap();
        let dto: serde_json::Value = serde_json::from_str(&body).unwrap();
        assert_eq!(canonical["isAssumption"], true);
        assert_eq!(canonical["sourcePayload"], serde_json::Value::Null);
        assert_eq!(dto["sourcePayload"]["isPLUM"], true);
        assert_eq!(dto["originTime"], "2026-11-06T19:40:42.000");
        let old_summary = summary.replace("\"isAssumption\":true", "\"isAssumption\":false");
        assert_eq!(
            project(old, hash(old_summary.as_bytes()).as_bytes(), false, true)
                .unwrap_err()
                .to_string(),
            "Saved report summary mismatch"
        );
        let expanded = project_imported_expanded(old,
            hash(summary.as_bytes()).as_bytes(), &hash(old)).unwrap();
        let expanded: serde_json::Value = serde_json::from_slice(&expanded).unwrap();
        assert_eq!(expanded["projection"], "jma-eew-expanded-v1");
        assert_eq!(expanded["report"]["isAssumption"], true);
        assert_eq!(expanded["report"]["sourcePayload"]["isPLUM"], true);
        assert!(project_imported_expanded(old, hash(old_summary.as_bytes()).as_bytes(), &hash(old)).is_err());
        let verified = project(old, hash(summary.as_bytes()).as_bytes(), false, true).unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&verified).unwrap()["projection"],
            "jma-eew-v1"
        );
        let old_binder = project(old, hash(summary.as_bytes()).as_bytes(), false, false).unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&old_binder).unwrap()["projection"],
            "compatibility"
        );
        let mut bulletin = serde_json::from_slice::<serde_json::Value>(old).unwrap();
        bulletin["isJmaLpgm"] = true.into();
        bulletin["jmaLpgmBulletin"] = serde_json::json!({"unvalidated": "typed bulletin"});
        let other = project(&serde_json::to_vec(&bulletin).unwrap(), b"", true, true).unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&other).unwrap()["projection"],
            "compatibility"
        );
    }
}
