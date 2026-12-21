use base64::Engine as _;
use chrono::{DateTime, Duration as ChronoDuration, TimeZone, Utc};
use futures_util::{SinkExt, StreamExt};
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc, Notify};

use crate::archive::{atomic_write_bytes, atomic_write_json, sha256_hex, BoundedArchive};
use crate::kma::{
    canonical_data_md5, decode_header, decode_raw_levels, decode_stations, fan_compatible_mmi,
    format_kst_iso, format_kst_timestamp, frame_level_capacity, reject_html_response, Fetched,
    FrameHeader, KmaParseError, KmaServerClock, Station,
};
use crate::proxy_monitor::{
    ProxyNodeConfig,
    compute_uptime_percent, push_health_sample, sanitize_public_error, HealthSample, ProxyNodeSnapshot,
    ProxyProbeMonitor, HEALTH_HISTORY_CAP,
};
use crate::sasmex::{
    canonical_json_fingerprint, event_is_current, is_quota_exhausted_code, parse_alert_list,
    parse_alert_summary, parse_cap_xml, parse_firestore_document, parse_sasno_event,
    parse_sidesis_message, parse_socket_io_frame, socket_url_with_engine_query, to_client_payload,
    WebChannelEvent, WebChannelFrameParser,
};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RuntimeConfig {
    pub host: String,
    pub port: u16,
    pub official_base_url: String,
    pub target_lag_seconds: i64,
    pub lag_retry_seconds: i64,
    pub request_timeout_seconds: f64,
    pub stale_after_seconds: f64,
    pub heartbeat_seconds: f64,
    pub max_clients: usize,
    pub access_token: String,
    pub admin_token: String,
    pub admin_username: String,
    pub admin_password: String,
    pub kma_enabled: bool,
    pub sasmex_enabled: bool,
    pub sasno_primary_source: String, // "firestore" or "socket-io"
    pub sasno_project_id: String,
    pub sasno_poll_seconds: f64,
    pub sasmex_base_url: String,
    pub sasmex_poll_seconds: f64,
    pub sasmex_timeout_seconds: f64,
    pub sasmex_stale_after_seconds: f64,
    pub sidesis_url: String,
    pub sidesis_reconnect_seconds: f64,
    pub sidesis_timeout_seconds: f64,
    pub sidesis_stale_after_seconds: f64,
    pub anomaly_directory: Option<PathBuf>,
    pub anomaly_max_pending_bytes: u64,
    pub sasmex_archive_directory: Option<PathBuf>,
    pub sasmex_archive_max_pending_bytes: u64,
    pub sasmex_compare_directory: Option<PathBuf>,
    pub dual_monitor_enabled: bool,
    pub cea_enabled: bool,
    pub cea_pr_enabled: bool,
    pub cea_pr_poll_seconds: f64,
    pub cea_version_url: String,
    pub cea_cdn_url: String,
    pub cea_yjfw_url: String,
    pub cea_poll_seconds: f64,
    pub cea_yjfw_poll_seconds: f64,
    pub cea_archive_directory: Option<PathBuf>,
    pub cea_archive_max_pending_bytes: u64,
    pub ui_theme: String,
}

