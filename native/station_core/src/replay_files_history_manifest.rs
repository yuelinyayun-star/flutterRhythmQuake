use super::{hash, invalid};
use serde_json::value::RawValue;
use std::{collections::HashMap, io};

type Fields<'a> = HashMap<&'a str, &'a RawValue>;
const FORMAT: &str = "rhythmquake-history-snapshot-v1";
fn field<'a>(fields: &Fields<'a>, name: &str) -> io::Result<&'a str> {
    fields
        .get(name)
        .map(|x| x.get())
        .ok_or_else(|| invalid("Missing history manifest field"))
}
fn json<'a, T: serde::Deserialize<'a>>(input: &'a str) -> io::Result<T> {
    serde_json::from_str(input).map_err(|_| invalid("Invalid history folder manifest"))
}
fn quoted(value: &str) -> io::Result<String> {
    serde_json::to_string(value).map_err(io::Error::other)
}

/// Build the stable on-disk frames-v1 record. Preserve encoded report DTOs
/// byte for byte: JSON sorting or numeric spelling must not change the digest.
pub(super) fn encode(key: &str, input: &[u8]) -> io::Result<(String, Vec<u8>)> {
    let packet: Fields =
        serde_json::from_slice(input).map_err(|_| invalid("Invalid history manifest input"))?;
    let group: Fields = json(field(&packet, "group")?)?;
    let event = field(&group, "eventId")?;
    let first = field(&group, "firstArrivedAt")?;
    let reports = field(&group, "reports")?;
    json::<String>(event)?;
    json::<String>(first)?;
    let rows: Vec<Fields> = json(reports)?;
    let keys = field(&packet, "frameKeys")?;
    json::<Vec<String>>(keys)?;
    let payloads = field(&packet, "payloads")?;
    check_payloads(&rows, payloads)?;
    let ended = group
        .get("captureEndedAt")
        .map(|t| format!(",\"captureEndedAt\":{}", t.get()))
        .unwrap_or_default();
    let group = format!("\"eventId\":{event},\"firstArrivedAt\":{first},\"reports\":{reports}{ended},\"stationFrameKeys\":{keys},\"stationArchiveKeys\":[]");
    let body = format!("{{{group},\"stationFileLayout\":\"frames-v1\"}}");
    let digest = hash(body.as_bytes());
    let snapshot_key = quoted(&format!("flutter.{key}"))?;
    let name = quoted(key)?;
    let body = quoted(&body)?;
    let document = format!("{{\"key\":{name},\"value\":{body},\"snapshot\":{{\"format\":\"{FORMAT}\",\"presentationVersion\":1,\"folderVersion\":1,\"key\":{snapshot_key},\"recordDigest\":\"{digest}\",\"group\":{{{group},\"stationLegacyFrameKeys\":[],\"stationFileLayout\":\"frames-v1\"}},\"payloads\":{payloads}}}}}");
    Ok((digest, document.into_bytes()))
}

fn check_payloads(rows: &[Fields<'_>], payloads: &str) -> io::Result<()> {
    for payload in json::<Vec<Fields>>(payloads)? {
        let index = json::<usize>(field(&payload, "index")?)
            .map_err(|_| invalid("Invalid saved history report index"))?;
        if index >= rows.len() {
            return Err(invalid("Invalid saved history report index"));
        }
        json::<String>(field(&payload, "signature")?)?;
        json::<bool>(field(&payload, "notEmpty")?)?;
        if rows[index]
            .get("sourcePayload")
            .is_some_and(|x| x.get() != "null")
        {
            return Err(invalid("Saved history summary differs"));
        }
    }
    Ok(())
}

/// Decode the v1 frame manifest envelope. Older record flavors remain subject
/// to the original recovery rules; this function is called only for v1 folders.
pub(super) fn decode_snapshot(key: &str, data: &[u8]) -> io::Result<Vec<u8>> {
    let snapshot: Fields =
        serde_json::from_slice(data).map_err(|_| invalid("Invalid saved history snapshot"))?;
    if json::<String>(field(&snapshot, "format")?)? != FORMAT
        || json::<u64>(field(&snapshot, "presentationVersion")?)? != 1
        || json::<String>(field(&snapshot, "key")?)? != format!("flutter.{key}")
    {
        return Err(invalid("Invalid saved history snapshot"));
    }
    let group: Fields = json(field(&snapshot, "group")?)?;
    let rows: Vec<Fields> = json(field(&group, "reports")?)?;
    check_payloads(&rows, field(&snapshot, "payloads")?)?;
    let checksum = json::<String>(field(&snapshot, "recordDigest")?)?;
    super::valid_digest(&checksum).map_err(|_| invalid("Invalid saved history digest"))?;
    // Return the already decoded/checked transport document without
    // rewriting DTOs or altering legacy field spelling.
    Ok(data.to_vec())
}

/// Open the complete local record in Rust. Old/refreshed presentation headers
/// are passed unchanged for the existing typed migration path; no Dart JSON
/// projection is required to decide whether this is a current manifest.
pub(super) fn read_snapshot(key: &str, disk: &[u8]) -> io::Result<Option<Vec<u8>>> {
    let fields: Fields =
        serde_json::from_slice(disk).map_err(|_| invalid("Invalid replay record"))?;
    let actual: String = json(
        fields
            .get("key")
            .ok_or_else(|| invalid("Missing replay key"))?
            .get(),
    )
    .map_err(|_| invalid("Invalid replay key"))?;
    if actual != key {
        return Err(invalid("History key mismatch"));
    }
    let Some(value) = fields.get("snapshot") else {
        return Ok(None);
    };
    let raw = value.get();
    if raw == "null" {
        return Ok(None);
    }
    if let Ok(map) = json::<Fields>(raw) {
        if map
            .get("format")
            .is_some_and(|v| json::<String>(v.get()).ok().as_deref() == Some(FORMAT))
            && map.get("folderVersion").is_some_and(|v| v.get() == "1")
            && map
                .get("presentationVersion")
                .is_some_and(|v| v.get() == "1")
        {
            return decode_snapshot(key, raw.as_bytes()).map(Some);
        }
    }
    Ok(Some(raw.as_bytes().to_vec()))
}
