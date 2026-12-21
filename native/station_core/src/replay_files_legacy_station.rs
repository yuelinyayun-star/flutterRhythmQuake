use super::invalid;
use base64::{engine::general_purpose::STANDARD, Engine};
use flate2::read::MultiGzDecoder;
use serde_json::{value::RawValue, Value};
use std::{
    borrow::Cow,
    collections::HashMap,
    io::{self, Read},
};

const PREFIX: &str = "rq-gzip-json-v1:";
const TABLE: &str = "station-json-table-v1";
pub(crate) type Fields<'a> = HashMap<String, &'a RawValue>;

/// The old standalone frame format is migrated by the same native file
/// owner; the old station graph table remains a separately named route.
pub(super) fn standalone(prefix: &str, text: &[u8]) -> io::Result<Option<(String, Vec<u8>)>> {
    let decoded = envelope(text)?;
    let fields = fields(&decoded)?;
    if is_table(&fields) {
        return Ok(None);
    }
    frame(prefix, &fields).map(Some)
}

pub(crate) fn frame(prefix: &str, fields: &Fields<'_>) -> io::Result<(String, Vec<u8>)> {
    let bad_frame = || invalid("Invalid station history frame");
    let timestamp = fields
        .get("receivedAt")
        .and_then(|v| serde_json::from_str::<String>(v.get()).ok())
        .ok_or_else(bad_frame)?;
    let instant = receipt(&timestamp).ok_or_else(bad_frame)?;
    frame_with_instant(prefix, fields, instant)
}

pub(crate) fn frame_with_instant(
    prefix: &str, fields: &Fields<'_>, instant: i64,
) -> io::Result<(String, Vec<u8>)> {
    let bad_frame = || invalid("Invalid station history frame");
    let canonical = crate::unified_event_policy::iso_utc(instant);
    let snapshot = fields.get("snapshot").ok_or_else(bad_frame)?.get();
    let observed: Value = serde_json::from_str(snapshot).map_err(|_| bad_frame())?;
    if !observed.is_object() {
        return Err(bad_frame());
    }
    let kind = observed["kind"].as_str().unwrap_or("");
    if !["nied", "snet", "kma", "cwa", "seisjs", "palert", "lpgm"].contains(&kind)
        || !observed[if kind == "lpgm" {
            "topStations"
        } else {
            "stations"
        }]
        .is_array()
    {
        return Err(invalid("Invalid station history snapshot"));
    }
    check_detection(&observed["detection"])?;
    let payload = fields
        .get("originalJson")
        .map(|v| v.get())
        .filter(|v| *v != "null");
    if payload.is_some_and(|v| serde_json::from_str::<Fields>(v).is_err()) {
        return Err(bad_frame());
    }
    // Existing standalone records were written with JsonUtf8Encoder; preserving
    // their raw snapshot/original lexemes retains stable immutable frame bytes.
    let raw_payload = payload
        .map(|v| format!(",\"originalJson\":{v}"))
        .unwrap_or_default();
    let document =
        format!("{{\"receivedAt\":\"{canonical}\",\"snapshot\":{snapshot}{raw_payload}}}");
    Ok((
        format!("{prefix}_station_{kind}_{instant}"),
        document.into_bytes(),
    ))
}

pub(super) fn envelope(text: &[u8]) -> io::Result<Cow<'_, [u8]>> {
    let text = std::str::from_utf8(text).map_err(|_| invalid("Invalid legacy station JSON"))?;
    let Some(base64) = text.strip_prefix(PREFIX) else {
        return Ok(Cow::Borrowed(text.as_bytes()));
    };
    let compressed = STANDARD
        .decode(base64.trim())
        .map_err(|_| invalid("Invalid legacy station base64"))?;
    let mut bytes = Vec::new();
    MultiGzDecoder::new(compressed.as_slice())
        .take(super::LIMIT as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid("Invalid legacy station compression"))?;
    if bytes.len() > super::LIMIT {
        return Err(invalid("Station archive too large"));
    }
    Ok(Cow::Owned(bytes))
}

pub(super) fn fields(decoded: &[u8]) -> io::Result<Fields<'_>> {
    serde_json::from_slice(decoded).map_err(|_| invalid("Invalid legacy station JSON"))
}

pub(super) fn is_table(fields: &Fields<'_>) -> bool {
    fields
        .get("format")
        .and_then(|v| serde_json::from_str::<String>(v.get()).ok())
        .as_deref()
        == Some(TABLE)
}

pub(crate) fn receipt(input: &str) -> Option<i64> {
    let a = input.as_bytes();
    if a.get(4) != Some(&b'-')
        || a.get(7) != Some(&b'-')
        || !matches!(a.get(10), Some(b'T' | b' '))
        || a.get(13) != Some(&b':')
        || a.get(16) != Some(&b':')
    {
        return None;
    }
    let tail = input.get(19..)?;
    let zone_index = tail.find(['Z', 'z', '+', '-'])?;
    let (fraction, zone) = tail.split_at(zone_index);
    if !fraction.is_empty()
        && !fraction
            .strip_prefix('.')
            .is_some_and(|f| !f.is_empty() && f.bytes().all(|b| b.is_ascii_digit()))
    {
        return None;
    }
    let shift = if matches!(zone, "Z" | "z") {
        0
    } else {
        let digit = |s: &str| {
            s.bytes()
                .all(|b| b.is_ascii_digit())
                .then(|| s.parse::<i64>().ok())
                .flatten()
        };
        let hour = digit(zone.get(1..3)?)?;
        let minute = match zone.len() {
            3 => 0,
            5 => digit(zone.get(3..5)?)?,
            6 if zone.as_bytes()[3] == b':' => digit(zone.get(4..6)?)?,
            _ => return None,
        };
        (hour * 60 + minute) * 60 * 1_000_000 * if zone.starts_with('-') { -1 } else { 1 }
    };
    Some(crate::unified_event_policy::wall(input)? - shift)
}

fn check_detection(d: &Value) -> io::Result<()> {
    if d.is_null() {
        return Ok(());
    }
    let ints = |v: &Value, fields: &[&str]| fields.iter().all(|k| v[*k].is_i64() || v[*k].is_u64());
    if !matches!(
        d["stage"].as_str(),
        Some("idle" | "weak" | "detected" | "strong")
    ) || !ints(
        d,
        &["weakCount", "detectedCount", "strongCount", "maxShindo"],
    ) || !d["gridCells"].is_object()
        || !d["detectedStations"].is_array()
    {
        return Err(invalid("Invalid station detection snapshot"));
    }
    for cell in d["gridCells"].as_object().unwrap().values() {
        if !cell["lat"].is_number()
            || !cell["lng"].is_number()
            || !cell["shindo"].is_number()
            || !ints(cell, &["level"])
        {
            return Err(invalid("Invalid station detection cell"));
        }
    }
    for station in d["detectedStations"].as_array().unwrap() {
        if !["code", "prefecture", "detectReason"]
            .iter()
            .all(|k| station[*k].is_string())
            || !ints(station, &["level", "jmaShindo", "detectState"])
        {
            return Err(invalid("Invalid detected station entry"));
        }
    }
    Ok(())
}
