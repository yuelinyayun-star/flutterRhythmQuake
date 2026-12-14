use chrono::{DateTime, FixedOffset, TimeZone, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, VecDeque};
use std::time::Instant;

pub const DEFAULT_CEA_APP_ID: &str = "dkcxbftqof0h";
pub const DEFAULT_CEA_CDN_URL: &str = "https://dzyj.cenc.ac.cn/api/earthquake/event/cdn/v1/list";
pub const DEFAULT_CEA_YJFW_URL: &str = "https://yjfw.cenc.ac.cn/api/earthquake/event/v1/list";
pub const DEFAULT_CEA_VERSION_URL: &str = "https://yjfw.cenc.ac.cn/api/earthquake/event/v1/version";

#[derive(Debug, Clone)]
pub struct CeaRecord {
    pub id: String,
    pub event_id: String,
    pub serial_number: u64,
    pub origin_unix: i64,
    pub origin_utc: DateTime<Utc>,
    pub origin_cst_str: String,
    pub fingerprint: String,
    pub raw_item: Value,
    pub converted: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CeaCompareEntry {
    pub fingerprint: String,
    pub event_id: String,
    pub record_id: String,
    pub serial_number: u64,
    pub location: String,
    pub magnitude: f64,
    pub origin_time_cst: String,
    pub origin_time_utc: String,
    pub cdn_received_at_utc: Option<String>,
    pub cdn_received_at_cst: Option<String>,
    pub cdn_received_ms: Option<i64>,
    pub yjfw_received_at_utc: Option<String>,
    pub yjfw_received_at_cst: Option<String>,
    pub yjfw_received_ms: Option<i64>,
    /// Positive means yjfw-post arrived earlier than cenc-cdn (cdn_ms - yjfw_ms).
    pub delta_ms: Option<i64>,
    pub winner: String,
}

#[derive(Debug)]
pub struct CeaSourceMetrics {
    pub status: String,
    pub http_status: Option<u16>,
    pub latency_ms: Option<f64>,
    pub eo_cache_status: Option<String>,
    pub etag: Option<String>,
    pub cache_age: Option<u64>,
    pub last_poll_at: Option<Instant>,
    pub last_success_at: Option<Instant>,
    pub last_error: Option<String>,
    pub total_from_upstream: Option<u64>,
    pub polls_total: u64,
    pub polls_ok: u64,
    pub polls_304: u64,
    pub consecutive_429: u32,
    pub backoff_until: Option<Instant>,
    pub seen_fingerprints: VecDeque<String>,
    pub recent_upstream_pushes: VecDeque<Value>,
    pub history: VecDeque<u8>,
}

impl Default for CeaSourceMetrics {
    fn default() -> Self {
        Self {
            status: "starting".to_string(),
            http_status: None,
            latency_ms: None,
            eo_cache_status: None,
            etag: None,
            cache_age: None,
            last_poll_at: None,
            last_success_at: None,
            last_error: None,
            total_from_upstream: None,
            polls_total: 0,
            polls_ok: 0,
            polls_304: 0,
            consecutive_429: 0,
            backoff_until: None,
            seen_fingerprints: VecDeque::new(),
            recent_upstream_pushes: VecDeque::new(),
            history: VecDeque::new(),
        }
    }
}

impl CeaSourceMetrics {
    pub fn push_history(&mut self, ok: u8) {
        if self.history.len() >= 30 {
            self.history.pop_front();
        }
        self.history.push_back(ok);
    }

    pub fn uptime_percent(&self) -> f64 {
        if self.history.is_empty() {
            return if self.status == "ok" { 100.0 } else { 0.0 };
        }
        let ok_count = self.history.iter().filter(|&&v| v == 1).count();
        (ok_count as f64) * 100.0 / (self.history.len() as f64)
    }