impl RuntimeConfig {
    pub fn from_env() -> Self {
        let env_str = |k: &str, def: &str| {
            std::env::var(k)
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| def.to_string())
        };
        let env_opt_path = |k: &str| {
            std::env::var(k)
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
        };
        let access_token = std::env::var("KMA_RELAY_TOKEN")
            .unwrap_or_default()
            .trim()
            .to_string();
        // Admin token must be configured explicitly via RQ_ADMIN_TOKEN; never fall back to a
        // hardcoded secret or reuse the client access token.
        let admin_token = std::env::var("RQ_ADMIN_TOKEN")
            .unwrap_or_default()
            .trim()
            .to_string();
        let admin_username = env_str("RQ_ADMIN_USERNAME", "rhythmquake-admin");
        let admin_password = std::env::var("RQ_ADMIN_PASSWORD")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| admin_token.clone());

        Self {
            host: env_str("KMA_RELAY_HOST", "0.0.0.0"),
            port: env_str("KMA_RELAY_PORT", "8765").parse().unwrap_or(8765),
            official_base_url: env_str("KMA_PEWS_BASE_URL", "https://www.weather.go.kr/pews")
                .trim_end_matches('/')
                .to_string(),
            target_lag_seconds: env_str("KMA_TARGET_LAG_SECONDS", "1").parse().unwrap_or(1),
            lag_retry_seconds: env_str("KMA_LAG_RETRY_SECONDS", "2").parse().unwrap_or(2),
            request_timeout_seconds: env_str("KMA_REQUEST_TIMEOUT_SECONDS", "3")
                .parse()
                .unwrap_or(3.0),
            stale_after_seconds: env_str("KMA_STALE_AFTER_SECONDS", "5")
                .parse()
                .unwrap_or(5.0),
            heartbeat_seconds: env_str("KMA_HEARTBEAT_SECONDS", "25")
                .parse()
                .unwrap_or(25.0),
            max_clients: env_str("KMA_MAX_CLIENTS", "500").parse().unwrap_or(500),
            access_token,
            admin_token,
            admin_username,
            admin_password,
            kma_enabled: true,
            sasmex_enabled: true,
            sasno_primary_source: env_str("SASMEX_PRIMARY_SOURCE", "firestore"),
            sasno_project_id: env_str("SASNO_PROJECT_ID", "sasno-d79e1"),
            sasno_poll_seconds: env_str("SASNO_POLL_SECONDS", "5").parse().unwrap_or(5.0),
            sasmex_base_url: env_str("SASMEX_BASE_URL", "https://rss.sasmex.net")
                .trim_end_matches('/')
                .to_string(),
            sasmex_poll_seconds: env_str("SASMEX_POLL_SECONDS", "10").parse().unwrap_or(10.0),
            sasmex_timeout_seconds: env_str("SASMEX_REQUEST_TIMEOUT_SECONDS", "15")
                .parse()
                .unwrap_or(15.0),
            sasmex_stale_after_seconds: env_str("SASMEX_STALE_AFTER_SECONDS", "90")
                .parse()
                .unwrap_or(90.0),
            sidesis_url: env_str("SIDESIS_SOCKET_URL", "wss://sidesis.iigea.org/socket.io/"),
            sidesis_reconnect_seconds: env_str("SIDESIS_RECONNECT_SECONDS", "3")
                .parse()
                .unwrap_or(3.0),
            sidesis_timeout_seconds: env_str("SIDESIS_SOCKET_TIMEOUT_SECONDS", "20")
                .parse()
                .unwrap_or(20.0),
            sidesis_stale_after_seconds: env_str("SIDESIS_STALE_AFTER_SECONDS", "90")
                .parse()
                .unwrap_or(90.0),
            anomaly_directory: env_opt_path("KMA_ANOMALY_DIRECTORY"),
            anomaly_max_pending_bytes: env_str(
                "KMA_ANOMALY_MAX_PENDING_BYTES",
                &(64 * 1024 * 1024).to_string(),
            )
            .parse()
            .unwrap_or(64 * 1024 * 1024),
            sasmex_archive_directory: env_opt_path("SASMEX_ARCHIVE_DIRECTORY"),
            sasmex_archive_max_pending_bytes: env_str(
                "SASMEX_ARCHIVE_MAX_PENDING_BYTES",
                &(64 * 1024 * 1024).to_string(),
            )
            .parse()
            .unwrap_or(64 * 1024 * 1024),
            sasmex_compare_directory: env_opt_path("SASMEX_COMPARE_DIRECTORY"),
            dual_monitor_enabled: std::env::var("SASMEX_DUAL_MONITOR_ENABLED")
                .map(|v| v != "0" && !v.eq_ignore_ascii_case("false"))
                .unwrap_or(true),
            cea_enabled: std::env::var("CEA_ENABLED")
                .map(|v| v != "0" && !v.eq_ignore_ascii_case("false"))
                .unwrap_or(true),
            cea_pr_enabled: std::env::var("CEA_PR_ENABLED")
                .map(|v| v != "0" && !v.eq_ignore_ascii_case("false"))
                .unwrap_or(true),
            cea_pr_poll_seconds: env_str("CEA_PR_POLL_SECONDS", "31")
                .parse::<f64>().ok().filter(|v| v.is_finite()).unwrap_or(31.0).clamp(1.0, 300.0),
            cea_version_url: env_str("CEA_VERSION_URL", crate::cea::DEFAULT_CEA_VERSION_URL),
            cea_cdn_url: env_str("CEA_CDN_URL", crate::cea::DEFAULT_CEA_CDN_URL),
            cea_yjfw_url: env_str("CEA_YJFW_URL", crate::cea::DEFAULT_CEA_YJFW_URL),
            cea_poll_seconds: env_str("CEA_POLL_SECONDS", "1")
                .parse::<f64>()
                .unwrap_or(1.0)
                .clamp(0.5, 120.0),
            cea_yjfw_poll_seconds: env_str("CEA_YJFW_POLL_SECONDS", "1")
                .parse::<f64>()
                .unwrap_or(1.0)
                .clamp(0.5, 120.0),
            cea_archive_directory: env_opt_path("CEA_ARCHIVE_DIRECTORY"),
            cea_archive_max_pending_bytes: env_str(
                "CEA_ARCHIVE_MAX_PENDING_BYTES",
                &(64 * 1024 * 1024).to_string(),
            )
            .parse()
            .unwrap_or(64 * 1024 * 1024),
            ui_theme: env_str("RQ_UI_THEME", "zzz"),
        }
    }

    pub fn firestore_document_url(&self) -> String {
        format!(
            "https://firestore.googleapis.com/v1/projects/{}/databases/(default)/documents/app/events",
            self.sasno_project_id
        )
    }

    pub fn firestore_database_path(&self) -> String {
        format!("projects/{}/databases/(default)", self.sasno_project_id)
    }

    pub fn firestore_document_path(&self) -> String {
        format!("{}/documents/app/events", self.firestore_database_path())
    }

    pub fn firestore_listen_channel_url(&self) -> &'static str {
        "https://firestore.googleapis.com/google.firestore.v1.Firestore/Listen/channel"
    }

    pub fn primary_endpoint(&self) -> String {
        if self.sasno_primary_source == "firestore" {
            self.firestore_document_url()
        } else {
            self.sidesis_url.clone()
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct ClientInfo {
    pub id: u64,
    pub channel: String,
    pub remote_addr: String,
    pub connected_at_utc: String,
    pub messages_sent: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
struct PersistedProbeHistory {
    #[serde(default)]
    proxy_nodes: std::collections::HashMap<String, ProxyNodeSnapshot>,
    #[serde(default)]
    kma_history: Vec<HealthSample>,
    #[serde(default)]
    sasno_history: Vec<HealthSample>,
    #[serde(default)]
    sidesis_history: Vec<HealthSample>,
    #[serde(default)]
    cap_history: Vec<HealthSample>,
    #[serde(default)]
    jma_history: Vec<HealthSample>,
    #[serde(default)]
    jma_last_latency_ms: Option<f64>,
    #[serde(default)]
    client_history: Vec<ClientCountSample>,
}

pub const COMMISSION_FEED_CAP: usize = 10;
pub const RECENT_UPSTREAM_PUSHES_CAP: usize = 5;

#[derive(Clone, Debug, Serialize, Deserialize)]
struct PersistedCommissionPost {
    id: u64,
    timestamp_utc: String,
    channel: String,
    level: String,
    title: String,
    summary: String,
    payload: Value,
    #[serde(default)]
    admin_only: bool,
    #[serde(default)]
    public_title: Option<String>,
    #[serde(default)]
    public_summary: Option<String>,
}

impl From<&CommissionPost> for PersistedCommissionPost {
    fn from(p: &CommissionPost) -> Self {
        Self {
            id: p.id,
            timestamp_utc: p.timestamp_utc.clone(),
            channel: p.channel.clone(),
            level: p.level.clone(),
            title: p.title.clone(),
            summary: p.summary.clone(),
            payload: p.payload.clone(),
            admin_only: p.admin_only,
            public_title: p.public_title.clone(),
            public_summary: p.public_summary.clone(),
        }
    }
}

impl From<PersistedCommissionPost> for CommissionPost {
    fn from(p: PersistedCommissionPost) -> Self {
        Self {
            id: p.id,
            timestamp_utc: p.timestamp_utc,
            channel: p.channel,
            level: p.level,
            title: p.title,
            summary: p.summary,
            payload: p.payload,
            admin_only: p.admin_only,
            public_title: p.public_title,
            public_summary: p.public_summary,
        }
    }
}

fn default_ui_theme() -> String {
    "zzz".to_string()
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
struct PersistedRuntimeConfig {
    kma_enabled: bool,
    sasmex_enabled: bool,
    sasno_primary_source: String,
    dual_monitor_enabled: bool,
    sasno_poll_seconds: f64,
    target_lag_seconds: i64,
    stale_after_seconds: f64,
    heartbeat_seconds: f64,
    max_clients: usize,
    #[serde(default = "default_ui_theme")]
    ui_theme: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
struct PersistedGatewayState {
    #[serde(default)]
    kma_latest_pews_event: Option<Value>,
    #[serde(default)]
    kma_pews_detail_key: Option<(String, u8)>,
    #[serde(default)]
    kma_pews_detail_original: Option<String>,
    #[serde(default)]
    kma_accepted_frames: u64,
    #[serde(default)]
    sasno_latest_event: Option<Value>,
    #[serde(default)]
    sasno_latest_fingerprint: Option<String>,
    #[serde(default)]
    sasno_latest_document_event_id: Option<String>,
    #[serde(default)]
    sasno_seen_fingerprints: Vec<String>,
    #[serde(default)]
    sidesis_latest_event: Option<Value>,
    #[serde(default)]
    sidesis_latest_fingerprint: Option<String>,
    #[serde(default)]
    sidesis_seen_fingerprints: Vec<String>,
    #[serde(default)]
    cap_latest_event: Option<Value>,
    #[serde(default)]
    cap_latest_fingerprint: Option<String>,
    #[serde(default)]
    cap_recent_fingerprints: Vec<String>,
    #[serde(default)]
    sasno_recent_upstream_pushes: Vec<Value>,
    #[serde(default)]
    sidesis_recent_upstream_pushes: Vec<Value>,
    #[serde(default)]
    cap_recent_upstream_pushes: Vec<Value>,
    #[serde(default)]
    cea_latest_event: Option<Value>,
    #[serde(default)]
    cea_latest_fingerprint: Option<String>,
    #[serde(default)]
    cea_seen_fingerprints: Vec<String>,
    #[serde(default)]
    cea_yjfw_seen_fingerprints: Vec<String>,
    #[serde(default)]
    cea_broadcast_fingerprints: Vec<String>,
    #[serde(default)]
    cea_recent_upstream_pushes: Vec<Value>,
    #[serde(default)]
    cea_yjfw_recent_upstream_pushes: Vec<Value>,
    #[serde(default)]
    cea_comparisons: Vec<crate::cea::CeaCompareEntry>,
    #[serde(default)]
    cea_events_archived: u64,
    #[serde(default)]
    cea_pr: crate::cea_pr::Snapshot,
    #[serde(default)]
    next_post_id: u64,
    #[serde(default)]
    commission_feed: Vec<PersistedCommissionPost>,
    #[serde(default)]
    runtime_config_override: Option<PersistedRuntimeConfig>,
    #[serde(default)]
    custom_proxy_nodes: Vec<ProxyNodeConfig>,
    #[serde(default)]
    proxy_node_enabled_overrides: BTreeMap<String, bool>,
    #[serde(default)]
    cumulative_uptime_seconds: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ClientCountSample {
    pub ts: String,
    pub total: usize,
}

#[derive(Clone, Debug, Serialize)]
pub struct CommissionPost {
    pub id: u64,
    pub timestamp_utc: String,
    pub channel: String,
    pub level: String, // "INFO", "ALERT", "WARN", "ERROR"
    pub title: String,
    pub summary: String,
    pub payload: Value,
    #[serde(skip_serializing)]
    pub admin_only: bool,
    #[serde(skip_serializing)]
    pub public_title: Option<String>,
    #[serde(skip_serializing)]
    pub public_summary: Option<String>,
}

#[derive(Default)]
pub struct KmaRuntimeState {
    pub clock: KmaServerClock,
    pub stations: Vec<Station>,
    pub station_digest: Option<String>,
    pub latest_data: Option<Value>,
    pub latest_raw_mmi: Option<Vec<i32>>,
    pub latest_timestamp_utc: Option<String>,
    pub latest_phase: Option<u8>,
    pub latest_event_id: Option<String>,
    pub latest_md5: Option<String>,
    pub latest_frame_utc: Option<DateTime<Utc>>,
    pub latest_received_instant: Option<Instant>,
    pub last_official_status: Option<u16>,
    pub last_error: Option<String>,
    pub consecutive_failures: u64,
    pub accepted_frames: u64,
    pub latest_pews_event: Option<Value>,
    pub pews_event_key: Option<(u8, Vec<u8>)>,
    pub pews_detail_key: Option<(String, u8)>,
    pub pews_detail_original: Option<String>,
    pub pews_detail_abort: Option<tokio::task::AbortHandle>,
    pub station_input: Option<(String, Fetched)>,
    pub station_attempt: Option<(String, Fetched)>,
    pub history: VecDeque<HealthSample>,
    pub last_sample_instant: Option<Instant>,
    pub was_degraded: bool,
}

pub struct SasnoFirestoreState {
    pub transport_mode: String,
    pub connected: bool,
    pub stream_sessions: u64,
    pub frames_received: u64,
    pub last_latency_ms: Option<f64>,
    pub last_latency_probe_at: Option<DateTime<Utc>>,
    pub latest_event: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub last_poll_at: Option<DateTime<Utc>>,
    pub last_change_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub accepted_updates: u64,
    pub latest_document_event_id: Option<String>,
    pub baseline_initialized: bool,
    pub ignored_old_events: u64,
    pub duplicate_contents: u64,
    pub last_http_status: Option<u16>,
    pub retry_delay_seconds: f64,
    pub next_attempt_at: Option<String>,
    pub highest_epoch_ms: i64,
    pub seen_fingerprints: VecDeque<String>,
    pub recent_upstream_pushes: VecDeque<Value>,
    pub history: VecDeque<HealthSample>,
    pub last_sample_instant: Option<Instant>,
    pub was_degraded: bool,
}

impl Default for SasnoFirestoreState {
    fn default() -> Self {
        Self {
            transport_mode: "firestore-listen".to_string(),
            connected: false,
            stream_sessions: 0,
            frames_received: 0,
            last_latency_ms: None,
            last_latency_probe_at: None,
            latest_event: None,
            latest_fingerprint: None,
            last_poll_at: None,
            last_change_at: None,
            last_error: None,
            consecutive_failures: 0,
            accepted_updates: 0,
            latest_document_event_id: None,
            baseline_initialized: false,
            ignored_old_events: 0,
            duplicate_contents: 0,
            last_http_status: None,
            retry_delay_seconds: 5.0,
            next_attempt_at: None,
            highest_epoch_ms: 0,
            seen_fingerprints: VecDeque::new(),
            recent_upstream_pushes: VecDeque::with_capacity(RECENT_UPSTREAM_PUSHES_CAP + 1),
            history: VecDeque::with_capacity(HEALTH_HISTORY_CAP),
            last_sample_instant: None,
            was_degraded: false,
        }
    }
}

impl SasnoFirestoreState {
    /// Use only previously accepted, current SASNO documents as anchors.
    /// The wire id and epochMs remain the original SASNO timestamp.
    fn accept_document(&mut self, event: &mut Value, fp: String, now: DateTime<Utc>) -> bool {
        let epoch_ms = event.get("epochMs").and_then(Value::as_i64).unwrap_or(0);
        self.latest_document_event_id = event.get("id").and_then(Value::as_str).map(str::to_owned);
        self.latest_fingerprint = Some(fp.clone());
        if !self.baseline_initialized {
            self.baseline_initialized = true;
            self.highest_epoch_ms = epoch_ms;
            self.seen_fingerprints.push_back(fp);
            return false;
        }
        if self.seen_fingerprints.contains(&fp) {
            self.duplicate_contents += 1;
            return false;
        }
        self.seen_fingerprints.push_back(fp);
        while self.seen_fingerprints.len() > 64 {
            self.seen_fingerprints.pop_front();
        }
        if epoch_ms < self.highest_epoch_ms || !event_is_current(event, now) {
            self.ignored_old_events += 1;
            return false;
        }
        if let Some(previous) = &self.latest_event {
            crate::sasmex::associate_sasno_revision(previous, event);
        }
        self.highest_epoch_ms = epoch_ms;
        self.latest_event = Some(event.clone());
        self.last_change_at = Some(now);
        self.accepted_updates += 1;
        true
    }

    pub fn snapshot(&self) -> Value {
        json!({
            "source": "sasmex",
            "Data": self.latest_event,
            "transportMode": self.transport_mode,
            "connected": self.connected,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "fingerprint": self.latest_fingerprint,
        })
    }

    pub fn health(&self, stale_after_seconds: f64) -> Value {
        let age = self
            .last_poll_at
            .map(|d| ((Utc::now() - d).num_milliseconds().max(0) as f64) / 1000.0);
        let healthy = self.connected
            && age
                .map(|a| a <= stale_after_seconds && self.last_error.is_none())
                .unwrap_or(false);
        let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
        let latest_id = self
            .latest_event
            .as_ref()
            .and_then(|e| e.get("eventId"))
            .cloned()
            .unwrap_or(Value::Null);
        let status_str = if healthy {
            "ok"
        } else if self.last_http_status == Some(429) {
            "degraded"
        } else if self.consecutive_failures >= 3 {
            "down"
        } else {
            "degraded"
        };
        let status_summary = if healthy {
            None
        } else {
            sanitize_public_error(
                self.last_http_status,
                self.last_error.as_deref(),
                if self.consecutive_failures > 0 {
                    Some(self.retry_delay_seconds)
                } else {
                    None
                },
            )
        };
        json!({
            "status": status_str,
            "healthy": healthy,
            "transportMode": self.transport_mode,
            "connected": self.connected,
            "streamSessions": self.stream_sessions,
            "framesReceived": self.frames_received,
            "latencyMs": self.last_latency_ms,
            "lastLatencyProbeAtUtc": self.last_latency_probe_at.map(|d| d.to_rfc3339()),
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "lastPollAgeSeconds": age_rounded,
            "lastError": self.last_error,
            "statusSummary": status_summary,
            "consecutiveFailures": self.consecutive_failures,
            "acceptedUpdates": self.accepted_updates,
            "latestEventId": latest_id,
            "latestObservedEventId": self.latest_document_event_id,
            "baselineInitialized": self.baseline_initialized,
            "ignoredOldEvents": self.ignored_old_events,
            "duplicateContents": self.duplicate_contents,
            "httpStatus": self.last_http_status,
            "retryDelaySeconds": self.retry_delay_seconds,
            "nextAttemptAtUtc": self.next_attempt_at,
            "uptimePercent": compute_uptime_percent(&self.history),
            "history": self.history,
        })
    }
}

#[derive(Default)]
pub struct SidesisRealtimeState {
    pub latest_event: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub last_frame_at: Option<DateTime<Utc>>,
    pub last_change_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub accepted_updates: u64,
    pub connected: bool,
    pub attempts: u64,
    pub frames: u64,
    pub business_frames: u64,
    pub eligible_eew_frames: u64,
    pub new_eew_contents: u64,
    pub transport_frames: u64,
    pub ignored_business_frames: u64,
    pub duplicate_eew_frames: u64,
    pub last_business_at: Option<DateTime<Utc>>,
    pub seen_fingerprints: VecDeque<String>,
    pub recent_upstream_pushes: VecDeque<Value>,
    pub history: VecDeque<HealthSample>,
    pub last_sample_instant: Option<Instant>,
}

impl SidesisRealtimeState {
    pub fn snapshot(&self) -> Value {
        json!({
            "source": "sasmex",
            "Data": self.latest_event,
            "endpoint": "wss://sidesis.iigea.org/socket.io/",
            "connected": self.connected,
            "lastFrameAtUtc": self.last_frame_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "fingerprint": self.latest_fingerprint,
        })
    }

    pub fn health(&self, stale_after_seconds: f64) -> Value {
        let age = self
            .last_frame_at
            .map(|d| ((Utc::now() - d).num_milliseconds().max(0) as f64) / 1000.0);
        let healthy = age
            .map(|a| a <= stale_after_seconds && self.connected)
            .unwrap_or(false);
        let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
        let latest_id = self
            .latest_event
            .as_ref()
            .and_then(|e| e.get("id"))
            .cloned()
            .unwrap_or(Value::Null);
        let status_summary = if healthy {
            None
        } else {
            sanitize_public_error(None, self.last_error.as_deref(), None)
        };
        json!({
            "status": if healthy { "ok" } else if self.consecutive_failures >= 3 { "down" } else { "degraded" },
            "healthy": healthy,
            "transportMode": "socket-io",
            "endpoint": "wss://sidesis.iigea.org/socket.io/",
            "connected": self.connected,
            "lastFrameAtUtc": self.last_frame_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "lastFrameAgeSeconds": age_rounded,
            "lastError": self.last_error,
            "statusSummary": status_summary,
            "consecutiveFailures": self.consecutive_failures,
            "acceptedUpdates": self.accepted_updates,
            "latestEventId": latest_id,
            "uptimePercent": compute_uptime_percent(&self.history),
            "history": self.history,
        })
    }
}

#[derive(Default)]
pub struct SasmexCapState {
    pub latest_event: Option<Value>,
    pub latest_fingerprint: Option<String>,
    pub last_poll_at: Option<DateTime<Utc>>,
    pub last_change_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub consecutive_failures: u32,
    pub accepted_updates: u64,
    pub alert_index_initialized: bool,
    pub alert_index_count: usize,
    pub known_alert_summaries: BTreeMap<String, String>,
    pub event_fingerprints: BTreeMap<String, String>,
    pub recent_fingerprints: VecDeque<String>,
    pub recent_upstream_pushes: VecDeque<Value>,
    pub history: VecDeque<HealthSample>,
}

impl SasmexCapState {
    pub fn snapshot(&self) -> Value {
        json!({
            "source": "sasmex",
            "Data": self.latest_event,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "fingerprint": self.latest_fingerprint,
        })
    }

    pub fn health(&self, stale_after_seconds: f64) -> Value {
        let age = self
            .last_poll_at
            .map(|d| ((Utc::now() - d).num_milliseconds().max(0) as f64) / 1000.0);
        let healthy = age
            .map(|a| a <= stale_after_seconds && self.last_error.is_none())
            .unwrap_or(false);
        let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
        let latest_id = self
            .latest_event
            .as_ref()
            .and_then(|e| e.get("id"))
            .cloned()
            .unwrap_or(Value::Null);
        json!({
            "status": if healthy { "ok" } else if self.consecutive_failures >= 3 { "down" } else { "degraded" },
            "healthy": healthy,
            "lastPollAtUtc": self.last_poll_at.map(|d| d.to_rfc3339()),
            "lastChangeAtUtc": self.last_change_at.map(|d| d.to_rfc3339()),
            "lastPollAgeSeconds": age_rounded,
            "lastError": self.last_error,
            "consecutiveFailures": self.consecutive_failures,
            "acceptedUpdates": self.accepted_updates,
            "latestEventId": latest_id,
            "alertIndexInitialized": self.alert_index_initialized,
            "alertIndexCount": self.alert_index_count,
            "uptimePercent": compute_uptime_percent(&self.history),
            "history": self.history,
        })
    }
}

pub struct GatewayState {
    pub started_at: DateTime<Utc>,
    pub started_instant: Instant,
    pub prior_uptime_seconds: AtomicU64,
    pub config: RwLock<RuntimeConfig>,
    pub jma: Arc<crate::jma::JmaState>,
    pub kma: RwLock<KmaRuntimeState>,
    pub sasno_fs: RwLock<SasnoFirestoreState>,
    pub sidesis_io: RwLock<SidesisRealtimeState>,
    pub sasmex_cap: RwLock<SasmexCapState>,
    pub cea: RwLock<crate::cea::CeaRuntimeState>,
    pub cea_pr: crate::cea_pr::Provincial,
    state_save_lock: Mutex<()>,
    pub kma_station_tx: broadcast::Sender<String>,
    pub kma_eew_tx: broadcast::Sender<String>,
    pub sasmex_tx: broadcast::Sender<String>,
    pub cea_tx: broadcast::Sender<String>,
    pub interknot_tx: broadcast::Sender<String>,
    pub anomaly_archive: BoundedArchive,
    pub sasmex_archive: BoundedArchive,
    pub compare_archive: BoundedArchive,
    pub cea_archive: BoundedArchive,
    pub proxy_monitor: ProxyProbeMonitor,
    pub http_client: Client,
    pub next_client_id: AtomicU64,
    pub clients: Mutex<BTreeMap<u64, (ClientInfo, mpsc::Sender<()>)>>,
    pub client_history: Mutex<VecDeque<ClientCountSample>>,
    pub next_post_id: AtomicU64,
    pub commission_feed: Mutex<VecDeque<CommissionPost>>,
    pub config_notify: Notify,
}

impl GatewayState {
    pub fn new(cfg: RuntimeConfig) -> Arc<Self> {
        let anomaly_archive = BoundedArchive::new(
            cfg.anomaly_directory.clone(),
            "KMA",
            4 * 1024 * 1024,
            cfg.anomaly_max_pending_bytes,
        );
        let sasmex_archive = BoundedArchive::new(
            cfg.sasmex_archive_directory.clone(),
            "SASMEX",
            8 * 1024 * 1024,
            cfg.sasmex_archive_max_pending_bytes,
        );
        let compare_outbox = cfg
            .sasmex_compare_directory
            .as_ref()
            .map(|d| d.join("outbox"));
        let compare_archive = BoundedArchive::new(
            compare_outbox,
            "SASMEX",
            8 * 1024 * 1024,
            64 * 1024 * 1024,
        );
        let cea_archive = BoundedArchive::new(
            cfg.cea_archive_directory.clone(),
            "CEA",
            8 * 1024 * 1024,
            cfg.cea_archive_max_pending_bytes,
        );

        let http_client = Client::builder()
            .pool_max_idle_per_host(8)
            .tcp_keepalive(Duration::from_secs(30))
            .timeout(Duration::from_secs(20))
            .build()
            .expect("Failed to initialize reqwest client");

        let (kma_station_tx, _) = broadcast::channel(256);
        let (kma_eew_tx, _) = broadcast::channel(64);
        let (sasmex_tx, _) = broadcast::channel(64);
        let (cea_tx, _) = broadcast::channel(64);
        let (interknot_tx, _) = broadcast::channel(128);

        let state = Arc::new(Self {
            started_at: Utc::now(),
            started_instant: Instant::now(),
            prior_uptime_seconds: AtomicU64::new(0),
            config: RwLock::new(cfg),
            jma: crate::jma::JmaState::new(),
            kma: RwLock::new(KmaRuntimeState::default()),
            sasno_fs: RwLock::new(SasnoFirestoreState::default()),
            sidesis_io: RwLock::new(SidesisRealtimeState::default()),
            sasmex_cap: RwLock::new(SasmexCapState::default()),
            cea: RwLock::new(crate::cea::CeaRuntimeState::default()),
            cea_pr: crate::cea_pr::Provincial::default(),
            state_save_lock: Mutex::new(()),
            kma_station_tx,
            kma_eew_tx,
            sasmex_tx,
            cea_tx,
            interknot_tx,
            anomaly_archive,
            sasmex_archive,
            compare_archive,
            cea_archive,
            proxy_monitor: ProxyProbeMonitor::new(),
            http_client,
            next_client_id: AtomicU64::new(1),
            clients: Mutex::new(BTreeMap::new()),
            client_history: Mutex::new(VecDeque::with_capacity(64)),
            next_post_id: AtomicU64::new(1),
            commission_feed: Mutex::new(VecDeque::with_capacity(COMMISSION_FEED_CAP + 2)),
            config_notify: Notify::new(),
        });

        state.restore_persistent_state();
        state.restore_probe_history();
        state.record_client_count_sample();
        state
    }

    pub fn record_client_count_sample(&self) {
        let total = self.clients.lock().unwrap().len();
        let mut hist = self.client_history.lock().unwrap();
        hist.push_back(ClientCountSample {
            ts: Utc::now().to_rfc3339(),
            total,
        });
        while hist.len() > HEALTH_HISTORY_CAP {
            hist.pop_front();
        }
    }

    pub fn push_commission(
        &self,
        channel: &str,
        level: &str,
        title: impl Into<String>,
        summary: impl Into<String>,
        payload: Value,
    ) {
        let admin_only = matches!(channel, "KMA-ANOMALY" | "ADMIN");
        self.push_commission_ex(channel, level, title, summary, payload, admin_only, None, None);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn push_commission_ex(
        &self,
        channel: &str,
        level: &str,
        title: impl Into<String>,
        summary: impl Into<String>,
        payload: Value,
        admin_only: bool,
        public_title: Option<String>,
        public_summary: Option<String>,
    ) {
        let id = self.next_post_id.fetch_add(1, Ordering::Relaxed);
        let post = CommissionPost {
            id,
            timestamp_utc: Utc::now().to_rfc3339(),
            channel: channel.to_string(),
            level: level.to_string(),
            title: title.into(),
            summary: summary.into(),
            payload,
            admin_only,
            public_title,
            public_summary,
        };
        if let Ok(serialized) = serde_json::to_string(&json!({
            "type": "commission_post",
            "id": post.id,
        })) {
            let _ = self.interknot_tx.send(serialized);
        }
        {
            let mut feed = self.commission_feed.lock().unwrap();
            feed.push_front(post);
            while feed.len() > COMMISSION_FEED_CAP {
                feed.pop_back();
            }
        }
        self.save_persistent_state();
    }

    pub fn register_client(&self, channel: &str, remote_addr: String) -> (u64, mpsc::Receiver<()>) {
        let id = self.next_client_id.fetch_add(1, Ordering::Relaxed);
        let (kill_tx, kill_rx) = mpsc::channel(1);
        let info = ClientInfo {
            id,
            channel: channel.to_string(),
            remote_addr,
            connected_at_utc: Utc::now().to_rfc3339(),
            messages_sent: 0,
        };
        self.clients.lock().unwrap().insert(id, (info, kill_tx));
        self.record_client_count_sample();
        (id, kill_rx)
    }

    pub fn increment_client_messages(&self, id: u64) {
        if let Some((info, _)) = self.clients.lock().unwrap().get_mut(&id) {
            info.messages_sent += 1;
        }
    }

    pub fn unregister_client(&self, id: u64) {
        self.clients.lock().unwrap().remove(&id);
        self.record_client_count_sample();
    }

    pub fn kick_client(&self, id: u64) -> bool {
        if let Some((_, tx)) = self.clients.lock().unwrap().remove(&id) {
            let _ = tx.try_send(());
            self.record_client_count_sample();
            true
        } else {
            false
        }
    }

    pub fn channel_client_count(&self, channel: &str) -> usize {
        self.clients
            .lock()
            .unwrap()
            .values()
            .filter(|(c, _)| c.channel == channel)
            .count()
    }

    pub fn total_client_count(&self) -> usize {
        self.clients.lock().unwrap().len()
    }

    fn constant_time_eq(a: &str, b: &str) -> bool {
        let a_bytes = a.as_bytes();
        let b_bytes = b.as_bytes();
        if a_bytes.len() != b_bytes.len() {
            return false;
        }
        let mut diff = 0u8;
        for (&x, &y) in a_bytes.iter().zip(b_bytes.iter()) {
            diff |= x ^ y;
        }
        diff == 0
    }

    pub fn is_authorized(&self, query_token: Option<&str>, auth_header: Option<&str>) -> bool {
        let token = self.config.read().unwrap().access_token.clone();
        if token.is_empty() {
            return true;
        }
        if let Some(qt) = query_token {
            if Self::constant_time_eq(qt, &token) {
                return true;
            }
        }
        if let Some(h) = auth_header {
            if let Some(bearer) = h.strip_prefix("Bearer ").or_else(|| h.strip_prefix("bearer ")) {
                if Self::constant_time_eq(bearer.trim(), &token) {
                    return true;
                }
            }
        }
        false
    }

    pub fn is_admin_authorized(&self, query_token: Option<&str>, auth_header: Option<&str>) -> bool {
        let admin = self.config.read().unwrap().admin_token.clone();
        if admin.is_empty() {
            return false;
        }
        if let Some(qt) = query_token {
            if Self::constant_time_eq(qt, &admin) {
                return true;
            }
        }
        if let Some(h) = auth_header {
            if let Some(bearer) = h.strip_prefix("Bearer ").or_else(|| h.strip_prefix("bearer ")) {
                if Self::constant_time_eq(bearer.trim(), &admin) {
                    return true;
                }
            }
        }
        false
    }

    pub fn verify_admin_credentials(&self, username: &str, password: &str) -> Option<String> {
        let cfg = self.config.read().unwrap();
        let expected_pw = if cfg.admin_password.is_empty() {
            cfg.admin_token.as_str()
        } else {
            cfg.admin_password.as_str()
        };
        if cfg.admin_username.is_empty() || expected_pw.is_empty() || cfg.admin_token.is_empty() {
            return None;
        }
        let user_ok = Self::constant_time_eq(username.trim(), cfg.admin_username.as_str());
        let pass_ok = Self::constant_time_eq(password, expected_pw);
        if user_ok && pass_ok {
            Some(cfg.admin_token.clone())
        } else {
            None
        }
    }

    pub fn kma_clock_timestamp_ms(&self) -> Option<i64> {
        self.kma.read().unwrap().clock.now_ms()
    }

    pub fn kma_heartbeat_message(&self) -> Value {
        json!({
            "type": "heartbeat",
            "ver": "1.1.0",
            "id": uuid::Uuid::new_v4().to_string(),
            "timestamp": self.kma_clock_timestamp_ms(),
        })
    }

    pub fn kma_station_message(&self, msg_type: &str) -> Value {
        let kma = self.kma.read().unwrap();
        let stations: Vec<Value> = kma.stations.iter().map(|s| s.to_json()).collect();
        json!({
            "type": msg_type,
            "timestamp": kma.clock.now_ms(),
            "stations": stations,
        })
    }

    pub fn kma_data_message(&self, msg_type: &str) -> Value {
        let kma = self.kma.read().unwrap();
        json!({
            "type": msg_type,
            "source": "kma-station",
            "Data": kma.latest_data,
            "md5": kma.latest_md5,
        })
    }

    pub fn sasmex_heartbeat_message(&self, msg_type: &str) -> Value {
        json!({
            "type": msg_type,
            "source": "sasmex",
            "timestamp": Utc::now().to_rfc3339(),
        })
    }

    pub fn latest_sasmex_client_event(&self) -> Value {
        let primary = self.config.read().unwrap().sasno_primary_source.clone();
        if primary == "firestore" {
            let fs = self.sasno_fs.read().unwrap();
            if let Some(ref ev) = fs.latest_event {
                if event_is_current(ev, Utc::now()) {
                    return ev.clone();
                }
            }
            Value::Null
        } else {
            self.sidesis_io
                .read()
                .unwrap()
                .latest_event
                .clone()
                .unwrap_or(Value::Null)
        }
    }

    pub fn sasmex_realtime_health(&self) -> Value {
        let cfg = self.config.read().unwrap();
        if cfg.sasno_primary_source == "firestore" {
            self.sasno_fs
                .read()
                .unwrap()
                .health(cfg.sidesis_stale_after_seconds)
        } else {
            self.sidesis_io
                .read()
                .unwrap()
                .health(cfg.sidesis_stale_after_seconds)
        }
    }

    pub fn sasmex_realtime_snapshot(&self) -> Value {
        let cfg = self.config.read().unwrap();
        if cfg.sasno_primary_source == "firestore" {
            self.sasno_fs.read().unwrap().snapshot()
        } else {
            self.sidesis_io.read().unwrap().snapshot()
        }
    }

    pub fn health_payload(&self) -> (Value, bool) {
        let (stale_after_seconds, sasmex_stale_after_seconds) = {
            let cfg = self.config.read().unwrap();
            (cfg.stale_after_seconds, cfg.sasmex_stale_after_seconds)
        };
        let (
            healthy,
            clock_synced,
            last_clock_sync_utc,
            rtt_ms,
            last_frame_utc,
            age_rounded,
            station_count,
            consecutive_failures,
            last_official_status,
            last_error,
            accepted_frames,
            uptime_percent,
            history,
        ) = {
            let kma = self.kma.read().unwrap();
            let age = kma
                .latest_received_instant
                .map(|inst| inst.elapsed().as_secs_f64());
            let healthy = kma.clock.is_synced()
                && !kma.stations.is_empty()
                && age.map(|a| a <= stale_after_seconds).unwrap_or(false);
            let age_rounded = age.map(|a| (a * 1000.0).round() / 1000.0);
            let rtt_ms =
                ((kma.clock.last_round_trip_seconds.unwrap_or(0.0) * 1000.0) * 10.0).round()
                    / 10.0;
            (
                healthy,
                kma.clock.is_synced(),
                kma.clock.last_sync_utc.map(|d| d.to_rfc3339()),
                rtt_ms,
                kma.latest_frame_utc.map(|d| d.to_rfc3339()),
                age_rounded,
                kma.stations.len(),
                kma.consecutive_failures,
                kma.last_official_status,
                kma.last_error.clone(),
                kma.accepted_frames,
                compute_uptime_percent(&kma.history),
                kma.history.clone(),
            )
        };

        let cap_health = self
            .sasmex_cap
            .read()
            .unwrap()
            .health(sasmex_stale_after_seconds);
        let sasno_health = self.sasmex_realtime_health();
        let status_str = if healthy {
            "ok"
        } else if consecutive_failures >= 5 {
            "down"
        } else {
            "degraded"
        };
        let status_summary = if healthy {
            None
        } else {
            sanitize_public_error(last_official_status, last_error.as_deref(), None)
                .or_else(|| {
                    if !clock_synced {
                        Some("正在与韩国气象厅同步 KMA-ST 时钟".to_string())
                    } else {
                        Some("测站帧同步延迟，正在重试".to_string())
                    }
                })
        };

        let payload = json!({
            "status": status_str,
            "timeSource": "KMA-ST",
            "clockSynced": clock_synced,
            "lastClockSyncUtc": last_clock_sync_utc,
            "clockRoundTripMs": rtt_ms,
            "lastFrameUtc": last_frame_utc,
            "lastFrameAgeSeconds": age_rounded,
            "stationCount": station_count,
            "clientCount": self.channel_client_count("kma-station"),
            "consecutiveFailures": consecutive_failures,
            "lastOfficialHttpStatus": last_official_status,
            "lastError": last_error,
            "statusSummary": status_summary,
            "acceptedFrames": accepted_frames,
            "uptimePercent": uptime_percent,
            "history": history,
            "anomalyArchive": self.anomaly_archive.status(),
            "sasmexArchive": self.sasmex_archive.status(),
            "sasmexCap": cap_health,
            "sasnoRealtime": sasno_health,
        });
        (payload, healthy)
    }

    pub fn snapshot_payload(&self) -> Value {
        let (health, _) = self.health_payload();
        let (stations, latest_data, latest_md5, latest_raw_mmi, latest_timestamp_utc, latest_phase, latest_event_id) = {
            let kma = self.kma.read().unwrap();
            (
                kma.stations.iter().map(|s| s.to_json()).collect::<Vec<Value>>(),
                kma.latest_data.clone(),
                kma.latest_md5.clone(),
                kma.latest_raw_mmi.clone(),
                kma.latest_timestamp_utc.clone(),
                kma.latest_phase,
                kma.latest_event_id.clone(),
            )
        };
        let cap_snap = self.sasmex_cap.read().unwrap().snapshot();
        let sasno_snap = self.sasmex_realtime_snapshot();
        json!({
            "health": health,
            "stations": stations,
            "Data": latest_data,
            "md5": latest_md5,
            "diagnostics": {
                "rawMmi": latest_raw_mmi,
                "timestampUtc": latest_timestamp_utc,
                "phase": latest_phase,
                "eventId": latest_event_id,
                "timeSource": "KMA-ST",
            },
            "sasmexCap": cap_snap,
            "sasnoRealtime": sasno_snap,
        })
    }

    pub fn sasmex_health_payload(&self) -> (Value, bool) {
        let (sasmex_stale_after_seconds, primary_endpoint, primary_transport) = {
            let cfg = self.config.read().unwrap();
            (
                cfg.sasmex_stale_after_seconds,
                cfg.primary_endpoint(),
                cfg.sasno_primary_source.clone(),
            )
        };
        let cap_health = self
            .sasmex_cap
            .read()
            .unwrap()
            .health(sasmex_stale_after_seconds);
        let realtime_health = self.sasmex_realtime_health();
        let healthy = realtime_health
            .get("healthy")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let mut health_obj = realtime_health
            .as_object()
            .cloned()
            .unwrap_or_default();
        health_obj.insert("primarySource".to_string(), json!(primary_endpoint));
        health_obj.insert("primaryTransport".to_string(), json!(primary_transport));
        health_obj.insert("sasmexCap".to_string(), cap_health);
        health_obj.insert("sasnoRealtime".to_string(), realtime_health);

        (Value::Object(health_obj), healthy)
    }

    pub fn sasmex_snapshot_payload(&self) -> Value {
        let (primary_endpoint, primary_transport) = {
            let cfg = self.config.read().unwrap();
            (cfg.primary_endpoint(), cfg.sasno_primary_source.clone())
        };
        let sasno_snap = self.sasmex_realtime_snapshot();
        let cap_snap = self.sasmex_cap.read().unwrap().snapshot();
        json!({
            "primarySource": primary_endpoint,
            "primaryTransport": primary_transport,
            "sasnoRealtime": sasno_snap,
            "sasmexCap": cap_snap,
        })
    }

    // ========================================================================
    // KMA PEWS HTTP & Frame Processing
    // ========================================================================

    pub async fn kma_fetch(&self, path: &str) -> Result<Fetched, String> {
        let (base_url, timeout_secs) = {
            let cfg = self.config.read().unwrap();
            (cfg.official_base_url.clone(), cfg.request_timeout_seconds)
        };
        let url = if path.is_empty() {
            format!("{}/", base_url)
        } else {
            format!("{}/{}", base_url, path.trim_start_matches('/'))
        };
        let started = Instant::now();
        let resp = self
            .http_client
            .get(&url)
            .timeout(Duration::from_secs_f64(timeout_secs.max(1.0)))
            .header("User-Agent", "RhythmQuake-KMA-PEWS-Relay/2.0-Rust")
            .header("Referer", format!("{}/", base_url))
            .header("Accept", "application/octet-stream,*/*;q=0.8")
            .send()
            .await
            .map_err(|e| format!("GET {} failed: {}", url, e))?;

        let status = resp.status().as_u16();
        let mut headers = BTreeMap::new();
        for (k, v) in resp.headers() {
            if let Ok(s) = v.to_str() {
                headers.insert(k.as_str().to_string(), s.to_string());
            }
        }
        let st_header = headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("st"))
            .map(|(_, v)| v.clone());

        let body = resp
            .bytes()
            .await
            .map_err(|e| format!("READ {} failed: {}", url, e))?
            .to_vec();
        let ended = Instant::now();

        {
            let mut kma = self.kma.write().unwrap();
            kma.clock
                .update(st_header.as_deref(), started, ended);
        }

        Ok(Fetched {
            status,
            body,
            headers,
            round_trip_seconds: ended.saturating_duration_since(started).as_secs_f64(),
        })
    }

    pub async fn kma_synchronize_clock(&self) -> Result<(), String> {
        let fetched = self.kma_fetch("").await?;
        if fetched.status != 200 {
            return Err(format!("KMA clock endpoint returned HTTP {}", fetched.status));
        }
        if !self.kma.read().unwrap().clock.is_synced() {
            return Err("KMA response didn't contain a valid ST header".to_string());
        }
        Ok(())
    }

    pub async fn kma_refresh_station_table(&self, stamp: &str) -> Result<bool, KmaParseError> {
        let fetched = self
            .kma_fetch(&format!("data/{}.s", stamp))
            .await
            .map_err(KmaParseError::Other)?;
        {
            let mut kma = self.kma.write().unwrap();
            kma.station_attempt = Some((stamp.to_string(), fetched.clone()));
            kma.last_official_status = Some(fetched.status);
        }
        if fetched.status != 200 {
            return Ok(false);
        }
        reject_html_response(&fetched.body, Some(&fetched.headers))?;
        let stations = decode_stations(&fetched.body)?;
        let digest = sha256_hex(&fetched.body);

        let changed = {
            let mut kma = self.kma.write().unwrap();
            let is_changed = kma.station_digest.as_deref() != Some(digest.as_str());
            kma.stations = stations;
            kma.station_digest = Some(digest);
            kma.station_input = kma.station_attempt.clone();
            is_changed
        };

        if changed {
            let msg = self.kma_station_message("kma_stations_update");
            if let Ok(s) = serde_json::to_string(&msg) {
                let _ = self.kma_station_tx.send(s);
            }
        }
        Ok(true)
    }

    pub fn record_kma_anomaly(
        &self,
        stamp_utc: DateTime<Utc>,
        frame: &[u8],
        response: Option<&Fetched>,
        decoded: Value,
        reasons: Vec<String>,
        stage: &str,
        error_msg: Option<(String, String)>,
        forwarded: bool,
    ) {
        let mut originals = BTreeMap::new();
        originals.insert("raw/frame.b".to_string(), frame.to_vec());

        let filter_headers = |headers: &BTreeMap<String, String>| -> Value {
            let mut map = serde_json::Map::new();
            for (k, v) in headers {
                if matches!(
                    k.to_ascii_lowercase().as_str(),
                    "st" | "date"
                        | "content-type"
                        | "content-length"
                        | "content-encoding"
                        | "last-modified"
                        | "etag"
                ) {
                    map.insert(k.clone(), json!(v));
                }
            }
            Value::Object(map)
        };

        let stamp = stamp_utc.format("%Y%m%d%H%M%S").to_string();
        let frame_req = response.map(|r| {
            json!({
                "requestPath": format!("data/{}.b", stamp),
                "attachment": "raw/frame.b",
                "httpStatus": r.status,
                "roundTripSeconds": r.round_trip_seconds,
                "headers": filter_headers(&r.headers),
            })
        });

        let (stations_json, station_used_json, station_attempt_json) = {
            let kma = self.kma.read().unwrap();
            let st_json: Vec<Value> = kma.stations.iter().map(|s| s.to_json()).collect();
            let used = kma.station_input.as_ref().map(|(s_stamp, f)| {
                originals.insert("raw/stations.s".to_string(), f.body.clone());
                json!({
                    "requestPath": format!("data/{}.s", s_stamp),
                    "attachment": "raw/stations.s",
                    "httpStatus": f.status,
                    "roundTripSeconds": f.round_trip_seconds,
                    "headers": filter_headers(&f.headers),
                })
            });
            let attempt = kma.station_attempt.as_ref().map(|(s_stamp, f)| {
                let same_as_used = kma
                    .station_input
                    .as_ref()
                    .map(|(u_stamp, u_f)| u_stamp == s_stamp && u_f.body == f.body)
                    .unwrap_or(false);
                let att = if same_as_used {
                    "raw/stations.s"
                } else {
                    originals.insert("raw/station_attempt.s".to_string(), f.body.clone());
                    "raw/station_attempt.s"
                };
                json!({
                    "requestPath": format!("data/{}.s", s_stamp),
                    "attachment": att,
                    "httpStatus": f.status,
                    "roundTripSeconds": f.round_trip_seconds,
                    "headers": filter_headers(&f.headers),
                })
            });
            (st_json, used, attempt)
        };

        let exc_val = error_msg
            .as_ref()
            .map(|(t, m)| json!({ "type": t, "message": m }))
            .unwrap_or(Value::Null);

        let report = json!({
            "schemaVersion": 1,
            "recordedAtUtc": Utc::now().to_rfc3339(),
            "frameUtc": stamp_utc.to_rfc3339(),
            "frameKst": format_kst_iso(stamp_utc),
            "reasons": reasons,
            "parseStage": stage,
            "relayWillForward": forwarded,
            "decoded": decoded,
            "stations": stations_json,
            "frameRequest": frame_req,
            "stationTableUsed": station_used_json,
            "stationTableAttempt": station_attempt_json,
            "exception": exc_val,
        });

        let stamp_compact = stamp_utc.format("%Y%m%dT%H%M%SZ").to_string();
        self.anomaly_archive
            .submit(report.clone(), originals, stamp_compact);

        self.push_commission(
            "KMA-ANOMALY",
            if forwarded { "WARN" } else { "ERROR" },
            format!("【KMA异常归档】阶段: {} | 转发: {}", stage, forwarded),
            format!("触发原因: {:?}", report.get("reasons")),
            report,
        );
    }

    pub fn broadcast_pews_eew(
        self: &Arc<Self>,
        stamp_utc: DateTime<Utc>,
        frame: &[u8],
        header: &FrameHeader,
    ) {
        if !matches!(header.phase, 2 | 3) || frame.len() < 80 {
            return;
        }
        let encoded_frame = base64::engine::general_purpose::STANDARD.encode(frame);
        let mut payload = json!({
            "type": "pews_binary",
            "frameEpochMs": stamp_utc.timestamp_millis(),
            "originalBase64": encoded_frame,
            "isSnapshot": false,
        });

        let detail_key = (header.event_id.clone(), header.phase);
        let mut should_fetch_detail = false;
        let should_broadcast = {
            let mut kma = self.kma.write().unwrap();
            if kma.pews_detail_key.as_ref() == Some(&detail_key) {
                if let Some(ref detail_b64) = kma.pews_detail_original {
                    payload["detailOriginalBase64"] = json!(detail_b64);
                }
            } else {
                if let Some(handle) = kma.pews_detail_abort.take() {
                    handle.abort();
                }
                kma.pews_detail_key = Some(detail_key.clone());
                kma.pews_detail_original = None;
                should_fetch_detail = true;
            }
            kma.latest_pews_event = Some(payload.clone());

            let tail = frame[frame.len() - 75..].to_vec();
            let ev_key = (header.phase, tail);
            if kma.pews_event_key.as_ref() == Some(&ev_key) {
                false
            } else {
                kma.pews_event_key = Some(ev_key);
                true
            }
        };

        if should_broadcast {
            self.save_persistent_state();
            if let Ok(s) = serde_json::to_string(&payload) {
                let _ = self.kma_eew_tx.send(s);
            }
            self.push_commission(
                "KMA-EEW",
                "ALERT",
                format!(
                    "【KMA地震速报】Event #{} (Phase {})",
                    header.event_id, header.phase
                ),
                format!("已向 /kma-eew 频道广播原始二进制预警帧 ({} bytes)", frame.len()),
                payload,
            );
        }

        if should_fetch_detail {
            let state_clone = Arc::clone(self);
            let expected_key = detail_key.clone();
            let join = tokio::spawn(async move {
                state_clone
                    .fetch_pews_detail(detail_key.0, detail_key.1)
                    .await;
            });
            let mut kma = self.kma.write().unwrap();
            if kma.pews_detail_key.as_ref() == Some(&expected_key) {
                kma.pews_detail_abort = Some(join.abort_handle());
            } else {
                join.abort();
            }
        }
    }

    async fn fetch_pews_detail(&self, event_id: String, phase: u8) {
        let ext = if phase == 2 { "le" } else { "li" };
        for attempt in 0..3 {
            if let Ok(fetched) = self.kma_fetch(&format!("data/{}.{}", event_id, ext)).await {
                if fetched.status == 200
                    && reject_html_response(&fetched.body, Some(&fetched.headers)).is_ok()
                    && fetched.body.len() <= 256 * 1024
                {
                    let encoded =
                        base64::engine::general_purpose::STANDARD.encode(&fetched.body);
                    let updated = {
                        let mut kma = self.kma.write().unwrap();
                        if kma.pews_detail_key == Some((event_id.clone(), phase)) {
                            kma.pews_detail_original = Some(encoded.clone());
                            if let Some(ref mut latest) = kma.latest_pews_event {
                                latest["detailOriginalBase64"] = json!(encoded);
                                if let Ok(s) = serde_json::to_string(latest) {
                                    let _ = self.kma_eew_tx.send(s);
                                }
                            }
                            true
                        } else {
                            false
                        }
                    };
                    if updated {
                        self.save_persistent_state();
                    }
                    return;
                }
            }
            if attempt < 2 {
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        }
    }

    pub async fn accept_kma_frame(
        self: &Arc<Self>,
        stamp_utc: DateTime<Utc>,
        frame: &[u8],
        response: Option<&Fetched>,
    ) -> Result<(), KmaParseError> {
        let stamp = stamp_utc.format("%Y%m%d%H%M%S").to_string();
        let level_capacity = frame_level_capacity(frame);
        let mut decoded = json!({
            "header": Value::Null,
            "frameLevelCapacity": level_capacity,
            "rawMmi": Value::Null,
            "Data": Value::Null,
        });
        {
            self.kma.write().unwrap().station_attempt = None;
        }

        let mut stage = "http_content";
        let parse_res: Result<(FrameHeader, Vec<i32>, Vec<i32>), KmaParseError> = async {
            reject_html_response(frame, response.map(|r| &r.headers))?;
            stage = "header";
            let header = decode_header(frame)?;
            self.broadcast_pews_eew(stamp_utc, frame, &header);
            decoded["header"] = json!({
                "station_table_changed": header.station_table_changed,
                "phase": header.phase,
                "phase_bits": header.phase_bits,
                "event_id": header.event_id,
            });

            stage = "station_table";
            let needs_refresh = {
                let kma = self.kma.read().unwrap();
                kma.stations.is_empty()
                    || header.station_table_changed
                    || kma.stations.len() > level_capacity
            };
            if needs_refresh {
                let ok = self.kma_refresh_station_table(&stamp).await?;
                if !ok {
                    return Err(KmaParseError::Other(
                        "station table required by frame is unavailable".to_string(),
                    ));
                }
            }

            stage = "levels";
            let station_count = self.kma.read().unwrap().stations.len();
            let raw_mmi = decode_raw_levels(frame, station_count)?;
            decoded["rawMmi"] = json!(raw_mmi);
            let mut mmi = Vec::with_capacity(raw_mmi.len());
            for &lvl in &raw_mmi {
                mmi.push(fan_compatible_mmi(lvl)?);
            }
            Ok((header, raw_mmi, mmi))
        }
        .await;

        let (header, raw_mmi, mmi) = match parse_res {
            Ok(v) => v,
            Err(err) => {
                if let KmaParseError::Decode { ref partial, .. } = err {
                    decoded["partial"] = partial.clone();
                }
                let reasons = vec![err.reason_code()];
                let err_type = match err {
                    KmaParseError::UpstreamContent(_) => "UpstreamContentError",
                    KmaParseError::Decode { .. } => "DecodeError",
                    KmaParseError::Other(_) => "ValueError",
                };
                self.record_kma_anomaly(
                    stamp_utc,
                    frame,
                    response,
                    decoded,
                    reasons,
                    stage,
                    Some((err_type.to_string(), err.message())),
                    false,
                );
                return Err(err);
            }
        };

        let timestamp_kst = format_kst_timestamp(stamp_utc);
        let timestamp_utc = stamp_utc.to_rfc3339().replace("+00:00", "Z");
        let data = json!({
            "timestamp": timestamp_kst,
            "mmi": mmi,
        });
        decoded["Data"] = data.clone();

        if mmi.contains(&-3) {
            let rejected: Vec<usize> = mmi
                .iter()
                .enumerate()
                .filter_map(|(i, &v)| if v == -3 { Some(i) } else { None })
                .collect();
            decoded["clientRejectedStationIndices"] = json!(rejected);
            self.record_kma_anomaly(
                stamp_utc,
                frame,
                response,
                decoded,
                vec!["client_contains_minus3".to_string()],
                "complete",
                None,
                true,
            );
        }

        let md5 = canonical_data_md5(&timestamp_kst, &mmi);
        let max_mmi = mmi.iter().copied().max().unwrap_or(-3);

        let recovered = {
            let mut kma = self.kma.write().unwrap();
            let rtt_ms = response
                .map(|r| (r.round_trip_seconds * 1000.0 * 10.0).round() / 10.0)
                .or_else(|| {
                    kma.clock
                        .last_round_trip_seconds
                        .map(|s| (s * 1000.0 * 10.0).round() / 10.0)
                });
            kma.latest_data = Some(data);
            kma.latest_raw_mmi = Some(raw_mmi);
            kma.latest_timestamp_utc = Some(timestamp_utc);
            kma.latest_phase = Some(header.phase);
            kma.latest_event_id = Some(header.event_id.clone());
            kma.latest_md5 = Some(md5);
            kma.latest_frame_utc = Some(stamp_utc);
            kma.latest_received_instant = Some(Instant::now());
            kma.consecutive_failures = 0;
            kma.last_error = None;
            kma.accepted_frames += 1;
            let was_deg = kma.was_degraded;
            kma.was_degraded = false;
            let sample_due = was_deg
                || kma
                    .last_sample_instant
                    .map(|t| t.elapsed() >= Duration::from_secs(15))
                    .unwrap_or(true);
            if sample_due {
                kma.last_sample_instant = Some(Instant::now());
                let code = kma.last_official_status.or(Some(200));
                push_health_sample(&mut kma.history, "ok", rtt_ms, code, None);
            }
            was_deg
        };
        if recovered {
            self.push_commission(
                "KMA-STATION",
                "INFO",
                "[恢复] KMA PEWS 实时测站流已恢复正常",
                "韩国气象厅实时二进制帧已重新同步并持续接收。",
                json!({ "status": "ok" }),
            );
        }

        let update_msg = self.kma_data_message("update");
        if let Ok(s) = serde_json::to_string(&update_msg) {
            let _ = self.kma_station_tx.send(s);
        }

        if max_mmi >= 2 {
            self.push_commission(
                "KMA-STATION",
                if max_mmi >= 5 { "ALERT" } else { "INFO" },
                format!("【KMA测站】检测到显著地面震动 (Max MMI = {})", max_mmi),
                format!("韩国时间: {} | Event: {}", timestamp_kst, header.event_id),
                json!({ "timestamp": timestamp_kst, "maxMmi": max_mmi }),
            );
        }

        Ok(())
    }

    // ========================================================================
    // Background Task Loops
    // ========================================================================

    pub fn spawn_all_loops(self: &Arc<Self>) {
        self.proxy_monitor.clone().spawn_background_loop();
        self.jma.spawn();
        self.spawn_kma_poller();
        self.spawn_sasno_firestore_poller();
        self.spawn_sidesis_socketio_listener();
        self.spawn_sasmex_cap_poller();
        self.spawn_cea_dual_poller();
        self.spawn_cea_pr();
        self.spawn_heartbeat_loop();
        self.spawn_history_saver();
    }

    pub fn state_dir() -> Option<PathBuf> {
        let dir = std::env::var("RQ_STATE_DIR").ok()?;
        let trimmed = dir.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(PathBuf::from(trimmed))
        }
    }

    fn probe_history_path() -> Option<PathBuf> {
        Self::state_dir().map(|d| d.join("probe_history.json"))
    }

    pub fn restore_persistent_state(&self) {
        let Some(dir) = Self::state_dir() else {
            return;
        };
        self.restore_persistent_state_from_dir(&dir);
    }

    pub fn restore_persistent_state_from_dir(&self, dir: &Path) {
        self.jma.restore_persisted_state_from_dir(dir);
        let path = dir.join("gateway_state.json");
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return;
        };
        let Ok(snap) = serde_json::from_str::<PersistedGatewayState>(&raw) else {
            tracing::warn!("Failed to parse persisted gateway state at {:?}", path);
            return;
        };
        {
            let mut kma = self.kma.write().unwrap();
            kma.latest_pews_event = snap.kma_latest_pews_event;
            kma.pews_detail_key = snap.kma_pews_detail_key;
            kma.pews_detail_original = snap.kma_pews_detail_original;
            kma.accepted_frames = snap.kma_accepted_frames;
        }
        {
            let mut fs = self.sasno_fs.write().unwrap();
            fs.latest_event = snap.sasno_latest_event;
            fs.latest_fingerprint = snap.sasno_latest_fingerprint;
            fs.latest_document_event_id = snap.sasno_latest_document_event_id;
            fs.seen_fingerprints.clear();
            for fp in snap.sasno_seen_fingerprints {
                fs.seen_fingerprints.push_back(fp);
                while fs.seen_fingerprints.len() > 256 {
                    fs.seen_fingerprints.pop_front();
                }
            }
            fs.recent_upstream_pushes.clear();
            for item in snap.sasno_recent_upstream_pushes.into_iter().take(RECENT_UPSTREAM_PUSHES_CAP) {
                fs.recent_upstream_pushes.push_back(item);
            }
        }
        {
            let mut io = self.sidesis_io.write().unwrap();
            io.latest_event = snap.sidesis_latest_event;
            io.latest_fingerprint = snap.sidesis_latest_fingerprint;
            io.seen_fingerprints.clear();
            for fp in snap.sidesis_seen_fingerprints {
                io.seen_fingerprints.push_back(fp);
                while io.seen_fingerprints.len() > 256 {
                    io.seen_fingerprints.pop_front();
                }
            }
            io.recent_upstream_pushes.clear();
            for item in snap.sidesis_recent_upstream_pushes.into_iter().take(RECENT_UPSTREAM_PUSHES_CAP) {
                io.recent_upstream_pushes.push_back(item);
            }
        }
        {
            let mut cap = self.sasmex_cap.write().unwrap();
            cap.latest_event = snap.cap_latest_event;
            cap.latest_fingerprint = snap.cap_latest_fingerprint;
            cap.recent_fingerprints.clear();
            for fp in snap.cap_recent_fingerprints {
                cap.recent_fingerprints.push_back(fp);
                while cap.recent_fingerprints.len() > 256 {
                    cap.recent_fingerprints.pop_front();
                }
            }
            cap.recent_upstream_pushes.clear();
            for item in snap.cap_recent_upstream_pushes.into_iter().take(RECENT_UPSTREAM_PUSHES_CAP) {
                cap.recent_upstream_pushes.push_back(item);
            }
        }
        {
            let mut cea = self.cea.write().unwrap();
            self.cea_pr.restore(snap.cea_pr);
            cea.latest_event = snap.cea_latest_event;
            cea.latest_fingerprint = snap.cea_latest_fingerprint;
            cea.events_archived = snap.cea_events_archived;
            cea.cdn.seen_fingerprints.clear();
            for fp in snap.cea_seen_fingerprints {
                cea.cdn.remember_fingerprint(fp);
            }
            cea.yjfw.seen_fingerprints.clear();
            for fp in snap.cea_yjfw_seen_fingerprints {
                cea.yjfw.remember_fingerprint(fp);
            }
            cea.broadcast_fingerprints.clear();
            for fp in snap.cea_broadcast_fingerprints {
                cea.remember_broadcast(fp);
            }
            cea.cdn.recent_upstream_pushes.clear();
            for item in snap.cea_recent_upstream_pushes.into_iter().take(RECENT_UPSTREAM_PUSHES_CAP) {
                cea.cdn.recent_upstream_pushes.push_back(item);
            }
            cea.yjfw.recent_upstream_pushes.clear();
            for item in snap.cea_yjfw_recent_upstream_pushes.into_iter().take(RECENT_UPSTREAM_PUSHES_CAP) {
                cea.yjfw.recent_upstream_pushes.push_back(item);
            }
            cea.comparisons.clear();
            for c in snap.cea_comparisons.into_iter().take(20) {
                cea.comparisons.push_back(c);
            }
        }
        if let Some(rc) = snap.runtime_config_override {
            let mut cfg = self.config.write().unwrap();
            cfg.kma_enabled = rc.kma_enabled;
            cfg.sasmex_enabled = rc.sasmex_enabled;
            if rc.sasno_primary_source == "firestore" || rc.sasno_primary_source == "socket-io" {
                cfg.sasno_primary_source = rc.sasno_primary_source;
            }
            cfg.dual_monitor_enabled = rc.dual_monitor_enabled;
            if rc.sasno_poll_seconds >= 1.0 {
                cfg.sasno_poll_seconds = rc.sasno_poll_seconds;
            }
            if (0..=10).contains(&rc.target_lag_seconds) {
                cfg.target_lag_seconds = rc.target_lag_seconds;
            }
            if rc.stale_after_seconds >= 2.0 {
                cfg.stale_after_seconds = rc.stale_after_seconds;
            }
            if rc.heartbeat_seconds >= 5.0 {
                cfg.heartbeat_seconds = rc.heartbeat_seconds;
            }
            if rc.max_clients >= 1 {
                cfg.max_clients = rc.max_clients;
            }
            if rc.ui_theme == "zzz" || rc.ui_theme == "glass" {
                cfg.ui_theme = rc.ui_theme;
            }
        }
        self.proxy_monitor.restore_custom_and_overrides(
            snap.custom_proxy_nodes,
            snap.proxy_node_enabled_overrides,
        );
        {
            let mut feed = self.commission_feed.lock().unwrap();
            feed.clear();
            let mut max_id = snap.next_post_id;
            for p in snap.commission_feed.into_iter().filter(|p| {
                !(p.channel == "SYSTEM" && p.title.contains("高性能网关已上线"))
            }).take(COMMISSION_FEED_CAP) {
                max_id = max_id.max(p.id + 1);
                feed.push_back(CommissionPost::from(p));
            }
            if max_id > 1 {
                self.next_post_id.store(max_id, Ordering::Relaxed);
            }
        }
        self.prior_uptime_seconds
            .store(snap.cumulative_uptime_seconds, Ordering::Relaxed);
        tracing::info!("Restored persisted gateway state from {:?}", path);
    }

    pub fn cumulative_uptime_seconds(&self) -> u64 {
        self.prior_uptime_seconds
            .load(Ordering::Relaxed)
            .saturating_add(self.started_instant.elapsed().as_secs())
    }

    pub fn save_persistent_state(&self) {
        let Some(dir) = Self::state_dir() else {
            return;
        };
        self.save_persistent_state_to_dir(&dir);
    }

    pub fn save_persistent_state_to_dir(&self, dir: &Path) {
        // Provincial and national updates can arrive during the same tick.
        let _save = self.state_save_lock.lock().unwrap();
        let _ = std::fs::create_dir_all(dir);
        let (kma_latest_pews_event, kma_pews_detail_key, kma_pews_detail_original, kma_accepted_frames) = {
            let kma = self.kma.read().unwrap();
            (
                kma.latest_pews_event.clone(),
                kma.pews_detail_key.clone(),
                kma.pews_detail_original.clone(),
                kma.accepted_frames,
            )
        };
        let (sasno_latest_event, sasno_latest_fingerprint, sasno_latest_document_event_id, sasno_seen_fingerprints, sasno_recent_upstream_pushes) = {
            let fs = self.sasno_fs.read().unwrap();
            (
                fs.latest_event.clone(),
                fs.latest_fingerprint.clone(),
                fs.latest_document_event_id.clone(),
                fs.seen_fingerprints.iter().cloned().collect(),
                fs.recent_upstream_pushes.iter().take(RECENT_UPSTREAM_PUSHES_CAP).cloned().collect(),
            )
        };
        let (sidesis_latest_event, sidesis_latest_fingerprint, sidesis_seen_fingerprints, sidesis_recent_upstream_pushes) = {
            let io = self.sidesis_io.read().unwrap();
            (
                io.latest_event.clone(),
                io.latest_fingerprint.clone(),
                io.seen_fingerprints.iter().cloned().collect(),
                io.recent_upstream_pushes.iter().take(RECENT_UPSTREAM_PUSHES_CAP).cloned().collect(),
            )
        };
        let (cap_latest_event, cap_latest_fingerprint, cap_recent_fingerprints, cap_recent_upstream_pushes) = {
            let cap = self.sasmex_cap.read().unwrap();
            (
                cap.latest_event.clone(),
                cap.latest_fingerprint.clone(),
                cap.recent_fingerprints.iter().cloned().collect(),
                cap.recent_upstream_pushes.iter().take(RECENT_UPSTREAM_PUSHES_CAP).cloned().collect(),
            )
        };
        let (
            cea_latest_event,
            cea_latest_fingerprint,
            cea_seen_fingerprints,
            cea_yjfw_seen_fingerprints,
            cea_broadcast_fingerprints,
            cea_recent_upstream_pushes,
            cea_yjfw_recent_upstream_pushes,
            cea_comparisons,
            cea_events_archived,
        ) = {
            let cea = self.cea.read().unwrap();
            (
                cea.latest_event.clone(),
                cea.latest_fingerprint.clone(),
                cea.cdn.seen_fingerprints.iter().cloned().collect(),
                cea.yjfw.seen_fingerprints.iter().cloned().collect(),
                cea.broadcast_fingerprints.iter().cloned().collect(),
                cea.cdn.recent_upstream_pushes.iter().take(RECENT_UPSTREAM_PUSHES_CAP).cloned().collect(),
                cea.yjfw.recent_upstream_pushes.iter().take(RECENT_UPSTREAM_PUSHES_CAP).cloned().collect(),
                cea.comparisons.iter().take(20).cloned().collect(),
                cea.events_archived,
            )
        };
        let runtime_config_override = {
            let cfg = self.config.read().unwrap();
            Some(PersistedRuntimeConfig {
                kma_enabled: cfg.kma_enabled,
                sasmex_enabled: cfg.sasmex_enabled,
                sasno_primary_source: cfg.sasno_primary_source.clone(),
                dual_monitor_enabled: cfg.dual_monitor_enabled,
                sasno_poll_seconds: cfg.sasno_poll_seconds,
                target_lag_seconds: cfg.target_lag_seconds,
                stale_after_seconds: cfg.stale_after_seconds,
                heartbeat_seconds: cfg.heartbeat_seconds,
                max_clients: cfg.max_clients,
                ui_theme: cfg.ui_theme.clone(),
            })
        };
        let (custom_proxy_nodes, proxy_node_enabled_overrides) =
            self.proxy_monitor.export_custom_and_overrides();
        let commission_feed: Vec<PersistedCommissionPost> = {
            let feed = self.commission_feed.lock().unwrap();
            feed.iter()
                .take(COMMISSION_FEED_CAP)
                .map(PersistedCommissionPost::from)
                .collect()
        };
        let snap = PersistedGatewayState {
            kma_latest_pews_event,
            kma_pews_detail_key,
            kma_pews_detail_original,
            kma_accepted_frames,
            sasno_latest_event,
            sasno_latest_fingerprint,
            sasno_latest_document_event_id,
            sasno_seen_fingerprints,
            sidesis_latest_event,
            sidesis_latest_fingerprint,
            sidesis_seen_fingerprints,
            cap_latest_event,
            cap_latest_fingerprint,
            cap_recent_fingerprints,
            sasno_recent_upstream_pushes,
            sidesis_recent_upstream_pushes,
            cap_recent_upstream_pushes,
            cea_latest_event,
            cea_latest_fingerprint,
            cea_seen_fingerprints,
            cea_yjfw_seen_fingerprints,
            cea_broadcast_fingerprints,
            cea_recent_upstream_pushes,
            cea_yjfw_recent_upstream_pushes,
            cea_comparisons,
            cea_events_archived,
            cea_pr: self.cea_pr.snapshot(),
            next_post_id: self.next_post_id.load(Ordering::Relaxed),
            commission_feed,
            runtime_config_override,
            custom_proxy_nodes,
            proxy_node_enabled_overrides,
            cumulative_uptime_seconds: self.cumulative_uptime_seconds(),
        };
        let path = dir.join("gateway_state.json");
        let tmp = dir.join("gateway_state.json.tmp");
        if let Ok(bytes) = serde_json::to_vec(&snap) {
            if std::fs::write(&tmp, bytes).is_ok() {
                let _ = std::fs::rename(&tmp, &path);
            }
        }
    }

    pub fn restore_probe_history(&self) {
        let Some(path) = Self::probe_history_path() else {
            return;
        };
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return;
        };
        let Ok(snap) = serde_json::from_str::<PersistedProbeHistory>(&raw) else {
            tracing::warn!("Failed to parse persisted probe history at {:?}", path);
            return;
        };
        self.proxy_monitor.restore_snapshots(snap.proxy_nodes);
        {
            let mut kma = self.kma.write().unwrap();
            for s in snap.kma_history {
                kma.history.push_back(s);
                while kma.history.len() > HEALTH_HISTORY_CAP {
                    kma.history.pop_front();
                }
            }
        }
        {
            let mut fs = self.sasno_fs.write().unwrap();
            for s in snap.sasno_history {
                fs.history.push_back(s);
                while fs.history.len() > HEALTH_HISTORY_CAP {
                    fs.history.pop_front();
                }
            }
        }
        {
            let mut io = self.sidesis_io.write().unwrap();
            for s in snap.sidesis_history {
                io.history.push_back(s);
                while io.history.len() > HEALTH_HISTORY_CAP {
                    io.history.pop_front();
                }
            }
        }
        {
            let mut cap = self.sasmex_cap.write().unwrap();
            for s in snap.cap_history {
                cap.history.push_back(s);
                while cap.history.len() > HEALTH_HISTORY_CAP {
                    cap.history.pop_front();
                }
            }
        }
        self.jma.restore_history(snap.jma_history, snap.jma_last_latency_ms);
        {
            let mut ch = self.client_history.lock().unwrap();
            for s in snap.client_history {
                ch.push_back(s);
                while ch.len() > 60 {
                    ch.pop_front();
                }
            }
        }
        tracing::info!("Restored persisted probe history from {:?}", path);
    }

    pub fn save_probe_history(&self) {
        let Some(path) = Self::probe_history_path() else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let (jma_history, jma_last_latency_ms) = self.jma.export_history();
        let snap = PersistedProbeHistory {
            proxy_nodes: self.proxy_monitor.export_snapshots(),
            kma_history: self.kma.read().unwrap().history.iter().cloned().collect(),
            sasno_history: self.sasno_fs.read().unwrap().history.iter().cloned().collect(),
            sidesis_history: self.sidesis_io.read().unwrap().history.iter().cloned().collect(),
            cap_history: self.sasmex_cap.read().unwrap().history.iter().cloned().collect(),
            jma_history,
            jma_last_latency_ms,
            client_history: self.client_history.lock().unwrap().iter().cloned().collect(),
        };
        if let Ok(json_bytes) = serde_json::to_vec(&snap) {
            let tmp_path = path.with_extension("json.tmp");
            if std::fs::write(&tmp_path, json_bytes).is_ok() {
                let _ = std::fs::rename(&tmp_path, &path);
            }
        }
        self.save_persistent_state();
        self.jma.save_persisted_state();
    }

    fn spawn_history_saver(self: &Arc<Self>) {
        if Self::probe_history_path().is_none() {
            return;
        }
        let state = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(20));
            interval.tick().await;
            loop {
                interval.tick().await;
                state.save_probe_history();
            }
        });
    }

    fn spawn_kma_poller(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            let mut last_attempted_utc: Option<DateTime<Utc>> = None;
            let mut last_resync_attempt: Option<Instant> = None;
            loop {
                let (enabled, target_lag, lag_retry) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.kma_enabled,
                        cfg.target_lag_seconds,
                        cfg.lag_retry_seconds,
                    )
                };
                if !enabled {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    continue;
                }

                if !state.kma.read().unwrap().clock.is_synced() {
                    if let Err(err) = state.kma_synchronize_clock().await {
                        state.kma.write().unwrap().consecutive_failures += 1;
                        tracing::warn!("KMA ST clock synchronization failed: {}", err);
                        tokio::time::sleep(Duration::from_secs(2)).await;
                        continue;
                    }
                }

                let Some(now_epoch) = state.kma.read().unwrap().clock.now_epoch() else {
                    tokio::time::sleep(Duration::from_millis(200)).await;
                    continue;
                };
                let target_epoch = (now_epoch as i64) - target_lag;
                let Some(target_utc) = Utc.timestamp_opt(target_epoch, 0).single() else {
                    continue;
                };
                if last_attempted_utc == Some(target_utc) {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    continue;
                }
                last_attempted_utc = Some(target_utc);

                let mut accepted = false;
                for extra_lag in 0..=lag_retry.max(0) {
                    let candidate = target_utc - ChronoDuration::seconds(extra_lag);
                    let latest = state.kma.read().unwrap().latest_frame_utc;
                    if let Some(l) = latest {
                        if candidate <= l {
                            continue;
                        }
                    }
                    let stamp = candidate.format("%Y%m%d%H%M%S").to_string();
                    match state.kma_fetch(&format!("data/{}.b", stamp)).await {
                        Ok(fetched) => {
                            state.kma.write().unwrap().last_official_status = Some(fetched.status);
                            if fetched.status == 404 {
                                continue;
                            }
                            if fetched.status != 200 {
                                state.kma.write().unwrap().station_attempt = None;
                                state.record_kma_anomaly(
                                    candidate,
                                    &fetched.body,
                                    Some(&fetched),
                                    json!({ "header": Value::Null, "rawMmi": Value::Null, "Data": Value::Null }),
                                    vec!["upstream_http_error".to_string()],
                                    "http",
                                    Some((
                                        "ConnectionError".to_string(),
                                        format!("KMA frame {}.b returned HTTP {}", stamp, fetched.status),
                                    )),
                                    false,
                                );
                                break;
                            }
                            if state
                                .accept_kma_frame(candidate, &fetched.body, Some(&fetched))
                                .await
                                .is_ok()
                            {
                                accepted = true;
                            }
                            break;
                        }
                        Err(err) => {
                            tracing::debug!("KMA frame {} fetch error: {}", stamp, err);
                            break;
                        }
                    }
                }

                if !accepted {
                    let (failures, entered_degraded) = {
                        let mut kma = state.kma.write().unwrap();
                        kma.consecutive_failures += 1;
                        let f = kma.consecutive_failures;
                        let sample_due = kma
                            .last_sample_instant
                            .map(|t| t.elapsed() >= Duration::from_secs(15))
                            .unwrap_or(true);
                        if f >= 3 && sample_due {
                            kma.last_sample_instant = Some(Instant::now());
                            let code = kma.last_official_status;
                            let st = if f >= 5 { "down" } else { "degraded" };
                            let note = sanitize_public_error(code, kma.last_error.as_deref(), None);
                            push_health_sample(&mut kma.history, st, None, code, note);
                        }
                        let entered = f >= 5 && !kma.was_degraded;
                        if entered {
                            kma.was_degraded = true;
                        }
                        (f, entered)
                    };
                    if entered_degraded {
                        let status_code = state.kma.read().unwrap().last_official_status;
                        state.push_commission(
                            "KMA-STATION",
                            "WARN",
                            "[降级] KMA PEWS 连续拉帧失败",
                            format!(
                                "已连续 {} 次未获取到有效测站帧 (HTTP {})，正在尝试重校时钟。",
                                failures,
                                status_code
                                    .map(|c| c.to_string())
                                    .unwrap_or_else(|| "--".to_string())
                            ),
                            json!({ "consecutiveFailures": failures, "httpStatus": status_code }),
                        );
                    }
                    let resync_due = last_resync_attempt
                        .map(|t| t.elapsed() >= Duration::from_secs(30))
                        .unwrap_or(true);
                    if failures >= 3 && resync_due {
                        last_resync_attempt = Some(Instant::now());
                        if let Err(err) = state.kma_synchronize_clock().await {
                            state.kma.write().unwrap().last_error = Some(err);
                        }
                    }
                } else {
                    last_resync_attempt = None;
                }

                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        });
    }

    fn record_sasno_error(
        &self,
        http_status: Option<u16>,
        error_msg: String,
        retry_after_secs: f64,
        base_poll_secs: f64,
    ) -> f64 {
        let (delay, entered_degraded, failures) = {
            let mut fs = self.sasno_fs.write().unwrap();
            fs.connected = false;
            fs.last_http_status = http_status;
            fs.consecutive_failures += 1;
            fs.last_error = Some(error_msg.clone());
            let (base, maximum) = if http_status == Some(429) {
                (60.0, 900.0)
            } else {
                (5.0, 300.0)
            };
            let exp = 2.0f64.powi((fs.consecutive_failures.saturating_sub(1)).min(10) as i32);
            let delay = (base_poll_secs.max(base) * exp)
                .min(maximum)
                .max(retry_after_secs);
            fs.retry_delay_seconds = delay;
            let next_dt = Utc::now() + ChronoDuration::milliseconds((delay * 1000.0) as i64);
            fs.next_attempt_at = Some(next_dt.to_rfc3339());

            let sample_status = if http_status == Some(429) || fs.consecutive_failures < 3 {
                "degraded"
            } else {
                "down"
            };
            let note = sanitize_public_error(http_status, Some(&error_msg), Some(delay));
            let lat = fs.last_latency_ms;
            push_health_sample(&mut fs.history, sample_status, lat, http_status, note);
            fs.last_sample_instant = Some(Instant::now());

            let entered = !fs.was_degraded;
            fs.was_degraded = true;
            (delay, entered, fs.consecutive_failures)
        };

        if entered_degraded {
            let (admin_title, admin_summary, pub_title, pub_summary) = if http_status == Some(429) {
                (
                    "[限流] SASNO Firestore 触发 HTTP 429 配额保护".to_string(),
                    format!(
                        "上游 Firestore 返回 HTTP 429 (RESOURCE_EXHAUSTED)，已进入指数退避，将在 {:.0}s 后重试。",
                        delay
                    ),
                    "[限流] SASMEX 预警 API 触发上游限流 (HTTP 429)".to_string(),
                    format!(
                        "SASMEX 预警通道上游触发限流保护 (HTTP 429)，已自动退避，将在 {:.0}s 后重试。",
                        delay
                    ),
                )
            } else {
                (
                    "[降级] SASNO Firestore 实时长连接异常".to_string(),
                    format!(
                        "Firestore Listen 流中断 (连续 {} 次)，将在 {:.0}s 后自动重连。",
                        failures, delay
                    ),
                    "[波动] SASMEX 预警 API 连接波动".to_string(),
                    format!(
                        "SASMEX 预警通道上游连接异常 (连续 {} 次)，将在 {:.0}s 后自动重连。",
                        failures, delay
                    ),
                )
            };
            self.push_commission_ex(
                "SASMEX-EEW",
                if http_status == Some(429) { "WARN" } else { "ERROR" },
                admin_title,
                admin_summary,
                json!({
                    "httpStatus": http_status,
                    "retryDelaySeconds": delay,
                    "consecutiveFailures": failures,
                    "error": error_msg,
                }),
                false,
                Some(pub_title),
                Some(pub_summary),
            );
        }

        delay
    }

    fn mark_sasno_contact(&self, sample_note: Option<String>) {
        let now = Utc::now();
        let recovered = {
            let mut fs = self.sasno_fs.write().unwrap();
            fs.connected = true;
            fs.last_http_status = Some(200);
            fs.last_poll_at = Some(now);
            fs.last_error = None;
            fs.consecutive_failures = 0;
            fs.next_attempt_at = None;
            fs.frames_received += 1;
            let was_deg = fs.was_degraded;
            fs.was_degraded = false;
            let sample_due = was_deg
                || fs
                    .last_sample_instant
                    .map(|t| t.elapsed() >= Duration::from_secs(25))
                    .unwrap_or(true);
            if sample_due {
                fs.last_sample_instant = Some(Instant::now());
                let lat = fs.last_latency_ms;
                push_health_sample(&mut fs.history, "ok", lat, Some(200), sample_note);
            }
            was_deg
        };
        if recovered {
            self.push_commission_ex(
                "SASMEX-EEW",
                "INFO",
                "[恢复] SASNO Firestore 实时推送流已恢复在线",
                "Firestore WebChannel Listen 长连接已重新建立，零空转配额消耗。",
                json!({ "status": "ok", "transportMode": "firestore-listen" }),
                false,
                Some("[恢复] SASMEX 预警通道已恢复正常在线".to_string()),
                Some("SASMEX 实时预警通道已恢复连接并正常运行。".to_string()),
            );
        }
    }

    fn process_sasno_firestore_document(
        &self,
        raw_doc: &Value,
        raw_bytes: &[u8],
        doc_url: &str,
        rtt_secs: f64,
        dual_enabled: bool,
        is_primary: bool,
        sasmex_enabled: bool,
        cmp_dir: Option<&PathBuf>,
        compare_fs_fingerprint: &mut Option<String>,
    ) -> Result<(), String> {
        let now = Utc::now();
        let received_at_utc = now.to_rfc3339();

        let doc = parse_firestore_document(raw_doc)?;
        let mut event = parse_sasno_event(&doc)?;
        let src = doc
            .get("SASNOEVENTDATA")
            .or_else(|| doc.get("sasnoeventdata"))
            .unwrap_or(&doc);
        if src.get("isSimulation").and_then(|v| v.as_bool()) == Some(true)
            || src.get("isReplay").and_then(|v| v.as_bool()) == Some(true)
        {
            return Err("SASNO document is explicitly marked simulation/replay".to_string());
        }
        if let Some(ut) = raw_doc.get("updateTime") {
            if let Some(obj) = event.as_object_mut() {
                obj.insert("updated".to_string(), ut.clone());
            }
        }

        // Dual-monitor comparison tracking
        if dual_enabled {
            if let Some(fields) = raw_doc.get("fields") {
                let fp = canonical_json_fingerprint(fields);
                if compare_fs_fingerprint.as_ref() != Some(&fp) {
                    let is_base = compare_fs_fingerprint.is_none();
                    if !is_base {
                        let mut origs = BTreeMap::new();
                        origs.insert(
                            "raw/firestore-document.json".to_string(),
                            raw_bytes.to_vec(),
                        );
                        origs.insert(
                            "parsed.json".to_string(),
                            serde_json::to_vec_pretty(&doc).unwrap_or_default(),
                        );
                        let epoch_ms = event
                            .get("epochMs")
                            .and_then(|v| v.as_i64())
                            .unwrap_or(now.timestamp_millis());
                        let ev_dt = Utc
                            .timestamp_millis_opt(epoch_ms)
                            .single()
                            .unwrap_or(now);
                        let report = json!({
                            "schemaVersion": 1,
                            "transport": "firestore-listen",
                            "recordKind": "change",
                            "publishedToApp": false,
                            "endpoint": doc_url,
                            "httpStatus": 200,
                            "receivedAtUtc": received_at_utc,
                            "roundTripSeconds": rtt_secs,
                            "originalSha256": sha256_hex(raw_bytes),
                            "contentSha256": fp,
                            "previousContentSha256": *compare_fs_fingerprint,
                            "eventTimeUtc": ev_dt.to_rfc3339(),
                            "eventDateBasis": "SASNOEVENTDATA.unix",
                            "recordedAtUtc": Utc::now().to_rfc3339(),
                        });
                        self.compare_archive.submit(
                            report,
                            origs,
                            ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                        );
                    }
                    if let Some(dir) = cmp_dir {
                        let _ = atomic_write_bytes(
                            &dir.join("firestore-latest.original.json"),
                            raw_bytes,
                        );
                        if is_base {
                            let _ = atomic_write_bytes(
                                &dir.join("firestore-baseline.original.json"),
                                raw_bytes,
                            );
                        }
                    }
                    *compare_fs_fingerprint = Some(fp);
                }
            }
        }

        // Primary relay state update
        let fp = canonical_json_fingerprint(&doc);
        let epoch_ms = event.get("epochMs").and_then(|v| v.as_i64()).unwrap_or(0);
        self.mark_sasno_contact(Some("实时数据同步".to_string()));

        let should_publish = self.sasno_fs.write().unwrap().accept_document(&mut event, fp, now);
        if should_publish {
            {
                let mut fs = self.sasno_fs.write().unwrap();
                fs.recent_upstream_pushes.push_front(json!({
                    "receivedAtUtc": received_at_utc,
                    "source": "sasno-firestore",
                    "eventId": event.get("eventId"),
                    "payload": event,
                }));
                while fs.recent_upstream_pushes.len() > RECENT_UPSTREAM_PUSHES_CAP {
                    fs.recent_upstream_pushes.pop_back();
                }
            }
            self.save_persistent_state();
        }
        let event_id = event
            .get("eventId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();

        if should_publish && is_primary && sasmex_enabled {
            let emitted = json!({
                "type": "update",
                "source": "sasmex",
                "Data": event,
            });
            if let Ok(s) = serde_json::to_string(&emitted) {
                let _ = self.sasmex_tx.send(s);
            }
            let ev_dt = Utc
                .timestamp_millis_opt(epoch_ms)
                .single()
                .unwrap_or(now);
            let mut origs = BTreeMap::new();
            origs.insert(
                "raw/firestore-document.json".to_string(),
                raw_bytes.to_vec(),
            );
            origs.insert(
                "parsed.json".to_string(),
                serde_json::to_vec_pretty(&event).unwrap_or_default(),
            );
            origs.insert(
                "emitted.json".to_string(),
                serde_json::to_vec_pretty(&emitted).unwrap_or_default(),
            );
            let report = json!({
                "schemaVersion": 1,
                "source": "sasmex",
                "transport": "firestore-listen",
                "publishedToApp": true,
                "endpoint": doc_url,
                "eventTimeUtc": ev_dt.to_rfc3339(),
                "eventDateBasis": "SASNOEVENTDATA.unix",
                "recordedAtUtc": received_at_utc,
                "eventId": event_id,
                "rawDocument": "raw/firestore-document.json",
                "parsedJson": "parsed.json",
                "emittedJson": "emitted.json",
            });
            self.sasmex_archive.submit(
                report,
                origs,
                ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
            );
            let alert_title = format!(
                "【SASMEX预警】{} ({})",
                event
                    .get("region")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Mexico"),
                event
                    .get("intensidad")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Alert")
            );
            self.push_commission_ex(
                "SASMEX-EEW",
                "ALERT",
                alert_title.clone(),
                "已通过 SASNO Firestore Listen 实时推送至客户端并归档",
                emitted,
                false,
                Some(alert_title),
                Some("已向 /sasmex-eew 实时推送通道广播最新墨西哥地震预警。".to_string()),
            );
        }

        Ok(())
    }

    fn spawn_sasno_firestore_poller(self: &Arc<Self>) {
        // Companion 60s zero-quota latency probe matching mapa.sasno.net (SASNO_SONDEO_LATENCIA = 60000ms)
        let probe_state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let active = {
                    let cfg = probe_state.config.read().unwrap();
                    cfg.sasmex_enabled || cfg.dual_monitor_enabled
                };
                if active {
                    let probe_url = format!(
                        "https://firestore.googleapis.com/generate_204?t={}",
                        Utc::now().timestamp_millis()
                    );
                    let t0 = Instant::now();
                    if let Ok(resp) = probe_state
                        .http_client
                        .get(&probe_url)
                        .timeout(Duration::from_secs(10))
                        .header("User-Agent", "RhythmQuake-SASNO-Realtime/2.0-Rust")
                        .header("Cache-Control", "no-store")
                        .send()
                        .await
                    {
                        if resp.status().as_u16() == 204 || resp.status().is_success() {
                            let ms = (t0.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
                            let mut fs = probe_state.sasno_fs.write().unwrap();
                            fs.last_latency_ms = Some(ms);
                            fs.last_latency_probe_at = Some(Utc::now());
                        }
                    }
                }
                tokio::time::sleep(Duration::from_secs(60)).await;
            }
        });

        // Dedicated streaming HTTP client (no short overall request timeout; per-chunk watchdog enforces 90s limit)
        let stream_client = Client::builder()
            .connect_timeout(Duration::from_secs(15))
            .tcp_keepalive(Duration::from_secs(30))
            .pool_max_idle_per_host(2)
            .build()
            .expect("Failed to initialize Firestore Listen streaming client");

        let state = Arc::clone(self);
        tokio::spawn(async move {
            // Load comparison baseline snapshot if sasmex_compare_directory exists
            let mut compare_fs_fingerprint: Option<String> = None;
            {
                let cmp_dir = state.config.read().unwrap().sasmex_compare_directory.clone();
                if let Some(dir) = cmp_dir {
                    for name in [
                        "firestore-latest.original.json",
                        "firestore-baseline.original.json",
                    ] {
                        let p = dir.join(name);
                        if let Ok(bytes) = std::fs::read(&p) {
                            if let Ok(doc) = serde_json::from_slice::<Value>(&bytes) {
                                if let Some(fields) = doc.get("fields") {
                                    compare_fs_fingerprint =
                                        Some(canonical_json_fingerprint(fields));
                                    break;
                                }
                            }
                        }
                    }
                }
            }

            let mut rid_counter: u32 = 10000 + (Utc::now().timestamp_subsec_millis() % 70000);

            loop {
                let (
                    sasmex_enabled,
                    dual_enabled,
                    db_path,
                    doc_path,
                    doc_url,
                    channel_url,
                    poll_secs,
                    cmp_dir,
                ) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.sasmex_enabled,
                        cfg.dual_monitor_enabled,
                        cfg.firestore_database_path(),
                        cfg.firestore_document_path(),
                        cfg.firestore_document_url(),
                        cfg.firestore_listen_channel_url().to_string(),
                        cfg.sasno_poll_seconds,
                        cfg.sasmex_compare_directory.clone(),
                    )
                };

                if !sasmex_enabled && !dual_enabled {
                    state.sasno_fs.write().unwrap().connected = false;
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    continue;
                }

                // Step 1: Firestore WebChannel Listen handshake (POST + addTarget)
                rid_counter = rid_counter.wrapping_add(1);
                let zx = format!("rq{}", Utc::now().timestamp_millis());
                let listen_req = json!({
                    "database": db_path,
                    "addTarget": {
                        "documents": {
                            "documents": [doc_path]
                        },
                        "targetId": 2
                    }
                });
                let handshake_started = Instant::now();
                let post_res = stream_client
                    .post(&channel_url)
                    .timeout(Duration::from_secs(20))
                    .query(&[
                        ("database", db_path.as_str()),
                        ("VER", "8"),
                        ("RID", &rid_counter.to_string()),
                        ("CVER", "22"),
                        ("X-HTTP-Session-Id", "gsessionid"),
                        ("zx", zx.as_str()),
                        ("t", "1"),
                    ])
                    .header("X-Goog-Api-Client", "gl-js/ fire/10.12.2")
                    .header("User-Agent", "RhythmQuake-SASNO-Realtime/2.0-Rust")
                    .form(&[
                        ("count", "1"),
                        ("ofs", "0"),
                        ("req0___data__", &listen_req.to_string()),
                    ])
                    .send()
                    .await;

                let (sid, gsessionid) = match post_res {
                    Ok(resp) => {
                        let status = resp.status().as_u16();
                        let retry_after = resp
                            .headers()
                            .get("retry-after")
                            .and_then(|v| v.to_str().ok())
                            .and_then(|s| s.parse::<f64>().ok())
                            .unwrap_or(0.0);
                        let gsession = resp
                            .headers()
                            .get("x-http-session-id")
                            .and_then(|v| v.to_str().ok())
                            .map(|s| s.to_string());
                        let body = resp.bytes().await.unwrap_or_default().to_vec();

                        if status != 200 {
                            if let Some(ref dir) = cmp_dir {
                                let _ = atomic_write_bytes(
                                    &dir.join("firestore-error.original.json"),
                                    &body,
                                );
                            }
                            let delay = state.record_sasno_error(
                                Some(status),
                                format!("Firestore Listen handshake returned HTTP {}", status),
                                retry_after,
                                poll_secs,
                            );
                            state.write_compare_status_file();
                            tokio::time::sleep(Duration::from_secs_f64(delay)).await;
                            continue;
                        }

                        let mut init_parser = WebChannelFrameParser::new();
                        let mut extracted_sid = None;
                        let mut quota_hit = false;
                        if let Ok(events) = init_parser.push_bytes(&body) {
                            for ev in events {
                                match ev {
                                    WebChannelEvent::SessionInit { sid, .. } => {
                                        extracted_sid = Some(sid);
                                    }
                                    WebChannelEvent::Error {
                                        code,
                                        status: ref st,
                                        ref message,
                                    } => {
                                        if is_quota_exhausted_code(
                                            code,
                                            st.as_deref(),
                                            Some(message.as_str()),
                                        ) {
                                            quota_hit = true;
                                        }
                                    }
                                    _ => {}
                                }
                            }
                        }

                        if quota_hit {
                            let delay = state.record_sasno_error(
                                Some(429),
                                "Firestore Listen returned RESOURCE_EXHAUSTED (429)".to_string(),
                                retry_after,
                                poll_secs,
                            );
                            state.write_compare_status_file();
                            tokio::time::sleep(Duration::from_secs_f64(delay)).await;
                            continue;
                        }

                        match (extracted_sid, gsession) {
                            (Some(s), Some(g)) => (s, g),
                            _ => {
                                let delay = state.record_sasno_error(
                                    Some(502),
                                    "Firestore Listen handshake missing SID or gsessionid".to_string(),
                                    0.0,
                                    poll_secs,
                                );
                                state.write_compare_status_file();
                                tokio::time::sleep(Duration::from_secs_f64(delay)).await;
                                continue;
                            }
                        }
                    }
                    Err(err) => {
                        let delay = state.record_sasno_error(
                            None,
                            format!("Firestore Listen handshake failed: {}", err),
                            0.0,
                            poll_secs,
                        );
                        state.write_compare_status_file();
                        tokio::time::sleep(Duration::from_secs_f64(delay)).await;
                        continue;
                    }
                };

                {
                    let mut fs = state.sasno_fs.write().unwrap();
                    fs.transport_mode = "firestore-listen".to_string();
                    fs.stream_sessions += 1;
                }

                // Step 2: Persistent WebChannel GET streaming loop (reuses SID + AID across HTTP rotations = 0 extra reads)
                let mut parser = WebChannelFrameParser::new();
                let mut session_broken = false;
                let mut backoff_secs: Option<f64> = None;

                while !session_broken {
                    let (still_active, dual_now, primary_now, sasmex_now, cmp_now) = {
                        let cfg = state.config.read().unwrap();
                        (
                            cfg.sasmex_enabled || cfg.dual_monitor_enabled,
                            cfg.dual_monitor_enabled,
                            cfg.sasno_primary_source == "firestore",
                            cfg.sasmex_enabled,
                            cfg.sasmex_compare_directory.clone(),
                        )
                    };
                    if !still_active {
                        break;
                    }

                    let aid_str = parser.last_aid.to_string();
                    let zx_get = format!("rqg{}", Utc::now().timestamp_millis());
                    let get_res = stream_client
                        .get(&channel_url)
                        .query(&[
                            ("database", db_path.as_str()),
                            ("VER", "8"),
                            ("RID", "rpc"),
                            ("SID", sid.as_str()),
                            ("AID", aid_str.as_str()),
                            ("CI", "0"),
                            ("TYPE", "xmlhttp"),
                            ("zx", zx_get.as_str()),
                            ("t", "1"),
                            ("gsessionid", gsessionid.as_str()),
                        ])
                        .header("X-Goog-Api-Client", "gl-js/ fire/10.12.2")
                        .header("User-Agent", "RhythmQuake-SASNO-Realtime/2.0-Rust")
                        .send()
                        .await;

                    let resp = match get_res {
                        Ok(r) => r,
                        Err(err) => {
                            backoff_secs = Some(state.record_sasno_error(
                                None,
                                format!("Firestore Listen stream connect error: {}", err),
                                0.0,
                                poll_secs,
                            ));
                            break;
                        }
                    };

                    let status = resp.status().as_u16();
                    if status != 200 {
                        let retry_after = resp
                            .headers()
                            .get("retry-after")
                            .and_then(|v| v.to_str().ok())
                            .and_then(|s| s.parse::<f64>().ok())
                            .unwrap_or(0.0);
                        let err_body = resp.bytes().await.unwrap_or_default().to_vec();
                        if let Some(ref dir) = cmp_now {
                            let _ = atomic_write_bytes(
                                &dir.join("firestore-error.original.json"),
                                &err_body,
                            );
                        }
                        // HTTP 400 ("Unknown SID") means session expired; reconnect cleanly without harsh penalty
                        if status == 400 {
                            tracing::info!("Firestore Listen session expired (HTTP 400), re-establishing");
                            state.sasno_fs.write().unwrap().connected = false;
                            backoff_secs = Some(2.0);
                        } else {
                            backoff_secs = Some(state.record_sasno_error(
                                Some(status),
                                format!("Firestore Listen stream returned HTTP {}", status),
                                retry_after,
                                poll_secs,
                            ));
                        }
                        break;
                    }

                    let mut byte_stream = resp.bytes_stream();
                    // Watchdog: 90s max silence (matching mapa.sasno.net SASNO_MAX_SIN_CONTACTO = 90000ms)
                    loop {
                        let next_item = tokio::select! {
                            _ = state.config_notify.notified() => {
                                let keep_going = {
                                    let cfg = state.config.read().unwrap();
                                    cfg.sasmex_enabled || cfg.dual_monitor_enabled
                                };
                                if !keep_going {
                                    session_broken = true;
                                    break;
                                }
                                continue;
                            }
                            chunk_res = tokio::time::timeout(Duration::from_secs(90), byte_stream.next()) => chunk_res,
                        };

                        match next_item {
                            Ok(Some(Ok(chunk))) => {
                                match parser.push_bytes(&chunk) {
                                    Ok(events) => {
                                        for ev in events {
                                            match ev {
                                                WebChannelEvent::DocumentChange { raw_document } => {
                                                    let raw_bytes = serde_json::to_vec(&raw_document)
                                                        .unwrap_or_default();
                                                    let rtt = handshake_started.elapsed().as_secs_f64();
                                                    if let Err(parse_err) = state
                                                        .process_sasno_firestore_document(
                                                            &raw_document,
                                                            &raw_bytes,
                                                            &doc_url,
                                                            rtt,
                                                            dual_now,
                                                            primary_now,
                                                            sasmex_now,
                                                            cmp_now.as_ref(),
                                                            &mut compare_fs_fingerprint,
                                                        )
                                                    {
                                                        tracing::warn!(
                                                            "SASNO Firestore document parse/filter: {}",
                                                            parse_err
                                                        );
                                                        state.sasno_fs.write().unwrap().last_error =
                                                            Some(parse_err);
                                                    }
                                                    state.write_compare_status_file();
                                                }
                                                WebChannelEvent::TargetAdded
                                                | WebChannelEvent::TargetCurrent
                                                | WebChannelEvent::Noop => {
                                                    state.mark_sasno_contact(None);
                                                    state.write_compare_status_file();
                                                }
                                                WebChannelEvent::TargetRemoved { code, message } => {
                                                    let is_429 = is_quota_exhausted_code(
                                                        code,
                                                        None,
                                                        message.as_deref(),
                                                    );
                                                    let http_code = if is_429 { Some(429) } else { Some(503) };
                                                    let msg = message.unwrap_or_else(|| {
                                                        format!("Firestore target removed (code {:?})", code)
                                                    });
                                                    backoff_secs = Some(state.record_sasno_error(
                                                        http_code,
                                                        msg,
                                                        0.0,
                                                        poll_secs,
                                                    ));
                                                    session_broken = true;
                                                    break;
                                                }
                                                WebChannelEvent::Error {
                                                    code,
                                                    status: st,
                                                    message,
                                                } => {
                                                    let is_429 = is_quota_exhausted_code(
                                                        code,
                                                        st.as_deref(),
                                                        Some(message.as_str()),
                                                    );
                                                    let http_code = if is_429 { Some(429) } else { Some(502) };
                                                    backoff_secs = Some(state.record_sasno_error(
                                                        http_code,
                                                        message,
                                                        0.0,
                                                        poll_secs,
                                                    ));
                                                    session_broken = true;
                                                    break;
                                                }
                                                WebChannelEvent::Stop => {
                                                    tracing::info!("Firestore Listen received stop frame, will reconnect");
                                                    state.sasno_fs.write().unwrap().connected = false;
                                                    backoff_secs = Some(2.0);
                                                    session_broken = true;
                                                    break;
                                                }
                                                WebChannelEvent::SessionInit { .. } => {}
                                            }
                                        }
                                        if session_broken {
                                            break;
                                        }
                                    }
                                    Err(parse_err) => {
                                        backoff_secs = Some(state.record_sasno_error(
                                            None,
                                            parse_err,
                                            0.0,
                                            poll_secs,
                                        ));
                                        session_broken = true;
                                        break;
                                    }
                                }
                            }
                            Ok(Some(Err(err))) => {
                                backoff_secs = Some(state.record_sasno_error(
                                    None,
                                    format!("Firestore Listen chunk read error: {}", err),
                                    0.0,
                                    poll_secs,
                                ));
                                session_broken = true;
                                break;
                            }
                            Ok(None) => {
                                // Clean EOF on long-poll GET: seamlessly continue with same SID & AID!
                                break;
                            }
                            Err(_) => {
                                // 90s watchdog silence exceeded (matching SASNO_MAX_SIN_CONTACTO)
                                backoff_secs = Some(state.record_sasno_error(
                                    None,
                                    "Firestore Listen watchdog timeout (>90s without server contact)"
                                        .to_string(),
                                    0.0,
                                    poll_secs,
                                ));
                                session_broken = true;
                                break;
                            }
                        }
                    }
                }

                state.write_compare_status_file();
                if let Some(delay) = backoff_secs {
                    tokio::time::sleep(Duration::from_secs_f64(delay)).await;
                } else {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            }
        });
    }

    fn spawn_sidesis_socketio_listener(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let (sasmex_enabled, dual_enabled, raw_url, reconnect_secs) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.sasmex_enabled,
                        cfg.dual_monitor_enabled,
                        cfg.sidesis_url.clone(),
                        cfg.sidesis_reconnect_seconds,
                    )
                };

                if !sasmex_enabled && !dual_enabled {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    continue;
                }

                let ws_url = socket_url_with_engine_query(&raw_url);
                {
                    let mut io = state.sidesis_io.write().unwrap();
                    io.attempts += 1;
                }

                match tokio_tungstenite::connect_async(&ws_url).await {
                    Ok((mut ws_stream, _)) => {
                        {
                            let mut io = state.sidesis_io.write().unwrap();
                            io.connected = false;
                        }
                        loop {
                            let next_msg = tokio::select! {
                                _ = state.config_notify.notified() => {
                                    let should_stop = {
                                        let cfg = state.config.read().unwrap();
                                        !cfg.sasmex_enabled && !cfg.dual_monitor_enabled
                                    };
                                    if should_stop {
                                        let _ = ws_stream.close(None).await;
                                        break;
                                    }
                                    continue;
                                }
                                res = tokio::time::timeout(Duration::from_secs(65), ws_stream.next()) => res,
                            };
                            let Ok(Some(msg_res)) = next_msg else {
                                break;
                            };
                            let Ok(msg) = msg_res else {
                                break;
                            };
                            let text = match msg {
                                tokio_tungstenite::tungstenite::Message::Text(t) => t,
                                tokio_tungstenite::tungstenite::Message::Binary(b) => {
                                    String::from_utf8_lossy(&b).to_string()
                                }
                                _ => continue,
                            };
                            if text.is_empty() {
                                continue;
                            }
                            let now = Utc::now();
                            {
                                let mut io = state.sidesis_io.write().unwrap();
                                io.frames += 1;
                                io.last_frame_at = Some(now);
                                io.last_error = None;
                                io.consecutive_failures = 0;
                            }

                            if text.starts_with('0') {
                                let _ = ws_stream
                                    .send(tokio_tungstenite::tungstenite::Message::Text(
                                        "40".to_string(),
                                    ))
                                    .await;
                                continue;
                            }
                            if text == "2" {
                                let _ = ws_stream
                                    .send(tokio_tungstenite::tungstenite::Message::Text(
                                        "3".to_string(),
                                    ))
                                    .await;
                                continue;
                            }
                            if text.starts_with("40") {
                                let mut io = state.sidesis_io.write().unwrap();
                                io.connected = true;
                                io.last_sample_instant = Some(Instant::now());
                                push_health_sample(
                                    &mut io.history,
                                    "ok",
                                    None,
                                    None,
                                    Some("Socket.IO 已连接".to_string()),
                                );
                                continue;
                            }
                            {
                                let mut io = state.sidesis_io.write().unwrap();
                                let sample_due = io.connected
                                    && io
                                        .last_sample_instant
                                        .map(|t| t.elapsed() >= Duration::from_secs(30))
                                        .unwrap_or(true);
                                if sample_due {
                                    io.last_sample_instant = Some(Instant::now());
                                    push_health_sample(&mut io.history, "ok", None, None, None);
                                }
                            }
                            if text.starts_with('1') || text.starts_with("41") {
                                break;
                            }

                            if let Some((event_name, payload)) = parse_socket_io_frame(&text) {
                                {
                                    let mut io = state.sidesis_io.write().unwrap();
                                    io.business_frames += 1;
                                    io.last_business_at = Some(now);
                                }
                                if let Some(event) = parse_sidesis_message(&event_name, &payload) {
                                    let fp = canonical_json_fingerprint(&payload);
                                    let is_new = {
                                        let mut io = state.sidesis_io.write().unwrap();
                                        io.eligible_eew_frames += 1;
                                        if io.seen_fingerprints.contains(&fp) {
                                            io.duplicate_eew_frames += 1;
                                            false
                                        } else {
                                            io.new_eew_contents += 1;
                                            io.seen_fingerprints.push_back(fp.clone());
                                            while io.seen_fingerprints.len() > 256 {
                                                io.seen_fingerprints.pop_front();
                                            }
                                            io.latest_event = Some(event.clone());
                                            io.latest_fingerprint = Some(fp);
                                            io.recent_upstream_pushes.push_front(json!({
                                                "receivedAtUtc": now.to_rfc3339(),
                                                "source": "sidesis-socketio",
                                                "eventId": event.get("eventId"),
                                                "payload": event,
                                            }));
                                            while io.recent_upstream_pushes.len() > RECENT_UPSTREAM_PUSHES_CAP {
                                                io.recent_upstream_pushes.pop_back();
                                            }
                                            io.last_change_at = Some(now);
                                            io.accepted_updates += 1;
                                            true
                                        }
                                    };

                                    if is_new {
                                        state.save_persistent_state();
                                        let (is_primary, dual_on) = {
                                            let cfg = state.config.read().unwrap();
                                            (
                                                cfg.sasno_primary_source == "socket-io"
                                                    && cfg.sasmex_enabled,
                                                cfg.dual_monitor_enabled,
                                            )
                                        };
                                        let epoch_ms = event
                                            .get("epochMs")
                                            .and_then(|v| v.as_i64())
                                            .unwrap_or(now.timestamp_millis());
                                        let ev_dt = Utc
                                            .timestamp_millis_opt(epoch_ms)
                                            .single()
                                            .unwrap_or(now);

                                        if dual_on {
                                            let mut origs = BTreeMap::new();
                                            origs.insert(
                                                "raw/socketio-frame.txt".to_string(),
                                                text.as_bytes().to_vec(),
                                            );
                                            let report = json!({
                                                "schemaVersion": 1,
                                                "transport": "socket-io",
                                                "recordKind": "business-frame",
                                                "publishedToApp": false,
                                                "endpoint": ws_url,
                                                "receivedAtUtc": now.to_rfc3339(),
                                                "eventName": event_name,
                                                "eligibleForExistingAppParser": true,
                                                "duplicateContent": false,
                                                "eventTimeUtc": ev_dt.to_rfc3339(),
                                                "recordedAtUtc": now.to_rfc3339(),
                                            });
                                            state.compare_archive.submit(
                                                report,
                                                origs,
                                                ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                                            );
                                        }

                                        if is_primary {
                                            let emitted = json!({
                                                "type": "update",
                                                "source": "sasmex",
                                                "Data": event,
                                            });
                                            if let Ok(s) = serde_json::to_string(&emitted) {
                                                let _ = state.sasmex_tx.send(s);
                                            }
                                            let mut origs = BTreeMap::new();
                                            origs.insert(
                                                "raw/socketio-frame.txt".to_string(),
                                                text.as_bytes().to_vec(),
                                            );
                                            origs.insert(
                                                "parsed.json".to_string(),
                                                serde_json::to_vec_pretty(&event)
                                                    .unwrap_or_default(),
                                            );
                                            origs.insert(
                                                "emitted.json".to_string(),
                                                serde_json::to_vec_pretty(&emitted)
                                                    .unwrap_or_default(),
                                            );
                                            let report = json!({
                                                "schemaVersion": 1,
                                                "source": "sasmex",
                                                "transport": "sidesis-socket-io",
                                                "endpoint": raw_url,
                                                "eventName": event_name,
                                                "recordedAtUtc": now.to_rfc3339(),
                                                "eventTimeUtc": ev_dt.to_rfc3339(),
                                                "eventId": event.get("id"),
                                                "rawFrame": "raw/socketio-frame.txt",
                                                "parsedJson": "parsed.json",
                                                "emittedJson": "emitted.json",
                                            });
                                            state.sasmex_archive.submit(
                                                report,
                                                origs,
                                                ev_dt.format("%Y%m%dT%H%M%SZ").to_string(),
                                            );
                                        }
                                    }
                                } else {
                                    state.sidesis_io.write().unwrap().ignored_business_frames += 1;
                                }
                            } else {
                                state.sidesis_io.write().unwrap().transport_frames += 1;
                            }
                        }
                    }
                    Err(err) => {
                        let mut io = state.sidesis_io.write().unwrap();
                        let err_str = err.to_string();
                        io.last_error = Some(err_str.clone());
                        io.consecutive_failures += 1;
                        let st = if io.consecutive_failures >= 3 {
                            "down"
                        } else {
                            "degraded"
                        };
                        let note = sanitize_public_error(None, Some(&err_str), None);
                        push_health_sample(&mut io.history, st, None, None, note);
                        io.last_sample_instant = Some(Instant::now());
                    }
                }

                state.sidesis_io.write().unwrap().connected = false;
                state.write_compare_status_file();
                tokio::time::sleep(Duration::from_secs_f64(reconnect_secs.max(1.0))).await;
            }
        });
    }

    fn spawn_sasmex_cap_poller(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let (enabled, base_url, poll_secs, timeout_secs) = {
                    let cfg = state.config.read().unwrap();
                    (
                        cfg.sasmex_enabled,
                        cfg.sasmex_base_url.clone(),
                        cfg.sasmex_poll_seconds,
                        cfg.sasmex_timeout_seconds,
                    )
                };

                if !enabled {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    continue;
                }

                let now = Utc::now();
                {
                    let mut cap = state.sasmex_cap.write().unwrap();
                    cap.last_poll_at = Some(now);
                }

                let poll_res: Result<(), String> = async {
                    // 1. Poll /api/v1/alerts/latest/
                    let latest_url = format!("{}/api/v1/alerts/latest/", base_url);
                    let latest_resp = state
                        .http_client
                        .get(&latest_url)
                        .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
                        .header("User-Agent", "RhythmQuake-SASMEX-Relay/2.0-Rust")
                        .send()
                        .await
                        .map_err(|e| format!("GET {} failed: {}", latest_url, e))?;

                    if latest_resp.status().as_u16() != 200 {
                        return Err(format!(
                            "SASMEX latest endpoint returned HTTP {}",
                            latest_resp.status().as_u16()
                        ));
                    }
                    let latest_bytes = latest_resp
                        .bytes()
                        .await
                        .map_err(|e| e.to_string())?
                        .to_vec();
                    let latest_json: Value =
                        serde_json::from_slice(&latest_bytes).map_err(|e| e.to_string())?;
                    let summary = parse_alert_summary(&latest_json);
                    let summary_id = summary
                        .get("id")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();

                    if !summary_id.is_empty() {
                        state
                            .fetch_and_accept_cap_event(
                                &base_url,
                                timeout_secs,
                                &summary,
                                &latest_bytes,
                                None,
                                now,
                            )
                            .await?;
                    }

                    // 2. Poll /api/v1/alerts/?type=alert
                    let list_url = format!("{}/api/v1/alerts/?type=alert", base_url);
                    let list_resp = state
                        .http_client
                        .get(&list_url)
                        .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
                        .header("User-Agent", "RhythmQuake-SASMEX-Relay/2.0-Rust")
                        .send()
                        .await
                        .map_err(|e| format!("GET {} failed: {}", list_url, e))?;

                    if list_resp.status().as_u16() != 200 {
                        return Err(format!(
                            "SASMEX alert index returned HTTP {}",
                            list_resp.status().as_u16()
                        ));
                    }
                    let list_bytes = list_resp
                        .bytes()
                        .await
                        .map_err(|e| e.to_string())?
                        .to_vec();
                    let list_json: Value =
                        serde_json::from_slice(&list_bytes).map_err(|e| e.to_string())?;
                    let summaries = parse_alert_list(&list_json)?;

                    let changed_summaries: Vec<Value> = {
                        let mut cap = state.sasmex_cap.write().unwrap();
                        cap.alert_index_count = summaries.len();
                        if !cap.alert_index_initialized {
                            for s in &summaries {
                                if let Some(id) = s.get("id").and_then(|v| v.as_str()) {
                                    cap.known_alert_summaries
                                        .insert(id.to_string(), canonical_json_fingerprint(s));
                                }
                            }
                            cap.alert_index_initialized = true;
                            Vec::new()
                        } else {
                            let mut changed = Vec::new();
                            for s in summaries {
                                if let Some(id) = s.get("id").and_then(|v| v.as_str()) {
                                    let fp = canonical_json_fingerprint(&s);
                                    if cap.known_alert_summaries.get(id) != Some(&fp) {
                                        cap.known_alert_summaries.insert(id.to_string(), fp);
                                        changed.push(s);
                                    }
                                }
                            }
                            while cap.known_alert_summaries.len() > 512 {
                                if let Some(oldest_key) = cap.known_alert_summaries.keys().next().cloned() {
                                    cap.known_alert_summaries.remove(&oldest_key);
                                } else {
                                    break;
                                }
                            }
                            changed
                        }
                    };

                    for s in changed_summaries {
                        let _ = state
                            .fetch_and_accept_cap_event(
                                &base_url,
                                timeout_secs,
                                &s,
                                &latest_bytes,
                                Some(&list_bytes),
                                now,
                            )
                            .await;
                    }

                    Ok(())
                }
                .await;

                {
                    let mut cap = state.sasmex_cap.write().unwrap();
                    match poll_res {
                        Ok(()) => {
                            cap.last_error = None;
                            cap.consecutive_failures = 0;
                            push_health_sample(&mut cap.history, "ok", None, Some(200), None);
                        }
                        Err(err) => {
                            let err_str = err.clone();
                            cap.last_error = Some(err);
                            cap.consecutive_failures += 1;
                            let st = if cap.consecutive_failures >= 3 {
                                "down"
                            } else {
                                "degraded"
                            };
                            let note = sanitize_public_error(None, Some(&err_str), None);
                            push_health_sample(&mut cap.history, st, None, None, note);
                        }
                    }
                }

                tokio::time::sleep(Duration::from_secs_f64(poll_secs.max(2.0))).await;
            }
        });
    }

    async fn fetch_and_accept_cap_event(
        &self,
        base_url: &str,
        timeout_secs: f64,
        summary: &Value,
        latest_bytes: &[u8],
        alerts_bytes: Option<&[u8]>,
        now: DateTime<Utc>,
    ) -> Result<(), String> {
        let event_id = summary
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let cap_url = format!("{}/api/v1/alerts/{}/cap/", base_url, event_id);
        let resp = self
            .http_client
            .get(&cap_url)
            .timeout(Duration::from_secs_f64(timeout_secs.max(3.0)))
            .header("User-Agent", "RhythmQuake-SASMEX-Relay/2.0-Rust")
            .send()
            .await
            .map_err(|e| format!("GET {} failed: {}", cap_url, e))?;

        if resp.status().as_u16() != 200 {
            return Err(format!(
                "SASMEX CAP endpoint returned HTTP {} for {}",
                resp.status().as_u16(),
                event_id
            ));
        }
        let cap_bytes = resp.bytes().await.map_err(|e| e.to_string())?.to_vec();
        let cap_xml = String::from_utf8(cap_bytes.clone())
            .map_err(|_| "SASMEX CAP response is not UTF-8".to_string())?;
        let cap_parsed = parse_cap_xml(&cap_xml)?;
        let client_event = to_client_payload(summary, &cap_parsed);
        let fp = canonical_json_fingerprint(&json!({ "summary": summary, "cap": cap_parsed }));

        let is_new = {
            let mut st = self.sasmex_cap.write().unwrap();
            if st.event_fingerprints.get(&event_id) == Some(&fp)
                || st.recent_fingerprints.contains(&fp)
            {
                false
            } else {
                st.event_fingerprints.insert(event_id.clone(), fp.clone());
                while st.event_fingerprints.len() > 512 {
                    if let Some(oldest_key) = st.event_fingerprints.keys().next().cloned() {
                        st.event_fingerprints.remove(&oldest_key);
                    } else {
                        break;
                    }
                }
                st.recent_fingerprints.push_back(fp.clone());
                while st.recent_fingerprints.len() > 256 {
                    st.recent_fingerprints.pop_front();
                }
                st.latest_event = Some(client_event.clone());
                st.latest_fingerprint = Some(fp);
                st.recent_upstream_pushes.push_front(json!({
                    "receivedAtUtc": now.to_rfc3339(),
                    "source": "sasmex-cap",
                    "eventId": client_event.get("eventId"),
                    "payload": client_event,
                }));
                while st.recent_upstream_pushes.len() > RECENT_UPSTREAM_PUSHES_CAP {
                    st.recent_upstream_pushes.pop_back();
                }
                st.last_change_at = Some(now);
                st.accepted_updates += 1;
                true
            }
        };

        if is_new {
            self.save_persistent_state();
            // CAP events are archived only, not sent to live client WebSocket
            let emitted = json!({
                "type": "update",
                "source": "sasmex",
                "Data": client_event,
            });
            let mut origs = BTreeMap::new();
            origs.insert("raw/latest.json".to_string(), latest_bytes.to_vec());
            if let Some(ab) = alerts_bytes {
                origs.insert("raw/alerts.json".to_string(), ab.to_vec());
            }
            origs.insert(format!("raw/cap-{}.xml", event_id), cap_bytes);
            origs.insert(
                "parsed.json".to_string(),
                serde_json::to_vec_pretty(&client_event).unwrap_or_default(),
            );
            origs.insert(
                "emitted.json".to_string(),
                serde_json::to_vec_pretty(&emitted).unwrap_or_default(),
            );

            let report = json!({
                "schemaVersion": 1,
                "source": "sasmex",
                "recordedAtUtc": now.to_rfc3339(),
                "eventTimeUtc": client_event.get("sent").or_else(|| client_event.get("time")).cloned().unwrap_or_else(|| json!(now.to_rfc3339())),
                "eventId": event_id,
                "parsedJson": "parsed.json",
                "emittedJson": "emitted.json",
            });
            self.sasmex_archive
                .submit(report, origs, now.format("%Y%m%dT%H%M%SZ").to_string());
        }
        Ok(())
    }

    fn spawn_heartbeat_loop(self: &Arc<Self>) {
        let state = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                let hb_secs = state.config.read().unwrap().heartbeat_seconds.max(5.0);
                tokio::time::sleep(Duration::from_secs_f64(hb_secs)).await;

                if let Ok(kma_hb) = serde_json::to_string(&state.kma_heartbeat_message()) {
                    let _ = state.kma_station_tx.send(kma_hb.clone());
                    let _ = state.kma_eew_tx.send(kma_hb);
                }
                if let Ok(sasmex_hb) =
                    serde_json::to_string(&state.sasmex_heartbeat_message("heartbeat"))
                {
                    let _ = state.sasmex_tx.send(sasmex_hb);
                }
                if let Ok(cea_hb) = serde_json::to_string(&state.cea_heartbeat_message()) {
                    let _ = state.cea_tx.send(cea_hb);
                }
                let _ = state.cea_pr.tx.send(state.cea_pr.heartbeat().to_string());
                state.record_client_count_sample();
            }
        });
    }

    pub fn write_compare_status_file(&self) {
        let (cmp_dir, sidesis_url, firestore_url, primary_source) = {
            let cfg = self.config.read().unwrap();
            (
                cfg.sasmex_compare_directory.clone(),
                cfg.sidesis_url.clone(),
                cfg.firestore_document_url(),
                cfg.sasno_primary_source.clone(),
            )
        };
        let Some(dir) = cmp_dir else {
            return;
        };
        let now = Utc::now();

        let io_json = {
            let io = self.sidesis_io.read().unwrap();
            let io_age = io
                .last_frame_at
                .map(|d| ((now - d).num_milliseconds().max(0) as f64) / 1000.0);
            json!({
                "endpoint": socket_url_with_engine_query(&sidesis_url),
                "connected": io.connected,
                "attempts": io.attempts,
                "frames": io.frames,
                "businessFrames": io.business_frames,
                "eligibleEewFrames": io.eligible_eew_frames,
                "newEewContents": io.new_eew_contents,
                "transportFrames": io.transport_frames,
                "ignoredBusinessFrames": io.ignored_business_frames,
                "duplicateEewFrames": io.duplicate_eew_frames,
                "lastFrameAtUtc": io.last_frame_at.map(|d| d.to_rfc3339()),
                "lastBusinessAtUtc": io.last_business_at.map(|d| d.to_rfc3339()),
                "lastError": io.last_error,
                "lastSuccessAgeSeconds": io_age.map(|a| (a * 1000.0).round() / 1000.0),
                "healthy": io.connected && io_age.map(|a| a < 90.0).unwrap_or(false),
            })
        };

        let fs_json = {
            let fs = self.sasno_fs.read().unwrap();
            let fs_age = fs
                .last_poll_at
                .map(|d| ((now - d).num_milliseconds().max(0) as f64) / 1000.0);
            json!({
                "endpoint": firestore_url,
                "transportMode": fs.transport_mode,
                "connected": fs.connected && fs.last_error.is_none(),
                "streamSessions": fs.stream_sessions,
                "framesReceived": fs.frames_received,
                "latencyMs": fs.last_latency_ms,
                "successfulPolls": fs.accepted_updates + fs.duplicate_contents + if fs.baseline_initialized { 1 } else { 0 },
                "changes": fs.accepted_updates,
                "unchangedPolls": fs.duplicate_contents,
                "lastSuccessAtUtc": fs.last_poll_at.map(|d| d.to_rfc3339()),
                "lastChangeAtUtc": fs.last_change_at.map(|d| d.to_rfc3339()),
                "lastStatus": fs.last_http_status,
                "lastError": fs.last_error,
                "contentSha256": fs.latest_fingerprint,
                "consecutiveFailures": fs.consecutive_failures,
                "retryDelaySeconds": fs.retry_delay_seconds,
                "nextAttemptAtUtc": fs.next_attempt_at,
                "lastSuccessAgeSeconds": fs_age.map(|a| (a * 1000.0).round() / 1000.0),
                "healthy": fs.connected && fs.last_error.is_none() && fs_age.map(|a| a < 90.0).unwrap_or(false),
            })
        };

        let app_primary_label = if primary_source == "firestore" {
            "sasno-firestore"
        } else {
            "sidesis-socket-io"
        };

        let status = json!({
            "schemaVersion": 1,
            "role": "comparison-only",
            "appTransport": "relay-ws",
            "appPrimarySource": app_primary_label,
            "publishesToApp": false,
            "firestorePublishedToApp": false,
            "archivePolicy": "earthquake-content-only",
            "startedAtUtc": self.started_at.to_rfc3339(),
            "recordedAtUtc": now.to_rfc3339(),
            "socketIo": io_json,
            "firestore": fs_json,
            "archive": self.compare_archive.status(),
        });

        let target = dir.join("connection-status.json");
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn_blocking(move || {
                let _ = atomic_write_json(&target, &status);
            });
        } else {
            let _ = atomic_write_json(&target, &status);
        }
    }
}

