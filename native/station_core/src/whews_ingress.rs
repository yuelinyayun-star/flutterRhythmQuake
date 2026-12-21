//! WHEWS wire identity and bounded insertion-order replay suppression.
//! The existing service orders/dispatches tsunami snapshots separately and
//! supplies its existing JMA tsunami key. No auth, networking or UI here.
use serde_json::Value;
use std::{
    collections::{HashSet, VecDeque},
    ffi::c_void,
    ptr, slice, str,
};

const MAX_SEEN: usize = 1024;

fn trim(s: &str) -> &str {
    // Dart String.trim includes Unicode whitespace and BOM.
    s.trim_matches(|c: char| c.is_whitespace() || c == '\u{feff}')
}

fn text(v: &Value) -> &str {
    v.as_str().unwrap_or("")
}

fn first<'a>(v: &'a Value, names: &[&str]) -> &'a str {
    names
        .iter()
        .find_map(|&name| v[name].as_str())
        .unwrap_or("")
}

fn key(v: &Value) -> Option<String> {
    if v.get("existingJmaTsunamiKey").is_some() {
        return v["existingJmaTsunamiKey"].as_str().map(str::to_owned);
    }
    let source = trim(text(&v["source"])).to_lowercase().replace('-', "_");
    if source.is_empty() {
        return None;
    }
    let data = &v["Data"];
    let cancel = if source == "jma_eew" {
        if v["cancel"] == true {
            "|cancel=true"
        } else {
            "|cancel=false"
        }
    } else {
        ""
    };
    let md5 = trim(text(&v["md5"]));
    if !md5.is_empty() {
        return Some(format!("{source}|{md5}{cancel}"));
    }
    if !data.is_object() {
        return None;
    }
    let id = trim(first(data, &["id", "eventId", "EventID", "ID"]));
    if id.is_empty() {
        return None;
    }
    let seq = first(
        data,
        &["updates", "serial", "Serial", "ReportNum", "reportNumber"],
    );
    let time = first(
        data,
        &["updateTime", "createTime", "reportTime", "ReportTime"],
    );
    Some(format!("{source}|{id}|{seq}|{time}{cancel}"))
}

// CAT/CWA snapshot candidates are parsed into the existing host DTO before
// applying report sequence/clock priority. This does not mutate ingress FIFO.
fn prefer_snapshot_report(value: &Value) -> Option<bool> {
    let previous = value.get("previous")?.as_object()?;
    let next = value.get("next")?.as_object()?;
    let event = previous.get("id")?.as_str()?;
    let same_event = !event.is_empty() && next.get("id")?.as_str()? == event;
    let clock = |map: &serde_json::Map<String, Value>| map.get("time").and_then(Value::as_i64);
    let number = |map: &serde_json::Map<String, Value>| map.get("number").and_then(Value::as_i64);
    if same_event {
        if let Some(old) = number(previous) {
            match number(next) {
                Some(new) if new != old => return Some(new > old),
                None => return Some(false),
                _ => {}
            }
        }
    }
    // At equal clocks or when neither clock exists the last row wins.
    Some(match (clock(next), clock(previous)) {
        (Some(a), Some(b)) => a >= b,
        (None, Some(_)) => false,
        _ => true,
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_tsunami_snapshot_prefer(bytes: *const u8, len: usize) -> u32 {
    if bytes.is_null() || len > isize::MAX as usize {
        return 2;
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    serde_json::from_slice(input)
        .ok()
        .and_then(|value| prefer_snapshot_report(&value))
        .map(u32::from)
        .unwrap_or(2)
}

struct SnapshotRow {
    index: usize,
    source: String,
    key: Option<String>,
    report: Value,
    data_map: bool,
    numbered_preferred: bool,
    nmefc: Value,
    international_clock: Value,
}

#[derive(Default)]
struct PendingSnapshot {
    selected: Vec<SnapshotRow>,
    marks: Vec<String>,
}

impl PendingSnapshot {
    fn add(&mut self, frame: &Value) -> Option<()> {
        let source = frame.get("group")?.as_str()?;
        let row = SnapshotRow {
            source: source.into(),
            index: frame["index"].as_u64()?.try_into().ok()?,
            key: key(&frame["wire"]),
            report: frame["report"].clone(),
            data_map: frame["dataMap"].as_bool()?,
            numbered_preferred: frame["numberedPreferred"].as_bool()?,
            nmefc: frame["nativeNmefc"].clone(),
            international_clock: frame["nativeInternationalClock"].clone(),
        };
        if let Some(mark) = &row.key {
            self.marks.push(mark.clone());
        }
        let Some(pos) = self.selected.iter().position(|old| old.source == source) else {
            self.selected.push(row);
            return Some(());
        };
        let current = &self.selected[pos];
        let prefer = if matches!(source, "cat_tsunami" | "cwa_tsunami") {
            if row.numbered_preferred && current.data_map && row.data_map {
                // The legacy parser aborts the batch if either maps-based
                // DTO throws during pairwise comparison, not on first sight.
                prefer_snapshot_report(
                    &serde_json::json!({"previous": current.report, "next": row.report}),
                )?
            } else {
                match (row.report["time"].as_i64(), current.report["time"].as_i64()) {
                    (Some(a), Some(b)) => a >= b,
                    (None, Some(_)) => false,
                    _ => true,
                }
            }
        } else if source == "tsunami" && row.nmefc.is_object() {
            if row.nmefc["exact"] == true && row.data_map && current.data_map {
                crate::jma_tsunami::whews_nmefc_snapshot_prefers(
                    &current.nmefc["payload"],
                    &row.nmefc["payload"],
                )
            } else {
                match (
                    row.nmefc["clockUs"].as_i64(),
                    current.nmefc["clockUs"].as_i64(),
                ) {
                    (Some(a), Some(b)) => a >= b,
                    (None, Some(_)) => false,
                    _ => true,
                }
            }
        } else if matches!(source, "ptwc" | "ntwc" | "incois")
            && row.international_clock.is_object()
        {
            match (
                row.international_clock["clockUs"].as_i64(),
                current.international_clock["clockUs"].as_i64(),
            ) {
                (Some(a), Some(b)) => a >= b,
                (None, Some(_)) => false,
                _ => true,
            }
        } else {
            frame["legacyWinner"].as_bool()?
        };
        if prefer {
            self.selected[pos] = row;
        }
        Some(())
    }
}

#[derive(Default)]
struct InternationalDetail {
    latest: Value,
    revision: u64,
    pending: Option<u64>,
}

impl InternationalDetail {
    fn execute(&mut self, command: &Value, source: DetailSource) -> Value {
        use serde_json::json;
        match command["op"].as_str() {
            Some("routePolicyVersion") if matches!(source, DetailSource::Incois) => {
                json!({"version":1})
            }
            Some("authorizeRoute") if matches!(source, DetailSource::Incois) => {
                let path = command["path"].as_str().unwrap_or_default();
                json!({"allowed":command["host"] == "tsunami.incois.gov.in"
                    && path.starts_with("/itews/DSSProducts/OPR/")
                    && path.ends_with(".json")
                    && command["segments"].as_array().is_some_and(|s| s.iter().any(|p| p == "NTWC"))})
            }
            Some("offer") => {
                let incoming = &command["report"];
                let nmefc = matches!(source, DetailSource::Nmefc);
                let current = if nmefc && !self.latest.is_null() {
                    crate::jma_tsunami::execute(&json!({
                        "op":"nmefcAccept","previous":self.latest,"incoming":incoming,
                    }))["accepted"] == true
                } else if nmefc {
                    true
                } else {
                    crate::jma_tsunami::execute(&json!({
                        "op":"noaaIsCurrent","previous":self.latest,"incoming":incoming,
                    }))["current"] == true
                };
                if !incoming.is_object() || !current {
                    return json!({"admitted":false});
                }
                self.latest = incoming.clone();
                self.revision = self.revision.wrapping_add(1);
                self.pending = None;
                let active = matches!(
                    incoming["grade"].as_str(),
                    Some("watch" | "warning" | "majorWarning")
                );
                let information = incoming["bulletinLevel"]
                    .as_str()
                    .is_some_and(|level| level.eq_ignore_ascii_case("information"));
                let until = information
                    .then(|| command["issuedUs"].as_i64())
                    .flatten()
                    .map(|issued| {
                        command["expiresUs"]
                            .as_i64()
                            .filter(|expiry| *expiry > issued)
                            .unwrap_or_else(|| issued.saturating_add(10_800_000_000))
                    });
                let now = command["nowUs"].as_i64().unwrap_or(0);
                let visible = match until {
                    Some(deadline) => deadline > now,
                    None => active && (!nmefc || command["expiresUs"].as_i64().is_none_or(|expiry| expiry > now)),
                };
                if !visible || command["jsonUrl"].as_str().is_none_or(str::is_empty) {
                    return json!({"admitted":true});
                }
                self.pending = Some(self.revision);
                json!({"admitted":true,"ticket":self.revision,"timeoutMs":10_000})
            }
            Some("complete") => {
                if self.pending.is_none() || self.pending != command["ticket"].as_u64() {
                    return json!({"publish":false});
                }
                self.pending = None;
                let raw = command["raw"].as_object();
                let bulletin = command["bulletin"].as_object();
                if raw.is_none() && bulletin.is_none() {
                    return json!({"publish":false});
                }
                let mut official = raw.cloned().unwrap_or_default();
                if let Some(bulletin) = bulletin {
                    official.extend(bulletin.clone());
                }
                let areas = command["areas"]
                    .as_array()
                    .filter(|areas| !areas.is_empty());
                json!({"publish":true,"officialDetail":official,"areas":areas})
            }
            _ => json!({"error":"Unknown international detail operation"}),
        }
    }
}

#[derive(Default)]
pub struct Ingress {
    keys: HashSet<String>,
    order: VecDeque<String>,
    pending: PendingSnapshot,
    jma_selected: HashSet<usize>,
    jma_report: Vec<u8>,
    ptwc_detail: InternationalDetail,
    ntwc_detail: InternationalDetail,
    incois_detail: InternationalDetail,
    nmefc_detail: InternationalDetail,
}

impl Ingress {
    fn remember(&mut self, key: String) -> bool {
        if !self.keys.insert(key.clone()) {
            return false;
        }
        self.order.push_back(key);
        if self.order.len() > MAX_SEEN {
            self.keys.remove(&self.order.pop_front().unwrap());
        }
        true
    }

    fn observe(&mut self, frame: &Value) -> bool {
        // Unkeyed rows pass through every time just as in the old source.
        key(frame).is_none_or(|key| self.remember(key))
    }
}

#[no_mangle]
pub extern "C" fn rq_whews_nmefc_snapshot_version() -> u32 {
    1
}

#[no_mangle]
pub extern "C" fn rq_whews_int_snapshot_version() -> u32 {
    1
}

#[no_mangle]
pub extern "C" fn rq_whews_ingress_open() -> *mut Ingress {
    Box::into_raw(Box::new(Ingress::default()))
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_ingress_apply(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    seen_only: u32,
) -> u32 {
    // SAFETY: the creating isolate owns this state and lends the input for a
    // single synchronous call. No Dart pointers are retained.
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return 2;
    };
    if seen_only == 2 {
        owner.pending = PendingSnapshot::default();
        owner.jma_selected.clear();
        return 1;
    }
    if bytes.is_null() || len > isize::MAX as usize {
        return 2;
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    if seen_only == 1 {
        return match str::from_utf8(input) {
            Ok(key) => u32::from(owner.keys.contains(key)),
            Err(_) => 2,
        };
    }
    let Ok(frame) = serde_json::from_slice::<Value>(input) else {
        return 2;
    };
    if seen_only == 3 {
        return if owner.pending.add(&frame).is_some() {
            1
        } else {
            2
        };
    }
    if seen_only != 0 {
        return 2;
    }
    u32::from(owner.observe(&frame))
}

// The batch's JMA rows still take effect incrementally, not at finish.
// An unselected row must mark immediately and may suppress a later selected
// identical row, preserving the old exact-duplicate-in-one-snapshot result.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_snapshot_prepare(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
) -> u32 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return 2;
    };
    if bytes.is_null() || len > isize::MAX as usize {
        return 2;
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(frames) = serde_json::from_slice::<Value>(input) else {
        return 2;
    };
    if !frames.is_array() {
        return 2;
    }
    let selected = crate::jma_tsunami::execute(&serde_json::json!({
        "op": "snapshot",
        "frames": frames
    }));
    owner.jma_selected = selected["indices"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|id| id.as_u64()?.try_into().ok())
        .collect();
    1
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_snapshot_visit(
    handle: *mut Ingress,
    index: usize,
    bytes: *const u8,
    len: usize,
) -> u32 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return 2;
    };
    if bytes.is_null() || len > isize::MAX as usize {
        return 2;
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(frame) = serde_json::from_slice::<Value>(input) else {
        return 2;
    };
    let output = crate::jma_tsunami::execute(&serde_json::json!({
        "op": "frameKey",
        "frame": frame,
    }));
    let unseen = output["key"]
        .as_str()
        .is_none_or(|key| owner.remember(key.into()));
    u32::from(unseen && owner.jma_selected.contains(&index))
}

fn jma_pick(data: &Value, aliases: &[&'static str]) -> Option<&'static str> {
    aliases.iter().copied().find(|key| !data[*key].is_null())
}
fn jma_units(data: &Value, aliases: &[&'static str]) -> Option<Vec<u16>> {
    data[jma_pick(data, aliases)?]
        .as_array()?
        .iter()
        .map(|unit| u16::try_from(unit.as_u64()?).ok())
        .collect()
}
pub(crate) fn projected_number(data: &Value, aliases: &[&'static str]) -> Option<f64> {
    jma_units(data, aliases).and_then(|units| {
        let value = String::from_utf16_lossy(&units);
        match trim(&value) {
            "Infinity" | "+Infinity" => Some(f64::INFINITY),
            "-Infinity" => Some(f64::NEG_INFINITY),
            "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
            number
                if number
                    .bytes()
                    .all(|b| matches!(b, b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-')) =>
            {
                number.parse::<f64>().ok()
            }
            _ => None,
        }
    })
}
fn jma_number(data: &Value, aliases: &[&'static str], default: f64) -> f64 {
    projected_number(data, aliases).unwrap_or(default)
}
fn jma_decimal(value: f64) -> Value {
    use serde_json::json;
    if value.is_nan() {
        json!("NaN")
    } else if value == f64::INFINITY {
        json!("Infinity")
    } else if value == f64::NEG_INFINITY {
        json!("-Infinity")
    } else {
        json!(value)
    }
}

pub(crate) fn jma_investigating(text: &str) -> bool {
    matches!(
        trim(text).to_lowercase().as_str(),
        "" | "-" | "不明" | "不詳" | "調査中" | "调查中" | "震度調査中" | "震度调查中" | "unknown"
    )
}

pub(crate) fn jma_shindo(source: Option<Vec<u16>>) -> (Vec<u16>, &'static str) {
    let Some(source) = source else {
        return (vec![45], "gray");
    };
    let text = String::from_utf16_lossy(&source);
    let trimmed = trim(&text);
    let unknown = jma_investigating(trimmed);
    let cleaned = trimmed
        .replace(['強', '强', '＋'], "+")
        .replace(['弱', '−'], "-")
        .replace('級', "");
    let ascii = match trimmed {
        "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" => Some(trimmed),
        _ => match cleaned.as_str() {
            "5-" | "5+" | "6-" | "6+" => Some(cleaned.as_str()),
            _ if unknown => Some("-"),
            _ => None,
        },
    };
    let class = match ascii.unwrap_or("") {
        "7" => "purple",
        "6+" => "dark-red",
        "6" | "6-" => "red",
        "5+" => "dark-orange",
        "5" | "5-" => "orange",
        "4" => "yellow",
        "3" => "green",
        "2" => "blue",
        "1" => "gray",
        _ => "dark-gray",
    };
    (
        ascii
            .map(|value| value.encode_utf16().collect())
            .unwrap_or(source),
        class,
    )
}

fn project_jma_report(data: &Value) -> Value {
    use serde_json::json;
    if data["isTraining"] == true {
        return json!({"kind":"training"});
    }
    let explicit = &data["isCancel"];
    let canceled = explicit == true || (explicit.is_null() && data["cancel"] == true);
    let origin_time_key = jma_pick(data, &["OriginTime", "shockTime", "originTime"]);
    let report_time_key = jma_pick(
        data,
        &[
            "ReportTime",
            "reportTime",
            "updateTime",
            "createTime",
            "AnnouncedTime",
        ],
    );
    let mut sequence: Vec<u16> = "第".encode_utf16().collect();
    sequence.extend(jma_units(data, &["updates", "serial"]).unwrap_or_else(|| vec![49]));
    sequence.extend("報".encode_utf16());
    let mut title: Vec<u16> = "緊急地震速報（".encode_utf16().collect();
    let mut depth = -1.0;
    let mut depth_text = String::new();
    let mut lat = Value::Null;
    let mut lng = Value::Null;
    let is_warn;
    let is_final;
    let (id, class, intensity, hypo) = if canceled {
        title.extend("キャンセル）".encode_utf16());
        is_warn = false;
        is_final = false;
        (
            jma_units(data, &["EventID", "id", "eventId"]).unwrap_or_default(),
            "dark-gray",
            "なし".encode_utf16().collect::<Vec<u16>>(),
            "取り消されました".encode_utf16().collect::<Vec<u16>>(),
        )
    } else {
        let info = jma_pick(data, &["infoTypeName"]);
        let shindo = jma_pick(data, &["MaxIntensity", "epiIntensity", "jmaShindo"]);
        // Preserve the old dynamic String casts in the order they ran.
        for field in [info, shindo, origin_time_key].into_iter().flatten() {
            if data["strings"][field] != true {
                return json!({"kind":"invalidString","field":field});
            }
        }
        let info_units = jma_units(data, &["infoTypeName"]).unwrap_or_default();
        let info_text = String::from_utf16_lossy(&info_units);
        is_warn = if data["isWarn"].is_null() {
            info_text.contains("警報")
        } else {
            data["isWarn"] == true
        };
        if info_units.is_empty() {
            title.extend(if is_warn { "警報" } else { "予報" }.encode_utf16());
        } else {
            title.extend(info_units);
        }
        title.extend("）".encode_utf16());
        is_final = data["isFinal"] == true || (data["isFinal"].is_null() && data["final"] == true);
        if is_final {
            sequence.extend("（最終）".encode_utf16());
        }
        depth = jma_number(data, &["Depth", "depth", "depthKm"], -1.0);
        if depth.is_nan() || depth == f64::INFINITY {
            return json!({
                "kind":"invalidDepth",
                "depth":jma_decimal(depth),
                "timeZone":9,
                "originTimeKey":origin_time_key,
                "reportTimeKey":report_time_key
            });
        }
        depth_text = if depth < 0.0 {
            String::new()
        } else if depth == 0.0 {
            "深さ: ごく浅い".into()
        } else {
            format!("深さ: {}km", depth as i64)
        };
        lat = jma_decimal(jma_number(data, &["Latitude", "latitude", "lat"], 0.0));
        lng = jma_decimal(jma_number(data, &["Longitude", "longitude", "lng"], 0.0));
        let (intensity, class) = jma_shindo(jma_units(
            data,
            &["MaxIntensity", "epiIntensity", "jmaShindo"],
        ));
        (
            jma_units(data, &["eventId", "id"]).unwrap_or_default(),
            class,
            intensity,
            jma_units(data, &["Hypocenter", "placeName", "location"]).unwrap_or_default(),
        )
    };
    json!({
        "kind": if canceled { "cancel" } else { "ordinary" },
        "eventId": id,
        "reportNumText": sequence,
        "originTimeKey": origin_time_key,
        "reportTimeKey": report_time_key,
        "magnitude": jma_decimal(jma_number(data, &["Magunitude", "magnitude", "mag"], -1.0)),
        "depth": jma_decimal(depth),
        "depthText": depth_text,
        "lat": lat,
        "lng": lng,
        "isAssumption": data["isAssumption"] == true || data["isPLUM"] == true,
        "source":"jmaEew",
        "origin":3,
        "apiTypeLabel":"WHEWS",
        "isEew":true,
        "timeZone":9,
        "titleText":title,
        "useShindo":true,
        "maxIntensity":intensity,
        "className":class,
        "hypocenter":hypo,
        "isCanceled":canceled,
        "isWarn":is_warn,
        "isFinal":is_final
    })
}

unsafe fn project_jma_ffi(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
    full: bool,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    if !raw.is_object() {
        return ptr::null();
    }
    let mut projection = project_jma_report(&raw);
    if !full {
        // Preserve the previous cancellation-only ABI and its string DTO.
        match projection["kind"].as_str() {
            Some("cancel") => {
                for field in ["titleText", "maxIntensity", "hypocenter"] {
                    let units: Vec<u16> = projection[field]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|unit| unit.as_u64()?.try_into().ok())
                        .collect();
                    projection[field] = serde_json::json!(String::from_utf16_lossy(&units));
                }
            }
            Some("training") => {}
            _ => projection = serde_json::json!({"kind":"ordinary"}),
        }
    }
    let Ok(bytes) = serde_json::to_vec(&projection) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_cancel_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_jma_ffi(handle, bytes, len, size, false) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_jma_ffi(handle, bytes, len, size, true) }
}

/// # Safety
/// Uses the same handle, bytes, and borrowed-result contract as JMA projection.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_report_clock_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_clock_ffi(handle, bytes, len, size, |raw| {
        if !raw.is_object() {
            return None;
        }
        let mut dto = project_jma_report(raw);
        if matches!(dto["kind"].as_str(), Some("ordinary" | "cancel" | "invalidDepth")) {
            let zone = dto["timeZone"].as_i64()? * 60;
            let parse = |slot: &str| dto[slot].as_str()
                .and_then(|key| generic_clock::typed_wire(raw, key, zone))
                .unwrap_or(Value::Null);
            let origin = parse("originTimeKey");
            let report = parse("reportTimeKey");
            dto["originTime"] = origin;
            dto["reportTime"] = report;
        }
        Some(dto)
    }) }
}

unsafe fn project_clock_ffi(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
    project: impl FnOnce(&Value) -> Option<Value>,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Some(dto) = serde_json::from_slice(input).ok().and_then(|raw| project(&raw)) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe { size.write(owner.jma_report.len()); }
    owner.jma_report.as_ptr()
}

fn eew_clock_projection(raw: &Value, mut dto: Value) -> Value {
    let Some(zone) = dto["timeZone"].as_i64().map(|h| h * 60) else { return dto };
    if matches!(dto["kind"].as_str(), Some("invalidString" | "invalidUpdates")) {
        return dto;
    }
    let select = |single: &str, ordered: &str| {
        if let Some(key) = dto[single].as_str() {
            return generic_clock::typed_wire(raw, key, zone).unwrap_or(Value::Null);
        }
        dto[ordered].as_array().into_iter().flatten().filter_map(Value::as_str)
            .find_map(|key| generic_clock::typed_wire(raw, key, zone))
            .unwrap_or(Value::Null)
    };
    let origin = select("originTimeKey", "originKeys");
    let report = select("reportTimeKey", "reportKeys");
    dto["originTime"] = origin;
    dto["reportTime"] = report;
    dto
}

/// # Safety
/// Uses the same borrowed-input and owner-result contract as the original projection.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_kma_report_clock_v1(
    handle: *mut Ingress, bytes: *const u8, len: usize, size: *mut usize,
) -> *const u8 {
    unsafe {
        project_clock_ffi(handle, bytes, len, size, |raw| {
            raw.is_object().then(|| eew_clock_projection(raw, project_kma_report(raw)))
        })
    }
}

/// # Safety
/// Uses the same borrowed-input and owner-result contract as the original projection.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_cwa_report_clock_v1(
    handle: *mut Ingress, bytes: *const u8, len: usize, size: *mut usize,
) -> *const u8 {
    unsafe {
        project_clock_ffi(handle, bytes, len, size, |raw| {
            raw.is_object().then(|| eew_clock_projection(raw, project_cwa_report(raw)))
        })
    }
}

/// # Safety
/// Uses the same borrowed-input and owner-result contract as the original projection.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_cea_report_clock_v1(
    handle: *mut Ingress, bytes: *const u8, len: usize, size: *mut usize,
) -> *const u8 {
    unsafe {
        project_clock_ffi(handle, bytes, len, size, |raw| {
            raw.is_object().then(|| eew_clock_projection(raw, project_cea_report(raw)))
        })
    }
}

/// # Safety
/// Uses the same borrowed-input and owner-result contract as the original projection.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_sa_report_clock_v1(
    handle: *mut Ingress, bytes: *const u8, len: usize, size: *mut usize,
) -> *const u8 {
    unsafe {
        project_clock_ffi(handle, bytes, len, size, |raw| {
            raw.is_object().then(|| eew_clock_projection(raw, project_sa_report(raw)))
        })
    }
}