    pub fn remember_fingerprint(&mut self, fp: String) {
        if self.seen_fingerprints.iter().any(|x| x == &fp) {
            return;
        }
        if self.seen_fingerprints.len() >= 128 {
            self.seen_fingerprints.pop_front();
        }
        self.seen_fingerprints.push_back(fp);
    }

    pub fn has_seen(&self, fp: &str) -> bool {
        self.seen_fingerprints.iter().any(|x| x == fp)
    }

    pub fn push_recent_upstream(&mut self, entry: Value) {
        if self.recent_upstream_pushes.len() >= 5 {
            self.recent_upstream_pushes.pop_back();
        }
        self.recent_upstream_pushes.push_front(entry);
    }

    pub fn health_json(
        &self,
        enabled: bool,
        include_admin: bool,
        endpoint: &str,
        poll_secs: f64,
    ) -> Value {
        let last_poll_age = self
            .last_poll_at
            .map(|t| (t.elapsed().as_secs_f64() * 10.0).round() / 10.0);
        let mut payload = json!({
            "status": if !enabled { "disabled" } else { self.status.as_str() },
            "enabled": enabled,
            "httpStatus": self.http_status,
            "latencyMs": self.latency_ms,
            "uptimePercent": (self.uptime_percent() * 10.0).round() / 10.0,
            "history": self.history.iter().copied().collect::<Vec<u8>>(),
            "lastPollAgeSeconds": last_poll_age,
            "totalFromUpstream": self.total_from_upstream,
            "lastError": self.last_error,
        });
        if include_admin {
            if let Some(obj) = payload.as_object_mut() {
                obj.insert("endpoint".to_string(), json!(endpoint));
                obj.insert("pollSeconds".to_string(), json!(poll_secs));
                obj.insert("eoCacheStatus".to_string(), json!(self.eo_cache_status));
                obj.insert("etag".to_string(), json!(self.etag));
                obj.insert("cacheAgeSeconds".to_string(), json!(self.cache_age));
                obj.insert("pollsTotal".to_string(), json!(self.polls_total));
                obj.insert("pollsOk".to_string(), json!(self.polls_ok));
                obj.insert("polls304".to_string(), json!(self.polls_304));
                let backoff_rem = self
                    .backoff_until
                    .and_then(|t| t.checked_duration_since(Instant::now()))
                    .map(|d| (d.as_secs_f64() * 10.0).round() / 10.0);
                obj.insert("backoffRemainingSeconds".to_string(), json!(backoff_rem));
            }
        }
        payload
    }
}

#[derive(Debug, Default)]
pub struct CeaRuntimeState {
    pub cdn: CeaSourceMetrics,
    pub yjfw: CeaSourceMetrics,
    pub events_archived: u64,
    pub latest_event: Option<Value>,
    pub latest_raw_item: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub recent_events: Vec<Value>,
    pub broadcast_fingerprints: VecDeque<String>,
    pub comparisons: VecDeque<CeaCompareEntry>,
    pub warning_version: Option<String>,
    pub report_version: Option<String>,
    pub version_error: Option<String>,
}

impl CeaRuntimeState {
    pub fn remember_broadcast(&mut self, fp: String) {
        if self.broadcast_fingerprints.iter().any(|x| x == &fp) {
            return;
        }
        if self.broadcast_fingerprints.len() >= 128 {
            self.broadcast_fingerprints.pop_front();
        }
        self.broadcast_fingerprints.push_back(fp);
    }

    pub fn has_broadcast(&self, fp: &str) -> bool {
        self.broadcast_fingerprints.iter().any(|x| x == fp)
    }