#[cfg(test)]
mod sasno_identity_tests {
    use super::*;

    fn fixtures() -> Vec<Value> {
        serde_json::from_str(include_str!("../tests/fixtures/sasno_20261130.json")).unwrap()
    }

    fn event(fixture: &Value) -> Value {
        let mut event = parse_sasno_event(&fixture["original"]).unwrap();
        event["updated"] = fixture["updated"].clone();
        event
    }

    fn accept(fs: &mut SasnoFirestoreState, fixture: &Value) -> (bool, Value) {
        let mut ev = event(fixture);
        let fp = canonical_json_fingerprint(&fixture["original"]);
        let now = DateTime::parse_from_rfc3339(fixture["updated"].as_str().unwrap())
            .unwrap().with_timezone(&Utc);
        let accepted = fs.accept_document(&mut ev, fp, now);
        (accepted, ev)
    }

    #[test]
    fn sasno_real_three_reports_then_independent_event() {
        let rows = fixtures();
        let mut fs = SasnoFirestoreState::default();
        // A distinct older document provides the normal startup baseline.
        let mut baseline = rows[0].clone();
        baseline["original"]["unix"] = json!(1796045000);
        assert!(!accept(&mut fs, &baseline).0);
        for (i, row) in rows.iter().enumerate() {
            let (accepted, ev) = accept(&mut fs, row);
            assert!(accepted);
            assert_eq!(ev["eventId"], if i < 3 { "1796045777000" } else { "1796045999000" });
            assert_eq!(ev["id"], row["eventId"]);
            assert_eq!(ev["original"], row["original"]);
            assert_eq!(ev["epochMs"], row["original"]["unix"].as_i64().unwrap() * 1000);
            assert_eq!(ev["updated"], row["updated"]);
            assert_eq!(ev["severity"], ["Minor", "Moderate", "Severe", "Minor"][i]);
            assert_eq!(ev["isWarn"], i == 2);
            assert_eq!(fs.latest_event.as_ref().unwrap(), &ev);
            assert_eq!(fs.snapshot()["Data"]["eventId"], ev["eventId"]);
            assert_eq!(fs.health(90.0)["latestEventId"], ev["eventId"]);
            assert_eq!(fs.health(90.0)["latestObservedEventId"], ev["id"]);
            assert!(!accept(&mut fs, row).0);
        }
        assert_eq!(fs.accepted_updates, 4);
        assert_eq!(fs.duplicate_contents, 4);
        assert!(!accept(&mut fs, &rows[1]).0);
    }