#[path = "whews_ingress/nied_station.rs"]
mod nied_station;

/// # Safety
/// The WHEWS ingress owns the returned JSON until its next projection or close.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_nied_station_projection_v1(
    handle: *mut Ingress, bytes: *const u8, len: usize, size: *mut usize,
) -> *const u8 {
    unsafe { project_clock_ffi(handle, bytes, len, size, |raw| Some(nied_station::project(raw, false))) }
}

/// # Safety
/// The WHEWS ingress owns the returned JSON until its next projection or close.
#[no_mangle]
pub unsafe extern "C" fn rq_whews_kma_station_projection_v1(
    handle: *mut Ingress, bytes: *const u8, len: usize, size: *mut usize,
) -> *const u8 {
    unsafe { project_clock_ffi(handle, bytes, len, size, |raw| Some(nied_station::project(raw, true))) }
}

pub(crate) fn trim_utf16(units: &[u16]) -> &[u16] {
    let space = |unit| {
        unit == 0xfeff || char::from_u32(u32::from(unit)).is_some_and(|ch| ch.is_whitespace())
    };
    let start = units
        .iter()
        .position(|&unit| !space(unit))
        .unwrap_or(units.len());
    let rest = &units[start..];
    let end = rest
        .iter()
        .rposition(|&unit| !space(unit))
        .map_or(0, |i| i + 1);
    &rest[..end]
}

pub(crate) fn reported_whews_intensity(units: &[u16]) -> Option<f64> {
    let text = String::from_utf16_lossy(trim_utf16(units));
    let numeric = if text
        .bytes()
        .all(|b| matches!(b, b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-'))
    {
        text.parse::<f64>().ok()
    } else {
        None
    };
    if numeric.is_some() {
        return numeric.filter(|value| value.is_finite() && (0.0..=12.0).contains(value));
    }
    let uppercase = text.to_uppercase();
    let roman = trim(uppercase.strip_prefix("MMI").unwrap_or(&uppercase));
    let value = match roman {
        "I" | "Ⅰ" => 1,
        "II" | "Ⅱ" => 2,
        "III" | "Ⅲ" => 3,
        "IV" | "Ⅳ" => 4,
        "V" | "Ⅴ" => 5,
        "VI" | "Ⅵ" => 6,
        "VII" | "Ⅶ" => 7,
        "VIII" | "Ⅷ" => 8,
        "IX" | "Ⅸ" => 9,
        "X" | "Ⅹ" => 10,
        "XI" | "Ⅺ" => 11,
        "XII" | "Ⅻ" => 12,
        _ => return None,
    };
    Some(value as f64)
}

fn whews_positive_report_number(data: &Value, require_integral: bool) -> Result<i64, &'static str> {
    let Some(key) = jma_pick(data, &["updates", "serial"]) else {
        return Ok(1);
    };
    let Some(units) = jma_units(data, &[key]) else {
        return Ok(1);
    };
    let raw = String::from_utf16_lossy(trim_utf16(&units));
    let number = match data["numberTypes"][key].as_str() {
        Some("int") => raw.parse::<i64>().ok(),
        Some("double") => {
            let value = raw.parse::<f64>().ok();
            if !require_integral && value.is_some_and(|value| !value.is_finite()) {
                return Err(key);
            }
            value
                .filter(|value| value.is_finite() && (!require_integral || value.fract() == 0.0))
                .map(|value| value as i64)
        }
        Some("string") => {
            let digits = raw.strip_prefix('+').unwrap_or(&raw);
            if let Some(hex) = digits
                .strip_prefix("0x")
                .or_else(|| digits.strip_prefix("0X"))
            {
                u64::from_str_radix(hex, 16).ok().map(|n| n as i64)
            } else {
                raw.parse::<i64>().ok()
            }
        }
        _ => None,
    };
    Ok(number.filter(|value| *value > 0).unwrap_or(1))
}

fn first_whews_intensity(data: &Value, max_key: Option<&'static str>) -> Option<f64> {
    [
        max_key,
        Some("epiIntensity"),
        Some("maxMMI"),
        Some("maxMmi"),
        Some("maxMmiLabel"),
        Some("intensity"),
    ]
    .into_iter()
    .flatten()
    .find_map(|key| reported_whews_intensity(&jma_units(data, &[key])?))
}

pub(crate) fn whews_intensity_class(intensity: Option<f64>) -> &'static str {
    match intensity.map(f64::round).map(|level| level as u8) {
        Some(10..) => "purple",
        Some(9) => "red",
        Some(8) => "dark-orange",
        Some(7) => "orange",
        Some(6) => "yellow",
        Some(5) => "green",
        Some(4) => "blue",
        Some(3) => "sky-blue",
        Some(2) => "gray",
        Some(1) => "dark-gray",
        _ => "gray",
    }
}

pub(crate) fn reported_kma_areas(wire: &Value) -> Vec<Vec<u16>> {
    let mut seen = HashSet::new();
    wire
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let units: Vec<u16> = row
                .as_array()?
                .iter()
                .map(|unit| u16::try_from(unit.as_u64()?).ok())
                .collect::<Option<_>>()?;
            let trimmed = trim_utf16(&units);
            if trimmed.is_empty()
                || trimmed == [45]
                || trimmed == [0x2014]
                || !seen.insert(trimmed.to_vec())
            {
                None
            } else {
                Some(trimmed.to_vec())
            }
        })
        .collect()
}