    pub fn upsert_comparison(
        &mut self,
        record: &CeaRecord,
        source_kind: &str,
        received_at_utc: DateTime<Utc>,
    ) -> CeaCompareEntry {
        let received_utc_str = received_at_utc.to_rfc3339();
        let received_cst_str = format_cst_ms(received_at_utc);
        let received_ms = received_at_utc.timestamp_millis();

        if let Some(existing) = self
            .comparisons
            .iter_mut()
            .find(|c| c.fingerprint == record.fingerprint)
        {
            if source_kind == "cenc-cdn" && existing.cdn_received_ms.is_none() {
                existing.cdn_received_at_utc = Some(received_utc_str);
                existing.cdn_received_at_cst = Some(received_cst_str);
                existing.cdn_received_ms = Some(received_ms);
            } else if source_kind == "yjfw-post" && existing.yjfw_received_ms.is_none() {
                existing.yjfw_received_at_utc = Some(received_utc_str);
                existing.yjfw_received_at_cst = Some(received_cst_str);
                existing.yjfw_received_ms = Some(received_ms);
            }
            if let (Some(cdn_ms), Some(yjfw_ms)) =
                (existing.cdn_received_ms, existing.yjfw_received_ms)
            {
                existing.delta_ms = Some(cdn_ms - yjfw_ms);
                existing.winner = if yjfw_ms < cdn_ms {
                    "yjfw-post".to_string()
                } else if cdn_ms < yjfw_ms {
                    "cenc-cdn".to_string()
                } else {
                    "tie".to_string()
                };
            }
            return existing.clone();
        }

        let loc = record
            .converted
            .get("HypoCenter")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let mag = record
            .converted
            .get("Magnitude")
            .and_then(|v| v.as_f64())
            .unwrap_or(0.0);

        let entry = CeaCompareEntry {
            fingerprint: record.fingerprint.clone(),
            event_id: record.event_id.clone(),
            record_id: record.id.clone(),
            serial_number: record.serial_number,
            location: loc,
            magnitude: mag,
            origin_time_cst: record.origin_cst_str.clone(),
            origin_time_utc: record.origin_utc.to_rfc3339(),
            cdn_received_at_utc: if source_kind == "cenc-cdn" {
                Some(received_utc_str.clone())
            } else {
                None
            },
            cdn_received_at_cst: if source_kind == "cenc-cdn" {
                Some(received_cst_str.clone())
            } else {
                None
            },
            cdn_received_ms: if source_kind == "cenc-cdn" {
                Some(received_ms)
            } else {
                None
            },
            yjfw_received_at_utc: if source_kind == "yjfw-post" {
                Some(received_utc_str)
            } else {
                None
            },
            yjfw_received_at_cst: if source_kind == "yjfw-post" {
                Some(received_cst_str)
            } else {
                None
            },
            yjfw_received_ms: if source_kind == "yjfw-post" {
                Some(received_ms)
            } else {
                None
            },
            delta_ms: None,
            winner: source_kind.to_string(),
        };
        if self.comparisons.len() >= 20 {
            self.comparisons.pop_back();
        }
        self.comparisons.push_front(entry.clone());
        entry
    }
}

pub fn older_than(event: &Value, previous: Option<&Value>) -> bool {
    let Some(prev) = previous else { return false };
    if event["EventID"] == prev["EventID"] {
        event["ReportNum"].as_u64() < prev["ReportNum"].as_u64()
    } else {
        event["OriginTime"].as_str() < prev["OriginTime"].as_str()
    }
}

pub fn format_cst(dt_utc: DateTime<Utc>) -> String {
    let cst = FixedOffset::east_opt(8 * 3600).unwrap();
    dt_utc
        .with_timezone(&cst)
        .format("%Y-%m-%d %H:%M:%S")
        .to_string()
}

pub fn format_cst_ms(dt_utc: DateTime<Utc>) -> String {
    let cst = FixedOffset::east_opt(8 * 3600).unwrap();
    dt_utc
        .with_timezone(&cst)
        .format("%Y-%m-%d %H:%M:%S%.3f")
        .to_string()
}

fn value_to_f64(v: &Value) -> Option<f64> {
    if let Some(n) = v.as_f64() {
        if n.is_finite() {
            return Some(n);
        }
    }
    if let Some(s) = v.as_str() {
        let trimmed = s.trim();
        if let Ok(n) = trimmed.parse::<f64>() {
            if n.is_finite() {
                return Some(n);
            }
        }
    }
    None
}

fn value_to_i64(v: &Value) -> Option<i64> {
    if let Some(n) = v.as_i64() {
        return Some(n);
    }
    if let Some(n) = v.as_u64() {
        return i64::try_from(n).ok();
    }
    if let Some(s) = v.as_str() {
        return s.trim().parse::<i64>().ok();
    }
    None
}

/// Convert one `spot_infos` entry from CENC into the
/// project's standard CEA EEW JSON format (compatible with `ceaEew` / `cenc_eew`).
/// When `depth` is absent or null, `Depth` is explicitly set to `0`.
pub fn parse_cenc_cdn_spot(item: &Value) -> Result<CeaRecord, String> {
    let obj = item
        .as_object()
        .ok_or_else(|| "CENC spot_infos item is not an object".to_string())?;

    let id = obj
        .get("id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "CENC item missing id".to_string())?
        .to_string();

    let event_id = obj
        .get("third_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&id)
        .to_string();

    let location = obj
        .get("location")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    let origin_unix = obj
        .get("created_at")
        .and_then(value_to_i64)
        .ok_or_else(|| "CENC item missing created_at".to_string())?;

    let origin_utc = Utc
        .timestamp_opt(origin_unix, 0)
        .single()
        .ok_or_else(|| format!("invalid created_at unix timestamp: {}", origin_unix))?;
    let origin_cst_str = format_cst(origin_utc);

    let magnitude = obj
        .get("level")
        .and_then(value_to_f64)
        .ok_or_else(|| "CENC item missing valid level".to_string())?;

    let latitude = obj
        .get("latitude")
        .and_then(value_to_f64)
        .ok_or_else(|| "CENC item missing valid latitude".to_string())?;

    let longitude = obj
        .get("longitude")
        .and_then(value_to_f64)
        .ok_or_else(|| "CENC item missing valid longitude".to_string())?;

    // Per project requirement: if `depth` is absent or null, emit `0`.
    let depth_value: Value = match obj.get("depth").and_then(value_to_f64) {
        Some(d) if (d.fract()).abs() < 1e-9 => json!(d as i64),
        Some(d) => json!(d),
        None => json!(0),
    };

    let serial_number = obj
        .get("serial_number")
        .and_then(value_to_i64)
        .filter(|&n| n > 0)
        .unwrap_or(1) as u64;

    let max_intensity = obj.get("epicenter_intensity").and_then(value_to_f64);

    let mut converted_map = Map::new();
    converted_map.insert("type".to_string(), json!("cenc_eew"));
    converted_map.insert("ID".to_string(), json!(id));
    converted_map.insert("EventID".to_string(), json!(event_id));
    converted_map.insert("ReportTime".to_string(), json!(origin_cst_str));
    converted_map.insert("ReportNum".to_string(), json!(serial_number));
    converted_map.insert("OriginTime".to_string(), json!(origin_cst_str));
    converted_map.insert("HypoCenter".to_string(), json!(location));
    converted_map.insert("Latitude".to_string(), json!(latitude));
    converted_map.insert("Longitude".to_string(), json!(longitude));
    converted_map.insert("Magnitude".to_string(), json!(magnitude));
    converted_map.insert("Depth".to_string(), depth_value.clone());
    if let Some(mi) = max_intensity {
        converted_map.insert("MaxIntensity".to_string(), json!(mi));
    }

    let fingerprint = format!(
        "{}|{}|{}|{}|{}|{}|{}|{}|{}",
        id,
        event_id,
        origin_unix,
        serial_number,
        magnitude,
        depth_value,
        latitude,
        longitude,
        max_intensity.map(|v| v.to_string()).unwrap_or_default()
    );

    Ok(CeaRecord {
        id,
        event_id,
        serial_number,
        origin_unix,
        origin_utc,
        origin_cst_str,
        fingerprint,
        raw_item: item.clone(),
        converted: Value::Object(converted_map),
    })
}

pub fn build_cea_archive_payload(
    record: &CeaRecord,
    transport: &str,
    endpoint: &str,
    raw_list_bytes: &[u8],
    received_at_utc: DateTime<Utc>,
    comparison: Option<&CeaCompareEntry>,
) -> (Value, BTreeMap<String, Vec<u8>>, String) {
    let received_cst = format_cst_ms(received_at_utc);
    let received_unix = received_at_utc.timestamp();
    let latency_secs = received_unix - record.origin_unix;

    let report = json!({
        "schemaVersion": 2,
        "source": "cea",
        "transport": transport,
        "endpoint": endpoint,
        "eventId": record.event_id,
        "recordId": record.id,
        "serialNumber": record.serial_number,
        "originTimeUtc": record.origin_utc.to_rfc3339(),
        "originTimeCst": record.origin_cst_str,
        "originUnixSeconds": record.origin_unix,
        "receivedAtUtc": received_at_utc.to_rfc3339(),
        "receivedAtCst": received_cst,
        "receivedUnixSeconds": received_unix,
        "receivedUnixMillis": received_at_utc.timestamp_millis(),
        "receiveLatencySeconds": latency_secs,
        "comparison": comparison,
        "rawItemJson": "raw/item.json",
        "rawResponseJson": "raw/response.json",
        "convertedJson": "converted.json",
        "convertedPayload": record.converted,
    });

    let mut origs = BTreeMap::new();
    origs.insert(
        "raw/item.json".to_string(),
        serde_json::to_vec_pretty(&record.raw_item).unwrap_or_default(),
    );
    origs.insert("raw/response.json".to_string(), raw_list_bytes.to_vec());
    origs.insert(
        "converted.json".to_string(),
        serde_json::to_vec_pretty(&record.converted).unwrap_or_default(),
    );

    let stamp_compact = record.origin_utc.format("%Y%m%dT%H%M%SZ").to_string();
    (report, origs, stamp_compact)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_cea_spot_with_and_without_depth() {
        let with_depth = json!({
            "id": "b5ryyaukuwwyy",
            "third_id": "202612081530.0001",
            "location": "甘肃甘南州迭部县",
            "level": "4.3",
            "depth": 5,
            "latitude": 34.083,
            "longitude": 103.268,
            "epicenter_intensity": 6.1,
            "serial_number": 1,
            "created_at": 1796715051
        });
        let rec = parse_cenc_cdn_spot(&with_depth).unwrap();
        assert_eq!(rec.converted["Depth"], 5);
        assert_eq!(rec.converted["Magnitude"], 4.3);

        let no_depth = json!({
            "id": "b5dotqngqzhyy",
            "third_id": "202612070326.0001",
            "location": "新疆吐鲁番市鄯善县",
            "level": "4.6",
            "latitude": 43.309,
            "longitude": 90.657,
            "epicenter_intensity": 6,
            "serial_number": 2,
            "created_at": 1796585191
        });
        let rec2 = parse_cenc_cdn_spot(&no_depth).unwrap();
        assert_eq!(rec2.converted["Depth"], 0);

        let mut rt = CeaRuntimeState::default();
        let t1 = Utc.timestamp_millis_opt(1796960855100).unwrap();
        let t2 = Utc.timestamp_millis_opt(1796960856850).unwrap();
        let c1 = rt.upsert_comparison(&rec, "yjfw-post", t1);
        assert_eq!(c1.winner, "yjfw-post");
        assert_eq!(c1.delta_ms, None);
        let c2 = rt.upsert_comparison(&rec, "cenc-cdn", t2);
        assert_eq!(c2.winner, "yjfw-post");
        assert_eq!(c2.delta_ms, Some(1750));

        assert!(older_than(&rec2.converted, Some(&rec.converted)));
        assert!(!older_than(&rec.converted, Some(&rec2.converted)));
    }
}