    #[test]
    fn sasno_same_timestamp_revision_retains_correlated_id() {
        let rows = fixtures();
        let mut fs = SasnoFirestoreState::default();
        fs.baseline_initialized = true;
        for row in &rows[..3] { assert!(accept(&mut fs,row).0); }
        let mut next = rows[2].clone();
        next["original"]["metadata"]["version"] = json!("6.1.1");
        let (ok, ev) = accept(&mut fs, &next);
        assert!(ok);
        assert_eq!(ev["eventId"], "1796045777000");
        assert_eq!(ev["id"], "1796045821000");
    }

    #[test]
    fn sasno_distinct_or_uncertain_events_are_not_correlated() {
        let rows = fixtures();
        for case in ["region", "coordinates", "unknown", "time", "same_severity", "source", "missing_coordinates"] {
            let mut previous = event(&rows[1]);
            let mut current = event(&rows[2]);
            match case {
                "region" => current["region"] = json!("Other"),
                "coordinates" => current["lat"] = json!(16.1),
                "unknown" => { previous["region"] = json!("Desconocido"); current["region"] = json!("Desconocido"); }
                "time" => current["epochMs"] = json!(1796045838000_i64),
                "same_severity" => previous["severity"] = json!("Severe"),
                "source" => current["original"]["metadata"]["source"] = json!("Other"),
                "missing_coordinates" => { previous["lat"] = Value::Null; current["lat"] = Value::Null; }
                _ => unreachable!(),
            }
            let raw_id = current["eventId"].clone();
            crate::sasmex::associate_sasno_revision(&previous, &mut current);
            assert_eq!(current["eventId"], raw_id, "case {case}");
        }
    }

