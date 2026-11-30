use chrono::{DateTime, FixedOffset, TimeZone, Utc};
use md5::{Digest as Md5Digest, Md5};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::time::Instant;

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Station {
    pub latitude: f64,
    pub longitude: f64,
}

impl Station {
    pub fn to_json(self) -> Value {
        json!({
            "latitude": self.latitude,
            "longitude": self.longitude,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FrameHeader {
    pub station_table_changed: bool,
    pub phase: u8,
    pub phase_bits: u8,
    pub event_id: String,
}

#[derive(Clone, Debug)]
pub struct Fetched {
    pub status: u16,
    pub body: Vec<u8>,
    pub headers: BTreeMap<String, String>,
    pub round_trip_seconds: f64,
}

#[derive(Debug, Clone)]
pub enum KmaParseError {
    UpstreamContent(String),
    Decode { message: String, partial: Value },
    Other(String),
}

impl KmaParseError {
    pub fn reason_code(&self) -> String {
        match self {
            KmaParseError::UpstreamContent(r) => r.clone(),
            _ => "decode_failed".to_string(),
        }
    }

    pub fn message(&self) -> String {
        match self {
            KmaParseError::UpstreamContent(r) => format!("KMA returned non-binary content: {}", r),
            KmaParseError::Decode { message, .. } => message.clone(),
            KmaParseError::Other(m) => m.clone(),
        }
    }
}

pub fn reject_html_response(
    body: &[u8],
    headers: Option<&BTreeMap<String, String>>,
) -> Result<(), KmaParseError> {
    let content_type = headers
        .and_then(|h| {
            h.iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("content-type"))
                .map(|(_, v)| v.split(';').next().unwrap_or("").trim().to_ascii_lowercase())
        })
        .unwrap_or_default();

    let slice = &body[..body.len().min(256)];
    let slice = slice.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(slice);
    let trimmed = trim_ascii_start(slice).to_ascii_lowercase();

    let is_html_ct = content_type == "text/html" || content_type == "application/xhtml+xml";
    let is_html_prefix = trimmed.starts_with(b"<!doctype html")
        || trimmed.starts_with(b"<html")
        || trimmed.starts_with(b"<br>")
        || trimmed.starts_with(b"<br/>")
        || trimmed.starts_with(b"<br />");

    if !is_html_ct && !is_html_prefix {
        return Ok(());
    }

    let reason = if contains_subslice(body, b"waf_captcha_value") {
        "upstream_captcha_html"
    } else if contains_subslice(body, b"Web firewall security policies") {
        "upstream_firewall_html"
    } else {
        "upstream_html_response"
    };
    Err(KmaParseError::UpstreamContent(reason.to_string()))
}

fn trim_ascii_start(mut bytes: &[u8]) -> &[u8] {
    while let Some((first, rest)) = bytes.split_first() {
        if first.is_ascii_whitespace() {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

fn contains_subslice(haystack: &[u8], needle: &[u8]) -> bool {
    if needle.is_empty() {
        return true;
    }
    haystack.windows(needle.len()).any(|w| w == needle)
}

#[derive(Clone, Debug)]
pub struct KmaServerClock {
    server_epoch_at_sync: Option<f64>,
    monotonic_at_sync: Option<Instant>,
    pub last_sync_utc: Option<DateTime<Utc>>,
    pub last_round_trip_seconds: Option<f64>,
}

impl Default for KmaServerClock {
    fn default() -> Self {
        Self::new()
    }
}

impl KmaServerClock {
    pub fn new() -> Self {
        Self {
            server_epoch_at_sync: None,
            monotonic_at_sync: None,
            last_sync_utc: None,
            last_round_trip_seconds: None,
        }
    }

    pub fn is_synced(&self) -> bool {
        self.server_epoch_at_sync.is_some()
    }

    pub fn update(
        &mut self,
        st_header: Option<&str>,
        request_started: Instant,
        response_received: Instant,
    ) -> bool {
        let Some(st) = st_header else {
            return false;
        };
        let Ok(server_epoch) = st.trim().parse::<f64>() else {
            return false;
        };
        if !(1_500_000_000.0 < server_epoch && server_epoch < 4_000_000_000.0) {
            return false;
        }
        let round_trip = response_received
            .saturating_duration_since(request_started)
            .as_secs_f64();
        let midpoint = request_started + std::time::Duration::from_secs_f64(round_trip / 2.0);
        self.server_epoch_at_sync = Some(server_epoch);
        self.monotonic_at_sync = Some(midpoint);
        let secs = server_epoch.trunc() as i64;
        let nanos = ((server_epoch.fract() * 1_000_000_000.0).round() as u32).min(999_999_999);
        self.last_sync_utc = Utc.timestamp_opt(secs, nanos).single();
        self.last_round_trip_seconds = Some(round_trip);
        true
    }

    pub fn now_epoch(&self) -> Option<f64> {
        let base = self.server_epoch_at_sync?;
        let sync_inst = self.monotonic_at_sync?;
        Some(base + Instant::now().saturating_duration_since(sync_inst).as_secs_f64())
    }

    pub fn now_ms(&self) -> Option<i64> {
        self.now_epoch().map(|e| (e * 1000.0) as i64)
    }
}

pub fn decode_header(data: &[u8]) -> Result<FrameHeader, KmaParseError> {
    if data.len() < 4 {
        return Err(KmaParseError::Other(format!(
            "KMA frame is shorter than the 4-byte header: {}",
            data.len()
        )));
    }
    let word = u32::from_be_bytes([data[0], data[1], data[2], data[3]]);
    let station_table_changed = ((word >> 31) & 1) != 0;
    let phase_bits = ((word >> 29) & 0b11) as u8;
    let phase = match phase_bits {
        0b00 => 1,
        0b10 => 2,
        0b11 => 3,
        _ => 4,
    };
    let event_suffix = word & ((1 << 26) - 1);
    Ok(FrameHeader {
        station_table_changed,
        phase,
        phase_bits,
        event_id: format!("20{}", event_suffix),
    })
}

fn read_bits(data: &[u8], offset: usize, width: usize) -> u32 {
    let mut value = 0u32;
    for idx in offset..offset + width {
        let bit = (data[idx / 8] >> (7 - (idx % 8))) & 1;
        value = (value << 1) | (bit as u32);
    }
    value
}

pub fn decode_stations(data: &[u8]) -> Result<Vec<Station>, KmaParseError> {
    let total_bits = data.len() * 8;
    if total_bits < 20 {
        return Err(KmaParseError::Other(
            "KMA station table doesn't contain a complete station".to_string(),
        ));
    }
    let mut stations = Vec::with_capacity(total_bits / 20);
    let mut offset = 0;
    while offset + 20 <= total_bits {
        let lat_raw = read_bits(data, offset, 10);
        let lon_raw = read_bits(data, offset + 10, 10);
        let latitude = 30.0 + (lat_raw as f64) / 100.0;
        let longitude_base = if (lat_raw, lon_raw) == (748, 89) || (lat_raw, lon_raw) == (751, 81) {
            130.0
        } else {
            120.0
        };
        let longitude = longitude_base + (lon_raw as f64) / 100.0;
        if !(30.0..=40.0).contains(&latitude) || !(120.0..=132.0).contains(&longitude) {
            return Err(KmaParseError::Decode {
                message: format!(
                    "invalid KMA station coordinate at bit {}: {}, {}",
                    offset, latitude, longitude
                ),
                partial: json!({
                    "stations": stations.iter().map(|s: &Station| s.to_json()).collect::<Vec<_>>(),
                    "invalidCoordinate": {
                        "bitOffset": offset,
                        "latitude": latitude,
                        "longitude": longitude,
                    }
                }),
            });
        }
        let lat_rounded = (latitude * 100.0).round() / 100.0;
        let lon_rounded = (longitude * 100.0).round() / 100.0;
        stations.push(Station {
            latitude: lat_rounded,
            longitude: lon_rounded,
        });
        offset += 20;
    }
    Ok(stations)
}

pub fn decode_raw_levels(frame: &[u8], station_count: usize) -> Result<Vec<i32>, KmaParseError> {
    if station_count == 0 {
        return Err(KmaParseError::Other(
            "station_count must be positive".to_string(),
        ));
    }
    let mut nibbles = Vec::with_capacity(station_count + 2);
    for &byte in frame.get(4..).unwrap_or(&[]) {
        nibbles.push((byte >> 4) as i32);
        nibbles.push((byte & 0x0F) as i32);
        if nibbles.len() >= station_count {
            nibbles.truncate(station_count);
            return Ok(nibbles);
        }
    }
    Err(KmaParseError::Decode {
        message: format!(
            "KMA frame contains {} levels for {} stations",
            nibbles.len(),
            station_count
        ),
        partial: json!({ "rawMmi": nibbles }),
    })
}

pub fn frame_level_capacity(frame: &[u8]) -> usize {
    frame.len().saturating_sub(4) * 2
}

pub fn fan_compatible_mmi(raw_level: i32) -> Result<i32, KmaParseError> {
    match raw_level {
        0 => Ok(-3),
        1 => Ok(-2),
        12..=15 => Ok(raw_level - 13),
        2..=11 => Ok(raw_level),
        _ => Err(KmaParseError::Other(format!(
            "KMA raw level is outside 0..15: {}",
            raw_level
        ))),
    }
}

pub fn canonical_data_md5(timestamp_kst: &str, mmi: &[i32]) -> String {
    // Must match Python: json.dumps({"timestamp": timestamp_kst, "mmi": mmi}, sort_keys=True, separators=(",", ":"))
    let mmi_str = mmi
        .iter()
        .map(|v| v.to_string())
        .collect::<Vec<_>>()
        .join(",");
    let canonical = format!(r#"{{"mmi":[{}],"timestamp":"{}"}}"#, mmi_str, timestamp_kst);
    let mut hasher = Md5::new();
    hasher.update(canonical.as_bytes());
    let digest = hasher.finalize();
    let mut out = String::with_capacity(32);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{:02x}", b);
    }
    out
}

pub fn format_kst_timestamp(stamp_utc: DateTime<Utc>) -> String {
    let kst = FixedOffset::east_opt(9 * 3600).unwrap();
    stamp_utc
        .with_timezone(&kst)
        .format("%Y-%m-%d %H:%M:%S")
        .to_string()
}

pub fn format_kst_iso(stamp_utc: DateTime<Utc>) -> String {
    let kst = FixedOffset::east_opt(9 * 3600).unwrap();
    stamp_utc.with_timezone(&kst).to_rfc3339()
}