fn project_kma_report(data: &Value) -> Value {
    use serde_json::json;
    let max_key = jma_pick(data, &["maxIntensity", "epiIntensity", "maxMmi"]);
    let intensity = first_whews_intensity(data, max_key);
    let label = jma_pick(data, &["maxMmiLabel"])
        .or(max_key)
        .or(jma_pick(data, &["maxMmi"]))
        .and_then(|key| jma_units(data, &[key]))
        .map(|units| trim_utf16(&units).to_vec())
        .filter(|units| {
            !units.is_empty() && intensity.is_some() && reported_whews_intensity(units) == intensity
        });
    let class = whews_intensity_class(intensity);
    let origin_keys = [
        "shockTime",
        jma_pick(data, &["originTime", "shockTime"]).unwrap_or("shockTime"),
    ];
    let report_keys = [
        "createTime",
        jma_pick(data, &["reportTime", "updateTime", "createTime"]).unwrap_or("reportTime"),
        "updateTime",
    ];
    let depth = jma_number(data, &["depth", "depthKm"], -1.0);
    let lat = projected_number(data, &["latitude", "lat"]);
    let lng = projected_number(data, &["longitude", "lng"]);
    let map_valid = matches!((lat,lng), (Some(a),Some(b)) if a.is_finite() && b.is_finite()
        && (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b)
        && (a != 0.0 || b != 0.0));
    let fallback = jma_units(data, &["location", "placeName"]).unwrap_or_default();
    let localized = jma_units(data, &["placename_zh"])
        .map(|units| trim_utf16(&units).to_vec())
        .filter(|units| !units.is_empty());
    let should_map = localized.is_none() && map_valid;
    let hypocenter = localized.unwrap_or_else(|| {
        if !map_valid
            && trim_utf16(&fallback)
                .iter()
                .copied()
                .eq("韩国附近".encode_utf16())
        {
            "未知".encode_utf16().collect()
        } else {
            fallback
        }
    });
    if depth.is_nan() || depth == f64::INFINITY {
        return json!({"kind":"invalidDepth","depth":jma_decimal(depth),"timeZone":8,
            "originKeys":origin_keys,"reportKeys":report_keys,"hypocenter":hypocenter,
            "mapLocation":should_map,"lat":jma_decimal(lat.unwrap_or(0.0)),
            "lng":jma_decimal(lng.unwrap_or(0.0))});
    }
    let areas = reported_kma_areas(&data["areas"]);
    json!({
        "kind":"ordinary",
        "source":"kmaEew",
        "origin":3,
        "isEew":true,
        "timeZone":8,
        "apiTypeLabel":"WHEWS",
        "eventId":jma_units(data, &["eventId","id"]).unwrap_or_default(),
        "titleText":"韩国气象厅地震预警",
        "reportNumText":format!("第{}報", whews_positive_report_number(data, true).unwrap_or(1)),
        "useShindo":false,
        "isWarn":data["isWarn"].as_bool().unwrap_or_else(|| intensity.is_some_and(|value| value >= 6.5)),
        "originKeys":origin_keys,
        "reportKeys":report_keys,
        "className":class,
        "reportedLabel":label,
        "intensity":intensity,
        "hypocenter":hypocenter,
        "mapLocation":should_map,
        "magnitude":jma_decimal(jma_number(data,&["magnitude","mag"],-1.0)),
        "depth":jma_decimal(depth),
        "depthText":if depth < 0.0 { String::new() } else { format!("深度: {}km",depth as i64) },
        "lat":jma_decimal(lat.unwrap_or(0.0)),
        "lng":jma_decimal(lng.unwrap_or(0.0)),
        "areas":areas,
        "isCanceled":false,
        "isFinal":false,
        "isAssumption":false
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_kma_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    if !raw.is_object() {
        return ptr::null();
    }
    let Ok(bytes) = serde_json::to_vec(&project_kma_report(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

pub(crate) fn project_kma_fe_location(data: &Value) -> Option<Vec<u16>> {
    let lat = data["latitude"].as_f64()?;
    let lng = data["longitude"].as_f64()?;
    if !(-90.0..=90.0).contains(&lat)
        || !(-180.0..=180.0).contains(&lng)
        || (lat == 0.0 && lng == 0.0)
    {
        return Some(jma_units(data, &["fallback"]).unwrap_or_default());
    }
    let detail_ready = data["nativeDetailReady"].as_bool()?;
    let mut text = if !detail_ready {
        // A host-supplied custom resolver is an existing test/asset-loading
        // capability, not permission to substitute native detailed regions.
        jma_units(data, &["customDetail"]).filter(|units| !units.is_empty())
    } else {
        None
    };
    if text.is_none() {
        text = crate::epicenter_regions::kma_fe_name(lat, lng, detail_ready)
            .map(|name| name.encode_utf16().collect());
    }
    Some(match text {
        Some(mut units) => {
            units.extend("附近".encode_utf16());
            units
        }
        None => jma_units(data, &["fallback"]).unwrap_or_default(),
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_kma_fe_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Some(output) = project_kma_fe_location(&raw) else {
        return ptr::null();
    };
    let Ok(bytes) = serde_json::to_vec(&output) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn project_cwa_report(data: &Value) -> Value {
    use serde_json::json;
    let origin_key = jma_pick(data, &["OriginTime", "originTime", "shockTime"]);
    let report_key = jma_pick(
        data,
        &[
            "ReportTime",
            "reportTime",
            "updateTime",
            "createTime",
            "shockTime",
        ],
    );
    if let Some(field) = origin_key {
        if data["strings"][field] != true {
            return json!({"kind":"invalidString","field":field});
        }
    }
    let trimmed = |aliases: &[&'static str]| {
        jma_units(data, aliases)
            .map(|units| trim_utf16(&units).to_vec())
            .filter(|units| !units.is_empty())
    };
    let shindo = trimmed(&["MaxIntensity", "jmaShindo", "epiIntensity", "maxIntensity"]);
    let cancel_label = shindo
        .as_ref()
        .is_some_and(|units| units.iter().copied().eq("Cancel".encode_utf16()));
    let canceled = cancel_label || data["isCancel"] == true || data["cancel"] == true;
    let (mut intensity, mut color) = jma_shindo(shindo);
    let warn = matches!(
        color,
        "orange" | "dark-orange" | "red" | "dark-red" | "purple"
    );
    // Cancellation changes this DTO's labels, but the existing warn flag
    // was calculated independently from the original intensity.
    let (title, location, area) = if canceled {
        intensity = "なし".encode_utf16().collect();
        color = "dark-gray";
        (
            "中央氣象署 地震預警（キャンセル）",
            "取り消されました".encode_utf16().collect(),
            "none",
        )
    } else {
        (
            "中央氣象署 地震預警",
            trimmed(&["HypoCenter", "Hypocenter", "placeName", "location"]).unwrap_or_default(),
            data["warnAreaType"].as_str().unwrap_or("none"),
        )
    };
    let depth = jma_number(data, &["Depth", "depth", "depthKm"], -1.0);
    if depth.is_nan() || depth == f64::INFINITY {
        return json!({
            "kind":"invalidDepth", "depth":jma_decimal(depth), "timeZone":8,
            "originTimeKey":origin_key, "reportTimeKey":report_key
        });
    }
    let mut sequence: Vec<u16> = "第".encode_utf16().collect();
    sequence.extend(jma_units(data, &["updates", "serial"]).unwrap_or_else(|| vec![49]));
    sequence.extend("報".encode_utf16());
    json!({
        "kind":"normal", "source":"cwaEew", "origin":3, "isEew":true,
        "timeZone":8, "apiTypeLabel":"WHEWS",
        "eventId":trimmed(&["EventID","ID","eventId","id"]).unwrap_or_default(),
        "titleText":title, "reportNumText":sequence, "useShindo":true,
        "maxIntensity":intensity, "className":color, "hypocenter":location,
        "originTimeKey":origin_key, "reportTimeKey":report_key,
        "magnitude":jma_decimal(jma_number(data,&["Magunitude","magnitude","mag"],-1.0)),
        "depth":jma_decimal(depth),
        "depthText":if depth < 0.0 { String::new() } else { format!("深度: {}km",depth as i64) },
        "lat":projected_number(data,&["Latitude","latitude","lat"]).map(jma_decimal),
        "lng":projected_number(data,&["Longitude","longitude","lng"]).map(jma_decimal),
        "warnAreaType":area, "isWarn":warn,
        "isFinal":data["isFinal"] == true || data["final"] == true,
        "isCanceled":canceled, "isAssumption":false
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cwa_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    if !raw.is_object() {
        return ptr::null();
    }
    let Ok(bytes) = serde_json::to_vec(&project_cwa_report(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn project_cea_report(data: &Value) -> Value {
    use serde_json::json;
    let intensity = first_whews_intensity(data, jma_pick(data, &["maxIntensity", "epiIntensity"]));
    let origin_key = jma_pick(data, &["OriginTime", "originTime", "shockTime"]);
    if let Some(field) = origin_key {
        if data["strings"][field] != true {
            return json!({"kind":"invalidString","field":field});
        }
    }
    let depth = jma_number(data, &["Depth", "depth", "depthKm"], -1.0);
    if depth.is_nan() || depth == f64::INFINITY {
        return json!({
            "kind":"invalidDepth", "depth":jma_decimal(depth), "timeZone":8,
            "originTimeKey":origin_key
        });
    }
    let mut sequence: Vec<u16> = "第".encode_utf16().collect();
    sequence.extend(jma_units(data, &["updates", "serial"]).unwrap_or_else(|| vec![49]));
    sequence.extend("報".encode_utf16());
    json!({
        "kind":"normal", "source":"ceaEew", "origin":3, "isEew":true,
        "timeZone":8, "apiTypeLabel":"WHEWS",
        "eventId":jma_units(data,&["EventID","eventId","id"]).unwrap_or_default(),
        "titleText":"中国地震预警网地震预警", "reportNumText":sequence, "useShindo":false,
        "intensity":intensity, "className":whews_intensity_class(intensity),
        "hypocenter":jma_units(data,&["HypoCenter","Hypocenter","location","placeName"]).unwrap_or_default(),
        "originTimeKey":origin_key,
        "magnitude":jma_decimal(jma_number(data,&["Magnitude","Magunitude","magnitude","mag"],-1.0)),
        "depth":jma_decimal(depth),
        "depthText":if depth < 0.0 { String::new() } else { format!("深度: {}km",depth as i64) },
        "lat":jma_decimal(jma_number(data,&["Latitude","latitude","lat"],0.0)),
        "lng":jma_decimal(jma_number(data,&["Longitude","longitude","lng"],0.0)),
        "isWarn":intensity.is_some_and(|value| value >= 6.5),
        "isFinal":data["isFinal"] == true,
        "isCanceled":false, "isAssumption":false
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cea_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    if !raw.is_object() {
        return ptr::null();
    }
    let Ok(bytes) = serde_json::to_vec(&project_cea_report(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn project_sa_report(data: &Value) -> Value {
    use serde_json::json;
    let intensity = first_whews_intensity(
        data,
        jma_pick(data, &["maxIntensity", "epiIntensity", "maxMmi"]),
    );
    let report_number = match whews_positive_report_number(data, false) {
        Ok(number) => number,
        Err(field) => return json!({"kind":"invalidUpdates","field":field}),
    };
    let origin_key = jma_pick(data, &["originTime", "shockTime"]);
    let report_key = jma_pick(data, &["reportTime", "updateTime", "createTime"]);
    if let Some(field) = origin_key {
        if data["strings"][field] != true {
            return json!({"kind":"invalidString","field":field});
        }
    }
    let depth = jma_number(data, &["depth", "depthKm"], -1.0);
    if depth.is_nan() || depth == f64::INFINITY {
        return json!({
            "kind":"invalidDepth", "depth":jma_decimal(depth), "timeZone":8,
            "originTimeKey":origin_key, "reportTimeKey":report_key
        });
    }
    json!({
        "kind":"normal", "source":"sa", "origin":3, "isEew":true,
        "timeZone":8, "apiTypeLabel":"WHEWS",
        "eventId":jma_units(data,&["eventId","id"]).unwrap_or_default(),
        "titleText":"ShakeAlert Earthquake Early Warning",
        "reportNumText":format!("第{report_number}報").encode_utf16().collect::<Vec<_>>(),
        "useShindo":false,
        "intensity":intensity, "className":whews_intensity_class(intensity),
        "hypocenter":jma_units(data,&["location","placeName"]).unwrap_or_default(),
        "originTimeKey":origin_key, "reportTimeKey":report_key,
        "magnitude":jma_decimal(jma_number(data,&["magnitude","mag"],-1.0)),
        "depth":jma_decimal(depth),
        "depthText":if depth < 0.0 { String::new() } else { format!("深度: {}km",depth as i64) },
        "lat":jma_decimal(jma_number(data,&["latitude","lat"],0.0)),
        "lng":jma_decimal(jma_number(data,&["longitude","lng"],0.0)),
        "isWarn":intensity.is_some_and(|value| value >= 6.5),
        "isFinal":false, "isCanceled":false, "isAssumption":false
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_sa_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    if !raw.is_object() {
        return ptr::null();
    }
    let Ok(bytes) = serde_json::to_vec(&project_sa_report(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn bulletin_text(data: &Value, aliases: &[&'static str]) -> Option<Vec<u16>> {
    jma_units(data, aliases).map(|units| trim_utf16(&units).to_vec())
}
fn bulletin_first(values: &[Vec<u16>]) -> Vec<u16> {
    values
        .iter()
        .find(|s| !s.is_empty())
        .cloned()
        .unwrap_or_default()
}
fn bulletin_height(units: &[u16]) -> Option<f64> {
    let text = String::from_utf16(units).ok()?;
    let mut end = text.bytes().take_while(u8::is_ascii_digit).count();
    if end == 0 {
        return None;
    }
    if text.as_bytes().get(end) == Some(&b'.') {
        end += 1;
        let fraction = text[end..].bytes().take_while(u8::is_ascii_digit).count();
        if fraction == 0 {
            return None;
        }
        end += fraction;
    }
    let unit = text[end..]
        .trim_start_matches(|c: char| {
            matches!(c,
        '\u{0009}'..='\u{000d}' | ' ' | '\u{00a0}' | '\u{1680}'
        | '\u{2000}'..='\u{200a}' | '\u{2028}' | '\u{2029}' | '\u{202f}'
        | '\u{205f}' | '\u{3000}' | '\u{feff}')
        })
        .to_ascii_lowercase();
    let value = text[..end].parse::<f64>().ok()?;
    match unit.as_str() {
        "cm" | "公分" | "厘米" => Some(value / 100.0),
        "m" | "米" => Some(value),
        _ => None,
    }
}
fn project_international_bulletin(data: &Value, source: &str) -> Value {
    use serde_json::json;
    let text = |key: &'static str| bulletin_text(data, &[key]).unwrap_or_default();
    let number = |key: &'static str| projected_number(data, &[key]).map(jma_decimal);
    let level = text("level");
    let normalized = String::from_utf16_lossy(&level).to_lowercase();
    let (grade, class) = if normalized.contains("warning") || normalized.contains("alert") {
        ("warning", "red")
    } else if normalized.contains("advisory") || normalized.contains("watch") {
        ("watch", "yellow")
    } else {
        ("none", "gray")
    };
    let title = bulletin_first(&[
        text("headline"),
        level.clone(),
        "Tsunami Information".encode_utf16().collect(),
    ]);
    let title_text = bulletin_first(&[text("description"), text("instruction"), title.clone()]);
    let report = String::from_utf16_lossy(&text("updates"));
    let (negative, digits) = report
        .strip_prefix('-')
        .map(|s| (true, s))
        .or_else(|| report.strip_prefix('+').map(|s| (false, s)))
        .unwrap_or((false, &report));
    let report_number = if let Some(hex) = digits
        .strip_prefix("0x")
        .or_else(|| digits.strip_prefix("0X"))
    {
        (!negative && hex.bytes().all(|byte| byte.is_ascii_hexdigit()))
            .then(|| u64::from_str_radix(hex, 16).ok().map(|v| v as i64))
            .flatten()
    } else {
        report.parse::<i64>().ok()
    }
    .filter(|&n| n > 0);
    let areas: Vec<_> = data["warningAreas"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|row| {
            let t = |key: &'static str| bulletin_text(row, &[key]);
            let color = String::from_utf16_lossy(&t("areaColor").unwrap_or_default());
            let area_grade = match color.as_str() {
                "紅色" | "红色" | "橙色" => "warning",
                "黃色" | "黄色" => "watch",
                "綠色" | "绿色" => "none",
                _ => grade,
            };
            let wave = t("waveHeight").unwrap_or_default();
            let mut description = t("areaDesc").unwrap_or_default();
            if !wave.is_empty() {
                if !description.is_empty() {
                    description.extend("；".encode_utf16());
                }
                description.extend("波高：".encode_utf16());
                description.extend(&wave);
            }
            json!({"name":t("areaName").unwrap_or_default(),"grade":area_grade,
            "height":bulletin_height(&wave).map(jma_decimal),"description":description,
            "arrivalTime":t("arrivalTime"),"condition":t("infoStatus")})
        })
        .collect();
    let observations: Vec<_> = data["stations"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|row| {
            let t = |key: &'static str| bulletin_text(row, &[key]).unwrap_or_default();
            let n = |key: &'static str| projected_number(row, &[key]).map(jma_decimal);
            let wave = t("waveHeight");
            json!({"stationId":t("stationId"),"stationName":t("stationName"),
            "condition":t("infoStatus"),"location":[],"time":t("arrivalTime"),
            "latitude":n("latitude"),"longitude":n("longitude"),
            "maxWaveHeight":wave,"maxWaveHeightMeters":bulletin_height(&wave).map(jma_decimal)})
        })
        .collect();
    json!({"source":source,"id":bulletin_text(data,&["id","eventId"]).unwrap_or_default(),
        "eventId":text("eventId"),"reportNumber":report_number,"timeZone":8,
        "reportTime":text("issueTime"),"originTime":text("shockTime"),"title":title,
        "titleText":title_text,"grade":grade,"className":class,"bulletinLevel":level,
        "expires":text("expires"),"epicenterLat":number("latitude"),"epicenterLng":number("longitude"),
        "magnitude":number("magnitude"),"depth":number("depth"),"epicenterName":text("placeName"),
        "htmlUrl":bulletin_first(&[text("bulletinUrl"),text("detailUrl"),text("capUrl")]),
        "earthquakeMapUrl":text("energyMapUrl"),"amplitudeMapUrl":text("travelTimeMapUrl"),
        "areas":areas,"observations":observations})
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_ptwc_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_international_bulletin_ffi(handle, bytes, len, size, "ptwc") }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_ntwc_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_international_bulletin_ffi(handle, bytes, len, size, "ntwc") }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_incois_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_international_bulletin_ffi(handle, bytes, len, size, "incois") }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cat_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_international_bulletin_ffi(handle, bytes, len, size, "cat") }
}
#[no_mangle]
pub unsafe extern "C" fn rq_whews_cwa_tsunami_report_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { project_international_bulletin_ffi(handle, bytes, len, size, "cwa") }
}
unsafe fn project_international_bulletin_ffi(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
    source: &str,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    if !raw.is_object() {
        return ptr::null();
    }
    let Ok(bytes) = serde_json::to_vec(&project_international_bulletin(&raw, source)) else {
        return ptr::null();
    };
    owner.jma_report = bytes;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_ptwc_detail_command(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { whews_international_detail_ffi(handle, bytes, len, size, DetailSource::Ptwc) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_ntwc_detail_command(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { whews_international_detail_ffi(handle, bytes, len, size, DetailSource::Ntwc) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_incois_detail_command(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { whews_international_detail_ffi(handle, bytes, len, size, DetailSource::Incois) }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_nmefc_detail_command(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    unsafe { whews_international_detail_ffi(handle, bytes, len, size, DetailSource::Nmefc) }
}

#[derive(Clone, Copy)]
enum DetailSource {
    Nmefc,
    Ptwc,
    Ntwc,
    Incois,
}

unsafe fn whews_international_detail_ffi(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
    source: DetailSource,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let state = match source {
        DetailSource::Ptwc => &mut owner.ptwc_detail,
        DetailSource::Ntwc => &mut owner.ntwc_detail,
        DetailSource::Incois => &mut owner.incois_detail,
        DetailSource::Nmefc => &mut owner.nmefc_detail,
    };
    let Ok(out) = serde_json::to_vec(&state.execute(&raw, source)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn project_weatheralarm(data: &Value) -> Value {
    use serde_json::json;
    let text = |fields: &[&'static str]| jma_units(data, fields).unwrap_or_default();
    let clocks = &data["clocks"];
    let received = data["receivedUs"].as_i64().unwrap_or(0);
    let now = data["nowUs"].as_i64().unwrap_or(received);
    let lifetime = data["lifetimeUs"].as_i64().unwrap_or(0);
    let expiry_fields = ["expires", "expireTime", "endTime"];
    let expiry = jma_pick(data, &expiry_fields).and_then(|key| clocks[key].as_i64());
    let until = expiry.unwrap_or_else(|| {
        clocks["effective"]
            .as_i64()
            .unwrap_or(received)
            .saturating_add(lifetime)
    });
    if until <= now {
        return json!({"visible":false});
    }
    json!({"visible":true,"source":"whews","id":text(&["id"]),
        "headline":text(&["headline","title"]),"effective":text(&["effective"]),
        "expires":text(&expiry_fields),"description":text(&["description"]),
        "type":text(&["type"]),"apiTypeLabel":"","receivedAtUtc":data["receivedAtUtc"],
        "latitude":projected_number(data,&["latitude"]).map(jma_decimal),
        "longitude":projected_number(data,&["longitude"]).map(jma_decimal)})
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_weatheralarm_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_weatheralarm(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

// Isolated copy of the current Dart zero-surface-distance maximum estimate.
// The older shared policy uses 0 for the first attenuation term instead.
pub(crate) fn whews_catalog_csis_zero_distance(magnitude: f64, depth: f64) -> i64 {
    let earth = 6371.0_f64;
    let a = earth - depth.max(10.0);
    let line = (a * a + earth * earth - 2.0 * a * earth).sqrt();
    let length = 10_f64.powf((magnitude - 3.821) / 1.86);
    let hypo = [line - 10.0 - length, -length, 0.2 * (line - 10.0), 0.0]
        .into_iter()
        .reduce(|a, b| if a > b { a } else { b })
        .unwrap_or(0.0);
    let cea = |distance: f64| {
        1.297 * magnitude - 4.368 * (distance + 15.0).ln() / std::f64::consts::LN_10 + 5.363
    };
    let strength = (cea(line) + cea(hypo)) / 2.0;
    if strength.is_nan() {
        12
    } else {
        strength.clamp(0.0, 12.0).round() as i64
    }
}

fn project_kma_catalog(data: &Value) -> Value {
    use serde_json::json;
    let review_key = jma_pick(data, &["reviewType", "infoTypeName"]);
    let review = review_key
        .and_then(|key| jma_units(data, &[key]))
        .map(|units| String::from_utf16_lossy(&units))
        .unwrap_or_default();
    let suffix = match review.as_str() {
        "reviewed" | "正式测定" => "正式测定",
        "automatic" | "自动测定" => "自动测定",
        _ => "",
    };
    let magnitude = jma_number(data, &["magnitude", "mag"], -1.0);
    let depth = jma_number(data, &["depth", "depthKm"], -1.0);
    let intensity_key = jma_pick(data, &["maxIntensity", "epiIntensity"]);
    let mut intensity = intensity_key
        .and_then(|key| jma_units(data, &[key]))
        .map(|units| trim_utf16(&units).to_vec())
        .unwrap_or_default();
    let level = if intensity.is_empty() {
        if magnitude <= 0.0 || depth < 0.0 {
            intensity = "-".encode_utf16().collect();
            None
        } else {
            let level = whews_catalog_csis_zero_distance(magnitude, depth);
            intensity = format!("{level}.0").encode_utf16().collect();
            Some(level as f64)
        }
    } else {
        // Old KMA catalog uses generic palette parsing, not the stricter
        // reported 0..12 range used by some other source families.
        intensity_key
            .and_then(|key| {
                data["numbers"][key]
                    .as_bool()
                    .filter(|value| *value)
                    .or_else(|| data["strings"][key].as_bool().filter(|value| *value))
                    .and_then(|_| projected_number(data, &[key]))
            })
            .or_else(|| reported_whews_intensity(&intensity))
    };
    if level.is_some_and(|v| !v.is_finite()) {
        return json!({"kind":"invalidIntensity","intensityLevel":level.map(jma_decimal)});
    }
    if let Some(key) = review_key {
        if data["strings"][key] != true {
            return json!({"kind":"invalidReview","field":key});
        }
    }
    let lat = projected_number(data, &["latitude", "lat"]);
    let lng = projected_number(data, &["longitude", "lng"]);
    let map = matches!((lat,lng), (Some(a),Some(b)) if
        (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b)
        && (a != 0.0 || b != 0.0));
    let mut location = jma_units(data, &["location", "placeName"]).unwrap_or_default();
    if !map
        && trim_utf16(&location)
            .iter()
            .copied()
            .eq("韩国附近".encode_utf16())
    {
        location = "未知".encode_utf16().collect();
    }
    json!({
        "kind": if !depth.is_finite() && !(depth < 0.0) {"invalidDepth"} else {"ok"},
        "intensityLevel":level.map(jma_decimal),
        "source":"kmaEqlist","origin":3,"timeZone":8,"isEew":false,"useShindo":false,
        "eventId":jma_units(data,&["eventId","id"]).unwrap_or_default(),
        "apiTypeLabel":"WHEWS","titleText":format!("기상청 지진정보{suffix}"),
        "hypocenter":location,"mapLocation":map,
        "originTimeKey":jma_pick(data, &["originTime","shockTime"]),
        "reportTimeKeys":jma_pick(data, &["reportTime","updateTime","createTime"]).into_iter().collect::<Vec<_>>(),
        "maxIntensity":intensity,"className":whews_intensity_class(level),
        "magnitude":jma_decimal(magnitude),"depth":jma_decimal(depth),
        "depthText":if depth < 0.0 {String::new()} else {format!("深度: {}km",depth as i64)},
        "lat":jma_decimal(lat.unwrap_or(0.0)),"lng":jma_decimal(lng.unwrap_or(0.0))
    })
}

fn project_cenc_catalog(data: &Value) -> Value {
    use serde_json::json;
    let review_key = jma_pick(data, &["reviewType", "infoTypeName", "type"]);
    if let Some(key) = review_key {
        if data["strings"][key] != true {
            return json!({"invalidReview":key});
        }
    }
    let review = jma_units(data, &["reviewType", "infoTypeName", "type"])
        .map(|units| String::from_utf16_lossy(&units))
        .unwrap_or_default();
    let label = match review.as_str() {
        "reviewed" | "正式测定" => "正式测定",
        "automatic" | "自动测定" => "自动测定",
        _ => "",
    };
    let magnitude = jma_number(data, &["magnitude", "mag", "Magnitude"], -1.0);
    let depth = jma_number(data, &["depth", "depthKm", "Depth"], -1.0);
    let keys = &["maxIntensity", "epiIntensity", "intensity"];
    let mut intensity = jma_units(data, keys)
        .map(|units| trim_utf16(&units).to_vec())
        .unwrap_or_default();
    let level = if !intensity.is_empty() {
        projected_number(data, keys).or_else(|| reported_whews_intensity(&intensity))
    } else if magnitude <= 0.0 || depth < 0.0 {
        intensity = "-".encode_utf16().collect();
        None
    } else {
        let level = whews_catalog_csis_zero_distance(magnitude, depth);
        intensity = format!("{level}.0").encode_utf16().collect();
        Some(level as f64)
    };
    if level.is_some_and(|v| !v.is_finite()) {
        return json!({"invalidIntensity":level.map(jma_decimal)});
    }
    let id = jma_units(data, &["eventId", "id", "EventID"]).unwrap_or_default();
    json!({
        "source":"cencEqlist","origin":3,"timeZone":8,
        "eventId":trim_utf16(&id),
        "titleText":"中国地震台网地震信息", "reportNumText":label,
        "hypocenter":jma_units(data,&["location","placeName","HypoCenter"]).unwrap_or_default(),
        "originTimeKey":jma_pick(data,&["originTime","shockTime","time"]),
        "reportTimeKey":jma_pick(data,&["createTime","updateTime","ReportTime"]),
        "maxIntensity":intensity,"className":whews_intensity_class(level),
        "magnitude":jma_decimal(magnitude),"depth":jma_decimal(depth),
        "lat":jma_decimal(jma_number(data,&["latitude","lat","Latitude"],0.0)),
        "lng":jma_decimal(jma_number(data,&["longitude","lng","Longitude"],0.0))
    })
}

fn jma53_text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => trim(s).to_owned(),
        other => other.to_string(),
    }
}

fn jma53_shindo(value: &str) -> (String, &'static str) {
    let (units, _) = jma_shindo(Some(value.encode_utf16().collect()));
    let text = String::from_utf16_lossy(&units);
    let class = match text.as_str() {
        "7" => "purple", "6+" => "dark-red", "6" | "6-" => "red",
        "5+" => "dark-orange", "5" | "5-" => "orange",
        "4" => "yellow", "3" => "green", "2" => "blue", "1" => "gray",
        _ => "dark-gray",
    };
    (text, class)
}

const JMA53_RANK: [&str; 10] = ["0","1","2","3","4","5-","5+","6-","6+","7"];

fn jma53_rank(value: &Value) -> Option<usize> {
    let (label, _) = jma53_shindo(&jma53_text(value));
    JMA53_RANK.iter().position(|name| *name == label)
}

fn jma53_max(node: &Value) -> Option<usize> {
    match node {
        Value::Array(rows) => rows.iter().filter_map(jma53_max).max(),
        Value::Object(map) => {
            [jma53_rank(&node["maxIntensity"]), jma53_rank(&node["intensity"])]
                .into_iter().flatten().chain(map.values().filter_map(jma53_max)).max()
        }
        _ => None,
    }
}

fn project_jma_catalog(data: &Value) -> Value {
    use serde_json::json;
    let get = |keys: &[&str]| -> &Value {
        keys.iter().map(|key| &data[*key]).find(|v| !v.is_null()).unwrap_or(&Value::Null)
    };
    let number = |value: &Value| jma53_text(value).parse::<f64>().ok().filter(|v| v.is_finite());
    let mut rows = Vec::<(String,usize)>::new();
    let mut overall = None::<usize>;
    let mut keep = |name: String, rank: Option<usize>| {
        let Some(rank) = rank else { return };
        overall = overall.max(Some(rank));
        if name.is_empty() { return; }
        if let Some(row) = rows.iter_mut().find(|row| row.0 == name) {
            row.1 = row.1.max(rank);
        } else { rows.push((name,rank)); }
    };
    let name = |node: &Value, key: &str| {
        jma53_text(if node[key].is_null() { &node["name"] } else { &node[key] })
    };
    if let Some(prefs) = data["intensities"].as_array() {
        for pref in prefs.iter().filter(|n| n.is_object()) {
            let mut retained = false;
            if let Some(areas) = pref["areas"].as_array() {
                for area in areas.iter().filter(|n| n.is_object()) {
                    let name = name(area, "area");
                    let rank = jma53_rank(&area["maxIntensity"]).or_else(|| jma53_max(area));
                    retained |= !name.is_empty() && rank.is_some();
                    keep(name, rank);
                }
            }
            if !retained {
                keep(name(pref,"pref"),jma53_rank(&pref["maxIntensity"]).or_else(|| jma53_max(pref)));
            }
        }
    }
    let primary = jma53_text(get(&["jmaShindo","epiIntensity","maxIntensity"]));
    let intensity = if jma_investigating(&primary) {
        overall.map(|i| JMA53_RANK[i]).unwrap_or("-")
    } else { &primary };
    let (intensity, class) = jma53_shindo(intensity);
    let mut place = jma53_text(get(&["location","placeName"]));
    if jma_investigating(&place) { place.clear(); }
    let lat = number(get(&["latitude","lat"]));
    let lng = number(get(&["longitude","lng"]));
    let located = !place.is_empty() && matches!((lat,lng),(Some(a),Some(b))
        if (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b) && (a != 0.0 || b != 0.0));
    let title = jma53_text(&data["title"]);
    let status = jma53_text(&data["infoTypeName"]);
    let cancel = data["cancel"] == true || status == "取消";
    let depth_value = get(&["depth","depthKm"]);
    let depth_text = jma53_text(depth_value).to_lowercase();
    let depth = number(depth_value).filter(|v| *v >= 0.0)
        .unwrap_or(if matches!(depth_text.as_str(),"ごく浅い" | "very shallow") {0.0} else {-1.0});
    let origin_keys = if data["originTime"].is_null() && !data["shockTime"].is_null() {
        vec!["shockTime"]
    } else { vec!["shockTime","originTime"] };
    let report_keys = if data["reportTime"].is_null() && !data["updateTime"].is_null() {
        vec!["createTime","updateTime"]
    } else { vec!["createTime","reportTime","updateTime"] };
    json!({
        "eventId":jma53_text(get(&["eventId","id"])),
        "title":if title.is_empty() {"地震情報"} else {&title},
        "status":if status=="発表" {""} else {&status},
        "cancel":cancel, "hypocenter":place,
        "originKeys":origin_keys,"reportKeys":report_keys,
        "maxIntensity":intensity, "className":if cancel {"dark-gray"} else {class},
        "magnitude":number(get(&["magnitude","mag"])).filter(|v| *v > 0.0).unwrap_or(-1.0),
        "depth":depth, "lat":if located {lat} else {None}, "lng":if located {lng} else {None},
        "observed":if cancel {vec![]} else {rows.into_iter().map(|(name,rank)| {
            let label = JMA53_RANK[rank];
            json!([name,label,jma53_shindo(label).1])
        }).collect::<Vec<_>>()}
    })
}

fn project_early_est_catalog(data: &Value) -> Value {
    use serde_json::json;
    let number = |value: &Value| value.as_f64()
        .or_else(|| value.as_str().and_then(|v|trim(v).parse::<f64>().ok()))
        .filter(|v| v.is_finite());
    let magnitude = ["Mwp","Mwpd","mb"].iter()
        .find_map(|key| number(&data[*key]).filter(|v| *v >= 0.0))
        .unwrap_or(-1.0);
    let depth = number(&data["depth"]).unwrap_or(-1.0);
    let lat = number(&data["latitude"]);
    let lng = number(&data["longitude"]);
    let located = matches!((lat,lng),(Some(a),Some(b))
        if (-90.0..=90.0).contains(&a) && (-180.0..=180.0).contains(&b)
            && (a != 0.0 || b != 0.0));
    let serial = data["updates"].as_i64()
        .or_else(|| data["updates"].as_f64().map(|v| v as i64))
        .or_else(|| data["updates"].as_str().and_then(|raw| {
            let raw = trim(raw);
            if let Some(hex) = raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X"))
                .or_else(|| raw.strip_prefix("+0x")).or_else(||raw.strip_prefix("+0X")){
                u64::from_str_radix(hex,16).ok().map(|v| v as i64)
            } else {raw.parse::<i64>().ok()}
        }))
        .filter(|v| *v > 0);
    let level = if magnitude <= 0.0 || depth < 0.0 { None }
        else { Some(whews_catalog_csis_zero_distance(magnitude,depth)) };
    json!({
        "eventId":jma53_text(&data["id"]),
        "location":jma53_text(&data["placeName"]),
        "reportNumText":serial.map(|v| format!("第{v}報")).unwrap_or_default(),
        "hasReportSequence":serial.is_some(),
        "maxIntensity":level.map(|v|format!("{v}.0")).unwrap_or_else(|| "-".into()),
        "className":whews_intensity_class(level.map(|v|v as f64)),
        "magnitude":magnitude,"depth":depth,"lat":lat,"lng":lng,"located":located
    })
}


fn project_va60(data: &Value) -> Value {
    use serde_json::{json, Map};
    let text = |key: &str| jma53_text(&data[key]);
    let number = |value: &Value| value.as_f64().or_else(||value.as_str()
        .and_then(|s|trim(s).parse::<f64>().ok()));
    let decimal = |value: &Value| number(value).map(jma_decimal).unwrap_or(Value::Null);
    let mut dto = Map::new();
    for key in ["id","kindCode","kindName","infoKind","infoTypeName","title",
        "volcanoName","volcanoCode","craterName","headline","activity","prevention",
        "nextAdvisory","plumeDirection","observation","publishingOffice"] {
        dto.insert(key.into(), json!(text(key)));
    }
    for key in ["latitude","longitude","elevation","plumeHeight","plumeHeightSea"] {
        dto.insert(key.into(), decimal(&data[key]));
    }
    let located = matches!((number(&data["latitude"]),number(&data["longitude"])),
        (Some(a),Some(b)) if a.is_finite() && b.is_finite() && a!=0.0 && b!=0.0);
    let name = text("volcanoName");
    let crater = text("craterName");
    let place = if name.is_empty() {crater} else if crater.is_empty() {name}
        else {format!("{name} {crater}")};
    let kind = text("kindName");
    let status = text("infoTypeName");
    let canceled = status == "取消";
    let description = if kind.is_empty() {status} else if status.is_empty() || status=="発表" {kind}
        else {format!("{kind} {status}")};
    let winds = data["winds"].as_array().into_iter().flatten().filter(|v|v.is_object())
        .map(|wind|json!({"heightFt":decimal(&wind["heightFt"]),"degree":decimal(&wind["degree"]),
            "speedKt":decimal(&wind["speedKt"])})).collect::<Vec<_>>();
    let updates = number(&data["updates"]);
    if let Some(value) = updates.filter(|v| !v.is_finite()) {
        return json!({"invalidUpdates":jma_decimal(value)});
    }
    dto.insert("updates".into(),json!(updates.map(|v|v.round() as i64).unwrap_or(0)));
    dto.insert("displayLocation".into(),json!(place));
    dto.insert("reportNumText".into(),json!(description));
    dto.insert("className".into(),json!(if canceled {"dark-gray"} else {"yellow"}));
    dto.insert("canceled".into(),json!(canceled));
    dto.insert("located".into(),json!(located));
    dto.insert("winds".into(),json!(winds));
    Value::Object(dto)
}
#[no_mangle]
pub unsafe extern "C" fn rq_whews_va60_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_va60(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_va_clock_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let mut dto = project_va60(&raw);
    if dto.get("invalidUpdates").is_none() {
        for key in ["reportTime", "targetTime", "windTime"] {
            let text = Value::String(jma53_text(&raw[key]));
            dto[key] = generic_clock::parse_at_zone(&text, 540).unwrap_or(Value::Null);
        }
    }
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}


fn project_va_catalog(raw: &Value) -> Value {
    let Some(mut data) = raw.as_object().cloned() else { return Value::Null };
    for (target, fallbacks) in [
        ("reportTime", &["updateTime", "createTime"][..]),
        ("latitude", &["lat"][..]),
        ("longitude", &["lng"][..]),
        ("updates", &["serial"][..]),
    ] {
        if data.get(target).map_or(true, Value::is_null) {
            if let Some(value) = fallbacks.iter().find_map(|key| {
                data.get(*key).filter(|value| !value.is_null()).cloned()
            }) {
                data.insert(target.to_owned(), value);
            }
        }
    }
    // The bridge sends Dart scalar spellings for textual fields; numeric
    // strings outside Dart double.tryParse's alphabet remain absent.
    fn native_number(value: &Value) -> Option<f64> {
        value.as_f64().or_else(|| {
            let raw = trim(value.as_str()?);
            match raw {
                "Infinity" | "+Infinity" => Some(f64::INFINITY),
                "-Infinity" => Some(f64::NEG_INFINITY),
                "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
                decimal if decimal.bytes().all(|b| matches!(b, b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-')) => decimal.parse().ok(),
                _ => None,
            }
        })
    }
    fn numeric_text(value: &Value) -> Value {
        native_number(value).map(jma_decimal).unwrap_or(Value::Null)
    }
    for key in ["latitude", "longitude", "elevation", "plumeHeight", "plumeHeightSea", "updates"] {
        if let Some(value) = data.get_mut(key) {
            *value = numeric_text(value);
        }
    }
    if let Some(winds) = data.get_mut("winds").and_then(Value::as_array_mut) {
        for wind in winds.iter_mut().filter_map(Value::as_object_mut) {
            for key in ["heightFt", "degree", "speedKt"] {
                if let Some(value) = wind.get_mut(key) { *value = numeric_text(value); }
            }
        }
    }
    let normal = Value::Object(data);
    let mut dto = project_va60(&normal);
    if dto.get("invalidUpdates").is_none() {
        for key in ["reportTime", "targetTime", "windTime"] {
            let text = Value::String(jma53_text(&normal[key]));
            dto[key] = generic_clock::parse_at_zone(&text, 540).unwrap_or(Value::Null);
        }
        if dto["canceled"] != true {
            dto["className"] = serde_json::json!(match dto["kindCode"].as_str().unwrap_or_default() {
                "VFVO52" => "red",
                "VFVO50" | "VFVO54" | "VFVO55" => "orange",
                _ => "yellow",
            });
        }
    }
    dto
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_va_catalog_v2(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_va_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe { size.write(owner.jma_report.len()) };
    owner.jma_report.as_ptr()
}

#[cfg(test)]
mod va_full_catalog_tests {
    use super::project_va_catalog;
    use serde_json::json;

    #[test]
    fn old_va_classification_and_primary_alias_precedence() {
        for (kind, class) in [("VFVO50","orange"),("VFVO51","yellow"),("VFVO52","red"),("VFVO54","orange"),("VFVO55","orange"),("VFVO99","yellow")] {
            let data = json!({"kindCode":kind,"kindName":"test","infoTypeName":"発表",
                "serial":"4","lat":"31.5","lng":"130.5","updateTime":"2026/12/15 12:00:00"});
            let row = project_va_catalog(&data);
            assert_eq!(row["className"], class);
            assert_eq!(row["updates"], 4);
            assert_eq!(row["located"], true);
            assert!(!row["reportTime"].is_null());
        }
        let row = project_va_catalog(&json!({"kindCode":"VFVO52","infoTypeName":"取消","updates":"", "serial":"4","latitude":"inf","lat":"31.5","lng":"130.5"}));
        assert_eq!(row["className"], "dark-gray");
        assert_eq!(row["updates"], 0);
        assert_eq!(row["located"], false);
        assert!(row["latitude"].is_null());
    }
}

fn project_emsc_catalog(data: &Value) -> Value {
    use serde_json::json;
    let pick = |keys: &[&'static str]| keys.iter().copied().find(|key|!data[*key].is_null());
    let text = |keys: &[&'static str]| pick(keys).map(|key| jma53_text(&data[key])).unwrap_or_default();
    let number = |keys: &[&'static str], default: f64| {
        pick(keys).and_then(|key| data[key].as_f64().or_else(|| data[key].as_str().and_then(|v|match trim(v) {
            "+Infinity" | "Infinity" => Some(f64::INFINITY),
            "-Infinity" => Some(f64::NEG_INFINITY),
            "NaN" | "+NaN" | "-NaN" => Some(f64::NAN),
            raw if raw.bytes().all(|b|matches!(b,b'0'..=b'9'|b'.'|b'e'|b'E'|b'+'|b'-')) => raw.parse::<f64>().ok(),
            _ => None,
        }))).unwrap_or(default)
    };
    let magnitude=number(&["magnitude","mag","magnitudel"],-1.0);
    let depth=number(&["depth","depthKm"],-1.0);
    let lat=number(&["latitude","lat"],0.0);
    let lng=number(&["longitude","lng"],0.0);
    let raw_intensity=text(&["maxIntensity","epiIntensity"]);
    let (intensity,level)=if raw_intensity.is_empty() {
        if magnitude <= 0.0 || depth < 0.0 {("-".into(),None)}
        else {
            let v=whews_catalog_csis_zero_distance(magnitude,depth);
            (format!("{v}.0"),Some(v as f64))
        }
    } else {
        let value=number(&["maxIntensity","epiIntensity"],f64::NAN);
        let level=if value.is_nan() {
            if matches!(raw_intensity.as_str(),"NaN"|"+NaN"|"-NaN") {Some(value)}
            else { reported_whews_intensity(&raw_intensity.encode_utf16().collect::<Vec<_>>()) }
        } else {Some(value)};
        (raw_intensity,level)
    };
    if let Some(value)=level.filter(|v|!v.is_finite()) {
        return json!({"invalidIntensity":jma_decimal(value)});
    }
    json!({
        "eventId":text(&["eventId","id","ID"]),
        "location":text(&["location","placeName","HypoCenter","title"]),
        "originKey":pick(&["originTime","shockTime","time"]),
        "reportKey":pick(&["createTime","updateTime","reportTime"]),
        "maxIntensity":intensity,"className":whews_intensity_class(level),
        "magnitude":jma_decimal(magnitude),"depth":jma_decimal(depth),
        "lat":jma_decimal(lat),"lng":jma_decimal(lng)
    })
}

fn project_gsras_catalog(data: &Value) -> Value {
    use serde_json::json;
    let number = |v: &Value| v.as_f64().or_else(||v.as_str().and_then(|s| {
        let raw=trim(s);
        if !raw.bytes().all(|b|matches!(b,b'0'..=b'9'|b'.'|b'e'|b'E'|b'+'|b'-')) {return None;}
        raw.parse::<f64>().ok()
    })).filter(|n|n.is_finite());
    let finite = |keys: &[&str]| keys.iter().find_map(|key| number(&data[*key]));
    let text = |keys: &[&str]| keys.iter().map(|key|jma53_text(&data[*key])).find(|v|!v.is_empty());
    let depth=finite(&["depth","depthKm"]).unwrap_or(-1.0);
    let magnitude=finite(&["magnitude","mag"]).unwrap_or(-1.0);
    let lat=finite(&["latitude","lat"]);
    let lng=finite(&["longitude","lng"]);
    let located=matches!((lat,lng),(Some(a),Some(b))
        if (-90.0..=90.0).contains(&a)&&(-180.0..=180.0).contains(&b)&&(a!=0.0||b!=0.0));
    let explicit=if data["maxIntensity"].is_null(){&data["epiIntensity"]}else{&data["maxIntensity"]};
    let reported=reported_whews_intensity(&jma53_text(explicit).encode_utf16().collect::<Vec<_>>())
        .filter(|v|*v>0.0);
    let (intensity,level)=if let Some(v)=reported {
        (v.to_string(),Some(v))
    } else if magnitude<=0.0||depth<0.0 {
        ("-".into(),None)
    } else {
        let v=whews_catalog_csis_zero_distance(magnitude,depth);
        (format!("{v}.0"),Some(v as f64))
    };
    let review=jma53_text(&data["infoTypeName"]);
    let status=if review.contains("正式") { "正式" } else if review.contains("自动") { "自动" }
        else {match review.split('/').next().unwrap_or("").to_ascii_lowercase().as_str() {
            "manual"|"reviewed"=>"正式","automatic"|"auto"=>"自动",_=>"",
        }};
    json!({
        "eventId":text(&["id","eventId"]).unwrap_or_default(),
        "location":text(&["location","placeName"]).unwrap_or_default(),
        "title":text(&["title"]),"reportNumText":status,
        "maxIntensity":intensity,"className":whews_intensity_class(level),
        "magnitude":magnitude,"depth":depth,"lat":lat,"lng":lng,"located":located,
        "canceled":data["cancel"]==true||data["isCancel"]==true
    })
}
#[path = "whews_ingress/generic_clock.rs"]
pub(crate) mod generic_clock;

#[no_mangle]
pub unsafe extern "C" fn rq_whews_gsras_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_gsras_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_generic_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let mut dto = project_gsras_catalog(&raw);
    dto["originTime"] = generic_clock::select(&raw, &["shockTime", "originTime"]);
    dto["reportTime"] = generic_clock::select(&raw, &["updateTime", "createTime", "reportTime"]);
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[path = "whews_ingress/specialized_catalog.rs"]
mod specialized_catalog;

#[no_mangle]
pub unsafe extern "C" fn rq_whews_specialized_catalog_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Some(dto) = specialized_catalog::project(&raw) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_emsc_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_emsc_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_early_est_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_early_est_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_early_est_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let mut dto = project_early_est_catalog(&raw);
    dto["originTime"] = generic_clock::select(&raw, &["shockTime"]);
    dto["reportTime"] = generic_clock::select(&raw, &["createTime"]);
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_jma_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_jma_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let mut dto = project_jma_catalog(&raw);
    let clock = |slot: &str| {
        dto[slot].as_array().into_iter().flatten()
            .filter_map(Value::as_str)
            .find_map(|key| generic_clock::parse_at_zone(&raw[key], 540))
            .unwrap_or(Value::Null)
    };
    let origin = clock("originKeys");
    let report = clock("reportKeys");
    dto["originTime"] = origin;
    dto["reportTime"] = report;
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cenc_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_cenc_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cenc_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let mut dto = project_cenc_catalog(&raw);
    if dto["source"] == "cencEqlist" {
        let origin = dto["originTimeKey"].as_str();
        let report = dto["reportTimeKey"].as_str();
        let invalid = [origin, report].into_iter().flatten()
            .find(|key| raw["strings"][*key] != true).map(str::to_owned);
        if let Some(field) = invalid {
            dto = serde_json::json!({"invalidTimeArgument":field});
        } else {
            let clock = |key: Option<&str>| key.and_then(|key| {
                let text = generic_clock::wire_time_text(&raw[key])?;
                generic_clock::parse(&Value::String(text))
            });
            let origin_time = clock(origin);
            let report_time = clock(report).or_else(|| origin_time.clone());
            dto["originTime"] = origin_time.unwrap_or(Value::Null);
            dto["reportTime"] = report_time.unwrap_or(Value::Null);
        }
    }
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_kma_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_kma_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_kma_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let mut dto = project_kma_catalog(&raw);
    if dto["kind"] == "ok" {
        let origin = dto["originTimeKey"].as_str();
        let report = dto["reportTimeKeys"].get(0).and_then(Value::as_str);
        let clock = |key: Option<&str>| key.and_then(|key| {
            let numeric = &raw["clockNumbers"][key];
            if numeric.is_number() {
                generic_clock::parse(numeric)
            } else {
                let text = generic_clock::wire_time_text(&raw[key])?;
                generic_clock::parse(&Value::String(text))
            }
        }).unwrap_or(Value::Null);
        let origin_time = clock(origin);
        let report_time = clock(report);
        dto["originTime"] = origin_time;
        dto["reportTime"] = report_time;
    }
    let Ok(out) = serde_json::to_vec(&dto) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn observed_catalog_time(raw: &Value, mut dto: Value, cwa: bool) -> Value {
    if dto["kind"] != "ok" && dto["kind"] != "invalidDepth" {
        return dto;
    }
    let clock = |key: &str| -> Result<Option<Value>, String> {
        if !cwa && raw["clockStrings"][key] != true {
            return Err(key.to_owned());
        }
        let numeric = &raw["clockNumbers"][key];
        Ok(if cwa && numeric.is_number() {
            generic_clock::parse(numeric)
        } else {
            generic_clock::wire_time_text(&raw[key])
                .and_then(|text| generic_clock::parse(&Value::String(text)))
        })
    };
    let origin = match dto["originTimeKey"].as_str().map(clock).transpose() {
        Ok(value) => value.flatten(),
        Err(field) => return serde_json::json!({"kind":"invalidTime","field":field}),
    };
    let mut report = None;
    if let Some(keys) = dto["reportTimeKeys"].as_array() {
        for key in keys.iter().filter_map(Value::as_str) {
            match clock(key) {
                Ok(Some(value)) => {
                    report = Some(value);
                    break;
                }
                Ok(None) => {}
                Err(field) => return serde_json::json!({"kind":"invalidTime","field":field}),
            }
        }
    }
    dto["originTime"] = origin.unwrap_or(Value::Null);
    dto["reportTime"] = report.unwrap_or(Value::Null);
    dto
}

fn project_usgs_catalog(data: &Value) -> Value {
    use serde_json::json;
    let review_key = jma_pick(data, &["reviewType", "infoTypeName"]);
    if let Some(key) = review_key {
        if data["strings"][key] != true {
            return json!({"kind":"invalidReview","field":key});
        }
    }
    let review = review_key
        .and_then(|key| jma_units(data, &[key]))
        .map(|units| String::from_utf16_lossy(&units))
        .unwrap_or_default();
    let suffix = match review.as_str() {
        "reviewed" | "正式测定" => "正式测定",
        "automatic" | "自动测定" => "自动测定",
        _ => "",
    };
    let magnitude = jma_number(data, &["magnitude", "mag"], -1.0);
    let depth = jma_number(data, &["depth", "depthKm"], -1.0);
    let raw_intensity = jma_units(data, &["maxIntensity", "epiIntensity"]).unwrap_or_default();
    let reported = reported_whews_intensity(&raw_intensity).filter(|v| *v > 0.0);
    let estimate = (magnitude.is_finite() && depth.is_finite() && magnitude > 0.0 && depth >= 0.0)
        .then(|| whews_catalog_csis_zero_distance(magnitude, depth));
    let intensity_units = if reported.is_some() {
        trim_utf16(&raw_intensity).to_vec()
    } else if let Some(value) = estimate {
        format!("{value}.0").encode_utf16().collect()
    } else {
        vec![b'-' as u16]
    };
    let origin_key = jma_pick(data, &["originTime", "shockTime"]);
    let report_keys: Vec<_> = ["updateTime", "shockTime"]
        .into_iter()
        .filter(|key| !data[*key].is_null())
        .collect();
    let invalid_depth = !depth.is_finite() && !(depth < 0.0);
    json!({
        "kind":if invalid_depth {"invalidDepth"} else {"ok"},
        "source":"usgsEqlist","origin":3,"timeZone":8,"isEew":false,"useShindo":false,
        "eventId":jma_units(data,&["eventId","id"]).unwrap_or_default(),
        "apiTypeLabel":"WHEWS","titleText":format!("USGS 地震情报{suffix}"),
        "hypocenter":jma_units(data,&["location","placeName"]).unwrap_or_default(),
        "originTimeKey":origin_key,"reportTimeKeys":report_keys,"maxIntensity":intensity_units,
        "className":whews_intensity_class(reported.or(estimate.map(|v|v as f64))),
        "magnitude":jma_decimal(magnitude),"depth":jma_decimal(depth),
        "depthText":if depth < 0.0 {String::new()} else {format!("深度: {}km",depth as i64)},
        "lat":jma_decimal(jma_number(data,&["latitude","lat"],0.0)),
        "lng":jma_decimal(jma_number(data,&["longitude","lng"],0.0))
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_usgs_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_usgs_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_usgs_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&observed_catalog_time(&raw, project_usgs_catalog(&raw), false)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

fn cwa_county_rows(raw: &Value) -> Vec<(&'static str, usize)> {
    use crate::unified_event_policy::{cwa_literal_observed_rank, cwa_observed_county};
    let mut known = std::collections::BTreeMap::new();
    let mut add = |name: Option<&str>, rank: Option<usize>| {
        if let (Some(county), Some(rank)) = (name.and_then(|s| cwa_observed_county(trim(s))), rank)
        {
            known
                .entry(county)
                .and_modify(|before: &mut usize| {
                    *before = (*before).max(rank);
                })
                .or_insert(rank);
        }
    };
    let literal = |value: &Value| match value {
        Value::String(value) => cwa_literal_observed_rank(trim(value)),
        Value::Number(value) => cwa_literal_observed_rank(&value.to_string()),
        _ => None,
    };
    let encoded = |value: &Value| {
        let v = match value {
            Value::String(s) => trim(s).to_owned(),
            Value::Number(n) => n.to_string(),
            _ => return None,
        };
        let negative = v.starts_with('-');
        let unsigned = v.strip_prefix(['+', '-']).unwrap_or(&v);
        if let Some(hex) = unsigned
            .strip_prefix("0x")
            .or_else(|| unsigned.strip_prefix("0X"))
        {
            return (!hex.is_empty() && hex.bytes().all(|x| x.is_ascii_hexdigit()))
                .then(|| usize::from_str_radix(hex, 16).ok())
                .flatten()
                .filter(|v| *v < 10 && (!negative || *v == 0));
        }
        let number = v.parse::<f64>().ok()?;
        (number.is_finite() && number.fract() == 0.0 && (0.0..=9.0).contains(&number))
            .then_some(number as usize)
    };
    if let Some(list) = raw["list"].as_object() {
        for (name, county) in list.iter().filter(|(_, row)| row.is_object()) {
            add(Some(name), encoded(&county["int"]));
            if let Some(towns) = county["town"].as_object() {
                for station in towns.values().filter(|v| v.is_object()) {
                    add(Some(name), encoded(&station["int"]));
                }
            }
        }
    }
    for pref in raw["intensities"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|v| v.is_object())
    {
        add(pref["pref"].as_str(), literal(&pref["maxIntensity"]));
        for area in pref["areas"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|v| v.is_object())
        {
            let name = if pref["pref"].is_null() {
                &area["area"]
            } else {
                &pref["pref"]
            };
            add(name.as_str(), literal(&area["maxIntensity"]));
            for station in area["stations"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|v| v.is_object())
            {
                add(name.as_str(), literal(&station["intensity"]));
            }
        }
    }
    for area in raw["intensityAreas"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|v| v.is_object())
    {
        add(area["name"].as_str(), literal(&area["intensity"]));
    }
    known.into_iter().collect()
}

pub(crate) fn cwa_catalog_location(units: Vec<u16>) -> Vec<u16> {
    fn space(unit: u16) -> bool {
        matches!(unit, 0x0009..=0x000d | 0x0020 | 0x00a0 | 0x1680 |
            0x2000..=0x200a | 0x2028 | 0x2029 | 0x202f | 0x205f | 0x3000 | 0xfeff)
    }
    for (i, _) in units
        .iter()
        .enumerate()
        .filter(|(_, unit)| matches!(**unit, 0xff08 | 0x28))
    {
        let rest = &units[i + 1..];
        let start = rest.iter().copied().take_while(|&u| space(u)).count();
        let text = &rest[start..];
        if text.first() != Some(&0x4f4d) || !matches!(text.get(1), Some(0x65bc | 0x4e8e)) {
            continue;
        }
        let rest = &text[2..];
        let stop = rest
            .iter()
            .position(|&u| matches!(u, 0x28 | 0x29 | 0xff08 | 0xff09));
        if let Some(end) = stop.filter(|&n| n > 0 && matches!(rest[n], 0x29 | 0xff09)) {
            let area = trim_utf16(&rest[..end]);
            if !area.is_empty() {
                return area.to_vec();
            }
            break;
        }
    }
    units
}

fn project_cwa_catalog(data: &Value) -> Value {
    use crate::unified_event_policy::CWA_OBSERVED_LABELS;
    use serde_json::json;
    let counties = cwa_county_rows(&data["observations"]);
    let explicit = jma_units(data, &["jmaShindo", "epiIntensity", "maxIntensity"]);
    let intensity = explicit.or_else(|| {
        counties
            .iter()
            .map(|(_, rank)| *rank)
            .max()
            .map(|rank| CWA_OBSERVED_LABELS[rank].encode_utf16().collect())
    });
    let (intensity, class) = jma_shindo(intensity);
    let depth = jma_number(data, &["depth", "depthKm"], -1.0);
    let invalid_depth = depth.is_nan() || depth == f64::INFINITY;
    json!({
        "kind":if invalid_depth {"invalidDepth"} else {"ok"},
        "source":"cwaEqlist","origin":3,"timeZone":8,"isEew":false,"useShindo":true,
        "eventId":jma_units(data,&["eventId","id"]).unwrap_or_default(),
        "apiTypeLabel":"WHEWS","titleText":"中央氣象署 地震報告",
        "hypocenter":cwa_catalog_location(jma_units(data,&["location","placeName","loc"]).unwrap_or_default()),
        "originTimeKey":jma_pick(data,&["originTime","shockTime"]),
        "reportTimeKeys":jma_pick(data,&["reportTime","updateTime","createTime"]).into_iter().collect::<Vec<_>>(),
        "maxIntensity":intensity, "className":class,
        "magnitude":jma_decimal(jma_number(data,&["magnitude","mag"],-1.0)),
        "depth":jma_decimal(depth),
        "depthText":if depth < 0.0 {String::new()} else {format!("深度: {}km",depth as i64)},
        "lat":jma_decimal(jma_number(data,&["latitude","lat"],0.0)),
        "lng":jma_decimal(jma_number(data,&["longitude","lng","lon"],0.0)),
        "observed":counties.iter().map(|(name,rank)|json!([name,CWA_OBSERVED_LABELS[*rank],rank,"observed"])).collect::<Vec<_>>()
    })
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cwa_catalog_project(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&project_cwa_catalog(&raw)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_cwa_catalog_time_project_v1(
    handle: *mut Ingress,
    bytes: *const u8,
    len: usize,
    size: *mut usize,
) -> *const u8 {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return ptr::null();
    };
    if bytes.is_null() || size.is_null() || len > isize::MAX as usize {
        return ptr::null();
    }
    let input = unsafe { slice::from_raw_parts(bytes, len) };
    let Ok(raw) = serde_json::from_slice::<Value>(input) else {
        return ptr::null();
    };
    let Ok(out) = serde_json::to_vec(&observed_catalog_time(&raw, project_cwa_catalog(&raw), true)) else {
        return ptr::null();
    };
    owner.jma_report = out;
    unsafe {
        size.write(owner.jma_report.len());
    }
    owner.jma_report.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_tsunami_snapshot_finish(
    handle: *mut Ingress,
    selected: *mut usize,
    capacity: usize,
) -> usize {
    let Some(owner) = (unsafe { handle.as_mut() }) else {
        return usize::MAX;
    };
    if selected.is_null()
        || capacity < owner.pending.selected.len()
        || capacity > isize::MAX as usize / std::mem::size_of::<usize>()
    {
        return usize::MAX;
    }
    let pending = std::mem::take(&mut owner.pending);
    let mut count = 0;
    // Query previously seen keys before any row of this batch marks FIFO:
    // even the losing rows are later marked, but cannot pre-suppress a winner.
    for row in pending.selected {
        if row.key.as_ref().is_none_or(|key| !owner.keys.contains(key)) {
            unsafe { selected.add(count).write(row.index) };
            count += 1;
        }
    }
    for key in pending.marks {
        owner.remember(key);
    }
    count
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_ingress_close(handle: *mut c_void) {
    if !handle.is_null() {
        // SAFETY: the caller's disposer or finalizer releases this enclosing
        // Box exactly once.
        drop(unsafe { Box::from_raw(handle.cast::<Ingress>()) });
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn cwa_catalog_ranks_and_shared_observed_revision_use_same_literal_aliases() {
        use crate::unified_event_policy::{cwa_literal_observed_rank, observed_revision};
        use serde_json::json;
        let name = "\u{53f0}\u{5317}\u{5e02}";
        let canonical = "\u{81fa}\u{5317}\u{5e02}";
        let label = "6\u{5f37}";
        let rows = cwa_county_rows(&json!({
            "list": { (name): {"int":"0x07"} },
            "intensities":[{"pref":name,"areas":[{"stations":[{"intensity":label}]}]}],
        }));
        assert_eq!(rows, vec![(canonical, 8)]);
        assert_eq!(cwa_literal_observed_rank(" 6.0 "), Some(7));
        let old = json!({"source":"cwaEqlist","eventId":"same","warnArea":""});
        let next = |level| {
            json!({"source":"cwaEqlist","eventId":"same",
            "warnArea":json!([{"kind":"observed","name":name,"intensity":level}]).to_string()})
        };
        assert!(observed_revision(&old, &next(label)));
        assert!(!observed_revision(&old, &next("0x07")));
        assert!(!observed_revision(&old, &next("7.5")));
    }

    #[test]
    fn usgs_catalog_keeps_current_csis_and_routed_identity() {
        use serde_json::json;
        let u = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        assert_eq!(whews_catalog_csis_zero_distance(7.1, 100.0), 6);
        assert_eq!(crate::unified_event_policy::csis_level(7.1, 100.0), 8);
        let dto = project_usgs_catalog(&json!({
            "eventId":u(""),"id":u("old id"),"maxIntensity":u("0"),"epiIntensity":u("10"),
            "magnitude":u("7.1"),"depth":u("100"),"originTime":u(""),"shockTime":u("later")
        }));
        assert_eq!(dto["source"], "usgsEqlist");
        assert_eq!(dto["eventId"], json!([]));
        assert_eq!(dto["originTimeKey"], "originTime");
        assert_eq!(dto["reportTimeKeys"], json!(["shockTime"]));
        assert_eq!(dto["maxIntensity"], json!(u("6.0")));
        assert_eq!(dto["className"], "yellow");
    }

    #[test]
    fn weatheralarm_keeps_blank_priority_and_exact_expiry_boundary() {
        use serde_json::json;
        let u = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let expired = project_weatheralarm(&json!({
            "expires":u("exp"),"expireTime":u("fallback"),
            "clocks":{"expires":20,"expireTime":100},"receivedUs":10,"nowUs":20,"lifetimeUs":100
        }));
        assert_eq!(expired["visible"], false);
        let unexpired = project_weatheralarm(&json!({
            "headline":u(""),"title":u("ignored"),"expires":u(""),"expireTime":u("expired"),
            "clocks":{"expireTime":1},"receivedUs":10,"nowUs":20,"lifetimeUs":100,
            "latitude":u("-0.0"),"longitude":u("Infinity")
        }));
        assert_eq!(unexpired["visible"], true);
        assert_eq!(unexpired["headline"], json!([]));
        assert_eq!(unexpired["expires"], json!([]));
        assert!(unexpired["latitude"].as_f64().unwrap().is_sign_negative());
        assert_eq!(unexpired["longitude"], "Infinity");
    }

    #[test]
    fn ptwc_detail_expiry_cancellation_and_single_revision_completion() {
        use serde_json::json;
        let mut owner = InternationalDetail::default();
        fn submit(state: &mut InternationalDetail, command: &Value) -> Value {
            state.execute(command, DetailSource::Ptwc)
        }
        let offer = |report_time, level, grade, issue, expiry, now| {
            json!({
                "op":"offer","report":{"reportTime":report_time,"timeZone":8,
                    "bulletinLevel":level,"grade":grade},
                "issuedUs":issue,"expiresUs":expiry,"nowUs":now,"jsonUrl":"example"
            })
        };
        let expired = submit(&mut owner, &offer(
            "2026-10-24 10:00:00",
            "Information",
            "none",
            10,
            20,
            20,
        ));
        assert_eq!(expired["admitted"], true);
        assert!(expired["ticket"].is_null());
        let live = submit(&mut owner, &offer(
            "2026-10-24 10:01:00",
            "Warning",
            "warning",
            30,
            40,
            200,
        ));
        assert_eq!(live["timeoutMs"], 10_000);
        let stale = submit(&mut owner, &offer(
            "2026-10-24 10:00:00",
            "Cancellation",
            "none",
            10,
            20,
            200,
        ));
        assert_eq!(stale["admitted"], false);
        let cancel = submit(&mut owner, &offer(
            "2026-10-24 10:02:00",
            "Cancellation",
            "none",
            40,
            50,
            200,
        ));
        assert_eq!(cancel["admitted"], true);
        assert!(cancel["ticket"].is_null());
        let verdict = submit(&mut owner, &json!({"op":"complete","ticket":live["ticket"],"raw":{}}));
        assert_eq!(verdict["publish"], false);
        let new = submit(&mut owner, &offer(
            "2026-10-24 10:03:00",
            "Information",
            "none",
            50,
            40,
            51,
        ));
        let ticket = &new["ticket"];
        assert!(ticket.is_u64());
        let argument = json!({"op":"complete","ticket":ticket,
            "raw":{"same":1,"jsonOnly":2},"bulletin":{"same":3},"areas":[]});
        let detail = submit(&mut owner, &argument);
        assert_eq!(detail["publish"], true);
        assert_eq!(detail["officialDetail"], json!({"same":3,"jsonOnly":2}));
        assert!(detail["areas"].is_null());
        assert_eq!(submit(&mut owner, &argument)["publish"], false);
    }

    #[test]
    fn international_snapshot_orders_groups_by_first_row_and_ignores_serials() {
        use serde_json::json;
        let row = |index, source, clock, number| {
            json!({
                "index":index,"group":source,"wire":{"source":source,"md5":format!("int-{index}")},
                "report":{"number":number},"dataMap":true,"numberedPreferred":false,
                "legacyWinner":false,"nativeInternationalClock":{"clockUs":clock}
            })
        };
        let mut snapshot = PendingSnapshot::default();
        snapshot.add(&row(0, "ptwc", None, 1)).unwrap();
        snapshot.add(&row(1, "incois", Some(120), 1)).unwrap();
        snapshot.add(&row(2, "ptwc", Some(121), 9)).unwrap();
        snapshot.add(&row(3, "ntwc", None, 8)).unwrap();
        snapshot.add(&row(4, "ntwc", None, 1)).unwrap();
        snapshot.add(&row(5, "incois", None, 10)).unwrap();
        snapshot.add(&row(6, "ptwc", Some(121), 2)).unwrap();
        assert_eq!(
            snapshot
                .selected
                .iter()
                .map(|x| x.index)
                .collect::<Vec<_>>(),
            vec![6, 1, 4]
        );
        assert_eq!(snapshot.marks.len(), 7);
    }

    #[test]
    fn nmefc_snapshot_uses_own_revisions_then_keeps_mixed_fallback_precision() {
        use serde_json::json;
        let row = |index, batch, level, stamp, exact, clock| {
            json!({
                "index":index,"group":"tsunami","wire":{"source":"tsunami","md5": format!("nmefc-{index}")},
                "report":null,"dataMap":true,"numberedPreferred":false,"legacyWinner":false,
                "nativeNmefc":{"exact":exact,"clockUs":clock,"payload":{
                    "code":"event","details":{"batch":batch},"warningInfo":{"level":level},
                    "timeInfo":{"alarmDate":stamp}
                }}
            })
        };
        let mut snapshot = PendingSnapshot::default();
        snapshot
            .add(&row(
                0,
                1,
                "\u{4fe1}\u{606f}",
                "2026-10-24 11:10:00",
                true,
                100,
            ))
            .unwrap();
        snapshot
            .add(&row(
                1,
                2,
                "\u{6a59}\u{8272}",
                "2026-10-24 11:00:00",
                true,
                50,
            ))
            .unwrap();
        snapshot
            .add(&row(2, 3, "unknown", "2026-10-24 11:30:00", true, 900))
            .unwrap();
        assert_eq!(snapshot.selected[0].index, 1);
        snapshot
            .add(&row(
                3,
                1,
                "\u{6a59}\u{8272}",
                "2026-10-24 11:00:00",
                false,
                51,
            ))
            .unwrap();
        assert_eq!(snapshot.selected[0].index, 3);
        assert_eq!(snapshot.marks.len(), 4);
    }

    #[test]
    fn international_bulletin_destinations_share_shape_but_not_source_identity() {
        let raw = serde_json::json!({
            "level": "Information".encode_utf16().collect::<Vec<_>>(),
            "updates": [49],
            "issueTime": "2026-10-24 10:44:00".encode_utf16().collect::<Vec<_>>()
        });
        let mut baseline = project_international_bulletin(&raw, "ptwc");
        baseline.as_object_mut().unwrap().remove("source");
        for source in ["ntwc", "incois", "cat", "cwa"] {
            let mut bulletin = project_international_bulletin(&raw, source);
            let source_from_dto = bulletin.as_object_mut().unwrap().remove("source").unwrap();
            assert_eq!(source_from_dto, source);
            assert_eq!(bulletin, baseline);
        }
    }

    #[test]
    fn ptwc_legacy_projection_time_text_units_and_invalid_report_number() {
        let u = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let dto = project_international_bulletin(
            &serde_json::json!({
                "id":u(""),"eventId":u("x"),"updates":u("0x+03"),
                "level":u(" Alert "),"issueTime":u(" 2026-10-24 11:00 "),
                "depth":u("-0.0"),"detailUrl":u(" https://example.invalid/ "),
                "warningAreas":[{"waveHeight":u("12 CM"),"areaColor":u("\u{9ec4}\u{8272}")},
                    {"waveHeight":u("1..2m")},{"waveHeight":u("42\u{0085}cm")}],
                "stations":[{"stationId":[0xd800],"waveHeight":u("1.1m")}]
            }),
            "ptwc",
        );
        let ntwc = project_international_bulletin(&serde_json::json!({}), "ntwc");
        assert_eq!(ntwc["source"], "ntwc");
        assert_eq!(dto["source"], "ptwc");
        assert_eq!(dto["id"], serde_json::json!([]));
        assert!(dto["reportNumber"].is_null());
        assert_eq!(dto["grade"], "warning");
        assert_eq!(dto["reportTime"], serde_json::json!(u("2026-10-24 11:00")));
        assert!(dto["depth"].as_f64().unwrap().is_sign_negative());
        assert_eq!(dto["areas"][0]["grade"], "watch");
        assert_eq!(dto["areas"][0]["height"], 0.12);
        assert!(dto["areas"][1]["height"].is_null());
        assert!(dto["areas"][2]["height"].is_null());
        assert_eq!(
            dto["observations"][0]["stationId"],
            serde_json::json!([0xd800])
        );
        assert_eq!(dto["observations"][0]["maxWaveHeightMeters"], 1.1);
    }

    use super::*;
    use serde_json::json;

    #[test]
    fn whews_sa_preserves_fractional_followup_reports_and_time_precedence() {
        let text = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let dto = project_sa_report(&json!({
            "eventId":text(" event "), "updates":text("4.9"),
            "numberTypes":{"updates":"double"},
            "originTime":true, "shockTime":true, "strings":{"originTime":true},
            "updateTime":true,"createTime":true,
            "maxMmi":text("6.5"),"maxMMI":text("8"),
            "isWarn":false,"cancel":true,"isFinal":true
        }));
        assert_eq!(dto["eventId"], json!(text(" event ")));
        assert_eq!(dto["reportNumText"], json!(text("第4報")));
        assert_eq!(dto["originTimeKey"], "originTime");
        assert_eq!(dto["reportTimeKey"], "updateTime");
        assert_eq!(dto["intensity"], 6.5);
        assert_eq!(dto["isWarn"], true);
        assert_eq!(dto["isCanceled"], false);
        let malformed = project_sa_report(&json!({
            "updates":text("Infinity"), "numberTypes":{"updates":"double"},
            "originTime":true,"strings":{"originTime":false}
        }));
        assert_eq!(malformed["kind"], "invalidUpdates");
        assert_eq!(
            whews_positive_report_number(
                &json!({"updates":text("4.9"), "numberTypes":{"updates":"double"}}),
                true
            ),
            Ok(1)
        );
    }

    #[test]
    fn whews_cea_projection_preserves_single_rounding_and_missing_report_clock() {
        let text = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let dto = project_cea_report(&json!({
            "EventID":text(" upper "), "id":text("base"),
            "epiIntensity":text("6.49"), "maxMmi":text("MMI XII"),
            "OriginTime":true, "createTime":true, "reportTime":true,
            "strings":{"OriginTime":true}, "isWarn":true, "cancel":true, "final":true
        }));
        assert_eq!(dto["eventId"], json!(text(" upper ")));
        assert_eq!(dto["intensity"], 6.49);
        assert_eq!(dto["className"], "yellow");
        assert_eq!(dto["isWarn"], false);
        assert_eq!(dto["isCanceled"], false);
        assert_eq!(dto["isFinal"], false);
        assert!(dto.get("reportTimeKey").is_none());
        // CEA leaves maxMMI before maxMmi (unlike the competing KMA alias).
        let threshold = project_cea_report(&json!({
            "maxMMI":text("6.5"), "maxMmi":text("MMI XII"), "isFinal":true
        }));
        assert_eq!(threshold["intensity"], 6.5);
        assert_eq!(threshold["isWarn"], true);
        assert_eq!(threshold["isFinal"], true);
    }

    #[test]
    fn whews_cwa_keeps_warning_on_flag_cancel_and_trimmed_text_aliases() {
        let text = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let dto = project_cwa_report(&json!({
            "EventID":text(" upper "),
            "id":text("raw"),
            "isCancel":true,
            "MaxIntensity":text(" 5強 "),
            "warnAreaType":"list",
            "Depth":text("-0.0"),
            "isFinal":false,
            "final":true
        }));
        assert_eq!(dto["eventId"], json!(text("upper")));
        assert_eq!(dto["isWarn"], true);
        assert_eq!(dto["isFinal"], true);
        assert_eq!(dto["isCanceled"], true);
        assert_eq!(dto["className"], "dark-gray");
        assert_eq!(dto["warnAreaType"], "none");
        assert!(dto["depth"].as_f64().unwrap().is_sign_negative());
        assert_eq!(
            project_cwa_report(&json!({"MaxIntensity":text(" Cancel ")}))["isCanceled"],
            true
        );
        assert_eq!(
            project_cwa_report(&json!({"MaxIntensity":text("cancel")}))["isCanceled"],
            false
        );
    }

    #[test]
    fn whews_kma_fe_respects_ready_custom_and_empty_views() {
        let text = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let command = |ready, custom: &str, lat, lng| {
            json!({
                "latitude":lat, "longitude":lng,
                "nativeDetailReady":ready, "customDetail":text(custom),
                "fallback":text("原地名"),
            })
        };
        let lookup =
            |value: Value| String::from_utf16(&project_kma_fe_location(&value).unwrap()).unwrap();
        let base = lookup(command(false, "", 37.575, 126.98));
        assert_ne!(base, "韩国首尔特别市附近");
        assert_eq!(
            lookup(command(true, "", 37.575, 126.98)),
            "韩国首尔特别市附近"
        );
        assert_eq!(
            lookup(command(false, "自定义区域", 37.575, 126.98)),
            "自定义区域附近"
        );
        assert_eq!(lookup(command(false, "", 0.0, 0.0)), "原地名");
        assert_eq!(lookup(command(true, "", 91.0, 180.0)), "原地名");
        assert!(lookup(command(false, "", 90.0, 180.0)).ends_with("附近"));
    }

    #[test]
    fn whews_kma_keeps_old_intensity_labels_clock_keys_and_flags() {
        let text = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let dto = project_kma_report(&json!({
            "id":text("2021007178"),
            "depth":text("0"),
            "latitude":text("33.15"),
            "longitude":text("126.24"),
            "placename_zh":text(" 济州近海岛屿 "),
            "maxMMI":text("6"),
            "shockTime":true,
            "originTime":true,
            "createTime":true,
            "updateTime":true,
            "maxMmiLabel":text(" Ⅵ "),
            "cancel":true,
            "isWarn":false,
            "areas":[text(" 济州 "),text("济州"),text("—")]
        }));
        assert_eq!(dto["depthText"], "深度: 0km");
        assert_eq!(dto["hypocenter"], json!(text("济州近海岛屿")));
        assert_eq!(dto["reportedLabel"], json!(text("Ⅵ")));
        assert_eq!(dto["className"], "yellow");
        assert_eq!(dto["areas"], json!([text("济州")]));
        assert_eq!(dto["originKeys"], json!(["shockTime", "originTime"]));
        assert_eq!(
            dto["reportKeys"],
            json!(["createTime", "updateTime", "updateTime"])
        );
        assert_eq!(dto["isCanceled"], false);
        assert_eq!(dto["isWarn"], false);
    }

    #[test]
    fn jma_ordinary_shindo_keeps_old_exact_and_cleaned_distinction() {
        let check = |raw: &str, text: &str, color| {
            let (units, actual) = jma_shindo(Some(raw.encode_utf16().collect()));
            assert_eq!(String::from_utf16(units.as_slice()).unwrap(), text);
            assert_eq!(actual, color);
        };
        check("5強級", "5+", "dark-orange");
        check("6−", "6-", "red");
        check("7級", "7級", "dark-gray");
        check("unknown", "-", "dark-gray");
        check(" other ", " other ", "dark-gray");
        assert_eq!(jma_shindo(None), (vec![45], "gray"));
    }

    #[test]
    fn whews_jma_projection_uses_legacy_cancel_flags_and_alias_precedence() {
        let units = |text: &str| text.encode_utf16().collect::<Vec<_>>();
        assert_eq!(
            project_jma_report(&json!({"cancel":true,"isCancel":false}))["kind"],
            "ordinary"
        );
        assert_eq!(
            project_jma_report(&json!({"cancel":true,"isTraining":true}))["kind"],
            "training"
        );
        let projection = project_jma_report(&json!({
            "cancel": true,
            "EventID": units("UPPER"),
            "id": units("derived"),
            "serial": units("21"),
            "shockTime": true,
            "originTime": true,
            "createTime": true,
            "AnnouncedTime": true,
            "Magunitude": units("-0.0"),
            "magnitude": units("8"),
            "isPLUM": true
        }));
        assert_eq!(projection["kind"], "cancel");
        assert_eq!(projection["eventId"], json!(units("UPPER")));
        assert_eq!(projection["originTimeKey"], "shockTime");
        assert_eq!(projection["reportTimeKey"], "createTime");
        assert_eq!(projection["isAssumption"], true);
        assert!(projection["magnitude"].as_f64().unwrap().is_sign_negative());
        assert_eq!(
            project_jma_report(&json!({"cancel":true,"mag":units("inf")}))["magnitude"].as_f64(),
            Some(-1.0)
        );
        assert_eq!(
            project_jma_report(&json!({"cancel":true,"mag":units("Infinity")}))["magnitude"],
            "Infinity"
        );
    }

    #[test]
    fn jma_older_duplicate_still_marks_and_suppresses_selected_row() {
        let body: Value = serde_json::from_str(include_str!(
            "../../../test/fixtures/jma_tsunami/whews.cleared_20261018.original.json"
        ))
        .unwrap();
        let frame = json!({"source":"jma_tsunami","Data":body});
        let wire = serde_json::to_vec(&frame).unwrap();
        let twice = serde_json::to_vec(&json!([frame, frame])).unwrap();
        let once = serde_json::to_vec(&json!([frame])).unwrap();
        let mut owner = Ingress::default();
        unsafe {
            assert_eq!(
                rq_whews_jma_snapshot_prepare(&mut owner, twice.as_ptr(), twice.len()),
                1
            );
            assert_eq!(owner.jma_selected, HashSet::from([1]));
            assert_eq!(
                rq_whews_jma_snapshot_visit(&mut owner, 0, wire.as_ptr(), wire.len()),
                0
            );
            assert_eq!(
                rq_whews_jma_snapshot_visit(&mut owner, 1, wire.as_ptr(), wire.len()),
                0
            );
            let mut fresh = Ingress::default();
            assert_eq!(
                rq_whews_jma_snapshot_prepare(&mut fresh, once.as_ptr(), once.len()),
                1
            );
            assert_eq!(
                rq_whews_jma_snapshot_visit(&mut fresh, 0, wire.as_ptr(), wire.len()),
                1
            );
        }
    }

    #[test]
    fn snapshot_order_and_fifo_commit_use_unmutated_seen_set_for_selection() {
        let mut owner = Ingress::default();
        let row = |index, source, key, number, time, preferred| {
            json!({
                "index": index,
                "group": source,
                "wire": {"source": source, "md5": key},
                "report": {"id": source, "number": number, "time": time},
                "dataMap": true,
                "numberedPreferred": preferred,
                "legacyWinner": false,
            })
        };
        let cat_old = row(3, "cat_tsunami", "fixed", 1, 100, true);
        let cat_new = row(8, "cat_tsunami", "fixed", 2, 99, true);
        let cwa = row(6, "cwa_tsunami", "other", 1, 100, true);
        owner.pending.add(&cat_old).unwrap();
        owner.pending.add(&cwa).unwrap();
        owner.pending.add(&cat_new).unwrap();
        let mut output = [0; 3];
        let finish = |owner: &mut Ingress, output: &mut [usize; 3]| unsafe {
            rq_whews_tsunami_snapshot_finish(owner, output.as_mut_ptr(), output.len())
        };
        assert_eq!(finish(&mut owner, &mut output), 2);
        assert_eq!(&output[..2], &[8, 6]);
        assert_eq!(owner.order.len(), 2);
        assert_eq!(owner.order[0], "cat_tsunami|fixed");
        owner.pending.add(&cat_old).unwrap();
        owner.pending.add(&cwa).unwrap();
        assert_eq!(finish(&mut owner, &mut output), 0);
    }

    #[test]
    fn cat_cwa_same_event_number_precedes_clock_and_other_events_use_clock() {
        let prefer = |old, new| prefer_snapshot_report(&json!({"previous": old, "next": new}));
        assert_eq!(
            prefer(
                json!({"id":"a","number":1,"time":20}),
                json!({"id":"a","number":2,"time":10})
            ),
            Some(true)
        );
        assert_eq!(
            prefer(
                json!({"id":"a","number":2,"time":20}),
                json!({"id":"a","time":30})
            ),
            Some(false)
        );
        assert_eq!(
            prefer(
                json!({"id":"a","number":8,"time":20}),
                json!({"id":"b","number":1,"time":30})
            ),
            Some(true)
        );
        assert_eq!(
            prefer(
                json!({"id":"a","number":2,"time":20}),
                json!({"id":"a","number":2})
            ),
            Some(false)
        );
        assert_eq!(
            prefer(json!({"id":"a","number":2}), json!({"id":"a","number":2})),
            Some(true)
        );
        assert_eq!(
            prefer(
                json!({"id":"a","number":2,"time":20}),
                json!({"id":"a","number":2,"time":20})
            ),
            Some(true)
        );
    }

    #[test]
    fn aliases_null_precedence_cancellation_and_missing_keys_are_legacy() {
        assert_eq!(
            key(&json!({"source":"\u{feff}  JMA-EEW  ", "md5":" x ", "cancel":true})),
            Some("jma_eew|x|cancel=true".into())
        );
        assert_eq!(
            key(
                &json!({"source":"kma_eew", "Data":{"ID":"  001  ", "ReportNum":" 2", "ReportTime":" t "}})
            ),
            Some("kma_eew|001| 2| t ".into())
        );
        assert_eq!(
            key(&json!({"source":" kma_eew ", "Data":{"id":"  ", "eventId":"fallback-blocked"}})),
            None
        );
        assert_eq!(
            key(
                &json!({"source":"kma_eew", "Data":{"id":null, "eventId":" fallback ", "updates":"", "serial":"7"}})
            ),
            Some("kma_eew|fallback||".into())
        );
        assert_eq!(
            key(&json!({"source":"jma_tsunami", "existingJmaTsunamiKey":"existing"})),
            Some("existing".into())
        );
        let mut owner = Ingress::default();
        assert!(owner.observe(&json!({"source":"jma_tsunami","existingJmaTsunamiKey":null})));
        let original = json!({"source":"jma_eew", "md5":"same", "cancel":false});
        let cancelled = json!({"source":"jma_eew", "md5":"same", "cancel":true});
        assert!(owner.observe(&original));
        assert!(owner.observe(&cancelled));
        assert!(!owner.observe(&original));
        assert!(!owner.observe(&cancelled));
    }

    #[test]
    fn duplicate_does_not_update_fifo_and_reset_is_per_source_session() {
        let frame = |i| json!({"source":"kma_eew","md5":format!("n-{i}")});
        let mut owner = Ingress::default();
        for i in 0..MAX_SEEN {
            assert!(owner.observe(&frame(i)));
        }
        assert!(!owner.observe(&frame(0)));
        assert!(owner.observe(&frame(MAX_SEEN)));
        assert!(!owner.keys.contains("kma_eew|n-0"));
        assert!(owner.keys.contains("kma_eew|n-1"));
        assert!(owner.observe(&frame(0)));
        assert!(!owner.keys.contains("kma_eew|n-1"));
        assert_eq!(owner.keys.len(), MAX_SEEN);
        assert_eq!(owner.order.len(), MAX_SEEN);
        assert!(Ingress::default().observe(&frame(0)));
    }
}

fn aggregate_product_route(input: &Value) -> i32 {
    // The raw, trimmed source is case-sensitive for the first family, just
    // as the old host. Normalized aliases are considered only afterwards.
    match input["raw"].as_str().unwrap_or_default() {
        "weatheralarm" => return 1,
        "tsunami" => return 2,
        "jma_tsunami" => return 3,
        "ptwc" => return 4,
        "ntwc" => return 5,
        "incois" => return 6,
        "cat_tsunami" => return 7,
        "cwa_tsunami" => return 8,
        _ => {}
    }
    let source = input["normalized"].as_str().unwrap_or_default();
    let capable = |name: &str| input["gates"][name] == true;
    match source {
        "jma_eew" if capable("jmaEew") => return 9,
        "kma_eew" if capable("kmaEew") => return 10,
        "cwa_eew" if capable("cwaEew") => return 11,
        "cea" | "cea_pr" if capable("cea") => return 12,
        "sa_eew" if capable("sa") => return 13,
        "kma" if capable("kma") => return 14,
        "jma" if capable("jma") && input["jmaVxse53"] == true => return 15,
        "early_est" if capable("earlyEst") => return 16,
        "va" if capable("vaLegacySubtype") => return 17,
        "va" if capable("vaFull") => return 18,
        "emsc" if capable("emsc") => return 19,
        _ => {}
    }
    if capable("specialized") { return 20; }
    if capable("generic") { return 21; }
    match source {
        "cenc" if capable("cenc") => 22,
        "usgs" if capable("usgs") => 23,
        "cwa" if capable("cwa") => 24,
        _ => 0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn rq_whews_aggregate_product_route_v1(
    bytes: *const u8,
    length: usize,
) -> i32 {
    if bytes.is_null() || length > isize::MAX as usize { return -1; }
    let input = unsafe { std::slice::from_raw_parts(bytes, length) };
    match serde_json::from_slice::<Value>(input) {
        Ok(frame) => aggregate_product_route(&frame),
        Err(_) => -1,
    }
}

#[cfg(test)]
mod aggregate_product_route_tests {
    use super::aggregate_product_route as route;
    use serde_json::json;

    #[test]
    fn case_sensitive_first_routes_and_exact_priority() {
        assert_eq!(route(&json!({"raw":"weatheralarm","normalized":"weatheralarm","gates":{"generic":true}})), 1);
        assert_eq!(route(&json!({"raw":"WeatherAlarm","normalized":"weatheralarm"})), 0);
        assert_eq!(route(&json!({"raw":"jma_tsunami","normalized":"jma_tsunami","gates":{"generic":true}})), 3);
        assert_eq!(route(&json!({"raw":"JMA-EEW","normalized":"jma_eew","gates":{"jmaEew":true}})), 9);
        assert_eq!(route(&json!({"raw":"jma","normalized":"jma","jmaVxse53":false,"gates":{"jma":true}})), 0);
        assert_eq!(route(&json!({"raw":"va","normalized":"va","gates":{"vaLegacySubtype":true,"vaFull":true}})), 17);
        assert_eq!(route(&json!({"raw":"va","normalized":"va","gates":{"vaFull":true}})), 18);
        assert_eq!(route(&json!({"raw":"emsc","normalized":"emsc","gates":{"emsc":true,"generic":true}})), 19);
        assert_eq!(route(&json!({"raw":"cenc","normalized":"cenc","gates":{"cenc":true,"specialized":true}})), 20);
        assert_eq!(route(&json!({"raw":"cwa","normalized":"cwa","gates":{"cwa":true}})), 24);
    }
}