    #[test]
    fn sasno_baseline_is_not_a_published_anchor() {
        let rows = fixtures();
        let mut fs = SasnoFirestoreState::default();
        assert!(!accept(&mut fs, &rows[1]).0);
        let (ok, ev) = accept(&mut fs, &rows[2]);
        assert!(ok);
        assert_eq!(ev["eventId"], "1796045821000");
    }

}

impl GatewayState {
    // ========================================================================
    // CEA Dual-Source (dzyj CDN GET + yjfw Origin POST) Pollers & Comparison
    // ========================================================================

    pub fn cea_heartbeat_message(&self) -> Value {
        json!({
            "type": "heartbeat",
            "source": "cea",
            "serverTimeUtc": Utc::now().to_rfc3339(),
        })
    }

    pub fn latest_cea_client_event(&self) -> Value {
        self.cea
            .read()
            .unwrap()
            .latest_event
            .clone()
            .unwrap_or(Value::Null)
    }

    pub fn cea_snapshot_payload(&self) -> Value {
        let cea = self.cea.read().unwrap();
        json!({
            "source": "cea",
            "latest": cea.latest_event.clone().unwrap_or(Value::Null),
            "recent": cea.recent_events.clone(),
            "totalFromUpstream": cea.yjfw.total_from_upstream.or(cea.cdn.total_from_upstream),
            "comparisons": cea.comparisons.iter().cloned().collect::<Vec<_>>(),
            "updatedAtUtc": Utc::now().to_rfc3339(),
        })
    }

    pub fn cea_health_payload(&self, include_admin: bool) -> (Value, bool) {
        let cfg = self.config.read().unwrap().clone();
        let cea = self.cea.read().unwrap();

        let cdn_age = cea.cdn.last_poll_at.map(|t| (t.elapsed().as_secs_f64() * 10.0).round() / 10.0);
        let yjfw_age = cea.yjfw.last_poll_at.map(|t| (t.elapsed().as_secs_f64() * 10.0).round() / 10.0);

        let cdn_ok = cea.cdn.status == "ok" && cdn_age.map(|a| a <= 180.0).unwrap_or(false);
        let yjfw_ok = cea.yjfw.status == "ok" && yjfw_age.map(|a| a <= 180.0).unwrap_or(false);
        let healthy = !cfg.cea_enabled || cdn_ok || yjfw_ok;

        let overall_status = if !cfg.cea_enabled {
            "disabled"
        } else if cdn_ok && yjfw_ok && cea.version_error.is_none() {
            "ok"
        } else if cdn_ok || yjfw_ok {
            "degraded"
        } else if cea.cdn.status == "starting" && cea.yjfw.status == "starting" {
            "starting"
        } else {
            "down"
        };

        let best_latency = match (cea.yjfw.latency_ms, cea.cdn.latency_ms) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        };
        let best_age = match (yjfw_age, cdn_age) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        };
        let combined_uptime = if !cea.yjfw.history.is_empty() && !cea.cdn.history.is_empty() {
            ((cea.yjfw.uptime_percent() + cea.cdn.uptime_percent()) * 5.0).round() / 10.0
        } else if !cea.yjfw.history.is_empty() {
            (cea.yjfw.uptime_percent() * 10.0).round() / 10.0
        } else {
            (cea.cdn.uptime_percent() * 10.0).round() / 10.0
        };

        let cdn_json = cea.cdn.health_json(cfg.cea_enabled, include_admin, &cfg.cea_cdn_url, cfg.cea_poll_seconds);
        let yjfw_json = cea.yjfw.health_json(cfg.cea_enabled, include_admin, &cfg.cea_yjfw_url, cfg.cea_yjfw_poll_seconds);
        let comparisons: Vec<crate::cea::CeaCompareEntry> = cea.comparisons.iter().cloned().collect();

        let mut payload = json!({
            "status": overall_status,
            "enabled": cfg.cea_enabled,
            "httpStatus": cea.yjfw.http_status.or(cea.cdn.http_status),
            "latencyMs": best_latency,
            "uptimePercent": combined_uptime,
            "history": if !cea.yjfw.history.is_empty() {
                cea.yjfw.history.iter().copied().collect::<Vec<u8>>()
            } else {
                cea.cdn.history.iter().copied().collect::<Vec<u8>>()
            },
            "lastPollAgeSeconds": best_age,
            "totalFromUpstream": cea.yjfw.total_from_upstream.or(cea.cdn.total_from_upstream),
            "eventsArchived": cea.events_archived,
            "warningVersion": cea.warning_version,
            "versionError": cea.version_error,
            "reportVersion": cea.report_version,
            "lastError": cea.version_error.clone().or_else(|| cea.yjfw.last_error.clone()).or_else(|| cea.cdn.last_error.clone()),
            "cdn": cdn_json,
            "yjfw": yjfw_json,
            "comparisons": comparisons,
        });
        if include_admin {
            if let Some(obj) = payload.as_object_mut() {
                obj.insert("archive".to_string(), self.cea_archive.status());
            }
        }
        (payload, healthy)
    }

    pub(crate) fn process_cea_records(
        &self,
        source_kind: &str,
        transport: &str,
        endpoint: &str,
        parsed_records: Vec<crate::cea::CeaRecord>,
        raw_bytes: &[u8],
        received_at_utc: DateTime<Utc>,
        update_recent_list: bool,
    ) -> bool {
        let mut to_archive: Vec<(crate::cea::CeaRecord, crate::cea::CeaCompareEntry, bool)> = Vec::new();
        let mut state_changed = false;

        {
            let mut cea = self.cea.write().unwrap();
            if update_recent_list && !parsed_records.is_empty()
                && !crate::cea::older_than(&parsed_records[0].converted, cea.recent_events.first())
                && !crate::cea::older_than(&parsed_records[0].converted, cea.latest_event.as_ref()) {
                cea.recent_events = parsed_records.iter().map(|r| r.converted.clone()).collect();
            }

            let is_first_seed = if source_kind == "cenc-cdn" {
                cea.cdn.seen_fingerprints.is_empty()
            } else {
                cea.yjfw.seen_fingerprints.is_empty()
            };

            if is_first_seed {
                for rec in parsed_records.iter().skip(1) {
                    if source_kind == "cenc-cdn" {
                        cea.cdn.remember_fingerprint(rec.fingerprint.clone());
                    } else {
                        cea.yjfw.remember_fingerprint(rec.fingerprint.clone());
                    }
                }
                if let Some(head) = parsed_records.first() {
                    if source_kind == "cenc-cdn" {
                        cea.cdn.remember_fingerprint(head.fingerprint.clone());
                    } else {
                        cea.yjfw.remember_fingerprint(head.fingerprint.clone());
                    }
                    cea.remember_broadcast(head.fingerprint.clone());
                    if cea.latest_event.as_ref().is_none_or(|prev| crate::cea::older_than(prev, Some(&head.converted))) {
                        cea.latest_event = Some(head.converted.clone());
                        cea.latest_raw_item = Some(head.raw_item.clone());
                        cea.latest_fingerprint = Some(head.fingerprint.clone());
                    }
                    let cmp = cea.upsert_comparison(head, source_kind, received_at_utc);
                    cea.events_archived += 1;
                    let push_entry = json!({
                        "source": source_kind,
                        "receivedAtUtc": received_at_utc.to_rfc3339(),
                        "receivedAtCst": crate::cea::format_cst_ms(received_at_utc),
                        "originTimeCst": head.origin_cst_str,
                        "eventId": head.event_id,
                        "recordId": head.id,
                        "serialNumber": head.serial_number,
                        "comparison": cmp,
                        "raw": head.raw_item,
                        "converted": head.converted,
                    });
                    if source_kind == "cenc-cdn" {
                        cea.cdn.push_recent_upstream(push_entry);
                    } else {
                        cea.yjfw.push_recent_upstream(push_entry);
                    }
                    to_archive.push((head.clone(), cmp, false));
                    state_changed = true;
                }
            } else {
                let mut unseen: Vec<crate::cea::CeaRecord> = parsed_records
                    .into_iter()
                    .filter(|r| {
                        if source_kind == "cenc-cdn" {
                            !cea.cdn.has_seen(&r.fingerprint)
                        } else {
                            !cea.yjfw.has_seen(&r.fingerprint)
                        }
                    })
                    .collect();
                unseen.reverse(); // oldest -> newest
                for rec in unseen {
                    if source_kind == "cenc-cdn" {
                        cea.cdn.remember_fingerprint(rec.fingerprint.clone());
                    } else {
                        cea.yjfw.remember_fingerprint(rec.fingerprint.clone());
                    }
                    let should_broadcast = !cea.has_broadcast(&rec.fingerprint)
                        && !crate::cea::older_than(&rec.converted, cea.latest_event.as_ref());
                    if should_broadcast {
                        cea.remember_broadcast(rec.fingerprint.clone());
                        cea.latest_event = Some(rec.converted.clone());
                        cea.latest_raw_item = Some(rec.raw_item.clone());
                        cea.latest_fingerprint = Some(rec.fingerprint.clone());
                    }
                    let cmp = cea.upsert_comparison(&rec, source_kind, received_at_utc);
                    cea.events_archived += 1;
                    let push_entry = json!({
                        "source": source_kind,
                        "receivedAtUtc": received_at_utc.to_rfc3339(),
                        "receivedAtCst": crate::cea::format_cst_ms(received_at_utc),
                        "originTimeCst": rec.origin_cst_str,
                        "eventId": rec.event_id,
                        "recordId": rec.id,
                        "serialNumber": rec.serial_number,
                        "comparison": cmp,
                        "raw": rec.raw_item,
                        "converted": rec.converted,
                    });
                    if source_kind == "cenc-cdn" {
                        cea.cdn.push_recent_upstream(push_entry);
                    } else {
                        cea.yjfw.push_recent_upstream(push_entry);
                    }
                    to_archive.push((rec, cmp, should_broadcast));
                    state_changed = true;
                }
            }
        }

        for (rec, cmp, should_broadcast) in to_archive {
            let (report, origs, stamp_compact) = crate::cea::build_cea_archive_payload(
                &rec,
                transport,
                endpoint,
                raw_bytes,
                received_at_utc,
                Some(&cmp),
            );
            self.cea_archive.submit(report, origs, stamp_compact);

            if should_broadcast {
                if let Ok(s) = serde_json::to_string(&rec.converted) {
                    let _ = self.cea_tx.send(s);
                }
                let loc = rec
                    .converted
                    .get("HypoCenter")
                    .and_then(|v| v.as_str())
                    .unwrap_or("未知震中");
                let mag = rec
                    .converted
                    .get("Magnitude")
                    .and_then(|v| v.as_f64())
                    .unwrap_or(0.0);
                self.push_commission(
                    "CEA",
                    "alert",
                    format!("【CEA预警】{} M{:.1} (第{}报)", loc, mag, rec.serial_number),
                    format!(
                        "首发源 {} · 发震时间 {} (CST)，EventID={}，已同步归档至 TG 云盘队列。",
                        source_kind, rec.origin_cst_str, rec.event_id
                    ),
                    rec.converted.clone(),
                );
            }
        }

        state_changed
    }
}
